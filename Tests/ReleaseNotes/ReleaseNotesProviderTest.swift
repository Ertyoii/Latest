//
//  ReleaseNotesProviderTest.swift
//  Latest Tests
//
//  Structural split from the original implementation.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-08-29.
//  Licensed under GPL-3.0; see LICENSE.md.

import CryptoKit
import XCTest

@testable import Latest

final class ReleaseNotesProviderTest: XCTestCase {
  func testLongHTMLHistoriesKeepTheSameSectionAndFormattingAsFullConversion() throws {
    let url = URL(string: "https://example.org/releases/")!
    let history = (1...80).map { index in
      """
      <h2>Release \(index).0</h2>
      <h3>January 5, 2026</h3>
      <h3>Support for macOS 15.2</h3>
      <p>Fixed <strong>crashes</strong> opening <a href="./\(index)">Café \(index)</a>.</p>
      <ul><li>Improved file loading. \u{1F680}</li><li>Fixed a backup issue.</li></ul>
      """
    }.joined(separator: "\n")
    let hidden = "<!-- <h2>11.0</h2> --><script>const x = '<h2>11.0</h2>'</script>"
    let navigation = "<h3>Versions 11.0 10.0 9.0 8.0</h3><p>Supports version 11.0 and newer.</p>"
    for page in [
      hidden + history, navigation + history, "<main>\(history)</main>",
      "<article>\(history)</article>",
      history.replacingOccurrences(of: "Release 11.0", with: "<span>Release</span> 11.0"),
      history.replacingOccurrences(of: "Release 11.0", with: "Release 1&#49;.0"),
      history.replacingOccurrences(of: "<h2>", with: "<h2 class='title'>"),
    ] {
      let converted = try XCTUnwrap(ReleaseNotesDocument.markdown(fromHTML: page, baseURL: url))
      for version in ["1.0", "11.0", "78.0.0", "80.0"] {
        let expected = try XCTUnwrap(
          ReleaseNotesMarkup.relevantText(
            from: converted, version: version, allowFirstSectionFallback: false))
        let selected = ReleaseNotesMarkup.relevantChangelogText(
          fromHTML: page, version: version, pageURL: url, allowFirstSectionFallback: false)
        XCTAssertEqual(selected, expected, version)
        XCTAssertTrue(expected.contains("**crashes**"))
        XCTAssertTrue(expected.contains("https://example.org/releases/"))
      }
    }
  }

  func testSpecializedParsersRequireAWholeDomain() {
    for host in [
      "support.ZOOM.com", "www.navicat.com", "zed.dev.", "chromereleases.googleblog.com",
      "obsidian.md",
    ] {
      XCTAssertNotEqual(URL(string: "https://\(host)/")!.releaseNotesSite, .other, host)
    }
    for host in [
      "unrelated-zoom.com", "zed.dev.example", "notnavicat.com",
      "chromereleases.googleblog.com.evil",
    ] {
      XCTAssertEqual(URL(string: "https://\(host)/")!.releaseNotesSite, .other, host)
    }
    let mobile =
      "<article><h2>1.2 Mobile</h2><p>Added a preview for testing mobile layouts.</p></article>"
    XCTAssertEqual(
      ReleaseNotesMarkup.releaseContentHTML(
        fromHTML: mobile, version: "1.2", pageURL: URL(string: "https://notobsidian.md/notes")!),
      mobile)
  }

  func testReleaseLinksIgnoreHiddenAndUnrelatedMarkup() throws {
    let base = URL(string: "https://example.org/changelog/")!
    let hidden = #"<a href="https://wrong.example/changelog/1.2">Desktop 1.2</a>"#
    let decoys = """
      <!-- \(hidden) -->
      <script>const example = '\(hidden)'</script>
      <style>/* https://wrong.example/changelog/1.2 */</style>
      <noscript>\(hidden)</noscript>
      <svg>\(hidden)</svg>
      <nav>\(hidden)</nav>
      <div title='\(hidden)'>Fixed the preview</div>
      <a data-href="/changelog/unrelated">Desktop 1.2</a>
      """
    XCTAssertNil(ReleaseNotesMarkup.firstReleaseNotesURL(in: decoys, baseURL: base))
    XCTAssertNil(
      ReleaseNotesMarkup.linkedChangelogURL(fromHTML: decoys, version: "1.2", pageURL: base))
    let html =
      decoys + """
        <a title='x > y' href=mobile>Mobile v1.2</a>
        <a href="desktop/1.20">Desktop 1.20</a>
        <A download data-src="ignore" HREF = 'desktop?a=1&amp;b=2'><strong>Desktop</strong> v1.&#50;</A>
        """
    XCTAssertEqual(
      ReleaseNotesMarkup.firstReleaseNotesURL(in: html, baseURL: base),
      base.appending(component: "mobile"))
    XCTAssertEqual(
      ReleaseNotesMarkup.linkedChangelogURL(fromHTML: html, version: "1.2.0", pageURL: base),
      URL(string: "https://example.org/changelog/desktop?a=1&b=2"))
  }

