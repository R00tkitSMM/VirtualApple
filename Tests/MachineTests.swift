import Foundation

// Persistence only. Every bundle is synthetic, uninstalled and confined to this run's directory.
@main
@MainActor
enum MachineTests {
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

    private static func require(_ condition: Bool, _ message: String) throws {
        guard condition else { throw Failure(description: message) }
    }

    private static func expectFailure(_ message: String, _ operation: () throws -> Void) throws {
        do {
            try operation()
        } catch {
            return
        }
        throw Failure(description: message)
    }

    private static func run() throws {
        let files = FileManager.default
        let suite = "MachineTests." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw Failure(description: "Failed to create isolated preferences")
        }
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = files.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        func directory(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try files.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }
        func bookmarks() -> [String: Data] {
            (defaults.persistentDomain(forName: suite) ?? [:]).compactMapValues {
                ($0 as? [String: Any])?["bookmark"] as? Data
            }
        }
        func open(_ url: URL) throws -> VirtualMachine {
            let machine = try VirtualMachine(opening: url)
            machine.folderAccess = SharedFolderAccess(bundleURL: url, defaults: defaults)
            try require(!machine.metadata.installed && machine.phase == .idle && machine.virtualMachine == nil,
                        "A metadata-only operation must leave the VM uninstalled and stopped")
            return machine
        }
        func settings(_ machine: VirtualMachine) throws -> Configuration {
            guard let cfg = machine.metadata.configuration else {
                throw Failure(description: "Expected a configuration")
            }
            return cfg
        }

