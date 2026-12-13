//
//  InstallViewController.swift
//  VirtualApple
//
//  Created by Saagar Jha on 11/21/21.
//

import Cocoa

@MainActor
class InstallViewController: NSViewController, NSTextFieldDelegate {
    var virtualMachine: VirtualMachine!
    var ipswPathControl: NSPathControl!
    var diskSizeTextField: NSTextField!
    var installButton: NSButton!
    var installProgressIndicator: NSProgressIndicator!
    var installing = false
    var cancelButton: NSButton!
    var hasDisk: Bool { FileManager.default.fileExists(atPath: virtualMachine.diskURL.path) }
    var diskSize: Int? { try? virtualMachine.diskURL.resourceValues(forKeys: [.fileSizeKey]).fileSize }
    var diskUnitLabel: NSTextField!

    convenience init(virtualMachine: VirtualMachine) {
        self.init()
        self.virtualMachine = virtualMachine
    }

    override func loadView() {
        let view = NSView()

        let ipswLabel = NSTextField(labelWithString: "IPSW:")
        ipswPathControl = NSPathControl()
        ipswPathControl.target = self
        ipswPathControl.action = #selector(ipswSelected(_:))
        ipswPathControl.isEditable = true
        ipswPathControl.pathStyle = .popUp
        let ipswStackView = NSStackView(fixedSizeViews: [ipswLabel, ipswPathControl])
        ipswStackView.alignment = .firstBaseline

        let diskSizeLabel = NSTextField(labelWithString: "Disk size:")
        diskSizeTextField = NSTextField()
        diskSizeTextField.delegate = self
        diskSizeTextField.stringValue = "64"
        diskUnitLabel = NSTextField(labelWithString: "GiB")
        let diskSizeStackView = NSStackView(fixedSizeViews: [diskSizeLabel, diskSizeTextField, diskUnitLabel])
        diskSizeStackView.alignment = .firstBaseline

        let installStackView = NSStackView(views: [ipswStackView, diskSizeStackView])
        installStackView.orientation = .vertical
        installStackView.fitContents()
        view.addSubview(installStackView)

        cancelButton = NSButton(title: "Cancel", target: self, action: #selector(cancel(_:)))
        cancelButton.translatesAutoresizingMaskIntoConstraints = false
        cancelButton.keyEquivalent = "\u{1b}"
        view.addSubview(cancelButton)

        installButton = NSButton(title: "Install", target: self, action: #selector(install(_:)))
        installButton.translatesAutoresizingMaskIntoConstraints = false
        installButton.keyEquivalent = "\r"
        view.addSubview(installButton)

        installProgressIndicator = NSProgressIndicator()
        installProgressIndicator.translatesAutoresizingMaskIntoConstraints = false
        installProgressIndicator.maxValue = 1
        installProgressIndicator.isIndeterminate = false
        installProgressIndicator.isHidden = true
        view.addSubview(installProgressIndicator)

        NSLayoutConstraint.activate([
            installStackView.leadingAnchor.constraint(equalToSystemSpacingAfter: view.leadingAnchor, multiplier: 1),
            view.trailingAnchor.constraint(equalToSystemSpacingAfter: installStackView.trailingAnchor, multiplier: 1),
            installStackView.topAnchor.constraint(equalToSystemSpacingBelow: view.topAnchor, multiplier: 1),
            ipswLabel.trailingAnchor.constraint(equalTo: diskSizeLabel.trailingAnchor),
            ipswPathControl.widthAnchor.constraint(equalToConstant: 240),
            diskSizeTextField.widthAnchor.constraint(equalToConstant: 64),
            cancelButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 64),
            installButton.leadingAnchor.constraint(equalToSystemSpacingAfter: cancelButton.trailingAnchor, multiplier: 1),
            cancelButton.firstBaselineAnchor.constraint(equalTo: installButton.firstBaselineAnchor),
            installButton.widthAnchor.constraint(greaterThanOrEqualToConstant: 64),
            installButton.topAnchor.constraint(equalToSystemSpacingBelow: installStackView.bottomAnchor, multiplier: 1),
            view.trailingAnchor.constraint(equalToSystemSpacingAfter: installButton.trailingAnchor, multiplier: 1),
            view.bottomAnchor.constraint(equalToSystemSpacingBelow: installButton.bottomAnchor, multiplier: 1),
            installProgressIndicator.leadingAnchor.constraint(equalToSystemSpacingAfter: view.leadingAnchor, multiplier: 1),
            cancelButton.leadingAnchor.constraint(equalToSystemSpacingAfter: installProgressIndicator.trailingAnchor, multiplier: 1),
            installButton.centerYAnchor.constraint(equalTo: installProgressIndicator.centerYAnchor),
        ])

        validateUI()

        self.view = view
    }

    func validateUI() {
        if hasDisk {
            diskSizeTextField.stringValue = diskSize.map { String(format: "%.2f", Double($0) / 1073741824) } ?? "Unknown"
            diskUnitLabel.stringValue = "GiB (existing disk)"
        } else if diskUnitLabel.stringValue != "GiB" {
            diskSizeTextField.stringValue = "64"
            diskUnitLabel.stringValue = "GiB"
        }
        installButton.title = installing ? "Installing…" : "Install"
        cancelButton.isEnabled = !installing
        installButton.isEnabled = !installing && ipswPathControl.url?.pathExtension.lowercased() == "ipsw" && (hasDisk ? (diskSize ?? 0) > 0 : (Int(diskSizeTextField.stringValue) ?? 0) > 0)
        installProgressIndicator.isHidden = !installing
        ipswPathControl.isEditable = !installing
        ipswPathControl.isEnabled = !installing
        diskSizeTextField.isEditable = !installing && !hasDisk
        diskSizeTextField.isEnabled = !installing && !hasDisk
    }

    @IBAction func controlTextDidChange(_ obj: Notification) {
        validateUI()
    }

    @IBAction func ipswSelected(_ sender: NSPathControl) {
        validateUI()
    }

    @IBAction func cancel(_ sender: NSButton) {
        if !installing { presentingViewController?.dismiss(self) }
    }

    @IBAction func install(_ sender: NSButton) {

        guard !installing, let url = ipswPathControl.url else { return }
        let reuseDisk = hasDisk
        let size: Int
        if reuseDisk {
            guard let capacity = diskSize, capacity > 0 else { return }
            size = max(1, capacity >> 30)
            let alert = NSAlert()
            alert.messageText = "Install over the existing disk in \(virtualMachine.name)?"
            alert.informativeText = "This installation can erase files already on disk.img. To keep them, cancel and create a new VM."
            alert.addButton(withTitle: "Cancel")
            alert.addButton(withTitle: "Reuse Disk").hasDestructiveAction = true
            guard alert.runModal() == .alertSecondButtonReturn else { return }
        } else {
            guard let requested = Int(diskSizeTextField.stringValue), requested > 0 else { return }
            size = requested
        }
        installing = true
        validateUI()
        let progressTask = Task {
            while !Task.isCancelled {
                installProgressIndicator.doubleValue = virtualMachine.installProgress?.fractionCompleted ?? 0
                try await Task.sleep(nanoseconds: 500_000_000)
            }
        }
        Task {
            defer { progressTask.cancel() }
            do {
                try await virtualMachine.install(ipsw: url, diskSizeGiB: size, reuseDisk: reuseDisk)
                presentingViewController?.dismiss(self)
            } catch {
                virtualMachine.report(error)
                installing = false
                validateUI()
                if virtualMachine.sharingProblem != nil {
                    presentingViewController?.dismiss(self)
                    (NSApp.delegate as? AppDelegate)?.page = .sharing
                    return
                }
                if let window = view.window { await NSAlert(error: error).beginSheetModal(for: window) }
            }
        }
    }
}
