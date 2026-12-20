//
//  MarkdownEditorView.swift
//  MarkDevKit
//
//  SwiftUI bridge for the TextKit 2 editor.
//

import AppKit
import SwiftUI

/// SwiftUI wrapper around ``MarkdownTextView``.
///
/// The editor is AppKit because TextKit 2 is; the chrome around it is
/// SwiftUI because that is where Liquid Glass lives. This is the seam.
public struct MarkdownEditorView: View {
    @Binding public var text: String
    public var mode: EditorMode
    public var theme: EditorTheme
    /// Optional persisted font scale (`0.6...3.0`) synchronized onto the editor.
    /// When `nil`, the editor preserves its own imperative `zoomFactor`.
    public var fontScale: CGFloat?
    /// Stable identity for this split's speculative render work. Omitted by
    /// standalone consumers, whose mounted text view creates its own owner.
    public var prefetchOwner: ContentPrefetcher.Owner?
    /// The folder the document was loaded from, for resolving relative image
    /// paths. An unsaved document has none, and its images cannot resolve —
    /// which is correct: there is nothing yet for `./shot.png` to be relative
    /// *to*.
    public var documentDirectory: URL?
    /// Root folder of the workspace or vault, used for bounded `.obsidian`
    /// dialect detection when ``dialectPolicy`` is `.autoDetectVault`.
    public var vaultRoot: URL?
    /// Dialect policy controlling which non-GFM Markdown extensions are active.
    public var dialectPolicy: MarkdownDialectPolicy
    /// Called after each reparse — the outline and backlinks panels observe
    /// this rather than parsing the document a second time.
    public var onParse: ((ParsedDocument) -> Void)?
    /// Called with a `[[wikilink]]` target when one is clicked.
    public var onFollowWikiLink: ((String) -> Void)?
    /// Called with a relative Markdown destination when one is clicked.
    public var onFollowDocumentLink: ((String) -> Void)?
    /// Registers the underlying AppKit view without claiming keyboard focus.
    /// The returned token names this exact mount until ``onUnmount`` retires
    /// it; a replacement view receives a different token.
    public var onMount: ((MarkdownTextView) -> EditorSurfaceMountToken?)?
    /// Called only when this exact mounted view takes the keyboard.
    public var onFocus: ((EditorSurfaceMountToken, MarkdownTextView) -> Void)?
    /// Retires the exact mount during SwiftUI dismantle. A stale callback may
    /// arrive after a replacement has mounted, so consumers compare the token.
    public var onUnmount: ((EditorSurfaceMountToken, MarkdownTextView) -> Void)?
    /// Called when the selection changes with (words, characters).
    public var onSelectionStats: ((Int, Int) -> Void)?
    /// Called when a link is hovered or unhovered.
    public var onHoveredLink: ((String?) -> Void)?
    /// Called when the editor refuses a document that cannot be loaded at all
    /// (for example, exceeding the 16 MiB size cap).
    public var onDocumentRejected: ((String) -> Void)?
    /// Called for a privacy-safe image paste/drop failure.
    public var onAssetIngestionError: ((String) -> Void)?
    /// Set to scroll the editor to an offset; applied once per request.
    public var reveal: RevealRequest?

    @State private var fallbackError: ParseError?
    @State private var showingFallbackHelp = false

