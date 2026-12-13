//
//  WindowController.swift
//  VirtualApple
//
//  Created by Saagar Jha on 11/20/21.
//

import Cocoa
import Combine

final class WindowController: NSWindowController, NSWindowDelegate {
    let viewController: ViewController
    var onFinish: (() -> Void)?
    private var observation: AnyCancellable?

    init(virtualMachine: VirtualMachine) {
        let controller = ViewController(virtualMachine: virtualMachine)
        viewController = controller
        let window = NSWindow(contentViewController: controller)
        window.representedURL = virtualMachine.url
        window.title = virtualMachine.name
        window.setContentSize(NSSize(width: 960, height: 600))
        window.center()
        super.init(window: window)
        window.delegate = self
        let toolbar = NSToolbar(identifier: "MainToolbar")
        toolbar.delegate = self
        toolbar.displayMode = .iconOnly
        toolbar.allowsUserCustomization = true
        window.toolbar = toolbar
        observation = virtualMachine.$phase.dropFirst().receive(on: RunLoop.main).sink { [weak self] phase in
            guard let self else { return }
            self.window?.toolbar?.validateVisibleItems()
            if phase == .idle { self.close() }
        }
    }

    required init?(coder: NSCoder) { nil }

    func window(_ window: NSWindow, willUseFullScreenPresentationOptions proposedOptions: NSApplication.PresentationOptions) -> NSApplication.PresentationOptions {
        [proposedOptions, .autoHideToolbar]
    }

    func windowShouldClose(_ sender: NSWindow) -> Bool {
        // Closing the display leaves the VM running. Show it again from the library.
        sender.orderOut(self)
        (NSApp.delegate as? AppDelegate)?.showLibrary(self)
        return false
    }

    func windowWillClose(_ notification: Notification) {
        observation = nil
        viewController.virtualMachineView.virtualMachine = nil
        onFinish?()
    }
}
