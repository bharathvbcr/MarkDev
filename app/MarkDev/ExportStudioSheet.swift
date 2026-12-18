//
//  ExportStudioSheet.swift
//  MarkDev
//
//  Unified Export and Publishing Studio sheet with live WKWebView preview,
//  light-mode paginated WebKit printing/PDF export, Rich Text/HTML copy,
//  native Share Sheet, and configurable Vault Website publishing.
//

import AppKit
import MarkDevKit
import SwiftUI
import UniformTypeIdentifiers
import WebKit

enum ExportStudioTab: String, CaseIterable, Identifiable, Sendable {
    case pdfAndPrint
    case standaloneHTML
    case vaultWebsite

    var id: String { rawValue }

    var title: String {
        switch self {
        case .pdfAndPrint: "PDF & Print"
        case .standaloneHTML: "Standalone HTML"
        case .vaultWebsite: "Vault Website"
        }
    }
}

struct ExportStudioContext: Identifiable, Sendable {
    let id = UUID()
    let initialTab: ExportStudioTab
    let markdown: String?
    let documentTitle: String
    let documentURL: URL?
    let baseDirectory: URL?
    let vaultRoot: URL?
}

struct ExportStudioSheet: View {
    let context: ExportStudioContext
    let hostWindow: NSWindow?
    let onDismiss: () -> Void
    let onError: (String) -> Void
    let onNotice: (String) -> Void
    /// Presents a save or open panel as a sheet under the workspace's
    /// native-panel lease and answers the chosen URL, or nil when the reader
    /// cancelled or the panel could not be presented. Never a nested modal
    /// run loop.
    let choosePanelURL: @MainActor (NSSavePanel) async -> URL?

    @State private var selectedTab: ExportStudioTab
    @State private var paperSize: ExportPaperSize = .letter
    @State private var margins: ExportMarginPreset = .default
    @State private var pdfTheme: ExportTheme = .light
    @State private var htmlTheme: ExportTheme = .auto
    @State private var remoteMedia: Bool = false

    @State private var siteConfig = SiteExportConfiguration()
    @State private var previewHTML: String = ""
    @State private var isRenderingPreview: Bool = false
    @State private var isExporting: Bool = false
    @State private var statusBanner: String?

    init(
        context: ExportStudioContext,
        hostWindow: NSWindow?,
        onDismiss: @escaping () -> Void,
        onError: @escaping (String) -> Void,
        onNotice: @escaping (String) -> Void = { _ in },
        choosePanelURL: @escaping @MainActor (NSSavePanel) async -> URL?
    ) {
        self.context = context
        self.hostWindow = hostWindow
        self.onDismiss = onDismiss
        self.onError = onError
        self.onNotice = onNotice
        self.choosePanelURL = choosePanelURL
        _selectedTab = State(initialValue: context.initialTab)
    }

    private var hasDocument: Bool { context.markdown != nil }
    private var hasVault: Bool { context.vaultRoot != nil }

    private var previewFilename: String {
        switch selectedTab {
        case .pdfAndPrint:
            "\(context.documentTitle).pdf"
        case .standaloneHTML:
            "\(context.documentTitle).html"
        case .vaultWebsite:
            if siteConfig.homePage == .preserveIndex {
                context.documentURL?.deletingPathExtension().lastPathComponent
                    .appending(".html") ?? "index.html"
            } else {
                "index.html"
            }
        }
    }

    private var effectivePreviewAppearance: ExportTheme {
        switch selectedTab {
        case .pdfAndPrint: pdfTheme
        case .standaloneHTML: htmlTheme
        case .vaultWebsite: siteConfig.theme
        }
    }

    private var previewTrigger: String {
        "\(selectedTab.rawValue)|\(paperSize.rawValue)|\(margins.rawValue)|\(pdfTheme.rawValue)|\(htmlTheme.rawValue)|\(remoteMedia)|\(siteConfig)"
    }

