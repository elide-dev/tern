// Derived from tddworks/baguette@3340ee2 (Apache-2.0); see ios/screen/LICENSE.

import CoreImage
import Foundation
import IOSurface
import ObjectiveC

/// SimulatorKit framebuffer capture. Callbacks, captures and frame encoding
/// all run on `queue`, which is serial.
final class Screen {
    let queue = DispatchQueue(label: "elide.tern.ios.screen", qos: .userInteractive)

    private let io: NSObject
    private let output: Output
    private let maskPath: String?
    private let input: (available: Bool, reason: String?)
    private var descriptors: [NSObject] = []
    private var callbackUUIDs: [ObjectIdentifier: NSUUID] = [:]
    private var pending = false
    private var timer: DispatchSourceTimer?

    // Stream state, touched only on `queue`.
    private(set) var hello = false
    private var rotation: Int
    private var target: (width: Int, height: Int)?
    private var maskOn = false
    private var mask: Mask?
    private var force = false
    private var lastSurface: ObjectIdentifier?
    private var lastSeed: UInt32 = 0
    private var lastEmit: UInt64 = 0
    private var delayed = false
    private let context = CIContext(options: [
        .workingColorSpace: CGColorSpace(name: CGColorSpace.sRGB)!, .cacheIntermediates: false,
    ])
    private static let minInterval: UInt64 = 1_000_000_000 / 60

    init(io: NSObject, output: Output, maskPath: String?, rotation: Int, input: (Bool, String?)) {
        self.io = io
        self.output = output
        self.maskPath = maskPath
        self.rotation = rotation
        self.input = input
    }

    /// Registers framebuffer callbacks and re-captures every 250 ms until the
    /// first surface arrives.
    func start() {
        queue.async {
            self.wire()
            let timer = DispatchSource.makeTimerSource(queue: self.queue)
            timer.schedule(deadline: .now(), repeating: .milliseconds(250))
            timer.setEventHandler { [weak self] in self?.scheduleCapture() }
            timer.resume()
            self.timer = timer
        }
    }

    func stop() {
        timer?.cancel()
        timer = nil
        let unregSel = NSSelectorFromString("unregisterScreenCallbacksWithUUID:")
        for desc in descriptors {
            if let uuid = callbackUUIDs[ObjectIdentifier(desc)], desc.responds(to: unregSel) {
                desc.perform(unregSel, with: uuid)
            }
        }
        descriptors.removeAll()
        callbackUUIDs.removeAll()
    }

    /// Frames from now on fit `width`×`height`; emits one at once.
    func stream(width: Int, height: Int) {
        queue.async {
            self.target = (max(1, width), max(1, height))
            self.forceFrame()
        }
    }

    func setMask(on: Bool) {
        queue.async {
            self.maskOn = on
            self.forceFrame()
        }
    }

    func setRotation(_ rotation: Int) {
        queue.async {
            self.rotation = rotation & 3
            self.forceFrame()
        }
    }

    // MARK: - private

    private func forceFrame() {
        force = true
        scheduleCapture()
    }

    private func wire() {
        guard descriptors.isEmpty else { return }
        var candidates = findFramebufferDescriptors()
        if candidates.isEmpty {
            io.perform(NSSelectorFromString("updateIOPorts"))
            candidates = findFramebufferDescriptors()
        }
        for desc in candidates where registerCallbacks(on: desc) {
            descriptors.append(desc)
        }
    }

    private func findFramebufferDescriptors() -> [NSObject] {
        guard let ports = io.value(forKey: "deviceIOPorts") as? [NSObject] else { return [] }
        let pidSel = NSSelectorFromString("portIdentifier")
        let descSel = NSSelectorFromString("descriptor")
        let surfSel = NSSelectorFromString("framebufferSurface")
        var candidates: [NSObject] = []
        for port in ports where port.responds(to: pidSel) {
            guard let pid = port.perform(pidSel)?.takeUnretainedValue(),
                "\(pid)" == "com.apple.framebuffer.display",
                port.responds(to: descSel),
                let desc = port.perform(descSel)?.takeUnretainedValue() as? NSObject,
                desc.responds(to: surfSel)
            else { continue }
            candidates.append(desc)
        }
        return candidates
    }

