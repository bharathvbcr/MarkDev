//
//  ShortcutContractTests.swift
//  MarkDevKitTests
//
//  Visible shortcut documentation must match the native menu assignment.
//

import MarkDevKit
import XCTest

final class ShortcutContractTests: XCTestCase {
    private var repositoryRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // app
            .deletingLastPathComponent() // repository
    }

    private func source(_ relativePath: String) throws -> String {
        try String(
            contentsOf: repositoryRoot.appendingPathComponent(relativePath),
            encoding: .utf8)
    }

    /// `source` with `//` comment lines removed.
    private func code(_ relativePath: String) throws -> String {
        try source(relativePath)
            .split(separator: "\n", omittingEmptySubsequences: false)
            .filter { !$0.trimmingCharacters(in: .whitespaces).hasPrefix("//") }
            .joined(separator: "\n")
    }

    private struct WorkspaceCommandsContract: Decodable {
        struct Group: Decodable {
            let id: String
            let title: String
        }

        struct Entry: Decodable {
            let id: String
            let title: String
            let group: String
            let key: String?
            let modifiers: [String]
            let display: String
            let menuWired: Bool
            let inSettings: Bool

            enum CodingKeys: String, CodingKey {
                case id
                case title
                case group
                case key
                case modifiers
                case display
                case menuWired = "menu_wired"
                case inSettings = "in_settings"
            }
        }

        let groups: [Group]
        let commands: [Entry]
    }

    func testWorkspaceCommandCatalogMatchesContractJSONAndMenuWiring() throws {
        let data = try Data(
            contentsOf: repositoryRoot.appendingPathComponent(
                "contracts/conformance/workspace_commands.json"))
        let contract = try JSONDecoder().decode(WorkspaceCommandsContract.self, from: data)
        let menu = try code("app/MarkDev/WorkspaceCommands.swift")
        let settings = try code("app/MarkDev/SettingsView.swift")

        XCTAssertEqual(
            WorkspaceCommandGroup.allCases.map(\.rawValue),
            contract.groups.map(\.id),
            "WorkspaceCommandGroup cases must match contracts/conformance/workspace_commands.json"
        )
        XCTAssertEqual(
            WorkspaceCommandGroup.allCases.map(\.title),
            contract.groups.map(\.title),
            "WorkspaceCommandGroup titles must match contracts/conformance/workspace_commands.json"
        )

        let settingsEntries = contract.commands.filter(\.inSettings)
        XCTAssertEqual(
            WorkspaceCommandCatalog.all.map(\.id.rawValue),
            settingsEntries.map(\.id),
            "WorkspaceCommandCatalog.all must stay in exact 1:1 order with workspace_commands.json"
        )

        for entry in settingsEntries {
            let commandID = try XCTUnwrap(
                WorkspaceCommandID(rawValue: entry.id),
                "Missing WorkspaceCommandID case for \(entry.id)"
            )
            let descriptor = WorkspaceCommandCatalog.descriptor(for: commandID)
            XCTAssertEqual(descriptor.title, entry.title, "Title mismatch for \(entry.id)")
            XCTAssertEqual(descriptor.group.rawValue, entry.group, "Group mismatch for \(entry.id)")
            XCTAssertEqual(
                descriptor.shortcutDisplay,
                entry.display,
                "Shortcut display mismatch for \(entry.id)"
            )

            if let key = entry.key {
                let shortcut = try XCTUnwrap(
                    descriptor.shortcut,
                    "Expected static shortcut for \(entry.id)"
                )
                XCTAssertEqual(shortcut.key.contractKey, key, "Key mismatch for \(entry.id)")
                XCTAssertEqual(
                    shortcut.modifiers.contractModifiers,
                    entry.modifiers.sorted(),
                    "Modifiers mismatch for \(entry.id)"
                )
            } else {
                XCTAssertNil(descriptor.shortcut, "Expected dynamic shortcut for \(entry.id)")
            }
        }

        for entry in contract.commands where entry.menuWired {
            let isWired = menu.contains("actionButton(.\(entry.id),")
                || menu.contains("findButton(.\(entry.id),")
                || menu.contains(".commandShortcut(.\(entry.id))")
            XCTAssertTrue(
                isWired,
                "WorkspaceCommands.swift must wire \(entry.id) through WorkspaceCommandCatalog"
            )
        }

        for findAction in [
            ".showFindInterface",
            ".showReplaceInterface",
            ".nextMatch",
            ".previousMatch",
            ".setSearchString",
        ] {
            XCTAssertTrue(
                menu.contains(findAction),
                "WorkspaceCommands.swift must preserve responder-chain Find action \(findAction)"
            )
        }

        XCTAssertTrue(
            settings.contains("WorkspaceCommandGroup.allCases")
                && settings.contains("WorkspaceCommandCatalog.descriptors(in: group)"),
            "SettingsView.swift must render shortcutsTab from WorkspaceCommandCatalog"
        )
        if let start = settings.range(of: "private var shortcutsTab: some View"),
           let end = settings.range(of: "private var diagnosticsTab: some View")
        {
            let shortcutsSection = settings[start.lowerBound..<end.lowerBound]
            for glyph in ["⌘", "⌥", "⇧", "⌃"] {
                XCTAssertFalse(
                    shortcutsSection.contains(glyph),
                    "SettingsView.swift shortcutsTab must not hard-code shortcut glyph \(glyph)"
                )
            }
        } else {
            XCTFail("SettingsView.swift must contain shortcutsTab and diagnosticsTab")
        }
    }

    func testGraphAndFindPreviousUseDistinctNativeShortcutsEverywhereTheyAreShown() throws {
        let menu = try source("app/MarkDev/WorkspaceCommands.swift")
        let palette = try source("app/MarkDev/WorkspaceView.swift")
        let settings = try source("app/MarkDev/SettingsView.swift")
        let readme = try source("README.md")

        let graph = WorkspaceCommandCatalog.descriptor(for: .toggleGraph)
        let findPrevious = WorkspaceCommandCatalog.descriptor(for: .findPrevious)

        XCTAssertEqual(graph.shortcut?.key.contractKey, "g")
        XCTAssertEqual(graph.shortcut?.modifiers.contractModifiers, ["command", "option"])
        XCTAssertEqual(graph.shortcutDisplay, "⌥⌘G")
        XCTAssertEqual(findPrevious.shortcut?.key.contractKey, "g")
        XCTAssertEqual(findPrevious.shortcut?.modifiers.contractModifiers, ["command", "shift"])
        XCTAssertEqual(findPrevious.shortcutDisplay, "⇧⌘G")

        XCTAssertTrue(
            menu.contains("actionButton(.toggleGraph, action: .toggleGraph)"),
            "Graph View must bind its shortcut from WorkspaceCommandCatalog")
        XCTAssertTrue(
            menu.contains("findButton(.findPrevious, action: .previousMatch)"),
            "Find Previous must bind its shortcut from WorkspaceCommandCatalog")
        XCTAssertTrue(
            palette.contains("kind: .action(.toggleGraph), shortcut: \"⌥⌘G\")"),
            "the palette must advertise the native menu chord")
        XCTAssertTrue(settings.contains("WorkspaceCommandCatalog.descriptors(in: group)"))
        XCTAssertTrue(readme.contains("| `⌥ ⌘ G` | Toggle Vault Graph View |"))
        XCTAssertTrue(readme.contains("| `⌘ G` | Find Next |"))
        XCTAssertTrue(readme.contains("| `⇧ ⌘ G` | Find Previous |"))
        XCTAssertNotEqual(
            graph.shortcut,
            findPrevious.shortcut,
            "one key event cannot safely name two visible commands")
    }

    /// The menu bar must not carry two menus with the same name.
    ///
    /// `CommandMenu("View")` does not add to the View menu AppKit already
    /// provides — it declares a *second* one. The bar then read
    /// "File Edit View View Editor", with Zoom In in one and Enter Full Screen
    /// in the other, and no way for a reader to know which to open. Verified
    /// against the running app through the accessibility hierarchy; pinned
    /// here because that check needs a launched app and this one does not.
    func testNoCommandMenuDuplicatesAMenuAppKitAlreadyProvides() throws {
        // Comments stripped: this file explains the bug it is guarding, and
        // the explanation necessarily spells the offending call out. A text
        // contract that reads its own rationale as a violation is a test that
        // fails for writing itself down.
        let menu = try code("app/MarkDev/WorkspaceCommands.swift")

        // The menus macOS builds for every app. Declaring a `CommandMenu` with
        // one of these names appends a duplicate rather than merging into it.
        for provided in ["File", "Edit", "View", "Window", "Help"] {
            XCTAssertFalse(
                menu.contains("CommandMenu(\"\(provided)\")"),
                "a CommandMenu named \(provided) is a second \(provided) menu; "
                    + "use CommandGroup with the matching placement instead")
        }

        XCTAssertTrue(
            menu.contains("CommandGroup(after: .toolbar)"),
            "the zoom commands must join the existing View menu")
        for command in [WorkspaceCommandID.zoomIn, .zoomOut, .resetZoom] {
            XCTAssertTrue(
                menu.contains("actionButton(.\(command.rawValue), action: .\(command.rawValue))"),
                "\(WorkspaceCommandCatalog.descriptor(for: command).title) must still be offered")
        }
    }

    /// The Help menu must not be an item that only reports its own absence.
    ///
    /// AppKit's default looks for a help book; MarkDev ships none, so
    /// "MarkDev Help" did nothing but raise "Help isn't available".
    func testTheHelpMenuPointsAtDocumentationThatExists() throws {
        let code = try code("app/MarkDev/WorkspaceCommands.swift")
        XCTAssertTrue(
            code.contains("CommandGroup(replacing: .help)"),
            "the default help item has no help book to open")
        XCTAssertTrue(code.contains("MarkDev Documentation"))

        // The destination is a path this repository actually contains, so the
        // menu cannot point at a page that was renamed away.
        XCTAssertTrue(
            FileManager.default.fileExists(
                atPath: repositoryRoot.appendingPathComponent("docs/README.md").path),
            "the Help menu names docs/README.md; it must exist")
        XCTAssertTrue(code.contains("docs/README.md"))
    }

    func testCloseTabOwnsCmdWAndCloseWindowUsesShiftCmdW() throws {
        let menu = try code("app/MarkDev/WorkspaceCommands.swift")
        let palette = try source("app/MarkDev/WorkspaceView.swift")

        XCTAssertEqual(WorkspaceCommandCatalog.shortcutDisplay(for: .closeTab), "⌘W")
        XCTAssertEqual(WorkspaceCommandCatalog.shortcutDisplay(for: .closeWindow), "⇧⌘W")
        XCTAssertTrue(
            menu.contains("CommandGroup(replacing: .saveItem)"),
            "Close Tab and Close Window must replace the default save/close group")
        XCTAssertTrue(
            menu.contains(".commandShortcut(.closeTab)"),
            "Close Tab must own Command-W via WorkspaceCommandCatalog")
        XCTAssertTrue(
            menu.contains(".commandShortcut(.closeWindow)"),
            "Close Window must move to Shift-Command-W via WorkspaceCommandCatalog")
        XCTAssertTrue(
            palette.contains("kind: .action(.closeTab), shortcut: \"⌘W\""),
            "the command palette must advertise Command-W for Close Tab")
    }

    /// Format menu must expose every `MarkdownFormatAction`, dispatch through
    /// the command palette as well, and introduce zero keyboard shortcut
    /// collisions across `WorkspaceCommands.swift`.
    func testFormatMenuCoversAllActionsAndHasZeroShortcutCollisions() throws {
        let menu = try code("app/MarkDev/WorkspaceCommands.swift")
        let workspace = try code("app/MarkDev/WorkspaceView.swift")

        XCTAssertTrue(
            menu.contains("CommandMenu(\"Format\")"),
            "Formatting commands must live in a dedicated Format menu"
        )
        for action in MarkdownFormatAction.allCases {
            XCTAssertTrue(
                menu.contains(".format(.\(action.rawValue))"),
                "Format menu is missing \(action.rawValue)"
            )
        }
        XCTAssertTrue(
            workspace.contains("MarkdownFormatAction.allCases"),
            "Command palette must include all MarkdownFormatAction entries"
        )
        XCTAssertTrue(
            workspace.contains("isEditorEditable: focusedMode != .reading"),
            "CommandAvailability must disable formatting in Reading mode"
        )
        XCTAssertTrue(
            workspace.contains("kind: .action(.toggleCalloutFold), shortcut: \"⌃⌘L\""),
            "the command palette must advertise the menu's chord for Toggle Callout Fold"
        )

        // Collect all catalog shortcuts, static literal shortcuts in
        // WorkspaceCommands.swift, and dynamic tab (⌘1..⌘9) / mode (⌃1..⌃3) chords.
        var seen: [String: String] = [:]
        for digit in 1...9 {
            seen["command+\(digit)"] = "Tab \(digit)"
        }
        for digit in 1...3 {
            seen["control+\(digit)"] = "EditorMode \(digit)"
        }
        // Not MarkDev's to give out: Apple lists it as full screen.
        seen["command+control+f"] = "Enter Full Screen (macOS)"
        for descriptor in WorkspaceCommandCatalog.all {
            guard let shortcut = descriptor.shortcut else { continue }
            let chord =
                "\(shortcut.modifiers.contractModifiers.joined(separator: "+"))+\(shortcut.key.contractKey.lowercased())"
            if let existing = seen[chord] {
                XCTFail(
                    "Duplicate shortcut chord \(chord) shared by '\(existing)' and '\(descriptor.title)'"
                )
            } else {
                seen[chord] = descriptor.title
            }
        }

        let normalized = menu.replacingOccurrences(of: "\n", with: " ")
        let actionButtonRegex = try NSRegularExpression(
            pattern: #"actionButton\(\s*"([^"]+)",\s*action:\s*[^,]+,\s*key:\s*("(?:\\.|[^"])*"|\.[A-Za-z]+)(?:,\s*modifiers:\s*(\[[^\]]+\]|\.[A-Za-z]+))?"#
        )
        let keyboardShortcutRegex = try NSRegularExpression(
            pattern: #"Button\("([^"]+)"\)[^{]*\{[^}]*\}\s*\.keyboardShortcut\(\s*("(?:\\.|[^"])*"|\.[A-Za-z]+)(?:,\s*modifiers:\s*(\[[^\]]+\]|\.[A-Za-z]+))?"#
        )

        func normalizedModifiers(_ raw: String?) -> String {
            guard let raw, !raw.isEmpty else { return "command" }
            let tokens = raw
                .replacingOccurrences(of: "[", with: "")
                .replacingOccurrences(of: "]", with: "")
                .split(separator: ",")
                .map { $0.trimmingCharacters(in: .whitespaces).trimmingCharacters(in: CharacterSet(charactersIn: ".")) }
                .filter { !$0.isEmpty }
                .sorted()
            return tokens.joined(separator: "+")
        }

        func recordMatches(_ regex: NSRegularExpression) {
            let ns = normalized as NSString
            let matches = regex.matches(
                in: normalized, range: NSRange(location: 0, length: ns.length))
            for match in matches {
                let title = ns.substring(with: match.range(at: 1))
                let rawKey = ns.substring(with: match.range(at: 2))
                let key = rawKey.trimmingCharacters(in: CharacterSet(charactersIn: "\"")).lowercased()
                let mods: String? =
                    match.range(at: 3).location != NSNotFound
                    ? ns.substring(with: match.range(at: 3))
                    : nil
                let chord = "\(normalizedModifiers(mods))+\(key)"
                if let existing = seen[chord] {
                    XCTFail("Duplicate shortcut chord \(chord) shared by '\(existing)' and '\(title)'")
                } else {
                    seen[chord] = title
                }
            }
        }

        recordMatches(actionButtonRegex)
        recordMatches(keyboardShortcutRegex)

        XCTAssertGreaterThanOrEqual(
            seen.count, 40,
            "Shortcut audit must parse all menu commands in WorkspaceCommands.swift"
        )
    }
}