    var body: some View {
        VStack(spacing: 0) {
            sheetHeader
            Divider()
            HStack(spacing: 0) {
                configurationColumn
                Divider()
                livePreviewColumn
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            Divider()
            sheetFooter
        }
        .frame(minWidth: 920, idealWidth: 980, minHeight: 600, idealHeight: 640)
        .background(Color(nsColor: .windowBackgroundColor))
        .task(id: previewTrigger) {
            await refreshPreview()
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("export-studio.sheet")
    }

    // MARK: - Header

    private var sheetHeader: some View {
        HStack {
            Text("Export and Publish")
                .font(.title3.weight(.semibold))
                .accessibilityAddTraits(.isHeader)

            Spacer()

            Picker("Export Format", selection: $selectedTab) {
                ForEach(ExportStudioTab.allCases) { tab in
                    Text(tab.title).tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 340)
            .accessibilityIdentifier("export-studio.format-picker")

            Spacer()

            // Balanced trailing spacer so the segmented control sits centered.
            Color.clear.frame(width: 140, height: 1)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 14)
    }

    // MARK: - Left Configuration Column

    private var configurationColumn: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 16) {
                switch selectedTab {
                case .pdfAndPrint:
                    pdfConfigurationControls
                case .standaloneHTML:
                    htmlConfigurationControls
                case .vaultWebsite:
                    websiteConfigurationControls
                }

                if let statusBanner {
                    Text(statusBanner)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .padding(.top, 4)
                }
            }
            .padding(20)
        }
        .frame(width: 320)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.45))
    }

    private var pdfConfigurationControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !hasDocument {
                Text("Open a note to preview and export as PDF or print.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Text("Paper Size")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Picker("Paper Size", selection: $paperSize) {
                    ForEach(ExportPaperSize.allCases) { size in
                        Text(size.displayName).tag(size)
                    }
                }
                .labelsHidden()
                .frame(width: 165)
            }

            HStack {
                Text("Margins")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Picker("Margins", selection: $margins) {
                    ForEach(ExportMarginPreset.allCases) { preset in
                        Text(preset.displayName).tag(preset)
                    }
                }
                .labelsHidden()
                .frame(width: 165)
            }

            HStack {
                Text("Preview Theme")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Picker("Theme", selection: $pdfTheme) {
                    ForEach(ExportTheme.allCases) { theme in
                        Text(theme.displayName).tag(theme)
                    }
                }
                .labelsHidden()
                .frame(width: 165)
            }

            Divider()

            Toggle("Include remote images and media", isOn: $remoteMedia)
                .toggleStyle(.switch)
                .font(.subheadline)

            Text(
                "Printing and PDF export always use the light-mode print stylesheet so pages stay legible even when macOS runs in Dark Mode."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var htmlConfigurationControls: some View {
        VStack(alignment: .leading, spacing: 14) {
            if !hasDocument {
                Text("Open a note to preview and export as Standalone HTML.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Text("Theme")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Picker("Theme", selection: $htmlTheme) {
                    ForEach(ExportTheme.allCases) { theme in
                        Text(theme.displayName).tag(theme)
                    }
                }
                .labelsHidden()
                .frame(width: 165)
            }

            Divider()

            Toggle("Include remote images and media", isOn: $remoteMedia)
                .toggleStyle(.switch)
                .font(.subheadline)

            Text(
                "Single-file HTML exports remain strictly script-free, embed local images inline, and send remote image requests with no referrer when enabled."
            )
            .font(.caption)
            .foregroundStyle(.secondary)
            .fixedSize(horizontal: false, vertical: true)
        }
    }

    private var websiteConfigurationControls: some View {
        let navAndBacklinks = Binding<Bool>(
            get: { siteConfig.navigation && siteConfig.backlinks },
            set: { enabled in
                siteConfig.navigation = enabled
                siteConfig.backlinks = enabled
            }
        )

        return VStack(alignment: .leading, spacing: 14) {
            if !hasVault {
                Text("Open a vault folder to configure and publish a static website.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
            }

            HStack {
                Text("Home Page")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Picker("Home Page", selection: $siteConfig.homePage) {
                    ForEach(SiteHomePageMode.allCases) { mode in
                        Text(mode.displayName).tag(mode)
                    }
                }
                .labelsHidden()
                .frame(width: 175)
            }

            VStack(alignment: .leading, spacing: 5) {
                Text("Base URL")
                    .font(.subheadline.weight(.medium))
                TextField("https://docs.example.com", text: $siteConfig.baseURL)
                    .textFieldStyle(.roundedBorder)
                    .font(.subheadline)
            }

            HStack {
                Text("Theme")
                    .font(.subheadline.weight(.medium))
                Spacer()
                Picker("Theme", selection: $siteConfig.theme) {
                    ForEach(ExportTheme.allCases) { theme in
                        Text(theme.displayName).tag(theme)
                    }
                }
                .labelsHidden()
                .frame(width: 175)
            }

            Divider()

            VStack(alignment: .leading, spacing: 10) {
                Toggle("Include remote images and media", isOn: $siteConfig.remoteMedia)
                Toggle("Copy linked PDFs and media", isOn: $siteConfig.copyAssets)
                Toggle("Include folder navigation & backlinks", isOn: navAndBacklinks)
                Toggle("Enable client-side search", isOn: $siteConfig.search)
            }
            .toggleStyle(.switch)
            .font(.subheadline)

            Divider()

            VStack(alignment: .leading, spacing: 8) {
                Text("DISCOVERY FILES")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                LazyVGrid(
                    columns: [GridItem(.flexible()), GridItem(.flexible())],
                    alignment: .leading,
                    spacing: 8
                ) {
                    Toggle("sitemap.xml", isOn: $siteConfig.sitemap)
                    Toggle("robots.txt", isOn: $siteConfig.robots)
                    Toggle("llms.txt", isOn: $siteConfig.llmsTxt)
                    Toggle("rss.xml", isOn: $siteConfig.rss)
                }
                .toggleStyle(.checkbox)
                .font(.system(.caption, design: .monospaced))
            }
        }
    }

    // MARK: - Right Live Preview Column

    private var livePreviewColumn: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Text("LIVE PREVIEW")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
                if isRenderingPreview {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.75)
                }
                Spacer()
                Text(previewFilename)
                    .font(.system(.caption, design: .monospaced))
                    .foregroundStyle(.secondary)
            }

            ExportPreviewWebView(
                html: previewHTML,
                baseURL: context.baseDirectory ?? context.vaultRoot,
                theme: effectivePreviewAppearance
            )
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay(
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color(nsColor: .separatorColor), lineWidth: 1)
            )
        }
        .padding(18)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    // MARK: - Footer Bar

    private var sheetFooter: some View {
        HStack(spacing: 10) {
            Button("Copy as Rich Text") {
                Task { await copyAsRichText() }
            }
            .disabled(!hasDocument || isExporting)

            Button("Copy as HTML") {
                Task { await copyAsHTML() }
            }
            .disabled(!hasDocument || isExporting)

            SharePickerButton(
                title: "Share…",
                isDisabled: !hasDocument || isExporting,
                makeItems: { makeShareItems() }
            )

            Spacer()

            Button("Cancel", role: .cancel) {
                onDismiss()
            }
            .keyboardShortcut(.cancelAction)

            switch selectedTab {
            case .pdfAndPrint:
                Button("Print…") {
                    Task { await runPrint() }
                }
                .disabled(!hasDocument || isExporting)

                Button("Export PDF…") {
                    Task { await runExportPDF() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!hasDocument || isExporting)

            case .standaloneHTML:
                Button("Export HTML…") {
                    Task { await runExportHTML() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!hasDocument || isExporting)

            case .vaultWebsite:
                Button("Export Website…") {
                    Task { await runExportWebsite() }
                }
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!hasVault || isExporting)
            }
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 13)
    }

    // MARK: - Live Preview Rendering

    private func refreshPreview() async {
        isRenderingPreview = true
        defer { isRenderingPreview = false }
        try? await Task.sleep(for: .milliseconds(80))
        guard !Task.isCancelled else { return }

        let tab = selectedTab
        let markdown = context.markdown
        let title = context.documentTitle
        let baseDir = context.baseDirectory
        let vaultRoot = context.vaultRoot
        let docURL = context.documentURL
        let paper = paperSize
        let margin = margins
        let pTheme = pdfTheme
        let hTheme = htmlTheme
        let allowRemote = remoteMedia
        let sConfig = siteConfig

        let rendered: String = await Task.detached(priority: .userInitiated) {
            switch tab {
            case .pdfAndPrint:
                guard let markdown else {
                    return emptyPreviewHTML("Open a document to preview PDF and Print output.")
                }
                let config = HTMLExportConfiguration(
                    baseDirectory: baseDir,
                    vaultRoot: vaultRoot,
                    fileURLs: true,
                    remoteMedia: allowRemote,
                    theme: pTheme,
                    paperSize: paper,
                    margins: margin)
                return (try? HTMLExporter.render(
                    markdown: markdown, title: title, configuration: config))
                    ?? emptyPreviewHTML("Could not render PDF preview.")

            case .standaloneHTML:
                guard let markdown else {
                    return emptyPreviewHTML("Open a document to preview Standalone HTML.")
                }
                let config = HTMLExportConfiguration(
                    baseDirectory: baseDir,
                    vaultRoot: vaultRoot,
                    fileURLs: true,
                    remoteMedia: allowRemote,
                    theme: hTheme)
                return (try? HTMLExporter.render(
                    markdown: markdown, title: title, configuration: config))
                    ?? emptyPreviewHTML("Could not render HTML preview.")

            case .vaultWebsite:
                guard let vaultRoot else {
                    return emptyPreviewHTML("Open a vault folder to preview your static website.")
                }
                return (try? HTMLExporter.renderSitePreview(
                    vaultRoot: vaultRoot,
                    activeNoteURL: docURL,
                    configuration: sConfig))
                    ?? emptyPreviewHTML("Could not render vault website preview.")
            }
        }.value

        guard !Task.isCancelled else { return }
        previewHTML = rendered
    }

    // MARK: - Actions

    private func currentHTMLConfiguration(forceLight: Bool = false) -> HTMLExportConfiguration {
        HTMLExportConfiguration(
            baseDirectory: context.baseDirectory,
            vaultRoot: context.vaultRoot,
            remoteMedia: selectedTab == .vaultWebsite ? siteConfig.remoteMedia : remoteMedia,
            theme: forceLight ? .light : (selectedTab == .pdfAndPrint ? pdfTheme : htmlTheme),
            paperSize: selectedTab == .pdfAndPrint ? paperSize : nil,
            margins: selectedTab == .pdfAndPrint ? margins : nil)
    }

    private func copyAsRichText() async {
        guard let markdown = context.markdown else { return }
        do {
            try await HTMLExporter.copyAsRichText(
                markdown: markdown,
                title: context.documentTitle,
                configuration: currentHTMLConfiguration(forceLight: true))
            statusBanner = "Copied formatted Rich Text to clipboard."
        } catch {
            onError(error.localizedDescription)
        }
    }

    private func copyAsHTML() async {
        guard let markdown = context.markdown else { return }
        do {
            try await HTMLExporter.copyAsHTML(
                markdown: markdown,
                title: context.documentTitle,
                configuration: currentHTMLConfiguration())
            statusBanner = "Copied standalone HTML to clipboard."
        } catch {
            onError(error.localizedDescription)
        }
    }

    private func makeShareItems() -> [Any] {
        guard let markdown = context.markdown else { return [] }
        return WebKitDocumentPrinter.makeShareItems(
            markdown: markdown,
            title: context.documentTitle,
            configuration: currentHTMLConfiguration(forceLight: true))
    }

    private func runPrint() async {
        guard let markdown = context.markdown else { return }
        isExporting = true
        defer { isExporting = false }
        let config = HTMLExportConfiguration(
            baseDirectory: context.baseDirectory,
            vaultRoot: context.vaultRoot,
            fileURLs: true,
            remoteMedia: remoteMedia,
            theme: .light,
            paperSize: paperSize,
            margins: margins)
        do {
            let html = try await Task.detached(priority: .userInitiated) {
                try HTMLExporter.render(
                    markdown: markdown, title: context.documentTitle, configuration: config)
            }.value
            try await WebKitDocumentPrinter.shared.print(
                html: html,
                baseURL: context.baseDirectory ?? context.vaultRoot,
                paperSize: paperSize,
                margins: margins,
                window: hostWindow ?? NSApp.keyWindow)
        } catch {
            onError(error.localizedDescription)
        }
    }

    private func runExportPDF() async {
        guard let markdown = context.markdown else { return }
        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [.pdf]
        savePanel.nameFieldStringValue = "\(context.documentTitle).pdf"
        guard let destination = await choosePanelURL(savePanel) else { return }

        isExporting = true
        defer { isExporting = false }
        let config = HTMLExportConfiguration(
            baseDirectory: context.baseDirectory,
            vaultRoot: context.vaultRoot,
            fileURLs: true,
            remoteMedia: remoteMedia,
            theme: .light,
            paperSize: paperSize,
            margins: margins)
        do {
            let html = try await Task.detached(priority: .userInitiated) {
                try HTMLExporter.render(
                    markdown: markdown, title: context.documentTitle, configuration: config)
            }.value
            try await WebKitDocumentPrinter.shared.exportPDF(
                html: html,
                baseURL: context.baseDirectory ?? context.vaultRoot,
                paperSize: paperSize,
                margins: margins,
                to: destination)
            onNotice("Exported PDF to \(destination.lastPathComponent).")
            onDismiss()
        } catch {
            onError(error.localizedDescription)
        }
    }

    private func runExportHTML() async {
        guard let markdown = context.markdown else { return }
        let savePanel = NSSavePanel()
        savePanel.allowedContentTypes = [.html]
        savePanel.nameFieldStringValue = "\(context.documentTitle).html"
        guard let destination = await choosePanelURL(savePanel) else { return }

        isExporting = true
        defer { isExporting = false }
        let config = HTMLExportConfiguration(
            baseDirectory: context.baseDirectory,
            vaultRoot: context.vaultRoot,
            remoteMedia: remoteMedia,
            theme: htmlTheme)
        do {
            try await Task.detached(priority: .userInitiated) {
                try HTMLExporter.write(
                    markdown: markdown,
                    title: context.documentTitle,
                    configuration: config,
                    to: destination)
            }.value
            onNotice("Exported HTML to \(destination.lastPathComponent).")
            onDismiss()
        } catch {
            onError(error.localizedDescription)
        }
    }

    private func runExportWebsite() async {
        guard let vaultRoot = context.vaultRoot else { return }
        let panel = NSOpenPanel()
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.canCreateDirectories = true
        panel.allowsMultipleSelection = false
        panel.prompt = "Export Website"
        panel.message = "Choose a folder for the static website."
        guard let output = await choosePanelURL(panel) else { return }

        isExporting = true
        defer { isExporting = false }
        let config = siteConfig
        do {
            let report = try await Task.detached(priority: .userInitiated) {
                try HTMLExporter.exportVaultSite(
                    vaultRoot: vaultRoot, to: output, configuration: config)
            }.value
            if !report.skipped.isEmpty || report.truncated {
                onError(
                    "Exported \(report.pages) notes. "
                        + (report.truncated
                            ? "The vault had more notes than one export includes. " : "")
                        + (report.skipped.isEmpty
                            ? "" : "\(report.skipped.count) could not be exported."))
            }
            NSWorkspace.shared.open(report.indexURL)
            onDismiss()
        } catch {
            onError(error.localizedDescription)
        }
    }
}