    private func registerCallbacks(on desc: NSObject) -> Bool {
        let regSel = NSSelectorFromString(
            "registerScreenCallbacksWithUUID:callbackQueue:frameCallback:"
                + "surfacesChangedCallback:propertiesChangedCallback:")
        guard desc.responds(to: regSel), let imp = class_getMethodImplementation(type(of: desc), regSel) else {
            return false
        }
        let uuid = NSUUID()
        callbackUUIDs[ObjectIdentifier(desc)] = uuid
        let frame: @convention(block) () -> Void = { [weak self] in self?.scheduleCapture() }
        let surfaces: @convention(block) () -> Void = { [weak self] in self?.scheduleCapture() }
        let props: @convention(block) () -> Void = {}
        typealias Fn =
            @convention(c) (AnyObject, Selector, AnyObject, AnyObject, AnyObject, AnyObject, AnyObject) -> Void
        unsafeBitCast(imp, to: Fn.self)(
            desc, regSel, uuid, queue as AnyObject, frame as AnyObject, surfaces as AnyObject, props as AnyObject)
        return true
    }

    /// Queue a capture unless one is already waiting; without this, a composite
    /// rate above the capture rate enqueues duplicates without bound.
    private func scheduleCapture() {
        guard !pending else { return }
        pending = true
        queue.async { [weak self] in
            guard let self else { return }
            self.pending = false
            autoreleasepool { self.performCapture() }
        }
    }

    /// Picks the largest surface and emits hello or a frame from it.
    private func performCapture() {
        if descriptors.isEmpty { wire() }
        let surfSel = NSSelectorFromString("framebufferSurface")
        var best: IOSurface?
        var bestArea = 0
        for desc in descriptors {
            guard let surfObj = desc.perform(surfSel)?.takeUnretainedValue() else { continue }
            let surf = unsafeBitCast(surfObj, to: IOSurface.self)
            let area = IOSurfaceGetWidth(surf) * IOSurfaceGetHeight(surf)
            if area > bestArea {
                best = surf
                bestArea = area
            }
        }
        guard let surface = best else { return }
        let width = IOSurfaceGetWidth(surface)
        let height = IOSurfaceGetHeight(surface)
        if !hello {
            hello = true
            timer?.cancel()
            timer = nil
            sendHello(width: width, height: height)
        }
        guard let target else { return }
        let seed = IOSurfaceGetSeed(surface)
        let id = ObjectIdentifier(surface)
        guard force || id != lastSurface || seed != lastSeed else { return }
        let now = DispatchTime.now().uptimeNanoseconds
        if now - lastEmit < Self.minInterval {
            if !delayed {
                delayed = true
                queue.asyncAfter(deadline: .now() + .nanoseconds(Int(Self.minInterval - (now - lastEmit)))) {
                    self.delayed = false
                    self.scheduleCapture()
                }
            }
            return
        }
        lastSurface = id
        lastSeed = seed
        force = false
        lastEmit = now
        emitFrame(surface, width: width, height: height, target: target)
    }

    private func sendHello(width: Int, height: Int) {
        if let maskPath { mask = Mask(path: maskPath, width: width, height: height) }
        var json = "{\"width\":\(width),\"height\":\(height),\"rotation\":\(rotation)"
        if let radius = mask?.cornerRadius { json += ",\"cornerRadius\":\(radius)" }
        if input.available {
            json += ",\"input\":true}"
        } else {
            json += ",\"input\":false,\"reason\":\(jsonString(input.reason ?? ""))}"
        }
        output.send(kind: 1, Data(json.utf8))
    }

