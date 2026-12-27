import AppKit
import SwiftUI
import XCTest

@testable import MarkDevKit

/// Undo has to reach the document model, not only the screen.
///
/// AppKit replays undo and redo straight into the storage without calling
/// `didChangeText`, so nothing tells the binding. The model then keeps the
/// text the reader just undid: Save writes it, and the next view update pushes
/// it back into the editor.
@MainActor
final class EditorUndoBindingTests: XCTestCase {
    func testUndoAndRedoReachTheBinding() throws {
        let source = "# Title\n\nOne plain sentence.\n"
        var text = source
        let hosting = NSHostingView(
            rootView: MarkdownEditorView(text: Binding(get: { text }, set: { text = $0 })))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        window.layoutIfNeeded()

        let view = try XCTUnwrap(Self.editor(in: hosting))
        XCTAssertTrue(window.makeFirstResponder(view))
        view.setSelectedRange(NSRange(location: 9, length: 0))
        view.insertText("Added. ", replacementRange: view.selectedRange())
        settle(view)
        let edited = view.markdown
        XCTAssertNotEqual(edited, source)
        XCTAssertEqual(text, edited, "typing reaches the model")

        XCTAssertEqual(view.undoManager?.canUndo, true)
        view.undoManager?.undo()
        settle(view)
        XCTAssertEqual(view.markdown, source, "undo restores the screen")
        XCTAssertEqual(text, source, "undo reaches the model")

        view.undoManager?.redo()
        settle(view)
        XCTAssertEqual(view.markdown, edited)
        XCTAssertEqual(text, edited, "redo reaches the model")
    }

    /// SwiftUI may refresh the editor for any reason in the instant between an
    /// undo and the catch-up that reports it. The model is one edit behind then,
    /// and must not be mistaken for a newer document.
    func testAViewUpdateRightAfterUndoDoesNotPutTheTextBack() throws {
        let source = "# Title\n\nOne plain sentence.\n"
        let model = Model(text: source)
        let hosting = NSHostingView(rootView: Host(model: model))
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 600, height: 400),
            styleMask: [.titled], backing: .buffered, defer: false)
        window.contentView = hosting
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil) }
        window.layoutIfNeeded()

        let view = try XCTUnwrap(Self.editor(in: hosting))
        XCTAssertTrue(window.makeFirstResponder(view))
        view.setSelectedRange(NSRange(location: 9, length: 0))
        view.insertText("Added. ", replacementRange: view.selectedRange())
        settle(view)
        XCTAssertEqual(model.text, view.markdown)

        view.undoManager?.undo()
        // No runloop turn in between: this is the refresh that wins the race.
        hosting.rootView = Host(model: model, refresh: 1)
        hosting.layoutSubtreeIfNeeded()
        XCTAssertEqual(view.markdown, source, "a refresh must not undo the undo")

        settle(view)
        XCTAssertEqual(view.markdown, source)
        XCTAssertEqual(model.text, source)
    }

    private final class Model {
        var text: String
        init(text: String) { self.text = text }
    }

    private struct Host: View {
        let model: Model
        var refresh = 0
        var body: some View {
            MarkdownEditorView(
                text: Binding(get: { model.text }, set: { model.text = $0 }),
                documentDirectory: URL(fileURLWithPath: "/tmp/refresh-\(refresh)"))
        }
    }

    private func settle(_ view: MarkdownTextView) {
        let deadline = Date(timeIntervalSinceNow: 5)
        repeat {
            RunLoop.main.run(until: Date(timeIntervalSinceNow: 0.02))
        } while !view.hasSettledAfterTextChanges && Date() < deadline
        XCTAssertTrue(view.hasSettledAfterTextChanges)
    }

    private static func editor(in view: NSView) -> MarkdownTextView? {
        if let editor = view as? MarkdownTextView { return editor }
        return view.subviews.lazy.compactMap { editor(in: $0) }.first
    }
}
