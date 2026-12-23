//
//  DocumentAccessibilityIndex.swift
//  MarkDevKit
//
//  Shared semantic accessibility tree derived from the parsed Markdown AST,
//  bridged into NSAccessibility across Live Preview, Reading Mode, Peek, and
//  Quick Look with lazy geometry resolution.
//

@preconcurrency import AppKit
import Foundation

/// An ordered, deterministic semantic index of custom-drawn and interactive
/// elements in a Markdown document.
///
/// Built from ``ParsedDocument`` and ``RenderedBlocks`` rather than from live
/// `NSTextLayoutFragment` instances, so Live Preview, Reading Mode,
/// ``PeekPanel``, and `MarkDevQuickLook` expose the exact same accessibility
/// structure without paying for eager full-document layout.
///
/// Screen rectangles are resolved lazily on demand through `NSTextLayoutManager`
/// when VoiceOver or ``DocumentFocusManager`` asks for an element's frame.
public struct DocumentAccessibilityIndex: Sendable, Equatable {
    /// Stable identifier for one indexed semantic node within a parse snapshot.
    public struct NodeID: Sendable, Equatable, Hashable {
        public let rawValue: String

        public init(_ rawValue: String) {
            self.rawValue = rawValue
        }
    }

    /// Semantic category of an indexed document element.
    public enum Kind: Sendable, Equatable, Hashable {
        case task(checked: Bool, status: String?)
        case callout(kind: CalloutKind, title: String, foldable: Bool, isFolded: Bool)
        case codeBlock(language: String?)
        case diagram(source: String)
        case math(source: String)
        case image(alt: String, source: String)
        case noteEmbed(title: String, source: String)
        case htmlTable(rowCount: Int, columnCount: Int)
        case htmlTableRow(rowIndex: Int)
        case htmlTableCell(rowIndex: Int, columnIndex: Int, isHeader: Bool)
        case htmlFlow
        case htmlLink(href: String, linkIndex: Int)
        case blockControl(control: BlockControl, blockRange: NSRange)
    }

    /// One semantic node in the document's accessibility tree.
    public struct Node: Sendable, Equatable, Hashable {
        public let id: NodeID
        public let kind: Kind
        /// UTF-16 character range of the backing Markdown construct.
        public let range: NSRange
        public let label: String
        public let value: String?
        /// Whether this node participates in keyboard focus traversal.
        public let isInteractive: Bool
        /// Whether activating this node performs an action in the current mode
        /// and target (mutating actions are disabled in Quick Look / read-only).
        public let isActionable: Bool
        public let children: [Node]

        public init(
            id: NodeID,
            kind: Kind,
            range: NSRange,
            label: String,
            value: String? = nil,
            isInteractive: Bool = false,
            isActionable: Bool = false,
            children: [Node] = []
        ) {
            self.id = id
            self.kind = kind
            self.range = range
            self.label = label
            self.value = value
            self.isInteractive = isInteractive
            self.isActionable = isActionable
            self.children = children
        }

        /// The `NSAccessibility.Role` exposed to VoiceOver for this node.
        public var accessibilityRole: NSAccessibility.Role {
            switch kind {
            case .task:
                return .checkBox
            case .callout(_, _, let foldable, _):
                return foldable ? .disclosureTriangle : .group
            case .codeBlock:
                return .group
            case .diagram, .math, .image:
                return .image
            case .noteEmbed, .htmlFlow:
                return .group
            case .htmlTable:
                return .table
            case .htmlTableRow:
                return .row
            case .htmlTableCell:
                return .cell
            case .htmlLink:
                return .link
            case .blockControl:
                return .button
            }
        }
    }

    /// Top-level semantic nodes in deterministic document order.
    public let nodes: [Node]
    /// Flat, document-ordered list of keyboard-focusable interactive nodes.
    public let interactiveNodes: [Node]

    public static let empty = DocumentAccessibilityIndex(nodes: [], interactiveNodes: [])

