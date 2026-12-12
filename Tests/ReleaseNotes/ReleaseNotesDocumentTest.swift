// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import XCTest

@testable import Latest

final class ReleaseNotesDocumentTest: XCTestCase {
  func testHTMLTextNodesEscapePunctuationAndUntrustedListOrdinalsDoNotOverflow() throws {
    let html =
      "<p>Café\t\n &lt;name&gt;  [*a_b*] \\🙂</p><ol start=\"\(Int.max)\"><li>Item</li><li>Next</li></ol>"
    let markdown = try XCTUnwrap(ReleaseNotesDocument.markdown(fromHTML: html))
    XCTAssertTrue(markdown.contains(#"Café &lt;name&gt; \[\*a\_b\*\] \\🙂"#), markdown)
    XCTAssertTrue(markdown.contains("\(Int.max). Item"), markdown)
    XCTAssertTrue(markdown.contains("Next"), markdown)
  }

  func testHTMLFormattingPreservesFencedAndInlineCodeLiterals() {
    let markdown = """
      # Release 2.0
      Fixed rendering with <strong>emphasis</strong>.

      ````html
      <strong>literal</strong>
      ```
      <i>still literal</i>
      ````

      Inline `<b>literal</b>` and ``<code>`nested`</code>``.
      """
    let content = ReleaseNotesDocument.prepare(markdown)
    for literal in [
      "<strong>literal</strong>", "<i>still literal</i>", "<b>literal</b>", "<code>`nested`</code>",
    ] {
      XCTAssertTrue(
        content.runs.contains { $0.text.contains(literal) && $0.style?.monospaced == true }, literal
      )
    }
    XCTAssertTrue(content.runs.contains { $0.text == "emphasis" && $0.style?.bold == true })
  }

  func testHTMLCodeDelimitersStayInsideCodeAndHiddenPlatformSectionsStayHidden() throws {
    let html = """
      <section class="platform-iOS"><p>Change only available on mobile.</p></section>
      <p>Fixed <code>`path`</code>, <code>a``b</code> and <code>foo_bar</code>.</p>
      <pre>before
      ```
      literal **stars**
      after</pre>
      <p>Still a normal paragraph.</p>
      """
    let markdown = try XCTUnwrap(ReleaseNotesDocument.markdown(fromHTML: html))
    let content = ReleaseNotesDocument.prepare(markdown)
    XCTAssertFalse(content.string.contains("only available on mobile"))
    for literal in ["`path`", "a``b", "foo_bar", "before\n```\nliteral **stars**\nafter"] {
      XCTAssertTrue(
        content.runs.contains {
          $0.text.contains(literal) && $0.style?.monospaced == true
        }, literal + "\n" + markdown)
    }
    XCTAssertTrue(
      content.runs.contains {
        $0.text.contains("normal paragraph") && $0.style?.monospaced == false
      })
  }

  func testCodeShieldingRespectsMarkdownBlockBoundariesAndMixedFormatting() {
    for markdown in [
      "`before\n\nFixed <strong>important</strong> changes.\n\nafter`",
      "```<b>literal</b>```\nFixed <strong>important</strong>.",
      "<strong>important `<i>literal</i>`</strong>",
      "Fixed <strong>important\ncontinued</strong> changes.",
      "你好🙂 `🚀 <i>literal</i>` and <strong>important</strong>.",
      "Inline `<i>literal</i>🚀` and <strong>important</strong>.",
      "Inline `<i>literal</i>e\u{301}` and <strong>important</strong>.",
    ] {
      let content = ReleaseNotesDocument.prepare(markdown)
      XCTAssertTrue(
        content.runs.contains { $0.text.contains("important") && $0.style?.bold == true }, markdown)
      XCTAssertFalse(content.string.contains("�"), "Preserve complete Unicode scalars")
      if markdown.contains("<i>literal</i>") {
        XCTAssertTrue(
          content.runs.contains {
            $0.text.contains("<i>literal</i>") && $0.style?.monospaced == true
          })
      }
    }
  }

  func testInlineHTMLAndMarkdownProduceTheSameLinkedRuns() {
    let base = URL(string: "https://example.com/releases/")
    for (tag, delimiter) in [("STRONG", "**"), ("b", "**"), ("em", "*"), ("I", "*")] {
      let body = "[first](link) `<b>literal</b>`"
      let html = "- Fixed <\(tag)>\(body)</\(tag)> here\n\nNext"
      let markdown = "- Fixed \(delimiter)\(body)\(delimiter) here\n\nNext"
      XCTAssertEqual(
        ReleaseNotesDocument.prepare(html, baseURL: base).runs,
        ReleaseNotesDocument.prepare(markdown, baseURL: base).runs, tag)
    }
  }

  func testMalformedEmphasisDoesNotLeakIntoFollowingParagraphs() {
    for markdown in [
      "Before <b>unclosed", "Before <em>oops</b>", "<strong>open\n\noutside</strong>",
    ] {
      let result = ReleaseNotesDocument.prepare(markdown + "\n\nNext")
      XCTAssertTrue(
        result.runs.contains {
          $0.text == "Next" && $0.style?.bold == false && $0.style?.italic == false
        }, markdown)
    }
  }

  func testCodeAfterDownloadButtonPreservesHTMLAcrossLineEndings() {
    let button = "<a href=\"download\"><img src=\"badge.png\"></a>"
    for newline in ["\n", "\r\n", "\r"] {
      let markdown = [button, "```html", button, "```"].joined(separator: newline)
      let content = ReleaseNotesDocument.prepare(markdown)
      XCTAssertEqual(content.string.trimmingCharacters(in: .whitespacesAndNewlines), button)
      XCTAssertTrue(
        content.runs.contains { $0.text.contains(button) && $0.style?.monospaced == true })
    }
  }

  @MainActor
  func testListContinuationDoesNotRepeatBullet() {
    let text = ReleaseNotesDocument.prepare(
      "- First paragraph.\n\n  Continuation paragraph.\n\n- Next item.")
    XCTAssertEqual(text.string.filter { $0 == "•" }.count, 2)
  }

  func testEquivalentHTMLAndMarkdownPreserveStructure() throws {
    let html = """
      <h2>Fixes</h2><ul><li><strong>Fixed</strong> the <a href="https://example.com/issues/1">editor</a>.
      <ul><li>Keep <code>code_names</code> and <em>emphasis</em>.</li></ul></li></ul>
      <p>A second paragraph &rsquo; &mdash; &copy;.</p>
      """
    let markdown = """
      ## Fixes

      - **Fixed** the [editor](https://example.com/issues/1).
          - Keep `code_names` and *emphasis*.

      A second paragraph ’ — ©.
      """
    let htmlText = try ReleaseNotesMarkup.attributedString(from: html, baseURL: nil).get()
    let markdownText = try ReleaseNotesMarkup.attributedString(from: markdown, baseURL: nil).get()
    XCTAssertEqual(htmlText.string, markdownText.string)
    XCTAssertEqual(
      htmlText.runs.first(where: { $0.text == "editor" })?.link,
      URL(string: "https://example.com/issues/1"))
    XCTAssertTrue(
      htmlText.runs.first(where: { $0.text == "code_names" })?.style?.monospaced == true)
    let paragraph = try XCTUnwrap(
      htmlText.runs.first(where: { $0.text.contains("Keep") })?.style?.paragraph)
    XCTAssertGreaterThan(paragraph.firstLineHeadIndent, 0)
    XCTAssertGreaterThan(paragraph.headIndent, paragraph.firstLineHeadIndent)
  }

  func testHTMLInlineWrappersPreserveBreaksWithoutAddingMarkupOrSpaces() throws {
    let html = """
      <h2>Fixed <strong>rendering</strong>.</h2>
      <p><span>Fixed File</span><span>System.</span><b><br /></b><span>Fixed FileAPI.</span></p>
      <p>Fixed rendering.<strong></strong><em><br /></em><i></i>Kept line breaks.</p>
      """
    let content = try ReleaseNotesMarkup.attributedString(from: html, baseURL: nil).get()
    XCTAssertEqual(
      content.string.trimmingCharacters(in: .newlines),
      "Fixed rendering.\nFixed FileSystem.\nFixed FileAPI.\nFixed rendering.\nKept line breaks.")
  }

  func testStylesNeverSplitAnEmojiOrCombiningSequence() {
    let document = ReleaseNotesDocument.prepare(
      "**👩**\u{200D}💻 and x**y**\u{301} [read](https://example.com)")
    XCTAssertEqual(document.string, "👩‍💻 and xy\u{301} read\n")
    for character in ["👩‍💻", "y\u{301}"] {
      XCTAssertTrue(document.runs.contains { $0.text.contains(character) })
    }
    XCTAssertEqual(document.runs.first { $0.text == "read" }?.link?.host, "example.com")
  }

  func testLineBreakAtTheEdgeOfInlineFormattingKeepsWordsSeparate() throws {
    let html = """
      <p>Press <strong>Save<br></strong>to update <em>all<br></em>apps.</p>
      <p>Read <a href="https://example.com">details<br></a>before continuing.</p>
      """
    let content = ReleaseNotesDocument.prepare(
      try XCTUnwrap(ReleaseNotesDocument.markdown(fromHTML: html)))
    XCTAssertEqual(
      content.string, "Press Save\nto update all\napps.\nRead details\nbefore continuing.\n")
    XCTAssertEqual(content.runs.first { $0.text == "Save" }?.style?.bold, true)
    XCTAssertEqual(content.runs.first { $0.text == "all" }?.style?.italic, true)
    XCTAssertEqual(content.runs.filter { $0.link != nil }.map(\.text), ["details"])
  }

  func testRemovingAllVisibleContentNeverRestoresAnHTMLComment() {
    XCTAssertTrue(ReleaseNotesDocument.prepare("<!-- internal build details -->").runs.isEmpty)
    XCTAssertTrue(ReleaseNotesDocument.prepare("").runs.isEmpty)
  }

  func testAdjacentEmphasisRunsShareTheHeadingParagraph() throws {
    let heading = ReleaseNotesDocument.prepare("### _First_*Second*_Third_")
    XCTAssertEqual(heading.string, "FirstSecondThird\n")
    let first = try XCTUnwrap(heading.runs.first)
    XCTAssertEqual(first.text, "FirstSecondThird")
    XCTAssertEqual(first.style?.italic, true)
    XCTAssertEqual(first.style?.bold, true)
  }
}
