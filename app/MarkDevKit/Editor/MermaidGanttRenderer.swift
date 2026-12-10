//
//  MermaidGanttRenderer.swift
//  MarkDevKit
//
//  Native Swift + Core Graphics parser and renderer for Mermaid `gantt`
//  diagrams. Runs off the main actor using Core Graphics and Core Text only —
//  no AppKit `NSImage`, `NSColor`, or `NSFont` calls, and no browser runtime.
//

import CoreGraphics
@preconcurrency import CoreText
import Foundation

// MARK: - Model

enum GanttRenderError: Error, LocalizedError, Sendable {
    case notGantt
    case noTasks
    case couldNotRasterise

    var errorDescription: String? {
        switch self {
        case .notGantt:
            return "Not a Gantt diagram"
        case .noTasks:
            return "Gantt diagram has no tasks"
        case .couldNotRasterise:
            return "Could not rasterise Gantt diagram"
        }
    }
}

struct GanttTaskStatus: OptionSet, Sendable, Equatable {
    let rawValue: Int

    static let done = GanttTaskStatus(rawValue: 1 << 0)
    static let active = GanttTaskStatus(rawValue: 1 << 1)
    static let crit = GanttTaskStatus(rawValue: 1 << 2)
    static let milestone = GanttTaskStatus(rawValue: 1 << 3)
}

struct GanttTask: Sendable, Equatable {
    let id: String?
    let label: String
    let status: GanttTaskStatus
    let start: Date
    let end: Date
    let dependencies: [String]
}

struct GanttSection: Sendable, Equatable {
    let title: String
    var tasks: [GanttTask]
}

struct GanttExcludes: Sendable, Equatable {
    /// Calendar weekday numbers (1 = Sunday ... 7 = Saturday).
    var excludedWeekdays: Set<Int> = []
    /// Specific calendar days excluded, normalized to UTC start-of-day.
    var excludedDates: Set<Date> = []

    var isEmpty: Bool {
        excludedWeekdays.isEmpty && excludedDates.isEmpty
    }

    func isExcluded(_ date: Date, calendar: Calendar) -> Bool {
        if !excludedWeekdays.isEmpty {
            let weekday = calendar.component(.weekday, from: date)
            if excludedWeekdays.contains(weekday) { return true }
        }
        if !excludedDates.isEmpty {
            let day = calendar.startOfDay(for: date)
            if excludedDates.contains(day) { return true }
        }
        return false
    }
}

struct GanttChart: Sendable, Equatable {
    let title: String?
    let dateFormat: String
    let axisFormat: String?
    let excludes: GanttExcludes
    let sections: [GanttSection]

    var allTasks: [GanttTask] {
        sections.flatMap(\.tasks)
    }
}

// MARK: - Parser

enum MermaidGanttParser {
    private static let maximumTasks = 500
    private static let maximumExcludedSkipDays = 3_650

    /// Returns `true` when the first non-blank, non-comment line starts a
    /// Mermaid `gantt` diagram.
    static func isGanttDiagram(_ source: String) -> Bool {
        for rawLine in source.split(whereSeparator: \.isNewline) {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            if line.isEmpty || line.hasPrefix("%%") { continue }
            let lower = line.lowercased()
            return lower == "gantt"
                || lower.hasPrefix("gantt ")
                || lower.hasPrefix("gantt\t")
        }
        return false
    }

