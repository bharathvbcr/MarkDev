import AppKit
import Foundation

#if canImport(CMarkDev)
    import CMarkDev
#endif

/// Color theme for exported HTML documents and static site pages.
public enum ExportTheme: String, CaseIterable, Identifiable, Codable, Sendable {
    case auto
    case light
    case dark

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .auto: "System"
        case .light: "Light"
        case .dark: "Dark"
        }
    }
}

/// Paper size preset for printing and PDF export.
public enum ExportPaperSize: String, CaseIterable, Identifiable, Codable, Sendable {
    case letter
    case a4
    case legal

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .letter: "US Letter"
        case .a4: "A4"
        case .legal: "US Legal"
        }
    }

    /// Paper dimensions in points (72 pt = 1 inch).
    public var sizeInPoints: NSSize {
        switch self {
        case .letter: NSSize(width: 612, height: 792)
        case .a4: NSSize(width: 595.28, height: 841.89)
        case .legal: NSSize(width: 612, height: 1008)
        }
    }
}

/// Page margin preset for printing and PDF export.
public enum ExportMarginPreset: String, CaseIterable, Identifiable, Codable, Sendable {
    case `default`
    case narrow
    case wide

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .default: "Default (0.75 in)"
        case .narrow: "Narrow (0.4 in)"
        case .wide: "Wide (1.1 in)"
        }
    }

    /// Margin in points (72 pt = 1 inch).
    public var marginInPoints: CGFloat {
        switch self {
        case .default: 54
        case .narrow: 28.8
        case .wide: 79.2
        }
    }
}

/// Home page strategy for vault website export.
public enum SiteHomePageMode: String, CaseIterable, Identifiable, Codable, Sendable {
    case preserveIndex = "preserve_index"
    case generateDirectory = "generate_directory"
    case redirectToReadme = "redirect_to_readme"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .preserveIndex: "Preserve index.md"
        case .generateDirectory: "Generate Directory"
        case .redirectToReadme: "Redirect to README.md"
        }
    }
}

/// Structured options for single-document HTML and PDF rendering.
public struct HTMLExportConfiguration: Equatable, Sendable {
    public var baseDirectory: URL?
    public var vaultRoot: URL?
    public var outputDirectory: URL?
    public var fileURLs: Bool
    public var remoteMedia: Bool
    public var theme: ExportTheme
    public var paperSize: ExportPaperSize?
    public var margins: ExportMarginPreset?
    /// Which Markdown dialect the note is rendered in.
    public var dialectPolicy: MarkdownDialectPolicy

    public init(
        baseDirectory: URL? = nil,
        vaultRoot: URL? = nil,
        outputDirectory: URL? = nil,
        fileURLs: Bool = false,
        remoteMedia: Bool = false,
        theme: ExportTheme = .auto,
        paperSize: ExportPaperSize? = nil,
        margins: ExportMarginPreset? = nil,
        dialectPolicy: MarkdownDialectPolicy = .obsidianVault
    ) {
        self.baseDirectory = baseDirectory
        self.vaultRoot = vaultRoot
        self.outputDirectory = outputDirectory
        self.fileURLs = fileURLs
        self.remoteMedia = remoteMedia
        self.theme = theme
        self.paperSize = paperSize
        self.margins = margins
        self.dialectPolicy = dialectPolicy
    }
}

/// Structured options for whole-vault static website publishing.
public struct SiteExportConfiguration: Equatable, Codable, Sendable {
    public var remoteMedia: Bool
    public var theme: ExportTheme
    public var baseURL: String
    public var homePage: SiteHomePageMode
    public var copyAssets: Bool
    public var navigation: Bool
    public var backlinks: Bool
    public var search: Bool
    public var sitemap: Bool
    public var robots: Bool
    public var llmsTxt: Bool
    public var rss: Bool
    /// Which Markdown dialect every page is rendered in.
    public var dialectPolicy: MarkdownDialectPolicy

