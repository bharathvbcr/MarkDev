//
//  MarkdownEditingEngine.swift
//  MarkDevKit
//
//  Pure, Sendable Markdown editing engine computing UTF-16 text mutations and
//  caret/selection ranges from document text, selection, and ParsedDocument.
//

import Foundation

/// A pure edit or caret-navigation decision produced by ``MarkdownEditingEngine``.
///
/// Ranges are expressed in UTF-16 code units to match `NSString` and
/// `NSTextStorage` indexing directly, so multi-byte emoji and supplementary
/// scalars never skew offsets.
public struct MarkdownEditResult: Sendable, Equatable {
    /// The UTF-16 range to replace, or `nil` when only moving the selection.
    public let replacementRange: NSRange?
    /// Replacement text for ``replacementRange``.
    public let replacementText: String
    /// Resulting UTF-16 selection range after applying the mutation.
    public let selectedRange: NSRange

    public init(
        replacementRange: NSRange?,
        replacementText: String,
        selectedRange: NSRange
    ) {
        self.replacementRange = replacementRange
        self.replacementText = replacementText
        self.selectedRange = selectedRange
    }

    /// Selection-only navigation result (no text mutation).
    public static func select(_ range: NSRange) -> MarkdownEditResult {
        MarkdownEditResult(replacementRange: nil, replacementText: "", selectedRange: range)
    }

    /// Applies this edit to `text` and returns the resulting string.
    public func applying(to text: String) -> String {
        guard let replacementRange else { return text }
        return (text as NSString).replacingCharacters(
            in: replacementRange, with: replacementText)
    }
}

/// Stateless, pure Markdown editing transforms.
///
/// Mirrors ``TableGrid``'s separation of concerns: every rule for table
/// navigation, smart list/blockquote continuation, list indentation, and
/// formatting commands lives here as a pure function of `(text, selection,
/// parsed)` so it can be exhaustively unit-tested without AppKit views.
public enum MarkdownEditingEngine {

    // MARK: - Public Entry Points

    /// Handles Return (`insertNewline`). Returns `nil` when normal newline
    /// insertion should run.
    public static func handleNewline(
        in text: String,
        selection: NSRange,
        parsed: ParsedDocument
    ) -> MarkdownEditResult? {
        let nsText = text as NSString
        guard selection.length == 0,
            selection.location >= 0,
            selection.location <= nsText.length
        else { return nil }

        let line = lineBounds(in: nsText, at: selection.location)
        guard line.contentsEnd > line.start else { return nil }

        // 1. AST-gated GFM table row continuation / empty-row exit.
        if parsed.table(containing: line.contentRange) != nil {
            return handleTableNewline(in: nsText, line: line)
        }

        // 2. Never rewrite lines inside code, mermaid, math, or frontmatter blocks.
        if parsed.codeBlock(containing: line.contentRange) != nil {
            return nil
        }

        // 3. Smart continuation and empty-marker exit for lists, tasks, and
        //    blockquotes — only where the parse says the line is in one. The
        //    prefix alone is not evidence: `* * *` and `- - -` read as a
        //    bullet and are a thematic break.
        guard parsed.listOrQuote(intersecting: line.contentRange) != nil else { return nil }
        return handleSmartBlockNewline(in: nsText, line: line, caret: selection.location)
    }

    /// Handles Tab (`forward: true`) and Shift-Tab (`forward: false`).
    /// Returns `nil` when normal AppKit tab/backtab behavior should run.
    public static func handleTab(
        in text: String,
        selection: NSRange,
        parsed: ParsedDocument,
        forward: Bool
    ) -> MarkdownEditResult? {
        let nsText = text as NSString
        guard selection.location >= 0,
            selection.length >= 0,
            selection.location + selection.length <= nsText.length
        else { return nil }

        if selection.length == 0 {
            let line = lineBounds(in: nsText, at: selection.location)
            if line.contentsEnd > line.start,
                let table = parsed.table(containing: line.contentRange)
            {
                return handleTableTab(
                    in: nsText, line: line, table: table, caret: selection.location,
                    forward: forward)
            }
        }

        return handleListTab(in: nsText, selection: selection, parsed: parsed, forward: forward)
    }