    static func parse(_ source: String) throws -> GanttChart {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!

        var sawHeader = false
        var title: String?
        var dateFormat = "YYYY-MM-DD"
        var axisFormat: String?
        var excludes = GanttExcludes()
        var inclusiveEndDates = false

        var sections: [GanttSection] = []
        var currentSectionIndex: Int?
        var taskEndByID: [String: Date] = [:]
        var previousTaskEnd: Date?
        var totalTasks = 0

        let defaultEpoch = calendar.date(from: DateComponents(year: 2024, month: 1, day: 1))
            ?? Date(timeIntervalSince1970: 1_704_067_200)

        for rawLine in source.split(whereSeparator: \.isNewline) {
            try Task.checkCancellation()
            let line = stripInlineComment(String(rawLine)).trimmingCharacters(in: .whitespaces)
            if line.isEmpty { continue }

            if !sawHeader {
                let lower = line.lowercased()
                guard lower == "gantt"
                    || lower.hasPrefix("gantt ")
                    || lower.hasPrefix("gantt\t")
                else {
                    throw GanttRenderError.notGantt
                }
                sawHeader = true
                continue
            }

            if let value = directiveValue(line, keyword: "title") {
                title = MermaidHTML.sanitizeLabel(value).replacingOccurrences(of: "\\n", with: " ")
                continue
            }
            if let value = directiveValue(line, keyword: "dateformat") {
                if !value.isEmpty { dateFormat = value }
                continue
            }
            if let value = directiveValue(line, keyword: "axisformat") {
                if !value.isEmpty { axisFormat = value }
                continue
            }
            if let value = directiveValue(line, keyword: "excludes") {
                parseExcludes(value, dateFormat: dateFormat, calendar: calendar, into: &excludes)
                continue
            }
            if let value = directiveValue(line, keyword: "section") {
                let name = MermaidHTML.sanitizeLabel(value).replacingOccurrences(of: "\\n", with: " ")
                sections.append(GanttSection(title: name, tasks: []))
                currentSectionIndex = sections.count - 1
                continue
            }
            if line.lowercased() == "inclusiveenddates" {
                inclusiveEndDates = true
                continue
            }
            if isIgnoredDirective(line) {
                continue
            }

            guard let colonIndex = line.firstIndex(of: ":") else { continue }
            guard totalTasks < maximumTasks else { break }

            let rawLabel = line[..<colonIndex].trimmingCharacters(in: .whitespaces)
            guard !rawLabel.isEmpty else { continue }
            let label = MermaidHTML.sanitizeLabel(rawLabel)
                .replacingOccurrences(of: "\\n", with: " ")
            let metadataRaw = String(line[line.index(after: colonIndex)...])
            let tokens = metadataRaw.split(separator: ",").map {
                $0.trimmingCharacters(in: .whitespaces)
            }.filter { !$0.isEmpty }

            var status = GanttTaskStatus()
            var rest: [String] = []
            for token in tokens {
                switch token.lowercased() {
                case "done":
                    status.insert(.done)
                case "active":
                    status.insert(.active)
                case "crit":
                    status.insert(.crit)
                case "milestone", "vert":
                    status.insert(.milestone)
                default:
                    rest.append(token)
                }
            }

            var taskID: String?
            var dependencies: [String] = []
            var explicitStart: Date?
            var explicitEnd: Date?
            var duration: GanttDuration?

            for (idx, token) in rest.enumerated() {
                if let afterIDs = parseAfterDependencies(token) {
                    dependencies.append(contentsOf: afterIDs)
                } else if let date = parseDate(token, format: dateFormat, calendar: calendar) {
                    if explicitStart == nil && dependencies.isEmpty {
                        explicitStart = date
                    } else {
                        explicitEnd = date
                    }
                } else if let parsedDuration = parseDuration(token) {
                    duration = parsedDuration
                } else if idx == 0 && taskID == nil {
                    taskID = token
                }
            }

            let start: Date
            if !dependencies.isEmpty {
                let resolvedEnds = dependencies.compactMap { taskEndByID[$0] }
                start = resolvedEnds.max() ?? previousTaskEnd ?? defaultEpoch
            } else if let explicitStart {
                start = explicitStart
            } else {
                start = previousTaskEnd ?? defaultEpoch
            }

            let end: Date
            if status.contains(.milestone) {
                end = start
            } else if let explicitEnd {
                var candidate = explicitEnd
                if inclusiveEndDates {
                    candidate = calendar.date(byAdding: .day, value: 1, to: candidate) ?? candidate
                }
                end = max(candidate, start)
            } else if let duration {
                end = advance(
                    from: start, by: duration, excludes: excludes, calendar: calendar)
            } else {
                end = advance(
                    from: start, by: GanttDuration(days: 1, seconds: 0),
                    excludes: excludes, calendar: calendar)
            }

            let task = GanttTask(
                id: taskID,
                label: label,
                status: status,
                start: start,
                end: end,
                dependencies: dependencies)

            if currentSectionIndex == nil {
                sections.append(GanttSection(title: "", tasks: []))
                currentSectionIndex = sections.count - 1
            }
            sections[currentSectionIndex!].tasks.append(task)
            totalTasks += 1

            if let taskID {
                taskEndByID[taskID] = end
            }
            previousTaskEnd = end
        }

        guard sawHeader else { throw GanttRenderError.notGantt }
        let nonEmptySections = sections.filter { !$0.tasks.isEmpty }
        guard !nonEmptySections.isEmpty else { throw GanttRenderError.noTasks }

        return GanttChart(
            title: title,
            dateFormat: dateFormat,
            axisFormat: axisFormat,
            excludes: excludes,
            sections: nonEmptySections)
    }

