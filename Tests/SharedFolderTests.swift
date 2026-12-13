import Foundation

// Standalone host-side tests. No VM bundle or Virtualization framework is needed.
@main
@MainActor
enum SharedFolderTests {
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

    private static func expectFolderError(_ test: String, _ operation: () throws -> Void) throws {
        do {
            try operation()
        } catch let error as LocalizedError {
            try require(error.errorDescription?.isEmpty == false, "\(test) needs a description")
            try require(error.recoverySuggestion?.isEmpty == false, "\(test) needs a recovery suggestion")
            return
        }
        throw Failure(description: "\(test) should reject the selection")
    }

    private static func run() throws {
        let files = FileManager.default
        let suite = "SharedFolderTests." + UUID().uuidString
        guard let defaults = UserDefaults(suiteName: suite) else {
            throw Failure(description: "Unable to open isolated defaults")
        }
        defer { defaults.removePersistentDomain(forName: suite) }

        let root = files.temporaryDirectory.appendingPathComponent(suite, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        func folder(_ name: String) throws -> URL {
            let url = root.appendingPathComponent(name, isDirectory: true)
            try files.createDirectory(at: url, withIntermediateDirectories: false)
            return url
        }
        func savedRecords() -> [String: Any] {
            defaults.persistentDomain(forName: suite) ?? [:]
        }
        func sameFolder(_ actual: URL?, _ expected: URL) -> Bool {
            actual?.resolvingSymlinksInPath().path == expected.resolvingSymlinksInPath().path
        }

        let owner = root.appendingPathComponent("owner-a")
        let access = SharedFolderAccess(bundleURL: owner, defaults: defaults)
        defer { access.close() }
        let first = try folder("Selected folder 🐈")
        let second = try folder("Other folder")

        try require(access.open(path: nil, readOnly: false) == nil, "Missing path should disable sharing")
        try require(access.check(path: "", readOnly: true) == nil, "Empty path should disable sharing")
        try expectFolderError("relative path") { _ = try access.open(path: "relative", readOnly: true) }
        try expectFolderError("embedded NUL") { _ = try access.check(path: first.path + "\0", readOnly: true) }
        try expectFolderError("non-file URL") { try access.remember(URL(string: "https://example.invalid/")!) }
        print("PASS optional and malformed paths")

        let file = root.appendingPathComponent("plain-file")
        try Data().write(to: file)
        try expectFolderError("file selection") { try access.remember(file) }
        try expectFolderError("file path") { _ = try access.open(path: file.path, readOnly: false) }
        let deleted = try folder("Removed")
        try files.removeItem(at: deleted)
        try expectFolderError("deleted folder") { _ = try access.check(path: deleted.path, readOnly: true) }
        try require(savedRecords().isEmpty, "Invalid selections should not persist a grant")
        print("PASS ordinary files and deleted folders")

        let active = try access.open(path: first.path, readOnly: false)
        try require(sameFolder(active, first), "Legacy path selected the wrong folder")
        try require(sameFolder(access.check(path: second.path, readOnly: true), second), "Alternate check failed")
        try expectFolderError("failed temporary check") { _ = try access.check(path: file.path, readOnly: true) }
        try require(savedRecords().isEmpty, "Legacy checks should not persist a grant")
        access.close()
        access.close()
        print("PASS legacy paths, temporary checks and repeated close")

        let readOnly = try folder("Read-only")
        try files.setAttributes([.posixPermissions: 0o500], ofItemAtPath: readOnly.path)
        defer { try? files.setAttributes([.posixPermissions: 0o700], ofItemAtPath: readOnly.path) }
        try require(sameFolder(access.check(path: readOnly.path, readOnly: true), readOnly),
                    "Read-only sharing should accept a searchable, readable directory")
        try expectFolderError("writable share of read-only directory") {
            _ = try access.open(path: readOnly.path, readOnly: false)
        }
        try access.remember(readOnly)
        try require(sameFolder(access.open(path: readOnly.path, readOnly: true), readOnly),
                    "A read-only folder should remain selectable after saving")
        try expectFolderError("writable check of saved read-only folder") {
            _ = try access.check(path: readOnly.path, readOnly: false)
        }
        try require(access.open(path: "", readOnly: false) == nil, "Empty path should release the share")
        access.forget()
        print("PASS read-only and writable modes")

        try access.remember(first)
        guard savedRecords().count == 1, let key = savedRecords().keys.first,
              var record = defaults.dictionary(forKey: key),
              let data = record["bookmark"] as? Data, !data.isEmpty else {
            throw Failure(description: "Missing saved folder bookmark")
        }
        let reopened = SharedFolderAccess(bundleURL: owner, defaults: defaults)
        defer { reopened.close() }
        try require(sameFolder(reopened.open(path: first.path, readOnly: false), first), "Bookmark did not reopen")
        try require(sameFolder(reopened.check(path: second.path, readOnly: false), second),
                    "A saved bookmark must not override a different path")
        try expectFolderError("replacing a saved folder with a file") { try access.remember(file) }
        try require(defaults.dictionary(forKey: key)?["bookmark"] as? Data == data, "Lost previous bookmark")
        reopened.close()
        print("PASS saved selection, reopening and path matching")

        let other = SharedFolderAccess(bundleURL: root.appendingPathComponent("owner-b"), defaults: defaults)
        try other.remember(second)
        try require(savedRecords().count == 2, "Different owners must use different records")
        other.forget()
        try require(savedRecords().count == 1 && savedRecords()[key] != nil, "Forget affected another owner")
        print("PASS per-owner isolation and forget")

        record["bookmark"] = Data("invalid bookmark".utf8)
        defaults.set(record, forKey: key)
        try expectFolderError("corrupt bookmark") { _ = try reopened.open(path: first.path, readOnly: true) }
        try require(sameFolder(reopened.check(path: second.path, readOnly: true), second),
                    "A corrupt bookmark should not affect a different path")
        print("PASS corrupt bookmark recovery")

        try access.remember(first)
        guard let original = defaults.dictionary(forKey: key)?["bookmark"] as? Data else {
            throw Failure(description: "Reselecting a folder did not repair its bookmark")
        }
        let moved = root.appendingPathComponent("Moved folder", isDirectory: true)
        try files.moveItem(at: first, to: moved)
        var stale = false
        _ = try URL(resolvingBookmarkData: original, options: [.withSecurityScope, .withoutUI, .withoutMounting],
                    relativeTo: nil, bookmarkDataIsStale: &stale)
        try require(sameFolder(reopened.open(path: first.path, readOnly: true), moved),
                    "Saved permission did not follow the renamed folder")
        reopened.close()
        if stale {
            guard let renewed = defaults.dictionary(forKey: key)?["bookmark"] as? Data else {
                throw Failure(description: "Stale bookmark was discarded")
            }
            try require(renewed != original, "Stale bookmark was not renewed")
            print("PASS stale bookmark renewal")
        }
        try require(sameFolder(access.check(path: first.path, readOnly: true), moved),
                    "Refreshed permission lost the original metadata path")
        try files.removeItem(at: moved)
        try expectFolderError("removed bookmarked folder") {
            _ = try reopened.open(path: first.path, readOnly: true)
        }
        access.forget()
        try require(savedRecords().isEmpty, "Forget should remove the final record")
        print("PASS bookmark rename, repeated resolution and removal")
    }
}
