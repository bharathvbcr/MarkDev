//
//  DocumentUndoIsolationTests.swift
//  MarkDevKitTests
//

import AppKit
import SwiftUI
import XCTest

@testable import MarkDevKit

/// Undo belongs to one document, whatever pane or tab is on screen.
///
/// A pane keeps one text view and swaps the text inside it, and AppKit falls
/// back to the *window's* undo manager when the view's delegate supplies none.
/// Those two facts together let ⌘Z replay an edit made in one file onto
/// another, which autosave then wrote to disk.
@MainActor
final class DocumentUndoIsolationTests: XCTestCase {
    private let first = "# First\n\nThe first file says something.\n"
    private let second = "# Second\n\nThe second file says something else entirely.\n"

    private func makeStage(
        texts: [String], splitTexts: [String]? = nil, sharedSplit: Bool = false
    ) throws -> Stage {
        let stage = try Stage(texts: texts, splitTexts: splitTexts, sharedSplit: sharedSplit)
        addTeardownBlock { @MainActor in stage.window.orderOut(nil) }
        return stage
    }

    func testUndoAfterSwitchingTabsLeavesTheOtherFileAlone() throws {
        let stage = try makeStage(texts: [first, second])
        stage.select(0)
        stage.type("Added to the first. ", at: 9)
        let editedFirst = stage.text(0)
        XCTAssertNotEqual(editedFirst, first, "typing reaches the model")

        stage.select(1)
        XCTAssertEqual(stage.editor().markdown, second)
        stage.undo()
        XCTAssertEqual(stage.editor().markdown, second, "undo changed a file nobody edited")

        // The next keystroke is what hands the editor's text to the model, and
        // so to autosave.
        stage.type("!", at: 0)
        XCTAssertEqual(stage.text(1), "!" + second)
        XCTAssertEqual(stage.text(0), editedFirst)
    }

    /// An undo is reported to the model a runloop turn later. A switch that
    /// gets in first must not let it be reported as the next file's text.
    func testSwitchingTabsRightAfterUndoLeavesTheOtherFileAlone() throws {
        let stage = try makeStage(texts: [first, second])
        stage.select(0)
        stage.type("Added. ", at: 9)
        stage.undo()
        stage.select(1)
        XCTAssertEqual(stage.editor().markdown, second)
        XCTAssertEqual(stage.text(1), second)
    }

    /// The other order: the report arrives when the next tab is selected but
    /// the editor still shows the file that was undone.
    func testALateReportGoesToTheFileTheEditorShows() throws {
        let stage = try makeStage(texts: [first, second])
        stage.select(0)
        stage.type("Added. ", at: 9)
        stage.undo()
        let view = stage.editor()
        stage.selectWithoutUpdating(1)
        XCTAssertEqual(view.markdown, first, "the editor has not caught up")
        NotificationCenter.default.post(name: NSText.didChangeNotification, object: view)
        XCTAssertEqual(stage.text(1), second, "one file's text was written into another")
        XCTAssertEqual(stage.text(0), first)
        stage.refresh()
        stage.type("!", at: 0)
        XCTAssertEqual(stage.text(1), "!" + second, "later edits go to the new file")
        XCTAssertEqual(stage.text(0), first)
    }

    func testAnUndoneEditIsWhatTheFileHoldsAfterSwitchingAwayAndBack() throws {
        let stage = try makeStage(texts: [first, second])
        stage.select(0)
        stage.type("Added. ", at: 9)
        let edited = stage.text(0)
        stage.undo()
        stage.refresh()
        XCTAssertEqual(stage.text(0), first, "undo reaches the model")
        stage.select(1)
        stage.select(0)
        XCTAssertEqual(stage.editor().markdown, first)
        stage.redo()
        stage.refresh()
        XCTAssertEqual(stage.text(0), edited)
    }

    /// Equal text is not the same document: only the identity says the history
    /// has to change.
    func testUndoAfterSwitchingToAFileWithTheSameTextLeavesItAlone() throws {
        let stage = try makeStage(texts: [first, "!" + first])
        stage.select(0)
        stage.type("!", at: 0)
        stage.select(1)
        stage.undo()
        XCTAssertEqual(stage.editor().markdown, "!" + first)
    }