    private static func stripInlineComment(_ line: String) -> String {
        guard let range = line.range(of: "%%") else { return line }
        return String(line[..<range.lowerBound])
    }

    private static func directiveValue(_ line: String, keyword: String) -> String? {
        let lower = line.lowercased()
        guard lower.hasPrefix(keyword) else { return nil }
        let after = line.index(line.startIndex, offsetBy: keyword.count)
        guard after < line.endIndex, line[after].isWhitespace else { return nil }
        return line[after...].trimmingCharacters(in: .whitespaces)
    }

    private static func isIgnoredDirective(_ line: String) -> Bool {
        let lower = line.lowercased()
        let ignoredPrefixes = [
            "todaymarker", "tickinterval", "weekday", "click ",
            "acctitle", "accdescr", "includes ", "topaxis",
        ]
        return ignoredPrefixes.contains { lower.hasPrefix($0) }
    }

    private static func parseExcludes(
        _ value: String,
        dateFormat: String,
        calendar: Calendar,
        into excludes: inout GanttExcludes
    ) {
        let tokens = value.split(separator: ",").map {
            $0.trimmingCharacters(in: .whitespaces).lowercased()
        }
        for token in tokens where !token.isEmpty {
            switch token {
            case "weekends":
                excludes.excludedWeekdays.insert(1) // Sunday
                excludes.excludedWeekdays.insert(7) // Saturday
            case "sunday", "sun":
                excludes.excludedWeekdays.insert(1)
            case "monday", "mon":
                excludes.excludedWeekdays.insert(2)
            case "tuesday", "tue":
                excludes.excludedWeekdays.insert(3)
            case "wednesday", "wed":
                excludes.excludedWeekdays.insert(4)
            case "thursday", "thu":
                excludes.excludedWeekdays.insert(5)
            case "friday", "fri":
                excludes.excludedWeekdays.insert(6)
            case "saturday", "sat":
                excludes.excludedWeekdays.insert(7)
            default:
                if let date = parseDate(token, format: dateFormat, calendar: calendar) {
                    excludes.excludedDates.insert(calendar.startOfDay(for: date))
                }
            }
        }
    }

    private static func parseAfterDependencies(_ token: String) -> [String]? {
        let lower = token.lowercased()
        guard lower.hasPrefix("after "), token.count > 6 else { return nil }
        let body = token.dropFirst(6)
        let ids = body.split(whereSeparator: \.isWhitespace).map(String.init)
        return ids.isEmpty ? nil : ids
    }

    private struct GanttDuration {
        let days: Int
        let seconds: TimeInterval
    }

    private static func parseDuration(_ token: String) -> GanttDuration? {
        let trimmed = token.trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty else { return nil }
        let digits = trimmed.prefix { $0.isNumber || $0 == "." }
        guard !digits.isEmpty, let amount = Double(digits), amount.isFinite, amount >= 0 else {
            return nil
        }
        let unit = String(trimmed.dropFirst(digits.count)).trimmingCharacters(in: .whitespaces)
        guard !unit.isEmpty else { return nil }

        switch unit {
        case "d", "day", "days":
            let wholeDays = Int(amount.rounded(.towardZero))
            let remSeconds = (amount - Double(wholeDays)) * 86_400
            return GanttDuration(days: min(wholeDays, 36_500), seconds: remSeconds)
        case "w", "week", "weeks":
            let totalDays = amount * 7
            let wholeDays = Int(totalDays.rounded(.towardZero))
            let remSeconds = (totalDays - Double(wholeDays)) * 86_400
            return GanttDuration(days: min(wholeDays, 36_500), seconds: remSeconds)
        case "M", "month", "months":
            let wholeDays = Int((amount * 30).rounded(.towardZero))
            return GanttDuration(days: min(wholeDays, 36_500), seconds: 0)
        case "y", "year", "years":
            let wholeDays = Int((amount * 365).rounded(.towardZero))
            return GanttDuration(days: min(wholeDays, 36_500), seconds: 0)
        case "h", "hour", "hours":
            return GanttDuration(days: 0, seconds: min(amount * 3_600, 36_500 * 86_400))
        case "m", "min", "minute", "minutes":
            return GanttDuration(days: 0, seconds: min(amount * 60, 36_500 * 86_400))
        case "s", "sec", "second", "seconds":
            return GanttDuration(days: 0, seconds: min(amount, 36_500 * 86_400))
        default:
            return nil
        }
    }

