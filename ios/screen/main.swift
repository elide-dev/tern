// Derived from tddworks/baguette@3340ee2 (Apache-2.0); see ios/screen/LICENSE.

import Foundation

// elide-tern-ios-screen --udid <UDID> [--mask <PDF path>]
//
// Streams one booted simulator's screen on stdout and takes input as JSON
// lines on stdin. Each stdout message is `u32le n`, `u8 kind`, `n - 1`
// payload bytes: 1 hello (JSON), 2 frame (u32le width, height, rotation,
// RGB888 rows top to bottom), 3 notice (JSON `{"text":…}`).
//
// elide-tern-ios-screen --chrome <chrome Resources dir> --screen-width <px>
//   --screen-height <px> --scale <n> [--mask <PDF path>] --out <file>
//
// Renders the device frame (Chrome.swift) to <file> as straight-alpha RGBA8
// rows and prints one JSON line: {"width","height","display":{"x","y","width","height"}}.

/// Serialized stdout writes.
final class Output {
    private let lock = NSLock()

    func send(kind: UInt8, _ payload: Data) {
        let n = UInt32(payload.count + 1)
        var header = [UInt8](repeating: 0, count: 5)
        for byte in 0..<4 { header[byte] = UInt8(truncatingIfNeeded: n >> (8 * byte)) }
        header[4] = kind
        lock.lock()
        defer { lock.unlock() }
        header.withUnsafeBytes { write($0) }
        payload.withUnsafeBytes { write($0) }
    }

    func notice(_ text: String) {
        send(kind: 3, Data("{\"text\":\(jsonString(text))}".utf8))
    }

    private func write(_ buffer: UnsafeRawBufferPointer) {
        guard var base = buffer.baseAddress else { return }
        var left = buffer.count
        while left > 0 {
            let written = Darwin.write(STDOUT_FILENO, base, left)
            if written < 0 {
                if errno == EINTR { continue }
                exit(0)  // The reader is gone.
            }
            base += written
            left -= written
        }
    }
}

func jsonString(_ text: String) -> String {
    let data = try? JSONSerialization.data(withJSONObject: [text], options: [.fragmentsAllowed])
    let array = data.flatMap { String(data: $0, encoding: .utf8) } ?? "[\"\"]"
    return String(array.dropFirst().dropLast())
}

func fail(_ message: String) -> Never {
    fputs(message + "\n", stderr)
    exit(1)
}

// MARK: - arguments

var udid: String?
var maskPath: String?
var chrome: String?
var screenWidth = 0, screenHeight = 0, scale = 0
var chromeOut: String?
let usage = "Usage: elide-tern-ios-screen --udid UDID [--mask PDF]\n"
    + "       elide-tern-ios-screen --chrome DIR --screen-width PX --screen-height PX --scale N [--mask PDF] --out FILE"
var arguments = CommandLine.arguments.dropFirst().makeIterator()
while let argument = arguments.next() {
    switch argument {
    case "--udid": udid = arguments.next()
    case "--mask": maskPath = arguments.next()
    case "--chrome": chrome = arguments.next()
    case "--screen-width": screenWidth = arguments.next().flatMap { Int($0) } ?? 0
    case "--screen-height": screenHeight = arguments.next().flatMap { Int($0) } ?? 0
    case "--scale": scale = arguments.next().flatMap { Int($0) } ?? 0
    case "--out": chromeOut = arguments.next()
    default: fail(usage)
    }
}
if let chrome {
    guard let chromeOut else { fail(usage) }
    let layout = Chrome.render(
        resources: chrome, screenWidth: screenWidth, screenHeight: screenHeight, scale: scale, mask: maskPath,
        out: chromeOut)
    let d = layout.display
    print(
        "{\"width\":\(layout.width),\"height\":\(layout.height),"
            + "\"display\":{\"x\":\(d.x),\"y\":\(d.y),\"width\":\(d.width),\"height\":\(d.height)}}")
    exit(0)
}
guard let udid, !udid.isEmpty else { fail(usage) }
signal(SIGPIPE, SIG_IGN)

// MARK: - device

guard Simulator.loadFrameworks(), let serviceContext = Simulator.sharedServiceContext(),
    let deviceSet = Simulator.defaultDeviceSet(context: serviceContext)
else { fail("Xcode's simulator frameworks could not be loaded from \(Simulator.developerDir).") }
guard let device = Simulator.resolveDevice(udid: udid, in: deviceSet) else { fail("No simulator \(udid).") }
guard Simulator.isBooted(device) else { fail("Simulator \(udid) is not running.") }
guard let io = device.perform(NSSelectorFromString("io"))?.takeUnretainedValue() as? NSObject else {
    fail("The simulator did not provide a screen.")
}

let output = Output()
let points = Orientation.points(device: device) ?? CGSize(width: 1, height: 1)
let input = Input(device: device, size: points)
var rotation = Orientation.initialRotation(device: device)
let screen = Screen(
    io: io, output: output, maskPath: maskPath, rotation: rotation,
    input: (input != nil, input == nil ? "This Xcode's simulator input interface is not supported." : nil))
screen.start()

DispatchQueue.main.asyncAfter(deadline: .now() + 10) {
    if !screen.queue.sync(execute: { screen.hello }) { fail("The simulator did not provide a screen.") }
}

func finish() -> Never {
    input?.close()
    screen.queue.sync { screen.stop() }
    exit(0)
}

// MARK: - commands

@Sendable func number(_ value: Any?) -> Double? { (value as? NSNumber)?.doubleValue }

func handle(_ command: [String: Any]) {
    switch command["cmd"] as? String {
    case "stream":
        guard let width = number(command["width"]), let height = number(command["height"]),
            width.isFinite, height.isFinite
        else { return }
        screen.stream(width: Int(min(max(width, 1), 16384)), height: Int(min(max(height, 1), 16384)))
    case "mask":
        screen.setMask(on: (command["on"] as? Bool) ?? false)
    case "touch":
        guard let input, let phase = command["phase"] as? String, let x = number(command["x"]),
            let y = number(command["y"])
        else { return }
        var second: CGPoint?
        if let x2 = number(command["x2"]), let y2 = number(command["y2"]) { second = CGPoint(x: x2, y: y2) }
        input.touch(phase: phase, p1: CGPoint(x: x, y: y), p2: second)
    case "key":
        guard let input, let usage = number(command["usage"]), (0...0xFFFF).contains(usage) else { return }
        let modifiers = ((command["modifiers"] as? [Any]) ?? []).compactMap { number($0) }.filter { (0...0xFFFF).contains($0) }
        input.key(usage: UInt32(usage), modifiers: modifiers.map { UInt32($0) })
    case "button":
        guard let input, let name = command["name"] as? String else { return }
        input.button(name)
    case "rotate":
        guard let value = number(command["rotation"]), let r = Int(exactly: value), (0...3).contains(r) else { return }
        rotation = r
        if !Orientation.set(rotation: r, device: device) { output.notice("The simulator did not accept the rotation.") }
        screen.setRotation(r)
    case "close":
        finish()
    default:
        return
    }
}

Thread.detachNewThread {
    while let line = readLine(strippingNewline: true) {
        guard let data = line.data(using: .utf8),
            let command = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any]
        else { continue }
        DispatchQueue.main.async { handle(command) }
    }
    DispatchQueue.main.async { finish() }
}

dispatchMain()
