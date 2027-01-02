//
//  GraphView.swift
//  MarkDevKit
//
//  The vault's link structure, drawn.
//

import AppKit
import SwiftUI

/// A force-directed picture of the vault's links.
///
/// Drawn in a `Canvas` rather than as a stack of SwiftUI shapes: a vault of a
/// few hundred notes is a few hundred circles and a thousand lines, and one
/// view per node means one identity, one layout pass, and one diff each frame
/// for every one of them. `Canvas` is a single view that draws them all.
///
/// The layout itself arrives finished from the Rust core — see ``VaultGraph``.
public struct GraphView: View {
    public let graph: VaultGraph
    /// The note the graph is centred on, highlighted rather than filtered.
    public var current: String?
    /// Called when a node is clicked.
    public var onOpen: (String) -> Void

    @State private var hovered: String?
    @State private var selected: String?
    @FocusState private var isCanvasFocused: Bool
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var colorSchemeContrast

    public init(
        graph: VaultGraph,
        current: String? = nil,
        onOpen: @escaping (String) -> Void
    ) {
        self.graph = graph
        self.current = current
        self.onOpen = onOpen
    }

    public var body: some View {
        GeometryReader { proxy in
            let size = proxy.size
            Canvas { context, canvasSize in
                draw(in: &context, size: canvasSize)
            }
            .contentShape(Rectangle())
            .onContinuousHover { phase in
                switch phase {
                case .active(let point):
                    hovered = graph.node(nearest: point, in: size)?.path
                case .ended:
                    hovered = nil
                }
            }
            .onTapGesture { point in
                isCanvasFocused = true
                // A click on empty canvas clears the selection rather than
                // opening whichever note is least far away.
                guard let node = graph.node(nearest: point, in: size) else {
                    selected = nil
                    return
                }
                selected = node.path
                onOpen(node.path)
            }
            .focusable()
            .focused($isCanvasFocused)
            .onChange(of: isCanvasFocused) { _, focused in
                if focused, selected == nil {
                    selected = GraphKeyboardNavigation.initialSelection(
                        in: graph, current: current)
                }
            }
            .onKeyPress(keys: [.rightArrow, .downArrow, .leftArrow, .upArrow, .return, .space, .escape]) { press in
                handleKeyPress(press.key)
            }
            .accessibilityLabel(accessibilitySummary)
            // The nodes themselves, spoken and activatable. A picture with a
            // one-line summary left every note unreachable to VoiceOver; the
            // synthetic children below are the same buttons the pointer
            // gets, ordered most-connected first so the hubs come early.
            .accessibilityChildren {
                GraphNodeAccessibility(nodes: accessibleNodes, onOpen: onOpen)
            }
        }
        .overlay(alignment: .bottomLeading) { legend }
    }

    /// The nodes exposed as accessible children, deterministically ordered.
    ///
    /// Capped: a vault at `MAX_NODES` would otherwise hand VoiceOver fifteen
    /// hundred elements it has to walk, and nobody navigates a hairball by
    /// reading all of it. The cap is stated in the summary rather than
    /// silently applied.
    private var accessibleNodes: [VaultGraphNode] {
        graph.accessibilityNodes(limit: Self.accessibilityNodeLimit)
    }

    static let accessibilityNodeLimit = 100

    private var accessibilitySummary: String {
        graph.isEmpty ? "Link graph, empty" : "Link graph: \(countSummary)"
    }

    private var paletteAppearance: SemanticPalette.Appearance {
        Self.paletteAppearance(
            colorScheme: colorScheme,
            colorSchemeContrast: colorSchemeContrast)
    }

    static func paletteAppearance(
        colorScheme: ColorScheme,
        colorSchemeContrast: ColorSchemeContrast
    ) -> SemanticPalette.Appearance {
        SemanticPalette.Appearance(
            dark: colorScheme == .dark,
            highContrast: colorSchemeContrast == .increased)
    }

    static func focusedNodePath(
        isCanvasFocused: Bool,
        selected: String?,
        current: String?
    ) -> String? {
        guard isCanvasFocused else { return nil }
        return selected ?? current
    }

    // MARK: - Drawing

