//
//  WorkspaceCommands.swift
//  MarkDev
//
//  Native menu-bar commands routed to whichever workspace scene is focused.
//

import AppKit
import MarkDevKit
import SwiftUI

struct WorkspaceCommandHandler {
    let availability: CommandAvailability
    let perform: (CommandAction) -> Void
}

/// The focused pane's tabs, for the Go-to-Tab menu items.
///
/// The shortcuts ⌘1–9 existed before the menu did — invisible buttons in the
/// pane — which meant the feature was undiscoverable: nothing to click, read,
/// or see disabled. The switcher carries enough state for the menu to render
/// real entries with real titles, and one closure so selection goes through
/// the same path a mouse click takes.
struct TabSwitcher {
    struct Entry: Identifiable {
        let id: OpenDocument.ID
        let title: String
        /// Whether this entry is the pane's current tab; the menu marks it.
        let isCurrent: Bool
    }

    /// At most nine; ⌘0 is nobody's friend here.
    let tabs: [Entry]
    /// Called with a zero-based index. Out-of-range is a no-op, so a stale
    /// menu racing a close can never select into nothing.
    let select: (Int) -> Void
}

private struct WorkspaceCommandHandlerKey: FocusedValueKey {
    typealias Value = WorkspaceCommandHandler
}

private struct TabSwitcherKey: FocusedValueKey {
    typealias Value = TabSwitcher
}

extension FocusedValues {
    var workspaceCommandHandler: WorkspaceCommandHandler? {
        get { self[WorkspaceCommandHandlerKey.self] }
        set { self[WorkspaceCommandHandlerKey.self] = newValue }
    }

    var tabSwitcher: TabSwitcher? {
        get { self[TabSwitcherKey.self] }
        set { self[TabSwitcherKey.self] = newValue }
    }
}

struct WorkspaceCommands: Commands {
    /// Where the Help menu points, since there is no help book to open.
    static let documentationURL = URL(
        string: "https://github.com/bharathvbcr/MarkDev/blob/main/docs/README.md")!

