//
//  DocumentFocusManager.swift
//  MarkDevKit
//
//  Keyboard focus traversal state for interactive elements indexed by
//  DocumentAccessibilityIndex.
//

@preconcurrency import AppKit
import Foundation

/// Manages explicit keyboard focus over interactive elements inside a
/// ``MarkdownTextView`` (task checkboxes, foldable callout headers, block
/// action chips, and HTML flow links).
///
/// Inactive by default so normal text editing keys (arrows, Space, Return) are
/// never intercepted until the user explicitly enters interactive element focus
/// via a menu command, command palette action, or keyboard shortcut.
@MainActor
public final class DocumentFocusManager {
    /// Identifier of the currently focused interactive node, if any.
    public private(set) var focusedNodeID: DocumentAccessibilityIndex.NodeID?

    /// Whether interactive element focus mode is currently active.
    public var isActive: Bool { focusedNodeID != nil }

    public init() {}

    /// Returns the currently focused node in `index`, if still present.
    public func focusedNode(in index: DocumentAccessibilityIndex) -> DocumentAccessibilityIndex.Node? {
        guard let id = focusedNodeID else { return nil }
        return index.interactiveNodes.first { $0.id == id }
    }

    /// Moves focus to the next interactive node in document order, wrapping
    /// around at the end. When inactive, selects the first interactive node at
    /// or after `caretOffset` (wrapping to the first node if none follow).
    @discardableResult
    public func focusNext(
        in index: DocumentAccessibilityIndex,
        fromOffset caretOffset: Int = 0
    ) -> DocumentAccessibilityIndex.Node? {
        let items = index.interactiveNodes
        guard !items.isEmpty else {
            focusedNodeID = nil
            return nil
        }

        if let currentID = focusedNodeID,
            let currentIndex = items.firstIndex(where: { $0.id == currentID })
        {
            let nextIndex = (currentIndex + 1) % items.count
            let next = items[nextIndex]
            focusedNodeID = next.id
            return next
        }

        let target = items.first { $0.range.location >= caretOffset } ?? items[0]
        focusedNodeID = target.id
        return target
    }

    /// Moves focus to the previous interactive node in document order, wrapping
    /// around at the start. When inactive, selects the last interactive node at
    /// or before `caretOffset` (wrapping to the last node if none precede it).
    @discardableResult
    public func focusPrevious(
        in index: DocumentAccessibilityIndex,
        fromOffset caretOffset: Int = 0
    ) -> DocumentAccessibilityIndex.Node? {
        let items = index.interactiveNodes
        guard !items.isEmpty else {
            focusedNodeID = nil
            return nil
        }

        if let currentID = focusedNodeID,
            let currentIndex = items.firstIndex(where: { $0.id == currentID })
        {
            let previousIndex = (currentIndex - 1 + items.count) % items.count
            let previous = items[previousIndex]
            focusedNodeID = previous.id
            return previous
        }

        let target = items.last { $0.range.location <= caretOffset } ?? items[items.count - 1]
        focusedNodeID = target.id
        return target
    }

    /// Directly focuses a specific interactive node if present in `index`.
    @discardableResult
    public func focus(
        id: DocumentAccessibilityIndex.NodeID,
        in index: DocumentAccessibilityIndex
    ) -> DocumentAccessibilityIndex.Node? {
        guard let node = index.interactiveNodes.first(where: { $0.id == id }) else {
            return nil
        }
        focusedNodeID = node.id
        return node
    }

    /// Exits interactive element focus mode and returns to normal text editing.
    public func clearFocus() {
        focusedNodeID = nil
    }

    /// Reconciles focus after a document edit or restyle. Keeps focus on the
    /// same node ID when it still exists; otherwise clears focus so stale
    /// outlines are never painted.
    public func reconcile(with index: DocumentAccessibilityIndex) {
        guard let id = focusedNodeID else { return }
        if !index.interactiveNodes.contains(where: { $0.id == id }) {
            focusedNodeID = nil
        }
    }
}
