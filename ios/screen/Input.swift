// Derived from tddworks/baguette@3340ee2 (Apache-2.0); see ios/screen/LICENSE.

import Foundation
import ObjectiveC

/// Indigo HID digitizer routing targets. Each addresses a virtual service the
/// guest created; an unknown target makes `backboardd` throw.
enum IndigoHIDTouchTarget {
    /// The built-in digitizer slot.
    static let phone: UInt32 = 0x32
}

/// Owns an Indigo allocation and waits for its Mach send result.
enum IndigoHIDMessage {
    private static let completionQueue = DispatchQueue(label: "elide.tern.ios.hid.completion")

    /// Timing out does not cancel delivery; SimulatorKit retains the message
    /// and completion until its send finishes.
    static func send(
        _ message: UnsafeMutableRawPointer, to client: AnyObject, deadline: DispatchTime = .now() + 5
    ) -> Bool {
        let selector = NSSelectorFromString("sendWithMessage:freeWhenDone:completionQueue:completion:")
        guard let cls = object_getClass(client), let method = class_getInstanceMethod(cls, selector) else {
            free(message)
            return false
        }
        let completed = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var result: NSError?
        let completion: @convention(block) (NSError?) -> Void = { error in
            lock.lock()
            result = error
            lock.unlock()
            completed.signal()
        }
        typealias Send =
            @convention(c) (
                AnyObject, Selector, UnsafeMutableRawPointer, Bool, DispatchQueue?,
                (@convention(block) (NSError?) -> Void)?
            ) -> Void
        unsafeBitCast(method_getImplementation(method), to: Send.self)(
            client, selector, message, true, completionQueue, completion)
        guard completed.wait(timeout: deadline) == .success else { return false }
        lock.lock()
        defer { lock.unlock() }
        return result == nil
    }
}

