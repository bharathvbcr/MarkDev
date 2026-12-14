//
//  DrawnMermaidLayout.swift
//  MarkDevKitTests
//
//  The geometry of a Mermaid diagram as the editor draws it.
//
//  The orientation tests compare where ink lands with where the layout put
//  it, so their ground truth has to come from the engine that drew the
//  picture. Six diagram kinds are drawn by the Rust engine now, from the
//  standalone SVG `RustMermaidRenderer` returns; asking BeautifulMermaid's
//  `MermaidRenderer.layout` about them measures an engine that is no longer
//  on screen. This reads the shapes out of that SVG instead.
//

import Foundation
import XCTest

@testable import MarkDevKit

struct DrawnMermaidLayout {
    /// The bounding box of one filled shape, in the SVG's own top-left space.
    struct Shape {
        let x: Double
        let y: Double
        let width: Double
        let height: Double
        let classes: Set<String>

        var midY: Double { y + height / 2 }
    }

    let width: Double
    let height: Double
    let shapes: [Shape]

    /// Nodes, participants, states, classes and entities: every shape the
    /// engine marks `md-node`.
    var nodes: [Shape] { shapes.filter { $0.classes.contains("md-node") } }

    /// The layout the Rust engine drew for `source`, or nil when it does not
    /// draw it (an unsupported kind, or a source it refuses), in which case
    /// BeautifulMermaid draws the picture and its layout is the ground truth.
    static func drawn(_ source: String, dark: Bool = true) throws -> DrawnMermaidLayout? {
        guard case .svg(let data) = RustMermaidRenderer.render(source, dark: dark) else {
            return nil
        }
        let reader = Reader()
        let parser = XMLParser(data: data)
        parser.delegate = reader
        guard parser.parse(), reader.width > 0, reader.height > 0 else {
            throw RenderFailure(reason: "the Rust engine's SVG did not parse")
        }
        return DrawnMermaidLayout(width: reader.width, height: reader.height, shapes: reader.shapes)
    }

    private final class Reader: NSObject, XMLParserDelegate {
        var width = 0.0
        var height = 0.0
        var shapes: [Shape] = []

        func parser(
            _ parser: XMLParser, didStartElement name: String, namespaceURI: String?,
            qualifiedName: String?, attributes: [String: String]
        ) {
            func number(_ key: String) -> Double? { attributes[key].flatMap(Double.init) }
            let classes = Set((attributes["class"] ?? "").split(separator: " ").map(String.init))

            switch name {
            case "svg":
                let box = (attributes["viewBox"] ?? "").split(separator: " ").compactMap {
                    Double($0)
                }
                if box.count == 4 {
                    width = box[2]
                    height = box[3]
                } else {
                    width = number("width") ?? 0
                    height = number("height") ?? 0
                }
            case "rect":
                guard let w = number("width"), let h = number("height") else { return }
                shapes.append(
                    Shape(x: number("x") ?? 0, y: number("y") ?? 0, width: w, height: h,
                          classes: classes))
            case "circle":
                guard let cx = number("cx"), let cy = number("cy"), let r = number("r") else {
                    return
                }
                shapes.append(
                    Shape(x: cx - r, y: cy - r, width: 2 * r, height: 2 * r, classes: classes))
            case "ellipse":
                guard let cx = number("cx"), let cy = number("cy"),
                    let rx = number("rx"), let ry = number("ry")
                else { return }
                shapes.append(
                    Shape(x: cx - rx, y: cy - ry, width: 2 * rx, height: 2 * ry, classes: classes))
            case "polygon":
                let values = (attributes["points"] ?? "")
                    .split(whereSeparator: { $0 == " " || $0 == "," })
                    .compactMap { Double($0) }
                guard values.count >= 4, values.count.isMultiple(of: 2) else { return }
                let xs = stride(from: 0, to: values.count, by: 2).map { values[$0] }
                let ys = stride(from: 1, to: values.count, by: 2).map { values[$0] }
                guard let minX = xs.min(), let maxX = xs.max(),
                    let minY = ys.min(), let maxY = ys.max()
                else { return }
                shapes.append(
                    Shape(x: minX, y: minY, width: maxX - minX, height: maxY - minY,
                          classes: classes))
            default:
                return
            }
        }
    }
}
