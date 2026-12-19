// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import XCTest

@testable import Latest

final class ReleaseNotesDocumentTest: XCTestCase {
  private func rendered(_ source: String, at page: String, version: String = "2.18") throws
    -> String
  {
    let url = try XCTUnwrap(URL(string: page))
    let selection = try XCTUnwrap(
      ReleaseNotesMarkup.relevantChangelogText(
        fromHTML: source, version: version, pageURL: url, allowFirstSectionFallback: false), page)
    return try ReleaseNotesMarkup.attributedString(from: selection, baseURL: url).get().string
  }

  func testVendorSectionsExcludeDownloadMenusPromotionsAndOtherPlatforms() throws {
    for (page, source) in [
      (
        "https://www.firefox.com/en-US/firefox/2.18/releasenotes/",
        """
        <div class="fl-c-release-notes-summary"><h2>2.18 Firefox Release</h2></div>
        <section class="c-release-notes"><h3>Fixed</h3><ul>
        <li><div><p>Fixed a crash.</p></div></li></ul></section>
        <h3>Unrelated download menu</h3>
        """
      ),
      (
        "https://www.apptorium.com/app/release-notes/2.18",
        """
        <section class="release-notes release-notes-page"><h1>App 2.18</h1><ul>
        <li><div><h3>Stability</h3><p>Fixed a crash.</p></div></li>
        <li><div><h3>Sharing</h3><p>Fixed importing files.</p></div></li>
        <li><div><h3>Editing</h3><p>Fixed editing files.</p></div></li>
        <li><div><h3>Saving</h3><p>Fixed saving files.</p></div></li>
        </ul></section>
        <section class="more-apps"><h2>Unrelated applications</h2></section>
        """
      ),
      (
        "https://www.raycast.com/changelog/macos/2-18",
        """
        <article><a href="/changelog/ios/2-18">v2.18</a><div class="markdown">Unrelated iOS notes</div></article>
        <article><a href="/changelog/macos/2-18">v<!-- -->2.18</a>
        <div class="markdown body"><p>Fixed a crash.</p></div></article>
        """
      ),
      (
        "https://iterm2.com/downloads.html",
        """
        <pre>Version 2.180 of iTerm2 was built yesterday. Unrelated version.</pre>
        <a>Unrelated controls</a><pre>Version 2.18 of iTerm2 was built today.
        - Fixed a crash.
        You can use the following to verify the zip file on this site:
        Unrelated signature</pre>
        """
      ),
      (
        "https://www.jetbrains.com/app/whatsnew/2-18/",
        """
        <h1>What's New in App 2.18</h1><a href="/download">Download</a>
        <h2>Updates</h2><p>Fixed a crash.</p><h2>Start now</h2><h3>Unrelated sales</h3>
        """
      ),
      (
        "https://code.visualstudio.com/updates/",
        """
        <main class="docs-main-content body">
        <h1>Visual Studio Code 2.18</h1>
        <p>Release date: December 15, 2026 Stable</p>
        <p><strong>Update 2.18.1</strong>: The update addresses security issues.</p>
        <details class="compact release-downloads"><summary>Downloads for 2.18</summary>
          <p>Unrelated installers</p></details>
        <details><summary>Stability</summary><p>Fixed a crash.</p></details></main>
        <p>Unrelated navigation</p>
        """
      ),
      (
        "https://rogueamoeba.com/support/releasenotes/",
        """
        <h2>Fission <span>2.18<span class="badge">MacOS Support</span></span></h2><p>Fixed a crash.</p>
        <h2>Fission 2.17</h2><p>Unrelated older fixes.</p>
        """
      ),
    ] {
      let text = try rendered(source, at: page)
      XCTAssertTrue(text.contains("2.18"), page)
      XCTAssertTrue(text.contains("Fixed a crash."), page)
      XCTAssertFalse(text.contains("Unrelated"), page)
      XCTAssertFalse(text.contains("Download"), page)
    }
  }

  func testParagraphsInsideListItemsKeepOneBulletAndSeparateTheTitle() throws {
    let html = """
      <ul><li>Transaction control<p>Fixed pending changes.</p><p>Improved saving.</p></li>
      <li><p>Improved rollback.</p></li></ul>
      """
    let notes = try ReleaseNotesMarkup.attributedString(from: html, baseURL: nil).get()
    XCTAssertEqual(
      notes.string,
      "• Transaction control\nFixed pending changes.\nImproved saving.\n• Improved rollback.\n")
  }