private func emptyPreviewHTML(_ message: String) -> String {
    """
    <!doctype html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="color-scheme" content="light dark">
    <style>
      :root { color-scheme: light dark; }
      body { font: 15px/1.6 -apple-system, BlinkMacSystemFont, sans-serif; color: #4b5563; display: flex; align-items: center; justify-content: center; min-height: 85vh; margin: 0; padding: 24px; text-align: center; }
      @media (prefers-color-scheme: dark) {
        body { color: #b0b8c1; }
      }
      @media (prefers-contrast: more) {
        body { color: #1f2328; }
      }
      @media (prefers-color-scheme: dark) and (prefers-contrast: more) {
        body { color: #f0f6fc; }
      }
    </style>
    </head>
    <body><p>\(message)</p></body>
    </html>
    """
}

// MARK: - Live WKWebView Preview

private struct ExportPreviewWebView: NSViewRepresentable {
    let html: String
    let baseURL: URL?
    let theme: ExportTheme

    @MainActor
    final class Coordinator: NSObject, WKNavigationDelegate {
        var lastLoadedHTML: String = ""

        func webView(
            _ webView: WKWebView,
            decidePolicyFor navigationAction: WKNavigationAction,
            decisionHandler: @escaping @MainActor @Sendable (WKNavigationActionPolicy) -> Void
        ) {
            if navigationAction.navigationType == .other {
                decisionHandler(.allow)
            } else {
                decisionHandler(.cancel)
            }
        }
    }

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> WKWebView {
        let webView = WKWebView(frame: .zero, configuration: ExportWebViewConfiguration.make())
        webView.navigationDelegate = context.coordinator
        webView.setValue(false, forKey: "drawsBackground")
        applyAppearance(to: webView)
        return webView
    }