    /// Computes the edit for a Markdown formatting command.
    public static func apply(
        _ action: MarkdownFormatAction,
        to text: String,
        selection: NSRange,
        parsed: ParsedDocument
    ) -> MarkdownEditResult {
        let nsText = text as NSString
        let clampedSelection = clamp(selection, length: nsText.length)

        switch action {
        case .bold:
            return toggleInlineDelimiter("**", in: nsText, selection: clampedSelection)
        case .italic:
            return toggleInlineDelimiter("*", in: nsText, selection: clampedSelection)
        case .strikethrough:
            return toggleInlineDelimiter("~~", in: nsText, selection: clampedSelection)
        case .inlineCode:
            return toggleInlineDelimiter("`", in: nsText, selection: clampedSelection)
        case .link:
            return applyLink(in: nsText, selection: clampedSelection)
        case .heading1:
            return applyHeading(level: 1, in: nsText, selection: clampedSelection)
        case .heading2:
            return applyHeading(level: 2, in: nsText, selection: clampedSelection)
        case .heading3:
            return applyHeading(level: 3, in: nsText, selection: clampedSelection)
        case .heading4:
            return applyHeading(level: 4, in: nsText, selection: clampedSelection)
        case .heading5:
            return applyHeading(level: 5, in: nsText, selection: clampedSelection)
        case .heading6:
            return applyHeading(level: 6, in: nsText, selection: clampedSelection)
        case .bulletList:
            return toggleLineBlock(.bulletList, in: nsText, selection: clampedSelection)
        case .numberedList:
            return toggleLineBlock(.numberedList, in: nsText, selection: clampedSelection)
        case .taskList:
            return toggleLineBlock(.taskList, in: nsText, selection: clampedSelection)
        case .blockquote:
            return toggleLineBlock(.blockquote, in: nsText, selection: clampedSelection)
        case .codeBlock:
            return toggleCodeBlock(in: nsText, selection: clampedSelection)
        }
    }

    // MARK: - Table Editing (AST-Gated, UTF-16)

    private static func handleTableNewline(
        in text: NSString,
        line: LineBounds
    ) -> MarkdownEditResult? {
        let pipes = unescapedPipeOffsets(in: text, line: line)
        guard pipes.count >= 2 else { return nil }

        // Empty body row: clear the row in place so the user exits the table cleanly.
        if isEmptyTableBodyRow(in: text, line: line) {
            return MarkdownEditResult(
                replacementRange: line.contentRange,
                replacementText: "",
                selectedRange: NSRange(location: line.start, length: 0)
            )
        }

        // Insert directly at `line.contentsEnd` (before any trailing newline)
        // so newline-terminated tables never receive an extra blank line.
        let columnCount = max(pipes.count - 1, 1)
        let newRow = "\n|" + String(repeating: "  |", count: columnCount)
        return MarkdownEditResult(
            replacementRange: NSRange(location: line.contentsEnd, length: 0),
            replacementText: newRow,
            selectedRange: NSRange(location: line.contentsEnd + 3, length: 0)
        )
    }

    private static func handleTableTab(
        in text: NSString,
        line: LineBounds,
        table: BlockDescriptor,
        caret: Int,
        forward: Bool
    ) -> MarkdownEditResult? {
        let pipes = unescapedPipeOffsets(in: text, line: line)
        guard pipes.count >= 2 else { return nil }

        let tableStart = table.range.location
        let tableEnd = table.range.location + table.range.length
        let cellCount = pipes.count - 1

        if forward {
            if caret < pipes[0] {
                let target = cellCaretOffset(in: text, after: pipes[0], before: pipes[1])
                return .select(NSRange(location: target, length: 0))
            }

            var currentPipeIndex = 0
            for index in 0..<pipes.count where pipes[index] <= caret {
                currentPipeIndex = index
            }

            if currentPipeIndex + 2 < pipes.count {
                let nextOpen = pipes[currentPipeIndex + 1]
                let nextClose = pipes[currentPipeIndex + 2]
                let target = cellCaretOffset(in: text, after: nextOpen, before: nextClose)
                return .select(NSRange(location: target, length: 0))
            }

            // Last cell (or past closing pipe): advance to the first cell of the next
            // non-delimiter row inside this table, or append a new row.
            var nextStart = line.end
            while nextStart < tableEnd && nextStart < text.length {
                let nextLine = lineBounds(in: text, at: nextStart)
                let nextPipes = unescapedPipeOffsets(in: text, line: nextLine)
                if nextPipes.count >= 2 && !isTableDelimiterRow(in: text, line: nextLine) {
                    let target = cellCaretOffset(
                        in: text, after: nextPipes[0], before: nextPipes[1])
                    return .select(NSRange(location: target, length: 0))
                }
                if nextLine.end <= nextStart { break }
                nextStart = nextLine.end
            }

            let newRow = "\n|" + String(repeating: "  |", count: max(cellCount, 1))
            return MarkdownEditResult(
                replacementRange: NSRange(location: line.contentsEnd, length: 0),
                replacementText: newRow,
                selectedRange: NSRange(location: line.contentsEnd + 3, length: 0)
            )
        } else {
            if caret >= pipes[cellCount] {
                let target = cellCaretOffset(
                    in: text, after: pipes[cellCount - 1], before: pipes[cellCount])
                return .select(NSRange(location: target, length: 0))
            }

            var currentPipeIndex = 0
            for index in 0..<pipes.count where pipes[index] <= caret {
                currentPipeIndex = index
            }

            if currentPipeIndex > 0 {
                let target = cellCaretOffset(
                    in: text, after: pipes[currentPipeIndex - 1], before: pipes[currentPipeIndex])
                return .select(NSRange(location: target, length: 0))
            }

            // First cell of this row: jump to the last cell of the previous non-delimiter row.
            var probeEnd = line.start
            while probeEnd > tableStart {
                let prevLine = lineBounds(in: text, at: probeEnd - 1)
                if prevLine.start < tableStart { break }
                let prevPipes = unescapedPipeOffsets(in: text, line: prevLine)
                if prevPipes.count >= 2 && !isTableDelimiterRow(in: text, line: prevLine) {
                    let lastCell = prevPipes.count - 2
                    let target = cellCaretOffset(
                        in: text, after: prevPipes[lastCell], before: prevPipes[lastCell + 1])
                    return .select(NSRange(location: target, length: 0))
                }
                if prevLine.start >= probeEnd { break }
                probeEnd = prevLine.start
            }

            let target = cellCaretOffset(in: text, after: pipes[0], before: pipes[1])
            return .select(NSRange(location: target, length: 0))
        }
    }