    func testUndoInOneSplitLeavesTheOtherSplitAlone() throws {
        let stage = try makeStage(texts: [first], splitTexts: [second])
        stage.type("Left edit. ", at: 9, pane: 0)
        let edited = stage.editor(0).markdown

        stage.focus(pane: 1)
        stage.undo(pane: 1)
        XCTAssertEqual(stage.editor(0).markdown, edited, "undo in one split changed the other")
        XCTAssertEqual(stage.editor(1).markdown, second)
    }

    /// The text under the history changed without the history knowing, as it
    /// does for a reload from disk or an edit in another split.
    func testUndoAfterTheTextIsReplacedLeavesTheNewTextAlone() throws {
        // One shorter than the recorded range, which used to throw, and one
        // longer, which used to lose the characters sitting there.
        for replacement in ["Short.\n", second] {
            let stage = try makeStage(texts: [first])
            stage.type("Added. ", at: 9)
            stage.replaceText(0, with: replacement)
            XCTAssertEqual(stage.editor().markdown, replacement)
            stage.undo()
            XCTAssertEqual(stage.editor().markdown, replacement)
        }
    }

    /// One file in two splits is one text in two views. An edit in either
    /// moves the text under the other's history.
    func testUndoWithOneFileInTwoSplitsNeverReplaysOntoMovedText() throws {
        let stage = try makeStage(texts: [first], sharedSplit: true)
        XCTAssertEqual(stage.editor(1).markdown, first, "both splits show the file")
        stage.type("Left edit. ", at: 9, pane: 0)
        stage.type("Right edit. ", at: 0, pane: 1)
        let both = "Right edit. # First\n\nLeft edit. The first file says something.\n"
        XCTAssertEqual(stage.editor(0).markdown, both)
        stage.undo(pane: 0)
        XCTAssertEqual(stage.editor(0).markdown, both, "the left edit is no longer at its range")
        stage.undo(pane: 1)
        XCTAssertEqual(
            stage.editor(1).markdown, "# First\n\nLeft edit. The first file says something.\n",
            "the last edit is still undoable where it was made")
    }

    /// Long files are parsed off the main thread, on a path of their own.
    func testUndoStaysWithItsFileWhenTheFilesAreLong() throws {
        let long = String(repeating: "A paragraph of plain words.\n\n", count: 4_000)
        let stage = try makeStage(texts: [long + "One.\n", long + "Two.\n"])
        stage.select(0)
        stage.type("Added. ", at: 0)
        stage.select(1)
        stage.undo()
        XCTAssertEqual(stage.editor().markdown, long + "Two.\n")
        stage.select(0)
        stage.undo()
        XCTAssertEqual(stage.editor().markdown, long + "One.\n")
    }

    func testUndoAndRedoStillWorkInOneFile() throws {
        let stage = try makeStage(texts: [first])
        stage.type("Added. ", at: 9)
        let edited = stage.editor().markdown
        stage.undo()
        XCTAssertEqual(stage.editor().markdown, first)
        stage.redo()
        XCTAssertEqual(stage.editor().markdown, edited)
    }

    /// Reading mode is read-only, and undo is an edit.
    func testUndoLeavesTheFileAloneInReadingMode() throws {
        let stage = try makeStage(texts: [first])
        stage.type("Added. ", at: 9)
        let edited = stage.editor().markdown
        stage.editor().mode = .reading
        stage.sendUndoCommand()
        XCTAssertEqual(stage.editor().markdown, edited)
        stage.editor().mode = .livePreview
        stage.sendUndoCommand()
        XCTAssertEqual(stage.editor().markdown, first, "the history is still there afterwards")
    }

    func testAFileKeepsItsHistoryWhileAnotherTabIsInFront() throws {
        let stage = try makeStage(texts: [first, second])
        stage.select(0)
        stage.type("Added. ", at: 9)
        let edited = stage.editor().markdown
        stage.select(1)
        stage.select(0)
        stage.undo()
        XCTAssertEqual(stage.editor().markdown, first, "looking at another tab lost the history")
        stage.redo()
        XCTAssertEqual(stage.editor().markdown, edited, "redo comes back with it")
    }