    private func draw(in context: inout GraphicsContext, size: CGSize) {
        guard !graph.isEmpty else { return }
        let palette = GraphPalette(appearance: paletteAppearance)
        let positions = graph.nodes.map { graph.point(for: $0, in: size) }
        let highlighted = hovered ?? selected ?? current
        let neighbours = neighbourhood(of: highlighted)
        let focusedNode = Self.focusedNodePath(
            isCanvasFocused: isCanvasFocused,
            selected: selected,
            current: current)

        // Edges first, so nodes sit on top of the lines that meet them.
        for edge in graph.edges {
            guard positions.indices.contains(edge.source),
                positions.indices.contains(edge.target)
            else { continue }

            let touchesHighlight =
                highlighted != nil
                && (graph.nodes[edge.source].path == highlighted
                    || graph.nodes[edge.target].path == highlighted)
            let isDimmed = highlighted != nil && !touchesHighlight

            var path = Path()
            path.move(to: positions[edge.source])
            path.addLine(to: positions[edge.target])
            let strokeColor = edgeColor(
                highlighted: touchesHighlight,
                dimmed: isDimmed,
                palette: palette)
            if isDimmed {
                context.stroke(
                    path,
                    with: .color(strokeColor),
                    style: StrokeStyle(lineWidth: 1, dash: [3, 3]))
            } else {
                context.stroke(
                    path,
                    with: .color(strokeColor),
                    lineWidth: touchesHighlight ? 1.6 : 1)
            }
        }

        for (index, node) in graph.nodes.enumerated() {
            let point = positions[index]
            let radius = self.radius(of: node)
            let isHighlighted = node.path == highlighted
            let isNear = neighbours.contains(node.path)
            // Dimming everything unrelated is what makes a hover legible in a
            // dense graph; without it the highlight is lost in the mesh.
            let dim = highlighted != nil && !isHighlighted && !isNear

            let circle = Path(
                ellipseIn: CGRect(
                    x: point.x - radius, y: point.y - radius,
                    width: radius * 2, height: radius * 2))
            context.fill(circle, with: .color(nodeColor(node, dimmed: dim, palette: palette)))
            if isHighlighted {
                context.stroke(circle, with: .color(palette.nodeHighlightStroke), lineWidth: 2)
            }
            if node.path == focusedNode {
                // Single two-color focus indicator (WCAG 2.2 SC 2.4.7 G195/C40,
                // SC 2.4.13): contrasting inner halo plus outer 2.5pt ring.
                let haloRadius = radius + 2.5
                let haloRing = Path(
                    ellipseIn: CGRect(
                        x: point.x - haloRadius, y: point.y - haloRadius,
                        width: haloRadius * 2, height: haloRadius * 2))
                context.stroke(haloRing, with: .color(palette.focusHalo), lineWidth: 2)

                let focusRadius = radius + 4.5
                let focusRing = Path(
                    ellipseIn: CGRect(
                        x: point.x - focusRadius, y: point.y - focusRadius,
                        width: focusRadius * 2, height: focusRadius * 2))
                context.stroke(focusRing, with: .color(palette.focusRing), lineWidth: 2.5)
            }

            // Labels only where they can be read. Drawing every name in a
            // vault of hundreds produces an unreadable wall of text, so the
            // rule is: hubs always, and whatever the reader is pointing at.
            guard isHighlighted || isNear || node.degree >= labelThreshold else { continue }
            let text = Text(node.displayName)
                .font(.system(size: 10, weight: isHighlighted ? .semibold : .regular))
                .foregroundStyle(dim ? palette.labelDimmed : palette.label)
            context.draw(
                context.resolve(text),
                at: CGPoint(x: point.x, y: point.y + radius + 8),
                anchor: .top)
        }
    }

    /// Radius from degree, on a square-root scale.
    ///
    /// Linear scaling makes one hub swamp the picture; area proportional to
    /// degree keeps the difference readable without the largest node eating
    /// the canvas.
    private func radius(of node: VaultGraphNode) -> CGFloat {
        let base: CGFloat = 4
        return base + sqrt(CGFloat(node.degree)) * 2.4
    }

    /// The degree at which a node is named without being pointed at.
    ///
    /// Scaled to the graph: in a vault of six notes every node is a hub and
    /// every label fits, while in one of six hundred only the real hubs
    /// should be named.
    private var labelThreshold: Int {
        graph.nodes.count <= 25 ? 0 : max(3, graph.nodes.count / 40)
    }