  func testWaveLinkChecksThePlatformOnBothIndexAndArticle() throws {
    let index = URL(
      string: "https://help.elgato.com/hc/en-us/sections/4913442828941-Wave-Link-Release-Notes")!
    let links = """
      <a href="/articles/Wave-Link-3-5-Windows-Release-Notes">Wave Link 3.5 (Windows) Release Notes</a>
      <a href="/articles/Wave-Link-3-5-macOS-Release-Notes">Wave Link 3.5 (macOS) Release Notes</a>
      """
    let page = try XCTUnwrap(
      ReleaseNotesMarkup.linkedChangelogURL(fromHTML: links, version: "3.5.0", pageURL: index))
    XCTAssertTrue(page.path.contains("macOS"))
    let article = """
      <h1 itemprop="name">Wave Link 3.5 (macOS) Release Notes</h1>
      <div itemprop="articleBody"><h3>Download Links</h3><a href="/setup.dmg">Installer</a>
      <h3>What’s new in Wave Link 3.5?</h3><p>Fixed audio routing.</p></div>
      <p>Was this article helpful?</p>
      """
    let text = try rendered(article, at: page.absoluteString, version: "3.5.0")
    XCTAssertEqual(text, "What’s new in Wave Link 3.5?\nFixed audio routing.\n")
    XCTAssertNil(
      ReleaseNotesMarkup.relevantChangelogText(
        fromHTML: article.replacingOccurrences(of: "macOS", with: "Windows"),
        version: "3.5.0", pageURL: page, allowFirstSectionFallback: false))
  }

  func testDesktopSectionOmitsFoldCountsAndNextLinkedDate() throws {
    let html = """
      <div><a href="/changelog/mobile-v2.18/">2.18 Mobile</a></div><p>Unrelated mobile changes.</p>
      <div><a href="/changelog/desktop-v2.18/">2.18 Desktop</a></div>
      <div><a href="/pricing#catalyst">catalyst</a></div>
      <details><summary><span>New</span><span class="changelog-fold-count">2</span></summary>
      <ul><li>Fixed editing.</li><li>Fixed scrolling.</li></ul></details>
      <div><a href="/changelog/desktop-v2.17/">November 3, 2026</a></div>
      <div><a href="/changelog/desktop-v2.17/">2.17 Desktop</a></div><p>Older release.</p>
      """
    let text = try rendered(html, at: "https://obsidian.md/changelog/")
    XCTAssertEqual(
      text.trimmingCharacters(in: .whitespacesAndNewlines),
      "2.18 Desktop\nNew\n• Fixed editing.\n• Fixed scrolling.")
  }

  func testVersionedMDXKeepsIntroductionAndLiteralCode() throws {
    let markdown = """
      ---
      title: App 2.18
      ---
      This release improves startup.
      <SponsorBanner />
      ## Performance
      There are performance improvements across the board in App 2.18
      that reduce memory use.
      ```swift
      import Foundation
      # Title {#literal}
      ```
      """
    let text = try rendered(markdown, at: "https://example.com/notes/2-18.mdx")
    XCTAssertTrue(text.hasPrefix("This release improves startup."))
    XCTAssertTrue(text.contains("import Foundation\n# Title {#literal}"))
    XCTAssertFalse(text.contains("SponsorBanner"))
  }

  func testMarkdownDropsDownloadIndexAndHeadingAnchorsButPreservesFixLinks() throws {
    let markdown = """
      ## 2.18
      Download Docker Desktop:
      - [Mac](https://example.com/mac.dmg)
      - [Windows](https://example.com/windows.exe)

      ### Bug fixes {#218-bug-fixes}
      - Fixed [saving files](https://example.com/issue).
      ## 2.17
      - Older fixes.
      """
    let text = try rendered(markdown, at: "https://example.com/history.md")
    XCTAssertEqual(
      text.trimmingCharacters(in: .whitespacesAndNewlines),
      "2.18\nBug fixes\n• Fixed saving files.")
  }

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
