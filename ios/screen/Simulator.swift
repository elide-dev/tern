// Derived from tddworks/baguette@3340ee2 (Apache-2.0); see ios/screen/LICENSE.

import Foundation
import ObjectiveC

/// CoreSimulator and SimulatorKit access through the Objective-C runtime.
/// Neither private framework is linked; both are loaded with `dlopen`.
enum Simulator {
    /// The Xcode developer directory: `DEVELOPER_DIR`, else `xcode-select -p`.
    static let developerDir: String = {
        if let dir = ProcessInfo.processInfo.environment["DEVELOPER_DIR"], !dir.isEmpty { return dir }
        return xcodeSelectDir() ?? "/Applications/Xcode.app/Contents/Developer"
    }()

    /// `SimulatorKit.framework/SimulatorKit` under the developer directory, at
    /// either location Xcode has used for it.
    static var kitPath: String? {
        let suffix = "SimulatorKit.framework/SimulatorKit"
        let contents = (developerDir as NSString).deletingLastPathComponent
        let candidates = [
            (developerDir as NSString).appendingPathComponent("Library/PrivateFrameworks/\(suffix)"),
            (contents as NSString).appendingPathComponent("SharedFrameworks/\(suffix)"),
        ]
        return candidates.first { FileManager.default.fileExists(atPath: $0) }
    }

    /// Loads both frameworks; false when either cannot be loaded.
    static func loadFrameworks() -> Bool {
        let coreSim = "/Library/Developer/PrivateFrameworks/CoreSimulator.framework/CoreSimulator"
        guard dlopen(coreSim, RTLD_NOW | RTLD_GLOBAL) != nil,
            let kit = kitPath, dlopen(kit, RTLD_NOW | RTLD_GLOBAL) != nil
        else { return false }
        return true
    }

    static func sharedServiceContext() -> NSObject? {
        guard let cls = NSClassFromString("SimServiceContext") else { return nil }
        let sel = NSSelectorFromString("sharedServiceContextForDeveloperDir:error:")
        var err: NSError?
        return invokeClassObjWithObjAndError(cls, sel, developerDir as NSString, &err)
    }

    static func defaultDeviceSet(context: NSObject) -> NSObject? {
        let sel = NSSelectorFromString("defaultDeviceSetWithError:")
        guard context.responds(to: sel) else { return nil }
        var err: NSError?
        return invokeObjWithError(context, sel, &err)
    }

    static func availableDevices(in set: NSObject) -> [NSObject] {
        (set.value(forKey: "availableDevices") as? [NSObject]) ?? []
    }

    /// The `SimDevice` with this UDID in the default device set.
    static func resolveDevice(udid: String, in set: NSObject) -> NSObject? {
        availableDevices(in: set).first {
            ($0.value(forKey: "UDID") as? NSUUID)?.uuidString.caseInsensitiveCompare(udid) == .orderedSame
        }
    }

    /// CoreSimulator's device state; 3 is booted.
    static func isBooted(_ device: NSObject) -> Bool {
        (device.value(forKey: "state") as? NSNumber)?.uintValue == 3
    }

    private static func xcodeSelectDir() -> String? {
        let pipe = Pipe()
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/xcode-select")
        task.arguments = ["-p"]
        task.standardOutput = pipe
        task.standardError = FileHandle.nullDevice
        do { try task.run() } catch { return nil }
        let data = pipe.fileHandleForReading.readDataToEndOfFile()
        task.waitUntilExit()
        let out = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return out.isEmpty ? nil : out
    }
}

// MARK: - Objective-C runtime thunks

func invokeObjWithError(_ target: NSObject, _ sel: Selector, _ err: inout NSError?) -> NSObject? {
    guard let imp = class_getMethodImplementation(type(of: target), sel) else { return nil }
    typealias Fn = @convention(c) (AnyObject, Selector, AutoreleasingUnsafeMutablePointer<NSError?>) -> AnyObject?
    return unsafeBitCast(imp, to: Fn.self)(target, sel, &err) as? NSObject
}

func invokeClassObjWithObjAndError(
    _ cls: AnyClass, _ sel: Selector, _ arg: AnyObject, _ err: inout NSError?
) -> NSObject? {
    guard let metaCls = object_getClass(cls), let imp = class_getMethodImplementation(metaCls, sel) else {
        return nil
    }
    typealias Fn =
        @convention(c) (AnyClass, Selector, AnyObject, AutoreleasingUnsafeMutablePointer<NSError?>) -> AnyObject?
    return unsafeBitCast(imp, to: Fn.self)(cls, sel, arg, &err) as? NSObject
}
