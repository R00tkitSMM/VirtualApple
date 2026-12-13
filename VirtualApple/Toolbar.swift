//
//  Toolbar.swift
//  VirtualApple
//
//  Created by Saagar Jha on 11/22/21.
//

import AppKit

enum ToolbarIdentifiers: String, CaseIterable {
    case settings, pause, shutdown, toggleState

    var toolbarItemIdentifier: NSToolbarItem.Identifier { .init(rawValue) }

    init?(_ rawValue: NSToolbarItem.Identifier) {
        self.init(rawValue: rawValue.rawValue)
    }

    @MainActor var descriptor: (String, String, Selector) {
        switch self {
        case .settings: return ("VM Library", "sidebar.left", #selector(ViewController.openSettings(_:)))
        case .pause: return ("Pause", "pause", #selector(ViewController.togglePause(_:)))
        case .shutdown: return ("Request Shutdown", "power", #selector(ViewController.shutdown(_:)))
        case .toggleState: return ("Force Stop…", "stop", #selector(ViewController.stop(_:)))
        }
    }
}

extension WindowController: NSToolbarDelegate {
    func toolbarAllowedItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        ToolbarIdentifiers.allCases.map(\.toolbarItemIdentifier)
    }

    func toolbarDefaultItemIdentifiers(_ toolbar: NSToolbar) -> [NSToolbarItem.Identifier] {
        toolbarAllowedItemIdentifiers(toolbar)
    }

    func toolbar(_ toolbar: NSToolbar, itemForItemIdentifier id: NSToolbarItem.Identifier, willBeInsertedIntoToolbar flag: Bool) -> NSToolbarItem? {
        guard let (title, symbol, action) = ToolbarIdentifiers(id)?.descriptor else { return nil }
        let item = NSToolbarItem(itemIdentifier: id)
        item.label = title
        item.toolTip = title
        item.image = NSImage(systemSymbolName: symbol, accessibilityDescription: title)
        item.target = viewController
        item.action = action
        return item
    }
}
