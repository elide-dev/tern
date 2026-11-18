import CoreGraphics
import Foundation

/// A simulator's device frame (bezel) rendered from Xcode's DeviceKit chrome bundle
/// (`<name>.devicechrome/Contents/Resources`): `chrome.json` names the slice PDFs and gives the
/// bezel thickness, all in points.
enum Chrome {
    struct Layout {
        let width: Int
        let height: Int
        let display: (x: Int, y: Int, width: Int, height: Int)
    }

    /// Renders the bezel around a `screenWidth`×`screenHeight` pixel screen at `scale` pixels per
    /// point into straight-alpha RGBA8 rows (top first) at `out`, returning the frame's layout. The
    /// slices are opaque under the screen (Simulator draws the screen over them), so the screen is
    /// cut out: where the device type's framebuffer `mask` (a PDF) shows it, else the whole display.
    static func render(
        resources: String, screenWidth: Int, screenHeight: Int, scale: Int, mask: String?, out: String
    ) -> Layout {
        let directory = URL(fileURLWithPath: resources)
        guard let data = try? Data(contentsOf: directory.appendingPathComponent("chrome.json")),
            let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
            let images = json["images"] as? [String: Any],
            let sizing = images["sizing"] as? [String: Any]
        else { fail("No readable chrome.json in \(resources).") }
        guard screenWidth > 0, screenHeight > 0, scale > 0 else { fail("The screen size and scale must be positive.") }
        func inset(_ key: String) -> CGFloat { CGFloat((sizing[key] as? NSNumber)?.doubleValue ?? 0) }
        let left = inset("leftWidth"), right = inset("rightWidth"), top = inset("topHeight"), bottom = inset("bottomHeight")
        let n = CGFloat(scale)
        let points = CGSize(width: CGFloat(screenWidth) / n + left + right, height: CGFloat(screenHeight) / n + top + bottom)
        let width = Int((points.width * n).rounded()), height = Int((points.height * n).rounded())
        guard
            let context = CGContext(
                data: nil, width: width, height: height, bitsPerComponent: 8, bytesPerRow: width * 4,
                space: CGColorSpace(name: CGColorSpace.sRGB)!,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue),
            let pixels = context.data
        else { fail("Cannot allocate a \(width)×\(height) frame.") }
        context.scaleBy(x: n, y: n)

        func page(_ name: Any?) -> CGPDFPage? {
            guard let name = name as? String, !name.isEmpty else { return nil }
            let file = directory.appendingPathComponent(name.hasSuffix(".pdf") ? name : "\(name).pdf")
            return CGPDFDocument(file as CFURL)?.page(at: 1)
        }
        func size(_ page: CGPDFPage) -> CGSize { page.getBoxRect(.mediaBox).size }
        /// Draws `page` stretched into `rect`, given in points from the frame's top-left corner. A
        /// page's drawing can spill past its box, which a 1-point edge stretched across the frame
        /// would smear over the corners, so it is clipped to the box.
        func draw(_ page: CGPDFPage, _ rect: CGRect) {
            let box = page.getBoxRect(.mediaBox)
            guard box.width > 0, box.height > 0, rect.width > 0, rect.height > 0 else { return }
            context.saveGState()
            context.translateBy(x: rect.minX, y: points.height - rect.maxY)
            context.scaleBy(x: rect.width / box.width, y: rect.height / box.height)
            context.translateBy(x: -box.minX, y: -box.minY)
            context.clip(to: box)
            context.drawPDFPage(page)
            context.restoreGState()
        }

        guard let topLeft = page(images["topLeft"]), let topRight = page(images["topRight"]),
            let bottomLeft = page(images["bottomLeft"]), let bottomRight = page(images["bottomRight"]),
            let topEdge = page(images["top"]), let bottomEdge = page(images["bottom"]),
            let leftEdge = page(images["left"]), let rightEdge = page(images["right"])
        else { fail("The chrome in \(resources) lacks a bezel slice.") }
        let W = points.width, H = points.height
        let tl = size(topLeft), tr = size(topRight), bl = size(bottomLeft), br = size(bottomRight)
        draw(topEdge, CGRect(x: tl.width, y: 0, width: W - tl.width - tr.width, height: size(topEdge).height))
        draw(bottomEdge, CGRect(x: bl.width, y: H - size(bottomEdge).height, width: W - bl.width - br.width, height: size(bottomEdge).height))
        draw(leftEdge, CGRect(x: 0, y: tl.height, width: size(leftEdge).width, height: H - tl.height - bl.height))
        draw(rightEdge, CGRect(x: W - size(rightEdge).width, y: tr.height, width: size(rightEdge).width, height: H - tr.height - br.height))
        draw(topLeft, CGRect(origin: .zero, size: tl))
        draw(topRight, CGRect(x: W - tr.width, y: 0, width: tr.width, height: tr.height))
        draw(bottomLeft, CGRect(x: 0, y: H - bl.height, width: bl.width, height: bl.height))
        draw(bottomRight, CGRect(x: W - br.width, y: H - br.height, width: br.width, height: br.height))

        // A home button sits on the bottom bezel, its top edge `offsets.normal.y` from the bottom.
        // Side buttons are drawn behind the housing and show a point at most: they are left out.
        for case let input as [String: Any] in (json["inputs"] as? [Any]) ?? [] {
            guard (input["onTop"] as? Bool) == true, input["anchor"] as? String == "bottom",
                input["align"] as? String == "center", let image = page(input["image"])
            else { continue }
            let offset = ((input["offsets"] as? [String: Any])?["normal"] as? [String: Any]) ?? [:]
            let dx = CGFloat((offset["x"] as? NSNumber)?.doubleValue ?? 0)
            let dy = CGFloat((offset["y"] as? NSNumber)?.doubleValue ?? 0)
            let s = size(image)
            draw(image, CGRect(x: (W - s.width) / 2 + dx, y: H + dy, width: s.width, height: s.height))
        }

        let rgba = pixels.bindMemory(to: UInt8.self, capacity: width * height * 4)
        let display = (x: Int((left * n).rounded()), y: Int((top * n).rounded()), width: screenWidth, height: screenHeight)
        let screen = mask.flatMap { coverage(mask: $0, width: screenWidth, height: screenHeight) }
        for y in 0..<screenHeight where display.y + y < height {
            for x in 0..<screenWidth where display.x + x < width {
                let keep = 255 - Int(screen?[y * screenWidth + x] ?? 255)
                let index = ((display.y + y) * width + display.x + x) * 4
                for channel in 0..<4 { rgba[index + channel] = UInt8((Int(rgba[index + channel]) * keep + 127) / 255) }
            }
        }

        // Straight alpha, as Tern composes frames.
        for index in stride(from: 0, to: width * height * 4, by: 4) {
            let alpha = Int(rgba[index + 3])
            guard alpha > 0, alpha < 255 else { continue }
            for channel in 0..<3 {
                rgba[index + channel] = UInt8(min(255, (Int(rgba[index + channel]) * 255 + alpha / 2) / alpha))
            }
        }
        let bytes = Data(bytes: pixels, count: width * height * 4)
        do {
            try bytes.write(to: URL(fileURLWithPath: out))
        } catch {
            fail("Cannot write \(out): \(error.localizedDescription)")
        }
        return Layout(width: width, height: height, display: display)
    }

    /// How much of each pixel of a `width`×`height` screen the framebuffer mask PDF shows (0–255),
    /// rows top first; nil when the PDF cannot be read. Which alpha marks the screen is read at a
    /// point surely on it, as `Mask` does.
    static func coverage(mask: String, width: Int, height: Int) -> [UInt8]? {
        guard let page = CGPDFDocument(URL(fileURLWithPath: mask) as CFURL)?.page(at: 1),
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
        let rgba = data.bindMemory(to: UInt8.self, capacity: width * height * 4)
        let screenOpaque = rgba[((3 * height / 4) * width + width / 2) * 4 + 3] >= 128
        return (0..<width * height).map { screenOpaque ? rgba[$0 * 4 + 3] : 255 - rgba[$0 * 4 + 3] }
    }
}