    public init(
        remoteMedia: Bool = false,
        theme: ExportTheme = .auto,
        baseURL: String = "",
        homePage: SiteHomePageMode = .preserveIndex,
        copyAssets: Bool = true,
        navigation: Bool = true,
        backlinks: Bool = true,
        search: Bool = true,
        sitemap: Bool = true,
        robots: Bool = true,
        llmsTxt: Bool = true,
        rss: Bool = true,
        dialectPolicy: MarkdownDialectPolicy = .obsidianVault
    ) {
        self.remoteMedia = remoteMedia
        self.theme = theme
        self.baseURL = baseURL
        self.homePage = homePage
        self.copyAssets = copyAssets
        self.navigation = navigation
        self.backlinks = backlinks
        self.search = search
        self.sitemap = sitemap
        self.robots = robots
        self.llmsTxt = llmsTxt
        self.rss = rss
        self.dialectPolicy = dialectPolicy
    }

    enum CodingKeys: String, CodingKey {
        case remoteMedia = "remote_media"
        case theme
        case baseURL = "base_url"
        case homePage = "home_page"
        case copyAssets = "copy_assets"
        case navigation
        case backlinks
        case search
        case sitemap
        case robots
        case llmsTxt = "llms_txt"
        case rss
        case dialectPolicy = "dialect_policy"
    }
}