        let fresh = root.appendingPathComponent("New.vm", isDirectory: true)
        let created = try VirtualMachine(creatingAt: fresh)
        created.folderAccess = SharedFolderAccess(bundleURL: fresh, defaults: defaults)
        try require(settings(created) == .standard && !settings(created).sharesFolder,
                    "New configurations should use the defaults without a share")
        try require(settings(open(fresh)) == .standard, "New defaults did not persist")
        try require(Set(files.contentsOfDirectory(atPath: fresh.path)) == ["metadata.json"],
                    "Creating an uninstalled bundle should only write metadata")
        let empty = try directory("Without settings.vm")
        let emptyJSON = empty.appendingPathComponent("metadata.json")
        let minimal = Data(#"{"installed":false}"#.utf8)
        try minimal.write(to: emptyJSON)
        try require(settings(open(empty)) == .standard, "Missing configuration did not get defaults")
        try require(Data(contentsOf: emptyJSON) == minimal, "Opening a bundle must not rewrite its metadata")
        print("PASS new bundles and legacy bundles without configuration")

        let bundle = try directory("Legacy.vm")
        let metadataURL = bundle.appendingPathComponent("metadata.json")
        let first = try directory("Legacy share")
        let second = try directory("New share")
        let identifier = Data("synthetic identifier".utf8)
        let hardware = Data("synthetic hardware".utf8)
        let mac = "02:00:00:00:00:01"
        // Build this independently of the current Codable implementation.
        let oldConfiguration: [String: Any] = [
            "cpuCount": 2, "memorySize": 4_294_967_296, "screenWidth": 1440,
            "screenHeight": 900, "screenScale": 2, "bootIntoMacOSRecovery": true,
            "bootIntoDFU": false, "haltOnPanic": false, "haltInIBoot1": false,
            "haltInIBoot2": false, "debugPort": 50123, "sharedDirectoryPath": first.path
        ]
        let legacy = try JSONSerialization.data(withJSONObject: [
            "installed": false, "configuration": oldConfiguration,
            "machineIdentifier": identifier.base64EncodedString(),
            "hardwareModel": hardware.base64EncodedString(), "macAddress": mac
        ] as [String: Any], options: [.sortedKeys])
        try legacy.write(to: metadataURL)
        let machine = try open(bundle)
        let original = try settings(machine)
        try require(original.networkEnabled == nil && original.audioEnabled == nil &&
                    original.automaticDisplayResize == nil && original.capturesSystemKeys == nil &&
                    original.sharedDirectoryEnabled == nil &&
                    original.sharedDirectoryReadOnly == nil, "Legacy settings should not gain explicit overrides")
        try require(original.sharesFolder && original.sharedDirectoryPath == first.path,
                    "A legacy path should still enable the shared folder")
        try require(Data(contentsOf: metadataURL) == legacy && bookmarks().isEmpty,
                    "Opening the legacy bundle changed its metadata or saved permissions")
        print("PASS legacy settings and path-only sharing defaults")

        let marker = bundle.appendingPathComponent("preserve-me")
        let sentinel = Data("existing bundle".utf8)
        try sentinel.write(to: marker)
        try expectFailure("Creation unexpectedly overwrote an existing bundle") {
            _ = try VirtualMachine(creatingAt: bundle)
        }
        try require(Data(contentsOf: metadataURL) == legacy && Data(contentsOf: marker) == sentinel,
                    "Failed creation damaged the original files")
        print("PASS existing bundle protection")

        var edited = original
        edited.networkEnabled = false
        edited.audioEnabled = true
        edited.automaticDisplayResize = false
        edited.capturesSystemKeys = false
        edited.screenWidth = 1600
        try machine.updateConfiguration(edited)
        let reopened = try open(bundle)
        let saved = try settings(reopened)
        try require(saved == edited && saved.debugPort == 50123 && saved.bootIntoMacOSRecovery &&
                    saved.memorySize == 4_294_967_296 && saved.screenScale == 2, "Edited settings did not round-trip")
        try require(reopened.metadata.machineIdentifier == identifier && reopened.metadata.hardwareModel == hardware &&
                    reopened.metadata.macAddress == mac, "Editing changed the synthetic platform identifiers")
        print("PASS settings edits preserve unrelated fields and platform identity")

        try machine.selectFolder(second)
        var selected = try settings(open(bundle))
        try require(selected.sharesFolder && selected.sharedDirectoryPath == second.path &&
                    selected.sharedDirectoryReadOnly == true && bookmarks().count == 1,
                    "A new folder must start read-only and have a saved permission")
        selected.sharedDirectoryReadOnly = false
        try machine.updateConfiguration(selected)
        try machine.selectFolder(second)
        try require(settings(open(bundle)) == selected, "Reselecting the same folder lost its writable setting")
        try machine.selectFolder(first)
        selected = try settings(machine)
        try require(selected.sharedDirectoryReadOnly == true && selected.sharedDirectoryPath == first.path,
                    "Writable permission must not carry over to another folder")
        print("PASS new folders start read-only and same-folder edits persist")

        let remembered = bookmarks()
        try expectFailure("A regular file was accepted for sharing") { try machine.selectFolder(marker) }
        try require(settings(machine) == selected && settings(open(bundle)) == selected &&
                    bookmarks() == remembered, "Failed folder selection lost the previous settings or grant")
        print("PASS failed folder selection rolls back settings and permissions")

        var disabled = selected
        disabled.sharedDirectoryEnabled = false
        try machine.updateConfiguration(disabled)
        let off = try settings(open(bundle))
        try require(!off.sharesFolder && off.sharedDirectoryPath == first.path &&
                    off.sharedDirectoryReadOnly == true && bookmarks() == remembered,
                    "Turning sharing off should retain the selected folder and permission")
        try machine.removeFolder()
        let cleared = try settings(open(bundle))
        try require(!cleared.sharesFolder && cleared.sharedDirectoryEnabled == false &&
                    cleared.sharedDirectoryPath == nil && cleared.sharedDirectoryReadOnly == nil &&
                    bookmarks().isEmpty, "Clearing a share should forget its path, mode and permission")
        print("PASS turning sharing off and clearing it have distinct effects")

        try machine.selectFolder(second)
        let before = try settings(machine)
        let priorBookmarks = bookmarks()
        let external = try open(bundle)
        var changed = before
        changed.screenHeight += 1
        try external.updateConfiguration(changed)
        let externalBytes = try Data(contentsOf: metadataURL)
        try expectFailure("A stale editor overwrote a newer configuration") {
            try machine.updateConfiguration(edited)
        }
        try expectFailure("A stale editor removed the active folder") { try machine.removeFolder() }
        try require(settings(machine) == before && bookmarks() == priorBookmarks,
                    "A failed save changed local settings or permissions")
        try require(Data(contentsOf: metadataURL) == externalBytes && settings(open(bundle)) == changed,
                    "The external edit did not survive the stale save")
        try require(Data(contentsOf: marker) == sentinel && !files.fileExists(atPath: machine.diskURL.path),
                    "Persistence tests must leave unrelated files alone")
        print("PASS external metadata changes survive stale edits and attempted removal")
    }
}