    private init(nodes: [Node], interactiveNodes: [Node]) {
        self.nodes = nodes
        self.interactiveNodes = interactiveNodes
    }

    /// Builds a deterministic semantic index from the current parse state.
    ///
    /// - Parameters:
    ///   - document: The parsed Markdown AST (`blocks`, `spans`).
    ///   - rendered: Blocks rendered as rich content (diagrams, math, images, HTML).
    ///   - text: Backing UTF-16 document text for reading task/callout labels.
    ///   - mode: Current editor mode (`.livePreview`, `.reading`, `.source`).
    ///   - hidden: Collapsed ranges, determining whether rendered blocks are active.
    ///   - toggledCallouts: Starting offsets of callouts whose fold state was toggled.
    ///   - toggledFailedBlocks: Starting offsets of failed rendered blocks showing source.
    ///   - failedBlocks: Starting offsets of rendered blocks currently showing a
    ///     failure banner in place of their picture.
    ///   - isQuickLook: True when compiling or previewing under Quick Look's read-only boundary.
    public init(
        document: ParsedDocument,
        rendered: RenderedBlocks,
        text: NSString?,
        mode: EditorMode,
        hidden: HiddenRanges,
        toggledCallouts: Set<Int> = [],
        toggledFailedBlocks: Set<Int> = [],
        failedBlocks: Set<Int> = [],
        isQuickLook: Bool = false
    ) {
        let length = text?.length ?? 0
        var built: [(order: Int, node: Node)] = []

        // 1. Task checkboxes from parsed.spans.
        for span in document.spans where span.kind == .taskMarker {
            let checked = (span.data & 1) == 1
            let status = Self.taskStatus(for: span, in: text)
            let lineText = Self.taskTitle(for: span, in: text)
            let label = lineText.isEmpty ? "Task" : lineText
            let canToggle = !isQuickLook && mode != .reading
            let node = Node(
                id: NodeID("task:\(span.range.location)"),
                kind: .task(checked: checked, status: status),
                range: span.range,
                label: label,
                value: checked ? "checked" : "unchecked",
                isInteractive: true,
                isActionable: canToggle)
            built.append((0, node))
        }

        // 2. Callouts from parsed.blocks.
        for block in document.blocks where block.kind == .callout {
            let calloutKind = block.calloutKind ?? .note
            let fold = block.calloutFold ?? .fixed
            let foldable = fold != .fixed
            let isFolded = foldable && ((fold == .collapsed) != toggledCallouts.contains(block.range.location))
            let title = Self.calloutTitle(for: block, kind: calloutKind, in: text)
            let canFold = foldable && !isQuickLook && mode != .source
            let label: String
            if foldable {
                label = "\(title), \(isFolded ? "collapsed" : "expanded") callout"
            } else {
                label = "\(title) callout"
            }
            let node = Node(
                id: NodeID("callout:\(block.range.location)"),
                kind: .callout(kind: calloutKind, title: title, foldable: foldable, isFolded: isFolded),
                range: block.range,
                label: label,
                value: foldable ? (isFolded ? "collapsed" : "expanded") : nil,
                isInteractive: foldable && mode != .source,
                isActionable: canFold)
            built.append((1, node))
        }

        // 3. Rendered blocks (diagrams, math, images, note embeds, HTML tables & flows).
        var renderedBlockRanges: [NSRange] = []
        if mode != .source {
            for entry in rendered.entries where hidden.covers(entry.range) {
                let range = Self.clamp(entry.range, length: length)
                renderedBlockRanges.append(range)
                if let node = Self.makeRenderedNode(
                    entry: entry,
                    range: range,
                    hasFailed: failedBlocks.contains(entry.range.location),
                    isQuickLook: isQuickLook)
                {
                    built.append((2, node))
                }
            }
        }

        // 4. Code blocks (and revealed math/mermaid fences showing source).
        for block in document.blocks {
            let isCodeLike: Bool
            switch block.kind {
            case .codeBlock:
                isCodeLike = true
            case .mermaidBlock, .mathBlock:
                // Only index as a code block when not currently replaced by rendered content.
                isCodeLike = !renderedBlockRanges.contains {
                    NSIntersectionRange($0, block.range).length > 0
                }
            default:
                isCodeLike = false
            }
            guard isCodeLike else { continue }
            let range = Self.clamp(block.range, length: length)
            let language = block.info?.trimmingCharacters(in: .whitespacesAndNewlines)
            let normalizedLang = (language?.isEmpty == false) ? language : nil
            let label = normalizedLang.map { "\($0) code block" } ?? "Code block"
            var children: [Node] = []
            if !isQuickLook {
                let copyLabel = normalizedLang.map { "Copy \($0) code" } ?? "Copy code"
                children.append(
                    Node(
                        id: NodeID("control:copy:\(range.location)"),
                        kind: .blockControl(control: .copy, blockRange: range),
                        range: range,
                        label: copyLabel,
                        isInteractive: true,
                        isActionable: true))
                if toggledFailedBlocks.contains(range.location) {
                    children.append(
                        Node(
                            id: NodeID("control:toggleSource:\(range.location)"),
                            kind: .blockControl(control: .toggleSource, blockRange: range),
                            range: range,
                            label: "Hide source",
                            isInteractive: true,
                            isActionable: true))
                }
            }
            let node = Node(
                id: NodeID("code:\(range.location)"),
                kind: .codeBlock(language: normalizedLang),
                range: range,
                label: label,
                isInteractive: false,
                isActionable: false,
                children: children)
            built.append((3, node))
        }

        built.sort { lhs, rhs in
            if lhs.node.range.location != rhs.node.range.location {
                return lhs.node.range.location < rhs.node.range.location
            }
            if lhs.order != rhs.order {
                return lhs.order < rhs.order
            }
            return lhs.node.id.rawValue < rhs.node.id.rawValue
        }

        let topLevel = built.map(\.node)
        var interactive: [Node] = []
        Self.collectInteractive(from: topLevel, into: &interactive)
        self.init(nodes: topLevel, interactiveNodes: interactive)
    }