    private static func unescapedPipeOffsets(in text: NSString, line: LineBounds) -> [Int] {
        var pipes: [Int] = []
        var offset = line.start
        while offset < line.contentsEnd {
            if text.character(at: offset) == 0x007C { // '|'
                var backslashes = 0
                var probe = offset - 1
                while probe >= line.start && text.character(at: probe) == 0x005C { // '\\'
                    backslashes += 1
                    probe -= 1
                }
                if backslashes.isMultiple(of: 2) {
                    pipes.append(offset)
                }
            }
            offset += 1
        }
        return pipes
    }

    private static func cellCaretOffset(
        in text: NSString,
        after openingPipe: Int,
        before closingPipe: Int
    ) -> Int {
        let cellStart = openingPipe + 1
        guard cellStart < closingPipe else { return cellStart }
        if text.character(at: cellStart) == 0x0020 { // ' '
            return min(cellStart + 1, closingPipe)
        }
        return cellStart
    }

    private static func isEmptyTableBodyRow(in text: NSString, line: LineBounds) -> Bool {
        var sawPipe = false
        for offset in line.start..<line.contentsEnd {
            let unit = text.character(at: offset)
            if unit == 0x007C { // '|'
                sawPipe = true
            } else if unit == 0x0020 || unit == 0x0009 { // ' ' or '\t'
                continue
            } else {
                return false
            }
        }
        return sawPipe
    }

    private static func isTableDelimiterRow(in text: NSString, line: LineBounds) -> Bool {
        var sawDash = false
        for offset in line.start..<line.contentsEnd {
            let unit = text.character(at: offset)
            switch unit {
            case 0x002D: // '-'
                sawDash = true
            case 0x007C, 0x003A, 0x0020, 0x0009: // '|', ':', ' ', '\t'
                continue
            default:
                return false
            }
        }
        return sawDash
    }

    // MARK: - Smart Lists, Tasks, and Blockquotes

    private enum LinePrefixKind: Equatable {
        case task(indent: String, bullet: Character)
        case unordered(indent: String, bullet: Character)
        case ordered(indent: String, number: Int, delimiter: Character)
        case blockquote(prefix: String)
    }

    private struct ParsedLinePrefix {
        let kind: LinePrefixKind
        /// UTF-16 length of the prefix from the start of the line.
        let prefixLength: Int
        /// Remainder of the line content after the prefix.
        let content: String
    }

    private static func handleSmartBlockNewline(
        in text: NSString,
        line: LineBounds,
        caret: Int
    ) -> MarkdownEditResult? {
        let lineString = text.substring(with: line.contentRange)
        guard let parsedPrefix = parseLinePrefix(lineString) else { return nil }

        let prefixEnd = line.start + parsedPrefix.prefixLength

        // Empty marker line: clear the marker and exit the list or blockquote.
        if parsedPrefix.content.trimmingCharacters(in: .whitespaces).isEmpty {
            return MarkdownEditResult(
                replacementRange: line.contentRange,
                replacementText: "",
                selectedRange: NSRange(location: line.start, length: 0)
            )
        }

        // Caret before the marker end: let normal Return insert a line above.
        guard caret >= prefixEnd else { return nil }

        let continuation: String
        switch parsedPrefix.kind {
        case .task(let indent, let bullet):
            continuation = "\n\(indent)\(bullet) [ ] "
        case .unordered(let indent, let bullet):
            continuation = "\n\(indent)\(bullet) "
        case .ordered(let indent, let number, let delimiter):
            continuation = "\n\(indent)\(number + 1)\(delimiter) "
        case .blockquote(let prefix):
            continuation = "\n\(prefix)"
        }

        let insertionLength = (continuation as NSString).length
        return MarkdownEditResult(
            replacementRange: NSRange(location: caret, length: 0),
            replacementText: continuation,
            selectedRange: NSRange(location: caret + insertionLength, length: 0)
        )
    }

