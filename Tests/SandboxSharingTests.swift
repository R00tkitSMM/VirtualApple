import Foundation
import Virtualization

// Opt-in integration test. The runner signs a separate sandboxed app and supplies
// an empty directory outside its sandbox. Guests use only EFI and a single share.
@main
@MainActor
enum SandboxSharingTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() async {
        do {
            try await run()
        } catch {
            FileHandle.standardError.write(Data("FAIL \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run() async throws {
        guard CommandLine.arguments.count == 2, CommandLine.arguments[1].hasPrefix("/") else {
            throw Failure(description: "Supply an absolute path to the runner’s empty external test directory.")
        }
        let outside = URL(fileURLWithPath: CommandLine.arguments[1], isDirectory: true)
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }
        let bundle = root.appendingPathComponent("Sandbox.vmapple", isDirectory: true)
        let machine = try VirtualMachine(creatingAt: bundle)
        defer { machine.folderAccess.forget() }

        var legacy = Configuration.standard
        legacy.sharedDirectoryPath = outside.path
        try machine.updateConfiguration(legacy)
        guard !machine.checkSharing(), machine.sharingProblem?.isEmpty == false,
              machine.resolvedFolder == nil else {
            throw Failure(description: "Preflight must block the inaccessible folder before starting a VM.")
        }
        print("PASS sandbox preflight rejected the inaccessible folder")

        // Reproduce the old path-only behavior separately. Some hosts only detect
        // the problem at start, even after the configuration passed validation.
        let device = VZVirtioFileSystemDeviceConfiguration(
            tag: VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag)
        device.share = VZSingleDirectoryShare(directory: VZSharedDirectory(url: outside, readOnly: false))
        do {
            try await startAndStop(root: root, shares: [device])
            print("INFO this host accepted the unchecked legacy configuration")
        } catch let error as VZError where error.code == .invalidVirtualMachineConfiguration {
            print("INFO unchecked legacy configuration reproduced the framework rejection (\(error.localizedDescription))")
        }

        let inside = root.appendingPathComponent("Selected folder", isDirectory: true)
        try files.createDirectory(at: inside, withIntermediateDirectories: false)
        try machine.selectFolder(inside)
        // Moving the folder forces both fresh VM instances to resolve the saved
        // bookmark. Reusing the original metadata path cannot pass this check.
        let moved = root.appendingPathComponent("Moved folder", isDirectory: true)
        try files.moveItem(at: inside, to: moved)
        for readOnly in [true, false] {
            if !readOnly {
                guard var cfg = machine.metadata.configuration else {
                    throw Failure(description: "The selected folder was not saved.")
                }
                cfg.sharedDirectoryReadOnly = false
                try machine.updateConfiguration(cfg)
            }
            let reopened = try VirtualMachine(opening: bundle)
            defer { reopened.folderAccess.close() }
            guard reopened.checkSharing(), let saved = reopened.metadata.configuration,
                  saved.sharedDirectoryReadOnly == readOnly else {
                throw Failure(description: reopened.sharingProblem ?? "Failed to reopen the saved sharing mode.")
            }
            let shares = try reopened.sharingDevices(for: saved)
            guard shares.count == 1, let device = shares.first as? VZVirtioFileSystemDeviceConfiguration,
                  let share = device.share as? VZSingleDirectoryShare,
                  share.directory.url.resolvingSymlinksInPath().path == moved.resolvingSymlinksInPath().path,
                  share.directory.isReadOnly == readOnly else {
                throw Failure(description: "The device must share the renamed folder in the saved mode.")
            }
            try await startAndStop(root: root, shares: shares)
            print("PASS sandboxed EFI start and stop with a reopened \(readOnly ? "read-only" : "writable") share")
        }
    }

    private static func startAndStop(root: URL, shares: [VZDirectorySharingDeviceConfiguration]) async throws {
        let config = VZVirtualMachineConfiguration()
        config.platform = VZGenericPlatformConfiguration()
        let loader = VZEFIBootLoader()
        loader.variableStore = try VZEFIVariableStore(
            creatingVariableStoreAt: root.appendingPathComponent(UUID().uuidString), options: [])
        config.bootLoader = loader
        config.cpuCount = VZVirtualMachineConfiguration.minimumAllowedCPUCount
        config.memorySize = max(512 << 20, VZVirtualMachineConfiguration.minimumAllowedMemorySize)
        config.directorySharingDevices = shares
        try config.validate()
        let guest = VZVirtualMachine(configuration: config)
        try await guest.start()
        try await guest.stop()
    }
}