    /// The highlighted node's immediate neighbours.
    private func neighbourhood(of path: String?) -> Set<String> {
        guard let path, let index = graph.nodes.firstIndex(where: { $0.path == path }) else {
            return []
        }
        var result: Set<String> = []
        for edge in graph.edges {
            if edge.source == index, graph.nodes.indices.contains(edge.target) {
                result.insert(graph.nodes[edge.target].path)
            } else if edge.target == index, graph.nodes.indices.contains(edge.source) {
                result.insert(graph.nodes[edge.source].path)
            }
        }
        return result
    }

    private func nodeColor(
        _ node: VaultGraphNode,
        dimmed: Bool,
        palette: GraphPalette
    ) -> Color {
        if dimmed { return palette.nodeDimmed }
        return node.path == current ? palette.nodeCurrent : palette.node
    }

    private func edgeColor(
        highlighted: Bool,
        dimmed: Bool,
        palette: GraphPalette
    ) -> Color {
        if highlighted { return palette.edgeHighlighted }
        return dimmed ? palette.edgeDimmed : palette.edge
    }

    // MARK: - Chrome

    @ViewBuilder
    private var legend: some View {
        if graph.isEmpty {
            EmptyView()
        } else {
            let palette = GraphPalette(appearance: paletteAppearance)
            VStack(alignment: .leading, spacing: 2) {
                Text(countSummary)
                if graph.truncated {
                    // Never present a capped sample as complete coverage.
                    Label(
                        "Showing the best-connected notes",
                        systemImage: "exclamationmark.triangle")
                        .foregroundStyle(palette.warning)
                }
            }
            .font(.caption2)
            .foregroundStyle(palette.legend)
            .padding(GlassTheme.Spacing.snug)
        }
    }

    private var countSummary: String {
        let notes = graph.nodes.count == 1 ? "1 note" : "\(graph.nodes.count) notes"
        let links = graph.edges.count == 1 ? "1 link" : "\(graph.edges.count) links"
        // Both numbers, always: "40 notes" alone cannot say whether the other
        // 300 were filtered out or never drawn.
        guard graph.nodes.count < graph.totalNotes else { return "\(notes), \(links)" }
        return "\(notes) of \(graph.totalNotes), \(links)"
    }

    private func handleKeyPress(_ key: KeyEquivalent) -> KeyPress.Result {
        switch key {
        case .rightArrow, .downArrow:
            guard let next = GraphKeyboardNavigator.step(
                in: accessibleNodes,
                current: selected,
                delta: 1
            ) else { return .ignored }
            selected = next
            return .handled
        case .leftArrow, .upArrow:
            guard let previous = GraphKeyboardNavigator.step(
                in: accessibleNodes,
                current: selected,
                delta: -1
            ) else { return .ignored }
            selected = previous
            return .handled
        case .return, .space:
            guard let target = GraphKeyboardNavigation.activationTarget(
                selected: selected, current: current, in: graph)
                ?? accessibleNodes.first?.path
            else {
                return .ignored
            }
            selected = target
            onOpen(target)
            return .handled
        case .escape:
            guard selected != nil else { return .ignored }
            selected = nil
            return .handled
        default:
            return .ignored
        }
    }
}

/// Resolved Vault Graph colors for a single ``SemanticPalette.Appearance``.
///
/// Consumes compiled sRGB tokens from ``SemanticPalette.Tokens`` with zero
/// runtime disk I/O so nodes, edges, labels, legend, and focus rings meet
/// WCAG 2.2 AA across Light, Dark, and Increase Contrast appearances.
struct GraphPalette: Sendable, Equatable {
    let appearance: SemanticPalette.Appearance

    var canvasNSColor: NSColor { SemanticPalette.Tokens.graphCanvas.color(for: appearance) }
    var nodeNSColor: NSColor { SemanticPalette.Tokens.graphNode.color(for: appearance) }
    var nodeCurrentNSColor: NSColor { SemanticPalette.Tokens.graphNodeCurrent.color(for: appearance) }
    var nodeDimmedNSColor: NSColor { SemanticPalette.Tokens.graphNodeDimmed.color(for: appearance) }
    var nodeHighlightStrokeNSColor: NSColor { SemanticPalette.Tokens.graphNodeHighlightStroke.color(for: appearance) }
    var edgeNSColor: NSColor { SemanticPalette.Tokens.graphEdge.color(for: appearance) }
    var edgeHighlightedNSColor: NSColor { SemanticPalette.Tokens.graphEdgeHighlighted.color(for: appearance) }
    var edgeDimmedNSColor: NSColor { SemanticPalette.Tokens.graphEdgeDimmed.color(for: appearance) }
    var labelNSColor: NSColor { SemanticPalette.Tokens.graphLabel.color(for: appearance) }
    var labelDimmedNSColor: NSColor { SemanticPalette.Tokens.graphLabelDimmed.color(for: appearance) }
    var legendNSColor: NSColor { SemanticPalette.Tokens.graphLegend.color(for: appearance) }
    var warningNSColor: NSColor { SemanticPalette.Tokens.graphWarning.color(for: appearance) }
    var focusRingNSColor: NSColor { SemanticPalette.Tokens.graphFocusRing.color(for: appearance) }
    var focusHaloNSColor: NSColor { SemanticPalette.Tokens.graphFocusHalo.color(for: appearance) }

