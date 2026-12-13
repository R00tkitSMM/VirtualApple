//
//  ConfigurationViewController.swift
//  VirtualApple
//
//  Created by Saagar Jha on 11/20/21.
//  Updated by Meysam Firouzi & ChatGPT on 2025-10-01
//

import AppKit
import SwiftUI
import Virtualization

protocol SettingsDraft: Equatable {
    init(_ configuration: Configuration)
    var validationError: String? { get }
    func applying(to configuration: Configuration) throws -> Configuration
}

extension BootDraft: SettingsDraft {}

@MainActor
struct SettingsEditor<Draft: SettingsDraft, Controls: View>: View {
    @ObservedObject var machine: VirtualMachine
    @Binding var changes: Draft?
    let controls: (Binding<Draft>) -> Controls
    @State private var saveError: String?

    var body: some View {
        if let configuration = machine.metadata.configuration {
            let saved = Draft(configuration)
            let draft = changes ?? saved
            let modified = draft != saved

            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        controls(Binding(
                            get: { changes ?? saved },
                            set: { changes = $0 == saved ? nil : $0 }
                        ))
                        .disabled(machine.phase != .idle)
                    }
                    .padding(.horizontal, 26).padding(.vertical, 18)
                }
                Divider()
                HStack {
                    if machine.phase != .idle {
                        Label("Stop the VM to edit these settings.", systemImage: "lock")
                            .foregroundStyle(.secondary)
                    } else if let message = draft.validationError {
                        Label(message, systemImage: "exclamationmark.triangle")
                            .foregroundStyle(.red)
                            .font(.callout)
                            .fixedSize(horizontal: false, vertical: true)
                    } else if modified {
                        Text("Unsaved changes")
                            .font(.callout).foregroundStyle(.secondary)
                    }
                    Spacer()
                    if machine.phase == .idle {
                        Button("Revert") { changes = nil }
                            .disabled(!modified)
                        Button("Save Changes") { save(draft) }
                            .keyboardShortcut("s", modifiers: .command)
                            .buttonStyle(.borderedProminent)
                            .disabled(!modified || draft.validationError != nil)
                    }
                }
                .padding(.horizontal, 26).padding(.vertical, 12)
            }
            .alert("Couldn’t save VM settings", isPresented: Binding(
                get: { saveError != nil },
                set: { if !$0 { saveError = nil } }
            )) {
                Button("OK", role: .cancel) {}
            } message: {
                Text(saveError ?? "")
            }
        }
    }

    private func save(_ draft: Draft) {
        // Only merge this tab's fields. Other tabs may have saved in the meantime.
        guard let current = machine.metadata.configuration else { return }
        do {
            try machine.updateConfiguration(draft.applying(to: current))
            changes = nil
        } catch {
            machine.report(error)
            saveError = error.localizedDescription
        }
    }
}

struct HardwareDraft: SettingsDraft {
    static let gibibyte: UInt64 = 1 << 30
    static let cpuRange = VZVirtualMachineConfiguration.minimumAllowedCPUCount...min(
        VZVirtualMachineConfiguration.maximumAllowedCPUCount, ProcessInfo.processInfo.activeProcessorCount
    )
    static let memoryRange = VZVirtualMachineConfiguration.minimumAllowedMemorySize...min(
        VZVirtualMachineConfiguration.maximumAllowedMemorySize, ProcessInfo.processInfo.physicalMemory
    )

    var cpus: Int
    var memory: UInt64
    var width: String
    var height: String
    var retina: Bool
    var resize: Bool
    var systemKeys: Bool
    var network: Bool
    var audio: Bool

    init(_ configuration: Configuration) {
        cpus = configuration.cpuCount
        memory = configuration.memorySize
        width = String(configuration.screenWidth)
        height = String(configuration.screenHeight)
        retina = configuration.screenScale > 1
        resize = configuration.automaticDisplayResize ?? true
        systemKeys = configuration.capturesSystemKeys ?? true
        network = configuration.networkEnabled ?? true
        audio = configuration.audioEnabled ?? false
    }

    var scale: Int { retina ? 2 : 1 }

    var pixels: (width: Int, height: Int)? {
        guard let w = Int(width), let h = Int(height),
              (1...32768).contains(w), (1...32768).contains(h) else { return nil }
        return (w * scale, h * scale)
    }