/// Touch, button and key input into SimulatorKit's host HID pipeline.
/// Every method runs on the main thread: the mouse builder reads AppKit
/// thread-local state.
final class Input {
    // IndigoHIDMessageForMouseNSEvent, 9-argument form. Coordinates are 0–1;
    // direction: 1 down, 0 move, 2 up; nsEventType: 1 down, 2 up, 6 dragged.
    private typealias MouseFn =
        @convention(c) (
            UnsafePointer<CGPoint>, UnsafePointer<CGPoint>?, UInt32, UInt32, UInt32,
            Double, Double, Double, Double
        ) -> UnsafeMutableRawPointer?
    private typealias ButtonFn = @convention(c) (UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?
    // IndigoHIDMessageForHIDArbitrary: (target, page, usage, operation 1 down / 2 up).
    private typealias HIDArbitraryFn = @convention(c) (UInt32, UInt32, UInt32, UInt32) -> UnsafeMutableRawPointer?
    private typealias ServiceFn = @convention(c) () -> UnsafeMutableRawPointer?

    private static let nsEventDown: UInt32 = 1
    private static let nsEventUp: UInt32 = 2
    private static let nsEventDragged: UInt32 = 6
    private static let dirDown: UInt32 = 1
    private static let dirMove: UInt32 = 0
    private static let dirUp: UInt32 = 2

    private let client: AnyObject
    private let touchTarget = IndigoHIDTouchTarget.phone
    /// Screen size in points, passed to the mouse builder.
    private let size: CGSize
    private var mouseFn: MouseFn?
    private var buttonFn: ButtonFn?
    private var hidArbFn: HIDArbitraryFn?
    private var createPointerSvc: ServiceFn?
    private var createMouseSvc: ServiceFn?
    private var removePointerSvc: ServiceFn?

    private var touchIdentifierCounter: UInt32 = 0
    private var stickyTouchIdentifier: UInt32?
    /// The held touch: one point, or two for a two-finger gesture.
    private var held: (p1: CGPoint, p2: CGPoint?)?
    private var closed = false

    /// Creates the legacy HID client and warms the pointer and mouse
    /// services; nil when this Xcode's input interface is unavailable.
    init?(device: NSObject, size: CGSize) {
        self.size = size
        guard let handle = Simulator.kitPath.flatMap({ dlopen($0, RTLD_NOW) }),
            let cls = NSClassFromString("_TtC12SimulatorKit24SimDeviceLegacyHIDClient"),
            let metaCls = object_getClass(cls),
            let allocImp = class_getMethodImplementation(metaCls, NSSelectorFromString("alloc")),
            let initImp = class_getMethodImplementation(cls, NSSelectorFromString("initWithDevice:error:"))
        else { return nil }
        mouseFn = dlsym(handle, "IndigoHIDMessageForMouseNSEvent").map { unsafeBitCast($0, to: MouseFn.self) }
        buttonFn = dlsym(handle, "IndigoHIDMessageForButton").map { unsafeBitCast($0, to: ButtonFn.self) }
        hidArbFn = dlsym(handle, "IndigoHIDMessageForHIDArbitrary").map {
            unsafeBitCast($0, to: HIDArbitraryFn.self)
        }
        createPointerSvc = dlsym(handle, "IndigoHIDMessageToCreatePointerService").map {
            unsafeBitCast($0, to: ServiceFn.self)
        }
        createMouseSvc = dlsym(handle, "IndigoHIDMessageToCreateMouseService").map {
            unsafeBitCast($0, to: ServiceFn.self)
        }
        removePointerSvc = dlsym(handle, "IndigoHIDMessageToRemovePointerService").map {
            unsafeBitCast($0, to: ServiceFn.self)
        }
        typealias AllocFn = @convention(c) (AnyClass, Selector) -> AnyObject?
        typealias InitFn =
            @convention(c) (AnyObject, Selector, AnyObject, AutoreleasingUnsafeMutablePointer<NSError?>) -> AnyObject?
        guard let allocated = unsafeBitCast(allocImp, to: AllocFn.self)(cls, NSSelectorFromString("alloc")) else {
            return nil
        }
        var err: NSError?
        guard
            let c = unsafeBitCast(initImp, to: InitFn.self)(
                allocated, NSSelectorFromString("initWithDevice:error:"), device, &err)
        else { return nil }
        client = c
        // Phone plane: pointer and mouse services; the digitizer is built in.
        if let create = createPointerSvc, let msg = create() {
            guard IndigoHIDMessage.send(msg, to: c) else { return nil }
            usleep(20_000)
        }
        if let create = createMouseSvc, let msg = create() {
            guard IndigoHIDMessage.send(msg, to: c) else { return nil }
            usleep(20_000)
        }
    }

    /// `phase` is "down", "move" or "up"; points are 0–1 in the native framebuffer.
    func touch(phase: String, p1: CGPoint, p2: CGPoint?) {
        let p1 = clamp(p1)
        let p2 = p2.map(clamp)
        switch phase {
        case "down":
            if held != nil { release() }
            held = (p1, p2)
            if let p2 {
                sendMouse(p1: p1, p2: p2, eventType: Self.nsEventDown, direction: Self.dirDown)
            } else {
                stickyTouchIdentifier = nextTouchIdentifier()
                touch1(.down, p1)
            }
        case "move":
            guard let current = held else { return }
            if let last2 = current.p2 {
                let second = p2 ?? last2
                held = (p1, second)
                sendMouse(p1: p1, p2: second, eventType: Self.nsEventDragged, direction: Self.dirMove)
            } else {
                held = (p1, nil)
                touch1(.move, p1)
            }
        case "up":
            guard let current = held else { return }
            held = (p1, current.p2.map { p2 ?? $0 })
            release()
        default:
            return
        }
    }

    /// Presses `modifiers` in order, presses and releases `usage` (hold 20 ms),
    /// releases the modifiers in reverse. HID page 7.
    func key(usage: UInt32, modifiers: [UInt32]) {
        guard let kfn = hidArbFn else { return }
        let target = touchTarget
        func press(_ usage: UInt32, while action: () -> Void) {
            guard let down = kfn(target, 7, usage, 1) else { return }
            _ = IndigoHIDMessage.send(down, to: client)
            action()
            // A failed send can have an unknown delivery outcome. Always release.
            if let up = kfn(target, 7, usage, 2) { _ = IndigoHIDMessage.send(up, to: client) }
        }
        func pressModifiers(_ remaining: ArraySlice<UInt32>) {
            if let modifier = remaining.first {
                press(modifier) { pressModifiers(remaining.dropFirst()) }
            } else {
                press(usage) { usleep(20_000) }
            }
        }
        pressModifiers(modifiers[...])
    }

    /// One press of `home`, `lock`, `volume-up` or `volume-down`, held 100 ms.
    func button(_ name: String) {
        let hold: UInt32 = 100_000
        switch name {
        case "home": pressLegacyButton(0x0, target: 0x33, holdUs: hold)
        case "lock": pressLegacyButton(0x1, target: 0x33, holdUs: hold)
        case "volume-up": pressArbitraryHID(page: 0x0C, usage: 0xE9, holdUs: hold)
        case "volume-down": pressArbitraryHID(page: 0x0C, usage: 0xEA, holdUs: hold)
        default: return
        }
    }

    /// Releases a held touch and removes the pointer service.
    func close() {
        guard !closed else { return }
        closed = true
        if held != nil { release() }
        if let remove = removePointerSvc, let msg = remove() { _ = IndigoHIDMessage.send(msg, to: client) }
    }

    deinit { close() }

    // MARK: - private

    private func release() {
        guard let current = held else { return }
        held = nil
        if let p2 = current.p2 {
            sendMouse(p1: current.p1, p2: p2, eventType: Self.nsEventUp, direction: Self.dirUp)
        } else {
            touch1(.up, current.p1)
            stickyTouchIdentifier = nil
        }
    }

    private func touch1(_ phase: IOHIDDigitizerDispatch.Phase, _ point: CGPoint) {
        let id = stickyTouchIdentifier ?? nextTouchIdentifier()
        _ = IOHIDDigitizerDispatch.send(
            point: point, identifier: id, phase: phase, edge: .none, target: touchTarget, on: client)
    }

    private func nextTouchIdentifier() -> UInt32 {
        touchIdentifierCounter &+= 1
        if touchIdentifierCounter == 0 { touchIdentifierCounter = 1 }
        return touchIdentifierCounter
    }

    /// The builder returns nil for about 50 ms after a two-finger down, so
    /// retry 12 times 5 ms apart.
    @discardableResult
    private func sendMouse(p1: CGPoint, p2: CGPoint, eventType: UInt32, direction: UInt32) -> Bool {
        guard let mfn = mouseFn else { return false }
        var pt1 = p1
        var pt2 = p2
        var msg: UnsafeMutableRawPointer?
        for _ in 0..<12 {
            msg = withUnsafePointer(to: &pt1) { p1Ref in
                withUnsafePointer(to: &pt2) { p2Ref in
                    mfn(p1Ref, p2Ref, touchTarget, eventType, direction, 1.0, 1.0, size.width, size.height)
                }
            }
            if msg != nil { break }
            usleep(5_000)
        }
        guard let msg else { return false }
        return IndigoHIDMessage.send(msg, to: client)
    }

    private func pressLegacyButton(_ arg0: UInt32, target: UInt32, holdUs: UInt32) {
        guard let bfn = buttonFn, let down = bfn(arg0, 1, target) else { return }
        if IndigoHIDMessage.send(down, to: client) { usleep(holdUs) }
        // Release is direction 2; 0 crashes backboardd on iOS 26.4.
        if let up = bfn(arg0, 2, target) { _ = IndigoHIDMessage.send(up, to: client) }
    }

    private func pressArbitraryHID(page: UInt32, usage: UInt32, holdUs: UInt32) {
        guard let kfn = hidArbFn, let down = kfn(touchTarget, page, usage, 1) else { return }
        if IndigoHIDMessage.send(down, to: client) { usleep(holdUs) }
        if let up = kfn(touchTarget, page, usage, 2) { _ = IndigoHIDMessage.send(up, to: client) }
    }

    private func clamp(_ p: CGPoint) -> CGPoint {
        CGPoint(x: min(max(p.x, 0), 1), y: min(max(p.y, 0), 1))
    }
}

/// Digitizer events built as a real `IOHIDEvent` parent plus finger child, run
/// through `IndigoHIDMessageForTrackpadEventFromHIDEventRef`, then patched in
/// the two byte slots the wrapper leaves uninitialised:
///
///   • offset 0x6c + 0x10c → the `IndigoHIDTouchTarget`;
///   • offset 0x3a/0x3b + 0xda/0xdb → the edge bitmask (`0x00 0x00` for
///     interior touches).
enum IOHIDDigitizerDispatch {
    /// Screen-edge bitmask written at byte 0x3b/0xdb of the Indigo message.
    enum Edge {
        case none, left, top, right, bottom

