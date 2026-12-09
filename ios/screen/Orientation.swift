// Derived from tddworks/baguette@3340ee2 (Apache-2.0); see ios/screen/LICENSE.

import Darwin.Mach
import Foundation
import ObjectiveC

/// Device orientation through a `GSEventTypeDeviceOrientationChanged` mach
/// message to the guest's `PurpleWorkspacePort`, and the initial interface
/// orientation through `SimulatorKit.SimDeviceScreen`.
enum Orientation {
    /// UIDeviceOrientation for each rotation (quarter turns counterclockwise):
    /// portrait, landscapeLeft, upside down, landscapeRight.
    private static let deviceOrientation: [UInt32] = [1, 3, 2, 4]

    /// Sends the orientation for `rotation` (0–3); false when it was not delivered.
    static func set(rotation: Int, device: NSObject) -> Bool {
        send(orientation: deviceOrientation[rotation & 3], lookupPort: { lookupMachPort(on: device, named: $0) }) {
            sendMachMessage($0)
        }
    }

    /// The guest's current rotation; 0 on any failure.
    static func initialRotation(device: NSObject) -> Int {
        guard let properties = screenProperties(device: device) else { return 0 }
        let selector = NSSelectorFromString("uiOrientation")
        guard properties.responds(to: selector), let method = properties.method(for: selector) else { return 0 }
        typealias Read = @convention(c) (AnyObject, Selector) -> UInt32
        switch unsafeBitCast(method, to: Read.self)(properties, selector) {
        case 1: return 0
        case 2: return 2
        case 3: return 1
        case 4: return 3
        default: return 0
        }
    }

    /// The screen size in points (`pixelSize / preferredUIScale`), when SimulatorKit reports it.
    static func points(device: NSObject) -> CGSize? {
        guard let properties = screenProperties(device: device) else { return nil }
        let sizeSelector = NSSelectorFromString("pixelSize")
        let scaleSelector = NSSelectorFromString("preferredUIScale")
        guard properties.responds(to: sizeSelector), let sizeMethod = properties.method(for: sizeSelector),
            let mode = object(properties, selector: "currentMode"),
            mode.responds(to: scaleSelector), let scaleMethod = mode.method(for: scaleSelector)
        else { return nil }
        typealias ReadSize = @convention(c) (AnyObject, Selector) -> CGSize
        typealias ReadScale = @convention(c) (AnyObject, Selector) -> Double
        let size = unsafeBitCast(sizeMethod, to: ReadSize.self)(properties, sizeSelector)
        let scale = unsafeBitCast(scaleMethod, to: ReadScale.self)(mode, scaleSelector)
        guard scale.isFinite, scale > 0, size.width > 0, size.height > 0 else { return nil }
        return CGSize(width: size.width / scale, height: size.height / scale)
    }

    private static func screenProperties(device: NSObject, screenID: UInt32 = 1) -> NSObject? {
        let allocSelector = NSSelectorFromString("alloc")
        let initSelector = NSSelectorFromString("initWithDevice:screenID:")
        guard let cls = NSClassFromString("SimulatorKit.SimDeviceScreen"),
            let alloc = class_getClassMethod(cls, allocSelector),
            let initialize = class_getInstanceMethod(cls, initSelector)
        else { return nil }
        // IMP calls do not carry ObjC's alloc/init ownership annotations.
        // Transfer the +1 allocation through init, then adopt it exactly once.
        typealias Allocate = @convention(c) (AnyClass, Selector) -> Unmanaged<NSObject>?
        guard let instance = unsafeBitCast(method_getImplementation(alloc), to: Allocate.self)(cls, allocSelector)
        else { return nil }
        typealias Initialize =
            @convention(c) (Unmanaged<NSObject>, Selector, AnyObject, UInt32) -> Unmanaged<NSObject>?
        guard
            let display = unsafeBitCast(method_getImplementation(initialize), to: Initialize.self)(
                instance, initSelector, device, screenID)?.takeRetainedValue(),
            let screen = object(display, selector: "screen")
        else { return nil }
        return object(screen, selector: "screenProperties")
    }

    private static func object(_ target: NSObject, selector name: String) -> NSObject? {
        let selector = NSSelectorFromString(name)
        guard target.responds(to: selector), let method = target.method(for: selector) else { return nil }
        typealias Read = @convention(c) (AnyObject, Selector) -> AnyObject?
        return unsafeBitCast(method, to: Read.self)(target, selector) as? NSObject
    }

    // MARK: - GSEvent message

    /// The 112-byte `PurpleWorkspacePort` message; bytes 0x08–0x0B take the port.
    static func machMessage(orientation: UInt32) -> Data {
        var bytes = [UInt8](repeating: 0, count: 112)
        write(0x13, at: 0x00, into: &bytes)  // msgh_bits
        write(108, at: 0x04, into: &bytes)  // msgh_size
        write(0x7B, at: 0x14, into: &bytes)  // msgh_id
        write(50 | 0x20000, at: 0x18, into: &bytes)  // GSEvent.type
        write(4, at: 0x48, into: &bytes)  // record_info_size
        write(orientation, at: 0x4C, into: &bytes)  // record_info_data
        return Data(bytes)
    }

    static func patched(_ data: Data, remotePort: UInt32) -> Data {
        var bytes = [UInt8](data)
        write(remotePort, at: 0x08, into: &bytes)
        return Data(bytes)
    }

    static func send(orientation: UInt32, lookupPort: (String) -> UInt32?, deliver: (Data) -> Bool) -> Bool {
        guard let port = lookupPort("PurpleWorkspacePort"), port != 0 else { return false }
        return deliver(patched(machMessage(orientation: orientation), remotePort: port))
    }

    private static func write(_ value: UInt32, at offset: Int, into bytes: inout [UInt8]) {
        var le = value.littleEndian
        withUnsafeBytes(of: &le) { src in
            for i in 0..<4 { bytes[offset + i] = src[i] }
        }
    }
}

/// A `mach_port_t` from the simulator's bootstrap namespace. The error comes
/// back +0 autoreleased, hence `AutoreleasingUnsafeMutablePointer`.
private func lookupMachPort(on device: NSObject, named name: String) -> UInt32? {
    let sel = NSSelectorFromString("lookup:error:")
    guard device.responds(to: sel) else { return nil }
    let imp = device.method(for: sel)
    typealias Lookup =
        @convention(c) (AnyObject, Selector, NSString, AutoreleasingUnsafeMutablePointer<NSError?>) -> UInt32
    var err: NSError?
    let port = unsafeBitCast(imp, to: Lookup.self)(device, sel, name as NSString, &err)
    return port == 0 ? nil : port
}

private func sendMachMessage(_ data: Data) -> Bool {
    var copy = data
    let kr: kern_return_t = copy.withUnsafeMutableBytes { raw in
        guard let base = raw.baseAddress else { return KERN_FAILURE }
        return mach_msg_send(base.assumingMemoryBound(to: mach_msg_header_t.self))
    }
    return kr == KERN_SUCCESS
}
