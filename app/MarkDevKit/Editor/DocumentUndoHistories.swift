//
//  DocumentUndoHistories.swift
//  MarkDevKit
//
//  One undo history per document, for an editor that shows many.
//

import Foundation

/// Keeps each document's undo history apart while one text view shows them in
/// turn.
///
/// An undo action is a range and a string. It is only right for the exact text
/// it was recorded against: replayed on anything else it rewrites whatever sits
/// at that range, or runs past the end of the storage. So a history is put
/// aside with the text it belongs to, and comes back only if the document still
/// holds that text. An edit in another split, or a reload from disk, is enough
/// to retire it.
@MainActor
final class DocumentUndoHistories {
    private struct Parked {
        let undoManager: UndoManager
        let text: String
    }

    /// The history of the document on screen.
    private(set) var current = UndoManager()
    /// Always empty: what a view that may not be edited has to undo.
    let readOnly = UndoManager()
    private var documentID: UUID?
    private var parked: [UUID: Parked] = [:]

    init(documentID: UUID?) {
        self.documentID = documentID
    }

    var parkedCount: Int { parked.count }

    func isShowing(_ id: UUID?) -> Bool { documentID == id }

    /// Swaps to the history of `id`, whose text is `text`, putting the outgoing
    /// one aside with `outgoingText`, the text the editor holds for it.
    func show(_ id: UUID?, text: String, outgoingText: String) {
        guard !isShowing(id) else { return }
        if let documentID, current.canUndo || current.canRedo {
            parked[documentID] = Parked(undoManager: current, text: outgoingText)
        }
        // Unit by unit: `==` calls "é" as one code point and as two the same
        // text, and every range after it would be off by one.
        if let id, let returning = parked.removeValue(forKey: id),
            returning.text.utf16.elementsEqual(text.utf16)
        {
            current = returning.undoManager
        } else {
            current = UndoManager()
        }
        documentID = id
    }

    /// Drops the history of the document on screen: its text was replaced by
    /// something other than the reader's own edits.
    func discardCurrent() { current.removeAllActions() }

    /// Releases the histories of documents that are no longer open.
    func keepOnly(_ open: Set<UUID>) {
        guard !parked.isEmpty else { return }
        parked = parked.filter { open.contains($0.key) }
    }
}