    private static func advance(
        from start: Date,
        by duration: GanttDuration,
        excludes: GanttExcludes,
        calendar: Calendar
    ) -> Date {
        if duration.days == 0 {
            return start.addingTimeInterval(duration.seconds)
        }
        if excludes.isEmpty {
            let shifted = calendar.date(byAdding: .day, value: duration.days, to: start) ?? start
            return shifted.addingTimeInterval(duration.seconds)
        }
        // Step day by day so excluded days (weekends / holidays) extend the task
        // duration rather than consuming working days.
        var cursor = start
        var remaining = duration.days
        var guardSteps = 0
        while remaining > 0 && guardSteps < maximumExcludedSkipDays {
            guardSteps += 1
            cursor = calendar.date(byAdding: .day, value: 1, to: cursor) ?? cursor
            if !excludes.isExcluded(cursor, calendar: calendar) {
                remaining -= 1
            }
        }
        return cursor.addingTimeInterval(duration.seconds)
    }

    private static func parseDate(_ token: String, format: String, calendar: Calendar) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = calendar.timeZone
        formatter.calendar = calendar
        formatter.dateFormat = unicodeDateFormat(fromMoment: format)
        if let parsed = formatter.date(from: token) {
            return parsed
        }
        // Fallback to standard ISO date when a custom format wasn't matched.
        if format != "YYYY-MM-DD" {
            formatter.dateFormat = "yyyy-MM-dd"
            if let parsed = formatter.date(from: token) {
                return parsed
            }
        }
        return nil
    }

    /// Converts common Moment.js / Mermaid `dateFormat` tokens into Unicode
    /// TR35 `DateFormatter` tokens.
    static func unicodeDateFormat(fromMoment moment: String) -> String {
        var result = moment
        result = result.replacingOccurrences(of: "YYYY", with: "yyyy")
        result = result.replacingOccurrences(of: "YY", with: "yy")
        result = result.replacingOccurrences(of: "DD", with: "dd")
        // Replace single `D` only when not already part of `dd`.
        var output = ""
        output.reserveCapacity(result.count)
        for ch in result {
            if ch == "D" {
                output.append("d")
            } else {
                output.append(ch)
            }
        }
        return output
    }

    /// Converts common strftime `axisFormat` directives (e.g. `%Y-%m-%d`,
    /// `%b %d`) into Unicode TR35 `DateFormatter` format strings.
    static func unicodeDateFormat(fromStrftime strftime: String) -> String {
        var output = ""
        output.reserveCapacity(strftime.count * 2)
        var index = strftime.startIndex
        while index < strftime.endIndex {
            let ch = strftime[index]
            if ch == "%" {
                let next = strftime.index(after: index)
                if next < strftime.endIndex {
                    switch strftime[next] {
                    case "Y": output.append("yyyy")
                    case "y": output.append("yy")
                    case "m": output.append("MM")
                    case "d", "e": output.append("dd")
                    case "b": output.append("MMM")
                    case "B": output.append("MMMM")
                    case "a": output.append("EEE")
                    case "A": output.append("EEEE")
                    case "H": output.append("HH")
                    case "I": output.append("hh")
                    case "M": output.append("mm")
                    case "S": output.append("ss")
                    case "p": output.append("a")
                    case "j": output.append("DDD")
                    case "W", "U": output.append("ww")
                    case "%": output.append("'%'")
                    default:
                        output.append("'\(strftime[next])'")
                    }
                    index = strftime.index(after: next)
                    continue
                }
            }
            if ch.isLetter {
                output.append("'\(ch)'")
            } else {
                output.append(ch)
            }
            index = strftime.index(after: index)
        }
        return output.isEmpty ? "yyyy-MM-dd" : output
    }
}

// MARK: - Core Graphics Renderer