    @FocusedValue(\.workspaceCommandHandler)
    private var handler
    @FocusedValue(\.tabSwitcher)
    private var tabSwitcher
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .newItem) {
            actionButton(.newDocument, action: .newDocument)
            Button("New Window") {
                if let handler {
                    handler.perform(.newWindow)
                } else {
                    openWindow(id: MarkDevApp.workspaceWindowID)
                }
            }
            .disabled(handler.map { !$0.availability.allows(.newWindow) } ?? false)
            // No key equivalent: ⌘N belongs to New Document, and a second
            // window is an occasional act rather than a typing-loop one.
        }

        CommandGroup(after: .newItem) {
            actionButton(.openFile, action: .openFile)
            actionButton(.openVault, action: .openVault)
            actionButton("Save Current Vault", action: .saveVault)
            actionButton("Show Saved Vaults", action: .showSavedVaults)
        }

        CommandGroup(replacing: .saveItem) {
            Button(WorkspaceCommandCatalog.descriptor(for: .closeTab).title) {
                if let handler {
                    handler.perform(.closeTab)
                } else {
                    NSApp?.keyWindow?.performClose(nil)
                }
            }
            .disabled(handler.map { !$0.availability.allows(.closeTab) } ?? (NSApp?.keyWindow == nil))
            .commandShortcut(.closeTab)

            Button(WorkspaceCommandCatalog.descriptor(for: .closeWindow).title) {
                NSApp?.keyWindow?.performClose(nil)
            }
            .disabled(NSApp?.keyWindow == nil)
            .commandShortcut(.closeWindow)

            Divider()

            actionButton(.save, action: .save)
            actionButton(.saveAs, action: .saveAs)
        }

        CommandGroup(after: .saveItem) {
            actionButton(.exportStudio, action: .exportStudio)
            actionButton("Export as PDF…", action: .exportPDF)
            actionButton("Export as HTML…", action: .exportHTML)
            actionButton("Export Vault as Website…", action: .exportVaultSite)
            actionButton(.previewInBrowser, action: .previewInBrowser)
            Divider()
            actionButton("Copy as Rich Text", action: .copyAsRichText)
            actionButton("Copy as HTML", action: .copyAsHTML)
            actionButton("Share…", action: .shareDocument)
            Divider()
            actionButton(.printDocument, action: .printDocument)
        }

        // Find travels the responder chain to whichever text view is first
        // responder, rather than through the workspace handler: the editor is
        // an `NSTextView` and already owns a find bar, so the menu's whole job
        // is to give those built-in actions a key equivalent. Without these
        // items ⌘F does nothing at all — a menu item is what turns a find bar
        // that exists into one a reader can reach.
        CommandGroup(after: .pasteboard) {
            Divider()
            findButton(.find, action: .showFindInterface)
            findButton(.findAndReplace, action: .showReplaceInterface)
            findButton(.findNext, action: .nextMatch)
            findButton(.findPrevious, action: .previousMatch)
            findButton(.useSelectionForFind, action: .setSearchString)
            Divider()
            actionButton(.findInVault, action: .findInVault)
            actionButton(.replaceInVault, action: .replaceInVault)
        }

        // Added to the View menu AppKit already provides, not declared as a
        // second one. `CommandMenu("View")` does not find the existing menu by
        // name — it builds another beside it, and the menu bar then reads
        // "File Edit View View Editor", with the zoom items in the second and
        // Enter Full Screen in the first. A reader looking for Zoom In has two
        // menus to check and no way to tell which.
        CommandGroup(after: .toolbar) {
            actionButton(.zoomIn, action: .zoomIn)
            actionButton(.zoomOut, action: .zoomOut)
            actionButton(.resetZoom, action: .resetZoom)
        }

        CommandMenu("Format") {
            actionButton("Bold", action: .format(.bold), key: "b")
            actionButton("Italic", action: .format(.italic), key: "i")
            actionButton(
                "Strikethrough", action: .format(.strikethrough), key: "x",
                modifiers: [.command, .shift])
            actionButton(
                "Inline Code", action: .format(.inlineCode), key: "c",
                modifiers: [.command, .shift])
            actionButton(
                "Insert Link", action: .format(.link), key: "k",
                modifiers: [.command, .shift])
            Divider()
            actionButton(
                "Heading 1", action: .format(.heading1), key: "1",
                modifiers: [.command, .option])
            actionButton(
                "Heading 2", action: .format(.heading2), key: "2",
                modifiers: [.command, .option])
            actionButton(
                "Heading 3", action: .format(.heading3), key: "3",
                modifiers: [.command, .option])
            actionButton(
                "Heading 4", action: .format(.heading4), key: "4",
                modifiers: [.command, .option])
            actionButton(
                "Heading 5", action: .format(.heading5), key: "5",
                modifiers: [.command, .option])
            actionButton(
                "Heading 6", action: .format(.heading6), key: "6",
                modifiers: [.command, .option])
            Divider()
            actionButton(
                "Bullet List", action: .format(.bulletList), key: "l",
                modifiers: [.command, .shift])
            actionButton(
                "Numbered List", action: .format(.numberedList), key: "l",
                modifiers: [.command, .option])
            actionButton(
                "Task List", action: .format(.taskList), key: "t",
                modifiers: [.command, .shift])
            actionButton(
                "Blockquote", action: .format(.blockquote), key: "b",
                modifiers: [.command, .option])
            actionButton(
                "Code Block", action: .format(.codeBlock), key: "c",
                modifiers: [.command, .option])
        }

        CommandMenu("Editor") {
            actionButton(.toggleCommandPalette, action: .toggleCommandPalette)
            Divider()
            actionButton(.toggleSidebar, action: .toggleSidebar)
            actionButton(.toggleInspector, action: .toggleInspector)
            actionButton(.toggleTerminal, action: .toggleTerminal)
            actionButton(.toggleGraph, action: .toggleGraph)
            Divider()
            actionButton(SplitEdge.trailing.commandTitle, action: .splitRight)
            actionButton(SplitEdge.bottom.commandTitle, action: .splitDown)
            actionButton(.closePane, action: .closePane)
            actionButton(.focusNextPane, action: .focusNextPane)
            actionButton(.focusPreviousPane, action: .focusPreviousPane)
            Divider()
            actionButton(
                "Focus Next Interactive Element", action: .focusNextInteractiveElement,
                key: .downArrow, modifiers: [.option, .command])
            actionButton(
                "Focus Previous Interactive Element", action: .focusPreviousInteractiveElement,
                key: .upArrow, modifiers: [.option, .command])
            actionButton(
                "Toggle Task", action: .toggleTask, key: "t", modifiers: [.control, .command])
            actionButton(
                "Run Block Action", action: .runBlockAction,
                key: .return, modifiers: [.control, .command])
            actionButton(
                "Toggle Callout Fold", action: .toggleCalloutFold, key: "f",
                modifiers: [.control, .command])
            actionButton(
                "Copy Code Block", action: .copyCodeBlock, key: "c",
                modifiers: [.control, .command])
            actionButton(
                "Zoom Rendered Block", action: .zoomRenderedBlock, key: "z",
                modifiers: [.control, .command])
            actionButton(
                "Toggle Failed Block Source", action: .toggleFailedBlockSource, key: "s",
                modifiers: [.control, .command])
            Divider()
            // ⌘1–9 made visible. These replace the hidden shortcut buttons
            // that used to live in each pane: same keys, now something a
            // reader can find, and greyed rather than absent past the last
            // tab so the range is legible at a glance.
            if let tabSwitcher, !tabSwitcher.tabs.isEmpty {
                ForEach(Array(tabSwitcher.tabs.enumerated()), id: \.element.id) {
                    index, tab in
                    Button(tab.isCurrent ? "✓ \(tab.title)" : tab.title) {
                        tabSwitcher.select(index)
                    }
                    .keyboardShortcut(KeyEquivalent(Character("\(index + 1)")))
                }
            }
            Divider()
            // Numbered in the enum's own order, so the menu, the palette, and
            // the toolbar switcher cannot disagree about which mode is which.
            ForEach(Array(EditorMode.allCases.enumerated()), id: \.element) { index, mode in
                actionButton(
                    mode.commandTitle, action: .setMode(mode),
                    key: KeyEquivalent(Character("\(index + 1)")), modifiers: .control)
            }
        }

        // AppKit's default Help item looks for a help book, and MarkDev ships
        // none — so "MarkDev Help" was a menu item whose entire behaviour was
        // an alert saying help is unavailable. Replaced rather than removed:
        // the Help menu is where somebody looks first, and the documentation
        // does exist.
        CommandGroup(replacing: .help) {
            actionButton("Welcome to MarkDev", action: .showWelcome)
            Divider()
            Button("MarkDev Documentation") {
                NSWorkspace.shared.open(Self.documentationURL)
            }
        }

        // Its own menu rather than items inside Editor: these are the actions
        // people go looking for by name, and burying "Proofread" under a menu
        // called Editor is how a feature ships and is never found.
        CommandMenu("Writing Tools") {
            actionButton(.writingTools, action: .writingTools)
            Divider()
            actionButton(.proofreadDocument, action: .proofreadDocument)
            actionButton("Clear Proofreading Marks", action: .clearProofreading)
            Divider()
            actionButton("Read This Note", action: .analyzeNote)
            Divider()
            actionButton("Ask MANVI…", action: .askHarness)
            actionButton("Run MANVI in a Terminal", action: .openHarnessTerminal)
        }
    }

    /// Sends one of AppKit's find actions down the responder chain.
    ///
    /// `performTextFinderAction(_:)` reads the *sender's* tag to decide which
    /// action was asked for, so the sender has to be an object carrying one.
    /// A detached `NSMenuItem` is the smallest thing that qualifies; the alarm
    /// bell is that passing `nil`, or any sender without a tag, silently
    /// performs `showFindInterface` no matter which item was chosen.
    private func performFindAction(_ action: NSTextFinder.Action) {
        let sender = NSMenuItem()
        sender.tag = action.rawValue
        NSApp?.sendAction(
            #selector(NSResponder.performTextFinderAction(_:)), to: nil, from: sender)
    }

    @ViewBuilder
    private func findButton(
        _ command: WorkspaceCommandID,
        action: NSTextFinder.Action
    ) -> some View {
        Button(WorkspaceCommandCatalog.descriptor(for: command).title) {
            performFindAction(action)
        }
        .commandShortcut(command)
    }

    @ViewBuilder
    private func actionButton(
        _ command: WorkspaceCommandID,
        action: CommandAction
    ) -> some View {
        let descriptor = WorkspaceCommandCatalog.descriptor(for: command)
        Button(descriptor.title) { handler?.perform(action) }
            .disabled(handler?.availability.allows(action) != true)
            .commandShortcut(command)
    }

    @ViewBuilder
    private func actionButton(
        _ title: String,
        action: CommandAction,
        key: KeyEquivalent? = nil,
        modifiers: EventModifiers = .command
    ) -> some View {
        Button(title) { handler?.perform(action) }
            .disabled(handler?.availability.allows(action) != true)
            .optionalKeyboardShortcut(key, modifiers: modifiers)
    }
}

private extension View {
    @ViewBuilder
    func commandShortcut(_ command: WorkspaceCommandID) -> some View {
        if let shortcut = WorkspaceCommandCatalog.shortcut(for: command) {
            keyboardShortcut(
                shortcut.key.keyEquivalent,
                modifiers: shortcut.modifiers.eventModifiers)
        } else {
            self
        }
    }

    @ViewBuilder
    func optionalKeyboardShortcut(
        _ key: KeyEquivalent?, modifiers: EventModifiers
    ) -> some View {
        if let key {
            keyboardShortcut(key, modifiers: modifiers)
        } else {
            self
        }
    }
}
