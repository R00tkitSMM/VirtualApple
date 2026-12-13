//
//  AppDelegate.swift
//  VirtualApple
//
//  Created by Saagar Jha on 11/20/21.
//

import Cocoa
import SwiftUI
import UniformTypeIdentifiers

extension UTType {
    static let vmApple = Self(exportedAs: "com.saagarjha.vmapple")
}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, ObservableObject, NSMenuItemValidation {
    @Published private(set) var recent: [URL] = []
    @Published private(set) var selection: URL?
    @Published private(set) var selected: VirtualMachine?
    @Published private(set) var openError: String?
    @Published var page = LibraryPage.overview
    private(set) var loaded: [URL: VirtualMachine] = [:]
    private var displays: [URL: WindowController] = [:]
    private var grants: [URL: URL] = [:]
    @Published var drafts: [URL: HardwareDraft] = [:]
    @Published var bootDrafts: [URL: BootDraft] = [:]
    private var editedVMs: Set<URL> { Set(drafts.keys).union(bootDrafts.keys) }

    func pendingPage(for url: URL) -> LibraryPage? {
        if bootDrafts[url] != nil { return .bootDebug }
        return drafts[url] == nil ? nil : .hardware
    }

    private lazy var documents = NSDocumentController.shared
    private let bookmarkKey = "RecentMachineBookmarks"
    private let selectionKey = "LastSelectedMachine"
    @Published private(set) var lastOpened = UserDefaults.standard.dictionary(forKey: "MachineOpenDates") as? [String: Date] ?? [:] {
        didSet { UserDefaults.standard.set(lastOpened, forKey: "MachineOpenDates") }
    }
    private var bookmarks: [String: Data] {
        get { UserDefaults.standard.dictionary(forKey: bookmarkKey) as? [String: Data] ?? [:] }
        set { UserDefaults.standard.set(newValue, forKey: bookmarkKey) }
    }

    private lazy var library: NSWindow = {
        let controller = NSHostingController(rootView: LibraryView(library: self))
        let window = NSWindow(contentViewController: controller)
        window.title = "VirtualApple"
        window.isReleasedWhenClosed = false
        window.setContentSize(NSSize(width: 940, height: 720))
        window.contentMinSize = NSSize(width: 800, height: 540)
        window.center()
        window.setFrameAutosaveName("VirtualApple Library")
        return window
    }()

    func applicationWillFinishLaunching(_ notification: Notification) {
        Self.setupMenu()
        refreshRecents()
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        if selection == nil { showLibrary(nil) }
    }

    func application(_ application: NSApplication, open urls: [URL]) {
        for url in urls { open(url, explicit: true) }
        showLibrary(nil)
    }

    func applicationOpenUntitledFile(_ sender: NSApplication) -> Bool {
        showLibrary(nil)
        return true
    }

    func applicationShouldHandleReopen(_ sender: NSApplication, hasVisibleWindows flag: Bool) -> Bool {
        showLibrary(nil)
        return true
    }

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        if loaded.values.contains(where: { $0.phase != .idle }) {
            showLibrary(nil)
            let alert = NSAlert()
            alert.messageText = "A virtual machine is active"
            alert.informativeText = "Shut down running VMs and wait for installations to finish before quitting."
            alert.runModal()
            return .terminateCancel
        }
        guard allowDiscard(editedVMs) else { return .terminateCancel }
        return .terminateNow
    }

    func applicationWillTerminate(_ notification: Notification) {
        for url in grants.values { url.stopAccessingSecurityScopedResource() }
    }

    @objc func showLibrary(_ sender: Any?) {
        restoreSelection()
        library.makeKeyAndOrderFront(sender)
    }

    func restoreSelection() {
        refreshRecents()
        guard selection == nil else { return }
        let last = UserDefaults.standard.string(forKey: selectionKey)
        if let url = recent.first(where: { $0.path == last }) ?? recent.first {
            open(url, restoring: true)
        }
    }

    private func refreshRecents() {
        let urls = documents.recentDocumentURLs.filter { $0.pathExtension.lowercased() == "vmapple" }
        var entries: [URL] = []
        for url in urls.map(\.standardizedFileURL) where !entries.contains(url) { entries.append(url) }
        // Keep active guests reachable even if the system's Recents list is short.
        for url in Array(displays.keys) + Array(editedVMs) + [selection].compactMap({ $0 }) where !entries.contains(url) {
            entries.append(url)
        }
        recent = entries
        for url in loaded.keys.filter({ !entries.contains($0) && loaded[$0]?.phase == .idle }) {
            loaded.removeValue(forKey: url)
            grants.removeValue(forKey: url)?.stopAccessingSecurityScopedResource()
        }
        let paths = Set(entries.map(\.path))
        bookmarks = bookmarks.filter { paths.contains($0.key) }
        lastOpened = lastOpened.filter { paths.contains($0.key) }
    }

    private func allowDiscard(_ keys: Set<URL>) -> Bool {
        guard !keys.isDisjoint(with: editedVMs) else { return true }
        let alert = NSAlert()
        alert.messageText = "Discard unsaved VM settings?"
        alert.informativeText = "Cancel to review your changes in Hardware or Boot & Debug."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Discard Changes").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return false }
        for key in keys {
            drafts.removeValue(forKey: key)
            bootDrafts.removeValue(forKey: key)
        }
        return true
    }

    @objc func clearHistory(_ sender: Any?) {
        guard allowDiscard(editedVMs) else { return }
        documents.clearRecentDocuments(sender)
        bookmarks = [:]
        UserDefaults.standard.removeObject(forKey: selectionKey)
        lastOpened = [:]
        if selected?.phase == .idle || selected == nil {
            selection = nil
            selected = nil
            openError = nil
        }
        loaded = loaded.filter { $0.value.phase != .idle }
        for key in Array(grants.keys) where loaded[key] == nil {
            grants.removeValue(forKey: key)?.stopAccessingSecurityScopedResource()
        }
        refreshRecents()
    }

    func open(_ input: URL, explicit: Bool = false, restoring: Bool = false) {
        let key = input.standardizedFileURL
        if explicit && !allowDiscard([key]) { return }
        selection = key
        page = .overview
        openError = nil
        func select(_ machine: VirtualMachine) {
            selected = machine
            UserDefaults.standard.set(key.path, forKey: selectionKey)
            if !restoring { lastOpened[key.path] = Date() }
            machine.checkSharing()
        }
        if let existing = loaded[key], !explicit || existing.phase != .idle {
            select(existing)
            return
        }
        var url = input
        var stale = false
        if !explicit, let data = bookmarks[key.path],
           let resolved = try? URL(resolvingBookmarkData: data,
                                   options: [.withSecurityScope, .withoutUI, .withoutMounting],
                                   relativeTo: nil, bookmarkDataIsStale: &stale),
           resolved.standardizedFileURL.path == key.path {
            url = resolved
        }
        let scoped = url.startAccessingSecurityScopedResource()
        do {
            let machine = try VirtualMachine(opening: url)
            if scoped {
                grants.updateValue(url, forKey: key)?.stopAccessingSecurityScopedResource()
            }
            loaded[key] = machine
            select(machine)
            if explicit || stale || bookmarks[key.path] == nil {
                bookmarks[key.path] = try? url.bookmarkData(options: .withSecurityScope)
            }
            if explicit { documents.noteNewRecentDocumentURL(url) }
        } catch {
            if scoped { url.stopAccessingSecurityScopedResource() }
            loaded.removeValue(forKey: key)
            grants.removeValue(forKey: key)?.stopAccessingSecurityScopedResource()
            selected = nil
            openError = error.localizedDescription
        }
        refreshRecents()
    }

    @objc func newDocument(_ sender: Any?) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.vmApple]
        panel.nameFieldStringValue = "macOS.vmapple"
        guard panel.runModal() == .OK, let url = panel.url else { return }
        do {
            _ = try VirtualMachine(creatingAt: url)
            open(url, explicit: true)
            showLibrary(sender)
            if selected != nil { page = .hardware }
        } catch {
            NSAlert(error: error).runModal()
        }
    }

    @objc func openDocument(_ sender: Any?) {
        let panel = NSOpenPanel()
        panel.allowedContentTypes = [.vmApple]
        panel.allowsMultipleSelection = true
        guard panel.runModal() == .OK else { return }
        application(NSApp, open: panel.urls)
    }

    @objc func run(_ sender: Any?) {
        startSelected(sender)
    }

    func startSelected(_ sender: Any?, skipDiagnostics: Bool = false) {
        guard let machine = selected, !machine.busy, library.attachedSheet == nil else { return }
        let key = machine.url.standardizedFileURL
        if let pending = pendingPage(for: key) {
            page = pending
            return
        }
        if let display = displays[key] {
            display.showWindow(self)
            return
        }
        guard machine.checkSharing() else {
            page = .sharing
            showLibrary(sender)
            return
        }
        if let id = machine.metadata.machineIdentifier,
           let active = loaded.values.first(where: {
               $0 !== machine && $0.metadata.machineIdentifier == id &&
               ($0.phase != .idle || displays[$0.url.standardizedFileURL] != nil)
           }) {
            NSAlert(error: MachineError("Shut down \(active.name) first. Both bundles have the same VM identifier.")).runModal()
            return
        }
        if !machine.metadata.installed {
            library.contentViewController?.presentAsSheet(InstallViewController(virtualMachine: machine))
            return
        }
        if let cfg = machine.metadata.configuration {
            let saved = BootDraft(cfg)
            let boot = skipDiagnostics ? saved.withoutDiagnostics() : saved
            if let message = boot.validationError ?? boot.compatibilityError {
                machine.record(message, isError: true)
                page = .bootDebug
                showLibrary(sender)
                return
            }
        }
        let display = WindowController(virtualMachine: machine)
        displays[key] = display
        display.onFinish = { [weak self, weak display] in
            guard let self, self.displays[key] === display else { return }
            self.displays.removeValue(forKey: key)
            if !self.library.isVisible && self.displays.isEmpty { self.showLibrary(nil) }
        }
        display.showWindow(self)
        display.viewController.start(skipDiagnostics: skipDiagnostics)
    }

    func manage(_ machine: VirtualMachine, _ action: @escaping @MainActor () async throws -> Void) {
        Task {
            do {
                try await action()
            } catch {
                machine.report(error)
                NSAlert(error: error).runModal()
            }
        }
    }

    @objc func stop(_ sender: Any?) {
        guard let machine = selected else { return }
        displays[machine.url.standardizedFileURL]?.viewController.stop(sender)
    }

    func validateMenuItem(_ item: NSMenuItem) -> Bool {
        switch item.action {
        case #selector(run(_:)): return selected?.phase == .idle && library.attachedSheet == nil &&
            selection.map { pendingPage(for: $0) == nil } == true
        case #selector(stop(_:)): return selected?.running == true
        default: return true
        }
    }
}

extension AppDelegate: NSMenuDelegate {
    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        for url in recent {
            let item = menu.addItem(withTitle: url.lastPathComponent, action: #selector(openRecent(_:)), keyEquivalent: "")
            item.representedObject = url
            item.target = self
            item.toolTip = url.path
        }
        if !recent.isEmpty { menu.addItem(.separator()) }
        let clear = menu.addItem(withTitle: "Clear Recent VMs", action: #selector(clearHistory(_:)), keyEquivalent: "")
        clear.target = self
        clear.isEnabled = !recent.isEmpty
    }

    @objc private func openRecent(_ item: NSMenuItem) {
        guard let url = item.representedObject as? URL else { return }
        open(url)
        showLibrary(item)
    }
}