/// Recoverable failures from the bounded Rust HTML renderer.
public enum HTMLExporterError: Error, Equatable, LocalizedError {
    case unsupportedLocation(URL)
    case sourceTooLarge(maximumBytes: Int)
    case titleTooLarge(maximumBytes: Int)
    case renderingFailed
    case invalidRendererOutput
    case siteExportFailed(String)
    case printingTimedOut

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
        case .printingTimedOut:
            "The print system did not finish in time, so MarkDev stopped waiting for it."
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
        outputDirectory: URL? = nil, fileURLs: Bool = false,
        dialectPolicy: MarkdownDialectPolicy = .obsidianVault,
        fileAccess: MarkdownFileAccess = .unrestricted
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
                                var options = MDHTMLRenderOptions(
                                    base: baseBuffer.baseAddress,
                                    base_len: UInt(baseBuffer.count),
                                    vault: vaultBuffer.baseAddress,
                                    vault_len: UInt(vaultBuffer.count),
                                    output: outputBuffer.baseAddress,
                                    output_len: UInt(outputBuffer.count),
                                    extensions: dialectPolicy.cExtensions,
                                    dialect_mode: dialectPolicy.cDialectMode,
                                    file_access: fileAccess.rawValue,
                                    file_urls: fileURLs,
                                    _reserved: 0
                                )
                                return withUnsafePointer(to: &options) { optionsPtr in
                                    md_html_render(
                                        sourceBuffer.baseAddress, UInt(sourceBuffer.count),
                                        titleBuffer.baseAddress, UInt(titleBuffer.count),
                                        optionsPtr)
                                }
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
        fileURLs: Bool = false, dialectPolicy: MarkdownDialectPolicy = .obsidianVault,
        fileAccess: MarkdownFileAccess = .unrestricted, to destination: URL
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
            outputDirectory: destination.deletingLastPathComponent(), fileURLs: fileURLs,
            dialectPolicy: dialectPolicy, fileAccess: fileAccess)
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
        markdown: String, title: String, baseDirectory: URL?, vaultRoot: URL? = nil,
        dialectPolicy: MarkdownDialectPolicy = .obsidianVault,
        fileAccess: MarkdownFileAccess = .unrestricted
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
            fileURLs: true, dialectPolicy: dialectPolicy, fileAccess: fileAccess, to: destination)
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

    /// What exporting a vault as a site did.
    public struct VaultSiteReport: Decodable, Equatable, Sendable {
        /// Pages written, not counting a generated directory index.
        public let pages: Int
        /// Notes not exported, each with the reason.
        public let skipped: [String]
        /// The site's front page.
        public let index: String
        /// Whether the vault had more notes than one export renders.
        public let truncated: Bool
        /// Non-image vault assets copied into the output directory.
        public let copiedAssets: Int
        /// Site-root discovery and search files generated.
        public let generatedFiles: [String]

        public var indexURL: URL { URL(fileURLWithPath: index) }

        enum CodingKeys: String, CodingKey {
            case pages, skipped, index, truncated
            case copiedAssets = "copied_assets"
            case generatedFiles = "generated_files"
        }

        public init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            pages = try container.decode(Int.self, forKey: .pages)
            skipped = try container.decode([String].self, forKey: .skipped)
            index = try container.decode(String.self, forKey: .index)
            truncated = try container.decode(Bool.self, forKey: .truncated)
            copiedAssets = try container.decodeIfPresent(Int.self, forKey: .copiedAssets) ?? 0
            generatedFiles =
                try container.decodeIfPresent([String].self, forKey: .generatedFiles) ?? []
        }
    }

    private struct EncodedHTMLConfig: Encodable {
        let asset_base: String?
        let vault_root: String?
        let output_dir: String?
        let file_urls: Bool
        let remote_media: Bool
        let theme: ExportTheme
        let paper_size: ExportPaperSize?
        let margins: ExportMarginPreset?
        let dialect_policy: MarkdownDialectPolicy
    }

    /// Renders `markdown` as a standalone, script-free HTML document using
    /// structured configuration options (theme, remote media, print presets).
    public static func render(
        markdown: String, title: String, configuration: HTMLExportConfiguration
    ) throws -> String {
        guard markdown.utf8.count <= maximumSourceBytes else {
            throw HTMLExporterError.sourceTooLarge(maximumBytes: maximumSourceBytes)
        }
        guard title.utf8.count <= maximumTitleBytes else {
            throw HTMLExporterError.titleTooLarge(maximumBytes: maximumTitleBytes)
        }
        let source = Array(markdown.utf8)
        let titleBytes = Array(title.utf8)
        let encodedConfig = EncodedHTMLConfig(
            asset_base: configuration.baseDirectory.flatMap { url in
                BoundedRegularFileReader.hasLocalFileAuthority(url)
                    ? url.standardizedFileURL.path : nil
            },
            vault_root: configuration.vaultRoot.flatMap { url in
                BoundedRegularFileReader.hasLocalFileAuthority(url)
                    ? url.standardizedFileURL.path : nil
            },
            output_dir: configuration.outputDirectory.flatMap { url in
                BoundedRegularFileReader.hasLocalFileAuthority(url)
                    ? url.standardizedFileURL.path : nil
            },
            file_urls: configuration.fileURLs,
            remote_media: configuration.remoteMedia,
            theme: configuration.theme,
            paper_size: configuration.paperSize,
            margins: configuration.margins,
            dialect_policy: configuration.dialectPolicy)
        let configBytes = Array(try JSONEncoder().encode(encodedConfig))

        #if canImport(CMarkDev)
            let handle = source.withUnsafeBufferPointer { sourceBuffer in
                titleBytes.withUnsafeBufferPointer { titleBuffer in
                    configBytes.withUnsafeBufferPointer { configBuffer in
                        md_html_render_configured(
                            sourceBuffer.baseAddress, UInt(sourceBuffer.count),
                            titleBuffer.baseAddress, UInt(titleBuffer.count),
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
            guard
                let output = String(
                    bytes: UnsafeBufferPointer(start: bytes, count: Int(count)), encoding: .utf8)
            else {
                throw HTMLExporterError.invalidRendererOutput
            }
            return output
        #else
            throw HTMLExporterError.renderingFailed
        #endif
    }

    /// Renders `markdown` using `configuration` and atomically writes the
    /// standalone HTML file to `destination`.
    public static func write(
        markdown: String, title: String, configuration: HTMLExportConfiguration, to destination: URL
    ) throws {
        guard BoundedRegularFileReader.hasLocalFileAuthority(destination) else {
            throw HTMLExporterError.unsupportedLocation(destination)
        }
        var effective = configuration
        effective.outputDirectory = destination.deletingLastPathComponent()
        let output = try render(markdown: markdown, title: title, configuration: effective)
        try output.write(to: destination, atomically: true, encoding: .utf8)
    }

    /// Copies rendered standalone HTML to `pasteboard` as both HTML and plain text.
    ///
    /// The Rust render runs off the main actor; only the pasteboard write
    /// comes back to it.
    @MainActor
    public static func copyAsHTML(
        markdown: String,
        title: String,
        configuration: HTMLExportConfiguration = HTMLExportConfiguration(),
        pasteboard: NSPasteboard = .general
    ) async throws {
        let html = try await Task.detached(priority: .userInitiated) {
            try HTMLExporter.render(markdown: markdown, title: title, configuration: configuration)
        }.value
        pasteboard.clearContents()
        pasteboard.declareTypes([.html, .string], owner: nil)
        pasteboard.setString(html, forType: .html)
        pasteboard.setString(html, forType: .string)
    }

    /// Converts rendered light-mode HTML into RTF + HTML + plain text and
    /// writes all three representations to `pasteboard` for Mail, Notes, and
    /// other rich-text targets.
    ///
    /// The Rust render runs off the main actor. HTML import into
    /// `NSAttributedString` stays on it: AppKit's HTML reader drives WebKit
    /// and must not run on a background thread.
    @MainActor
    public static func copyAsRichText(
        markdown: String,
        title: String,
        configuration: HTMLExportConfiguration = HTMLExportConfiguration(theme: .light),
        pasteboard: NSPasteboard = .general
    ) async throws {
        var lightConfig = configuration
        lightConfig.theme = .light
        let richConfig = lightConfig
        let html = try await Task.detached(priority: .userInitiated) {
            try HTMLExporter.render(markdown: markdown, title: title, configuration: richConfig)
        }.value
        guard let htmlData = html.data(using: .utf8) else {
            throw HTMLExporterError.invalidRendererOutput
        }
        let attributed = try NSAttributedString(
            data: htmlData,
            options: [
                .documentType: NSAttributedString.DocumentType.html,
                .characterEncoding: String.Encoding.utf8.rawValue,
            ],
            documentAttributes: nil)
        let rtfData = try attributed.data(
            from: NSRange(location: 0, length: attributed.length),
            documentAttributes: [.documentType: NSAttributedString.DocumentType.rtf])

        pasteboard.clearContents()
        pasteboard.declareTypes([.rtf, .html, .string], owner: nil)
        pasteboard.setData(rtfData, forType: .rtf)
        pasteboard.setString(html, forType: .html)
        pasteboard.setString(attributed.string, forType: .string)
    }

    /// Renders every note in `vaultRoot` into `outputDirectory` as a linked
    /// static site — each note a page at the same relative path, links
    /// between notes pointing at each other's pages, and an `index.html`
    /// listing everything. Blocking: call it off the main actor.
    public static func exportVaultSite(
        vaultRoot: URL, to outputDirectory: URL,
        dialectPolicy: MarkdownDialectPolicy = .obsidianVault
    ) throws
        -> VaultSiteReport
    {
        guard BoundedRegularFileReader.hasLocalFileAuthority(vaultRoot),
            BoundedRegularFileReader.hasLocalFileAuthority(outputDirectory)
        else {
            throw HTMLExporterError.unsupportedLocation(outputDirectory)
        }
        let vault = Array(vaultRoot.standardizedFileURL.path.utf8)
        let output = Array(outputDirectory.standardizedFileURL.path.utf8)
        #if canImport(CMarkDev)
            let handle = vault.withUnsafeBufferPointer { vaultBuffer in
                output.withUnsafeBufferPointer { outputBuffer in
                    var options = MDSiteExportOptions(
                        extensions: dialectPolicy.cExtensions,
                        dialect_mode: dialectPolicy.cDialectMode,
                        _reserved: (0, 0, 0)
                    )
                    return withUnsafePointer(to: &options) { optionsPtr in
                        md_site_export(
                            vaultBuffer.baseAddress, UInt(vaultBuffer.count),
                            outputBuffer.baseAddress, UInt(outputBuffer.count),
                            optionsPtr)
                    }
                }
            }
            return try decodeSiteReport(from: handle)
        #else
            throw HTMLExporterError.renderingFailed
        #endif
    }

    /// Renders every note in `vaultRoot` into `outputDirectory` using
    /// `configuration` (base URL, home page strategy, asset bundling,
    /// navigation, backlinks, client-side search, and discovery files).
    public static func exportVaultSite(
        vaultRoot: URL, to outputDirectory: URL, configuration: SiteExportConfiguration
    ) throws -> VaultSiteReport {
        guard BoundedRegularFileReader.hasLocalFileAuthority(vaultRoot),
            BoundedRegularFileReader.hasLocalFileAuthority(outputDirectory)
        else {
            throw HTMLExporterError.unsupportedLocation(outputDirectory)
        }
        let vault = Array(vaultRoot.standardizedFileURL.path.utf8)
        let output = Array(outputDirectory.standardizedFileURL.path.utf8)
        let configBytes = Array(try JSONEncoder().encode(configuration))
        #if canImport(CMarkDev)
            let handle = vault.withUnsafeBufferPointer { vaultBuffer in
                output.withUnsafeBufferPointer { outputBuffer in
                    configBytes.withUnsafeBufferPointer { configBuffer in
                        md_site_export_configured(
                            vaultBuffer.baseAddress, UInt(vaultBuffer.count),
                            outputBuffer.baseAddress, UInt(outputBuffer.count),
                            configBuffer.baseAddress, UInt(configBuffer.count))
                    }
                }
            }
            return try decodeSiteReport(from: handle)
        #else
            throw HTMLExporterError.renderingFailed
        #endif
    }

    /// Renders a single in-memory preview page of the vault website for the
    /// Export Studio live preview without writing files to disk.
    public static func renderSitePreview(
        vaultRoot: URL, activeNoteURL: URL? = nil, configuration: SiteExportConfiguration
    ) throws -> String {
        guard BoundedRegularFileReader.hasLocalFileAuthority(vaultRoot) else {
            throw HTMLExporterError.unsupportedLocation(vaultRoot)
        }
        let vault = Array(vaultRoot.standardizedFileURL.path.utf8)
        let activeNote: [UInt8] =
            activeNoteURL.flatMap { url in
                BoundedRegularFileReader.hasLocalFileAuthority(url)
                    ? Array(url.standardizedFileURL.path.utf8) : nil
            } ?? []
        let configBytes = Array(try JSONEncoder().encode(configuration))
        #if canImport(CMarkDev)
            let handle = vault.withUnsafeBufferPointer { vaultBuffer in
                activeNote.withUnsafeBufferPointer { noteBuffer in
                    configBytes.withUnsafeBufferPointer { configBuffer in
                        md_site_preview_configured(
                            vaultBuffer.baseAddress, UInt(vaultBuffer.count),
                            noteBuffer.baseAddress, UInt(noteBuffer.count),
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
            guard
                let output = String(
                    bytes: UnsafeBufferPointer(start: bytes, count: Int(count)), encoding: .utf8)
            else {
                throw HTMLExporterError.invalidRendererOutput
            }
            return output
        #else
            throw HTMLExporterError.renderingFailed
        #endif
    }

    #if canImport(CMarkDev)
        private static func decodeSiteReport(from handle: OpaquePointer?) throws -> VaultSiteReport
        {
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
        }
    #endif
}
