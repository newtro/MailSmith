import XCTest
@testable import MailSmith

final class UISanitizerTests: XCTestCase {
    private func clean(_ html: String, block: Bool = true) -> SanitizedHTML {
        HTMLSanitizer.memo.removeAll()
        return HTMLSanitizer.sanitize(html, blockRemoteImages: block)
    }

    // MARK: Script, style, handlers

    func testScriptElementAndItsContentAreRemoved() {
        let out = clean("<p>Hi</p><script>alert('x')</script><p>Bye</p>")
        XCTAssertEqual(out.html, "<p>Hi</p><p>Bye</p>")
    }

    func testScriptContentContainingScriptTagDoesNotSwallowTheMessage() {
        let out = clean("<script>var a = '<script>';</script><p>Visible</p>")
        XCTAssertEqual(out.html, "<p>Visible</p>")
    }

    func testUnclosedScriptHidesOnlyWhatFollows() {
        let out = clean("<p>Before</p><script>steal()")
        XCTAssertEqual(out.html, "<p>Before</p>")
        XCTAssertFalse(out.html.contains("steal"))
    }

    func testStyleBlockIsMovedToStylesAndSanitized() {
        let out = clean("<style>.a{color:red} @import url(https://evil.example/x.css); .b{position:fixed}</style><p class=\"a\">x</p>")
        XCTAssertFalse(out.html.contains("<style"))
        XCTAssertTrue(out.styles.contains(".a{color:red}"))
        XCTAssertFalse(out.styles.lowercased().contains("@import"))
        XCTAssertFalse(out.styles.contains("position:fixed"))
        XCTAssertFalse(out.styles.contains("evil.example"))
    }

    func testStyleBlockWithScriptExpressionIsDroppedWhole() {
        let out = clean("<style>p{width:expression(alert(1))}</style><p>x</p>")
        XCTAssertEqual(out.styles, "")
    }

    func testStyleBlockCannotCloseItselfEarly() {
        let out = clean("<style>a{content:'</style><img src=x onerror=alert(1)>'}</style><p>x</p>")
        XCTAssertFalse(out.styles.contains("<"))
        XCTAssertFalse(out.html.contains("onerror"))
    }

    func testEventHandlersAreRemoved() {
        let out = clean("<a href=\"https://example.com\" onclick=\"evil()\" ONMOUSEOVER='evil()'>x</a><img src=\"data:image/png;base64,AAAA\" onerror=\"evil()\">")
        XCTAssertFalse(out.html.lowercased().contains("onclick"))
        XCTAssertFalse(out.html.lowercased().contains("onmouseover"))
        XCTAssertFalse(out.html.lowercased().contains("onerror"))
        XCTAssertFalse(out.html.contains("evil"))
        XCTAssertTrue(out.html.contains("href=\"https://example.com\""))
    }

    func testUnknownAttributesAreRemoved() {
        let out = clean("<div formaction=\"https://evil.example\" srcdoc=\"<script>1</script>\" class=\"c\">x</div>")
        XCTAssertEqual(out.html, "<div class=\"c\">x</div>")
    }

    // MARK: URLs

    func testJavascriptURLsAreRemoved() {
        for href in ["javascript:alert(1)", "JaVaScRiPt:alert(1)", "java\tscript:alert(1)",
                     "java&#115;cript:alert(1)", "&#x6A;avascript:alert(1)", " javascript:alert(1)",
                     "vbscript:msgbox(1)", "data:text/html,<script>alert(1)</script>", "file:///etc/passwd"] {
            let out = clean("<a href=\"\(href)\">x</a>")
            XCTAssertFalse(out.html.contains("href"), "kept href for \(href): \(out.html)")
        }
    }

    func testSafeLinkIsKeptAndOpensOutside() {
        let out = clean("<a href=\"https://example.com/?a=1&amp;b=2\">x</a>")
        XCTAssertTrue(out.html.contains("href=\"https://example.com/?a=1&amp;b=2\""))
        XCTAssertTrue(out.html.contains("rel=\"noopener noreferrer nofollow\""))
    }

    func testMailtoIsKept() {
        XCTAssertTrue(clean("<a href=\"mailto:a@example.com\">x</a>").html.contains("href=\"mailto:a@example.com\""))
    }

