//
//  MermaidHTML.swift
//  MarkDevKit
//
//  GitHub README mermaid writes HTML inside node labels. BeautifulMermaid
//  draws those labels as plain text, so the tags themselves appear in the
//  picture. Rewrite the labels before layout so the reader sees the words.
//

import Foundation

/// README mermaid's HTML labels, reduced to what the native renderer can draw.
///
/// GitHub's mermaid renderer is a browser: `<b>`, `<code>` and `<br/>` become
/// formatting. BeautifulMermaid's Core Graphics path does not parse those
/// tags — it paints the source, so a GitPulse view map showed
/// `<b>Work</b> (<code>work</code>)` inside every node. Stripping the tags
/// (and turning `<br>` into a mermaid `\n`) is the honest native answer:
/// the words remain, the markup does not.
enum MermaidHTML {
    /// `source` with HTML inside quoted strings and unquoted node/edge label
    /// containers rewritten for the native renderer. Diagrams that never used
    /// HTML are returned unchanged.
    static func sanitized(_ source: String) -> String {
        guard source.contains("<") else { return source }
        return rewriteLabels(source) { sanitizeLabel($0) }
    }

    /// One label, as the native renderer should see it.
    static func sanitizeLabel(_ text: String) -> String {
        var result = text
        // A real newline inside a `[...]` label would split the mermaid line
        // and break the parse. The replacement template needs four backslashes
        // so the regex engine emits the two-character `\n` sequence that
        // mermaid's `normalizeBrTags` later turns into a line break.
        result = replace(result, #"<br\s*/?>"#, with: "\\\\n")
        result = replace(result, #"</?code\s*>"#, with: "")
        result = replace(
            result,
            #"</?(?:b|strong|i|em|u|s|del|span|font|small|mark|sub|sup)(?:\s[^>]*)?>"#,
            with: "")
        // Match only tag-shaped `<name ...>` or `</name>` sequences so bare
        // comparisons such as `x < y` inside unquoted labels stay intact.
        result = replace(result, #"</?[a-zA-Z][^>]*>"#, with: "")
        return result
    }

    /// Scans `source` with delimiter awareness, rewriting HTML inside:
    /// - `"..."` quoted strings
    /// - single-line balanced `[...]`, `(...)`, and `{...}` node label containers
    /// - single-line `|...|` edge label containers
    ///
    /// Comments (`%%...`), directives (`%%{...}%%`), multi-line `{ ... }`
    /// blocks, and Mermaid edge operators (`-->`, `<-->`, `<|--`, `-.->`, etc.)
    /// are left untouched.
    private static func rewriteLabels(_ source: String, _ rewrite: (String) -> String) -> String {
        var result = ""
        result.reserveCapacity(source.count)
        var index = source.startIndex

        while index < source.endIndex {
            let character = source[index]

            // Preserve `%%` comments and `%%{...}%%` directives verbatim to EOL.
            if character == "%" {
                let next = source.index(after: index)
                if next < source.endIndex, source[next] == "%" {
                    var cursor = index
                    while cursor < source.endIndex, source[cursor] != "\n" {
                        cursor = source.index(after: cursor)
                    }
                    result.append(contentsOf: source[index..<cursor])
                    index = cursor
                    continue
                }
            }

            // Quoted string: `"..."`.
            if character == "\"" {
                let start = source.index(after: index)
                var cursor = start
                while cursor < source.endIndex, source[cursor] != "\"" {
                    if source[cursor] == "\\" {
                        let escaped = source.index(after: cursor)
                        if escaped < source.endIndex {
                            cursor = source.index(after: escaped)
                            continue
                        }
                    }
                    cursor = source.index(after: cursor)
                }
                result.append("\"")
                if start < cursor {
                    result.append(rewrite(String(source[start..<cursor])))
                }
                if cursor < source.endIndex {
                    result.append("\"")
                    index = source.index(after: cursor)
                } else {
                    index = cursor
                }
                continue
            }

            // Unquoted node label containers: `[...]`, `(...)`, `{...}` on a single line.
            if let closer = closingBracket(for: character) {
                if let closeIndex = findSingleLineClosingDelimiter(
                    in: source, openingAt: index, open: character, close: closer)
                {
                    let innerStart = source.index(after: index)
                    let inner = source[innerStart..<closeIndex]
                    if inner.contains("<") {
                        result.append(character)
                        result.append(rewrite(String(inner)))
                        result.append(closer)
                    } else {
                        result.append(contentsOf: source[index...closeIndex])
                    }
                    index = source.index(after: closeIndex)
                    continue
                }
            }

            // Unquoted edge label container: `|...|` on a single line.
            if character == "|" {
                let next = source.index(after: index)
                // Skip ER cardinality `||`.
                if next < source.endIndex, source[next] == "|" {
                    result.append("||")
                    index = source.index(after: next)
                    continue
                }
                // Skip class-diagram inheritance arrows `<|--` and `--|>`.
                let precededByLessThan = result.last == "<"
                let followedByGreaterThan = next < source.endIndex && source[next] == ">"
                if !precededByLessThan && !followedByGreaterThan,
                    let closeIndex = findSingleLinePipeDelimiter(in: source, openingAt: index)
                {
                    let innerStart = source.index(after: index)
                    let inner = source[innerStart..<closeIndex]
                    if inner.contains("<") {
                        result.append("|")
                        result.append(rewrite(String(inner)))
                        result.append("|")
                    } else {
                        result.append(contentsOf: source[index...closeIndex])
                    }
                    index = source.index(after: closeIndex)
                    continue
                }
            }

            result.append(character)
            index = source.index(after: index)
        }

        return result
    }

    private static func closingBracket(for opener: Character) -> Character? {
        switch opener {
        case "[": return "]"
        case "(": return ")"
        case "{": return "}"
        default: return nil
        }
    }

    /// Finds the matching closing delimiter for `[`, `(`, or `{` on the same
    /// line, balancing nested brackets/parens/braces and skipping quoted
    /// strings. Returns `nil` if the delimiter does not close on the same line
    /// (for example, multi-line `class Foo {` blocks or ER cardinality `o{`).
    private static func findSingleLineClosingDelimiter(
        in source: String,
        openingAt start: String.Index,
        open: Character,
        close: Character
    ) -> String.Index? {
        var stack: [Character] = [close]
        var cursor = source.index(after: start)
        var inQuotes = false

        while cursor < source.endIndex {
            let ch = source[cursor]
            if ch == "\n" || ch == "\r" {
                return nil
            }
            if inQuotes {
                if ch == "\\" {
                    let escaped = source.index(after: cursor)
                    if escaped < source.endIndex, source[escaped] != "\n" {
                        cursor = source.index(after: escaped)
                        continue
                    }
                } else if ch == "\"" {
                    inQuotes = false
                }
                cursor = source.index(after: cursor)
                continue
            }
            if ch == "\"" {
                inQuotes = true
                cursor = source.index(after: cursor)
                continue
            }
            if let nestedClose = closingBracket(for: ch) {
                stack.append(nestedClose)
            } else if ch == "]" || ch == ")" || ch == "}" {
                guard stack.last == ch else { return nil }
                stack.removeLast()
                if stack.isEmpty {
                    return cursor
                }
            }
            cursor = source.index(after: cursor)
        }
        return nil
    }

    /// Finds the closing `|` of an edge label on the same line, skipping quoted
    /// strings and stopping before ER `||` or class-arrow `|>` tokens.
    private static func findSingleLinePipeDelimiter(
        in source: String,
        openingAt start: String.Index
    ) -> String.Index? {
        var cursor = source.index(after: start)
        var inQuotes = false

        while cursor < source.endIndex {
            let ch = source[cursor]
            if ch == "\n" || ch == "\r" {
                return nil
            }
            if inQuotes {
                if ch == "\\" {
                    let escaped = source.index(after: cursor)
                    if escaped < source.endIndex, source[escaped] != "\n" {
                        cursor = source.index(after: escaped)
                        continue
                    }
                } else if ch == "\"" {
                    inQuotes = false
                }
                cursor = source.index(after: cursor)
                continue
            }
            if ch == "\"" {
                inQuotes = true
                cursor = source.index(after: cursor)
                continue
            }
            if ch == "|" {
                let next = source.index(after: cursor)
                if next < source.endIndex, source[next] == "|" || source[next] == ">" {
                    return nil
                }
                return cursor
            }
            cursor = source.index(after: cursor)
        }
        return nil
    }

    private static func replace(_ text: String, _ pattern: String, with template: String) -> String
    {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        else { return text }
        let range = NSRange(text.startIndex..., in: text)
        return regex.stringByReplacingMatches(
            in: text, options: [], range: range, withTemplate: template)
    }
}