    var validationError: String? {
        guard Self.cpuRange.contains(cpus) else {
            return "Choose a CPU count supported by this Mac."
        }
        guard Self.memoryRange.contains(memory), memory.isMultiple(of: 1 << 20) else {
            return "Choose a memory size supported by this Mac."
        }
        guard pixels != nil else {
            return "Enter a width and height from 1 to 32768 whole points."
        }
        return nil
    }

    func applying(to configuration: Configuration) throws -> Configuration {
        if let message = validationError { throw MachineError(message) }
        guard let width = Int(width), let height = Int(height) else {
            throw MachineError("Enter a valid display size.")
        }
        var result = configuration
        result.cpuCount = cpus
        result.memorySize = memory
        result.screenWidth = width
        result.screenHeight = height
        result.screenScale = scale
        result.automaticDisplayResize = resize
        result.capturesSystemKeys = systemKeys
        result.networkEnabled = network
        result.audioEnabled = audio
        return result
    }
}

struct BootControls: View {
    @Binding var draft: BootDraft
    let canRunOnce: Bool
    let runOnce: () -> Void

    var body: some View {
        GroupBox("Startup") {
            HStack {
                Label("Boot into", systemImage: "power")
                Spacer()
                Picker("Boot into", selection: $draft.mode) {
                    if draft.mode == nil {
                        Text("Choose…").tag(nil as BootDraft.Mode?)
                    }
                    ForEach(BootDraft.Mode.allCases, id: \.self) { mode in
                        Text(mode.rawValue).tag(Optional(mode))
                    }
                }
                .pickerStyle(.segmented).labelsHidden().fixedSize()
            }
            .padding(8)
        }

        GroupBox("Debugger") {
            VStack(spacing: 10) {
                switchRow("Enable Debug", isOn: $draft.debugEnabled)
                Divider()
                HStack(spacing: 8) {
                    Text("Debug port")
                    Spacer()
                    Text("localhost").font(.callout.monospaced()).foregroundStyle(.secondary)
                    TextField("5555", text: $draft.port)
                        .accessibilityLabel("Debug port")
                        .monospacedDigit().frame(width: 82)
                        .disabled(!draft.debugEnabled)
                }
            }.padding(8)
        }

        if draft.debugEnabled {
            GroupBox("Entitlement bypass injector") {
                VStack(alignment: .leading, spacing: 10) {
                    Text("The debug port needs private virtualization permissions. Run the first command once in Terminal before starting the VM; it keeps running and injects the bypass into the Virtualization service.")
                        .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                    if let command = InjectorCommands.injector {
                        commandRow("Terminal", command)
                    } else {
                        Text("The injector is not in this build. Rebuild the app.")
                            .font(.callout).foregroundStyle(.orange)
                    }
                    commandRow("lldb", InjectorCommands.lldb(port: Int(draft.port) ?? 5555))
                }.padding(8)
            }
        }

        GroupBox("Halt conditions") {
            VStack(spacing: 10) {
                switchRow("Halt on panic", isOn: $draft.haltOnPanic)
                Divider()
                switchRow("Halt in iBoot Stage 1", isOn: $draft.haltInIBoot1)
                Divider()
                switchRow("Halt in iBoot Stage 2", isOn: $draft.haltInIBoot2)
            }.padding(8)
        }

        if let error = draft.compatibilityError {
            Label(error, systemImage: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange).fixedSize(horizontal: false, vertical: true)
        } else if draft.hasDiagnostics {
            Label("macOS may refuse to start with debugging or halts enabled. These options can require private virtualization permissions.", systemImage: "exclamationmark.triangle")
                .font(.callout).fixedSize(horizontal: false, vertical: true)
        } else {
            Label("DFU, debugging and halts use private macOS features. Support varies by host and guest. These settings apply at startup after installation.", systemImage: "info.circle")
                .font(.callout).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
        }
        if draft.hasDiagnostics && canRunOnce {
            HStack(spacing: 10) {
                Button("Run Once Without Debugging", action: runOnce)
                Text("Skips all halts and keeps your saved settings.")
                    .font(.callout).foregroundStyle(.secondary)
            }
        }
    }
}

/// Terminal commands for the injector and for lldb, with the app bundle's real paths filled in.
enum InjectorCommands {
    private static let resources = Bundle.main.bundleURL.appendingPathComponent("Contents/Resources").path

    static var injector: String? {
        let directory = resources
        guard FileManager.default.fileExists(atPath: directory + "/library_injector") else { return nil }
        return "sudo \(quote(directory + "/library_injector")) \(quote(directory + "/libentitlement_bypass.dylib"))" +
            " /System/Library/Frameworks/Virtualization.framework/Versions/A/XPCServices/com.apple.Virtualization.VirtualMachine.xpc"
    }

