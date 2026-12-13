//
//  ViewController.swift
//  VirtualApple
//
//  Created by Saagar Jha on 11/20/21.
//

import Cocoa
import Virtualization

@MainActor
final class ViewController: NSViewController, NSToolbarItemValidation, NSMenuItemValidation {
    let virtualMachine: VirtualMachine
    let virtualMachineView = VZVirtualMachineView()

    init(virtualMachine: VirtualMachine) {
        self.virtualMachine = virtualMachine
        super.init(nibName: nil, bundle: nil)
    }

    required init?(coder: NSCoder) { nil }

    override func loadView() {
        virtualMachineView.capturesSystemKeys = virtualMachine.metadata.configuration?.capturesSystemKeys != false
        virtualMachineView.frame.size = NSSize(width: 960, height: 600)
        virtualMachineView.automaticallyReconfiguresDisplay = virtualMachine.metadata.configuration?.automaticDisplayResize != false
        view = virtualMachineView
    }

    @IBAction func openSettings(_ sender: Any?) {
        guard let app = NSApp.delegate as? AppDelegate else { return }
        app.open(virtualMachine.url)
        app.showLibrary(sender)
    }

    @IBAction func run(_ sender: Any?) {
        start(skipDiagnostics: false)
    }

    func start(skipDiagnostics: Bool) {
        guard virtualMachine.phase == .idle else { return }
        if let cfg = virtualMachine.metadata.configuration, cfg.automaticDisplayResize == false,
           cfg.screenWidth > 0, cfg.screenHeight > 0 {
            view.window?.contentAspectRatio = NSSize(width: cfg.screenWidth, height: cfg.screenHeight)
        }
        Task {
            do {
                try await virtualMachine.start(skipDiagnostics: skipDiagnostics) { virtualMachineView.virtualMachine = $0 }
            } catch {
                virtualMachine.report(error)
                openSettings(nil)
                view.window?.close()
                guard virtualMachine.sharingProblem == nil else { return }
                let alert = NSAlert(error: error)
                if !skipDiagnostics, let cfg = virtualMachine.metadata.configuration,
                   BootDraft(cfg).hasDiagnostics, let vzError = error as? VZError,
                   [.internalError, .invalidVirtualMachineConfiguration, .notSupported].contains(vzError.code) {
                    (NSApp.delegate as? AppDelegate)?.page = .bootDebug
                    alert.informativeText += "\n\nmacOS may have rejected a debugger or halt option. In Boot & Debug, try Run Once Without Debugging to keep your saved settings."
                }
                alert.runModal()
            }
        }
    }

    @IBAction func togglePause(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.manage(virtualMachine) { try await self.virtualMachine.togglePause() }
    }

    @IBAction func shutdown(_ sender: Any?) {
        (NSApp.delegate as? AppDelegate)?.manage(virtualMachine) { try self.virtualMachine.requestShutdown() }
    }

    @IBAction func stop(_ sender: Any?) {
        guard virtualMachine.running else { return }
        let alert = NSAlert()
        alert.messageText = "Force stop \(virtualMachine.name)?"
        alert.informativeText = "Unsaved work may be lost. Request Shutdown lets macOS close apps first."
        alert.addButton(withTitle: "Cancel")
        alert.addButton(withTitle: "Force Stop").hasDestructiveAction = true
        guard alert.runModal() == .alertSecondButtonReturn else { return }
        (NSApp.delegate as? AppDelegate)?.manage(virtualMachine) { try await self.virtualMachine.stop() }
    }

    func validateMenuItem(_ menuItem: NSMenuItem) -> Bool {
        switch menuItem.action {
        case #selector(run(_:)): return false
        case #selector(stop(_:)): return virtualMachine.running
        default: return true
        }
    }

    func validateToolbarItem(_ item: NSToolbarItem) -> Bool {
        switch ToolbarIdentifiers(item.itemIdentifier) {
        case .settings: return true
        case .pause:
            let paused = virtualMachine.phase == .paused
            item.label = paused ? "Resume" : "Pause"
            item.toolTip = item.label
            item.image = NSImage(systemSymbolName: paused ? "play" : "pause", accessibilityDescription: item.label)
            return virtualMachine.running
        case .shutdown: return virtualMachine.canRequestStop
        case .toggleState: return virtualMachine.running
        case nil: return false
        }
    }
}