    /// Looks up any node (top-level or nested) by its stable identifier.
    public func node(for id: NodeID) -> Node? {
        Self.findNode(id: id, in: nodes)
    }

    private static func findNode(id: NodeID, in list: [Node]) -> Node? {
        for node in list {
            if node.id == id { return node }
            if let found = findNode(id: id, in: node.children) { return found }
        }
        return nil
    }

    private static func collectInteractive(from list: [Node], into result: inout [Node]) {
        for node in list {
            if node.isInteractive {
                result.append(node)
            }
            if !node.children.isEmpty {
                collectInteractive(from: node.children, into: &result)
            }
        }
    }

    private static func makeRenderedNode(
        entry: RenderedBlocks.Entry,
        range: NSRange,
        hasFailed: Bool,
        isQuickLook: Bool
    ) -> Node? {
        let block = entry.content
        switch block.kind {
        case .htmlComment:
            return nil
        case .math:
            let children = renderedControls(
                range: range, zoomLabel: "Zoom math formula",
                hasFailed: hasFailed, isQuickLook: isQuickLook)
            return Node(
                id: NodeID("math:\(range.location)"),
                kind: .math(source: block.source),
                range: range,
                label: "Math formula: \(block.source)",
                children: children)
        case .diagram:
            let children = renderedControls(
                range: range, zoomLabel: "Zoom Mermaid diagram",
                hasFailed: hasFailed, isQuickLook: isQuickLook)
            return Node(
                id: NodeID("diagram:\(range.location)"),
                kind: .diagram(source: block.source),
                range: range,
                label: "Mermaid diagram: \(block.source)",
                children: children)
        case .image(let alt):
            let label = alt.isEmpty ? "Image: \(block.source)" : alt
            var children: [Node] = []
            if !isQuickLook {
                children.append(
                    Node(
                        id: NodeID("control:zoom:\(range.location)"),
                        kind: .blockControl(control: .zoom, blockRange: range),
                        range: range,
                        label: "Zoom \(label)",
                        isInteractive: true,
                        isActionable: true))
            }
            return Node(
                id: NodeID("image:\(range.location)"),
                kind: .image(alt: alt, source: block.source),
                range: range,
                label: label,
                children: children)
        case .noteEmbed(let title):
            return Node(
                id: NodeID("embed:\(range.location)"),
                kind: .noteEmbed(title: title, source: block.source),
                range: range,
                label: "Embedded note: \(title)")
        case .htmlFlow(let flow):
            return makeHTMLFlowNode(flow: flow, range: range, isQuickLook: isQuickLook)
        }
    }