    var node: Color { Color(nsColor: nodeNSColor) }
    var nodeCurrent: Color { Color(nsColor: nodeCurrentNSColor) }
    var nodeDimmed: Color { Color(nsColor: nodeDimmedNSColor) }
    var nodeHighlightStroke: Color { Color(nsColor: nodeHighlightStrokeNSColor) }
    var edge: Color { Color(nsColor: edgeNSColor) }
    var edgeHighlighted: Color { Color(nsColor: edgeHighlightedNSColor) }
    var edgeDimmed: Color { Color(nsColor: edgeDimmedNSColor) }
    var label: Color { Color(nsColor: labelNSColor) }
    var labelDimmed: Color { Color(nsColor: labelDimmedNSColor) }
    var legend: Color { Color(nsColor: legendNSColor) }
    var warning: Color { Color(nsColor: warningNSColor) }
    var focusRing: Color { Color(nsColor: focusRingNSColor) }
    var focusHalo: Color { Color(nsColor: focusHaloNSColor) }
}

/// Deterministic keyboard stepping helper for ``GraphView`` node traversal.
public enum GraphKeyboardNavigator {
    /// Steps forward (`delta > 0`) or backward (`delta < 0`) through `nodes`,
    /// wrapping around at the ends. When `current` is nil or absent, stepping
    /// forward picks the first node and stepping backward picks the last node.
    public static func step(
        in nodes: [VaultGraphNode],
        current: String?,
        delta: Int
    ) -> String? {
        guard !nodes.isEmpty, delta != 0 else { return nil }
        if let current, let index = nodes.firstIndex(where: { $0.path == current }) {
            let count = nodes.count
            let next = ((index + delta) % count + count) % count
            return nodes[next].path
        }
        return delta > 0 ? nodes.first?.path : nodes.last?.path
    }
}

/// Where keyboard focus lands in ``GraphView`` and what Return or Space opens.
///
/// Arrow-key stepping is ``GraphKeyboardNavigator``'s; these are the two
/// transitions around it, factored out of the SwiftUI closures so they can be
/// verified directly in unit tests.
public enum GraphKeyboardNavigation {
    /// Picks the node to highlight when the graph canvas first receives focus.
    public static func initialSelection(in graph: VaultGraph, current: String?) -> String? {
        if let current, graph.nodes.contains(where: { $0.path == current }) {
            return current
        }
        return graph.nodes.first?.path
    }

    /// The node path Return or Space should open.
    public static func activationTarget(
        selected: String?, current: String?, in graph: VaultGraph
    ) -> String? {
        if let selected, graph.nodes.contains(where: { $0.path == selected }) {
            return selected
        }
        if let current, graph.nodes.contains(where: { $0.path == current }) {
            return current
        }
        return nil
    }
}

/// The canvas's synthetic accessibility children.
///
/// `accessibilityChildren(viewType:)` asks for a *view type*; its body is
/// never rendered — SwiftUI lifts each element into the accessibility tree
/// under the canvas. A button per node means activation opens the note,
/// which is exactly what a click does for the pointer.
private struct GraphNodeAccessibility: View {
    let nodes: [VaultGraphNode]
    let onOpen: (String) -> Void

    var body: some View {
        ForEach(nodes) { node in
            Button {
                onOpen(node.path)
            } label: {
                // Never drawn; the labels below are what VoiceOver speaks.
                EmptyView()
            }
            .accessibilityLabel(
                "\(node.displayName), \(node.degree == 1 ? "1 link" : "\(node.degree) links")")
        }
    }
}