enum MermaidGanttRenderer {
    private struct Palette: Sendable {
        let background: CGColor
        let text: CGColor
        let mutedText: CGColor
        let gridLine: CGColor
        let sectionBand: CGColor
        let taskNormalFill: CGColor
        let taskNormalStroke: CGColor
        let taskActiveFill: CGColor
        let taskActiveStroke: CGColor
        let taskDoneFill: CGColor
        let taskDoneStroke: CGColor
        let taskCritFill: CGColor
        let taskCritStroke: CGColor
        let milestoneFill: CGColor
        let milestoneStroke: CGColor
        let barLabel: CGColor

        /// Mirrors BeautifulMermaid's `.zincLight` and `.zincDark` presets
        /// using pure `CGColor` so the renderer stays free of AppKit calls.
        static func zinc(dark: Bool, background: CGColor) -> Palette {
            if dark {
                return Palette(
                    background: background,
                    text: srgb(0xFA, 0xFA, 0xFA),
                    mutedText: srgb(0xA1, 0xA1, 0xAA),
                    gridLine: srgb(0x3F, 0x3F, 0x46, alpha: 0.7),
                    sectionBand: srgb(0x27, 0x27, 0x2A, alpha: 0.75),
                    taskNormalFill: srgb(0x3B, 0x82, 0xF6),
                    taskNormalStroke: srgb(0x60, 0xA5, 0xFA),
                    taskActiveFill: srgb(0x0E, 0xA5, 0xE9),
                    taskActiveStroke: srgb(0x38, 0xBD, 0xF8),
                    taskDoneFill: srgb(0x52, 0x52, 0x5B),
                    taskDoneStroke: srgb(0x71, 0x71, 0x7A),
                    taskCritFill: srgb(0xDC, 0x26, 0x26),
                    taskCritStroke: srgb(0xF8, 0x71, 0x71),
                    milestoneFill: srgb(0xF5, 0x9E, 0x0B),
                    milestoneStroke: srgb(0xFB, 0xBF, 0x24),
                    barLabel: srgb(0xFA, 0xFA, 0xFA))
            }
            return Palette(
                background: background,
                text: srgb(0x18, 0x18, 0x1B),
                mutedText: srgb(0x71, 0x71, 0x7A),
                gridLine: srgb(0xE4, 0xE4, 0xE7),
                sectionBand: srgb(0xF4, 0xF4, 0xF5),
                taskNormalFill: srgb(0x3B, 0x82, 0xF6),
                taskNormalStroke: srgb(0x25, 0x63, 0xEB),
                taskActiveFill: srgb(0x02, 0x84, 0xC7),
                taskActiveStroke: srgb(0x03, 0x69, 0xA1),
                taskDoneFill: srgb(0xA1, 0xA1, 0xAA),
                taskDoneStroke: srgb(0x71, 0x71, 0x7A),
                taskCritFill: srgb(0xEF, 0x44, 0x44),
                taskCritStroke: srgb(0xDC, 0x26, 0x26),
                milestoneFill: srgb(0xF5, 0x9E, 0x0B),
                milestoneStroke: srgb(0xD9, 0x77, 0x06),
                barLabel: srgb(0xFF, 0xFF, 0xFF))
        }

        private static func srgb(_ r: Int, _ g: Int, _ b: Int, alpha: CGFloat = 1) -> CGColor {
            CGColor(
                srgbRed: CGFloat(r) / 255.0,
                green: CGFloat(g) / 255.0,
                blue: CGFloat(b) / 255.0,
                alpha: alpha)
        }
    }

    private enum Metrics {
        static let padding: CGFloat = 16
        static let titleHeight: CGFloat = 30
        static let axisHeight: CGFloat = 24
        static let sectionHeaderHeight: CGFloat = 24
        static let rowHeight: CGFloat = 28
        static let barHeight: CGFloat = 18
        static let barCornerRadius: CGFloat = 4
        static let milestoneHalfSize: CGFloat = 6.5
        static let minLabelColumnWidth: CGFloat = 120
        static let maxLabelColumnWidth: CGFloat = 220
        static let minChartWidth: CGFloat = 320
        static let labelGap: CGFloat = 12
    }

    static func render(
        source: String,
        maxWidth: CGFloat,
        dark: Bool,
        scale: CGFloat,
        background: CGColor,
        transparent: Bool
    ) throws -> RenderedDiagramBitmap {
        let chart = try MermaidGanttParser.parse(source)
        return try render(
            chart,
            maxWidth: maxWidth,
            dark: dark,
            scale: scale,
            background: background,
            transparent: transparent)
    }

