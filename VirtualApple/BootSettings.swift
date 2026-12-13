import Foundation
import Virtualization

/// The original bundle format uses two boot flags and a nil port for a disabled debugger.
struct BootDraft: Equatable {
    enum Mode: String, CaseIterable {
        case normal = "macOS", recovery = "macOS Recovery", dfu = "DFU"
    }

    var mode: Mode?
    var debugEnabled: Bool
    var port: String
    var haltOnPanic: Bool
    var haltInIBoot1: Bool
    var haltInIBoot2: Bool

    init(_ configuration: Configuration) {
        switch (configuration.bootIntoMacOSRecovery, configuration.bootIntoDFU) {
        case (false, false): mode = .normal
        case (true, false): mode = .recovery
        case (false, true): mode = .dfu
        case (true, true): mode = nil
        }
        debugEnabled = configuration.debugPort != nil
        port = String(configuration.debugPort ?? configuration.lastDebugPort ?? 5555)
        haltOnPanic = configuration.haltOnPanic
        haltInIBoot1 = configuration.haltInIBoot1
        haltInIBoot2 = configuration.haltInIBoot2
    }

    var hasDiagnostics: Bool { debugEnabled || haltOnPanic || haltInIBoot1 || haltInIBoot2 }

    func withoutDiagnostics() -> Self {
        var boot = self
        boot.debugEnabled = false
        boot.haltOnPanic = false
        boot.haltInIBoot1 = false
        boot.haltInIBoot2 = false
        return boot
    }

    private var validPort: Int? {
        guard port.allSatisfy({ $0.isASCII && $0.isNumber }),
              let number = UInt16(port), number > 0 else { return nil }
        return Int(number)
    }

    var validationError: String? {
        if mode == nil { return "Recovery and DFU are both selected. Choose one startup mode." }
        if debugEnabled && validPort == nil { return "Enter a debug port from 1 to 65535." }
        return nil
    }

    var haltPoints: [String] {
        var points: [String] = []
        if haltOnPanic { points.append("Panic") }
        if haltInIBoot1 { points.append("iBoot Stage 1") }
        if haltInIBoot2 { points.append("iBoot Stage 2") }
        return points
    }

    func applying(to configuration: Configuration) throws -> Configuration {
        if let validationError { throw MachineError(validationError) }
        var result = configuration
        result.bootIntoMacOSRecovery = mode == .recovery
        result.bootIntoDFU = mode == .dfu
        result.haltOnPanic = haltOnPanic
        result.haltInIBoot1 = haltInIBoot1
        result.haltInIBoot2 = haltInIBoot2
        result.debugPort = debugEnabled ? validPort : nil
        // Preserve a custom port when disabling debugging without enabling it in older builds.
        result.lastDebugPort = !debugEnabled && validPort != 5555 ? validPort : nil
        return result
    }
}

/// The advanced switches aren't part of the public SDK. Only touch a private
/// property when requested, and check that the framework accepted its value.
@MainActor
extension BootDraft {
    private static let debugClass = NSClassFromString("_VZGDBDebugStubConfiguration") as? NSObject.Type
    private static let panicDeviceClass = NSClassFromString("_VZPvPanicDeviceConfiguration") as? NSObject.Type

    private static func supports(_ type: NSObject.Type, _ selectors: String...) -> Bool {
        selectors.allSatisfy { type.instancesRespond(to: NSSelectorFromString($0)) }
    }

    private static var panicTarget: NSObject.Type? {
        // The panic action moved from start options to the machine configuration.
        for type: NSObject.Type in [VZVirtualMachineConfiguration.self, VZMacOSVirtualMachineStartOptions.self] {
            if supports(type, "_setPanicAction:", "_panicAction") { return type }
        }
        return nil
    }

    private var bootFlags: [(name: String, key: String)] {
        var flags: [(String, String)] = []
        if mode == .dfu { flags.append(("DFU", "forceDFU")) }
        if haltInIBoot1 { flags.append(("iBoot Stage 1", "stopInIBootStage1")) }
        if haltInIBoot2 { flags.append(("iBoot Stage 2", "stopInIBootStage2")) }
        return flags
    }

    var compatibilityError: String? {
        var unavailable: [String] = []
        for flag in bootFlags {
            let setter = "_set" + flag.key.prefix(1).uppercased() + flag.key.dropFirst() + ":"
            if !Self.supports(VZMacOSVirtualMachineStartOptions.self, setter, "_" + flag.key) {
                unavailable.append(flag.name)
            }
        }
        if haltOnPanic && (Self.panicTarget == nil || Self.panicDeviceClass == nil ||
            !Self.supports(VZVirtualMachineConfiguration.self, "_setPanicDevice:", "_panicDevice")) {
            unavailable.append("Halt on panic")
        }
        if debugEnabled {
            let hasLocalDebugger = Self.debugClass.map {
                Self.supports($0, "init", "setPort:", "port", "setListensOnAllNetworkInterfaces:", "listensOnAllNetworkInterfaces")
            } ?? false
            if !hasLocalDebugger || !Self.supports(VZVirtualMachineConfiguration.self, "_setDebugStub:", "_debugStub") {
                unavailable.append("Local debugging")
            }
        }
        guard !unavailable.isEmpty else { return nil }
        return "Unavailable on this Mac — " + unavailable.joined(separator: ", ") + ". Change these settings before starting."
    }

    func makeStartOptions(for configuration: VZVirtualMachineConfiguration) throws -> VZMacOSVirtualMachineStartOptions {
        if let message = validationError ?? compatibilityError { throw MachineError(message) }
        let options = VZMacOSVirtualMachineStartOptions()
        options.startUpFromMacOSRecovery = mode == .recovery
        for flag in bootFlags {
            options.setValue(true, forKey: flag.key)
            guard options.value(forKey: "_" + flag.key) as? Bool == true else {
                throw MachineError("macOS did not accept the requested \(flag.name) option.")
            }
        }
        if haltOnPanic {
            // A panic action without an attached panic device fails at start, even after validate().
            if configuration.value(forKey: "_panicDevice") == nil, let type = Self.panicDeviceClass {
                configuration.setValue(type.init(), forKey: "panicDevice")
            }
            let target: NSObject = Self.panicTarget == VZVirtualMachineConfiguration.self ? configuration : options
            // VirtualApple's halt action is 1. Leave the host default untouched when off.
            target.setValue(1, forKey: "panicAction")
            guard configuration.value(forKey: "_panicDevice") != nil,
                  target.value(forKey: "_panicAction") as? Int == 1 else {
                throw MachineError("macOS did not accept Halt on panic.")
            }
        }
        if debugEnabled {
            guard let port = validPort, let type = Self.debugClass else {
                throw MachineError("Check the debugger settings in Boot & Debug.")
            }
            let stub = type.init()
            stub.setValue(false, forKey: "listensOnAllNetworkInterfaces")
            stub.setValue(port, forKey: "port")
            configuration.setValue(stub, forKey: "debugStub")
            guard let installed = configuration.value(forKey: "_debugStub") as? NSObject,
                  installed.value(forKey: "port") as? Int == port,
                  installed.value(forKey: "listensOnAllNetworkInterfaces") as? Bool == false else {
                throw MachineError("macOS did not accept local debugging on port \(port).")
            }
        }
        return options
    }
}