    public init(
        text: Binding<String>,
        mode: EditorMode = .livePreview,
        theme: EditorTheme = .standard,
        fontScale: CGFloat? = nil,
        prefetchOwner: ContentPrefetcher.Owner? = nil,
        documentDirectory: URL? = nil,
        vaultRoot: URL? = nil,
        dialectPolicy: MarkdownDialectPolicy = .obsidianVault,
        reveal: RevealRequest? = nil,
        onParse: ((ParsedDocument) -> Void)? = nil,
        onFollowWikiLink: ((String) -> Void)? = nil,
        onFollowDocumentLink: ((String) -> Void)? = nil,
        onMount: ((MarkdownTextView) -> EditorSurfaceMountToken?)? = nil,
        onFocus: ((EditorSurfaceMountToken, MarkdownTextView) -> Void)? = nil,
        onUnmount: ((EditorSurfaceMountToken, MarkdownTextView) -> Void)? = nil,
        onSelectionStats: ((Int, Int) -> Void)? = nil,
        onHoveredLink: ((String?) -> Void)? = nil,
        onDocumentRejected: ((String) -> Void)? = nil,
        onAssetIngestionError: ((String) -> Void)? = nil
    ) {
        self._text = text
        self.mode = mode
        self.theme = theme
        self.fontScale = fontScale
        self.prefetchOwner = prefetchOwner
        self.documentDirectory = documentDirectory
        self.vaultRoot = vaultRoot
        self.dialectPolicy = dialectPolicy
        self.reveal = reveal
        self.onParse = onParse
        self.onFollowWikiLink = onFollowWikiLink
        self.onFollowDocumentLink = onFollowDocumentLink
        self.onMount = onMount
        self.onFocus = onFocus
        self.onUnmount = onUnmount
        self.onSelectionStats = onSelectionStats
        self.onDocumentRejected = onDocumentRejected
        self.onAssetIngestionError = onAssetIngestionError
        self.onHoveredLink = onHoveredLink
    }

    public var body: some View {
        VStack(spacing: 0) {
            if let fallbackError {
                PlainTextFallbackBanner(
                    error: fallbackError,
                    showingHelp: $showingFallbackHelp
                )
            }
            Representable(
                text: $text,
                mode: mode,
                theme: theme,
                fontScale: fontScale,
                prefetchOwner: prefetchOwner,
                documentDirectory: documentDirectory,
                vaultRoot: vaultRoot,
                dialectPolicy: dialectPolicy,
                reveal: reveal,
                onParse: onParse,
                onFollowWikiLink: onFollowWikiLink,
                onFollowDocumentLink: onFollowDocumentLink,
                onMount: onMount,
                onFocus: onFocus,
                onUnmount: onUnmount,
                onSelectionStats: onSelectionStats,
                onHoveredLink: onHoveredLink,
                onDocumentRejected: onDocumentRejected,
                onAssetIngestionError: onAssetIngestionError,
                onFallbackStateChanged: { error in
                    fallbackError = error
                    if error == nil {
                        showingFallbackHelp = false
                    }
                }
            )
        }
    }

    /// Slim, non-blocking top banner naming the exact parser limit that paused
    /// live preview. Automatically hidden once a subsequent edit parses cleanly.
    private struct PlainTextFallbackBanner: View {
        let error: ParseError
        @Binding var showingHelp: Bool