    /// The history is a list of ranges into the text the tab had when it was
    /// left. Anything that changes that text meanwhile makes it wrong.
    func testHistoryIsDroppedWhenTheFileChangedWhileItsTabWasBehind() throws {
        let stage = try makeStage(texts: [first, second])
        stage.select(0)
        stage.type("Added. ", at: 9)
        stage.select(1)
        stage.replaceText(0, with: "Changed on disk.\n")
        stage.select(0)
        stage.undo()
        XCTAssertEqual(stage.editor().markdown, "Changed on disk.\n")
    }

    /// AppKit folds consecutive typing into one action. A run started in one
    /// file must not continue into the next.
    func testTypingInTheNextFileIsItsOwnUndoStep() throws {
        let stage = try makeStage(texts: [first, second])
        stage.select(0)
        stage.type("ab", at: 9)
        let editedFirst = stage.text(0)
        stage.select(1)
        stage.type("cd", at: 11)
        stage.undo()
        XCTAssertEqual(stage.editor().markdown, second)
        stage.select(0)
        XCTAssertEqual(stage.editor().markdown, editedFirst)
        stage.undo()
        XCTAssertEqual(stage.editor().markdown, first)
    }

    /// ⌘Z goes through the window, which asks the first responder for its undo
    /// manager.
    func testTheUndoCommandReachesTheFocusedFile() throws {
        let stage = try makeStage(texts: [first], splitTexts: [second])
        stage.type("Left. ", at: 9, pane: 0)
        stage.type("Right. ", at: 10, pane: 1)
        let left = stage.editor(0).markdown
        let responder = try XCTUnwrap(stage.window.firstResponder)
        XCTAssertTrue(responder === stage.editor(1))
        XCTAssertTrue(responder.tryToPerform(Selector(("undo:")), with: nil))
        XCTAssertEqual(stage.editor(1).markdown, second)
        XCTAssertEqual(stage.editor(0).markdown, left)
    }

    func testAnEquallySpelledButDifferentlyEncodedFileDropsItsHistory() {
        let composed = "caf\u{E9} "
        let decomposed = "cafe\u{301} "
        XCTAssertEqual(composed, decomposed, "Swift calls these the same text")
        let id = UUID()
        let histories = DocumentUndoHistories(documentID: id)
        histories.current.registerUndo(withTarget: self) { _ in }
        histories.show(nil, text: "", outgoingText: composed)
        histories.show(id, text: decomposed, outgoingText: "")
        XCTAssertFalse(histories.current.canUndo)
    }

    func testClosingATabReleasesItsHistory() throws {
        let stage = try makeStage(texts: [first, second])
        weak var history: UndoManager?
        // Pools drained as the runloop would, or they hold it past the close.
        autoreleasepool {
            stage.select(0)
            stage.type("Added. ", at: 9)
            history = stage.editor().undoManager
            stage.select(1)
        }
        XCTAssertNotNil(history, "kept while the tab is open")
        autoreleasepool { stage.close(0) }
        XCTAssertNil(history)
    }

    func testHistoriesOfClosedFilesAreReleased() {
        let histories = DocumentUndoHistories(documentID: nil)
        let ids = (0..<3).map { _ in UUID() }
        for id in ids {
            histories.show(id, text: "", outgoingText: "")
            histories.current.registerUndo(withTarget: self) { _ in }
        }
        histories.show(nil, text: "", outgoingText: "")
        XCTAssertEqual(histories.parkedCount, 3)
        histories.keepOnly([ids[1]])
        XCTAssertEqual(histories.parkedCount, 1)
    }
}

/// The app's pane wiring, reduced to what undo depends on: one editor per
/// pane, bound to whichever document the pane has selected.
@MainActor
private final class Stage {
    let workspace = Workspace()
    let panes: [PaneID]
    let window: NSWindow
    private let hosting: NSHostingView<StageView>
    private var ids: [[OpenDocument.ID]] = []
    private var updates = 0