    func testJavascriptImageSourceIsRemoved() {
        let out = clean("<img src=\"javascript:alert(1)\">", block: false)
        XCTAssertEqual(out.html, "<img>")
    }

    func testSVGDataImageIsRefused() {
        let out = clean("<img src=\"data:image/svg+xml;base64,PHN2Zz48L3N2Zz4=\">", block: false)
        XCTAssertFalse(out.html.contains("svg"))
    }

    // MARK: Remote images

    func testRemoteImagesAreBlockedAndCounted() {
        let out = clean("<img src=\"https://cdn.example/a.png\" width=\"300\" height=\"200\"><img src=\"http://cdn.example/b.png\">")
        XCTAssertFalse(out.html.contains(" src="))
        XCTAssertEqual(out.blockedRemoteResources, 2)
        XCTAssertTrue(out.html.contains("data-ms-blocked=\"https://cdn.example/a.png\""))
    }

    func testRemoteImagesLoadWhenAllowed() {
        let out = clean("<img src=\"https://cdn.example/a.png\">", block: false)
        XCTAssertTrue(out.html.contains("src=\"https://cdn.example/a.png\""))
        XCTAssertEqual(out.blockedRemoteResources, 0)
    }

    func testBlockingFlagIsPartOfTheMemoKey() {
        HTMLSanitizer.memo.removeAll()
        let html = "<img src=\"https://cdn.example/memo.png\">"
        let blocked = HTMLSanitizer.sanitize(html, blockRemoteImages: true)
        let allowed = HTMLSanitizer.sanitize(html, blockRemoteImages: false)
        XCTAssertFalse(blocked.html.contains(" src="))
        XCTAssertTrue(allowed.html.contains(" src="))
    }

    func testProtocolRelativeImageIsRemoteAndBlocked() {
        let out = clean("<img src=\"//cdn.example/a.png\">")
        XCTAssertFalse(out.html.contains(" src="))
        XCTAssertEqual(out.blockedRemoteResources, 1)
    }

    func testTrackingPixelIsBlockedButNotOfferedForLoading() {
        let out = clean("<img src=\"https://t.example/open?id=1\" width=\"1\" height=\"1\">")
        XCTAssertFalse(out.html.contains(" src="))
        XCTAssertEqual(out.blockedRemoteResources, 0)
        XCTAssertEqual(out.blockedTrackers, 1)
    }

    func testSrcsetIsBlocked() {
        let out = clean("<img srcset=\"https://cdn.example/a.png 1x, https://cdn.example/b.png 2x\">")
        XCTAssertFalse(out.html.contains("cdn.example/b.png"))
        XCTAssertFalse(out.html.contains("srcset"))
        XCTAssertEqual(out.blockedRemoteResources, 1)
    }

    func testCSSBackgroundURLIsBlockedButColourKept() {
        let out = clean("<td style=\"background:#fff url(https://t.example/bg.png); color:red\">x</td>")
        XCTAssertFalse(out.html.contains("t.example"))
        XCTAssertTrue(out.html.contains("color:red"))
        XCTAssertTrue(out.html.contains("#fff"))
        XCTAssertEqual(out.blockedRemoteResources, 1)
    }

    func testCSSImageSetIsBlocked() {
        let out = clean("<div style=\"background-image:-webkit-image-set('https://t.example/a.png' 1x)\">x</div>")
        XCTAssertFalse(out.html.contains("t.example"))
    }

    func testBackgroundAttributeIsBlocked() {
        let out = clean("<table background=\"https://t.example/bg.png\"><tr><td>x</td></tr></table>")
        XCTAssertFalse(out.html.contains("t.example"))
        XCTAssertEqual(out.blockedRemoteResources, 1)
    }

    func testDataImageSurvivesBlocking() {
        let out = clean("<img src=\"data:image/png;base64,AAAA\" alt=\"logo\">")
        XCTAssertTrue(out.html.contains("src=\"data:image/png;base64,AAAA\""))
        XCTAssertTrue(out.html.contains("alt=\"logo\""))
    }

    func testInlineCIDImageIsResolvedFromSuppliedData() {
        HTMLSanitizer.memo.removeAll()
        let out = HTMLSanitizer.sanitize("<img src=\"cid:Logo@Host\">", blockRemoteImages: true,
                                         inlineImages: ["logo@host": "data:image/png;base64,BBBB"])
        XCTAssertTrue(out.html.contains("src=\"data:image/png;base64,BBBB\""))
        XCTAssertEqual(HTMLSanitizer.referencedContentIDs(in: "<img src=\"cid:Logo@Host\">"), ["logo@host"])
    }