    private func emitFrame(_ surface: IOSurface, width: Int, height: Int, target: (width: Int, height: Int)) {
        var image = CIImage(ioSurface: surface)
        if maskOn, let housing = mask?.housing {
            image = CIImage(color: .black).cropped(to: image.extent).applyingFilter(
                "CIBlendWithMask", parameters: [kCIInputBackgroundImageKey: image, kCIInputMaskImageKey: housing])
        }
        // Rotation turns counterclockwise quarter turns back upright.
        let orientations: [CGImagePropertyOrientation] = [.up, .left, .down, .right]
        image = image.oriented(orientations[rotation])
        image = image.transformed(by: CGAffineTransform(translationX: -image.extent.minX, y: -image.extent.minY))
        let rw = image.extent.width
        let rh = image.extent.height
        let fit = min(Double(target.width) / rw, Double(target.height) / rh)
        let ow = max(1, Int((rw * fit).rounded(.down)))
        let oh = max(1, Int((rh * fit).rounded(.down)))
        let sx = Double(ow) / rw
        let sy = Double(oh) / rh
        let extent = image.extent
        image = image.clampedToExtent().applyingFilter(
            "CILanczosScaleTransform", parameters: [kCIInputScaleKey: sy, kCIInputAspectRatioKey: sx / sy])
        let scaled = extent.applying(CGAffineTransform(scaleX: sx, y: sy))
        image = image.cropped(to: scaled).transformed(
            by: CGAffineTransform(translationX: -scaled.minX, y: -scaled.minY))

        let rowBytes = ow * 4
        var rgba = [UInt8](repeating: 0, count: rowBytes * oh)
        rgba.withUnsafeMutableBytes { buffer in
            context.render(
                image, toBitmap: buffer.baseAddress!, rowBytes: rowBytes,
                bounds: CGRect(x: 0, y: 0, width: ow, height: oh), format: .RGBA8,
                colorSpace: CGColorSpace(name: CGColorSpace.sRGB))
        }
        var payload = Data(count: 12 + ow * oh * 3)
        payload.withUnsafeMutableBytes { raw in
            let out = raw.bindMemory(to: UInt8.self)
            for (index, value) in [UInt32(ow), UInt32(oh), UInt32(rotation)].enumerated() {
                for byte in 0..<4 { out[index * 4 + byte] = UInt8(truncatingIfNeeded: value >> (8 * byte)) }
            }
            var o = 12
            var i = 0
            for _ in 0..<(ow * oh) {
                out[o] = rgba[i]
                out[o + 1] = rgba[i + 1]
                out[o + 2] = rgba[i + 2]
                o += 3
                i += 4
            }
        }
        output.send(kind: 2, payload)
    }
}

/// The sensor housing and corner radius from a device type's framebuffer mask PDF.
struct Mask {
    let cornerRadius: Int
    /// White on the housing, black elsewhere, at the native framebuffer size.
    let housing: CIImage

    init?(path: String, width: Int, height: Int) {
        guard let document = CGPDFDocument(URL(fileURLWithPath: path) as CFURL), let page = document.page(at: 1),
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let data = context.data
        else { return nil }
        let box = page.getBoxRect(.mediaBox)
        guard box.width > 0, box.height > 0 else { return nil }
        context.scaleBy(x: CGFloat(width) / box.width, y: CGFloat(height) / box.height)
        context.translateBy(x: -box.minX, y: -box.minY)
        context.drawPDFPage(page)
        // RGBA rows; only alpha (byte 3) matters.
        let rgba = data.bindMemory(to: UInt8.self, capacity: width * height * 4)

        // Row 0 of the bitmap is the top of the page.
        let probe: Int = (3 * height / 4) * width + width / 2
        let visibleClass: Bool = rgba[probe * 4 + 3] >= 128
        func visible(_ x: Int, _ y: Int) -> Bool {
            let index: Int = y * width + x
            return (rgba[index * 4 + 3] >= 128) == visibleClass
        }
        guard let inset = (0..<min(width, height)).first(where: { visible($0, $0) }) else { return nil }

        // Non-visible pixels reachable from the corners are outside the screen;
        // the rest are the housing.
        var outside = [Bool](repeating: false, count: width * height)
        var stack: [Int] = []
        for (x, y) in [(0, 0), (width - 1, 0), (0, height - 1), (width - 1, height - 1)] where !visible(x, y) {
            stack.append(y * width + x)
            outside[y * width + x] = true
        }
        while let index = stack.popLast() {
            let x = index % width
            let y = index / width
            for (nx, ny) in [(x - 1, y), (x + 1, y), (x, y - 1), (x, y + 1)]
            where nx >= 0 && ny >= 0 && nx < width && ny < height {
                let n = ny * width + nx
                if !outside[n] && !visible(nx, ny) {
                    outside[n] = true
                    stack.append(n)
                }
            }
        }
        var housing = [UInt8](repeating: 0, count: width * height)
        var housingCount = 0
        var visibleCount = 0
        for y in 0..<height {
            for x in 0..<width {
                let index = y * width + x
                if visible(x, y) {
                    visibleCount += 1
                } else if !outside[index] {
                    housing[index] = 255
                    housingCount += 1
                }
            }
        }
        let total = width * height
        guard housingCount * 20 <= total, visibleCount * 2 >= total,
            let provider = CGDataProvider(data: Data(housing) as CFData),
            let image = CGImage(
                width: width, height: height, bitsPerComponent: 8, bitsPerPixel: 8, bytesPerRow: width,
                space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGBitmapInfo(rawValue: 0), provider: provider,
                decode: nil, shouldInterpolate: false, intent: .defaultIntent)
        else { return nil }
        cornerRadius = Int((Double(inset) / 0.2929).rounded())
        self.housing = CIImage(cgImage: image)
    }
}
