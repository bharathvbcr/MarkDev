import Foundation

#if canImport(CMarkDev)
    import CMarkDev
#endif

/// Recoverable failures from the bounded Rust HTML renderer.
public enum HTMLExporterError: Error, Equatable, LocalizedError {
    case unsupportedLocation(URL)
    case sourceTooLarge(maximumBytes: Int)
    case titleTooLarge(maximumBytes: Int)
    case renderingFailed
    case invalidRendererOutput
    case siteExportFailed(String)

    public var errorDescription: String? {
        switch self {
        case .unsupportedLocation(let url):
            "HTML can only be exported to a file on this Mac, not \(url.scheme ?? "that location")."
        case .sourceTooLarge(let maximumBytes):
            "This note is too large to export safely. The limit is \(maximumBytes / 1_048_576) MiB."
        case .titleTooLarge(let maximumBytes):
            "The export title is too large. The limit is \(maximumBytes / 1_024) KiB."
        case .renderingFailed:
            "MarkDev could not render this note as HTML."
        case .invalidRendererOutput:
            "The HTML renderer returned invalid text."
        case .siteExportFailed(let reason):
            reason
        }
    }
}

/// One safe export boundary shared by UI actions and tests.
public enum HTMLExporter {
    public static let maximumSourceBytes = MarkdownReadLimits.maximumDocumentBytes
    public static let maximumTitleBytes = 8 * 1_024
    private static let maximumOutputBytes = 64 * 1_024 * 1_024

    /// Renders `markdown` as a standalone, script-free HTML document.
    ///
    /// When `baseDirectory` is the folder the note lives in, local pictures the
    /// note references (SVG, PNG, JPEG, GIF, WebP, AVIF, BMP, ICO) are copied
    /// into the document, so the export displays correctly in any browser and
    /// from any location. Pictures are identified by their bytes; anything
    /// else keeps its original relative destination. `![[Note]]` embeds are
    /// transcluded, and Obsidian's by-name `![[picture.png]]` is searched for
    /// inside `vaultRoot` (or the nearest `.obsidian`/`.git` folder).
    ///
    /// Local files the page links to without embedding (other notes, audio,
    /// video, PDFs) are addressed from `outputDirectory`, the folder the page
    /// is saved in, or from the note's folder when it is `nil`. `fileURLs`
    /// makes them absolute `file://` URLs instead, for a page in a temporary
    /// location.
    public static func render(
        markdown: String, title: String, baseDirectory: URL? = nil, vaultRoot: URL? = nil,
        outputDirectory: URL? = nil, fileURLs: Bool = false
    ) throws -> String {
        guard markdown.utf8.count <= maximumSourceBytes else {
            throw HTMLExporterError.sourceTooLarge(maximumBytes: maximumSourceBytes)
        }
        guard title.utf8.count <= maximumTitleBytes else {
            throw HTMLExporterError.titleTooLarge(maximumBytes: maximumTitleBytes)
        }
        // Materialise only after the cheap views prove both buffers are in
        // bounds; otherwise the safety check itself doubles hostile input.
        let source = Array(markdown.utf8)
        let titleBytes = Array(title.utf8)
        // Only a strictly local folder may be read for pictures; anything else
        // renders exactly as an export without a base.
        let basePath: [UInt8] =
            baseDirectory.flatMap { url in
                BoundedRegularFileReader.hasLocalFileAuthority(url)
                    ? Array(url.standardizedFileURL.path.utf8) : nil
            } ?? []
        let vaultPath: [UInt8] =
            vaultRoot.flatMap { url in
                BoundedRegularFileReader.hasLocalFileAuthority(url)
                    ? Array(url.standardizedFileURL.path.utf8) : nil
            } ?? []
        let outputPath: [UInt8] =
            outputDirectory.flatMap { url in
                BoundedRegularFileReader.hasLocalFileAuthority(url)
                    ? Array(url.standardizedFileURL.path.utf8) : nil
            } ?? []

        #if canImport(CMarkDev)
            let handle = source.withUnsafeBufferPointer { sourceBuffer in
                titleBytes.withUnsafeBufferPointer { titleBuffer in
                    basePath.withUnsafeBufferPointer { baseBuffer in
                        vaultPath.withUnsafeBufferPointer { vaultBuffer in
                            outputPath.withUnsafeBufferPointer { outputBuffer in
                                md_html_render_with_base(
                                    sourceBuffer.baseAddress, UInt(sourceBuffer.count),
                                    titleBuffer.baseAddress, UInt(titleBuffer.count),
                                    baseBuffer.baseAddress, UInt(baseBuffer.count),
                                    vaultBuffer.baseAddress, UInt(vaultBuffer.count),
                                    outputBuffer.baseAddress, UInt(outputBuffer.count),
                                    fileURLs)
                            }
                        }
                    }
                }
            }
            guard let handle else { throw HTMLExporterError.renderingFailed }
            defer { md_html_free(handle) }

            var count: UInt = 0
            guard let bytes = md_html_bytes(handle, &count), count <= UInt(maximumOutputBytes) else {
                throw HTMLExporterError.invalidRendererOutput
            }
            guard let output = String(
                bytes: UnsafeBufferPointer(start: bytes, count: Int(count)), encoding: .utf8)
            else {
                throw HTMLExporterError.invalidRendererOutput
            }
            return output
        #else
            throw HTMLExporterError.renderingFailed
        #endif
    }