    static func render(
        _ chart: GanttChart,
        maxWidth: CGFloat,
        dark: Bool,
        scale: CGFloat,
        background: CGColor,
        transparent: Bool
    ) throws -> RenderedDiagramBitmap {
        try Task.checkCancellation()
        guard maxWidth.isFinite, maxWidth >= 1 else {
            throw GanttRenderError.couldNotRasterise
        }

        let tasks = chart.allTasks
        guard !tasks.isEmpty else { throw GanttRenderError.noTasks }

        let palette = Palette.zinc(dark: dark, background: background)
        let titleFont = makeFont(size: 14, bold: true)
        let sectionFont = makeFont(size: 11.5, bold: true)
        let labelFont = makeFont(size: 11, bold: false)
        let axisFont = makeFont(size: 10, bold: false)

        // Compute left label column width from actual task label measurements.
        var widestLabel: CGFloat = 0
        for task in tasks {
            let w = measureTextWidth(task.label, font: labelFont)
            widestLabel = max(widestLabel, w)
        }
        let labelColumnWidth = min(
            max(ceil(widestLabel) + Metrics.labelGap, Metrics.minLabelColumnWidth),
            Metrics.maxLabelColumnWidth)

        // Compute natural logical canvas size.
        let naturalChartWidth = max(
            Metrics.minChartWidth,
            min(maxWidth - Metrics.padding * 2 - labelColumnWidth, 920))
        let naturalWidth = Metrics.padding * 2 + labelColumnWidth + naturalChartWidth

        var totalHeight = Metrics.padding * 2 + Metrics.axisHeight
        if chart.title != nil {
            totalHeight += Metrics.titleHeight
        }
        for section in chart.sections {
            if !section.title.isEmpty {
                totalHeight += Metrics.sectionHeaderHeight
            }
            totalHeight += CGFloat(section.tasks.count) * Metrics.rowHeight
        }

        let bounds = CGRect(x: 0, y: 0, width: max(1, naturalWidth), height: max(1, totalHeight))
        let columnFit = min(
            1,
            min(
                maxWidth / bounds.width,
                MermaidRenderWorker.maxDrawnLength / max(bounds.width, bounds.height)))
        let logicalSize = CGSize(
            width: bounds.width * columnFit,
            height: bounds.height * columnFit)

        guard let pixels = MermaidRenderWorker.fittedPixelDimensions(
            for: logicalSize, scale: scale)
        else { throw GanttRenderError.couldNotRasterise }

        guard let context = CGContext(
            data: nil,
            width: pixels.width,
            height: pixels.height,
            bitsPerComponent: 8,
            bytesPerRow: 0,
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
                | CGBitmapInfo.byteOrder32Big.rawValue)
        else { throw GanttRenderError.couldNotRasterise }

        if !transparent {
            context.setFillColor(palette.background)
            context.fill(
                CGRect(
                    x: 0, y: 0,
                    width: CGFloat(pixels.width), height: CGFloat(pixels.height)))
        }

        // Top-left coordinate system matching BeautifulMermaid's DiagramRenderer.
        context.translateBy(x: 0, y: CGFloat(pixels.height))
        context.scaleBy(x: 1, y: -1)
        context.scaleBy(
            x: CGFloat(pixels.width) / bounds.width,
            y: CGFloat(pixels.height) / bounds.height)

        // Compute timeline range.
        let minStart = tasks.map(\.start).min()!
        let maxEnd = tasks.map(\.end).max()!
        let rawSpan = maxEnd.timeIntervalSince(minStart)
        let span: TimeInterval = rawSpan > 0 ? rawSpan : 86_400
        let timelineLeft = Metrics.padding + labelColumnWidth
        let timelineRight = bounds.width - Metrics.padding
        let timelineWidth = max(1, timelineRight - timelineLeft)

        func xPosition(for date: Date) -> CGFloat {
            let fraction = date.timeIntervalSince(minStart) / span
            return timelineLeft + CGFloat(min(max(fraction, 0), 1)) * timelineWidth
        }

        var cursorY = Metrics.padding

        // Title
        if let title = chart.title, !title.isEmpty {
            let titleWidth = measureTextWidth(title, font: titleFont)
            let titleX = max(Metrics.padding, (bounds.width - titleWidth) / 2)
            drawText(
                title, font: titleFont, color: palette.text,
                at: CGPoint(x: titleX, y: cursorY + 4), in: context)
            cursorY += Metrics.titleHeight
        }

        // Axis ticks & grid
        let axisTop = cursorY
        let chartBottom = bounds.height - Metrics.padding
        let tickCount = max(3, min(7, Int(timelineWidth / 95)))
        let tickFormatter = makeAxisFormatter(
            axisFormat: chart.axisFormat, span: span)

        context.saveGState()
        context.setStrokeColor(palette.gridLine)
        context.setLineWidth(1)
        // Horizontal axis divider
        context.move(to: CGPoint(x: timelineLeft, y: axisTop + Metrics.axisHeight - 2))
        context.addLine(to: CGPoint(x: timelineRight, y: axisTop + Metrics.axisHeight - 2))
        context.strokePath()

        for step in 0...tickCount {
            let fraction = Double(step) / Double(tickCount)
            let tickDate = minStart.addingTimeInterval(span * fraction)
            let x = (timelineLeft + CGFloat(fraction) * timelineWidth).rounded() + 0.5
            context.move(to: CGPoint(x: x, y: axisTop + Metrics.axisHeight - 2))
            context.addLine(to: CGPoint(x: x, y: chartBottom))
            context.strokePath()

            let tickText = tickFormatter.string(from: tickDate)
            let tickWidth = measureTextWidth(tickText, font: axisFont)
            let clampedX: CGFloat
            if step == 0 {
                clampedX = timelineLeft
            } else if step == tickCount {
                clampedX = max(timelineLeft, timelineRight - tickWidth)
            } else {
                clampedX = min(max(x - tickWidth / 2, timelineLeft), timelineRight - tickWidth)
            }
            drawText(
                tickText, font: axisFont, color: palette.mutedText,
                at: CGPoint(x: clampedX, y: axisTop + 4), in: context)
        }
        context.restoreGState()

        cursorY += Metrics.axisHeight

        // Sections and tasks
        for section in chart.sections {
            try Task.checkCancellation()

            if !section.title.isEmpty {
                let bandRect = CGRect(
                    x: Metrics.padding,
                    y: cursorY,
                    width: bounds.width - Metrics.padding * 2,
                    height: Metrics.sectionHeaderHeight)
                context.saveGState()
                context.setFillColor(palette.sectionBand)
                context.addPath(
                    CGPath(
                        roundedRect: bandRect,
                        cornerWidth: 4, cornerHeight: 4, transform: nil))
                context.fillPath()
                context.restoreGState()

                drawClippedText(
                    section.title, font: sectionFont, color: palette.text,
                    in: bandRect.insetBy(dx: 8, dy: 4), in: context)
                cursorY += Metrics.sectionHeaderHeight
            }

            for task in section.tasks {
                let rowRect = CGRect(
                    x: Metrics.padding,
                    y: cursorY,
                    width: labelColumnWidth - Metrics.labelGap,
                    height: Metrics.rowHeight)
                drawClippedText(
                    task.label, font: labelFont, color: palette.text,
                    in: CGRect(
                        x: rowRect.minX + 4, y: rowRect.minY + 7,
                        width: max(1, rowRect.width - 4), height: rowRect.height - 8),
                    in: context)

                let startX = xPosition(for: task.start)
                let endX = xPosition(for: task.end)
                let centerY = cursorY + Metrics.rowHeight / 2

                if task.status.contains(.milestone) {
                    let s = Metrics.milestoneHalfSize
                    let diamond = CGMutablePath()
                    diamond.move(to: CGPoint(x: startX, y: centerY - s))
                    diamond.addLine(to: CGPoint(x: startX + s, y: centerY))
                    diamond.addLine(to: CGPoint(x: startX, y: centerY + s))
                    diamond.addLine(to: CGPoint(x: startX - s, y: centerY))
                    diamond.closeSubpath()

                    context.saveGState()
                    context.addPath(diamond)
                    context.setFillColor(palette.milestoneFill)
                    context.fillPath()
                    context.addPath(diamond)
                    context.setStrokeColor(palette.milestoneStroke)
                    context.setLineWidth(1.25)
                    context.strokePath()
                    context.restoreGState()
                } else {
                    let barWidth = max(6, endX - startX)
                    let clampedX = min(startX, timelineRight - barWidth)
                    let barRect = CGRect(
                        x: clampedX,
                        y: centerY - Metrics.barHeight / 2,
                        width: barWidth,
                        height: Metrics.barHeight)
                    let (fill, stroke) = colors(for: task.status, in: palette)
                    let barPath = CGPath(
                        roundedRect: barRect,
                        cornerWidth: Metrics.barCornerRadius,
                        cornerHeight: Metrics.barCornerRadius,
                        transform: nil)

                    context.saveGState()
                    context.addPath(barPath)
                    context.setFillColor(fill)
                    context.fillPath()
                    context.addPath(barPath)
                    context.setStrokeColor(stroke)
                    context.setLineWidth(1)
                    context.strokePath()
                    context.restoreGState()
                }

                cursorY += Metrics.rowHeight
            }
        }

        try Task.checkCancellation()
        guard let image = context.makeImage(),
            let cropped = try MermaidRenderWorker.cropDiagramCanvas(
                image,
                context: context,
                background: background,
                originalSize: logicalSize,
                originalFit: columnFit,
                maxWidth: maxWidth)
        else {
            throw GanttRenderError.couldNotRasterise
        }
        return cropped
    }