    /// The chip a formula or diagram offers, matching what the fragment draws:
    /// Zoom on a picture, Show source on the banner that stands in for one.
    /// Once the source is showing the block is indexed as a code block, which
    /// carries the Hide source half under the same identifier.
    private static func renderedControls(
        range: NSRange, zoomLabel: String, hasFailed: Bool, isQuickLook: Bool
    ) -> [Node] {
        guard !isQuickLook else { return [] }
        let control: BlockControl = hasFailed ? .toggleSource : .zoom
        return [
            Node(
                id: NodeID("control:\(hasFailed ? "toggleSource" : "zoom"):\(range.location)"),
                kind: .blockControl(control: control, blockRange: range),
                range: range,
                label: hasFailed ? "Show source" : zoomLabel,
                isInteractive: true,
                isActionable: true)
        ]
    }

    private static func makeHTMLFlowNode(
        flow: HTMLFlow,
        range: NSRange,
        isQuickLook: Bool
    ) -> Node {
        var nextLinkIndex = 0
        if let rows = flow.rows {
            var maxColumns = 0
            var rowNodes: [Node] = []
            rowNodes.reserveCapacity(rows.count)
            for (rowIndex, row) in rows.enumerated() {
                let rowSpanSum = row.reduce(0) { $0 + max($1.columnSpan, 1) }
                maxColumns = max(maxColumns, rowSpanSum)
                var cellNodes: [Node] = []
                cellNodes.reserveCapacity(row.count)
                for (columnIndex, cell) in row.enumerated() {
                    let cellLinks = extractHTMLLinks(
                        from: cell.items,
                        range: range,
                        startIndex: &nextLinkIndex,
                        isQuickLook: isQuickLook)
                    let cellText = cell.plainText
                    let isHeader = rowIndex == 0 && cell.headingLevel != nil
                    let cellLabel = cellText.isEmpty ? "Empty cell" : cellText
                    cellNodes.append(
                        Node(
                            id: NodeID("htmlcell:\(range.location):\(rowIndex):\(columnIndex)"),
                            kind: .htmlTableCell(
                                rowIndex: rowIndex, columnIndex: columnIndex, isHeader: isHeader),
                            range: range,
                            label: cellLabel,
                            value: cellText.isEmpty ? nil : cellText,
                            children: cellLinks))
                }
                let rowText = row.map(\.plainText).filter { !$0.isEmpty }.joined(separator: " ")
                let rowLabel = rowText.isEmpty ? "Row \(rowIndex + 1)" : rowText
                rowNodes.append(
                    Node(
                        id: NodeID("htmlrow:\(range.location):\(rowIndex)"),
                        kind: .htmlTableRow(rowIndex: rowIndex),
                        range: range,
                        label: rowLabel,
                        children: cellNodes))
            }
            let summary = "HTML table, \(rows.count) \(rows.count == 1 ? "row" : "rows"), \(maxColumns) \(maxColumns == 1 ? "column" : "columns")"
            return Node(
                id: NodeID("htmltable:\(range.location)"),
                kind: .htmlTable(rowCount: rows.count, columnCount: maxColumns),
                range: range,
                label: summary,
                children: rowNodes)
        }

        let links = extractHTMLLinks(
            from: flow.items,
            range: range,
            startIndex: &nextLinkIndex,
            isQuickLook: isQuickLook)
        let spoken = flow.plainText
        return Node(
            id: NodeID("htmlflow:\(range.location)"),
            kind: .htmlFlow,
            range: range,
            label: spoken.isEmpty ? "HTML content" : spoken,
            children: links)
    }