    /// Renders before opening the destination and then uses Foundation's
    /// atomic sibling-file replacement, so a render or write failure cannot
    /// leave a plausible-looking partial export behind.
    public static func write(
        markdown: String, title: String, baseDirectory: URL? = nil, vaultRoot: URL? = nil,
        fileURLs: Bool = false, to destination: URL
    ) throws {
        // `isFileURL` alone is insufficient: Foundation exposes the local
        // path of `file://remote-host/path`, and its write APIs silently use
        // that path while discarding the remote authority. Keep export on the
        // same strict local-file boundary as every document read.
        guard BoundedRegularFileReader.hasLocalFileAuthority(destination) else {
            throw HTMLExporterError.unsupportedLocation(destination)
        }
        // Links are written from where the page will live, so an export saved
        // away from its note still reaches the note's neighbours.
        let output = try render(
            markdown: markdown, title: title, baseDirectory: baseDirectory, vaultRoot: vaultRoot,
            outputDirectory: destination.deletingLastPathComponent(), fileURLs: fileURLs)
        try output.write(to: destination, atomically: true, encoding: .utf8)
    }

    /// Folder that holds browser previews. Each preview gets its own
    /// subfolder so concurrent previews of same-named notes never collide.
    public static var browserPreviewDirectory: URL {
        FileManager.default.temporaryDirectory
            .appendingPathComponent("MarkDev Browser Preview", isDirectory: true)
    }