    /// `splitTexts` opens a second pane with files of its own; `sharedSplit`
    /// one that shows the first pane's current file.
    init(texts: [String], splitTexts: [String]? = nil, sharedSplit: Bool = false) throws {
        let left = workspace.focusedPane
        var panes = [left]
        if splitTexts != nil {
            panes.append(workspace.split(left, edge: .trailing))
        }
        for (pane, texts) in zip(panes, [texts, splitTexts ?? []]) {
            var opened: [OpenDocument.ID] = []
            for text in texts {
                opened.append(try XCTUnwrap(workspace.openUntitledDocument(text: text, in: pane)))
            }
            ids.append(opened)
        }
        if sharedSplit {
            panes.append(workspace.split(left, edge: .trailing))
        }
        self.panes = panes
        hosting = NSHostingView(rootView: StageView(workspace: workspace, panes: panes, update: 0))
        window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 900, height: 500),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        refresh()
    }

    func text(_ index: Int, pane: Int = 0) -> String? {
        workspace.panes[panes[pane]]?.documents.first { $0.id == ids[pane][index] }?.text
    }

    func editor(_ pane: Int = 0) -> MarkdownTextView {
        let found = Self.editors(in: hosting).sorted {
            $0.convert(NSPoint.zero, to: nil).x < $1.convert(NSPoint.zero, to: nil).x
        }
        return found[pane]
    }

    func select(_ index: Int, pane: Int = 0) {
        workspace.select(ids[pane][index], in: panes[pane])
        refresh()
    }

    func selectWithoutUpdating(_ index: Int, pane: Int = 0) {
        workspace.select(ids[pane][index], in: panes[pane])
    }

    func close(_ index: Int, pane: Int = 0) {
        workspace.close(ids[pane][index], in: panes[pane])
        refresh()
    }

    /// Changes a document behind the editor's back, as a reload does.
    func replaceText(_ index: Int, pane: Int = 0, with text: String) {
        guard var document = workspace.panes[panes[pane]]?.documents
            .first(where: { $0.id == ids[pane][index] })
        else { return XCTFail("no such document") }
        document.text = text
        XCTAssertTrue(workspace.replace(document: document))
        refresh()
    }

    func focus(pane: Int) {
        XCTAssertTrue(window.makeFirstResponder(editor(pane)))
    }

    func type(_ text: String, at location: Int, pane: Int = 0) {
        focus(pane: pane)
        let view = editor(pane)
        view.setSelectedRange(NSRange(location: location, length: 0))
        view.insertText(text, replacementRange: view.selectedRange())
        refresh()
    }

    /// Undoes without letting SwiftUI update afterwards: an update may replace
    /// the text, and would hide what the undo did.
    func undo(pane: Int = 0) { editor(pane).undoManager?.undo() }
    /// What ⌘Z does: up from the first responder to the window.
    func sendUndoCommand() {
        window.firstResponder?.tryToPerform(Selector(("undo:")), with: nil)
    }
    func redo(pane: Int = 0) { editor(pane).undoManager?.redo() }

    /// Lets SwiftUI update and the editor catch up, as the runloop would.
    func refresh() {
        updates += 1
        hosting.rootView = StageView(workspace: workspace, panes: panes, update: updates)
        let deadline = Date(timeIntervalSinceNow: 5)
        repeat {
            hosting.layoutSubtreeIfNeeded()
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        } while Self.editors(in: hosting).contains { !$0.hasSettledAfterTextChanges }
            && Date() < deadline
    }

    private static func editors(in view: NSView) -> [MarkdownTextView] {
        if let editor = view as? MarkdownTextView { return [editor] }
        return view.subviews.flatMap { editors(in: $0) }
    }
}

private struct StageView: View {
    let workspace: Workspace
    let panes: [PaneID]
    /// Differs on every refresh, so SwiftUI always updates the editors.
    let update: Int

    var body: some View {
        HStack(spacing: 0) {
            ForEach(panes, id: \.self) { pane in
                let document = workspace.document(in: pane)?.id
                MarkdownEditorView(
                    text: Binding(
                        get: { workspace.document(in: pane)?.text ?? "" },
                        set: { workspace.apply(text: $0, in: pane, to: document) }),
                    documentID: document,
                    openDocumentIDs: Set(
                        workspace.panes[pane]?.documents.map(\.id) ?? []),
                    mode: .livePreview,
                    documentDirectory: URL(fileURLWithPath: "/tmp/update-\(update)"))
            }
        }
    }
}