    private static func handleListTab(
        in text: NSString,
        selection: NSRange,
        parsed: ParsedDocument,
        forward: Bool
    ) -> MarkdownEditResult? {
        let lines = coveredLines(in: text, selection: selection)
        guard !lines.isEmpty else { return nil }

        let blockStart = lines.first!.start
        let blockEnd = lines.last!.contentsEnd
        if blockEnd > blockStart,
            parsed.codeBlock(
                containing: NSRange(location: blockStart, length: blockEnd - blockStart)) != nil
        {
            return nil
        }

        let lineStrings = lines.map { text.substring(with: $0.contentRange) }
        let isListFlags = lineStrings.map(isListLine)
        guard isListFlags.contains(true) else { return nil }

        let replacementRange = NSRange(location: blockStart, length: blockEnd - blockStart)
        let selectionEnd = selection.location + selection.length
        var newLines: [String] = []
        newLines.reserveCapacity(lines.count)

        var newSelectionStart = selection.location
        var newSelectionEnd = selectionEnd
        var anyMutation = false

        for index in lines.indices {
            let line = lines[index]
            let content = lineStrings[index]
            guard isListFlags[index] else {
                newLines.append(content)
                continue
            }

            if forward {
                newLines.append("  " + content)
                anyMutation = true
                if selection.length == 0 {
                    newSelectionStart += 2
                    newSelectionEnd += 2
                } else {
                    if line.start < selection.location {
                        newSelectionStart += 2
                    }
                    if line.start <= selectionEnd {
                        newSelectionEnd += 2
                    }
                }
            } else {
                let removed: Int
                if content.hasPrefix("  ") {
                    removed = 2
                } else if content.hasPrefix(" ") || content.hasPrefix("\t") {
                    removed = 1
                } else {
                    removed = 0
                }

                if removed > 0 {
                    anyMutation = true
                    let nsContent = content as NSString
                    newLines.append(nsContent.substring(from: removed))
                    if selection.length == 0 {
                        let offsetInLine = selection.location - line.start
                        let shift = min(removed, offsetInLine)
                        newSelectionStart -= shift
                        newSelectionEnd -= shift
                    } else {
                        if line.start < selection.location {
                            let shift = min(removed, selection.location - line.start)
                            newSelectionStart -= shift
                        }
                        if line.start < selectionEnd {
                            let shift = min(removed, selectionEnd - line.start)
                            newSelectionEnd -= shift
                        }
                    }
                } else {
                    newLines.append(content)
                }
            }
        }

        if !anyMutation {
            return .select(selection)
        }

        let joined = joinLines(newLines, original: text, lines: lines)
        let clampedStart = max(blockStart, newSelectionStart)
        let clampedLength = max(0, newSelectionEnd - clampedStart)
        return MarkdownEditResult(
            replacementRange: replacementRange,
            replacementText: joined,
            selectedRange: NSRange(location: clampedStart, length: clampedLength)
        )
    }

    private static func isListLine(_ line: String) -> Bool {
        guard let parsed = parseLinePrefix(line) else { return false }
        switch parsed.kind {
        case .task, .unordered, .ordered:
            return true
        case .blockquote:
            return false
        }
    }

