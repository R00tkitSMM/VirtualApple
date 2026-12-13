import Foundation

/// Keeps the host's sandbox grant local to this Mac and separate from the VM bundle.
@MainActor
final class SharedFolderAccess {
    private let defaults: UserDefaults
    private let key: String
    private var active: Lease?

    init(bundleURL: URL, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        key = "SharedFolderBookmark." + bundleURL.standardizedFileURL.path
    }

    struct Permission {
        fileprivate let path: String
        fileprivate let bookmark: Data
    }

    func makePermission(for url: URL) throws -> Permission {
        guard url.isFileURL, url.relativePath.hasPrefix("/"), !url.path.utf8.contains(0) else {
            throw FolderError("Choose a local folder using an absolute file path.")
        }
        // A read-only folder is a valid selection. The requested mode is checked on use.
        let lease = try Lease(url: url, readOnly: true)
        return try permission(lease, for: url.path)
    }

    func store(_ permission: Permission) {
        defaults.set(["path": permission.path, "bookmark": permission.bookmark], forKey: key)
    }

    func remember(_ url: URL) throws {
        store(try makePermission(for: url))
    }

    func forget() {
        defaults.removeObject(forKey: key)
    }

    func open(path: String?, readOnly: Bool) throws -> URL? {
        active = try acquire(path: path, readOnly: readOnly)
        return active?.url
    }

    func close() {
        active = nil
    }

    /// Validate a proposed setting without replacing the running VM's lease.
    func check(path: String?, readOnly: Bool) throws -> URL? {
        try acquire(path: path, readOnly: readOnly)?.url
    }

    private func acquire(path: String?, readOnly: Bool) throws -> Lease? {
        guard let path, !path.isEmpty else { return nil }
        guard path.hasPrefix("/"), !path.utf8.contains(0) else {
            throw FolderError("The shared folder path must be absolute.")
        }

        guard let record = defaults.dictionary(forKey: key), record["path"] as? String == path else {
            // Legacy bundles have only a path. Use it if the app already has access.
            return try Lease(url: URL(fileURLWithPath: path), readOnly: readOnly)
        }

        var stale = false
        guard let data = record["bookmark"] as? Data,
              let url = try? URL(resolvingBookmarkData: data,
                                 options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                 relativeTo: nil, bookmarkDataIsStale: &stale) else {
            throw FolderError("The saved permission for the shared folder at \(path) is unavailable.")
        }

        let lease = try Lease(url: url, readOnly: readOnly)
        if stale {
            // Keep the lookup path from metadata even when the folder has moved.
            store(try permission(lease, for: path))
        }
        return lease
    }

    private func permission(_ lease: Lease, for path: String) throws -> Permission {
        let data: Data
        do {
            data = try withExtendedLifetime(lease) {
                try lease.url.bookmarkData(options: .withSecurityScope,
                                           includingResourceValuesForKeys: nil, relativeTo: nil)
            }
        } catch {
            throw FolderError("Unable to save access to \(path). \(error.localizedDescription)")
        }
        return Permission(path: path, bookmark: data)
    }

    /// Each lease balances only the access it started, including on validation failure.
    private final class Lease {
        let url: URL
        private let scoped: Bool

        init(url: URL, readOnly: Bool) throws {
            self.url = url
            scoped = url.startAccessingSecurityScopedResource()

            // A plain URL may already be accessible without a security scope.
            var fresh = url
            fresh.removeAllCachedResourceValues()
            let values: URLResourceValues
            do {
                values = try fresh.resourceValues(forKeys: [
                    .isDirectoryKey, .isReadableKey, .isExecutableKey, .isWritableKey
                ])
            } catch {
                throw FolderError("Cannot open the shared folder at \(url.path). \(error.localizedDescription)")
            }
            guard values.isDirectory == true else {
                throw FolderError("The shared path \(url.path) is not a folder.")
            }
            guard values.isReadable == true, values.isExecutable == true else {
                throw FolderError("VirtualApple cannot read the shared folder at \(url.path).")
            }
            guard readOnly || values.isWritable == true else {
                throw FolderError("The shared folder at \(url.path) is not writable. Select read-only sharing.")
            }
        }

        deinit {
            if scoped { url.stopAccessingSecurityScopedResource() }
        }
    }

    private struct FolderError: LocalizedError {
        let errorDescription: String?
        var recoverySuggestion: String? { "Choose the folder again or clear it in the VM settings." }

        init(_ message: String) {
            errorDescription = message
        }
    }
}