    private static func extractHTMLLinks(
        from items: [HTMLFlow.Item],
        range: NSRange,
        startIndex: inout Int,
        isQuickLook: Bool
    ) -> [Node] {
        var nodes: [Node] = []
        var activeHref: String?
        var activeLabelParts: [String] = []

        func flushActiveRunLink() {
            guard let href = activeHref else { return }
            let index = startIndex
            startIndex += 1
            let joined = activeLabelParts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
            let label = joined.isEmpty ? href : joined
            let openable = !isQuickLook && HTMLFlowLink.openableURL(href) != nil
            nodes.append(
                Node(
                    id: NodeID("htmllink:\(range.location):\(index)"),
                    kind: .htmlLink(href: href, linkIndex: index),
                    range: range,
                    label: label,
                    value: href,
                    isInteractive: true,
                    isActionable: openable))
            activeHref = nil
            activeLabelParts = []
        }

        for item in items {
            switch item {
            case .image(let image):
                flushActiveRunLink()
                if let href = image.href, !href.isEmpty {
                    let index = startIndex
                    startIndex += 1
                    let label = image.alt.isEmpty ? href : image.alt
                    let openable = !isQuickLook && HTMLFlowLink.openableURL(href) != nil
                    nodes.append(
                        Node(
                            id: NodeID("htmllink:\(range.location):\(index)"),
                            kind: .htmlLink(href: href, linkIndex: index),
                            range: range,
                            label: label,
                            value: href,
                            isInteractive: true,
                            isActionable: openable))
                }
            case .run(let run):
                if let href = run.href, !href.isEmpty {
                    if activeHref == href {
                        activeLabelParts.append(run.text)
                    } else {
                        flushActiveRunLink()
                        activeHref = href
                        activeLabelParts = [run.text]
                    }
                } else {
                    flushActiveRunLink()
                }
            case .lineBreak:
                flushActiveRunLink()
            }
        }
        flushActiveRunLink()
        return nodes
    }

    private static func taskStatus(for span: StyleSpan, in text: NSString?) -> String? {
        guard let text, span.range.location >= 0,
            NSMaxRange(span.range) <= text.length, span.range.length >= 3
        else { return nil }
        let raw = text.substring(with: span.range)
        let inner = raw.dropFirst().dropLast().trimmingCharacters(in: .whitespaces)
        return inner.isEmpty ? nil : inner
    }