    private static func parseLinePrefix(_ line: String) -> ParsedLinePrefix? {
        var index = line.startIndex
        while index < line.endIndex && (line[index] == " " || line[index] == "\t") {
            index = line.index(after: index)
        }
        let indent = String(line[line.startIndex..<index])
        guard index < line.endIndex else { return nil }

        let first = line[index]

        // Task list (`- [ ] `, `* [x] `, `+ [-] `) and unordered list (`- `, `* `, `+ `).
        if first == "-" || first == "*" || first == "+" {
            let afterBullet = line.index(after: index)
            if afterBullet < line.endIndex && line[afterBullet] == " " {
                let afterSpace = line.index(after: afterBullet)
                // Check for task checkbox `[x]` / `[ ]`.
                if let taskEnd = matchTaskCheckbox(in: line, from: afterSpace) {
                    let prefix = String(line[line.startIndex..<taskEnd])
                    let content = String(line[taskEnd..<line.endIndex])
                    return ParsedLinePrefix(
                        kind: .task(indent: indent, bullet: first),
                        prefixLength: (prefix as NSString).length,
                        content: content
                    )
                }
                let prefix = String(line[line.startIndex..<afterSpace])
                let content = String(line[afterSpace..<line.endIndex])
                return ParsedLinePrefix(
                    kind: .unordered(indent: indent, bullet: first),
                    prefixLength: (prefix as NSString).length,
                    content: content
                )
            }
        }

        // Ordered list (`1. `, `23) `).
        if first.isASCII && first.isNumber {
            var digitEnd = index
            while digitEnd < line.endIndex && line[digitEnd].isASCII && line[digitEnd].isNumber {
                digitEnd = line.index(after: digitEnd)
            }
            if digitEnd < line.endIndex,
                line[digitEnd] == "." || line[digitEnd] == ")"
            {
                let delimiter = line[digitEnd]
                let afterDelim = line.index(after: digitEnd)
                if afterDelim < line.endIndex && line[afterDelim] == " ",
                    let number = Int(line[index..<digitEnd])
                {
                    let afterSpace = line.index(after: afterDelim)
                    let prefix = String(line[line.startIndex..<afterSpace])
                    let content = String(line[afterSpace..<line.endIndex])
                    return ParsedLinePrefix(
                        kind: .ordered(indent: indent, number: number, delimiter: delimiter),
                        prefixLength: (prefix as NSString).length,
                        content: content
                    )
                }
            }
        }

        // Blockquote (`> `, `>> `, `> > `).
        if first == ">" {
            var cursor = index
            var sawAngle = false
            while cursor < line.endIndex {
                if line[cursor] == ">" {
                    sawAngle = true
                    cursor = line.index(after: cursor)
                    if cursor < line.endIndex && line[cursor] == " " {
                        cursor = line.index(after: cursor)
                    }
                } else {
                    break
                }
            }
            if sawAngle {
                let rawPrefix = String(line[line.startIndex..<cursor])
                let normalizedPrefix = rawPrefix.hasSuffix(" ") ? rawPrefix : rawPrefix + " "
                let content = String(line[cursor..<line.endIndex])
                return ParsedLinePrefix(
                    kind: .blockquote(prefix: normalizedPrefix),
                    prefixLength: (rawPrefix as NSString).length,
                    content: content
                )
            }
        }

        return nil
    }

    private static func matchTaskCheckbox(
        in line: String,
        from start: String.Index
    ) -> String.Index? {
        guard start < line.endIndex, line[start] == "[" else { return nil }
        let stateIdx = line.index(after: start)
        guard stateIdx < line.endIndex else { return nil }
        let closeIdx = line.index(after: stateIdx)
        guard closeIdx < line.endIndex, line[closeIdx] == "]" else { return nil }
        let afterClose = line.index(after: closeIdx)
        if afterClose == line.endIndex {
            return afterClose
        }
        if line[afterClose] == " " {
            return line.index(after: afterClose)
        }
        return nil
    }

    // MARK: - Inline Formatting

    private static func toggleInlineDelimiter(
        _ delimiter: String,
        in text: NSString,
        selection: NSRange
    ) -> MarkdownEditResult {
        let d = (delimiter as NSString).length
        let selected = text.substring(with: selection)

        // 1. Selection itself includes the delimiters (e.g. user selected `**word**`).
        if selection.length >= 2 * d,
            selected.hasPrefix(delimiter),
            selected.hasSuffix(delimiter),
            !isSingleAsteriskInsideBold(delimiter: delimiter, text: selected)
        {
            let innerRange = NSRange(location: d, length: selection.length - 2 * d)
            let inner = (selected as NSString).substring(with: innerRange)
            return MarkdownEditResult(
                replacementRange: selection,
                replacementText: inner,
                selectedRange: NSRange(location: selection.location, length: innerRange.length)
            )
        }

        // 2. Delimiters immediately surround the selection (e.g. `**[word]**` or `**|*`).
        let selectionEnd = selection.location + selection.length
        if selection.location >= d,
            selectionEnd + d <= text.length
        {
            let before = text.substring(with: NSRange(location: selection.location - d, length: d))
            let after = text.substring(with: NSRange(location: selectionEnd, length: d))
            if before == delimiter && after == delimiter
                && !isSurroundingBoldForItalic(
                    delimiter: delimiter, in: text, selection: selection)
            {
                let outerRange = NSRange(
                    location: selection.location - d, length: selection.length + 2 * d)
                return MarkdownEditResult(
                    replacementRange: outerRange,
                    replacementText: selected,
                    selectedRange: NSRange(
                        location: selection.location - d, length: selection.length)
                )
            }
        }

        // 3. Wrap selection (or insert delimiter pair at caret).
        let wrapped = delimiter + selected + delimiter
        return MarkdownEditResult(
            replacementRange: selection,
            replacementText: wrapped,
            selectedRange: NSRange(location: selection.location + d, length: selection.length)
        )
    }

