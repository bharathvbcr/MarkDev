//
//  AppcastFeed.swift
//  MarkDevKit
//
//  Sparkle 2 appcast metadata and version comparison for macOS 15+.
//

import Foundation

/// One downloadable release item from MarkDev's Sparkle `appcast.xml` feed.
public struct AppcastReleaseItem: Equatable, Sendable {
    public let title: String
    public let version: Int
    public let shortVersionString: String
    public let minimumSystemVersion: String
    public let downloadURL: URL
    public let edSignature: String?
    public let length: Int64

    public init(
        title: String,
        version: Int,
        shortVersionString: String,
        minimumSystemVersion: String,
        downloadURL: URL,
        edSignature: String?,
        length: Int64
    ) {
        self.title = title
        self.version = version
        self.shortVersionString = shortVersionString
        self.minimumSystemVersion = minimumSystemVersion
        self.downloadURL = downloadURL
        self.edSignature = edSignature
        self.length = length
    }

    /// Returns whether `osVersion` meets or exceeds `minimumSystemVersion`.
    public func supports(osVersion: OperatingSystemVersion) -> Bool {
        let parts = minimumSystemVersion.split(separator: ".").compactMap { Int($0) }
        let reqMajor = parts.count > 0 ? parts[0] : 15
        let reqMinor = parts.count > 1 ? parts[1] : 0
        let reqPatch = parts.count > 2 ? parts[2] : 0
        if osVersion.majorVersion != reqMajor {
            return osVersion.majorVersion > reqMajor
        }
        if osVersion.minorVersion != reqMinor {
            return osVersion.minorVersion > reqMinor
        }
        return osVersion.patchVersion >= reqPatch
    }

    /// Returns whether this release is newer than `currentBuild` and supported
    /// on `osVersion`.
    public func isUpdateAvailable(
        overBuild currentBuild: Int,
        on osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> Bool {
        version > currentBuild && supports(osVersion: osVersion)
    }
}

/// Pure-Foundation parser for Sparkle 2 `appcast.xml` feeds.
public enum AppcastFeedParser {
    /// Parses `data` and returns every well-formed HTTPS release item.
    public static func parse(_ data: Data) -> [AppcastReleaseItem] {
        let delegate = ParserDelegate()
        let parser = XMLParser(data: data)
        parser.delegate = delegate
        parser.shouldProcessNamespaces = false
        guard parser.parse() else { return [] }
        return delegate.items
    }

    /// Returns the highest-build release item compatible with `osVersion` that
    /// is newer than `currentBuild`.
    public static func latestUpdate(
        in data: Data,
        overBuild currentBuild: Int,
        on osVersion: OperatingSystemVersion = ProcessInfo.processInfo.operatingSystemVersion
    ) -> AppcastReleaseItem? {
        parse(data)
            .filter { $0.isUpdateAvailable(overBuild: currentBuild, on: osVersion) }
            .max(by: { $0.version < $1.version })
    }

    private final class ParserDelegate: NSObject, XMLParserDelegate {
        var items: [AppcastReleaseItem] = []

        private var inItem = false
        private var currentElement = ""
        private var buffer = ""

        private var title = ""
        private var versionText = ""
        private var shortVersionText = ""
        private var minimumOS = "15.0"
        private var enclosureURL: URL?
        private var edSignature: String?
        private var length: Int64 = 0

        func parser(
            _ parser: XMLParser,
            didStartElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?,
            attributes attributeDict: [String: String] = [:]
        ) {
            currentElement = elementName
            buffer = ""
            if elementName == "item" {
                inItem = true
                title = ""
                versionText = ""
                shortVersionText = ""
                minimumOS = "15.0"
                enclosureURL = nil
                edSignature = nil
                length = 0
            } else if inItem, elementName == "enclosure" {
                if let rawURL = attributeDict["url"],
                    let url = URL(string: rawURL),
                    url.scheme?.lowercased() == "https"
                {
                    enclosureURL = url
                }
                if let rawLength = attributeDict["length"], let parsedLength = Int64(rawLength) {
                    length = parsedLength
                }
                edSignature = attributeDict["sparkle:edSignature"]
                if let attrVersion = attributeDict["sparkle:version"], versionText.isEmpty {
                    versionText = attrVersion
                }
                if let attrShort = attributeDict["sparkle:shortVersionString"],
                    shortVersionText.isEmpty
                {
                    shortVersionText = attrShort
                }
            }
        }

        func parser(_ parser: XMLParser, foundCharacters string: String) {
            guard inItem else { return }
            buffer.append(string)
        }

        func parser(
            _ parser: XMLParser,
            didEndElement elementName: String,
            namespaceURI: String?,
            qualifiedName qName: String?
        ) {
            guard inItem else { return }
            let trimmed = buffer.trimmingCharacters(in: .whitespacesAndNewlines)
            switch elementName {
            case "title":
                title = trimmed
            case "sparkle:version":
                versionText = trimmed
            case "sparkle:shortVersionString":
                shortVersionText = trimmed
            case "sparkle:minimumSystemVersion":
                if !trimmed.isEmpty { minimumOS = trimmed }
            case "item":
                if let version = Int(versionText),
                    !shortVersionText.isEmpty,
                    let downloadURL = enclosureURL,
                    length > 0
                {
                    items.append(
                        AppcastReleaseItem(
                            title: title,
                            version: version,
                            shortVersionString: shortVersionText,
                            minimumSystemVersion: minimumOS,
                            downloadURL: downloadURL,
                            edSignature: edSignature,
                            length: length))
                }
                inItem = false
            default:
                break
            }
            currentElement = ""
            buffer = ""
        }
    }
}