    // MARK: Hostile samples

    func testDangerousElementsAreDroppedWithContent() {
        let hostile = """
        <iframe src="https://evil.example"></iframe><object data="x"><p>inner</p></object>
        <embed src="x"><link rel="stylesheet" href="https://evil.example/x.css">
        <meta http-equiv="refresh" content="0;url=https://evil.example">
        <base href="https://evil.example/"><svg><script>alert(1)</script></svg>
        <math><mi xlink:href="javascript:alert(1)">x</mi></math><p>ok</p>
        """
        let out = clean(hostile)
        for needle in ["iframe", "object", "embed", "<link", "<meta", "<base", "svg", "math", "evil.example", "alert", "inner"] {
            XCTAssertFalse(out.html.contains(needle), "\(needle) survived: \(out.html)")
        }
        XCTAssertTrue(out.html.contains("<p>ok</p>"))
    }

    func testFormIsUnwrappedButItsTextKept() {
        let out = clean("<form action=\"https://evil.example\"><input name=\"password\"><button>Go</button>Text</form>")
        XCTAssertFalse(out.html.contains("<form"))
        XCTAssertFalse(out.html.contains("<input"))
        XCTAssertFalse(out.html.contains("evil.example"))
        XCTAssertTrue(out.html.contains("Text"))
    }

    func testAttributeValueCannotBreakOut() {
        let out = clean("<a href=\"https://example.com/&quot;onmouseover=&quot;alert(1)\" title='\"><script>alert(1)</script>'>x</a>")
        XCTAssertFalse(out.html.contains("<script"))
        XCTAssertFalse(out.html.contains("\"onmouseover"))
        XCTAssertTrue(out.html.contains("&quot;onmouseover="))
    }

    func testBareAngleBracketIsEscaped() {
        XCTAssertEqual(clean("1 < 2 and <3").html, "1 &lt; 2 and &lt;3")
    }

    func testUnterminatedTagAtEndIsDropped() {
        let out = clean("<p>ok</p><img src=\"data:image/png;base64,AAAA")
        XCTAssertEqual(out.html, "<p>ok</p>")
        XCTAssertTrue(out.truncated)
    }

    func testCommentsAndConditionalsAreRemoved() {
        let out = clean("<!--[if mso]><script>alert(1)</script><![endif]--><p>x</p><!-- trailing")
        XCTAssertEqual(out.html, "<p>x</p>")
    }

    func testOverlayPositioningIsRemovedFromInlineStyle() {
        let out = clean("<div style=\"position : fixed !important; top:0; color:blue\">x</div>")
        XCTAssertFalse(out.html.contains("fixed"))
        XCTAssertTrue(out.html.contains("color:blue"))
        let commented = clean("<div style=\"position:/**/fixed;color:blue\">x</div>")
        XCTAssertFalse(commented.html.contains("fixed"))
    }

    // MARK: Document

    func testDocumentCarriesAStrictPolicy() {
        let blocked = HTMLSanitizer.document(body: "<p>x</p>", dark: false, allowRemoteImages: false)
        XCTAssertTrue(blocked.contains("default-src 'none'"))
        XCTAssertTrue(blocked.contains("script-src 'none'"))
        XCTAssertTrue(blocked.contains("img-src data:;"))
        XCTAssertTrue(blocked.contains("form-action 'none'"))
        let allowed = HTMLSanitizer.document(body: "<p>x</p>", dark: false, allowRemoteImages: true)
        XCTAssertTrue(allowed.contains("img-src http: https: data: blob:;"))
    }

    func testMailWithoutDarkSupportGetsPaper() {
        let plain = clean("<p style=\"color:#222\">x</p>")
        XCTAssertEqual(HTMLSanitizer.surface(for: plain, isHTML: true), .paper)
        let dark = clean("<meta name=\"color-scheme\" content=\"light dark\"><p>x</p>")
        XCTAssertEqual(HTMLSanitizer.surface(for: dark, isHTML: true), .themed)
        XCTAssertEqual(HTMLSanitizer.surface(for: plain, isHTML: false), .themed)
    }