    /// Avoid stripping a single `*` off `**bold**` when toggling italic.
    private static func isSingleAsteriskInsideBold(delimiter: String, text: String) -> Bool {
        guard delimiter == "*" else { return false }
        return text.hasPrefix("**") && text.hasSuffix("**")
            && !(text.hasPrefix("***") && text.hasSuffix("***"))
    }

    /// Avoid treating the inner `*` of `**bold**` as surrounding italic delimiters.
    private static func isSurroundingBoldForItalic(
        delimiter: String,
        in text: NSString,
        selection: NSRange
    ) -> Bool {
        guard delimiter == "*" else { return false }
        let selectionEnd = selection.location + selection.length
        let hasDoubleBefore = selection.location >= 2
            && text.character(at: selection.location - 2) == 0x002A
        let hasDoubleAfter = selectionEnd + 2 <= text.length
            && text.character(at: selectionEnd + 1) == 0x002A
        let hasTripleBefore = selection.location >= 3
            && text.character(at: selection.location - 3) == 0x002A
        let hasTripleAfter = selectionEnd + 3 <= text.length
            && text.character(at: selectionEnd + 2) == 0x002A
        return hasDoubleBefore && hasDoubleAfter && !(hasTripleBefore && hasTripleAfter)
    }

    private static func applyLink(
        in text: NSString,
        selection: NSRange
    ) -> MarkdownEditResult {
        if selection.length == 0 {
            return MarkdownEditResult(
                replacementRange: selection,
                replacementText: "[](url)",
                selectedRange: NSRange(location: selection.location + 1, length: 0)
            )
        }

        let selected = text.substring(with: selection)
        let trimmed = selected.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("http://") || trimmed.hasPrefix("https://") {
            let replacement = "[](\(selected))"
            return MarkdownEditResult(
                replacementRange: selection,
                replacementText: replacement,
                selectedRange: NSRange(location: selection.location + 1, length: 0)
            )
        }

        let replacement = "[\(selected)](url)"
        let urlLocation = selection.location + 1 + selection.length + 2
        return MarkdownEditResult(
            replacementRange: selection,
            replacementText: replacement,
            selectedRange: NSRange(location: urlLocation, length: 3)
        )
    }

    // MARK: - Headings & Block Formatting

    private static func applyHeading(
        level: Int,
        in text: NSString,
        selection: NSRange
    ) -> MarkdownEditResult {
        let clampedLevel = min(max(level, 1), 6)
        let targetPrefix = String(repeating: "#", count: clampedLevel) + " "
        let targetPrefixLength = (targetPrefix as NSString).length

        let line = lineBounds(in: text, at: selection.location)
        let lineString = text.substring(with: line.contentRange)

        let existing = parseHeadingPrefix(lineString)
        let replacementRange: NSRange
        let replacementText: String
        let delta: Int

        if let existing {
            replacementRange = NSRange(location: line.start, length: existing.prefixLength)
            if existing.level == clampedLevel {
                // Toggle off when applying the same heading level.
                replacementText = ""
                delta = -existing.prefixLength
            } else {
                replacementText = targetPrefix
                delta = targetPrefixLength - existing.prefixLength
            }
        } else {
            replacementRange = NSRange(location: line.start, length: 0)
            replacementText = targetPrefix
            delta = targetPrefixLength
        }

        let newLoc = max(line.start, selection.location + delta)
        let newTextLength = text.length + delta
        let safeLoc = min(newLoc, max(newTextLength, 0))
        let safeLen = min(selection.length, max(newTextLength - safeLoc, 0))
        return MarkdownEditResult(
            replacementRange: replacementRange,
            replacementText: replacementText,
            selectedRange: NSRange(location: safeLoc, length: safeLen)
        )
    }

    private static func parseHeadingPrefix(_ line: String) -> (level: Int, prefixLength: Int)? {
        var count = 0
        var index = line.startIndex
        while index < line.endIndex && line[index] == "#" && count < 6 {
            count += 1
            index = line.index(after: index)
        }
        guard count >= 1 else { return nil }
        if index < line.endIndex && line[index] == " " {
            index = line.index(after: index)
            return (count, (String(line[line.startIndex..<index]) as NSString).length)
        }
        if index == line.endIndex {
            return (count, count)
        }
        return nil
    }