        var bit: UInt8 {
            switch self {
            case .none: return 0x00
            case .left: return 0x02
            case .top: return 0x08
            case .right: return 0x04
            case .bottom: return 0x01
            }
        }
    }

    enum Phase {
        case down, move, up

        /// `IOHIDDigitizerEventMask` bits: Range | Touch | Position while
        /// touching, Touch | Position on lift.
        var eventMask: UInt32 {
            switch self {
            case .down: return 0x07
            case .move: return 0x07
            case .up: return 0x06
            }
        }
        var range: Bool { self != .up }
        var touch: Bool { self != .up }
    }

    // MARK: - one-shot helpers

    /// Single-finger tap at `point` (0–1).
    static func tap(
        point: CGPoint, holdSeconds: Double, edge: Edge = .none, identifier: UInt32,
        target: UInt32 = IndigoHIDTouchTarget.phone, on client: AnyObject
    ) -> Bool {
        let pressed = send(point: point, identifier: identifier, phase: .down, edge: edge, target: target, on: client)
        if pressed { usleep(UInt32(max(0.02, holdSeconds) * 1_000_000)) }
        let released = send(point: point, identifier: identifier, phase: .up, edge: edge, target: target, on: client)
        return pressed && released
    }

    /// Continuous swipe from `start` to `end` over `steps` interpolated moves,
    /// with an optional dwell at the end before lift.
    static func swipe(
        from start: CGPoint, to end: CGPoint, steps: Int = 10, stepMs: UInt32 = 16, dwellMs: UInt32 = 0,
        edge: Edge = .none, identifier: UInt32, target: UInt32 = IndigoHIDTouchTarget.phone,
        on client: AnyObject
    ) -> Bool {
        var ok = send(point: start, identifier: identifier, phase: .down, edge: edge, target: target, on: client)
        var lastPoint = start
        if ok {
            for i in 1...steps {
                usleep(stepMs * 1000)
                let t = Double(i) / Double(steps)
                lastPoint = CGPoint(x: start.x + (end.x - start.x) * t, y: start.y + (end.y - start.y) * t)
                ok = send(point: lastPoint, identifier: identifier, phase: .move, edge: edge, target: target, on: client)
                if !ok { break }
            }
        }
        if ok && dwellMs > 0 {
            for _ in 0..<max(1, Int(dwellMs / 50)) {
                ok = send(point: lastPoint, identifier: identifier, phase: .move, edge: edge, target: target, on: client)
                if !ok { break }
                usleep(50_000)
            }
        }
        if ok { usleep(stepMs * 1000) }
        let released = send(
            point: lastPoint, identifier: identifier, phase: .up, edge: edge, target: target, on: client)
        return ok && released
    }

