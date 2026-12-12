// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import XCTest

@testable import Latest

final class ReleaseNotesWebDocumentTest: XCTestCase {
  func testReleaseNotesWebDocumentEscapesMarkupAndRejectsScriptLinks() {
    let text = NSMutableAttributedString(string: "<script>alert('x')</script> & notes")
    text.addAttribute(.link, value: "javascript:alert(1)", range: NSRange(location: 0, length: 8))
    let html = ReleaseNotesWebDocument.html(for: ReleaseNotesLegacyBridge.content(from: text))
    XCTAssertTrue(html.contains("&lt;script&gt;"))
    XCTAssertFalse(html.contains("<script>"))
    XCTAssertFalse(html.contains("href=\"javascript:"))
    XCTAssertTrue(html.contains("default-src 'none'"))
  }

  func testReleaseNotesSerializationPreservesUnicodeAndSharesLinkPolicy() {
    let source = ReleaseNotesContent(string: "<&>\"\t👩🏽‍💻 e\u{301} 中文")
    let html = ReleaseNotesWebDocument.html(for: source)
    XCTAssertTrue(html.contains("&lt;&amp;&gt;&quot; 👩🏽‍💻 e\u{301} 中文"))
    for scheme in ["https", "http", "mailto"] {
      let link = "\(scheme):example.com"
      let legacy = NSAttributedString(string: "Details", attributes: [.link: link])
      let restored = ReleaseNotesLegacyBridge.content(from: legacy)
      XCTAssertTrue(ReleaseNotesWebDocument.html(for: restored).contains("href=\"\(link)\""))
      XCTAssertEqual(ReleaseNotesContent.externalURL(URL(string: link))?.absoluteString, link)
    }
    for link in ["javascript:alert(1)", "file:///etc/hosts", "data:text/html,test", "/relative"] {
      XCTAssertNil(ReleaseNotesContent.externalURL(URL(string: link)))
    }
    XCTAssertNil(ReleaseNotesContent.externalURL(nil))
  }

  func testStyledWebDocumentKeepsTagNestingAndEscapesLinkQueries() {
    let content = ReleaseNotesContent(runs: [
      .init(
        text: "A",
        style: ReleaseNotesStyle(bold: true, italic: true, monospaced: true, strikethrough: true),
        link: URL(string: "https://example.org/notes?x=1&y=2")),
      .init(text: "\tB < C 👩🏽‍💻"),
    ])
    let expected =
      #"<a href="https://example.org/notes?x=1&amp;y=2"><s><code><em><strong>A</strong></em></code></s></a> B &lt; C 👩🏽‍💻"#
    XCTAssertTrue(ReleaseNotesWebDocument.html(for: content).contains(expected))
  }
}
