//
//  VirtualMachine.swift
//  VirtualApple
//
//  Created by Saagar Jha on 11/20/21.
//  Updated for macOS 26 by Meysam Firouzi + ChatGPT (2025-10-01)
//

import Foundation
import Combine
import Virtualization

// MARK: - Models

struct Configuration: Codable, Equatable {
    var cpuCount: Int
    var memorySize: UInt64
    var screenWidth: Int
    var screenHeight: Int
    var screenScale: Int

    // Public, supported
    var bootIntoMacOSRecovery: Bool

    // Advanced boot options are applied through the runtime checks in BootSettings.
    var bootIntoDFU: Bool
    var haltOnPanic: Bool
    var haltInIBoot1: Bool
    var haltInIBoot2: Bool

    var debugPort: Int?
    var lastDebugPort: Int?

    var sharedDirectoryPath: String?

    // Absent keys keep the behavior of pre-library VM bundles.
    var networkEnabled: Bool?
    var audioEnabled: Bool?
    var automaticDisplayResize: Bool?
    var capturesSystemKeys: Bool?
    var sharedDirectoryEnabled: Bool?
    var sharedDirectoryReadOnly: Bool?

    var sharesFolder: Bool {
        sharedDirectoryEnabled != false && !(sharedDirectoryPath ?? "").isEmpty
    }

    static var standard: Self {
        Self(cpuCount: min(4, VZVirtualMachineConfiguration.maximumAllowedCPUCount),
             memorySize: min(4 << 30, VZVirtualMachineConfiguration.maximumAllowedMemorySize),
             screenWidth: 1280, screenHeight: 800, screenScale: 1,
             bootIntoMacOSRecovery: false, bootIntoDFU: false, haltOnPanic: false,
             haltInIBoot1: false, haltInIBoot2: false)
    }
}

struct Metadata: Codable {
    var configuration: Configuration?
    var installed = false
    var machineIdentifier: Data?
    var hardwareModel: Data?

    // Persist a stable MAC for consistent DHCP lease
    var macAddress: String?
}

struct MachineError: LocalizedError {
    let message: String
    var errorDescription: String? { message }

    init(_ message: String) { self.message = message }
}

@MainActor
final class VirtualMachine: NSObject, ObservableObject, VZVirtualMachineDelegate {
    enum Phase: String {
        case idle = "Stopped", installing = "Installing", starting = "Starting"
        case running = "Running", paused = "Paused", pausing = "Pausing"
        case resuming = "Resuming", stopping = "Stopping"
    }

    struct Event: Identifiable {
        let id = UUID()
        let date = Date()
        let message: String
        let isError: Bool
    }

    let url: URL
    var name: String { url.deletingPathExtension().lastPathComponent }
    var diskURL: URL { url.appendingPathComponent("disk.img") }
    private var auxURL: URL { url.appendingPathComponent("aux.img") }
    lazy var folderAccess = SharedFolderAccess(bundleURL: url)

    @Published private(set) var metadata: Metadata
    @Published private(set) var phase: Phase = .idle
    @Published private(set) var events: [Event] = []
    @Published private(set) var sharingProblem: String?
    @Published private(set) var resolvedFolder: URL?
    private var rejectedShare: String?
    private(set) var virtualMachine: VZVirtualMachine?
    private(set) var installProgress: Progress?
    var running: Bool { phase == .running || phase == .paused }
    var busy: Bool { phase != .idle && !running }
    var canRequestStop: Bool { phase == .running && virtualMachine?.canRequestStop == true }
    private var storedJSON: Data

    init(creatingAt url: URL) throws {
        self.url = url
        metadata = Metadata(configuration: .standard)
        storedJSON = Data()
        super.init()
        // Never delete an existing bundle when the save panel returns its URL.
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        try saveMetadata()
        record("Created virtual machine")
    }

