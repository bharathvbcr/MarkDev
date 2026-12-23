//
//  LinkClickTests.swift
//  MarkDevTests
//

import XCTest

@testable import MarkDevKit

@MainActor
final class LinkClickTests: XCTestCase {
    func testSchemeLessRelativePathIsADocumentLink() {
        let url = URL(string: "./CODE_OF_CONDUCT.md".addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed)!)!
        XCTAssertEqual(
            LinkClick.classify(url),
            .document("./CODE_OF_CONDUCT.md"))
    }

    func testFragmentOnlyIsAHeadingJump() {
        XCTAssertEqual(
            LinkClick.classify(URL(string: "#Parsing")!),
            .heading("Parsing"))
    }

    func testHTTPSIsExternal() {
        XCTAssertEqual(
            LinkClick.classify(URL(string: "https://example.com/note")!),
            .external)
    }

    func testProtocolRelativeIsExternal() {
        XCTAssertEqual(
            LinkClick.classify(URL(string: "//example.com/x")!),
            .external)
    }

    func testFileURLIsADocumentLink() {
        let url = URL(fileURLWithPath: "/tmp/vault/Note.md")
        guard case .document(let destination) = LinkClick.classify(url) else {
            return XCTFail("expected document")
        }
        XCTAssertTrue(destination.hasSuffix("/tmp/vault/Note.md") || destination == "/tmp/vault/Note.md")
    }

    func testPercentEncodedHashSurvivesAsDocumentDestination() {
        // The styler encodes `#` with urlPathAllowed, so the click sees `%23`.
        let encoded = "Guide.md%23Heading"
        let url = URL(string: encoded)!
        XCTAssertEqual(
            LinkClick.classify(url),
            .document("Guide.md#Heading"))
    }

    func testWikiAndFootnoteSchemes() {
        let wiki = URL(string: "\(MarkdownStyler.wikiLinkScheme)://Note")!
        XCTAssertEqual(LinkClick.classify(wiki), .wiki("Note"))

        let footnote = URL(string: "\(MarkdownStyler.footnoteScheme)://ref")!
        XCTAssertEqual(LinkClick.classify(footnote), .footnote("ref"))
    }

    func testClickedRelativeLinkInvokesDocumentHandler() {
        let view = MarkdownTextView.make(theme: .standard)
        var received: String?
        view.onFollowDocumentLink = { received = $0 }

        let encoded = "./CODE_OF_CONDUCT.md".addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed)!
        view.clicked(onLink: URL(string: encoded)!, at: 0)

        XCTAssertEqual(received, "./CODE_OF_CONDUCT.md")
    }

    func testClickedHTTPSDoesNotInvokeDocumentHandler() {
        let view = MarkdownTextView.make(theme: .standard)
        var documentCalls = 0
        view.onFollowDocumentLink = { _ in documentCalls += 1 }

        view.clicked(onLink: URL(string: "https://example.com")!, at: 0)

        XCTAssertEqual(documentCalls, 0)
    }

    func testNilDocumentHandlerStillSwallowsRelativeClicks() {
        // Peek / Quick Look leave the handler nil; returning is what prevents -50.
        let view = MarkdownTextView.make(theme: .standard)
        view.onFollowDocumentLink = nil
        let encoded = "./LICENSE".addingPercentEncoding(
            withAllowedCharacters: .urlPathAllowed)!
        view.clicked(onLink: URL(string: encoded)!, at: 0)
        // No assertion beyond "did not crash / throw" — the return is the contract.
    }

    func testDocumentLinkOpenKindClassifiesNoteDirectoryAndOtherFile() throws {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("markdev-link-kind-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let note = root.appendingPathComponent("Note.md")
        let license = root.appendingPathComponent("LICENSE")
        let folder = root.appendingPathComponent("docs", isDirectory: true)
        try "# Note\n".write(to: note, atomically: true, encoding: .utf8)
        try "MIT\n".write(to: license, atomically: true, encoding: .utf8)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)

        XCTAssertEqual(
            DocumentLinkOpenKind.classify(
                isDirectory: false, isRegularFile: true, isMarkdown: FileTree.isMarkdown(note)),
            .markdownNote)
        XCTAssertEqual(
            DocumentLinkOpenKind.classify(
                isDirectory: false, isRegularFile: true, isMarkdown: FileTree.isMarkdown(license)),
            .otherFile)
        XCTAssertEqual(
            DocumentLinkOpenKind.classify(
                isDirectory: true, isRegularFile: false, isMarkdown: false),
            .directory)
        XCTAssertEqual(
            DocumentLinkOpenKind.classify(
                isDirectory: false, isRegularFile: false, isMarkdown: false),
            .missing)
    }

    func testUnapprovedSchemesAreBlockedByRustURLPolicy() {
        for raw in [
            "javascript:alert(1)",
            "vbscript:msgbox(1)",
            "data:text/html,<script>alert(1)</script>",
            "ssh://evil.example/host",
            "smb://evil.example/share",
            "foo:bar",
            "file://evil.example/share/note.md",
            #"file:\\evil.example\share\note.md"#,
            #"file:/\evil.example/share/note.md"#,
            #"file:\/evil.example/share/note.md"#,
            #"\\evil.com/x"#,
            #"/\evil.com/x"#,
            #"\/evil.com/x"#,
            " \t/\\\nevil.com/x",
            "file://evil.example\\share\\note.md",
            "file:\\\\evil.example\\share\\note.md",
            "\\\\evil.com/x",
            "/\\evil.com/x",
            "\\/evil.com/x",
        ] {
            if let url = URL(string: raw) {
                XCTAssertEqual(LinkClick.classify(url), .blocked, "expected blocked for \(raw)")
            }
            XCTAssertEqual(LinkClick.classify(link: raw), .blocked, "expected blocked link for \(raw)")
            XCTAssertEqual(URLPolicy.classify(raw), .disallowed, "expected disallowed for \(raw)")
            XCTAssertFalse(
                URLPolicy.isAllowedAnchorHref(raw),
                "expected anchor href rejected for \(raw)")
        }
    }

    func testApprovedExternalSchemesRemainExternal() {
        for raw in [
            "http://example.com",
            "https://example.com/path",
            "mailto:hello@example.com",
            "tel:+15550100",
        ] {
            let url = URL(string: raw)!
            XCTAssertEqual(LinkClick.classify(url), .external, raw)
        }
    }

    func testLinksThatAreNotURLsAreBlockedRatherThanHandedToAppKit() {
        // An empty string is the one spelling no Foundation version parses.
        XCTAssertEqual(LinkClick.classify(link: ""), .blocked)
        XCTAssertEqual(LinkClick.classify(link: 42), .blocked)
        XCTAssertEqual(LinkClick.classify(link: "javascript:alert(1)"), .blocked)
        XCTAssertEqual(LinkClick.classify(link: "https://example.com"), .external)
        XCTAssertEqual(
            LinkClick.classify(link: URL(string: "https://example.com")!), .external)
    }

    // MARK: - Links as the styler writes them

    /// The `.link` attribute the styler put on the first occurrence of `label`.
    private func styledLink(_ label: String, in view: MarkdownTextView) -> Any? {
        let range = (view.markdown as NSString).range(of: label)
        guard range.location != NSNotFound, let storage = view.textStorage else { return nil }
        return storage.attribute(.link, at: range.location, effectiveRange: nil)
    }

    func testLinksTheRustPolicyRefusesGetNoLinkAttribute() {
        // The styler sees the destination as written. Without this gate it
        // percent-encoded `\\evil.com/x` into a relative-looking URL, and the
        // click, the context menu's Open Link and Copy Link all inherited it.
        let view = MarkdownTextView.make(theme: .standard)
        view.setMarkdown(
            #"""
            [unc](\\\\evil.com/x) [slash](/\evil.com/x) [js](javascript:alert(1)) \#
            [smb](file://evil.example/share/n.md) [fileunc](file:\\\\evil.example\share\n.md)
            """#)
        for label in ["unc", "slash", "js", "smb", "fileunc"] {
            XCTAssertNil(
                styledLink(label, in: view), "\(label) must not carry a clickable link")
        }
    }

    func testEditingALinkIntoARefusedOneTakesItsLinkAttributeAway() {
        // The restyle clears attributes before tagging links, so a refused
        // destination cannot inherit the one it replaced.
        let view = MarkdownTextView.make(theme: .standard)
        view.setMarkdown("[edited](./notes.md) tail")
        XCTAssertNotNil(styledLink("edited", in: view), "the allowed link starts clickable")

        let destination = (view.markdown as NSString).range(of: "./notes.md")
        view.setSelectedRange(destination)
        view.insertText(#"\\\\evil.com/x"#, replacementRange: destination)

        XCTAssertEqual(view.markdown, #"[edited](\\\\evil.com/x) tail"#)
        XCTAssertNil(styledLink("edited", in: view), "the refused destination must not stay clickable")
    }

    func testLegitimateStyledLinksStillOpen() {
        let view = MarkdownTextView.make(theme: .standard)
        var documents: [String] = []
        view.onFollowDocumentLink = { documents.append($0) }
        view.setMarkdown(
            #"""
            [rel](./CODE_OF_CONDUCT.md) [anchored](Guide.md#Heading) \#
            [winpath](docs\notes.md) [spaced](<My Notes/Plan.md>) \#
            [web](https://example.com/a%2Fb) [mail](mailto:hello@example.com) \#
            [phone](tel:+15550100) [jump](#Parsing) and `C:\Users\me\notes.md`
            """#)

        for label in ["rel", "anchored", "winpath", "spaced", "jump"] {
            guard let link = styledLink(label, in: view) else {
                XCTFail("\(label) lost its link attribute")
                continue
            }
            let index = (view.markdown as NSString).range(of: label).location
            view.clicked(onLink: link, at: index)
        }
        XCTAssertEqual(
            documents,
            ["./CODE_OF_CONDUCT.md", "Guide.md#Heading", #"docs\notes.md"#, "My Notes/Plan.md", "#Parsing"])

        // External links are classified rather than clicked: a click would
        // hand them to the default browser.
        for label in ["web", "mail", "phone"] {
            guard let link = styledLink(label, in: view) else {
                XCTFail("\(label) lost its link attribute")
                continue
            }
            XCTAssertEqual(LinkClick.classify(link: link), .external, label)
        }

        // A Windows path in a code span is text, not a link, and stays that way.
        let code = (view.markdown as NSString).range(of: #"C:\Users"#)
        XCTAssertNil(view.textStorage?.attribute(.link, at: code.location, effectiveRange: nil))
    }

    func testEncodedURLsAreBlockedWhenTheTextTheyCameFromIsRefused() {
        // What the styler and Foundation hand the click for written text the
        // Rust policy refuses: each decodes once back to that text.
        for written in [#"\\evil.com/x"#, #"/\evil.com/x"#, #"file:\\evil.example\share\n.md"#] {
            let encoded = written.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed)!
            XCTAssertEqual(
                LinkClick.classify(URL(string: encoded)!), .blocked, "styler-encoded \(written)")
        }
        // Text that cannot be recovered is refused, never guessed at.
        XCTAssertEqual(LinkClick.classify(URL(string: "notes%FF.md")!), .blocked)
        // Decoding only ever adds a refusal: the encoded form alone reads as
        // a relative path, the text it came from is a script URL.
        XCTAssertEqual(LinkClick.classify(URL(string: "javascript%3Aalert(1)")!), .blocked)
    }

    func testInlineHTMLLinksOpenOnlyWhatTheRustPolicyCallsExternal() {
        // Foundation encodes the NUL and parses an https URL; the Rust policy
        // refuses the text outright.
        XCTAssertNil(HTMLFlowLink.openableURL("https://example.com/\u{0}x"))
        XCTAssertNil(HTMLFlowLink.openableURL("mailto:a\u{0}@b.example"))
        XCTAssertNil(HTMLFlowLink.openableURL(#"\\evil.com/x"#))
        XCTAssertNil(HTMLFlowLink.openableURL("//example.com/x"))
        XCTAssertEqual(HTMLFlowLink.openableURL("https://example.com/a%2Fb")?.host, "example.com")
        XCTAssertEqual(HTMLFlowLink.openableURL(" mailto:a@b.example ")?.scheme, "mailto")
    }

    func testClickedBlockedSchemeIsSwallowedByMarkdownTextView() {
        let view = MarkdownTextView.make(theme: .standard)
        var documentCalls = 0
        var wikiCalls = 0
        view.onFollowDocumentLink = { _ in documentCalls += 1 }
        view.onFollowWikiLink = { _ in wikiCalls += 1 }

        for raw in ["javascript:alert(1)", "foo:bar", "ssh://evil.example"] {
            view.clicked(onLink: URL(string: raw)!, at: 0)
            view.clicked(onLink: raw, at: 0)
        }
        view.clicked(onLink: "", at: 0)

        XCTAssertEqual(documentCalls, 0)
        XCTAssertEqual(wikiCalls, 0)
    }
}