    private enum LineBlockStyle {
        case bulletList
        case numberedList
        case taskList
        case blockquote
    }

    private static func toggleLineBlock(
        _ style: LineBlockStyle,
        in text: NSString,
        selection: NSRange
    ) -> MarkdownEditResult {
        let lines = coveredLines(in: text, selection: selection)
        let blockStart = lines.first!.start
        let blockEnd = lines.last!.contentsEnd
        let replacementRange = NSRange(location: blockStart, length: blockEnd - blockStart)
        let lineStrings = lines.map { text.substring(with: $0.contentRange) }

        let targetIndices: [Int]
        if lines.count == 1 {
            targetIndices = [0]
        } else {
            let nonEmpty = lines.indices.filter {
                !lineStrings[$0].trimmingCharacters(in: .whitespaces).isEmpty
            }
            targetIndices = nonEmpty.isEmpty ? Array(lines.indices) : nonEmpty
        }

        let allAlreadyMatch = targetIndices.allSatisfy { matchesStyle(style, line: lineStrings[$0]) }

        var newLines = lineStrings
        var firstLineDelta = 0
        var orderNumber = 1

        for idx in targetIndices {
            let original = lineStrings[idx]
            let updated: String
            if allAlreadyMatch {
                updated = removingPrefix(style, from: original)
            } else {
                updated = applyingPrefix(style, to: original, number: orderNumber)
                orderNumber += 1
            }
            if idx == 0 {
                firstLineDelta = (updated as NSString).length - (original as NSString).length
            }
            newLines[idx] = updated
        }

        let joined = joinLines(newLines, original: text, lines: lines)
        let joinedLength = (joined as NSString).length

        let newSelection: NSRange
        if lines.count == 1 && selection.length == 0 {
            let shifted = max(blockStart, selection.location + firstLineDelta)
            newSelection = NSRange(location: min(shifted, blockStart + joinedLength), length: 0)
        } else {
            newSelection = NSRange(location: blockStart, length: joinedLength)
        }

        return MarkdownEditResult(
            replacementRange: replacementRange,
            replacementText: joined,
            selectedRange: newSelection
        )
    }

    private static func matchesStyle(_ style: LineBlockStyle, line: String) -> Bool {
        guard let parsed = parseLinePrefix(line) else { return false }
        switch (style, parsed.kind) {
        case (.bulletList, .unordered): return true
        case (.numberedList, .ordered): return true
        case (.taskList, .task): return true
        case (.blockquote, .blockquote): return true
        default: return false
        }
    }

    private static func removingPrefix(_ style: LineBlockStyle, from line: String) -> String {
        guard let parsed = parseLinePrefix(line) else { return line }
        switch (style, parsed.kind) {
        case (.bulletList, .unordered(let indent, _)),
            (.numberedList, .ordered(let indent, _, _)),
            (.taskList, .task(let indent, _)):
            return indent + parsed.content
        case (.blockquote, .blockquote):
            // Strip one leading `> ` (or `>`).
            var index = line.startIndex
            while index < line.endIndex && (line[index] == " " || line[index] == "\t") {
                index = line.index(after: index)
            }
            let indent = String(line[line.startIndex..<index])
            guard index < line.endIndex, line[index] == ">" else { return line }
            var after = line.index(after: index)
            if after < line.endIndex && line[after] == " " {
                after = line.index(after: after)
            }
            return indent + String(line[after..<line.endIndex])
        default:
            return line
        }
    }

    private static func applyingPrefix(
        _ style: LineBlockStyle,
        to line: String,
        number: Int
    ) -> String {
        switch style {
        case .blockquote:
            return "> " + line
        case .bulletList, .numberedList, .taskList:
            let indent: String
            let body: String
            if let parsed = parseLinePrefix(line) {
                switch parsed.kind {
                case .unordered(let ind, _), .ordered(let ind, _, _), .task(let ind, _):
                    indent = ind
                    body = parsed.content
                case .blockquote:
                    indent = leadingWhitespace(of: line)
                    body = String(line.dropFirst(indent.count))
                }
            } else {
                indent = leadingWhitespace(of: line)
                body = String(line.dropFirst(indent.count))
            }

            switch style {
            case .bulletList:
                return "\(indent)- \(body)"
            case .numberedList:
                return "\(indent)\(number). \(body)"
            case .taskList:
                return "\(indent)- [ ] \(body)"
            case .blockquote:
                return "> \(line)"
            }
        }
    }

