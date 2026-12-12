//
//  UpdateRepositoryTest.swift
//  Latest Tests
//
//  Structural split from the original implementation.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-08-29.
//  Licensed under GPL-3.0; see LICENSE.md.

import CryptoKit
import Synchronization
import XCTest

@testable import Latest

final class UpdateRepositoryTest: XCTestCase {
  private func temporaryCatalog() throws -> (UpdateRepositoryCache, UserDefaults) {
    let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    let suite = "Latest.Repository.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    addTeardownBlock {
      UserDefaults(suiteName: suite)?.removePersistentDomain(forName: suite)
      try? FileManager.default.removeItem(at: directory)
    }
    let cache = UpdateRepositoryCache(
      cacheURL: directory.appending(component: "catalog.json"), userDefaultsKey: "fresh",
      userDefaults: defaults)
    return (cache, defaults)
  }

  func testInvalidationAndFailedIndexWritesNeverRemoveADirectory() throws {
    let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let marker = directory.appending(component: "other-data")
    let bytes = Data("untouched".utf8)
    try bytes.write(to: marker)
    let (_, defaults) = try temporaryCatalog()
    UpdateRepositoryCache(cacheURL: directory, userDefaultsKey: "fresh", userDefaults: defaults)
      .invalidate()
    XCTAssertEqual(try Data(contentsOf: marker), bytes)
    let index = UpdateRepositoryCompactIndexCache(cacheURL: directory)
    index.store(.init(sourceData: bytes, sourceEntryCount: 0, entries: []))
    XCTAssertEqual(try Data(contentsOf: marker), bytes)
  }

  func testCacheCanBeReadFromSynchronousDefaultsNotifications() throws {
    let (cache, defaults) = try temporaryCatalog()
    let payload = Data("test".utf8)
    let observed = Mutex(Set<String>())
    let observer = NotificationCenter.default.addObserver(
      forName: UserDefaults.didChangeNotification, object: defaults, queue: nil
    ) { _ in
      if cache.cachedData() == payload, let tag = cache.validators.eTag {
        _ = observed.withLock { $0.insert(tag) }
      }
    }
    defer { NotificationCenter.default.removeObserver(observer) }
    let url = try XCTUnwrap(UpdateRepository.RemoteURL.repository.url)
    cache.store(
      payload,
      response: HTTPURLResponse(
        url: url, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "original"]))
    cache.markFresh(
      response: HTTPURLResponse(
        url: url, statusCode: 304, httpVersion: nil, headerFields: ["ETag": "revalidated"]))
    cache.invalidate()
    XCTAssertEqual(observed.withLock { $0 }, ["original", "revalidated"])
    XCTAssertNil(cache.cachedData())
  }

  func testEmptyNonAppAndPartialResponsesPreserveLastUsableHomebrewCatalog() async throws {
    let good = Data(
      #"[{"token":"original","version":"2","artifacts":[{"app":["Test.app"]}],"depends_on":{}}]"#
        .utf8)
    let partial = Data(
      #"[{"token":"partial","version":"3","artifacts":[{"app":["Test.app"]}],"depends_on":{}}]"#
        .utf8)
    let empty = Data("[]".utf8)
    let nonApp = Data(#"[{"token":"fonts","artifacts":[{"font":["one.ttf"]}]}]"#.utf8)
    let url = try XCTUnwrap(UpdateRepository.RemoteURL.repository.url)
    let index = UpdateRepositoryCompactIndexCache(cacheURL: nil)
    for (status, body) in [(200, empty), (200, nonApp), (206, partial)] {
      let (cache, defaults) = try temporaryCatalog()
      cache.store(good)
      defaults.removeObject(forKey: "fresh")
      let source = RepositoryDataSource { _, _ in
        (body, HTTPURLResponse(url: url, statusCode: status, httpVersion: nil, headerFields: nil)!)
      }
      let response = await source.load(.repository, cache: cache) {
        UpdateRepository.parse($0, compactCache: index)
      }
      XCTAssertEqual(response?.value.map(\.token), ["original"])
      XCTAssertEqual(response?.expiresAt, .distantPast)
      XCTAssertEqual(cache.cachedData(allowExpired: true), good)
    }
  }

  func testHomebrewLookupSelectsUpdaterAndPreservesCompatibilityAndNotes() async throws {
    for (id, token, builtIn) in [
      ("com.tdesktop.Telegram", "telegram-desktop", true),
      ("com.tdesktop.Telegram", "telegram@beta", false),
      ("com.example.app", "example", false),
    ] {
      let app = catalogApp(id)
      let entry = try homebrewEntry(token: token, bundleIdentifier: id)
      let repository = UpdateRepositoryReuseCache {
        .init(entries: [entry], unsupportedBundleIdentifiers: [], expiresAt: .distantFuture)
      }.repository()
      let update = try await UpdateCheckCoordinator.check(app, repository: repository)
      XCTAssertTrue(update.app === app)
      XCTAssertEqual(update.source, builtIn ? .directDownload : .homebrew)
      XCTAssertTrue(update.updateAvailable)
      XCTAssertEqual(update.usesBuiltInUpdater, builtIn)
      XCTAssertEqual(update.externalUpdaterName, builtIn ? nil : app.name)
      XCTAssertNotNil(update.releaseNotes)
    }
    let future = try JSONDecoder().decode(
      UpdateRepository.Entry.self,
      from: Data(
        #"""
        {"token":"test","version":"99.0","artifacts":[{"app":["Example App.app"]}],
         "depends_on":{"macos":{">=":["101.1"]}}}
        """#.utf8))
    let repository = UpdateRepositoryReuseCache {
      .init(entries: [future], unsupportedBundleIdentifiers: [], expiresAt: .distantFuture)
    }.repository()
    let update = try await UpdateCheckCoordinator.check(
      catalogApp("future"), repository: repository)
    XCTAssertEqual(update.minimumOSVersion?.majorVersion, 101)
    XCTAssertFalse(update.updateAvailable)
  }

  func testHomebrewLookupDoesNotOfferMissingAmbiguousOrExcludedUpdates() async throws {
    let id = "com.example.app"
    let entry = try homebrewEntry(token: "abc", bundleIdentifier: id)
    let other = try homebrewEntry(token: "def", bundleIdentifier: id)
    for (bundleID, entries, excluded) in [
      (id, [], false), (id, [entry, other], false), (id, [entry], true),
      ("com.openai.codex", [entry], false),
    ] {
      let repository = UpdateRepositoryReuseCache {
        .init(
          entries: entries, unsupportedBundleIdentifiers: excluded ? [bundleID] : [],
          expiresAt: .distantFuture)
      }.repository()
      do {
        _ = try await UpdateCheckCoordinator.check(catalogApp(bundleID), repository: repository)
        XCTFail("Invalid catalog match for \(bundleID)")
      } catch LatestError.updateInfoUnavailable {}
    }
  }

  @MainActor
  func testCancellingHomebrewCheckDoesNotBecomeAMissingUpdateOrCancelSharedLoad() async throws {
    let app = catalogApp("com.example.app")
    let entry = try homebrewEntry(token: "example", bundleIdentifier: app.bundleIdentifier)
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let repository = UpdateRepositoryReuseCache {
      for await _ in gate.stream { break }
      return .init(entries: [entry], unsupportedBundleIdentifiers: [], expiresAt: .distantFuture)
    }.repository()
    let started = expectation(description: "Checker started")
    let request = Task {
      started.fulfill()
      return try await UpdateCheckCoordinator.check(app, repository: repository)
    }
    await fulfillment(of: [started], timeout: 2)
    request.cancel()
    do {
      _ = try await request.value
      XCTFail("Cancelled lookup returned an update")
    } catch is CancellationError {}
    gate.continuation.finish()
    let next = try await UpdateCheckCoordinator.check(app, repository: repository)
    XCTAssertTrue(next.updateAvailable)
  }

  private func catalogApp(_ identifier: String) -> App.Bundle {
    App.Bundle(
      version: Version(versionNumber: "0.9", buildNumber: nil), name: "Example App",
      bundleIdentifier: identifier,
      fileURL: FileManager.default.temporaryDirectory.appending(component: "Example App.app"),
      source: .none, modificationDate: .distantPast)
  }

  func testRevalidationReusesOnlyTheRemainingLifetimeAndRetriesOfflineResults() async throws {
    let (cache, defaults) = try temporaryCatalog()
    let bytes = Data("[]".utf8)
    let endpoint = try XCTUnwrap(UpdateRepository.RemoteURL.repository.url)
    cache.store(
      bytes,
      response: HTTPURLResponse(
        url: endpoint, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "v1"]))
    let requests = Mutex(0)
    let source = RepositoryDataSource { request, _ in
      XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "v1")
      let count = requests.withLock {
        $0 += 1
        return $0
      }
      if count == 1 { throw URLError(.notConnectedToInternet) }
      return (
        Data(),
        HTTPURLResponse(
          url: endpoint, statusCode: 304, httpVersion: nil, headerFields: ["ETag": "v2"])!
      )
    }
    let timestamp = Date.timeIntervalSinceReferenceDate
    defaults.set(timestamp - 3_550, forKey: "fresh")
    let warm = await source.load(.repository, cache: cache) { $0 }
    XCTAssertEqual(warm?.expiresAt, Date(timeIntervalSinceReferenceDate: timestamp + 50))
    XCTAssertEqual(requests.withLock { $0 }, 0)
    defaults.set(timestamp - 3_700, forKey: "fresh")
    let offline = await source.load(.repository, cache: cache) { $0 }
    XCTAssertEqual(offline?.value, bytes)
    XCTAssertEqual(offline?.expiresAt, .distantPast)
    XCTAssertNil(cache.cachedData())
    let recovered = await source.load(.repository, cache: cache) { $0 }
    XCTAssertEqual(recovered?.value, bytes)
    XCTAssertGreaterThan(try XCTUnwrap(recovered?.expiresAt), Date(timeIntervalSinceNow: 3_500))
    XCTAssertEqual(requests.withLock { $0 }, 2)
    XCTAssertEqual(cache.validators.eTag, "v2")
    cache.store(bytes)
    XCTAssertNil(cache.validators.eTag)
  }

  func testTruncatedResponseNeverReplacesUsableCatalog() async throws {
    let (cache, defaults) = try temporaryCatalog()
    let endpoint = try XCTUnwrap(UpdateRepository.RemoteURL.repository.url)
    let data = Data("[1,2,3]".utf8)
    cache.store(
      data,
      response: HTTPURLResponse(
        url: endpoint, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "good"]))
    defaults.removeObject(forKey: "fresh")
    let source = RepositoryDataSource { request, _ in
      XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "good")
      return (
        Data("[1,".utf8),
        HTTPURLResponse(
          url: endpoint, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "broken"])!
      )
    }
    let result = await source.load(.repository, cache: cache) {
      try? JSONDecoder().decode([Int].self, from: $0)
    }
    XCTAssertEqual(result?.value, [1, 2, 3])
    XCTAssertEqual(result?.expiresAt, .distantPast)
    XCTAssertEqual(cache.cachedData(allowExpired: true), data)
    XCTAssertEqual(cache.validators.eTag, "good")
  }

  func testCorruptCatalogRetriesWithoutValidatorsEvenIfServerRespondsNotModified() async throws {
    for expired in [false, true] {
      let (cache, defaults) = try temporaryCatalog()
      let endpoint = try XCTUnwrap(UpdateRepository.RemoteURL.repository.url)
      cache.store(
        Data("[1,".utf8),
        response: HTTPURLResponse(
          url: endpoint, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "corrupt"]))
      if expired { defaults.removeObject(forKey: "fresh") }
      let requests = Mutex(0)
      let source = RepositoryDataSource { request, _ in
        let count = requests.withLock {
          $0 += 1
          return $0
        }
        if expired && count == 1 {
          XCTAssertEqual(request.value(forHTTPHeaderField: "If-None-Match"), "corrupt")
          return (
            Data(),
            HTTPURLResponse(url: endpoint, statusCode: 304, httpVersion: nil, headerFields: nil)!
          )
        }
        XCTAssertNil(request.value(forHTTPHeaderField: "If-None-Match"))
        return (
          Data("[42]".utf8),
          HTTPURLResponse(
            url: endpoint, statusCode: 200, httpVersion: nil, headerFields: ["ETag": "good"])!
        )
      }
      let result = await source.load(.repository, cache: cache) {
        try? JSONDecoder().decode([Int].self, from: $0)
      }
      XCTAssertEqual(result?.value, [42])
      XCTAssertEqual(result?.expiresAt, cache.expirationDate)
      XCTAssertEqual(cache.validators.eTag, "good")
      XCTAssertEqual(requests.withLock { $0 }, expired ? 2 : 1)
    }
  }

  func testRepositoryCoalescesLoadsAndExpiresAtTheSourceDeadline() async throws {
    let bundle = App.Bundle(
      version: Version(versionNumber: "1", buildNumber: nil), name: "Example App",
      bundleIdentifier: "com.example.app", fileURL: URL(filePath: "/tmp/Example App.app"),
      source: .none, modificationDate: .distantPast)
    let entry = try homebrewEntry(token: "example", bundleIdentifier: bundle.bundleIdentifier)
    let expiry = Date(timeIntervalSinceNow: 60)
    let gate = AsyncStream<Void>.makeStream()
    defer { gate.continuation.finish() }
    let loads = Mutex(0)
    let cache = UpdateRepositoryReuseCache {
      loads.withLock { $0 += 1 }
      for await _ in gate.stream { break }
      return .init(entries: [entry], unsupportedBundleIdentifiers: [], expiresAt: expiry)
    }
    let first = cache.repository()
    XCTAssertTrue(first === cache.repository(at: expiry))
    let reader = Task { await first.entry(for: bundle) }
    reader.cancel()
    gate.continuation.finish()
    let cancelled = await reader.value
    XCTAssertNil(cancelled)
    let loaded = await first.entry(for: bundle)
    XCTAssertEqual(loaded?.token, "example")
    XCTAssertTrue(first === cache.repository(at: expiry.addingTimeInterval(-1)))
    XCTAssertFalse(first === cache.repository(at: expiry))
    let second = await cache.repository().entry(for: bundle)
    XCTAssertEqual(second?.token, "example")
    XCTAssertEqual(loads.withLock { $0 }, 2)
  }

  func testCompactCacheRejectsChangedSameLengthAndDamagedCatalogs() throws {
    let path = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: path) }
    let index = UpdateRepositoryCompactIndexCache(cacheURL: path)
    let bytes = Data("[1]".utf8)
    let entry = try homebrewEntry(token: "example", bundleIdentifier: "id")
    index.store(.init(sourceData: bytes, sourceEntryCount: 1, entries: [entry]))
    XCTAssertEqual(index.load(matching: bytes)?.entries.first?.token, "example")
    XCTAssertNil(index.load(matching: Data("[2]".utf8)))
    XCTAssertNil(index.load(matching: Data("[]".utf8)))
    try Data("bplist00".utf8).write(to: path)
    XCTAssertNil(index.load(matching: bytes))
  }

  func testCompactCacheRoundTripsUnicodeOptionalsAndMatchingRequirements() throws {
    let source = Data(
      #"""
      [{"token":"sample","version":"12.4,201","homepage":"","desc":"雪🖊\u0000Café",
        "artifacts":[{"app":["One.app","写真.app"]},{"uninstall":[{"quit":["two","one"]}]}],
        "depends_on":{"macos":{">=":["13.2.1"]}}},
       {"token":"pkg","version":"latest","url":"https://example.org/pkg","name":["Example"],
        "artifacts":[{"uninstall":[{"pkgutil":"example"}]}],"depends_on":{}}]
      """#.utf8)
    let entries = try JSONDecoder().decode([UpdateRepository.Entry].self, from: source)
    let index = UpdateRepositoryCompactIndex(
      sourceData: source, sourceEntryCount: entries.count, entries: entries)
    let decoded = try PropertyListDecoder().decode(
      UpdateRepositoryCompactIndex.self, from: PropertyListEncoder().encode(index))
    XCTAssertEqual(decoded.entries.map(\.compactRecord), entries.map(\.compactRecord))
    XCTAssertEqual(decoded.entries.map(\.requiresBundleIdentifierMatch), [false, true])
    XCTAssertEqual(decoded.entries.first?.compactRecord.minimumOSVersion, [13, 2, 1])
  }

  func testCompactCacheRejectsObsoleteAndTruncatedRecordsWithoutPartialResults() throws {
    let entry = try homebrewEntry(token: "example", bundleIdentifier: "id")
    let source = Data("[1]".utf8)
    let index = UpdateRepositoryCompactIndex(
      sourceData: source, sourceEntryCount: 1, entries: [entry])
    let data = try PropertyListEncoder().encode(index)
    let contents = try XCTUnwrap(
      PropertyListSerialization.propertyList(from: data, format: nil) as? [String: Any])
    let records = try XCTUnwrap(contents["records"] as? Data)
    func assertRejected(_ updates: [String: Any]) throws {
      let plist = contents.merging(updates) { _, replacement in replacement }
      let data = try PropertyListSerialization.data(
        fromPropertyList: plist, format: .binary, options: 0)
      XCTAssertThrowsError(
        try PropertyListDecoder().decode(
          UpdateRepositoryCompactIndex.self, from: data, configuration: source))
    }
    try assertRejected(["schemaVersion": 2])
    try assertRejected(["recordsDigest": Data()])
    try assertRejected(["sourceEntryCount": 0])
    var hugeCount = records
    hugeCount.replaceSubrange(0..<4, with: [255, 255, 255, 255])
    var invalidUTF8 = records
    invalidUTF8[8] = 0xff
    for damaged in [hugeCount, invalidUTF8, records + Data([0])]
      + (0..<records.count).map({ Data(records.prefix($0)) })
    {
      try assertRejected(["records": damaged, "recordsDigest": Data(SHA256.hash(data: damaged))])
    }
  }

  func testArtifactDecodingPreservesMultipleTargetsAndIgnoresUnknownEntries() throws {
    let json = """
      {"token":"example","version":"1.0","depends_on":{},"artifacts":[
        null, "unknown", {"app":["Example.app", {"target":"Renamed.app"}]},
        {"uninstall":[{"quit":["one","two"],"pkgutil":"three","delete":"/tmp/Other.app"}]},
        {"zap":[{"delete":"~/Library/Preferences/foo.plist"}]}, {"font":["unused.ttf"]}
      ]}
      """
    let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: Data(json.utf8))
    XCTAssertEqual(entry.names, ["Example.app", "Renamed.app", "Other.app"])
    XCTAssertEqual(entry.bundleIdentifiers, ["one", "two", "three", "foo", "foo.plist"])
  }

  func testCatalogDecodingPreservesOrderAcrossBatchesAndRejectsTruncation() throws {
    let padding = String(repeating: "x", count: 20_000)
    // Large casks can span several target slices, including multibyte characters.
    let oversized = String(repeating: "大", count: 145_000)
    let records = (0..<128).map { index in
      """
      {"token":"test-\(index)","version":"1.\(index)","depends_on":{},"artifacts":[{"app":["Café \(index).app"]}],"padding":"\(index == 38 ? oversized : padding)"}
      """
    }
    let export = "[\n  " + records.joined(separator: ",\n  ") + "\n]"
    let source = Data(export.utf8)
    let expected = try JSONDecoder().decode([UpdateRepository.Entry].self, from: source).map(
      \.compactRecord)
    XCTAssertEqual(try UpdateRepository.decodeCatalog(source).map(\.compactRecord), expected)
    let shifted = (Data([0]) + source).dropFirst()
    XCTAssertEqual(try UpdateRepository.decodeCatalog(shifted).map(\.compactRecord), expected)
    let singleLine = Data(("[" + records.joined(separator: ",") + "]").utf8)
    XCTAssertEqual(try UpdateRepository.decodeCatalog(singleLine).map(\.compactRecord), expected)
    XCTAssertThrowsError(try UpdateRepository.decodeCatalog(source.dropLast()))
    var broken = records
    broken[76] = #"{"token":"missing-artifacts"}"#
    XCTAssertThrowsError(
      try UpdateRepository.decodeCatalog(
        Data(("[" + broken.joined(separator: ",\n  ") + "]").utf8)))
  }

  func testNestedArraySeparatorsCannotDropCasks() throws {
    let padding = String(repeating: "x", count: 610_000)
    let json = """
      [{"token":"one","artifacts":[{"app":["One.app"]}],"version":"1","depends_on":{},
      "other":[{"text":"\(padding)"},
        {"text":"\(padding.dropFirst(100_000))"}]},{"token":"two","artifacts":[{"font":["Font.ttf"]}]}]
      """
    XCTAssertEqual(
      try UpdateRepository.decodeCatalog(Data(json.utf8)).map(\.token), ["one", "two"])
  }

  func testCleanupPathIdentifiersMatchFoundationForAmbiguousExtensions() throws {
    let paths = [
      "~/Library/Preferences/com.example.Editor.plist", "/tmp/.hidden", "no-extension",
      "com.example.App.savedState", "/Users/example/Example. App", "名字.文件",
      "dir.ext/trailing.plist/", "app.foo...plist", "/tmp/.foo.bar", "folder.app/no-extension",
    ]
    let identifiers = paths.flatMap { path -> [String] in
      let item = path as NSString
      guard !item.pathExtension.isEmpty else { return [] }
      return [item.lastPathComponent, (item.lastPathComponent as NSString).deletingPathExtension]
    }
    let json = try JSONSerialization.data(
      withJSONObject: [
        "token": "test", "version": "1", "depends_on": [:],
        "artifacts": [["app": ["App.app"]], ["zap": [["trash": paths]]]],
      ] as [String: Any])
    let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: json)
    XCTAssertEqual(entry.bundleIdentifiers, Set(identifiers))
  }

  func testGhosttyUsesItsOfficialStableSparkleFeed() {
    XCTAssertEqual(
      SparkleFeed.feedURL(
        from: [:], bundleIdentifier: "com.mitchellh.ghostty",
        bundleURL: URL(fileURLWithPath: "/Applications/Ghostty.app"))?.absoluteString,
      "https://release.files.ghostty.org/appcast.xml")
  }

  func testRenamedCodexAppDoesNotMatchConsumerChatGPTCask() {
    XCTAssertTrue(UpdateRepository.isLocallyExcludedFromHomebrewMatching("com.openai.codex"))
    XCTAssertFalse(UpdateRepository.isLocallyExcludedFromHomebrewMatching("com.openai.chat"))
  }

  func testRenamedCodexAppUsesItsOfficialSparkleFeed() {
    let feedURL = SparkleFeed.feedURL(
      from: [:],
      bundleIdentifier: "com.openai.codex",
      bundleURL: URL(fileURLWithPath: "/Applications/ChatGPT.app", isDirectory: true)
    )

    XCTAssertEqual(
      feedURL?.absoluteString,
      "https://persistent.oaistatic.com/codex-app-prod/appcast.xml"
    )
  }
  func testHomebrewCaskEntryUsesImmediateFallbackWithoutGuessingHomepagePaths() throws {
    let json = """
      {
      \t"token": "example-app",
      \t"version": "2.4.1",
      \t"name": ["Example App"],
      \t"desc": "Notes, tasks & reminders",
      \t"homepage": "https://example.com/",
      \t"depends_on": {
      \t\t"macos": {
      \t\t\t">=": ["13.0"]
      \t\t}
      \t},
      \t"artifacts": [
      \t\t{
      \t\t\t"app": ["Example App.app"]
      \t\t}
      \t]
      }
      """
    let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: Data(json.utf8))

    guard case .genericMetadata(let fallbackHTML) = entry.releaseNotes else {
      return XCTFail("Expected separately classified Homebrew metadata")
    }

    XCTAssertTrue(fallbackHTML.contains("Example App 2.4.1"))
    XCTAssertTrue(fallbackHTML.contains("Notes, tasks &amp; reminders"))
    XCTAssertTrue(fallbackHTML.contains("https://example.com/"))
    XCTAssertFalse(fallbackHTML.contains("https://example.com/changelog"))
  }

  func testHomebrewCaskEntryDerivesGitHubReleaseNotesFromDownloadURL() throws {
    let json = """
      {
      \t"token": "eqmac",
      \t"version": "1.8.15",
      \t"name": ["eqMac"],
      \t"homepage": "https://eqmac.app/",
      \t"url": "https://github.com/bitgapp/eqMac/releases/download/v1.8.15/eqMac.dmg",
      \t"artifacts": [
      \t\t{
      \t\t\t"app": ["eqMac.app"]
      \t\t}
      \t],
      \t"depends_on": {
      \t\t"macos": {}
      \t}
      }
      """
    let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: Data(json.utf8))

    guard case .githubRelease(let apiURL, let fallbackHTML) = entry.releaseNotes else {
      return XCTFail("Expected GitHub release notes")
    }

    XCTAssertEqual(
      apiURL.absoluteString, "https://api.github.com/repos/bitgapp/eqMac/releases/tags/v1.8.15")
    XCTAssertNil(fallbackHTML)
  }

  func testHomebrewGitHubReleaseKeepsNestedTagsAndLiteralRepositoryNames() throws {
    for (url, expected) in [
      (
        "https://github.com/team/app/releases/download/desktop/v1.2/App.zip",
        "app/releases/tags/desktop%2Fv1.2"
      ),
      (
        "https://github.com/team/app/releases/download/desktop%2Fv1%232/App.zip",
        "app/releases/tags/desktop%2Fv1%232"
      ),
      (
        "https://github.com/team/app/releases/download/v2%3Fpreview/App.zip",
        "app/releases/tags/v2%3Fpreview"
      ),
      ("https://example.com/download.zip", "demo.github.io/releases/latest"),
    ] {
      let json = """
        {"token":"example-test","version":"1.2","depends_on":{},"artifacts":[{"app":["Demo.app"]}],
         "url":"\(url)","homepage":"https://github.com/team/demo.github.io.git"}
        """
      let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: Data(json.utf8))
      guard case .githubRelease(let apiURL, _) = entry.releaseNotes else {
        return XCTFail("Expected GitHub release notes")
      }
      XCTAssertEqual(apiURL.absoluteString, "https://api.github.com/repos/team/" + expected)
      XCTAssertNil(apiURL.fragment)
      XCTAssertNil(apiURL.query)
    }
  }

  func testHomebrewCaskEntryDerivesLatestGitHubReleaseFromLatestDownloadURL() throws {
    let json = """
      {
      \t"token": "example-app",
      \t"version": "2.4.1",
      \t"name": ["Example App"],
      \t"homepage": "https://example.com/",
      \t"url": "https://github.com/example/example-app/releases/latest/download/Example.zip",
      \t"artifacts": [{ "app": ["Example App.app"] }],
      \t"depends_on": { "macos": {} }
      }
      """
    let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: Data(json.utf8))

    guard case .githubRelease(let apiURL, _) = entry.releaseNotes else {
      return XCTFail("Expected GitHub release notes")
    }

    XCTAssertEqual(
      apiURL.absoluteString, "https://api.github.com/repos/example/example-app/releases/latest")
    XCTAssertEqual(
      ReleaseNotesRemote.githubReleaseWebURL(fromAPIURL: apiURL)?.absoluteString,
      "https://github.com/example/example-app/releases/latest"
    )
  }

  func testHomebrewCaskEntryDerivesLatestGitHubReleaseFromRepositoryHomepage() throws {
    let json = """
      {
      \t"token": "example-app",
      \t"version": "2.4.1",
      \t"name": ["Example App"],
      \t"homepage": "https://github.com/example/example-app/",
      \t"url": "https://downloads.example.com/Example.zip",
      \t"artifacts": [{ "app": ["Example App.app"] }],
      \t"depends_on": { "macos": {} }
      }
      """
    let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: Data(json.utf8))

    guard case .githubRelease(let apiURL, _) = entry.releaseNotes else {
      return XCTFail("Expected GitHub release notes")
    }

    XCTAssertEqual(
      apiURL.absoluteString, "https://api.github.com/repos/example/example-app/releases/latest")
  }

  func testHomebrewNonAppCaskDoesNotConstructReleaseNotes() throws {
    let json = """
      {
      \t"token": "example-font",
      \t"version": { "unexpected": true },
      \t"name": ["Example Font"],
      \t"homepage": 42,
      \t"artifacts": [{ "font": ["Example.ttf"] }],
      \t"depends_on": "not-app-metadata"
      }
      """
    let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: Data(json.utf8))

    XCTAssertTrue(entry.names.isEmpty)
    XCTAssertTrue(entry.version.isEmpty)
    XCTAssertNil(entry.releaseNotes)
  }

  func testHomebrewCaskEntryUsesKnownReleaseNotesCatalogBeforeHomepageGuesses() throws {
    let json = """
      {
      \t"token": "1password",
      \t"version": "8.12.22",
      \t"name": ["1Password"],
      \t"desc": "Password manager",
      \t"homepage": "https://1password.com/",
      \t"url": "https://downloads.1password.com/mac/1Password.zip",
      \t"artifacts": [
      \t\t{
      \t\t\t"app": ["1Password.app"]
      \t\t}
      \t],
      \t"depends_on": {
      \t\t"macos": {}
      \t}
      }
      """
    let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: Data(json.utf8))

    guard
      case .changelog(let urls, let versionPrefix, let allowsLatestFallback, let fallbackHTML) =
        entry.releaseNotes
    else {
      return XCTFail("Expected catalog changelog release notes")
    }

    XCTAssertEqual(urls, [URL(string: "https://releases.1password.com/mac/stable/")!])
    XCTAssertEqual(versionPrefix, "8.12.22")
    XCTAssertFalse(allowsLatestFallback)
    XCTAssertNil(fallbackHTML)
  }
  func testHomebrewCaskEntryUsesObsidianCatalogBeforeGitHubDownloadURL() throws {
    let json = """
      {
      \t"token": "obsidian",
      \t"version": "1.12.7",
      \t"name": ["Obsidian"],
      \t"desc": "Knowledge base",
      \t"homepage": "https://obsidian.md/",
      \t"url": "https://github.com/obsidianmd/obsidian-releases/releases/download/v1.12.7/Obsidian-1.12.7.dmg",
      \t"artifacts": [
      \t\t{
      \t\t\t"app": ["Obsidian.app"]
      \t\t}
      \t],
      \t"depends_on": {
      \t\t"macos": {}
      \t}
      }
      """
    let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: Data(json.utf8))

    guard case .changelog(let urls, let versionPrefix, _, _) = entry.releaseNotes else {
      return XCTFail("Expected catalog changelog release notes")
    }

    XCTAssertEqual(urls, [URL(string: "https://obsidian.md/changelog/")!])
    XCTAssertEqual(versionPrefix, "1.12.7")
  }

  func testHomebrewCaskEntryUsesCursorChangelogSource() throws {
    let json = """
      {
      \t"token": "cursor",
      \t"version": "3.4.16,abcdef",
      \t"name": ["Cursor"],
      \t"homepage": "https://www.cursor.com/",
      \t"url": "https://downloads.cursor.com/production/abcdef/darwin/arm64/Cursor-darwin-arm64.zip",
      \t"artifacts": [
      \t\t{
      \t\t\t"app": ["Cursor.app"]
      \t\t}
      \t],
      \t"depends_on": {
      \t\t"macos": {}
      \t}
      }
      """
    let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: Data(json.utf8))

    guard
      case .changelog(let urls, let versionPrefix, let allowsLatestFallback, _) = entry.releaseNotes
    else {
      return XCTFail("Expected changelog release notes")
    }

    XCTAssertEqual(versionPrefix, "3.4")
    XCTAssertTrue(allowsLatestFallback)
    XCTAssertEqual(urls, [URL(string: "https://cursor.com/changelog")!])
  }

  func testHomebrewCaskEntryUsesExactZedStableReleasePage() throws {
    let json = """
      {
      \t"token": "zed",
      \t"version": "1.4.4",
      \t"name": ["Zed"],
      \t"homepage": "https://zed.dev/",
      \t"url": "https://zed.dev/api/releases/stable/1.4.4/Zed-aarch64.dmg",
      \t"artifacts": [
      \t\t{
      \t\t\t"app": ["Zed.app"]
      \t\t}
      \t],
      \t"depends_on": {
      \t\t"macos": {}
      \t}
      }
      """
    let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: Data(json.utf8))

    guard
      case .changelog(let urls, let versionPrefix, let allowsLatestFallback, _) = entry.releaseNotes
    else {
      return XCTFail("Expected changelog release notes")
    }

    XCTAssertEqual(versionPrefix, "1.4.4")
    XCTAssertFalse(allowsLatestFallback)
    XCTAssertEqual(urls, [URL(string: "https://zed.dev/releases/stable/1.4.4")!])
  }

  func testHomebrewCaskEntryUsesExactZedPreviewReleasePage() throws {
    let json = """
      {
      \t"token": "zed@preview",
      \t"version": "1.4.5",
      \t"name": ["Zed Preview"],
      \t"homepage": "https://zed.dev/",
      \t"url": "https://zed.dev/api/releases/preview/1.4.5/Zed-aarch64.dmg",
      \t"artifacts": [
      \t\t{
      \t\t\t"app": ["Zed Preview.app"]
      \t\t}
      \t],
      \t"depends_on": {
      \t\t"macos": {}
      \t}
      }
      """
    let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: Data(json.utf8))

    guard
      case .changelog(let urls, let versionPrefix, let allowsLatestFallback, _) = entry.releaseNotes
    else {
      return XCTFail("Expected changelog release notes")
    }

    XCTAssertEqual(versionPrefix, "1.4.5")
    XCTAssertFalse(allowsLatestFallback)
    XCTAssertEqual(urls, [URL(string: "https://zed.dev/releases/preview/1.4.5")!])
  }

  func testHomebrewCaskEntryProvidesFallbackReleaseNotesWhenNoChangelogExists() throws {
    let json = """
      {
      \t"token": "example-vpn",
      \t"version": "14.1.1.13156",
      \t"name": ["ExampleVPN"],
      \t"desc": "VPN client for secure & private internet access",
      \t"artifacts": [
      \t\t{
      \t\t\t"uninstall": [
      \t\t\t\t{
      \t\t\t\t\t"quit": "com.example.vpn",
      \t\t\t\t\t"delete": "/Applications/ExampleVPN.app"
      \t\t\t\t}
      \t\t\t]
      \t\t}
      \t],
      \t"depends_on": {
      \t\t"macos": {}
      \t}
      }
      """
    let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: Data(json.utf8))

    guard case .genericMetadata(let html) = entry.releaseNotes else {
      return XCTFail("Expected separately classified Homebrew metadata")
    }

    XCTAssertTrue(html.contains("ExampleVPN 14.1.1.13156"))
    XCTAssertTrue(html.contains("secure &amp; private"))
  }

  func testHomebrewCaskEntryKeepsBundleIdentifiersWhenAppArtifactExists() throws {
    let json = """
      {
      \t"token": "example-app",
      \t"version": "2.4.1",
      \t"artifacts": [
      \t\t{
      \t\t\t"app": ["Example App.app"]
      \t\t},
      \t\t{
      \t\t\t"zap": [
      \t\t\t\t{
      \t\t\t\t\t"trash": [
      \t\t\t\t\t\t"~/Library/Preferences/com.example.app.plist"
      \t\t\t\t\t],
      \t\t\t\t\t"delete": [
      \t\t\t\t\t\t"~/Library/Application Support/com.example.helper"
      \t\t\t\t\t]
      \t\t\t\t}
      \t\t\t]
      \t\t}
      \t],
      \t"depends_on": {
      \t\t"macos": {}
      \t}
      }
      """
    let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: Data(json.utf8))

    XCTAssertEqual(entry.names, ["Example App.app"])
    XCTAssertTrue(entry.bundleIdentifiers.contains("com.example.app"))
    XCTAssertTrue(entry.bundleIdentifiers.contains("com.example.helper"))
    XCTAssertFalse(entry.requiresBundleIdentifierMatch)
  }

  func testHomebrewCaskEntryUsesNameStanzaForPkgInstalledApps() throws {
    let json = """
      {
      \t"token": "garmin-express",
      \t"name": ["Garmin Express"],
      \t"version": "7.28.0",
      \t"artifacts": [
      \t\t{
      \t\t\t"uninstall": [
      \t\t\t\t{
      \t\t\t\t\t"quit": ["com.garmin.renu.client"]
      \t\t\t\t}
      \t\t\t]
      \t\t},
      \t\t{
      \t\t\t"pkg": ["Install Garmin Express.pkg"]
      \t\t}
      \t],
      \t"depends_on": {
      \t\t"macos": {}
      \t}
      }
      """
    let entry = try JSONDecoder().decode(UpdateRepository.Entry.self, from: Data(json.utf8))

    XCTAssertEqual(entry.names, ["Garmin Express.app"])
    XCTAssertEqual(entry.bundleIdentifiers, ["com.garmin.renu.client"])
    XCTAssertTrue(entry.requiresBundleIdentifierMatch)
  }

  func testHomebrewRepositoryPrefersStableCaskAfterIdentifierMatch() throws {
    let stable = try homebrewEntry(
      token: "telegram-desktop", bundleIdentifier: "com.tdesktop.Telegram")
    let beta = try homebrewEntry(
      token: "telegram-desktop@beta", bundleIdentifier: "com.tdesktop.Telegram")
    let other = try homebrewEntry(token: "telegram", bundleIdentifier: "ru.keepcoder.Telegram")

    let entry = UpdateRepository.preferredEntry(
      from: [other, stable, beta], for: "com.tdesktop.Telegram")

    XCTAssertEqual(entry?.token, "telegram-desktop")
  }

  func testAmbiguousMatchesNeverFallBackToAnUnrelatedIdentifier() throws {
    let first = try homebrewEntry(token: "long", bundleIdentifier: "installed")
    let second = try homebrewEntry(token: "even", bundleIdentifier: "installed")
    let beta = try homebrewEntry(token: "one@beta", bundleIdentifier: "installed")
    let other = try homebrewEntry(token: "a", bundleIdentifier: "other")
    let short = try homebrewEntry(token: "app", bundleIdentifier: "installed")
    XCTAssertNil(UpdateRepository.preferredEntry(from: [other, first, second], for: "installed"))
    XCTAssertNil(UpdateRepository.preferredEntry(from: [first, second, other], for: "installed"))
    XCTAssertEqual(
      UpdateRepository.preferredEntry(from: [other, first, second, short], for: "installed")?.token,
      "app")
    XCTAssertEqual(
      UpdateRepository.preferredEntry(from: [other, beta], for: "installed")?.token, "one@beta")
    XCTAssertEqual(
      UpdateRepository.preferredEntry(from: [first, other], for: "unmatched")?.token, "a")

    let package = try JSONDecoder().decode(
      UpdateRepository.Entry.self,
      from: Data(
        #"""
        {"token":"pkg","name":["Example"],"version":"1","depends_on":{},
         "artifacts":[{"uninstall":[{"pkgutil":"installed"}]}]}
        """#.utf8))
    XCTAssertNil(UpdateRepository.preferredEntry(from: [package], for: "unmatched"))
    XCTAssertEqual(
      UpdateRepository.preferredEntry(from: [package, other], for: "installed")?.token, "pkg")
  }

  func testHomebrewRepositoryPrefersShortestStableCaskWhenIdentifierMatchesMultipleEntries() throws
  {
    let stable = try homebrewEntry(token: "zoom", bundleIdentifier: "us.zoom.xos")
    let admin = try homebrewEntry(token: "zoom-for-it-admins", bundleIdentifier: "us.zoom.xos")

    let entry = UpdateRepository.preferredEntry(from: [admin, stable], for: "us.zoom.xos")

    XCTAssertEqual(entry?.token, "zoom")
  }

}

private func homebrewEntry(token: String, bundleIdentifier: String) throws -> UpdateRepository.Entry
{
  let json = """
    {
    \t"token": "\(token)",
    \t"version": "1.0",
    \t"artifacts": [
    \t\t{
    \t\t\t"app": ["Example App.app"]
    \t\t},
    \t\t{
    \t\t\t"zap": [
    \t\t\t\t{
    \t\t\t\t\t"trash": [
    \t\t\t\t\t\t"~/Library/Preferences/\(bundleIdentifier).plist"
    \t\t\t\t\t]
    \t\t\t\t}
    \t\t\t]
    \t\t}
    \t],
    \t"depends_on": {
    \t\t"macos": {}
    \t}
    }
    """

  return try JSONDecoder().decode(UpdateRepository.Entry.self, from: Data(json.utf8))
}