  func testRawReleaseLinksRetainMarkdownAndVisibleHTMLFallbacks() {
    let url = "https://example.org/release/1.2"
    for text in [
      "Read <\(url)>", "[More](\(url))", "<p>More at \(url).</p>", "<!-- hidden -->\(url)",
    ] {
      XCTAssertEqual(
        ReleaseNotesMarkup.firstReleaseNotesURL(in: text, baseURL: nil)?.absoluteString, url)
    }
    XCTAssertNil(
      ReleaseNotesMarkup.firstReleaseNotesURL(
        in: #"<img src="https://example.org/release/1.2/icon.png">"#, baseURL: nil))
  }

  func testReleaseLinksSkipUnfetchableURLsAndKeepUnquotedTrailingSlashes() {
    let page = URL(string: "https://example.org/")!
    let html = """
      <a href="http://example.org/releases/1.2">Desktop 1.2</a>
      <a href="https://someone@example.org/releases/1.2">Desktop 1.2</a>
      <a href=/changelog/1.2/>Desktop 1.2</a>
      """
    let expected = URL(string: "https://example.org/changelog/1.2/")
    XCTAssertEqual(ReleaseNotesMarkup.firstReleaseNotesURL(in: html, baseURL: page), expected)
    XCTAssertEqual(
      ReleaseNotesMarkup.linkedChangelogURL(fromHTML: html, version: "1.2", pageURL: page),
      expected)
  }

  func testHTMLRenderingRemovesCompleteHiddenSubtreesAndPreservesVisibleMarkup() {
    let html = """
      <p title="<script>">First change</p>
      <script>ignore()</script>
      <svg><svg>icon</svg><p>Not release notes</p></svg>
      <p>Last change</p><script>unfinished
      """
    XCTAssertEqual(ReleaseNotesDocument.markdown(fromHTML: html), "First change\n\nLast change")
  }

  func testGitHubReleaseBodyRequiresAnActualSelectorAttribute() {
    let markup = """
      <div title='data-test-selector="body-content"'>Wrong</div>
      <div data-data-test-selector="body-content">Wrong</div>
      <div DATA-TEST-SELECTOR=body-content>Real notes</div>
      """
    XCTAssertEqual(ReleaseNotesRemote.githubReleaseBodyHTML(fromHTML: markup), "Real notes")
  }

  func testBodylessLatestGitHubReleaseFallsBackToVerifiedTagAndReusesThePage() async throws {
    let api = URL(string: "https://api.github.com/repos/example/editor/releases/latest")!
    let page = URL(string: "https://github.com/example/editor/releases/tag/v1.4.4")!
    let loader = FixtureNotesTransport([
      api: (200, #"{"tag_name":"v1.4.4","body":null}"#),
      page: (
        200,
        #"<div data-test-selector="body-content"><p>Repaired PDF export for large documents.</p></div>"#
      ),
    ])
    let remote = ReleaseNotesRemote(loader: loader)
    for _ in 0..<2 {
      let result = await remote.githubReleaseNotes(
        from: api, relevantVersion: "1.4.4", fallbackHTML: nil)
      let notes = try result.get()
      XCTAssertEqual(notes.quality, .genuine)
      XCTAssertEqual(notes.provenance, .githubRelease)
      XCTAssertTrue(notes.content.string.contains("Repaired PDF export"))
    }
    let requests = await loader.requests
    XCTAssertEqual(requests.compactMap(\.url), [api, page])
    XCTAssertEqual(
      requests.first?.value(forHTTPHeaderField: "Accept"), "application/vnd.github+json")
  }

  func testMismatchedAndMissingGitHubTagsNeverDisplayUnrelatedReleaseNotes() async throws {
    let api = URL(string: "https://api.github.com/repos/example/editor/releases/latest")!
    for status in [200, 404] {
      let loader = FixtureNotesTransport([
        api: (status, #"{"tag_name":"v42.0","body":"Unrelated release added video export."}"#)
      ])
      let result = await ReleaseNotesRemote(loader: loader).githubReleaseNotes(
        from: api, relevantVersion: "1.4.4",
        fallbackHTML: "<p>Fixed intermittent clipboard failures in the editor.</p>")
      let notes = try result.get()
      XCTAssertEqual(notes.quality, .degraded)
      XCTAssertEqual(notes.provenance, .bundledFallback)
      XCTAssertTrue(notes.content.string.contains("clipboard failures"))
      XCTAssertFalse(notes.content.string.contains("video export"))
      let requests = await loader.requests
      XCTAssertEqual(requests.compactMap(\.url), [api])
    }
  }

  func testChangelogResolvesTheMatchingLinkedPageAndDeduplicatesCandidates() async throws {
    let index = URL(string: "https://example.invalid/notes/")!
    let release = URL(string: "https://example.invalid/notes/1.4.4")!
    let expected =
      "<article><h2>Version 1.4.4</h2><p>Improved recovery for large projects.</p></article>"
    let loader = FixtureNotesTransport([
      index: (200, #"<a href="1.4.40">1.4.40</a><a href="1.4.4">1.4.4</a>"#),
      release: (200, expected + "<article><h2>1.4.3</h2><p>Older changes.</p></article>"),
    ])
    let result = await ReleaseNotesRemote(loader: loader).fetchChangelogContent(
      from: [index, index], versionPrefix: "1.4.4", allowsLatestFallback: false)
    XCTAssertEqual(result?.baseURL, release)
    XCTAssertEqual(result?.text, expected)
    let requests = await loader.requests
    XCTAssertEqual(requests.compactMap(\.url), [index, release])
  }

  func testDirectAppcastLinkFollowsTheVersionEntryInsteadOfRenderingAnIndex() async throws {
    let index = URL(string: "https://example.org/releases/")!
    let detail = index.appending(component: "1.4.4")
    let loader = FixtureNotesTransport([
      index: (
        200,
        """
        <h1>Release history</h1><ul>
        <li><a href="1.4.40">1.4.40 Planned update, October 12</a></li>
        <li><a href="1.4.4">1.4.4 Planned update, October 10</a></li></ul>
        """
      ),
      detail: (200, "<h2>Version 1.4.4</h2><p>Fixed a crash while printing.</p>"),
    ])
    let source = App.Update.ReleaseNotes.url(url: index)
    let app = makeReleaseNotesApp(releaseNotes: source)
    let result = try await ReleaseNotesPipeline(remote: ReleaseNotesRemote(loader: loader))
      .resolve(source, fallback: nil, for: app).get()
    XCTAssertEqual(result.provenance, .changelog)
    XCTAssertEqual(
      result.content.string.trimmingCharacters(in: .whitespacesAndNewlines),
      "Version 1.4.4\nFixed a crash while printing.")
    let requests = await loader.requests
    XCTAssertEqual(requests.compactMap(\.url), [index, detail])
  }

  @MainActor
  func testSelectingAnotherAppSuppressesThePreviousRequestWhileTheSharedLoadCompletes() async throws
  {
    let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    let started = expectation(description: "First load started")
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let url = URL(string: "https://example.org/releases/first")!
    let transport = FixtureNotesTransport([
      url: (200, "<p>First release fixed importing documents.</p>")
    ]) {
      started.fulfill()
      for await _ in gate.stream { break }
    }
    let remote = ReleaseNotesRemote(loader: transport)
    let provider = ReleaseNotesProvider(
      persistentCache: ReleaseNotesPersistentCache(directoryURL: directory, maximumStoredBytes: 0),
      remote: remote)
    let old = makeReleaseNotesApp(releaseNotes: .url(url: url))
    provider.releaseNotes(for: old) { _ in XCTFail("Superseded notes were delivered") }
    await fulfillment(of: [started], timeout: 2)
    let current = makeReleaseNotesApp(html: "Second release fixes a crash when opening documents.")
    let replacement = try await releaseNotes(for: current, provider: provider)
    XCTAssertTrue(replacement.string.contains("Second release"))
    gate.continuation.finish()
    let oldPage = try await remote.fetchHTML(from: url)
    XCTAssertTrue(oldPage.contains("First release"))
    let cached = try await releaseNotes(for: current, provider: provider)
    XCTAssertTrue(cached === replacement)
    let requests = await transport.requests
    XCTAssertEqual(requests.count, 1)
  }

  @MainActor
  func testAcrobatFollowsOnlyTheSelectedContinuousTrackRelease() async throws {
    let index = URL(string: "https://www.adobe.com/devnet-docs/acrobatetk/tools/ReleaseNotesDC/")!
    let release = index.appending(path: "continuous/dec.html")
    let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let bundle = App.Bundle(
      version: Version(versionNumber: "26.003.22182", buildNumber: nil),
      name: "Acrobat", bundleIdentifier: "com.adobe.Acrobat.Pro",
      fileURL: directory.appending(path: "Acrobat.app"), source: .none)
    let update = try AcrobatUpdate.update(for: bundle, data: Data("26.003.22210\n".utf8))
    let loader = FixtureNotesTransport([
      index: (
        200,
        """
        <a href="acrobatclassic/wrong.html">26.003.22210 Classic</a>
        <a href="acrobatclassic/continuous/wrong.html">26.003.22210 Classic</a>
        <a href="https://example.com/releases/continuous/fake.html">26.003.22210</a>
        <a href="continuous/older.html">26.003.22182 Planned update</a>
        <a href="continuous/dec.html#dec"><span>26.003.22210 Planned update, Dec 08, 2026</span></a>
        <table><tr><td>26.003.22210</td><td>None</td></tr></table>
        <h2>Adobe Acrobat 2024 Track Installers</h2><p>Download earlier versions.</p>
        """
      ),
      release: (
        200,
        """
        <h1>26.003.22210 Planned update, Dec 08, 2026<a href="#dec">&#xf0c1;</a></h1>
        <section id="available-installers"><h2>Installers</h2><p>Windows packages</p></section>
        <section id="new-product-features"><h2>Features</h2><p>None</p></section>
        <section id="security-bulletin"><h2>Security bulletin</h2>
        <p>See the <a href="../bulletin">security fixes</a> for this release.</p></section>
        <section id="bug-fixes"><h2>Bug fixes<a href="#bug-fixes">¶</a></h2>
          <section id="stability"><h3>Stability</h3><ul>
            <li><p>Fixed opening PDFs.</p></li><li><p>Fixed editing.</p></li>
            <li><p>Fixed saving.</p></li><li><p>Fixed printing.</p></li>
            <li><p>Fixed signing.</p></li>
          </ul></section>
        </section>
        <section id="technical-details"><h2>Technical details</h2><p>Update order.</p></section>
        """
      ),
    ])
    let provider = ReleaseNotesProvider(
      persistentCache: ReleaseNotesPersistentCache(directoryURL: directory),
      remote: ReleaseNotesRemote(loader: loader))
    let app = App(bundle: bundle, update: .success(update), isIgnored: false)
    let notes = try await releaseNotes(for: app, provider: provider)
    XCTAssertEqual(
      notes.string,
      """
      26.003.22210 Planned update, Dec 08, 2026
      Security bulletin
      See the security fixes for this release.
      Bug fixes
      Stability
      • Fixed opening PDFs.
      • Fixed editing.
      • Fixed saving.
      • Fixed printing.
      • Fixed signing.

      """)
    XCTAssertEqual(notes.runs.compactMap(\.link), [index.appending(component: "bulletin")])
    XCTAssertTrue(notes.runs.contains { $0.text == "Bug fixes" && $0.style?.bold == true })
    let requests = await loader.requests
    XCTAssertEqual(requests.compactMap(\.url), [index, release])
  }

  func testSpecializedSourcesNeverFallBackToAnotherPlatformOrVersion() async {
    for (page, title) in [
      ("https://www.navicat.com/notes", "Navicat Premium (Windows) version 17.3.12"),
      ("https://chromereleases.googleblog.com/", "Chrome for Android 17.3.12"),
      ("https://obsidian.md/changelog/", "17.3.12 Mobile"),
      ("https://support.zoom.com/notes", "Zoom 17.3.12 for Android"),
      (
        "https://www.adobe.com/devnet-docs/acrobatetk/tools/ReleaseNotesDC/continuous/old.html",
        "17.3.120 Planned update"
      ),
    ] {
      let url = URL(string: page)!
      let html = """
        <article><h1>\(title)</h1>
        <section id="bug-fixes"><h2>Bug fixes</h2><p>Fixed a crash printing documents.</p></section>
        </article>
        """
      let remote = ReleaseNotesRemote(loader: FixtureNotesTransport([url: (200, html)]))
      let result = await remote.fetchChangelogContent(
        from: [url], versionPrefix: "17.3.12", allowsLatestFallback: true)
      XCTAssertNil(result, title)
      XCTAssertThrowsError(
        try ReleaseNotesMarkup.attributedString(
          from: html, baseURL: url, relevantVersion: "17.3.12"
        ).get(), title)
    }
  }

  @MainActor
  func testProviderUsesPrimaryGitHubContentWithoutLoadingCatalogFallback() async throws {
    let api = URL(string: "https://api.github.com/repos/example/editor/releases/tags/v1.4.4")!
    let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let loader = FixtureNotesTransport([
      api: (
        200, #"{"name":"v1.4.4","body":"v1.4.4\n\nFixed a crash when saving an unsaved document."}"#
      )
    ])
    let provider = ReleaseNotesProvider(
      persistentCache: ReleaseNotesPersistentCache(directoryURL: directory),
      remote: ReleaseNotesRemote(loader: loader))
    let app = makeReleaseNotesApp(releaseNotes: .githubRelease(apiURL: api, fallbackHTML: nil))
    let content = try await releaseNotes(for: app, provider: provider)
    let cached = try await releaseNotes(for: app, provider: provider)
    XCTAssertTrue(content === cached)
    XCTAssertTrue(content.string.contains("unsaved document"))
    XCTAssertEqual(content.string.components(separatedBy: "v1.4.4").count, 2)
    let requests = await loader.requests
    XCTAssertEqual(requests.compactMap(\.url), [api])
  }

  @MainActor
  func testWebLoaderRejectsNonWebSourcesAndLocalRedirects() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).html")
    defer { try? FileManager.default.removeItem(at: file) }
    try "<script>window.location='about:blank'</script>".write(
      to: file, atomically: true, encoding: .utf8)
    let loader = WebContentLoader()
    defer { loader.cancel() }
    for source in [URL(string: "data:text/html,unrelated")!, file] {
      let completed = expectation(description: "Unrelated navigation rejected")
      loader.load(from: source) { result in
        guard case .failure(let error) = result else {
          completed.fulfill()
          return XCTFail("Loaded a document outside the requested notes")
        }
        XCTAssertEqual(error as? ReleaseNotesFetchError, .invalidResponse)
        completed.fulfill()
      }
      await fulfillment(of: [completed], timeout: 3)
    }
  }

  @MainActor
  func testCancelledWebExtractionCannotPublishOlderAcceptedContent() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).html")
    defer { try? FileManager.default.removeItem(at: file) }
    try """
    <html><body><p id="notes">Original notes.</p><script>
    setTimeout(function() { document.getElementById('notes').textContent = 'Replacement notes.'; }, 800);
    </script></body></html>
    """.write(to: file, atomically: true, encoding: .utf8)
    let gate = WebContentAcceptanceGate()
    let completed = expectation(description: "Latest HTML completed")
    var contents = [String]()
    let loader = WebContentLoader()
    defer { loader.cancel() }
    loader.load(from: file, extractContent: { await gate.extract($0) }) { result in
      switch result {
      case .success(let html): contents.append(html)
      case .failure(let error): XCTFail("Local page failed: \(error)")
      }
      completed.fulfill()
    }
    await fulfillment(of: [gate.originalRead, gate.replacementRead], timeout: 4)
    await gate.resumeOriginal()
    try await Task.sleep(for: .milliseconds(100))
    XCTAssertTrue(
      contents.isEmpty, "An extraction cancelled by a newer mutation must not finish the load")
    await gate.resumeReplacement()
    await fulfillment(of: [completed], timeout: 2)
    XCTAssertEqual(contents, ["Replacement"])
  }

  @MainActor
  func testWebLoaderNoticesAChangeToAnExistingTextNode() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).html")
    defer { try? FileManager.default.removeItem(at: file) }
    try """
    <html><body><p id="notes">Loading.</p><script>
    setTimeout(function() { document.getElementById('notes').firstChild.nodeValue = 'Ready.'; }, 600);
    </script></body></html>
    """.write(to: file, atomically: true, encoding: .utf8)
    let completed = expectation(description: "Accept the changed text node")
    let loader = WebContentLoader()
    defer { loader.cancel() }
    loader.load(
      from: file,
      extractContent: { html in
        html.contains(">Ready.</p>") ? "Ready." : nil
      }
    ) { result in
      XCTAssertEqual(try? result.get(), "Ready.")
      completed.fulfill()
    }
    await fulfillment(of: [completed], timeout: 3)
  }

  @MainActor
  func testResponsiveChangelogCanMountAndCancelledNavigationReleasesWaiter() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).html")
    defer { try? FileManager.default.removeItem(at: file) }
    try """
    <html><body><script>
    if (innerWidth > 0 && innerHeight > 0) document.body.innerHTML = '<h2>' + 'Ready' + '</h2>';
    </script></body></html>
    """.write(to: file, atomically: true, encoding: .utf8)
    let html = try await WebContentLoader.content(from: file)
    XCTAssertTrue(html.contains("<h2>Ready</h2>"))

    let extracting = expectation(description: "Waiting for a dynamic page")
    let task = Task {
      try await WebContentLoader.content(
        from: file,
        extractContent: { _ in
          extracting.fulfill()
          return nil
        })
    }
    await fulfillment(of: [extracting], timeout: 3)
    task.cancel()
    do {
      _ = try await task.value
      XCTFail("A cancelled navigation must not publish content.")
    } catch {
      XCTAssertTrue(error is CancellationError)
    }
  }

  @MainActor
  func testWebLoaderRejectsOversizedDOMBeforeExtraction() async throws {
    let file = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID()).html")
    defer { try? FileManager.default.removeItem(at: file) }
    let loader = WebContentLoader(maximumMarkupSize: 1024)
    for body in [String(repeating: "A", count: 1050), String(repeating: "中", count: 450)] {
      try "<html><body>\(body)</body></html>".write(to: file, atomically: true, encoding: .utf8)
      let completed = expectation(description: "Reject oversized DOM")
      loader.load(
        from: file,
        extractContent: { _ in
          XCTFail("An oversized DOM must never reach the extractor")
          return nil
        }
      ) { result in
        if case .failure(let error) = result {
          XCTAssertEqual(error as? ReleaseNotesFetchError, .oversized)
        } else {
          XCTFail("Expected size error")
        }
        completed.fulfill()
      }
      await fulfillment(of: [completed], timeout: 3)
    }
  }

  @MainActor
  func testWebLoaderReleasesItsOwnerDuringAnActiveLoad() {
    var loader: WebContentLoader? = WebContentLoader()
    weak let weakLoader = loader
    loader?.load(from: URL(fileURLWithPath: "/missing-\(UUID()).html")) { _ in }
    loader = nil
    XCTAssertNil(weakLoader)
  }

  @MainActor
  func testWebLoaderFailureFinishesOnceAndReleasesResources() async throws {
    var loader: WebContentLoader? = WebContentLoader()
    weak let weakLoader = loader
    let completed = expectation(description: "Missing page failed")
    var completions = 0
    loader?.load(from: URL(fileURLWithPath: "/missing-\(UUID()).html")) { result in
      if case .success = result { XCTFail("A missing file must fail") }
      completions += 1
      completed.fulfill()
    }
    await fulfillment(of: [completed], timeout: 3)
    try await Task.sleep(for: .milliseconds(200))
    XCTAssertEqual(completions, 1)
    loader = nil
    XCTAssertNil(weakLoader)
  }

  @MainActor
  func testFailedUpdateCheckStillLoadsCachedVendorNotes() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = ReleaseNotesPersistentCache(directoryURL: directory)
    let bundle = App.Bundle(
      version: Version(versionNumber: "1.14.4", buildNumber: nil),
      name: "Obsidian", bundleIdentifier: "md.obsidian",
      fileURL: URL(fileURLWithPath: "/Applications/Obsidian.app"), source: .none)
    let app = App(
      bundle: bundle, update: .failure(LatestError.updateInfoUnavailable), isIgnored: false)
    let notes = ResolvedReleaseNotes(
      content: ReleaseNotesContent(string: "Fixed missing files in the vault explorer."),
      quality: .genuine, provenance: .changelog)
    await cache.store(
      ReleaseNotesPersistentCache.payload(from: notes),
      forKey: ReleaseNotesCacheKey(app: app).persistentIdentifier(
        catalog: await ReleaseNotesSourceCatalog.releaseNotes(for: app)))
    let result = try await releaseNotes(
      for: app, provider: ReleaseNotesProvider(persistentCache: cache))
    XCTAssertEqual(result.string, notes.content.string)
  }

  @MainActor
  func testInvalidOrFallbackDiskCacheDoesNotBlockHealthyPrimaryNotes() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = ReleaseNotesPersistentCache(directoryURL: directory)
    let bundle = App.Bundle(
      version: Version(versionNumber: "1", buildNumber: nil), name: "Cache Recovery",
      bundleIdentifier: "test.cache-recovery", fileURL: directory.appendingPathComponent("App.app"),
      source: .sparkle)
    let app = App(
      bundle: bundle,
      update: .success(
        App.Update(
          app: bundle, remoteVersion: Version(versionNumber: "2", buildNumber: nil),
          minimumOSVersion: nil, source: .sparkle, date: nil,
          releaseNotes: .html(string: "Fixed missing files in the project explorer."),
          updateAction: .builtIn { _ in })), isIgnored: false)
    for (text, quality) in [
      (" \n\t", ReleaseNotesQuality.genuine), ("Temporary fallback", .degraded),
      ("Package metadata", .genericMetadata),
    ] {
      await cache.store(
        ReleaseNotesPersistentCache.payload(
          from: ResolvedReleaseNotes(
            content: ReleaseNotesContent(string: text), quality: quality,
            provenance: .bundledFallback)),
        forKey: ReleaseNotesCacheKey(app: app).persistentIdentifier(
          catalog: await ReleaseNotesSourceCatalog.releaseNotes(for: app)))
      let provider = ReleaseNotesProvider(persistentCache: cache)
      let result = try await releaseNotes(for: app, provider: provider)
      XCTAssertTrue(result.string.contains("Fixed missing files"))
      let repeated = try await releaseNotes(for: app, provider: provider)
      XCTAssertEqual(repeated.string, result.string)
    }
  }

  @MainActor
  func testElectronCacheFollowsTheResolvedRepositoryAfterRediscovery() async throws {
    let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: root) }
    let url = root.appendingPathComponent("Example.app")
    let resources = url.appendingPathComponent("Contents/Resources")
    try FileManager.default.createDirectory(at: resources, withIntermediateDirectories: true)
    let cache = ReleaseNotesPersistentCache(directoryURL: root.appendingPathComponent("cache"))
    let provider = ReleaseNotesProvider(persistentCache: cache)

    func prepare(_ repo: String) async throws -> App {
      try Data("provider: github\nowner: org\nrepo: \(repo)\n".utf8)
        .write(to: resources.appendingPathComponent("app-update.yml"))
      let bundle = App.Bundle(
        version: Version(versionNumber: "1.0", buildNumber: nil), name: "Example",
        bundleIdentifier: "example.electron", fileURL: url, source: .none)
      let app = App(bundle: bundle, update: nil, isIgnored: false)
      let catalog = await ReleaseNotesSourceCatalog.releaseNotes(for: app)
      let key = ReleaseNotesCacheKey(app: app).persistentIdentifier(catalog: catalog)
      let notes = ResolvedReleaseNotes(
        content: ReleaseNotesContent(string: repo), quality: .genuine, provenance: .githubRelease)
      await cache.store(ReleaseNotesPersistentCache.payload(from: notes), forKey: key)
      return app
    }

    let first = try await prepare("alpha")
    let original = try await releaseNotes(for: first, provider: provider)
    XCTAssertEqual(original.string, "alpha")
    let second = try await prepare("beta")
    let updated = try await releaseNotes(for: second, provider: provider)
    XCTAssertEqual(updated.string, "beta")
    let originalKey = ReleaseNotesCacheKey(app: first).persistentIdentifier(
      catalog: .githubRelease(
        apiURL: URL(string: "https://api.github.com/repos/org/alpha/releases/latest")!,
        fallbackHTML: nil))
    let saved = await cache.payload(forKey: originalKey)
    XCTAssertEqual(saved?.semanticContent?.string, "alpha")
  }

  func testGitHubLatestRequiresAMatchingTag() throws {
    let release = try JSONDecoder().decode(
      GitHubRelease.self,
      from: Data(#"{"tag_name":"v2.0.0","body":"Fixed document export."}"#.utf8))
    XCTAssertTrue(release.matches(version: "2.0"))
    XCTAssertTrue(release.matches(version: "V2.0.0"))
    XCTAssertFalse(release.matches(version: "1.0"))
    XCTAssertFalse(release.matches(version: "2.0.1"))
    XCTAssertFalse(release.matches(version: "2.0.0-beta"))
    XCTAssertFalse(release.matches(version: nil))
    let missingTag = try JSONDecoder().decode(
      GitHubRelease.self, from: Data(#"{"body":"Fixed document export."}"#.utf8))
    XCTAssertFalse(missingTag.matches(version: "2.0"))
  }

  @MainActor
  func testGitHubSelectedReleaseKeepsBodyBeforeVersionedDownloadLink() throws {
    let html = """
      <p>BetterDisplay 5 brings expanded display arrangement and advanced image controls.</p>
      <h2>Highlights</h2><ul><li>Improved brightness syncing after wake.</li></ul>
      <p><a href="https://github.com/waydabber/BetterDisplay/releases/download/v5.0.5/BetterDisplay-v5.0.5.dmg">Download for macOS</a></p>
      """
    let result = ReleaseNotesMarkup.githubContent(
      from: html, title: nil,
      baseURL: URL(string: "https://github.com/waydabber/BetterDisplay/releases/tag/v5.0.5")!,
      relevantVersion: "5.0.5")
    let text = try XCTUnwrap(result).string
    XCTAssertTrue(text.contains("expanded display arrangement"))
    XCTAssertTrue(text.contains("Improved brightness syncing"))
  }

  func testInternalFetchErrorsProduceReadableReleaseNoteMessages() {
    let expected = ReleaseNotesMessage(error: LatestError.releaseNotesUnavailable)
    for error in [FetchHTMLError.unusableText, .fetchFailed] {
      XCTAssertEqual(ReleaseNotesMessage(error: error), expected)
    }
  }

  @MainActor
  func testGitHubMarkdownOmitsHTMLDownloadButtonsOutsideCodeFences() throws {
    let button =
      #"<a href="https://example.com/BetterDisplay-v5.0.6.dmg"><img src="https://example.com/download.png" width="175" alt="Download for macOS"/></a>"#
    let markdown = """
      # BetterDisplay 5.0.6
      - Fixed brightness syncing after wake.
      - Improved display arrangement reliability.

      ```html
      \(button)
      ```

      \(button)
      """
    let result = ReleaseNotesMarkup.githubContent(
      from: markdown, title: nil,
      baseURL: URL(string: "https://github.com/waydabber/BetterDisplay/releases/tag/v5.0.6"),
      relevantVersion: "5.0.6")
    let text = try XCTUnwrap(result).string
    XCTAssertTrue(text.contains("BetterDisplay 5.0.6"))
    XCTAssertTrue(text.contains("Fixed brightness syncing after wake"))
    XCTAssertTrue(text.contains("Improved display arrangement reliability"))
    XCTAssertEqual(
      text.components(separatedBy: button).count - 1, 1,
      "Keep the literal code example, but omit the image-only footer")
  }

  @MainActor
  func testLatestDevHasVersionMatchedOfflineNotesWithoutAnUpdater() async throws {
    func app(identifier: String, version: String) -> App {
      let bundle = App.Bundle(
        version: Version(versionNumber: version, buildNumber: nil),
        name: "Latest Dev", bundleIdentifier: identifier,
        fileURL: URL(fileURLWithPath: "/Applications/Latest Dev.app"),
        source: .none, modificationDate: .distantPast)
      return App(
        bundle: bundle, update: .failure(LatestError.releaseNotesUnavailable), isIgnored: false)
    }
    let installed = app(identifier: "com.max-langer.Latest.dev", version: "0.59")
    let notes = try await releaseNotes(for: installed, provider: ReleaseNotesProvider())
    XCTAssertTrue(notes.string.contains("Latest Dev 0.59"))
    XCTAssertTrue(notes.string.contains("release-note margins"))
    XCTAssertFalse(installed.supported)
    XCTAssertNil(
      ReleaseNotesProvider.bundledReleaseNotes(
        for: app(identifier: "com.max-langer.Latest.dev", version: "0.57")))
    XCTAssertNil(
      ReleaseNotesProvider.bundledReleaseNotes(
        for: app(identifier: "com.max-langer.Latest", version: "0.59")))
  }

  func testReleaseNotesProviderBuildsGitHubWebURLFromAPIURL() throws {
    let apiURL = URL(string: "https://api.github.com/repos/usebruno/bruno/releases/tags/v3.4.2")!
    let webURL = try XCTUnwrap(ReleaseNotesRemote.githubReleaseWebURL(fromAPIURL: apiURL))

    XCTAssertEqual(webURL.absoluteString, "https://github.com/usebruno/bruno/releases/tag/v3.4.2")
  }

  func testGitHubReleaseFallbackKeepsTheWholeTagAndEscapesURLDelimiters() throws {
    for tag in ["channel/v1%232", "channel%2Fv1%232"] {
      let api = URL(string: "https://api.github.com/repos/example/app/releases/tags/\(tag)")!
      let result = try XCTUnwrap(ReleaseNotesRemote.githubReleaseWebURL(fromAPIURL: api))
      XCTAssertEqual(
        result.absoluteString, "https://github.com/example/app/releases/tag/channel%2Fv1%232")
      XCTAssertNil(result.fragment)
    }
  }

  func testGitHubBodySkipsCommentedAndUnrelatedTagsAndKeepsQuotedAttributes() {
    let body = #"<div title="a > b">Fix</div><!-- </div> --><div-note>More</div-note>"#
    let html =
      #"<div data-test-selector = 'body-content' title="a > b">\#(body)</div><div>Assets</div>"#
    XCTAssertEqual(ReleaseNotesRemote.githubReleaseBodyHTML(fromHTML: html), body)
    XCTAssertNil(ReleaseNotesRemote.githubReleaseBodyHTML(fromHTML: String(html.prefix(70))))
  }

  func testGitHubBodyIgnoresHiddenMarkersAndFindsANestedRelease() {
    let body = #"<div data-test-selector="body-content">Hidden example</div>"#
    let page = """
      <!-- \(body) -->
      <script>const html = '\(body)'</script>
      <div class="wrapper">
        <div data-test-selector='body-content'>Fixed the preview. <div>Details</div></div>
      </div>
      """
    XCTAssertEqual(
      ReleaseNotesRemote.githubReleaseBodyHTML(fromHTML: page),
      "Fixed the preview. <div>Details</div>")
  }

  func testReleaseNotesProviderExtractsGitHubReleaseBodyHTML() throws {
    let html = """
      <main>
      \t<div data-test-selector="body-content" class="markdown-body tmp-my-3">
      \t\t<ul>
      \t\t\t<li>Fix possible crash in OpenGL init.</li>
      \t\t\t<li>Fix display of rich messages without text.</li>
      \t\t</ul>
      \t\t<div><p>Nested note stays in the release body.</p></div>
      \t</div>
      \t<div class="Box-footer">Assets 11</div>
      </main>
      """

    let body = try XCTUnwrap(ReleaseNotesRemote.githubReleaseBodyHTML(fromHTML: html))
    let string = try ReleaseNotesMarkup.attributedString(
      from: body,
      baseURL: URL(string: "https://github.com/telegramdesktop/tdesktop/releases/tag/v6.9.2")!,
      relevantVersion: "6.9.2"
    ).get()

    XCTAssertTrue(string.string.contains("Fix possible crash in OpenGL init."))
    XCTAssertTrue(string.string.contains("Nested note stays in the release body."))
    XCTAssertFalse(string.string.contains("Assets 11"))
  }

  func testReleaseNotesProviderExtractsLinkedNotesFromGitHubReleaseBody() throws {
    let html = """
      <div data-test-selector="body-content" class="markdown-body tmp-my-3">
      \t<p><a href="https://obsidian.md/changelog/2026-03-23-desktop-v1.12.7/">https://obsidian.md/changelog/2026-03-23-desktop-v1.12.7/</a></p>
      </div>
      """

    let body = try XCTUnwrap(ReleaseNotesRemote.githubReleaseBodyHTML(fromHTML: html))
    let url = try XCTUnwrap(
      ReleaseNotesMarkup.firstReleaseNotesURL(
        in: body,
        baseURL: URL(
          string: "https://github.com/obsidianmd/obsidian-releases/releases/tag/v1.12.7")!))

    XCTAssertEqual(url.absoluteString, "https://obsidian.md/changelog/2026-03-23-desktop-v1.12.7/")
    XCTAssertThrowsError(
      try ReleaseNotesMarkup.attributedString(from: body, baseURL: nil, relevantVersion: "1.12.7")
        .get())
  }
  @MainActor
  func testReleaseNotesProviderInvalidatesCacheWhenReleaseNoteSourceChanges() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let provider = ReleaseNotesProvider(
      persistentCache: ReleaseNotesPersistentCache(directoryURL: directory))
    let oldApp = makeReleaseNotesApp(html: "<p>Old release notes with bug fixes.</p>")
    let refreshedApp = makeReleaseNotesApp(html: "<p>Fresh release notes with improvements.</p>")

    let oldNotes = try await releaseNotes(for: oldApp, provider: provider)
    let refreshedNotes = try await releaseNotes(for: refreshedApp, provider: provider)

    XCTAssertTrue(oldNotes.string.contains("Old release notes"))
    XCTAssertTrue(refreshedNotes.string.contains("Fresh release notes"))
    XCTAssertFalse(refreshedNotes.string.contains("Old release notes"))
  }

  @MainActor
  func testReleaseNotesProviderRejectsDownloadLikeReleaseNotesURL() async {
    let provider = ReleaseNotesProvider()
    let app = makeReleaseNotesApp(
      releaseNotes: .url(url: URL(string: "https://example.com/Thunder.dmg")!))
    let expectation = expectation(description: "release notes completion")
    var capturedError: Error?

    provider.releaseNotes(for: app) { result in
      if case .failure(let error) = result {
        capturedError = error
      }
      expectation.fulfill()
    }

    await fulfillment(of: [expectation], timeout: 1)

    guard let error = capturedError as? LatestError,
      case .releaseNotesUnavailable = error
    else {
      return XCTFail(
        "Expected downloadable release note URLs to be rejected before the web loader.")
    }
  }

  @MainActor
  func testDetailRefreshesChangedNotesButDoesNotReloadForPresentationChanges() {
    let provider = DeferredNotesProvider()
    let model = ReleaseNotesDetailViewModel(releaseNotesProvider: provider)
    let first = makeReleaseNotesApp(html: "<p>Original content.</p>")
    let changed = makeReleaseNotesApp(html: "<p>Changed content.</p>")
    model.display(first)
    let ignored = first.with(ignoredState: true)
    model.display(ignored)
    XCTAssertTrue(model.app === ignored)
    XCTAssertEqual(provider.completions.count, 1)
    model.display(changed)
    XCTAssertEqual(provider.completions.count, 2)
    provider.completions[1](.success(ReleaseNotesContent(string: "New")))
    provider.completions[0](.success(ReleaseNotesContent(string: "Old")))
    guard case .text(let text) = model.contentState else { return XCTFail("Expected text") }
    XCTAssertEqual(text.string, "New")
    model.display(nil)
    provider.completions[1](.success(ReleaseNotesContent(string: "Late")))
    guard case .message = model.contentState else { return XCTFail("Selection was cleared") }
  }

  @MainActor
  func testProviderDiskHitDoesNotRewriteOrRenewPayload() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = ReleaseNotesPersistentCache(directoryURL: directory)
    let app = makeReleaseNotesApp(html: "<p>Unused source.</p>")
    let key = ReleaseNotesCacheKey(app: app).persistentIdentifier(
      catalog: await ReleaseNotesSourceCatalog.releaseNotes(for: app))
    let resolved = ResolvedReleaseNotes(
      content: ReleaseNotesContent(string: "Cached notes"),
      quality: .genuine, provenance: .changelog)
    let encoded = ReleaseNotesPersistentCache.payload(from: resolved)
    let storedAt = Date(timeIntervalSinceNow: -3600)
    let payload = ReleaseNotesPersistentPayload(
      richTextData: encoded.richTextData, semanticContent: encoded.semanticContent,
      qualityRawValue: encoded.qualityRawValue, provenanceRawValue: encoded.provenanceRawValue,
      storedAt: storedAt)
    await cache.store(payload, forKey: key)
    let file = try XCTUnwrap(
      FileManager.default.contentsOfDirectory(
        at: directory,
        includingPropertiesForKeys: nil
      ).first)
    let before = try Data(contentsOf: file)
    let modificationDate = try file.resourceValues(forKeys: [.contentModificationDateKey])
      .contentModificationDate
    let provider = ReleaseNotesProvider(persistentCache: cache)
    let notes = try await releaseNotes(for: app, provider: provider)
    XCTAssertEqual(notes.string, "Cached notes")
    // Drain main-actor tasks before inspecting the serial cache actor.
    await Task.yield()
    let loaded = await cache.payload(forKey: key)
    XCTAssertEqual(loaded?.storedAt, storedAt)
    XCTAssertEqual(try Data(contentsOf: file), before)
    XCTAssertEqual(
      try file.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
      modificationDate)
  }

  @MainActor
  private func releaseNotes(for app: App, provider: ReleaseNotesProvider) async throws
    -> ReleaseNotesContent
  {
    var result: ReleaseNotesProvider.ReleaseNotes?
    let expectation = expectation(description: "release notes completion")
    provider.releaseNotes(for: app) { notes in
      result = notes
      expectation.fulfill()
    }
    // HTML-to-attributed-string conversion can briefly exceed one second on a
    // busy debug XCTest host even though it runs fully off the network.
    await fulfillment(of: [expectation], timeout: 3)

    return try XCTUnwrap(result).get()
  }

  private func makeReleaseNotesApp(html: String) -> App {
    makeReleaseNotesApp(releaseNotes: .html(string: html))
  }

  private func makeReleaseNotesApp(releaseNotes: App.Update.ReleaseNotes) -> App {
    let bundle = App.Bundle(
      version: Version(versionNumber: "1.4.2", buildNumber: nil),
      name: "Zed",
      bundleIdentifier: "dev.zed.Zed",
      fileURL: URL(fileURLWithPath: "/Applications/Zed.app", isDirectory: true),
      source: .homebrew
    )
    let update = App.Update(
      app: bundle,
      remoteVersion: Version(versionNumber: "1.4.4", buildNumber: nil),
      minimumOSVersion: nil,
      source: .homebrew,
      date: nil,
      releaseNotes: releaseNotes,
      updateAction: .external(label: "Zed") { _ in }
    )

    return App(bundle: bundle, update: .success(update), isIgnored: false)
  }

}

private actor FixtureNotesTransport: ReleaseNotesHTTPDataLoading {
  private let responses: [URL: (Int, String)]
  private(set) var requests = [URLRequest]()

  private let beforeLoad: @Sendable () async -> Void

  init(_ responses: [URL: (Int, String)], beforeLoad: @escaping @Sendable () async -> Void = {}) {
    self.responses = responses
    self.beforeLoad = beforeLoad
  }

  func load(_ request: URLRequest, maximumResponseSize: Int) async throws
    -> ReleaseNotesFetchResponse
  {
    requests.append(request)
    await beforeLoad()
    let url = try XCTUnwrap(request.url)
    guard let (status, body) = responses[url] else {
      XCTFail("Unexpected request to \(url)")
      throw ReleaseNotesFetchError.invalidResponse
    }
    let data = Data(body.utf8)
    XCTAssertLessThanOrEqual(data.count, maximumResponseSize)
    let response = try XCTUnwrap(
      HTTPURLResponse(
        url: url, statusCode: status, httpVersion: nil, headerFields: ["Content-Type": "text/html"])
    )
    return ReleaseNotesFetchResponse(data: data, response: response)
  }
}

@MainActor
private final class DeferredNotesProvider: ReleaseNotesProviding {
  var completions = [ReleaseNotesProvider.Completion]()
  func cancel() {}
  func releaseNotes(
    for app: App, cacheKey: ReleaseNotesCacheKey?,
    with completion: @escaping ReleaseNotesProvider.Completion
  ) {
    completions.append(completion)
  }
}

private actor WebContentAcceptanceGate {
  nonisolated let originalRead = XCTestExpectation(
    description: "Original snapshot waiting for acceptance")
  nonisolated let replacementRead = XCTestExpectation(
    description: "Replacement snapshot waiting for acceptance")
  private var original: CheckedContinuation<String, Never>?
  private var replacement: CheckedContinuation<String, Never>?

  func extract(_ html: String) async -> String {
    await withCheckedContinuation { continuation in
      if html.contains(">Original notes.</p>") {
        original = continuation
        originalRead.fulfill()
      } else {
        replacement = continuation
        replacementRead.fulfill()
      }
    }
  }

  func resumeOriginal() {
    original?.resume(returning: "Original")
    original = nil
  }
  func resumeReplacement() {
    replacement?.resume(returning: "Replacement")
    replacement = nil
  }
}