        var body: some View {
            HStack(spacing: GlassTheme.Spacing.snug) {
                Image(systemName: "info.circle")
                    .font(.system(size: 13, weight: .medium))
                    .foregroundStyle(Color(nsColor: .systemOrange))
                    .accessibilityHidden(true)
                Text(error.fallbackBannerMessage)
                    .font(.callout)
                    .foregroundStyle(.primary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: GlassTheme.Spacing.snug)
                Button("Learn more") {
                    showingHelp.toggle()
                }
                .buttonStyle(.plain)
                .font(.caption.weight(.medium))
                .foregroundStyle(Color(nsColor: .systemOrange))
                .popover(isPresented: $showingHelp, arrowEdge: .bottom) {
                    VStack(alignment: .leading, spacing: GlassTheme.Spacing.tight) {
                        Text("Plain-Text Fallback Mode")
                            .font(.headline)
                        Text(error.fallbackHelpText)
                            .font(.callout)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)
                    }
                    .padding(GlassTheme.Spacing.regular)
                    .frame(width: 320)
                }
            }
            .padding(.horizontal, GlassTheme.Spacing.regular)
            .padding(.vertical, 6)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(Color(nsColor: .systemOrange).opacity(0.14))
            .overlay(alignment: .bottom) {
                Rectangle()
                    .fill(Color(nsColor: .systemOrange).opacity(0.32))
                    .frame(height: 1)
            }
            .accessibilityElement(children: .contain)
        }
    }

    private struct Representable: NSViewRepresentable {
        @Binding var text: String
        var mode: EditorMode
        var theme: EditorTheme
        var fontScale: CGFloat?
        var prefetchOwner: ContentPrefetcher.Owner?
        var documentDirectory: URL?
        var vaultRoot: URL?
        var dialectPolicy: MarkdownDialectPolicy
        var reveal: RevealRequest?
        var onParse: ((ParsedDocument) -> Void)?
        var onFollowWikiLink: ((String) -> Void)?
        var onFollowDocumentLink: ((String) -> Void)?
        var onMount: ((MarkdownTextView) -> EditorSurfaceMountToken?)?
        var onFocus: ((EditorSurfaceMountToken, MarkdownTextView) -> Void)?
        var onUnmount: ((EditorSurfaceMountToken, MarkdownTextView) -> Void)?
        var onSelectionStats: ((Int, Int) -> Void)?
        var onHoveredLink: ((String?) -> Void)?
        var onDocumentRejected: ((String) -> Void)?
        var onAssetIngestionError: ((String) -> Void)?
        var onFallbackStateChanged: ((ParseError?) -> Void)?

        func makeNSView(context: Context) -> NSScrollView {
            let textView = MarkdownTextView.make(theme: theme)
            if let fontScale {
                textView.zoomFactor = CGFloat(EditorPreferences.clampedFontScale(Double(fontScale)))
            }
            #if !MARKDEV_QUICKLOOK
            if let prefetchOwner {
                textView.setContentPrefetchOwner(prefetchOwner)
            }
            #endif
            // Assigning `mode` also sets editability, so this must come before
            // any content is loaded.
            textView.mode = mode
            // Before `setMarkdown`, so the first layout pass can already resolve
            // embedded images and dialect rules instead of reparsing afterwards.
            textView.vaultRoot = vaultRoot
            textView.dialectPolicy = dialectPolicy
            textView.documentDirectory = documentDirectory
            textView.delegate = context.coordinator
            // Deferred: the first parse happens inside `setMarkdown` below, which
            // runs during SwiftUI's view-update pass. Touching @State there is
            // dropped, so observers would miss the initial document and show
            // stale counts until the first keystroke.
            textView.onParse = { document in
                Task { @MainActor in context.coordinator.onParse?(document) }
            }
            textView.onFallbackStateChanged = { [weak coordinator = context.coordinator] error in
                Task { @MainActor in coordinator?.onFallbackStateChanged?(error) }
            }
            textView.onFollowWikiLink = { [weak coordinator = context.coordinator] target in
                coordinator?.onFollowWikiLink?(target)
            }
            textView.onFollowDocumentLink = { [weak coordinator = context.coordinator] destination in
                coordinator?.onFollowDocumentLink?(destination)
            }
            textView.onSelectionStatsChanged = { [weak coordinator = context.coordinator] words, chars in
                coordinator?.onSelectionStats?(words, chars)
            }
            textView.onHoveredLinkChanged = { [weak coordinator = context.coordinator] link in
                coordinator?.onHoveredLink?(link)
            }
            textView.onAssetIngestionError = { [weak coordinator = context.coordinator] message in
                coordinator?.onAssetIngestionError?(message)
            }
            textView.onFocus = { [weak coordinator = context.coordinator, weak textView] in
                guard let textView else { return }
                coordinator?.focus(textView)
            }
            textView.setMarkdown(text)

            let scrollView = ScrollingTextView.scrollView(hosting: textView)

            context.coordinator.textView = textView
            // Registration mutates a plain weak registry, not SwiftUI view state,
            // so it is deliberately synchronous. The old deferred callback could
            // outlive dismantle and install a dead editor after its successor.
            context.coordinator.mount(textView)
            return scrollView
        }

        func updateNSView(_ scrollView: NSScrollView, context: Context) {
            guard let textView = scrollView.documentView as? MarkdownTextView else { return }

            context.coordinator.onParse = onParse
            context.coordinator.onFollowWikiLink = onFollowWikiLink
            context.coordinator.onFollowDocumentLink = onFollowDocumentLink
            context.coordinator.onMount = onMount
            context.coordinator.onFocus = onFocus
            context.coordinator.onUnmount = onUnmount
            context.coordinator.onSelectionStats = onSelectionStats
            context.coordinator.onHoveredLink = onHoveredLink
            context.coordinator.onDocumentRejected = onDocumentRejected
            context.coordinator.onAssetIngestionError = onAssetIngestionError
            context.coordinator.onFallbackStateChanged = onFallbackStateChanged
            context.coordinator.mount(textView)
            #if !MARKDEV_QUICKLOOK
            if let prefetchOwner {
                textView.setContentPrefetchOwner(prefetchOwner)
            }
            #endif
            if textView.mode != mode { textView.mode = mode }
            let baseChanged = !textView.baseTheme.matchesBaseTypography(of: theme)
            let targetScale = fontScale.map { CGFloat(EditorPreferences.clampedFontScale(Double($0))) }
            let scaleChanged = targetScale.map { abs(textView.zoomFactor - $0) > 0.0001 } ?? false
            if baseChanged && scaleChanged, let targetScale {
                textView.setBaseTheme(theme, zoomFactor: targetScale)
            } else if baseChanged {
                textView.setBaseTheme(theme)
            } else if scaleChanged, let targetScale {
                textView.zoomFactor = targetScale
            }
            // Assigning re-renders only on a genuine change; the property guards
            // itself, so a document switching folders repaints its images and one
            // that did not costs nothing.
            textView.vaultRoot = vaultRoot
            textView.dialectPolicy = dialectPolicy
            textView.documentDirectory = documentDirectory

            // Only push text in when it genuinely differs, or every keystroke
            // would reset the document and collapse the selection.
            if context.coordinator.shouldPush(text, currentlyShowing: textView.markdown) {
                context.coordinator.push(text, into: textView)
            }

            // Applied once per request. Comparing identities rather than offsets
            // is what lets the same outline row be clicked twice in a row.
            if let reveal, context.coordinator.appliedReveal != reveal.id {
                context.coordinator.appliedReveal = reveal.id
                // After the text push above, so the offset lands in the document
                // the request was made against.
                DispatchQueue.main.async { textView.reveal(offset: reveal.offset) }
            }
        }

        func makeCoordinator() -> MarkdownEditorView.Coordinator {
            let coordinator = MarkdownEditorView.Coordinator(text: $text, onParse: onParse)
            coordinator.onFollowWikiLink = onFollowWikiLink
            coordinator.onFollowDocumentLink = onFollowDocumentLink
            coordinator.onMount = onMount
            coordinator.onFocus = onFocus
            coordinator.onUnmount = onUnmount
            coordinator.onSelectionStats = onSelectionStats
            coordinator.onHoveredLink = onHoveredLink
            coordinator.onDocumentRejected = onDocumentRejected
            coordinator.onAssetIngestionError = onAssetIngestionError
            coordinator.onFallbackStateChanged = onFallbackStateChanged
            return coordinator
        }

        static func dismantleNSView(
            _ scrollView: NSScrollView,
            coordinator: MarkdownEditorView.Coordinator
        ) {
            guard let textView = scrollView.documentView as? MarkdownTextView else { return }
            coordinator.unmount(textView)
            textView.onFallbackStateChanged = nil
            textView.onAssetIngestionError = nil
            textView.cancelAssetIngestion()
            #if !MARKDEV_QUICKLOOK
            textView.cancelContentPrefetching()
            #endif
            textView.onFocus = nil
            textView.delegate = nil
        }
    }

    @MainActor
    public final class Coordinator: NSObject, NSTextViewDelegate {
        private let text: Binding<String>
        var onParse: ((ParsedDocument) -> Void)?
        var onFollowWikiLink: ((String) -> Void)?
        var onFollowDocumentLink: ((String) -> Void)?
        var onMount: ((MarkdownTextView) -> EditorSurfaceMountToken?)?
        var onFocus: ((EditorSurfaceMountToken, MarkdownTextView) -> Void)?
        var onUnmount: ((EditorSurfaceMountToken, MarkdownTextView) -> Void)?
        var onSelectionStats: ((Int, Int) -> Void)?
        var onHoveredLink: ((String?) -> Void)?
        var onDocumentRejected: ((String) -> Void)?
        var onAssetIngestionError: ((String) -> Void)?
        var onFallbackStateChanged: ((ParseError?) -> Void)?
        /// The exact text the editor last refused.
        ///
        /// `updateNSView` pushes text in whenever it differs from the view's,
        /// and a refused document never becomes the view's — so the condition
        /// stays true and SwiftUI re-attempts the same rejected parse on every
        /// update pass, for the life of the window. Holding the string costs
        /// nothing (Swift strings are copy-on-write, so this is a retain) and
        /// turns an unbounded retry into one attempt per distinct document.
        var refusedText: String?
        var appliedReveal: UUID?
        weak var textView: MarkdownTextView?
        private var mountToken: EditorSurfaceMountToken?

        init(text: Binding<String>, onParse: ((ParsedDocument) -> Void)?) {
            self.text = text
            self.onParse = onParse
        }

        func mount(_ textView: MarkdownTextView) {
            guard mountToken == nil, self.textView === textView else { return }
            mountToken = onMount?(textView)
        }

        func focus(_ textView: MarkdownTextView) {
            guard self.textView === textView, let mountToken else { return }
            onFocus?(mountToken, textView)
        }

        func unmount(_ textView: MarkdownTextView) {
            guard self.textView === textView, let mountToken else { return }
            self.mountToken = nil
            onUnmount?(mountToken, textView)
            self.textView = nil
        }

        /// Whether `text` should be handed to the view.
        ///
        /// Pure, and separate from `updateNSView`, because that method takes a
        /// SwiftUI `Context` no test can construct — leaving the rule that
        /// bounds the retry loop the one part of this file nothing could
        /// assert. The rule: push when the view does not already hold the
        /// text, unless that exact text is the one it just refused.
        func shouldPush(_ text: String, currentlyShowing current: String) -> Bool {
            text != current && refusedText != text
        }

        /// Records the outcome of a push so the next update can act on it.
        /// Hands `text` to the editor, keeping the caret where it can, and
        /// reports a refusal with the reason the editor gave for it.
        ///
        /// Reported once per distinct document, not once per update pass: the
        /// alert is modal, and a window that re-raises it every time SwiftUI
        /// recomputes cannot be dismissed. `shouldPush` is what stops the
        /// repeat; this is only ever called past it.
        @MainActor
        func push(_ text: String, into textView: MarkdownTextView) {
            let selection = textView.selectedRange()
            let accepted = textView.setMarkdown(text)
            recordPush(of: text, accepted: accepted)
            if accepted {
                let length = (textView.markdown as NSString).length
                textView.setSelectedRange(
                    NSRange(location: min(selection.location, length), length: 0))
            } else {
                onDocumentRejected?(
                    (textView.lastRefusal ?? .invalidInput).documentRefusalMessage)
            }
        }

        func recordPush(of text: String, accepted: Bool) {
            refusedText = accepted ? nil : text
        }

        public func textDidChange(_ notification: Notification) {
            guard let textView = notification.object as? MarkdownTextView else { return }
            text.wrappedValue = textView.markdown
        }
    }
}