    // MARK: - core

    /// Build, patch and dispatch one digitizer event.
    static func send(
        point: CGPoint, identifier: UInt32, phase: Phase, edge: Edge,
        target: UInt32 = IndigoHIDTouchTarget.phone, on client: AnyObject
    ) -> Bool {
        guard ensureSymbols(), let parent = makeDigitizerEvent(point: point, identifier: identifier, phase: phase)
        else { return false }
        let raw: UnsafeMutableRawPointer? = withExtendedLifetime(parent) { wrapTrackpad(event: parent) }
        guard let raw else { return false }
        patch(message: raw, edge: edge, target: target)
        return IndigoHIDMessage.send(raw, to: client)
    }

    /// A digitizer parent event with a finger child appended. Without the
    /// parent the wrapper produces a 192-byte stub iOS ignores.
    private static func makeDigitizerEvent(point: CGPoint, identifier: UInt32, phase: Phase) -> CFTypeRef? {
        guard let createParent = createDigitizerFn, let createFinger = createFingerFn, let appendFn = appendEventFn
        else { return nil }
        let mask = phase.eventMask
        let pressure = 0.0  // non-zero pressure crashed earlier
        let now = mach_absolute_time()
        let transducerFinger: UInt32 = 2  // kIOHIDDigitizerTransducerTypeFinger
        guard
            let parentUM = createParent(
                nil, now, transducerFinger, 0, identifier, mask, 0,
                point.x, point.y, 0.0, pressure, 0.0, phase.range, phase.touch, 0)
        else { return nil }
        let parent = parentUM.takeRetainedValue()
        guard
            let fingerUM = createFinger(
                nil, now, 0, identifier, mask, point.x, point.y, 0.0, pressure, 0.0, phase.range, phase.touch, 0)
        else { return parent }
        appendFn(parent, fingerUM.takeRetainedValue(), 0)
        return parent
    }