    private static func taskTitle(for span: StyleSpan, in text: NSString?) -> String {
        guard let text, text.length > 0, span.range.location >= 0,
            span.range.location < text.length
        else { return "" }
        let line = text.lineRange(for: NSRange(location: span.range.location, length: 0))
        let afterMarker = min(NSMaxRange(span.range), NSMaxRange(line))
        let remaining = NSRange(location: afterMarker, length: max(0, NSMaxRange(line) - afterMarker))
        return text.substring(with: remaining).trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func calloutTitle(
        for block: BlockDescriptor,
        kind: CalloutKind,
        in text: NSString?
    ) -> String {
        guard let text, text.length > 0, block.range.location >= 0,
            block.range.location < text.length
        else { return kind.title }
        let lineRange = text.lineRange(for: NSRange(location: block.range.location, length: 0))
        let line = text.substring(with: lineRange)
        if let closeBracket = line.firstIndex(of: "]") {
            var cursor = line.index(after: closeBracket)
            if cursor < line.endIndex, line[cursor] == "+" || line[cursor] == "-" {
                cursor = line.index(after: cursor)
            }
            let custom = CalloutKind.plainTitle(String(line[cursor...]))
            if !custom.isEmpty { return custom }
        }
        return kind.title
    }

    private static func clamp(_ range: NSRange, length: Int) -> NSRange {
        guard length > 0 else { return NSRange(location: 0, length: 0) }
        let start = min(max(range.location, 0), length)
        let end = min(max(range.location + range.length, start), length)
        return NSRange(location: start, length: end - start)
    }
}

/// An `NSAccessibilityElement` projecting one ``DocumentAccessibilityIndex/Node``
/// into AppKit's accessibility hierarchy.
///
/// Geometry is resolved lazily on demand via the owning ``MarkdownTextView``
/// so long documents never trigger eager full-document TextKit 2 layout passes.
@MainActor
public final class DocumentAccessibilityElement: NSAccessibilityElement {
    public let node: DocumentAccessibilityIndex.Node
    private weak var textView: MarkdownTextView?
    private weak var parentObject: AnyObject?
    private lazy var childElements: [DocumentAccessibilityElement] = node.children.map { child in
        DocumentAccessibilityElement(node: child, textView: textView, parent: self)
    }

    init(
        node: DocumentAccessibilityIndex.Node,
        textView: MarkdownTextView?,
        parent: AnyObject?
    ) {
        self.node = node
        self.textView = textView
        self.parentObject = parent
        super.init()
    }

    public override func accessibilityParent() -> Any? {
        parentObject ?? textView
    }

    public override func accessibilityRole() -> NSAccessibility.Role? {
        node.accessibilityRole
    }

    public override func accessibilityLabel() -> String? {
        switch node.kind {
        // These labels name a state ("collapsed callout", "Hide source") that
        // pressing the element flips.
        case .callout, .blockControl:
            return currentNode.label
        default:
            return node.label
        }
    }

    public override func accessibilityTitle() -> String? {
        switch node.kind {
        case .task, .callout, .htmlLink, .blockControl:
            return accessibilityLabel()
        default:
            return nil
        }
    }

    /// The node as the owning view's index has it now.
    ///
    /// Pressing a task checkbox or a foldable callout rebuilds the index, but
    /// the element VoiceOver is focused on survives the press; it must report
    /// the new state rather than the snapshot it was created with. Node ids
    /// are range-anchored, so the toggled node keeps its id.
    private var currentNode: DocumentAccessibilityIndex.Node {
        textView?.accessibilityIndex.node(for: node.id) ?? node
    }

    public override func accessibilityValue() -> Any? {
        let node = currentNode
        switch node.kind {
        case .task(let checked, _):
            return NSNumber(value: checked ? 1 : 0)
        case .callout(_, _, true, let isFolded):
            return NSNumber(value: isFolded ? 0 : 1)
        default:
            return node.value
        }
    }

    public override func accessibilityChildren() -> [Any]? {
        childElements.isEmpty ? nil : childElements
    }

    public override func accessibilityRows() -> [Any]? {
        guard case .htmlTable = node.kind else { return nil }
        return childElements
    }

    public override func isAccessibilityEnabled() -> Bool {
        node.isInteractive ? node.isActionable : true
    }

    public override func isAccessibilityFocused() -> Bool {
        guard let textView else { return false }
        return textView.focusManager.isActive && textView.focusManager.focusedNodeID == node.id
    }

    public override func setAccessibilityFocused(_ flag: Bool) {
        guard let textView else { return }
        if flag {
            textView.focusInteractiveNode(id: node.id)
        } else if textView.focusManager.focusedNodeID == node.id {
            textView.clearInteractiveFocus()
        }
    }

    public override func accessibilityFrame() -> NSRect {
        textView?.accessibilityScreenFrame(for: node) ?? .zero
    }

    public override func accessibilityPerformPress() -> Bool {
        textView?.performAccessibilityAction(for: node) ?? false
    }
}