    func updateNSView(_ webView: WKWebView, context: Context) {
        applyAppearance(to: webView)
        if context.coordinator.lastLoadedHTML != html {
            context.coordinator.lastLoadedHTML = html
            webView.loadHTMLString(html, baseURL: baseURL)
        }
    }

    private func applyAppearance(to webView: WKWebView) {
        switch theme {
        case .light:
            webView.appearance = NSAppearance(named: .aqua)
        case .dark:
            webView.appearance = NSAppearance(named: .darkAqua)
        case .auto:
            webView.appearance = nil
        }
    }
}

// MARK: - Native NSSharingServicePicker Anchor Button

private struct SharePickerButton: NSViewRepresentable {
    let title: String
    let isDisabled: Bool
    let makeItems: @MainActor () -> [Any]

    @MainActor
    final class Coordinator: NSObject {
        var makeItems: @MainActor () -> [Any]

        init(makeItems: @escaping @MainActor () -> [Any]) {
            self.makeItems = makeItems
        }

        @objc func showSharePicker(_ sender: NSButton) {
            let items = makeItems()
            guard !items.isEmpty else { return }
            let picker = NSSharingServicePicker(items: items)
            picker.show(relativeTo: sender.bounds, of: sender, preferredEdge: .minY)
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(makeItems: makeItems)
    }

    func makeNSView(context: Context) -> NSButton {
        let button = NSButton(
            title: title,
            target: context.coordinator,
            action: #selector(Coordinator.showSharePicker(_:)))
        button.bezelStyle = .rounded
        button.isEnabled = !isDisabled
        return button
    }

    func updateNSView(_ nsView: NSButton, context: Context) {
        context.coordinator.makeItems = makeItems
        nsView.title = title
        nsView.isEnabled = !isDisabled
    }
}
