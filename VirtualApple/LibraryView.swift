import SwiftUI

enum LibraryPage: String, CaseIterable {
    case overview = "Overview", hardware = "Hardware", bootDebug = "Boot & Debug"
    case sharing = "Sharing", activity = "Activity"
}

private struct RecentStatus: View {
    @ObservedObject var machine: VirtualMachine
    let selected: Bool

    var body: some View {
        if machine.phase != .idle {
            HStack(spacing: 5) {
                Circle().fill(machine.phase == .running ? Color.green : .orange).frame(width: 7, height: 7)
                Text(machine.phase.rawValue)
            }
        } else if machine.sharingProblem != nil {
            Label("Check sharing", systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(selected ? .white : Color.orange)
        } else {
            Text(machine.metadata.installed ? "Stopped" : "Ready to install")
        }
    }
}

struct LibraryView: View {
    @ObservedObject var library: AppDelegate

    var body: some View {
        HStack(spacing: 0) {
            VStack(alignment: .leading, spacing: 12) {
                HStack {
                    Text("Recent VMs").font(.headline).foregroundStyle(.secondary)
                    Spacer()
                    Menu {
                        Button("Clear Recent VMs") { library.clearHistory(nil) }
                            .disabled(library.recent.isEmpty)
                    } label: { Image(systemName: "ellipsis.circle") }
                    .menuStyle(.borderlessButton).menuIndicator(.hidden).fixedSize()
                    .help("Clear history without deleting any VM files")
                }
                .padding(.horizontal, 18)
                .padding(.top, 22)
                if library.recent.isEmpty {
                    Text("VMs you open will appear here.").foregroundStyle(.secondary)
                        .padding(.horizontal, 18)
                    Spacer()
                } else {
                    ScrollView {
                        LazyVStack(spacing: 4) {
                            ForEach(library.recent, id: \.self) { url in
                                let selected = library.selection == url
                                Button { library.open(url) } label: {
                                    HStack(spacing: 10) {
                                        Image(systemName: "desktopcomputer")
                                            .foregroundStyle(selected ? .white : Color.accentColor)
                                            .font(.title3)
                                        VStack(alignment: .leading, spacing: 3) {
                                            Text(url.deletingPathExtension().lastPathComponent).fontWeight(.medium)
                                            Group {
                                                if let machine = library.loaded[url] {
                                                    RecentStatus(machine: machine, selected: selected)
                                                } else {
                                                    Text(url.deletingLastPathComponent().lastPathComponent)
                                                }
                                            }
                                            .font(.caption).opacity(0.85)
                                        }
                                        .lineLimit(1)
                                        Spacer(minLength: 0)
                                        if library.pendingPage(for: url) != nil {
                                            Circle().frame(width: 6, height: 6).help("Unsaved VM settings")
                                        }
                                    }
                                    .padding(.horizontal, 12).padding(.vertical, 9)
                                    .foregroundStyle(selected ? .white : Color.primary)
                                    .background(selected ? Color.accentColor : Color.clear,
                                                in: RoundedRectangle(cornerRadius: 10))
                                    .contentShape(Rectangle())
                                }
                                .buttonStyle(.plain)
                                .accessibilityAddTraits(selected ? .isSelected : [])
                                .help(url.path)
                            }
                        }.padding(.horizontal, 10)
                    }
                }
                Divider()
                HStack(spacing: 10) {
                    Button { library.newDocument(nil) } label: {
                        Label("New", systemImage: "plus").frame(maxWidth: .infinity)
                    }
                    Button { library.openDocument(nil) } label: {
                        Label("Open…", systemImage: "folder").frame(maxWidth: .infinity)
                    }
                }
                .padding(.horizontal, 12).padding(.bottom, 14)
            }
            .frame(width: 214)
            .background(.regularMaterial)
            Divider()
            if let machine = library.selected {
                MachineDetails(library: library, machine: machine)
                    .id(ObjectIdentifier(machine))
            } else if let reason = library.openError, let url = library.selection {
                ContentUnavailableView {
                    Label("Couldn’t open \(url.lastPathComponent)", systemImage: "folder.badge.questionmark")
                } description: {
                    Text(reason)
                    Text(url.path).textSelection(.enabled)
                } actions: {
                    Button("Locate VM…") { library.openDocument(nil) }.buttonStyle(.borderedProminent)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            } else {
                VStack(spacing: 16) {
                    Image(systemName: "macwindow.on.rectangle")
                        .font(.system(size: 44, weight: .medium))
                        .foregroundStyle(.linearGradient(colors: [.cyan, .blue, .indigo],
                                                         startPoint: .topLeading, endPoint: .bottomTrailing))
                    Text("VirtualApple").font(.largeTitle.bold())
                    Text("Open a .vmapple file or create a virtual Mac from a macOS restore image.")
                        .foregroundStyle(.secondary).multilineTextAlignment(.center).frame(maxWidth: 330)
                    HStack(spacing: 12) {
                        Button("New VM…", systemImage: "plus") { library.newDocument(nil) }
                        Button("Open VM…", systemImage: "folder") { library.openDocument(nil) }
                            .buttonStyle(.borderedProminent)
                    }.controlSize(.large).padding(.top, 6)
                }
                .frame(maxWidth: .infinity, maxHeight: .infinity)
            }
        }
        .frame(minWidth: 800, minHeight: 540)
        .background(Color(nsColor: .windowBackgroundColor))
    }
}

private struct MachineDetails: View {
    @ObservedObject var library: AppDelegate
    @ObservedObject var machine: VirtualMachine
    private var shareError: String? { machine.sharingProblem }
    private var resolvedPath: String? { machine.resolvedFolder?.path }
    @State private var operationError: String?
    @Environment(\.controlActiveState) private var active