    func testPlainTextBodyEscapesAndLinkifies() {
        let out = HTMLSanitizer.plainTextBody("see <b>https://example.com/a?x=1&y=2</b>.\n> quoted <script>")
        XCTAssertTrue(out.contains("&lt;b&gt;"))
        XCTAssertTrue(out.contains("<a href=\"https://example.com/a?x=1&amp;y=2\">"))
        XCTAssertTrue(out.contains("<span class=\"ms-quote\">&gt; quoted &lt;script&gt;</span>"))
        XCTAssertFalse(out.contains("<script"))
    }

    // MARK: Quoted text

    func testPlainTextQuoteIsSplitAtAttribution() {
        let text = "Sounds good.\n\nOn Mon, Jan 5, 2026 at 9:00 AM Ann <ann@example.com> wrote:\n> Shall we?\n> Thanks"
        let split = QuotedText.split(text)
        XCTAssertEqual(split?.main, "Sounds good.")
        XCTAssertTrue(split?.quoted.hasPrefix("On Mon") == true)
    }

    func testForwardIsNeverFolded() {
        let text = "FYI\n\n---------- Forwarded message ---------\n> From: Ann <ann@example.com>\n> body"
        XCTAssertNil(QuotedText.split(text))
    }

    func testAllQuoteBodyIsNotFolded() {
        XCTAssertNil(QuotedText.split("> only\n> quote"))
    }

    func testHTMLQuoteDetection() {
        XCTAssertTrue(QuotedText.htmlHasQuote("<div>ok</div><blockquote class=\"gmail_quote\">old</blockquote>"))
        XCTAssertTrue(QuotedText.htmlHasQuote("<blockquote type=\"cite\">old</blockquote>"))
        XCTAssertFalse(QuotedText.htmlHasQuote("<blockquote>just a quotation</blockquote>"))
    }

    // MARK: Inline images & filenames

    func testInlineImageTypes() {
        XCTAssertEqual(InlineImages.dataURLType("image/PNG; name=a.png"), "image/png")
        XCTAssertEqual(InlineImages.dataURLType("image/jpg"), "image/jpeg")
        XCTAssertNil(InlineImages.dataURLType("image/svg+xml"))
        XCTAssertNil(InlineImages.dataURLType("text/html"))
    }

    func testListedAttachmentsExcludeInlinePictures() {
        let ref = MessageRef(accountID: "a", id: "m")
        let inline = AttachmentInfo(id: "1", filename: "logo.png", mimeType: "image/png", size: 10, contentID: "logo@host")
        let file = AttachmentInfo(id: "2", filename: "report.pdf", mimeType: "application/pdf", size: 10, contentID: nil)
        let unreferenced = AttachmentInfo(id: "3", filename: "x.png", mimeType: "image/png", size: 10, contentID: "other@host")
        let body = MessageBody(ref: ref, html: "<img src=\"cid:logo@host\">", attachments: [inline, file, unreferenced])
        XCTAssertEqual(InlineImages.listed(body).map(\.id), ["2", "3"])
    }

    func testAttachmentFilenamesAreMadeSafe() {
        XCTAssertEqual(AttachmentFiles.safeFilename("../../etc/passwd"), "_.._etc_passwd")
        XCTAssertEqual(AttachmentFiles.safeFilename(".hidden"), "hidden")
        XCTAssertEqual(AttachmentFiles.safeFilename("a\u{0}b\n.pdf"), "ab.pdf")
        XCTAssertEqual(AttachmentFiles.safeFilename("   "), "attachment")
        XCTAssertFalse(AttachmentFiles.safeFilename("a/b\\c:d").contains(where: { "/\\:".contains($0) }))
        XCTAssertLessThanOrEqual(AttachmentFiles.safeFilename(String(repeating: "a", count: 500) + ".pdf").count, 200)
    }
}

// MARK: - CSS escapes