    static func lldb(port: Int) -> String {
        "gdb-remote 127.0.0.1:\(port)"
    }

    private static func quote(_ path: String) -> String {
        let plain = path.allSatisfy { $0.isLetter || $0.isNumber || "/._-".contains($0) }
        return plain ? path : "'" + path.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }
}

private func commandRow(_ title: String, _ command: String) -> some View {
    HStack(alignment: .firstTextBaseline, spacing: 8) {
        Text(title).foregroundStyle(.secondary)
        Text(command).font(.callout.monospaced()).textSelection(.enabled)
            .frame(maxWidth: .infinity, alignment: .leading)
        Button("Copy") { NSPasteboard.general.setString(command, forType: .string) }
            .controlSize(.small)
    }
}

private func switchRow(_ title: LocalizedStringKey, isOn: Binding<Bool>) -> some View {
    HStack {
        Text(title)
        Spacer()
        Toggle(title, isOn: isOn).labelsHidden().toggleStyle(.switch)
    }
}

struct HardwareControls: View {
    @Binding var draft: HardwareDraft

    var body: some View {
        GroupBox("Processors and Memory") {
            VStack(spacing: 10) {
                resourceSlider("CPU cores", value: $draft.cpus, range: HardwareDraft.cpuRange)
                Divider()
                let unit = HardwareDraft.gibibyte
                let limits = HardwareDraft.memoryRange
                let lower = Int((limits.lowerBound + unit - 1) / unit)
                let upper = Int(limits.upperBound / unit)
                resourceSlider("Memory", value: Binding(
                    get: { Int(draft.memory / unit) },
                    set: { draft.memory = UInt64($0) * unit }
                ), range: lower...upper, readout: ByteCountFormatter.string(
                    fromByteCount: Int64(clamping: draft.memory), countStyle: .memory
                ))
            }
            .padding(8)
        }

        GroupBox("Display") {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Text("Size in points")
                    Menu("Presets") {
                        ForEach([1280, 1440, 1600, 1920, 2560], id: \.self) { width in
                            let height = width <= 1440 ? width * 10 / 16 : width * 9 / 16
                            Button("\(width) × \(height)") {
                                draft.width = String(width)
                                draft.height = String(height)
                            }
                        }
                    }
                    .fixedSize()
                    Spacer()
                    TextField("Width", text: $draft.width)
                        .accessibilityLabel("Display width in points")
                        .frame(width: 72)
                    Text("×").foregroundStyle(.secondary)
                    TextField("Height", text: $draft.height)
                        .accessibilityLabel("Display height in points")
                        .frame(width: 72)
                    Toggle("Retina", isOn: $draft.retina)
                        .padding(.leading, 6)
                }
                if let pixels = draft.pixels {
                    Text("Initial resolution is \(String(pixels.width)) × \(String(pixels.height)) pixels.")
                        .font(.callout)
                        .foregroundStyle(.secondary)
                }
                Divider()
                switchRow("Resize display to fit the window", isOn: $draft.resize)
            }
            .padding(8)
        }

        GroupBox("Devices") {
            VStack(spacing: 10) {
                switchRow("Shared Internet (NAT)", isOn: $draft.network)
                Divider()
                switchRow("Audio output", isOn: $draft.audio)
                Divider()
                switchRow("Send system shortcuts to the VM", isOn: $draft.systemKeys)
            }
            .padding(8)
        }
    }

    private func resourceSlider(
        _ title: String, value: Binding<Int>, range: ClosedRange<Int>, readout: String? = nil
    ) -> some View {
        HStack(spacing: 12) {
            Text(title)
                .frame(width: 82, alignment: .leading)
            if range.lowerBound < range.upperBound {
                Slider(value: Binding(
                    get: { Double(min(max(value.wrappedValue, range.lowerBound), range.upperBound)) },
                    set: { value.wrappedValue = Int($0.rounded()) }
                ), in: Double(range.lowerBound)...Double(range.upperBound), step: 1)
                .accessibilityLabel(title)
            } else {
                Spacer()
            }
            Text(readout ?? String(value.wrappedValue))
                .monospacedDigit()
                .frame(minWidth: 62, alignment: .trailing)
            Stepper(title, value: value, in: range)
                .labelsHidden()
        }
    }
}