    private var key: URL { machine.url.standardizedFileURL }
    private var status: String {
        if machine.phase == .idle && !machine.metadata.installed { return "Ready to install" }
        return machine.phase.rawValue
    }

    private var statusColor: Color {
        switch machine.phase {
        case .running: return .green
        case .paused: return .orange
        case .idle: return .secondary
        default: return .accentColor
        }
    }

    var body: some View {
        VStack(spacing: 0) {
            header.padding(.horizontal, 26).padding(.top, 24)
            Picker("VM details", selection: $library.page) {
                ForEach(LibraryPage.allCases, id: \.self) { Text($0.rawValue).tag($0) }
            }
            .labelsHidden().pickerStyle(.segmented)
            .padding(.horizontal, 26).padding(.vertical, 18)
            Divider()
            if let cfg = machine.metadata.configuration {
                switch library.page {
                case .hardware:
                    SettingsEditor(machine: machine, changes: $library.drafts[key]) { HardwareControls(draft: $0) }
                case .bootDebug:
                    SettingsEditor(machine: machine, changes: $library.bootDrafts[key]) { draft in
                        BootControls(draft: draft, canRunOnce: machine.metadata.installed && machine.phase == .idle &&
                                     library.pendingPage(for: key) == nil) {
                            library.startSelected(nil, skipDiagnostics: true)
                        }
                    }
                case .overview: details { overview(cfg) }
                case .sharing:
                    details {
                        if machine.phase != .idle {
                            Label("Stop the VM to edit these settings.", systemImage: "lock")
                                .foregroundStyle(.secondary)
                        }
                        sharing(cfg).disabled(machine.phase != .idle)
                    }
                case .activity: details { activity(limit: 40) }
                }
            }
        }
        .onChange(of: active) { if active == .key { machine.checkSharing() } }
        .onChange(of: library.page) { machine.checkSharing() }
        .onChange(of: machine.phase) { if machine.phase == .idle { machine.checkSharing() } }
        .alert("Couldn’t update sharing", isPresented: Binding(
            get: { operationError != nil }, set: { if !$0 { operationError = nil } }
        )) {
            Button("OK", role: .cancel) {}
        } message: { Text(operationError ?? "") }
    }

    private func details<Content: View>(@ViewBuilder content: () -> Content) -> some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 18) {
                if let pending = library.pendingPage(for: key) {
                    HStack {
                        Label("Save or revert your changes in \(pending.rawValue) before starting.", systemImage: "square.and.pencil")
                        Spacer()
                        Button("Review") { library.page = pending }
                    }
                }
                content()
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(.vertical, 22).padding(.horizontal, 26)
        }
        .id(library.page)
    }

