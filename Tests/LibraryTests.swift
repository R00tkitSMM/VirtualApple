import AppKit

// AppKit installs the first controller as its shared instance. Keep the synthetic
// URLs out of system Recent Items and control the order regardless of host settings.
@MainActor
private final class TestDocuments: NSDocumentController {
    private var urls: [URL] = []
    override var recentDocumentURLs: [URL] { urls }

    override func noteNewRecentDocumentURL(_ url: URL) {
        urls.removeAll { $0 == url }
        urls.insert(url, at: 0)
    }

    override func clearRecentDocuments(_ sender: Any?) {
        urls.removeAll()
    }
}

@main
@MainActor
enum LibraryTests {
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

    private static func run() throws {
        guard let domain = Bundle.main.bundleIdentifier, domain.hasPrefix("org.virtualapple.LibraryTests.") else {
            throw Failure(description: "Run as a standalone test bundle with Tests/run.sh.")
        }
        defer { UserDefaults.standard.removePersistentDomain(forName: domain) }
        let documents = TestDocuments()
        try require(NSDocumentController.shared === documents, "AppKit did not install the test document controller")
        let files = FileManager.default
        let root = files.temporaryDirectory.appendingPathComponent(domain, isDirectory: true)
        try files.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? files.removeItem(at: root) }

        let first = root.appendingPathComponent("First Mac.vmapple", isDirectory: true)
        let second = root.appendingPathComponent("Second Mac.vmapple", isDirectory: true)
        let urls = [first, second]
        for url in urls { _ = try VirtualMachine(creatingAt: url) }
        func contents() throws -> [Data] {
            try urls.map { try Data(contentsOf: $0.appendingPathComponent("metadata.json")) }
        }
        let original = try contents()

        let library = AppDelegate()
        library.restoreSelection()
        try require(library.selected == nil && library.recent.isEmpty, "A new library should be empty")
        for url in urls {
            library.open(url, explicit: true)
            try require(library.selected?.url == url, "Explicit open failed for \(url.lastPathComponent)")
        }
        try require(documents.recentDocumentURLs == [second, first], "Expected the second VM first in system recents")
        library.open(first)
        try require(library.selection == first && library.selected?.url == first, "Sidebar selection did not change")
        var boot = BootDraft(.standard)
        boot.mode = .recovery
        boot.debugEnabled = true
        boot.port = "60888"
        var hardware = HardwareDraft(.standard)
        hardware.audio = true
        library.bootDrafts[first] = boot
        library.drafts[first] = hardware
        library.open(second)
        try require(library.pendingPage(for: second) == nil, "A draft followed the selection to another VM")
        library.open(first)
        try require(library.bootDrafts[first] == boot && library.drafts[first] == hardware &&
                    library.pendingPage(for: first) == .bootDebug, "Switching VMs dropped pending edits")
        let fromHardware = try hardware.applying(to: boot.applying(to: .standard))
        let fromBoot = try boot.applying(to: hardware.applying(to: .standard))
        try require(fromHardware == fromBoot && fromBoot.audioEnabled == true &&
                    fromBoot.debugPort == 60888 && fromBoot.bootIntoMacOSRecovery,
                    "Hardware and Boot & Debug saves must preserve each other")
        library.bootDrafts[first] = nil
        try require(library.pendingPage(for: first) == .hardware, "Review must still surface hardware changes")
        library.drafts[first] = nil
        try require(library.pendingPage(for: first) == nil, "Revert should unblock the VM")
        print("PASS independent hardware and boot drafts, review and save order")
        let opened = library.lastOpened
        try require(Set(opened.keys) == Set(urls.map(\.path)), "Each selected VM should have an open date")
        library.applicationWillTerminate(Notification(name: NSApplication.willTerminateNotification))

        let reopened = AppDelegate()
        reopened.restoreSelection()
        try require(reopened.selection == first && reopened.selected?.url.standardizedFileURL == first.standardizedFileURL,
                    "Relaunch should restore the sidebar selection")
        try require(reopened.selected !== library.selected && reopened.selected?.phase == .idle && reopened.page == .overview,
                    "Restoration should load the overview without starting a guest")
        try require(Set(reopened.recent) == Set(urls) && reopened.recent.count == 2, "Expected both VMs exactly once")
        try require(reopened.lastOpened == opened, "Restoring the selection changed the last-opened dates")
        print("PASS restored last sidebar selection, both recent VMs and their original open dates")

        reopened.clearHistory(nil)
        try require(reopened.recent.isEmpty && reopened.selected == nil && reopened.selection == nil &&
                    documents.recentDocumentURLs.isEmpty, "Clearing history left recent VMs or a selection")
        let cleared = AppDelegate()
        try require(reopened.lastOpened.isEmpty && cleared.lastOpened.isEmpty, "Clearing history retained open dates")
        cleared.restoreSelection()
        try require(cleared.recent.isEmpty && cleared.selection == nil && cleared.selected == nil && cleared.openError == nil,
                    "Cleared history returned on relaunch")
        try require(contents() == original, "Opening or clearing history changed VM files")
        print("PASS cleared history remains empty across launches and preserves both bundles")
    }
}