    init(opening url: URL) throws {
        self.url = url
        let data = try Data(contentsOf: url.appendingPathComponent("metadata.json"))
        storedJSON = data
        metadata = try JSONDecoder().decode(Metadata.self, from: data)
        super.init()
        if metadata.configuration == nil { metadata.configuration = .standard }
        if metadata.installed { _ = try platformIdentity() }
        record("Opened VM configuration")
    }

    private func platformIdentity() throws -> (VZMacHardwareModel, VZMacMachineIdentifier) {
        guard let hw = metadata.hardwareModel, let id = metadata.machineIdentifier,
              let model = VZMacHardwareModel(dataRepresentation: hw),
              let identifier = VZMacMachineIdentifier(dataRepresentation: id) else {
            throw MachineError("The VM’s hardware model or machine identifier is missing or invalid.")
        }
        return (model, identifier)
    }

    func record(_ message: String, isError: Bool = false) {
        events = [Event(message: message, isError: isError)] + events.prefix(39)
    }

    func report(_ error: Error) {
        var lines: [String] = []
        var current: NSError? = error as NSError
        while let detail = current, lines.count < 4 {
            var line = "\(detail.localizedDescription)  (\(detail.domain) \(detail.code))"
            if let reason = detail.localizedFailureReason, !line.contains(reason) { line += " " + reason }
            if let help = detail.localizedRecoverySuggestion, !line.contains(help) { line += " " + help }
            if lines.contains(line) { break }
            lines.append(line)
            current = detail.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        record(lines.joined(separator: "\n"), isError: true)
    }

    private func verifyMetadata() throws {
        guard try Data(contentsOf: url.appendingPathComponent("metadata.json")) == storedJSON else {
            throw MachineError("The VM configuration changed on disk. Use Open to reload it before continuing.")
        }
    }

    private func saveMetadata() throws {
        if !storedJSON.isEmpty { try verifyMetadata() }
        let data = try JSONEncoder().encode(metadata)
        try data.write(to: url.appendingPathComponent("metadata.json"), options: .atomic)
        storedJSON = data
    }

    func updateConfiguration(_ configuration: Configuration) throws {
        guard phase == .idle else { throw MachineError("Stop the VM before changing its settings.") }
        let previous = metadata.configuration
        metadata.configuration = configuration
        do {
            try saveMetadata()
        } catch {
            metadata.configuration = previous
            throw error
        }
        record("Saved configuration")
        if previous?.sharedDirectoryPath != configuration.sharedDirectoryPath ||
            previous?.sharesFolder != configuration.sharesFolder ||
            previous?.sharedDirectoryReadOnly != configuration.sharedDirectoryReadOnly {
            rejectedShare = nil
        }
    }

    func selectFolder(_ url: URL) throws {
        guard var cfg = metadata.configuration, phase == .idle else { return }
        let permission = try folderAccess.makePermission(for: url)
        if cfg.sharedDirectoryPath != url.path { cfg.sharedDirectoryReadOnly = true }
        cfg.sharedDirectoryPath = url.path
        cfg.sharedDirectoryEnabled = true
        try updateConfiguration(cfg)
        folderAccess.store(permission)
        rejectedShare = nil
        record("Saved shared folder permission")
    }

    func removeFolder() throws {
        guard var cfg = metadata.configuration else { return }
        cfg.sharedDirectoryPath = nil
        cfg.sharedDirectoryEnabled = false
        cfg.sharedDirectoryReadOnly = nil
        try updateConfiguration(cfg)
        folderAccess.forget()
    }

    /// Check host access before presenting the installer or creating a display.
    @discardableResult
    func checkSharing(retry: Bool = false) -> Bool {
        guard phase == .idle else { return true }
        if retry { rejectedShare = nil }
        let oldProblem = sharingProblem
        let previous = resolvedFolder
        guard let cfg = metadata.configuration, cfg.sharesFolder else {
            resolvedFolder = nil
            sharingProblem = nil
            return true
        }
        do {
            resolvedFolder = try folderAccess.check(path: cfg.sharedDirectoryPath,
                                                    readOnly: cfg.sharedDirectoryReadOnly == true)
            sharingProblem = rejectedShare
            if sharingProblem == nil && (retry || oldProblem != nil || previous != resolvedFolder) {
                record("Shared folder access verified")
            }
        } catch {
            resolvedFolder = nil
            sharingProblem = error.localizedDescription
            if retry || oldProblem != sharingProblem { report(error) }
        }
        return sharingProblem == nil
    }

    /// The framework can first request access at start(), after validate() succeeds.
    /// A denied file could also be in the bundle. Keep the underlying error in Activity.
    func startupError(_ error: Error) -> Error {
        guard metadata.configuration?.sharesFolder == true else { return error }
        var current: NSError? = error as NSError
        var invalidConfiguration = false
        for _ in 0..<5 {
            guard let detail = current else { break }
            if (detail as? VZError)?.code == .invalidVirtualMachineConfiguration {
                invalidConfiguration = true
            }
            if invalidConfiguration && detail.domain == NSPOSIXErrorDomain &&
                [EPERM, EACCES].contains(Int32(clamping: detail.code)) {
                let message = "macOS denied file access. Choose the shared folder again or turn off sharing. If that doesn’t help, reopen the VM bundle."
                rejectedShare = message
                sharingProblem = message
                return NSError(domain: "VirtualApple", code: 1, userInfo: [
                    NSLocalizedDescriptionKey: message, NSUnderlyingErrorKey: error
                ])
            }
            current = detail.userInfo[NSUnderlyingErrorKey] as? NSError
        }
        return error
    }

    /// The lease must remain open until the guest stops or installation finishes.
    func sharingDevices(for cfg: Configuration) throws -> [VZDirectorySharingDeviceConfiguration] {
        guard cfg.sharesFolder else { return [] }
        let readOnly = cfg.sharedDirectoryReadOnly == true
        do {
            guard let folder = try folderAccess.open(path: cfg.sharedDirectoryPath, readOnly: readOnly) else {
                throw MachineError("Select a folder in Sharing.")
            }
            let directory = VZSharedDirectory(url: folder, readOnly: readOnly)
            let tag = VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag
            try VZVirtioFileSystemDeviceConfiguration.validateTag(tag)
            let device = VZVirtioFileSystemDeviceConfiguration(tag: tag)
            device.share = VZSingleDirectoryShare(directory: directory)
            record(readOnly ? "Prepared read-only share" : "Prepared read-write share")
            return [device]
        } catch {
            sharingProblem = error.localizedDescription
            throw error
        }
    }

    // MARK: Installation

    func install(ipsw: URL, diskSizeGiB: Int, reuseDisk: Bool) async throws {
        guard phase == .idle, !metadata.installed, ipsw.pathExtension.lowercased() == "ipsw",
              diskSizeGiB > 0, UInt64(diskSizeGiB) <= UInt64(Int64.max) >> 30 else {
            throw MachineError("Choose a macOS IPSW file and a positive disk size.")
        }
        try verifyMetadata()
        phase = .installing
        record("Started installation")
        defer {
            installProgress = nil
            finish()
        }
        let image = try await VZMacOSRestoreImage.image(from: ipsw)
        guard let reqs = image.mostFeaturefulSupportedConfiguration else {
            throw MachineError("This Mac does not support the selected restore image.")
        }
        try verifyMetadata()
        var cfg = metadata.configuration ?? .standard
        let shares = try sharingDevices(for: cfg)
        if reuseDisk {
            guard FileManager.default.fileExists(atPath: diskURL.path) else {
                throw MachineError("The existing disk is missing. Reopen the installation sheet.")
            }
        } else {
            try Data().write(to: diskURL, options: .withoutOverwriting)
            let handle = try FileHandle(forWritingTo: diskURL)
            defer { try? handle.close() }
            try handle.truncate(atOffset: UInt64(diskSizeGiB) << 30)
        }
        metadata.hardwareModel = reqs.hardwareModel.dataRepresentation
        if metadata.machineIdentifier == nil {
            metadata.machineIdentifier = VZMacMachineIdentifier().dataRepresentation
        }
        cfg.cpuCount = max(cfg.cpuCount, reqs.minimumSupportedCPUCount)
        cfg.memorySize = max(cfg.memorySize, reqs.minimumSupportedMemorySize)
        metadata.configuration = cfg
        try saveMetadata()
        let configuration = try configureDevices(cfg, installing: true, shares: shares)
        let machine = try prepare(configuration)
        let installer = VZMacOSInstaller(virtualMachine: machine, restoringFromImageAt: image.url)
        installProgress = installer.progress
        do {
            try await installer.install()
        } catch {
            throw startupError(error)
        }
        metadata.installed = true
        do { try saveMetadata() } catch {
            metadata.installed = false
            throw error
        }
        record("Finished installing macOS")
    }

    // MARK: Common hardware

    private func configureDevices(_ cfg: Configuration, installing: Bool,
                                  shares: [VZDirectorySharingDeviceConfiguration]) throws -> VZVirtualMachineConfiguration {
        let vmc = VZVirtualMachineConfiguration()
        let (model, identifier) = try platformIdentity()
        let platform = VZMacPlatformConfiguration()
        platform.hardwareModel = model
        platform.machineIdentifier = identifier
        if installing && !FileManager.default.fileExists(atPath: auxURL.path) {
            platform.auxiliaryStorage = try VZMacAuxiliaryStorage(creatingStorageAt: auxURL, hardwareModel: model)
        } else {
            guard FileManager.default.isReadableFile(atPath: auxURL.path) else {
                throw MachineError("Cannot open aux.img. Check that the VM bundle is complete.")
            }
            platform.auxiliaryStorage = VZMacAuxiliaryStorage(contentsOf: auxURL)
        }
        vmc.platform = platform
        vmc.bootLoader = VZMacOSBootLoader()
        guard cfg.cpuCount > 0, (1...2).contains(cfg.screenScale),
              (1...32768).contains(cfg.screenWidth), (1...32768).contains(cfg.screenHeight) else {
            throw MachineError("Check the CPU count and display dimensions in Hardware.")
        }
        vmc.cpuCount = cfg.cpuCount
        vmc.memorySize = cfg.memorySize
        let graphics = VZMacGraphicsDeviceConfiguration()
        graphics.displays = [VZMacGraphicsDisplayConfiguration(
            widthInPixels: cfg.screenWidth * cfg.screenScale,
            heightInPixels: cfg.screenHeight * cfg.screenScale, pixelsPerInch: 100 * cfg.screenScale)]
        vmc.graphicsDevices = [graphics]
        // Earlier macOS guests use the USB devices until they support the Mac devices.
        vmc.keyboards = [VZMacKeyboardConfiguration(), VZUSBKeyboardConfiguration()]
        vmc.pointingDevices = [VZMacTrackpadConfiguration(), VZUSBScreenCoordinatePointingDeviceConfiguration()]
        vmc.entropyDevices = [VZVirtioEntropyDeviceConfiguration()]

        if cfg.networkEnabled != false {
            let network = VZVirtioNetworkDeviceConfiguration()
            if let value = metadata.macAddress, let address = VZMACAddress(string: value) {
                network.macAddress = address
            } else {
                network.macAddress = .randomLocallyAdministered()
                metadata.macAddress = network.macAddress.string
                try saveMetadata()
            }
            network.attachment = VZNATNetworkDeviceAttachment()
            vmc.networkDevices = [network]
        }
        if cfg.audioEnabled == true {
            let sound = VZVirtioSoundDeviceConfiguration()
            let output = VZVirtioSoundDeviceOutputStreamConfiguration()
            output.sink = VZHostAudioOutputStreamSink()
            sound.streams = [output]
            vmc.audioDevices = [sound]
        }
        record("Attaching the virtual disk")
        let disk = try VZDiskImageStorageDeviceAttachment(url: diskURL, readOnly: false)
        vmc.storageDevices = [VZVirtioBlockDeviceConfiguration(attachment: disk)]

        vmc.directorySharingDevices = shares
        return vmc
    }

    private func prepare(_ vmc: VZVirtualMachineConfiguration) throws -> VZVirtualMachine {
        record("Validating VM configuration")
        // This app only performs cold starts. State restoration has additional requirements.
        do {
            try vmc.validate()
        } catch {
            guard !vmc.directorySharingDevices.isEmpty else { throw error }
            // Isolate the invalid device for the user. Never boot with a changed configuration.
            vmc.directorySharingDevices = []
            if (try? vmc.validate()) != nil {
                report(error)
                let message = "macOS rejected the shared folder. Choose it again or turn off sharing."
                rejectedShare = message
                sharingProblem = message
                throw MachineError(message)
            }
            throw error
        }
        record("Virtualization framework validated the configuration")
        let machine = VZVirtualMachine(configuration: vmc)
        virtualMachine = machine
        machine.delegate = self
        return machine
    }

    func start(skipDiagnostics: Bool = false, display: (VZVirtualMachine) -> Void) async throws {
        guard phase == .idle, metadata.installed, let cfg = metadata.configuration else { return }
        try verifyMetadata()
        let saved = BootDraft(cfg)
        let boot = skipDiagnostics ? saved.withoutDiagnostics() : saved
        if let message = boot.validationError ?? boot.compatibilityError { throw MachineError(message) }
        phase = .starting
        record("Requested startup in \(boot.mode?.rawValue ?? "macOS")")
        do {
            let shares = try sharingDevices(for: cfg)
            let vmc = try configureDevices(cfg, installing: false, shares: shares)
            let options = try boot.makeStartOptions(for: vmc)
            if skipDiagnostics { record("Skipped debugging and halts for this start only") }
            if boot.debugEnabled { record("Requested a local GDB debugger on port \(boot.port)") }
            if !boot.haltPoints.isEmpty { record("Requested halts — " + boot.haltPoints.joined(separator: ", ")) }
            let machine = try prepare(vmc)
            display(machine)
            record("Starting the virtual machine")
            try await machine.start(options: options)
            guard machine === virtualMachine else { return }
            phase = .running
            record("Virtual machine started")
        } catch {
            finish()
            throw startupError(error)
        }
    }

    func togglePause() async throws {
        guard let machine = virtualMachine, running else { return }
        let previous = phase
        let resume = phase == .paused
        phase = resume ? .resuming : .pausing
        do {
            if resume { try await machine.resume() } else { try await machine.pause() }
            guard machine === virtualMachine else { return }
            phase = resume ? .running : .paused
            record(resume ? "Resumed" : "Paused")
        } catch {
            if machine === virtualMachine { phase = previous }
            throw error
        }
    }

    func requestShutdown() throws {
        guard let machine = virtualMachine, canRequestStop else {
            throw MachineError("The guest cannot accept a shutdown request right now.")
        }
        try machine.requestStop()
        record("Asked the guest to shut down")
    }

    func stop() async throws {
        guard let machine = virtualMachine, running else { return }
        let previous = phase
        phase = .stopping
        do {
            try await machine.stop()
            if machine === virtualMachine {
                record("Powered off")
                finish()
            }
        } catch {
            if machine === virtualMachine { phase = previous }
            throw error
        }
    }

    private func finish() {
        virtualMachine?.delegate = nil
        virtualMachine = nil
        folderAccess.close()
        phase = .idle
    }

    nonisolated func guestDidStop(_ machine: VZVirtualMachine) {
        unsafelyRunOnMainActor {
            guard self.virtualMachine === machine, self.phase != .installing else { return }
            self.record("Guest shut down")
            self.finish()
        }
    }

    nonisolated func virtualMachine(_ machine: VZVirtualMachine, didStopWithError error: Error) {
        unsafelyRunOnMainActor {
            guard self.virtualMachine === machine else { return }
            self.report(self.startupError(error))
            if self.phase != .installing { self.finish() }
        }
    }
}