    private var revealButton: some View {
        Button {
            NSWorkspace.shared.activateFileViewerSelecting([machine.url])
        } label: {
            Label("Show in Finder", systemImage: "folder")
        }.buttonStyle(.link).help(machine.url.path)
    }

    private var header: some View {
        HStack(spacing: 15) {
            Image(systemName: "desktopcomputer")
                .font(.system(size: 28, weight: .medium)).foregroundStyle(.white)
                .frame(width: 56, height: 56)
                .background(LinearGradient(colors: [.cyan, .blue, .indigo], startPoint: .topLeading, endPoint: .bottomTrailing),
                            in: RoundedRectangle(cornerRadius: 14))
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 10) {
                    Text(machine.name).font(.title2.bold()).lineLimit(1)
                    HStack(spacing: 5) {
                        Circle().fill(statusColor).frame(width: 7, height: 7)
                        Text(status).font(.callout).foregroundStyle(.secondary)
                    }.fixedSize()
                }
                ViewThatFits(in: .horizontal) {
                    if let date = library.lastOpened[key.path] {
                        HStack(spacing: 10) {
                            Text("Last opened \(date.formatted(date: .abbreviated, time: .shortened))")
                            Text("·")
                            revealButton
                        }
                        HStack(spacing: 10) {
                            Text("Last opened \(date.formatted(date: .numeric, time: .shortened))")
                            revealButton.labelStyle(.iconOnly)
                        }
                    }
                    revealButton
                }.font(.callout).foregroundStyle(.secondary).lineLimit(1)
            }
            Spacer(minLength: 4)
            if machine.busy {
                ProgressView().controlSize(.small)
            } else {
                if machine.running {
                    Menu {
                        Button(machine.phase == .paused ? "Resume" : "Pause") {
                            library.manage(machine) { try await machine.togglePause() }
                        }
                        Button("Request Shutdown") {
                            library.manage(machine) { try machine.requestShutdown() }
                        }.disabled(!machine.canRequestStop)
                        Divider()
                        Button("Force Stop…", role: .destructive) { library.stop(nil) }
                    } label: { Image(systemName: "ellipsis") }
                    .menuIndicator(.hidden).fixedSize().help("Power controls")
                }
                Button {
                    if shareError != nil && library.page == .sharing { chooseFolder() }
                    else { library.run(nil) }
                } label: {
                    if machine.running {
                        Label("Show", systemImage: "macwindow")
                    } else if shareError != nil {
                        Label(library.page == .sharing ? "Choose Again…" : "Fix Sharing", systemImage: "folder.badge.questionmark")
                    } else if machine.metadata.installed {
                        Label("Run", systemImage: "play.fill")
                    } else {
                        Label("Install…", systemImage: "arrow.down.circle")
                    }
                }
                .controlSize(.large).buttonStyle(.borderedProminent).fixedSize()
                .disabled(library.pendingPage(for: key) != nil)
                .help(library.pendingPage(for: key).map { "Save or revert changes in \($0.rawValue) first" } ?? "Open this VM")
            }
        }
    }

    private func metric(_ label: String, _ symbol: String, _ value: String) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Label {
                Text(label).foregroundStyle(.secondary)
            } icon: {
                Image(systemName: symbol).foregroundStyle(Color.accentColor)
            }.font(.callout)
            Text(value).font(.title3.weight(.semibold)).lineLimit(1).minimumScaleFactor(0.75)
        }.frame(maxWidth: .infinity, alignment: .leading)
    }

    private var diskSize: String {
        guard let size = try? machine.diskURL.resourceValues(forKeys: [.fileSizeKey]).fileSize else {
            return machine.metadata.installed ? "Unavailable" : "Set during installation"
        }
        return ByteCountFormatter.string(fromByteCount: Int64(size), countStyle: .memory)
    }

    @ViewBuilder private func overview(_ cfg: Configuration) -> some View {
        let boot = BootDraft(cfg)
        if let shareError {
            VStack(alignment: .leading, spacing: 10) {
                Label("Shared folder needs attention", systemImage: "exclamationmark.triangle.fill")
                    .font(.headline).foregroundStyle(.orange)
                Text(shareError).fixedSize(horizontal: false, vertical: true).textSelection(.enabled)
                HStack {
                    Button("Choose Again…", action: chooseFolder)
                    Button("Turn Off Sharing") { setSharing(false, configuration: cfg) }
                }.disabled(machine.phase != .idle)
            }
            .padding(14).frame(maxWidth: .infinity, alignment: .leading)
            .background(.orange.opacity(0.1), in: RoundedRectangle(cornerRadius: 12))
        }
        GroupBox {
            HStack(spacing: 16) {
                metric("Processor", "cpu", "\(cfg.cpuCount) \(cfg.cpuCount == 1 ? "core" : "cores")")
                Divider()
                metric("Memory", "memorychip", ByteCountFormatter.string(fromByteCount: Int64(clamping: cfg.memorySize), countStyle: .memory))
                Divider()
                metric("Display", "display", "\(cfg.screenWidth) × \(cfg.screenHeight)\(cfg.screenScale == 2 ? " @2×" : "")")
            }.padding(12)
        }
        GroupBox {
            VStack(spacing: 11) {
                HStack {
                    row("Startup", "power", boot.mode?.rawValue ?? "Choose a mode")
                    Button("Boot & Debug…") { library.page = .bootDebug }.controlSize(.small)
                }
                if let port = cfg.debugPort {
                    Divider()
                    row("Debugger", "ladybug", "localhost:\(port)")
                }
                if !boot.haltPoints.isEmpty {
                    Divider()
                    row("Halt", "pause.circle", boot.haltPoints.joined(separator: " · "))
                }
                Divider()
                row("Disk capacity", "internaldrive", diskSize)
                Divider()
                row("Network", "network", cfg.networkEnabled == false ? "Offline" : "Shared Internet (NAT)")
                Divider()
                row("Audio output", "speaker.wave.2", cfg.audioEnabled == true ? "Host speakers" : "Off")
                Divider()
                HStack {
                    row("Shared folder", "folder", shareDescription(cfg))
                    Button(shareError == nil ? "Manage…" : "Fix…") { library.page = .sharing }
                        .controlSize(.small)
                }
            }.padding(10)
        }
        activity(limit: 3)
    }

    private func row(_ label: String, _ symbol: String, _ value: String) -> some View {
        HStack(spacing: 9) {
            Image(systemName: symbol).foregroundStyle(.secondary).frame(width: 18)
            Text(label).fixedSize()
            Spacer()
            Text(value).foregroundStyle(.secondary).lineLimit(1).truncationMode(.middle)
        }
    }

    private func activity(limit: Int) -> some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Text(limit == 3 ? "Recent activity" : "This session").font(.headline)
                Spacer()
                if limit == 3 {
                    Button("View All") { library.page = .activity }.buttonStyle(.link)
                } else {
                    Button("Copy Log", systemImage: "doc.on.doc") {
                        let log = machine.events.reversed().map { "\($0.date.ISO8601Format())  \($0.message)" }.joined(separator: "\n")
                        NSPasteboard.general.clearContents()
                        NSPasteboard.general.setString(log, forType: .string)
                    }.controlSize(.small)
                }
            }
            ForEach(machine.events.prefix(limit)) { event in
                HStack(alignment: .firstTextBaseline, spacing: 10) {
                    Image(systemName: event.isError ? "exclamationmark.triangle.fill" : "checkmark.circle")
                        .foregroundStyle(event.isError ? Color.orange : Color.green)
                        .font(.system(size: 12))
                        .frame(width: 16)
                    Text(event.message).textSelection(.enabled).lineLimit(limit == 3 ? 1 : nil)
                        .truncationMode(.tail).fixedSize(horizontal: false, vertical: true)
                    Spacer()
                    Text(event.date, format: .dateTime.hour().minute().second())
                        .font(.callout).monospacedDigit().foregroundStyle(.secondary)
                }
            }
        }
    }

    private func shareDescription(_ cfg: Configuration) -> String {
        guard cfg.sharesFolder, let path = resolvedPath ?? cfg.sharedDirectoryPath else { return "Off" }
        if shareError != nil { return "Unavailable" }
        let name = URL(fileURLWithPath: path).lastPathComponent
        return name + (cfg.sharedDirectoryReadOnly == true ? " · Read only" : " · Read & write")
    }

    private func warning(_ message: String) -> some View {
        Label(message, systemImage: "exclamationmark.triangle.fill")
            .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
    }

    private func performChange(_ operation: () throws -> Void) {
        do { try operation() }
        catch {
            operationError = error.localizedDescription
            machine.report(error)
        }
        machine.checkSharing()
    }

    private func setSharing(_ enabled: Bool, configuration: Configuration) {
        var updated = configuration
        updated.sharedDirectoryEnabled = enabled
        performChange { try machine.updateConfiguration(updated) }
    }

    private func chooseFolder() {
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.prompt = "Share Folder"
        if let path = resolvedPath ?? machine.metadata.configuration?.sharedDirectoryPath, path.hasPrefix("/") {
            panel.directoryURL = URL(fileURLWithPath: path, isDirectory: true)
        }
        panel.message = "Choose one folder to share with \(machine.name). New folders start in read-only mode."
        guard panel.runModal() == .OK, let url = panel.url else { return }
        performChange { try machine.selectFolder(url) }
    }

    private func sharing(_ cfg: Configuration) -> some View {
        let hasFolder = !(cfg.sharedDirectoryPath ?? "").isEmpty
        return VStack(alignment: .leading, spacing: 16) {
            GroupBox("Shared folder") {
                VStack(alignment: .leading, spacing: 14) {
                    HStack(spacing: 12) {
                        Image(systemName: "folder.fill").font(.title).foregroundStyle(.cyan)
                        Text(hasFolder ? (resolvedPath ?? cfg.sharedDirectoryPath ?? "") : "No folder selected")
                            .textSelection(.enabled).lineLimit(3).truncationMode(.middle)
                        Spacer()
                        Button("Choose…", action: chooseFolder)
                    }
                    if hasFolder {
                        Divider()
                        HStack {
                            Text("Share with this VM")
                            Spacer()
                            Toggle("Share with this VM", isOn: Binding(
                                get: { cfg.sharesFolder },
                                set: { setSharing($0, configuration: cfg) }
                            )).toggleStyle(.switch).labelsHidden()
                        }
                        HStack {
                            Text("Guest access")
                            Spacer()
                            Picker("Guest access", selection: Binding(
                                get: { cfg.sharedDirectoryReadOnly == true },
                                set: { value in
                                    var updated = cfg
                                    updated.sharedDirectoryReadOnly = value
                                    performChange { try machine.updateConfiguration(updated) }
                                }
                            )) {
                                Text("Read only").tag(true)
                                Text("Read and write").tag(false)
                            }.labelsHidden().pickerStyle(.segmented).disabled(!cfg.sharesFolder)
                        }
                        Divider()
                        HStack {
                            Button("Remove Folder", role: .destructive) { performChange { try machine.removeFolder() } }
                            Spacer()
                            if cfg.sharesFolder && shareError == nil {
                                Label("Access verified", systemImage: "checkmark.circle")
                                    .foregroundStyle(.green).font(.callout)
                            }
                            Button("Check Again") { machine.checkSharing(retry: true) }.disabled(!cfg.sharesFolder)
                        }
                    }
                }.padding(10)
            }
            if let shareError {
                warning(shareError)
                Text("Choose the folder again to renew access, or switch off sharing to start without it.")
            }
            if cfg.sharesFolder && shareError == nil {
                Label("In macOS 13 or later, open /Volumes/My Shared Files in the guest.", systemImage: "info.circle")
                    .textSelection(.enabled)
            }
            Text("Changes are saved immediately. Turning sharing off keeps the folder selected. Removing it leaves its files on your Mac.")
                .foregroundStyle(.secondary).font(.callout)
        }
    }
}
