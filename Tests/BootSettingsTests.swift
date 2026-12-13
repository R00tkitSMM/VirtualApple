import Foundation
import Virtualization

// Check settings and the resulting framework objects without starting a guest or listener.
@main
@MainActor
enum BootSettingsTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() {
        do {
            try validateDrafts()
            try checkPersistence()
            try checkRuntimeOptions()
        } catch {
            FileHandle.standardError.write(Data("FAIL \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure(description: message) }
    }

    private static func requireInvalid(_ draft: BootDraft, _ context: String) throws {
        try require(draft.validationError?.isEmpty == false, "No validation message for \(context)")
        do {
            _ = try draft.applying(to: .standard)
        } catch {
            return
        }
        throw Failure(description: "Applied invalid settings for \(context)")
    }

    private static func validateDrafts() throws {
        var draft = BootDraft(.standard)
        try require(draft.mode == .normal && !draft.debugEnabled && draft.port == "5555" &&
                    !draft.haltOnPanic && !draft.haltInIBoot1 && !draft.haltInIBoot2,
                    "Unexpected default startup settings")
        try require(draft.applying(to: .standard) == .standard,
                    "The inactive default port must not add an override")
        draft.debugEnabled = true
        for port in [5555, 1, 65535] {
            draft.port = String(port)
            let saved = try draft.applying(to: .standard)
            try require(draft.validationError == nil && saved.debugPort == port && BootDraft(saved) == draft,
                        "A valid port did not round-trip: \(port)")
        }
        for invalid in ["", " ", " 12", "12 ", "0", "-1", "+1", "65536", "4.5", "1e3", "hello",
                        String(repeating: "9", count: 40)] {
            draft.port = invalid
            try requireInvalid(draft, "port '\(invalid)'")
        }
        var legacy = Configuration.standard
        legacy.debugPort = 65536
        try requireInvalid(BootDraft(legacy), "out-of-range saved port")
        var corrected = BootDraft(legacy)
        corrected.debugEnabled = false
        try require(corrected.applying(to: legacy) == .standard, "Disabling must clear an unusable legacy port")
        print("PASS boot defaults, port boundaries and invalid input")

        legacy.debugPort = nil
        legacy.bootIntoDFU = true
        legacy.bootIntoMacOSRecovery = true
        var conflict = BootDraft(legacy)
        try require(conflict.mode == nil, "Conflicting saved flags must require a choice")
        try requireInvalid(conflict, "ambiguous boot mode")
        for mode in [BootDraft.Mode.normal, .recovery, .dfu] {
            conflict.mode = mode
            let saved = try conflict.applying(to: legacy)
            try require(saved.bootIntoMacOSRecovery == (mode == .recovery) &&
                        saved.bootIntoDFU == (mode == .dfu) && BootDraft(saved).mode == mode,
                        "A mode change left conflicting startup flags")
        }
        print("PASS conflicting legacy flags and mutually exclusive boot modes")
    }

    private static func checkPersistence() throws {
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let bundle = root.appendingPathComponent("Legacy.vmapple", isDirectory: true)
        try files.createDirectory(at: bundle, withIntermediateDirectories: false)
        let metadata = bundle.appendingPathComponent("metadata.json")
        // A pre-library VM with no lastDebugPort key.
        let legacy = Data("""
        {"installed":false,"configuration":{
          "cpuCount":2,"memorySize":4294967296,"screenWidth":1440,"screenHeight":900,"screenScale":2,
          "bootIntoMacOSRecovery":false,"bootIntoDFU":true,"haltOnPanic":true,
          "haltInIBoot1":false,"haltInIBoot2":true,"debugPort":50123
        }}
        """.utf8)
        try legacy.write(to: metadata)
        func readConfiguration(_ machine: VirtualMachine) throws -> Configuration {
            guard !machine.metadata.installed, machine.phase == .idle, machine.virtualMachine == nil,
                  let cfg = machine.metadata.configuration else {
                throw Failure(description: "Expected a stopped, uninstalled VM with settings")
            }
            return cfg
        }
        let machine = try VirtualMachine(opening: bundle)
        let original = try readConfiguration(machine)
        var draft = BootDraft(original)
        let applied = try draft.applying(to: original)
        try require(draft.mode == .dfu && draft.debugEnabled && draft.port == "50123" &&
                    draft.haltOnPanic && !draft.haltInIBoot1 && draft.haltInIBoot2 &&
                    BootDraft(applied) == draft, "Legacy settings did not round-trip")
        try require(Data(contentsOf: metadata) == legacy, "Opening a legacy VM rewrote its metadata")

        // Settings in other tabs may change after the draft was created.
        var current = original
        current.sharedDirectoryPath = root.appendingPathComponent("Folder").path
        current.sharedDirectoryEnabled = true
        current.sharedDirectoryReadOnly = true
        current.networkEnabled = false
        draft.mode = .recovery
        draft.debugEnabled = false
        draft.haltOnPanic = false
        draft.haltInIBoot1 = true
        draft.haltInIBoot2 = false
        try machine.updateConfiguration(draft.applying(to: current))
        let reopened = try VirtualMachine(opening: bundle)
        let disabled = try readConfiguration(reopened)
        try require(disabled.debugPort == nil && disabled.lastDebugPort == 50123 && BootDraft(disabled) == draft,
                    "Disabled port or boot settings were lost after reopening")
        try require(disabled.sharesFolder && disabled.sharedDirectoryPath == current.sharedDirectoryPath &&
                    disabled.sharedDirectoryReadOnly == true && disabled.networkEnabled == false &&
                    disabled.screenWidth == 1440, "Applying boot settings replaced other settings")

        var enabled = BootDraft(disabled)
        enabled.debugEnabled = true
        try reopened.updateConfiguration(enabled.applying(to: disabled))
        let restored = try readConfiguration(VirtualMachine(opening: bundle))
        try require(restored.debugPort == 50123 && BootDraft(restored) == enabled,
                    "Re-enabling lost the saved custom port")
        try require(files.contentsOfDirectory(atPath: bundle.path) == ["metadata.json"],
                    "Boot settings must only affect metadata")
        print("PASS legacy settings, custom port retention and independent sharing edits across reopen")
    }

    private static func checkRuntimeOptions() throws {
        var draft = BootDraft(.standard)
        draft.mode = .recovery
        let recovery = try draft.makeStartOptions(for: VZVirtualMachineConfiguration())
        try require(recovery.startUpFromMacOSRecovery, "Recovery did not reach the macOS start options")
        draft.mode = .dfu
        draft.debugEnabled = true
        draft.port = "60243"
        draft.haltOnPanic = true
        draft.haltInIBoot1 = true
        draft.haltInIBoot2 = true
        let once = draft.withoutDiagnostics()
        try require(once.mode == .dfu && !once.hasDiagnostics && draft.hasDiagnostics && draft.port == "60243",
                    "One-time startup altered the mode or the saved settings")
        print("PASS Recovery and one-time startup without diagnostics")

        let configuration = VZVirtualMachineConfiguration()
        if let message = draft.compatibilityError {
            do {
                _ = try draft.makeStartOptions(for: configuration)
            } catch let error as MachineError where error.message == message {
                print("PASS unsupported runtime features produce an explicit error")
                return
            }
            throw Failure(description: "The framework silently ignored unsupported settings")
        }
        let options = try draft.makeStartOptions(for: configuration)
        try require(!options.startUpFromMacOSRecovery && options.value(forKey: "_forceDFU") as? Bool == true,
                    "DFU was not applied independently of Recovery")
        try require(options.value(forKey: "_stopInIBootStage1") as? Bool == true &&
                    options.value(forKey: "_stopInIBootStage2") as? Bool == true, "Missing iBoot halt")
        let panicTarget: NSObject = configuration.responds(to: NSSelectorFromString("_panicAction")) ? configuration : options
        try require(panicTarget.value(forKey: "_panicAction") as? Int == 1 &&
                    configuration.value(forKey: "_panicDevice") != nil, "Missing panic action or device")
        let debugger = configuration.value(forKey: "_debugStub") as? NSObject
        try require(debugger?.value(forKey: "port") as? Int == 60243 &&
                    debugger?.value(forKey: "listensOnAllNetworkInterfaces") as? Bool == false,
                    "Expected the selected port and a local-only debugger")
        let clean = VZVirtualMachineConfiguration()
        let cleanOptions = try once.makeStartOptions(for: clean)
        try require(cleanOptions.value(forKey: "_forceDFU") as? Bool == true &&
                    clean.value(forKey: "_debugStub") == nil && clean.value(forKey: "_panicDevice") == nil,
                    "Diagnostics leaked into the next launch")
        print("PASS DFU, panic device, iBoot flags and local-only debug configuration")
    }
}