extension UISanitizerTests {
    /// `\75rl(` is `url(` and `@\69mport` is `@import` to a browser; both
    /// have to be to the sanitizer too.
    func testCSSEscapesAreDecoded() {
        XCTAssertEqual(HTMLSanitizer.decodingCSSEscapes(#"\75rl(x)"#), "url(x)")
        XCTAssertEqual(HTMLSanitizer.decodingCSSEscapes(#"@\69mport"#), "@import")
        XCTAssertEqual(HTMLSanitizer.decodingCSSEscapes(#"\000075 rl(x)"#), "url(x)")
        XCTAssertEqual(HTMLSanitizer.decodingCSSEscapes(#"u\rl(x)"#), "url(x)")
        XCTAssertEqual(HTMLSanitizer.decodingCSSEscapes(#"a\0 b"#), "a\u{FFFD}b")
        XCTAssertEqual(HTMLSanitizer.decodingCSSEscapes("color:red"), "color:red")
    }

    func testEscapedURLInAnInlineStyleIsNeutralized() {
        let outcome = HTMLSanitizer.sanitizedStyle(
            #"color:red;background:\75rl(https://track.example/p.gif)"#, blockRemote: true)
        XCTAssertEqual(outcome.blockedURLs, ["https://track.example/p.gif"])
        XCTAssertFalse(outcome.css.contains("track.example"))
        XCTAssertFalse(outcome.css.contains("\\75"))
        XCTAssertTrue(outcome.css.contains("color:red"))
        XCTAssertTrue(outcome.css.contains("background:none"))
    }

    func testEscapedImportAndExpressionInAnInlineStyleAreRefused() {
        XCTAssertEqual(HTMLSanitizer.sanitizeStyle(#"@\69mport 'https://evil.example/a.css'"#, blockRemote: true), "")
        XCTAssertEqual(HTMLSanitizer.sanitizeStyle(#"width:\65xpression(alert(1))"#, blockRemote: false), "")
        XCTAssertEqual(HTMLSanitizer.sanitizeStyle(#"p\6fsition:fixed;top:0"#, blockRemote: false), "top:0")
    }

    func testEscapedImportAndURLInAStylesheetAreRemoved() {
        let imported = HTMLSanitizer.sanitizeStylesheet(
            #"@\69mport "https://evil.example/a.css"; p { color: red }"#, blockRemote: true)
        XCTAssertFalse(imported.css.lowercased().contains("import"))
        XCTAssertFalse(imported.css.contains("evil.example"))
        XCTAssertTrue(imported.css.contains("p { color: red }"))

        let fetched = HTMLSanitizer.sanitizeStylesheet(
            #"div { background: \75rl(https://track.example/p.gif) } p { color: red }"#, blockRemote: true)
        XCTAssertEqual(fetched.blockedURLs, ["https://track.example/p.gif"])
        XCTAssertFalse(fetched.css.contains("track.example"))
        XCTAssertTrue(fetched.css.contains("background: none"))

        XCTAssertEqual(HTMLSanitizer.sanitizeStylesheet(#"a { width: \65xpression(alert(1)) }"#, blockRemote: false).css, "")
    }

    /// An escaped backslash is a literal backslash; decoding it must not hand
    /// the browser a fresh escape that spells `url(`.
    func testDecodingDoesNotCreateANewEscape() {
        let outcome = HTMLSanitizer.sanitizedStyle(
            #"background:\5c 75rl(https://a.example/x);color:\75rl(https://b.example/y)"#, blockRemote: true)
        XCTAssertFalse(outcome.css.contains(#"\75rl("#))
        XCTAssertFalse(outcome.css.contains("b.example"))
        // What the browser decodes from the output names no fetching function.
        XCTAssertFalse(HTMLSanitizer.decodingCSSEscapes(outcome.css).lowercased().contains("url(https"))
    }

    /// Escapes that hide nothing are left exactly as written.
    func testHarmlessEscapesAreKeptAsWritten() {
        let css = #".sm\:hidden { content: "\201C" } a { background: url(https://x.example/a.png) }"#
        let outcome = HTMLSanitizer.sanitizeStylesheet(css, blockRemote: false)
        XCTAssertEqual(outcome.css, css)
        XCTAssertEqual(HTMLSanitizer.sanitizeStyle(#"content:"\201C";color:red"#, blockRemote: true), #"content:"\201C";color:red"#)
    }

    func testEscapedURLIsBlockedThroughTheWholeSanitizer() {
        let html = #"<style>div{background:\75rl(https://track.example/a.gif)}</style><p style="background:\75rl(https://track.example/b.gif)">x</p>"#
        let result = HTMLSanitizer.sanitize(html, blockRemoteImages: true)
        XCTAssertFalse(result.html.contains("track.example"))
        XCTAssertFalse(result.styles.contains("track.example"))
    }
}
