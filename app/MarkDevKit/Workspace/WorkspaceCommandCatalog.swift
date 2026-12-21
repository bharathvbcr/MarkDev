//
//  WorkspaceCommandCatalog.swift
//  MarkDevKit
//
//  Canonical registry of workspace, export, and search keyboard shortcuts
//  shared by the native menu bar and Settings -> Shortcuts.
//

import SwiftUI

/// Platform-neutral key identifier for a workspace keyboard shortcut.
public enum CommandShortcutKey: Sendable, Equatable, Hashable {
    case character(Character)
    case leftArrow
    case rightArrow

    public var keyEquivalent: KeyEquivalent {
        switch self {
        case .character(let ch): KeyEquivalent(ch)
        case .leftArrow: .leftArrow
        case .rightArrow: .rightArrow
        }
    }

    public var contractKey: String {
        switch self {
        case .character(let ch): String(ch)
        case .leftArrow: "leftArrow"
        case .rightArrow: "rightArrow"
        }
    }

    public var displayLabel: String {
        switch self {
        case .character(let ch): String(ch).uppercased()
        case .leftArrow: "←"
        case .rightArrow: "→"
        }
    }
}

/// Sendable modifier set matching SwiftUI `EventModifiers` and macOS menu display order.
public struct CommandShortcutModifiers: OptionSet, Sendable, Equatable, Hashable {
    public let rawValue: UInt8

    public init(rawValue: UInt8) {
        self.rawValue = rawValue
    }

    public static let control = CommandShortcutModifiers(rawValue: 1 << 0)
    public static let option = CommandShortcutModifiers(rawValue: 1 << 1)
    public static let shift = CommandShortcutModifiers(rawValue: 1 << 2)
    public static let command = CommandShortcutModifiers(rawValue: 1 << 3)

    public var eventModifiers: EventModifiers {
        var result: EventModifiers = []
        if contains(.control) { result.insert(.control) }
        if contains(.option) { result.insert(.option) }
        if contains(.shift) { result.insert(.shift) }
        if contains(.command) { result.insert(.command) }
        return result
    }

    /// Canonical macOS modifier glyph order (`⌃⌥⇧⌘`).
    public var displayPrefix: String {
        var prefix = ""
        if contains(.control) { prefix += "⌃" }
        if contains(.option) { prefix += "⌥" }
        if contains(.shift) { prefix += "⇧" }
        if contains(.command) { prefix += "⌘" }
        return prefix
    }

    /// Alphabetically sorted modifier names matching `contracts/conformance/workspace_commands.json`.
    public var contractModifiers: [String] {
        var names: [String] = []
        if contains(.command) { names.append("command") }
        if contains(.control) { names.append("control") }
        if contains(.option) { names.append("option") }
        if contains(.shift) { names.append("shift") }
        return names
    }
}

/// Static keyboard shortcut definition shared between menus and Settings UI.
public struct CommandShortcut: Sendable, Equatable, Hashable {
    public let key: CommandShortcutKey
    public let modifiers: CommandShortcutModifiers

    public init(key: CommandShortcutKey, modifiers: CommandShortcutModifiers = .command) {
        self.key = key
        self.modifiers = modifiers
    }

    public init(_ character: Character, modifiers: CommandShortcutModifiers = .command) {
        self.key = .character(character)
        self.modifiers = modifiers
    }

    public var display: String {
        modifiers.displayPrefix + key.displayLabel
    }
}

/// Display grouping for workspace keyboard shortcuts in `Settings -> Shortcuts`.
public enum WorkspaceCommandGroup: String, Sendable, Equatable, Hashable, CaseIterable, Identifiable {
    case workspace = "workspace"
    case file = "file"
    case exportAndShare = "export_and_share"
    case findAndReplace = "find_and_replace"
    case viewAndPanes = "view_and_panes"
    case writingTools = "writing_tools"

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .workspace: "Workspace"
        case .file: "File"
        case .exportAndShare: "Export & Share"
        case .findAndReplace: "Find & Replace"
        case .viewAndPanes: "View & Panes"
        case .writingTools: "Writing Tools"
        }
    }
}

/// Stable identifier for primary workspace, export, and search commands with shortcuts.
public enum WorkspaceCommandID: String, Sendable, Equatable, Hashable, CaseIterable {
    case toggleCommandPalette
    case toggleSidebar
    case toggleInspector
    case toggleTerminal
    case toggleGraph
    case newDocument
    case openFile
    case openVault
    case closeTab
    case closeWindow
    case save
    case saveAs
    case exportStudio
    case previewInBrowser
    case printDocument
    case find
    case findAndReplace
    case findNext
    case findPrevious
    case useSelectionForFind
    case findInVault
    case replaceInVault
    case zoomIn
    case zoomOut
    case resetZoom
    case closePane
    case focusNextPane
    case focusPreviousPane
    case selectTab
    case writingTools
    case proofreadDocument
}

/// Metadata describing one workspace command for menus and Settings -> Shortcuts.
public struct WorkspaceCommandDescriptor: Sendable, Equatable, Hashable, Identifiable {
    public let id: WorkspaceCommandID
    public let title: String
    public let group: WorkspaceCommandGroup
    public let shortcut: CommandShortcut?
    public let shortcutDisplay: String