    private static func colors(
        for status: GanttTaskStatus, in palette: Palette
    ) -> (fill: CGColor, stroke: CGColor) {
        if status.contains(.crit) {
            return (palette.taskCritFill, palette.taskCritStroke)
        }
        if status.contains(.done) {
            return (palette.taskDoneFill, palette.taskDoneStroke)
        }
        if status.contains(.active) {
            return (palette.taskActiveFill, palette.taskActiveStroke)
        }
        return (palette.taskNormalFill, palette.taskNormalStroke)
    }

    private static func makeFont(size: CGFloat, bold: Bool) -> CTFont {
        let base = CTFontCreateUIFontForLanguage(.system, size, nil)
            ?? CTFontCreateWithName("Helvetica" as CFString, size, nil)
        guard bold else { return base }
        return CTFontCreateCopyWithSymbolicTraits(
            base, size, nil, .traitBold, .traitBold) ?? base
    }

    private static func makeAxisFormatter(axisFormat: String?, span: TimeInterval) -> DateFormatter
    {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        if let axisFormat, !axisFormat.isEmpty {
            formatter.dateFormat = MermaidGanttParser.unicodeDateFormat(fromStrftime: axisFormat)
        } else if span <= 2 * 86_400 {
            formatter.dateFormat = "MMM d HH:mm"
        } else if span <= 180 * 86_400 {
            formatter.dateFormat = "MMM d"
        } else {
            formatter.dateFormat = "yyyy-MM-dd"
        }
        return formatter
    }