    private static func wrapTrackpad(event: CFTypeRef) -> UnsafeMutableRawPointer? {
        guard let wrapFn = trackpadWrapFn else { return nil }
        return wrapFn(Unmanaged.passUnretained(event as AnyObject).toOpaque())
    }

    static func patch(message msg: UnsafeMutableRawPointer, edge: Edge, target: UInt32 = IndigoHIDTouchTarget.phone) {
        msg.storeBytes(of: target, toByteOffset: 0x6c, as: UInt32.self)
        let size = malloc_size(msg)
        if size >= 0x110 { msg.storeBytes(of: target, toByteOffset: 0x10c, as: UInt32.self) }
        let edgeBit = edge.bit
        let edgePresent: UInt8 = edgeBit == 0 ? 0 : 0x04
        msg.storeBytes(of: edgePresent, toByteOffset: 0x3a, as: UInt8.self)
        msg.storeBytes(of: edgeBit, toByteOffset: 0x3b, as: UInt8.self)
        if size >= 0xdc {
            msg.storeBytes(of: edgePresent, toByteOffset: 0xda, as: UInt8.self)
            msg.storeBytes(of: edgeBit, toByteOffset: 0xdb, as: UInt8.self)
        }
    }

    // MARK: - symbol resolution

    /// `IOHIDEventCreateDigitizerEvent(allocator, ts, transducer, index,
    /// identifier, eventMask, buttonMask, x, y, z, tipPressure, barrelPressure,
    /// range, touch, options)`.
    typealias CreateDigitizerFn =
        @convention(c) (
            CFAllocator?, UInt64, UInt32, UInt32, UInt32, UInt32, UInt32,
            Double, Double, Double, Double, Double, Bool, Bool, UInt32
        ) -> Unmanaged<CFTypeRef>?
    /// `IOHIDEventCreateDigitizerFingerEvent(allocator, ts, index, identifier,
    /// eventMask, x, y, z, tipPressure, twist, range, touch, options)`.
    typealias CreateFingerFn =
        @convention(c) (
            CFAllocator?, UInt64, UInt32, UInt32, UInt32,
            Double, Double, Double, Double, Double, Bool, Bool, UInt32
        ) -> Unmanaged<CFTypeRef>?
    typealias AppendEventFn = @convention(c) (CFTypeRef, CFTypeRef, UInt32) -> Void
    typealias TrackpadWrapFn = @convention(c) (UnsafeRawPointer) -> UnsafeMutableRawPointer?

    // Write-once on the main thread.
    nonisolated(unsafe) private static var createDigitizerFn: CreateDigitizerFn?
    nonisolated(unsafe) private static var createFingerFn: CreateFingerFn?
    nonisolated(unsafe) private static var appendEventFn: AppendEventFn?
    nonisolated(unsafe) private static var trackpadWrapFn: TrackpadWrapFn?
    nonisolated(unsafe) private static var symbolsResolved = false

    /// IOKit symbols come from the shared cache (`RTLD_DEFAULT`); the wrapper
    /// from SimulatorKit.
    private static func ensureSymbols() -> Bool {
        if symbolsResolved { return true }
        guard let kit = Simulator.kitPath.flatMap({ dlopen($0, RTLD_NOW) }) else { return false }
        let dyld = UnsafeMutableRawPointer(bitPattern: -2)
        guard let pCreateDig = dlsym(dyld, "IOHIDEventCreateDigitizerEvent"),
            let pCreateFin = dlsym(dyld, "IOHIDEventCreateDigitizerFingerEvent"),
            let pAppend = dlsym(dyld, "IOHIDEventAppendEvent"),
            let pWrap = dlsym(kit, "IndigoHIDMessageForTrackpadEventFromHIDEventRef")
        else { return false }
        createDigitizerFn = unsafeBitCast(pCreateDig, to: CreateDigitizerFn.self)
        createFingerFn = unsafeBitCast(pCreateFin, to: CreateFingerFn.self)
        appendEventFn = unsafeBitCast(pAppend, to: AppendEventFn.self)
        trackpadWrapFn = unsafeBitCast(pWrap, to: TrackpadWrapFn.self)
        symbolsResolved = true
        return true
    }
}