    public init(
        id: WorkspaceCommandID,
        title: String,
        group: WorkspaceCommandGroup,
        shortcut: CommandShortcut? = nil,
        shortcutDisplay: String? = nil
    ) {
        self.id = id
        self.title = title
        self.group = group
        self.shortcut = shortcut
        self.shortcutDisplay = shortcutDisplay ?? shortcut?.display ?? "Menu"
    }
}

/// Single authoritative catalog of primary workspace shortcuts in `MarkDevKit`.
public enum WorkspaceCommandCatalog {
    public static let all: [WorkspaceCommandDescriptor] = WorkspaceCommandID.allCases.map(descriptor(for:))

    public static func descriptor(for id: WorkspaceCommandID) -> WorkspaceCommandDescriptor {
        switch id {
        case .toggleCommandPalette:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Command Palette…",
                group: .workspace,
                shortcut: CommandShortcut("k"))
        case .toggleSidebar:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Toggle Sidebar",
                group: .workspace,
                shortcut: CommandShortcut("\\"))
        case .toggleInspector:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Toggle Inspector",
                group: .workspace,
                shortcut: CommandShortcut("i", modifiers: [.command, .option]))
        case .toggleTerminal:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Toggle Terminal",
                group: .workspace,
                shortcut: CommandShortcut("j"))
        case .toggleGraph:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Graph View",
                group: .workspace,
                shortcut: CommandShortcut("g", modifiers: [.command, .option]))
        case .newDocument:
            WorkspaceCommandDescriptor(
                id: id,
                title: "New Document",
                group: .file,
                shortcut: CommandShortcut("n"))
        case .openFile:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Open File…",
                group: .file,
                shortcut: CommandShortcut("o"))
        case .openVault:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Open Vault…",
                group: .file,
                shortcut: CommandShortcut("o", modifiers: [.command, .shift]))
        case .closeTab:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Close Tab",
                group: .file,
                shortcut: CommandShortcut("w"))
        case .closeWindow:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Close Window",
                group: .file,
                shortcut: CommandShortcut("w", modifiers: [.command, .shift]))
        case .save:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Save",
                group: .file,
                shortcut: CommandShortcut("s"))
        case .saveAs:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Save As…",
                group: .file,
                shortcut: CommandShortcut("s", modifiers: [.command, .shift]))
        case .exportStudio:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Export and Publish…",
                group: .exportAndShare,
                shortcut: CommandShortcut("e", modifiers: [.command, .option]))
        case .previewInBrowser:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Preview in Browser",
                group: .exportAndShare,
                shortcut: CommandShortcut("p", modifiers: [.command, .option]))
        case .printDocument:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Print…",
                group: .exportAndShare,
                shortcut: CommandShortcut("p"))
        case .find:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Find…",
                group: .findAndReplace,
                shortcut: CommandShortcut("f"))
        case .findAndReplace:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Find and Replace…",
                group: .findAndReplace,
                shortcut: CommandShortcut("f", modifiers: [.command, .option]))
        case .findNext:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Find Next",
                group: .findAndReplace,
                shortcut: CommandShortcut("g"))
        case .findPrevious:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Find Previous",
                group: .findAndReplace,
                shortcut: CommandShortcut("g", modifiers: [.command, .shift]))
        case .useSelectionForFind:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Use Selection for Find",
                group: .findAndReplace,
                shortcut: CommandShortcut("e"))
        case .findInVault:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Find in Vault…",
                group: .findAndReplace,
                shortcut: CommandShortcut("f", modifiers: [.command, .shift]))
        case .replaceInVault:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Replace in Vault…",
                group: .findAndReplace,
                shortcut: CommandShortcut("f", modifiers: [.command, .option, .shift]))
        case .zoomIn:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Zoom In",
                group: .viewAndPanes,
                shortcut: CommandShortcut("="))
        case .zoomOut:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Zoom Out",
                group: .viewAndPanes,
                shortcut: CommandShortcut("-"))
        case .resetZoom:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Actual Size",
                group: .viewAndPanes,
                shortcut: CommandShortcut("0"))
        case .closePane:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Close Pane",
                group: .viewAndPanes,
                shortcut: CommandShortcut("w", modifiers: [.control, .command]))
        case .focusNextPane:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Focus Next Pane",
                group: .viewAndPanes,
                shortcut: CommandShortcut(key: .rightArrow, modifiers: [.option, .command]))
        case .focusPreviousPane:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Focus Previous Pane",
                group: .viewAndPanes,
                shortcut: CommandShortcut(key: .leftArrow, modifiers: [.option, .command]))
        case .selectTab:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Select Tab in Focused Pane",
                group: .viewAndPanes,
                shortcut: nil,
                shortcutDisplay: "⌘1–⌘9")
        case .writingTools:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Rewrite Selection…",
                group: .writingTools,
                shortcut: CommandShortcut("e", modifiers: [.command, .shift]))
        case .proofreadDocument:
            WorkspaceCommandDescriptor(
                id: id,
                title: "Proofread Document",
                group: .writingTools,
                shortcut: CommandShortcut("p", modifiers: [.command, .shift]))
        }
    }

    public static func descriptors(in group: WorkspaceCommandGroup) -> [WorkspaceCommandDescriptor] {
        all.filter { $0.group == group }
    }

    public static func shortcut(for id: WorkspaceCommandID) -> CommandShortcut? {
        descriptor(for: id).shortcut
    }

    public static func shortcutDisplay(for id: WorkspaceCommandID) -> String {
        descriptor(for: id).shortcutDisplay
    }
}