    /// Wraps the lines the selection touches in a fence, or unwraps them when
    /// they already are one.
    ///
    /// A fence is only a fence at the start of its own line, so this works on
    /// whole lines: wrapping the bare selection put a fence in the middle of
    /// "hello world" and left stray backticks in a paragraph.
    private static func toggleCodeBlock(
        in text: NSString,
        selection: NSRange
    ) -> MarkdownEditResult {
        let lines = coveredLines(in: text, selection: selection)
        guard let first = lines.first, let last = lines.last else {
            return .select(selection)
        }
        let blockRange = NSRange(location: first.start, length: last.contentsEnd - first.start)

        if lines.count >= 2,
            isFenceOpener(text.substring(with: first.contentRange)),
            isFenceCloser(text.substring(with: last.contentRange))
        {
            let inner: String
            if lines.count == 2 {
                inner = ""
            } else {
                let innerStart = lines[1].start
                let innerEnd = lines[lines.count - 2].contentsEnd
                inner = text.substring(
                    with: NSRange(location: innerStart, length: innerEnd - innerStart))
            }
            return MarkdownEditResult(
                replacementRange: blockRange,
                replacementText: inner,
                selectedRange: NSRange(location: first.start, length: (inner as NSString).length)
            )
        }

        let body = text.substring(with: blockRange)
        let wrapped = "```\n\(body)\n```"
        return MarkdownEditResult(
            replacementRange: blockRange,
            replacementText: wrapped,
            selectedRange: NSRange(location: first.start + 4, length: blockRange.length)
        )
    }

    /// A backtick fence opener: up to three spaces, then three or more
    /// backticks, optionally followed by an info string.
    private static func isFenceOpener(_ line: String) -> Bool {
        let body = line.drop { $0 == " " }
        return line.count - body.count <= 3 && body.hasPrefix("```")
    }

    /// A backtick fence closer: up to three spaces, three or more backticks,
    /// and nothing after them but spaces.
    private static func isFenceCloser(_ line: String) -> Bool {
        let body = line.drop { $0 == " " }
        let fence = body.trimmingCharacters(in: .whitespaces)
        return line.count - body.count <= 3 && fence.count >= 3 && fence.allSatisfy { $0 == "`" }
    }

    // MARK: - UTF-16 Line & Range Helpers

    private struct LineBounds {
        let start: Int
        let contentsEnd: Int
        let end: Int

        var contentRange: NSRange {
            NSRange(location: start, length: contentsEnd - start)
        }
    }

    private static func lineBounds(in text: NSString, at location: Int) -> LineBounds {
        let clamped = min(max(location, 0), text.length)
        var start = 0
        var end = 0
        var contentsEnd = 0
        text.getLineStart(
            &start,
            end: &end,
            contentsEnd: &contentsEnd,
            for: NSRange(location: clamped, length: 0)
        )
        return LineBounds(start: start, contentsEnd: contentsEnd, end: end)
    }

    private static func coveredLines(in text: NSString, selection: NSRange) -> [LineBounds] {
        let first = lineBounds(in: text, at: selection.location)
        if selection.length == 0 {
            return [first]
        }

        let rawEnd = selection.location + selection.length
        let endProbe: Int
        if rawEnd > selection.location && rawEnd <= text.length
            && text.character(at: rawEnd - 1) == 0x000A // '\n'
        {
            endProbe = rawEnd - 1
        } else {
            endProbe = rawEnd
        }

        let last = lineBounds(in: text, at: endProbe)
        var result: [LineBounds] = [first]
        var cursor = first.end
        while cursor <= last.start && cursor < text.length {
            let next = lineBounds(in: text, at: cursor)
            if next.start == result.last?.start { break }
            result.append(next)
            if next.end <= cursor { break }
            cursor = next.end
        }
        return result
    }

    /// Rejoins transformed lines while preserving each original line break (`\n` or `\r\n`).
    private static func joinLines(
        _ newLines: [String],
        original text: NSString,
        lines: [LineBounds]
    ) -> String {
        var output = ""
        for index in newLines.indices {
            output += newLines[index]
            if index + 1 < lines.count {
                let breakRange = NSRange(
                    location: lines[index].contentsEnd,
                    length: lines[index].end - lines[index].contentsEnd)
                output += text.substring(with: breakRange)
            }
        }
        return output
    }

    private static func leadingWhitespace(of line: String) -> String {
        var index = line.startIndex
        while index < line.endIndex && (line[index] == " " || line[index] == "\t") {
            index = line.index(after: index)
        }
        return String(line[line.startIndex..<index])
    }

    private static func clamp(_ range: NSRange, length: Int) -> NSRange {
        let loc = min(max(range.location, 0), length)
        let len = min(max(range.length, 0), length - loc)
        return NSRange(location: loc, length: len)
    }
}