    /// Renders a note into a fresh file under ``browserPreviewDirectory`` and
    /// returns its URL, ready to hand to the default browser.
    ///
    /// Pictures are embedded, so the preview does not depend on its location
    /// relative to the note. Previews older than a day are removed first.
    public static func writeBrowserPreview(
        markdown: String, title: String, baseDirectory: URL?, vaultRoot: URL? = nil
    ) throws -> URL {
        let fileManager = FileManager.default
        let root = browserPreviewDirectory
        removeStalePreviews(in: root, olderThan: 24 * 60 * 60)
        let folder = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try fileManager.createDirectory(
            at: folder, withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700])
        let destination = folder.appendingPathComponent(
            previewFileName(for: title), isDirectory: false)
        // The preview sits in a temporary folder, so relative links would
        // point nowhere: address the vault by absolute `file://` URLs.
        try write(
            markdown: markdown, title: title, baseDirectory: baseDirectory, vaultRoot: vaultRoot,
            fileURLs: true, to: destination)
        return destination
    }

    /// A safe single path component for a preview file, ending in `.html`.
    public static func previewFileName(for title: String) -> String {
        let disallowed = CharacterSet(charactersIn: "/:\\").union(.controlCharacters)
        let cleaned = title.unicodeScalars
            .map { disallowed.contains($0) ? "-" : String($0) }
            .joined()
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let stem = String(cleaned.prefix(120))
        let safe = stem.isEmpty || stem.hasPrefix(".") ? "Document" + stem : stem
        return safe + ".html"
    }

    private static func removeStalePreviews(in root: URL, olderThan age: TimeInterval) {
        let fileManager = FileManager.default
        guard
            let entries = try? fileManager.contentsOfDirectory(
                at: root, includingPropertiesForKeys: [.contentModificationDateKey],
                options: [.skipsHiddenFiles])
        else { return }
        let cutoff = Date().addingTimeInterval(-age)
        for entry in entries {
            let modified = try? entry.resourceValues(forKeys: [.contentModificationDateKey])
                .contentModificationDate
            if let modified, modified < cutoff {
                try? fileManager.removeItem(at: entry)
            }
        }
    }

    // MARK: - Vault site

    /// Structured publishing options for whole-vault static site export.
    ///
    /// Any non-nil field overrides the corresponding entry in `markdev.site.toml`.
    public struct VaultSiteOptions: Encodable, Equatable, Sendable {
        public enum IndexStrategy: String, Encodable, Equatable, Sendable {
            case preserveRoot = "preserve_root"
            case directory = "directory"
        }

        public enum RobotsPolicy: String, Encodable, Equatable, Sendable {
            case allow = "allow"
            case disallow = "disallow"
        }

        public var siteURL: String?
        public var title: String?
        public var description: String?
        public var indexStrategy: IndexStrategy?
        public var robotsPolicy: RobotsPolicy?
        public var emitLLMsFull: Bool?

        public init(
            siteURL: String? = nil,
            title: String? = nil,
            description: String? = nil,
            indexStrategy: IndexStrategy? = nil,
            robotsPolicy: RobotsPolicy? = nil,
            emitLLMsFull: Bool? = nil
        ) {
            self.siteURL = siteURL
            self.title = title
            self.description = description
            self.indexStrategy = indexStrategy
            self.robotsPolicy = robotsPolicy
            self.emitLLMsFull = emitLLMsFull
        }

        enum CodingKeys: String, CodingKey {
            case siteURL = "site_url"
            case title
            case description
            case indexStrategy = "index_strategy"
            case robotsPolicy = "robots_policy"
            case emitLLMsFull = "emit_llms_full"
        }
    }

    /// What exporting a vault as a site did.
    public struct VaultSiteReport: Decodable, Equatable, Sendable {
        /// Pages written, not counting the generated directory index.
        public let pages: Int
        /// Notes not exported, each with the reason.
        public let skipped: [String]
        /// The site's front page.
        public let index: String
        /// Generated directory listing path when an authored root `index.md` was preserved.
        public let directory: String?
        /// Crawler and discovery files written alongside the site.
        public let crawlerFiles: [String]
        /// Whether the vault had more notes than one export renders.
        public let truncated: Bool

        public var indexURL: URL { URL(fileURLWithPath: index) }
        public var directoryURL: URL? { directory.map { URL(fileURLWithPath: $0) } }
        public var crawlerFileCount: Int { crawlerFiles.count }

        enum CodingKeys: String, CodingKey {
            case pages
            case skipped
            case index
            case directory
            case crawlerFiles = "crawler_files"
            case truncated
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            self.pages = try container.decode(Int.self, forKey: .pages)
            self.skipped = try container.decode([String].self, forKey: .skipped)
            self.index = try container.decode(String.self, forKey: .index)
            self.directory = try container.decodeIfPresent(String.self, forKey: .directory)
            self.crawlerFiles =
                try container.decodeIfPresent([String].self, forKey: .crawlerFiles) ?? []
            self.truncated = try container.decode(Bool.self, forKey: .truncated)
        }
    }

    /// Renders every note in `vaultRoot` into `outputDirectory` as a linked
    /// static site — each note a page at the same relative path, links
    /// between notes pointing at each other's pages, crawler files
    /// (`robots.txt`, `sitemap.xml`, `llms.txt`, and optional `llms-full.txt`),
    /// and a root index honoring `markdev.site.toml` and `options`. Blocking:
    /// call it off the main actor.
    public static func exportVaultSite(
        vaultRoot: URL, to outputDirectory: URL, options: VaultSiteOptions? = nil
    ) throws -> VaultSiteReport {
        guard BoundedRegularFileReader.hasLocalFileAuthority(vaultRoot),
            BoundedRegularFileReader.hasLocalFileAuthority(outputDirectory)
        else {
            throw HTMLExporterError.unsupportedLocation(outputDirectory)
        }
        let vault = Array(vaultRoot.standardizedFileURL.path.utf8)
        let output = Array(outputDirectory.standardizedFileURL.path.utf8)
        let configBytes: [UInt8]
        if let options {
            do {
                configBytes = Array(try JSONEncoder().encode(options))
            } catch {
                throw HTMLExporterError.siteExportFailed(
                    "Could not encode site export options: \(error.localizedDescription)")
            }
        } else {
            configBytes = []
        }
        #if canImport(CMarkDev)
            let handle = vault.withUnsafeBufferPointer { vaultBuffer in
                output.withUnsafeBufferPointer { outputBuffer in
                    if configBytes.isEmpty {
                        return md_site_export(
                            vaultBuffer.baseAddress, UInt(vaultBuffer.count),
                            outputBuffer.baseAddress, UInt(outputBuffer.count))
                    }
                    return configBytes.withUnsafeBufferPointer { configBuffer in
                        md_site_export_with_config(
                            vaultBuffer.baseAddress, UInt(vaultBuffer.count),
                            outputBuffer.baseAddress, UInt(outputBuffer.count),
                            configBuffer.baseAddress, UInt(configBuffer.count))
                    }
                }
            }
            guard let handle else { throw HTMLExporterError.renderingFailed }
            defer { md_html_free(handle) }
            var count: UInt = 0
            guard let bytes = md_html_bytes(handle, &count), count <= UInt(maximumOutputBytes)
            else {
                throw HTMLExporterError.invalidRendererOutput
            }
            let data = Data(bytes: bytes, count: Int(count))
            if let failure = try? JSONDecoder().decode([String: String].self, from: data),
                let reason = failure["error"]
            {
                throw HTMLExporterError.siteExportFailed(reason)
            }
            guard let report = try? JSONDecoder().decode(VaultSiteReport.self, from: data) else {
                throw HTMLExporterError.invalidRendererOutput
            }
            return report
        #else
            throw HTMLExporterError.renderingFailed
        #endif
    }
}