    private static func measureTextWidth(_ text: String, font: CTFont) -> CGFloat {
        let attributes: [CFString: Any] = [kCTFontAttributeName: font]
        guard let attributed = CFAttributedStringCreate(
            nil, text as CFString, attributes as CFDictionary)
        else { return 0 }
        let line = CTLineCreateWithAttributedString(attributed)
        return CGFloat(CTLineGetTypographicBounds(line, nil, nil, nil))
    }

    private static func drawText(
        _ text: String,
        font: CTFont,
        color: CGColor,
        at origin: CGPoint,
        in context: CGContext
    ) {
        let attributes: [CFString: Any] = [
            kCTFontAttributeName: font,
            kCTForegroundColorAttributeName: color,
        ]
        guard let attributed = CFAttributedStringCreate(
            nil, text as CFString, attributes as CFDictionary)
        else { return }
        let line = CTLineCreateWithAttributedString(attributed)
        var ascent: CGFloat = 0
        var descent: CGFloat = 0
        _ = CTLineGetTypographicBounds(line, &ascent, &descent, nil)

        context.saveGState()
        defer { context.restoreGState() }
        context.textMatrix = CGAffineTransform(scaleX: 1, y: -1)
        context.textPosition = CGPoint(x: origin.x, y: origin.y + ascent)
        CTLineDraw(line, context)
    }

    private static func drawClippedText(
        _ text: String,
        font: CTFont,
        color: CGColor,
        in rect: CGRect,
        in context: CGContext
    ) {
        guard rect.width > 0, rect.height > 0 else { return }
        context.saveGState()
        defer { context.restoreGState() }
        context.clip(to: rect)
        drawText(text, font: font, color: color, at: rect.origin, in: context)
    }
}
