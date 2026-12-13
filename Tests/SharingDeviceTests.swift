import Foundation
import Virtualization

// Standalone Apple silicon test. Sign the executable with com.apple.security.virtualization.
// The generic EFI platform allows real framework validation without a macOS image or a boot.
@main
@MainActor
enum SharingDeviceTests {
    private struct Failure: Error, CustomStringConvertible {
        let description: String
    }

    static func main() {
        do {
            try run()
        } catch {
            FileHandle.standardError.write(Data("FAIL \(error)\n".utf8))
            exit(EXIT_FAILURE)
        }
    }

    private static func run() throws {
        let files = FileManager.default
        let suite = "SharingDeviceTests." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw Failure(description: "Unable to create isolated preferences")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = files.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        let vmc = VZVirtualMachineConfiguration()
        vmc.platform = VZGenericPlatformConfiguration()
        let efi = VZEFIBootLoader()
        efi.variableStore = try VZEFIVariableStore(
            creatingVariableStoreAt: root.appendingPathComponent("efi"), options: [])
        vmc.bootLoader = efi
        vmc.cpuCount = 2
        vmc.memorySize = 2 << 30

        let bundle = root.appendingPathComponent("Test.vmapple", isDirectory: true)
        let machine = try VirtualMachine(creatingAt: bundle)
        machine.folderAccess = SharedFolderAccess(bundleURL: bundle, defaults: defaults)
        defer { machine.folderAccess.close() }

        func validate(_ cfg: Configuration, expectedFolder: URL? = nil, readOnly: Bool = false) throws {
            defer { machine.folderAccess.close() }
            vmc.directorySharingDevices = try machine.sharingDevices(for: cfg)
            if let expectedFolder {
                guard vmc.directorySharingDevices.count == 1,
                      let device = vmc.directorySharingDevices.first as? VZVirtioFileSystemDeviceConfiguration,
                      device.tag == VZVirtioFileSystemDeviceConfiguration.macOSGuestAutomountTag,
                      let share = device.share as? VZSingleDirectoryShare,
                      share.directory.url.resolvingSymlinksInPath().path == expectedFolder.resolvingSymlinksInPath().path,
                      share.directory.isReadOnly == readOnly else {
                    throw Failure(description: "Expected exactly one automount share with the selected path and mode")
                }
            } else if !vmc.directorySharingDevices.isEmpty {
                throw Failure(description: "Unexpected sharing device when sharing is off")
            }
            try vmc.validate()
        }

        var cfg = Configuration.standard
        try validate(cfg)
        let folder = root.appendingPathComponent("Shared folder", isDirectory: true)
        try files.createDirectory(at: folder, withIntermediateDirectories: false)
        cfg.sharedDirectoryPath = folder.path
        try validate(cfg, expectedFolder: folder)
        print("PASS framework validation without a share and with one legacy writable folder")

        try machine.selectFolder(folder)
        guard var saved = machine.metadata.configuration else {
            throw Failure(description: "Missing saved folder configuration")
        }
        machine.folderAccess = SharedFolderAccess(bundleURL: bundle, defaults: defaults)
        try validate(saved, expectedFolder: folder, readOnly: true)
        let renamed = root.appendingPathComponent("Renamed", isDirectory: true)
        try files.moveItem(at: folder, to: renamed)
        saved.sharedDirectoryReadOnly = false
        try machine.updateConfiguration(saved)
        guard machine.checkSharing(),
              machine.resolvedFolder?.resolvingSymlinksInPath().path == renamed.resolvingSymlinksInPath().path else {
            throw Failure(description: "The preflight should follow the folder's bookmark after a rename")
        }
        try validate(saved, expectedFolder: renamed)
        print("PASS framework validation with a reopened read-only bookmark and renamed writable folder")

        let unrelated = VZError(.invalidVirtualMachineConfiguration)
        _ = machine.startupError(unrelated)
        guard machine.sharingProblem == nil else {
            throw Failure(description: "A generic failure should not flag the folder")
        }
        let denied = VZError(.invalidVirtualMachineConfiguration, userInfo: [
            NSUnderlyingErrorKey: POSIXError(.EPERM)
        ])
        let failure = machine.startupError(denied)
        machine.report(failure)
        guard !machine.checkSharing(), machine.sharingProblem == failure.localizedDescription,
              machine.events.first?.message.contains(NSPOSIXErrorDomain) == true,
              machine.checkSharing(retry: true) else {
            throw Failure(description: "Late permission errors should offer recovery and preserve the original cause")
        }
        print("PASS permission errors at startup reach Sharing and Activity")

        try files.removeItem(at: renamed)
        guard !machine.checkSharing(), machine.sharingProblem?.isEmpty == false,
              machine.resolvedFolder == nil else {
            throw Failure(description: "The preflight must flag a missing share and clear its resolved path")
        }
        do {
            _ = try machine.sharingDevices(for: saved)
            throw Failure(description: "An enabled missing folder must fail before creating a sharing device")
        } catch let error as LocalizedError {
            guard error.errorDescription == machine.sharingProblem else {
                throw Failure(description: "The share error should reach the library")
            }
        }
        saved.sharedDirectoryEnabled = false
        try machine.updateConfiguration(saved)
        guard machine.checkSharing(), machine.sharingProblem == nil else {
            throw Failure(description: "Disabling sharing must clear the error and allow startup")
        }
        try validate(saved)
        _ = machine.startupError(denied)
        guard machine.sharingProblem == nil else {
            throw Failure(description: "An unrelated access error should not flag a disabled share")
        }
        print("PASS missing folder blocks startup until sharing is disabled")
    }
}
