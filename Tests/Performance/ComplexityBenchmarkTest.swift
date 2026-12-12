//
//  ComplexityBenchmarkTest.swift
//  Latest Tests
//
//  Created by ertyoii on 31.05.26.
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-05-31.
//  Licensed under GPL-3.0; see LICENSE.md.

import Foundation
import XCTest

import class SwiftUI.NSHostingView

@testable import Latest

@MainActor
final class ComplexityBenchmarkTest: XCTestCase {
  func testRepositoryCachePreservesExpiredDataAndHTTPValidators() throws {
    let directory = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    let cacheURL = directory.appendingPathComponent("repository.json")
    let suiteName = "Latest.RepositoryCacheTests.\(UUID().uuidString)"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
    defer {
      try? FileManager.default.removeItem(at: directory)
      defaults.removePersistentDomain(forName: suiteName)
    }

    let cache = UpdateRepositoryCache(
      cacheURL: cacheURL,
      userDefaultsKey: "repository.updated",
      userDefaults: defaults
    )
    let response = try XCTUnwrap(
      HTTPURLResponse(
        url: URL(string: "https://example.com/repository.json")!,
        statusCode: 200,
        httpVersion: nil,
        headerFields: ["ETag": "\"catalog-v2\"", "Last-Modified": "Wed, 01 Jul 2026 12:00:00 GMT"]
      ))
    let payload = Data("[]".utf8)

    cache.store(payload, response: response)
    XCTAssertEqual(cache.cachedData(), payload)
    XCTAssertEqual(cache.validators.eTag, "\"catalog-v2\"")
    XCTAssertEqual(cache.validators.lastModified, "Wed, 01 Jul 2026 12:00:00 GMT")

    defaults.set(Date.timeIntervalSinceReferenceDate - 7_200, forKey: "repository.updated")
    XCTAssertNil(cache.cachedData())
    XCTAssertEqual(cache.cachedData(allowExpired: true), payload)
    let url = try XCTUnwrap(response.url)
    let conditional = cache.refreshRequest(
      for: url, staleData: cache.cachedData(allowExpired: true))
    XCTAssertEqual(conditional.value(forHTTPHeaderField: "If-None-Match"), "\"catalog-v2\"")
    XCTAssertEqual(
      conditional.value(forHTTPHeaderField: "If-Modified-Since"), "Wed, 01 Jul 2026 12:00:00 GMT")

    cache.markFresh()
    XCTAssertEqual(cache.cachedData(), payload)

    try FileManager.default.removeItem(at: cacheURL)
    let reload = cache.refreshRequest(for: url, staleData: cache.cachedData(allowExpired: true))
    XCTAssertEqual(reload.cachePolicy, .reloadIgnoringLocalCacheData)
    XCTAssertNil(reload.value(forHTTPHeaderField: "If-None-Match"))
    XCTAssertNil(reload.value(forHTTPHeaderField: "If-Modified-Since"))

    cache.invalidate()
    XCTAssertNil(cache.cachedData(allowExpired: true), "Rejected data must not remain a fallback")
    XCTAssertNil(cache.validators.eTag, "A retry must not revalidate a rejected payload")
    XCTAssertNil(cache.validators.lastModified)
    let replacement = Data("[{}]".utf8)
    cache.store(replacement, response: response)
    XCTAssertEqual(cache.cachedData(), replacement)
  }

  func testCompactRepositoryIndexRoundTripAndInvalidation() throws {
    let sourceData = try makeRepositoryData(count: 30, appArtifactCount: 18)
    let decodedEntries = try JSONDecoder().decode([UpdateRepository.Entry].self, from: sourceData)
    let appEntries = decodedEntries.filter { !$0.names.isEmpty }
    let index = UpdateRepositoryCompactIndex(
      sourceData: sourceData,
      sourceEntryCount: decodedEntries.count,
      entries: appEntries
    )

    let encoder = PropertyListEncoder()
    encoder.outputFormat = .binary
    let data = try encoder.encode(index)
    let restored = try PropertyListDecoder().decode(UpdateRepositoryCompactIndex.self, from: data)

    XCTAssertTrue(restored.matches(sourceData))
    XCTAssertEqual(restored.sourceEntryCount, decodedEntries.count)
    XCTAssertEqual(restored.entries.map(\.token), appEntries.map(\.token))
    XCTAssertEqual(restored.entries.map(\.names), appEntries.map(\.names))
    XCTAssertEqual(restored.entries.map(\.bundleIdentifiers), appEntries.map(\.bundleIdentifiers))

    var changedSourceData = sourceData
    changedSourceData.append(0)
    XCTAssertFalse(restored.matches(changedSourceData))
  }

  func testComplexityBenchmarks() async throws {
    guard FileManager.default.fileExists(atPath: Self.benchmarkFlagURL.path) else {
      throw XCTSkip("Run script/benchmark_complexity.sh to execute complexity benchmarks.")
    }

    #if DEBUG
      let configuration = "Debug"
    #else
      let configuration = "Release"
    #endif
    FileHandle.standardError.write(
      Data("BENCHMARK_CONFIGURATION configuration=\(configuration) samples=30\n".utf8))

    let settings = try isolatedAppListSettings(for: self)

    let notesConfiguration = URLSessionConfiguration.ephemeral
    notesConfiguration.protocolClasses = [BenchmarkNotesProtocol.self]
    let session = URLSession(configuration: notesConfiguration)
    defer { session.invalidateAndCancel() }
    let loader = URLSessionReleaseNotesHTTPDataLoader(session: session)
    let request = URLRequest(url: URL(string: "https://example.invalid/notes")!)
    let expectedBody = BenchmarkNotesProtocol.body
    try await benchmarkAsync("release_notes_stream_512k", iterations: 30) {
      let result = try await Self.loadNotes(loader, request, limit: expectedBody.count)
      XCTAssertEqual(result.data, expectedBody)
      return result.data.count
    }

    let dataStoreBundles = makeBundles(count: 2_000)
    let snapshotApps = makeApps(count: 1_500)
    let searchSnapshot = AppListSnapshot(
      withApps: snapshotApps, filterQuery: nil, settings: settings)
    let searchQueries = (0..<40).map { "Benchmark App \($0)" }
    let typedQuery = "Benchmark App 123"
    let typingQueries = typedQuery.indices.map { String(typedQuery[...$0]) }
    let lookupApps = Array(snapshotApps.prefix(400))
    let versionPairs = makeVersionPairs(count: 80_000)
    let releaseNotesMarkup = makeReleaseNotesMarkup(sectionCount: 300)
    let releaseNotesCacheDirectory = FileManager.default.temporaryDirectory
      .appendingPathComponent(
        "Latest-ReleaseNotes-Benchmark-\(UUID().uuidString)", isDirectory: true)
    defer { try? FileManager.default.removeItem(at: releaseNotesCacheDirectory) }
    let releaseNotesCache = ReleaseNotesPersistentCache(directoryURL: releaseNotesCacheDirectory)
    let releaseNotesCachePayload = ReleaseNotesPersistentPayload(
      richTextData: Data(repeating: 0x41, count: 4_096),
      qualityRawValue: ReleaseNotesQuality.genuine.rawValue,
      provenanceRawValue: ReleaseNotesProvenance.changelog.rawValue,
      storedAt: Date()
    )
    for index in 0..<100 {
      await releaseNotesCache.store(releaseNotesCachePayload, forKey: "benchmark-\(index)")
    }
    let repositoryCatalogData = try makeRepositoryData(count: 7_737, appArtifactCount: 4_168)
    let decodedRepositoryEntries = try JSONDecoder().decode(
      [UpdateRepository.Entry].self, from: repositoryCatalogData)
    let compactRepositoryIndex = UpdateRepositoryCompactIndex(
      sourceData: repositoryCatalogData,
      sourceEntryCount: decodedRepositoryEntries.count,
      entries: decodedRepositoryEntries.filter { !$0.names.isEmpty }
    )
    let compactIndexEncoder = PropertyListEncoder()
    compactIndexEncoder.outputFormat = .binary
    let compactRepositoryData = try compactIndexEncoder.encode(compactRepositoryIndex)
    let repositoryEntries = try makeRepositoryEntries(count: 3_000)
    let repositoryCandidateGroups = makeRepositoryCandidateGroups(from: repositoryEntries)
    let bundleCollectionRoot = try makeBundleCollectionRoot(
      appCount: 250, fillerDirectoryCount: 250)
    defer { try? FileManager.default.removeItem(at: bundleCollectionRoot) }
    let compactCache = UpdateRepositoryCompactIndexCache(
      cacheURL: bundleCollectionRoot.appendingPathComponent("compact.plist"))
    compactCache.store(compactRepositoryIndex)
    var changedCatalog = repositoryCatalogData
    changedCatalog.append(0x20)
    var sameSizeCatalog = repositoryCatalogData
    let description = try XCTUnwrap(sameSizeCatalog.range(of: Data("Repository benchmark".utf8)))
    sameSizeCatalog[description.lowerBound] = UInt8(ascii: "r")
    XCTAssertEqual(compactCache.load(matching: repositoryCatalogData)?.entries.count, 4_168)
    XCTAssertNil(compactCache.load(matching: changedCatalog))

    benchmark("update_repository_changed_catalog_cache_miss", iterations: 30) {
      compactCache.load(matching: changedCatalog) == nil ? 1 : 0
    }

    benchmark("update_repository_same_size_catalog_cache_miss", iterations: 30) {
      compactCache.load(matching: sameSizeCatalog) == nil ? 1 : 0
    }

    benchmark("update_repository_warm_catalog_load", iterations: 30) {
      compactCache.load(matching: repositoryCatalogData)?.entries.count ?? 0
    }

    benchmark("app_data_store_update_batch", iterations: 30) {
      let store = AppDataStore()
      store.set(appBundles: Set(dataStoreBundles))

      var checksum = 0
      for index in stride(from: 0, to: dataStoreBundles.count, by: 2) {
        let bundle = dataStoreBundles[index]
        let remoteVersion = Version(versionNumber: "2.\(index)", buildNumber: nil)
        let app = store.set(
          .success(makeUpdate(for: bundle, remoteVersion: remoteVersion)), for: bundle)
        if app.updateAvailable {
          checksum &+= 1
        }
      }

      XCTAssertEqual(checksum, dataStoreBundles.count / 2)
      return checksum
    }

    // A fast provider finishes after discovery was displayed, with the
    // remaining providers still waiting for responses. No forced publication.
    let resultBundles = Set(dataStoreBundles.prefix(250))
    let firstBundle = dataStoreBundles[0]
    let firstResult = makeUpdate(
      for: firstBundle, remoteVersion: Version(versionNumber: "2.0", buildNumber: nil))
    await benchmarkAsync("app_data_store_first_result", iterations: 30) {
      let store = AppDataStore()
      var stream = store.updates().makeAsyncIterator()
      _ = await stream.next()
      store.beginUpdateCheck(generation: 1)
      store.set(appBundles: resultBundles)
      let discovery = await stream.next()
      XCTAssertEqual(discovery?.apps.count, resultBundles.count)
      let app = store.accept(.success(firstResult), for: firstBundle)
      let published = await stream.next()
      XCTAssertTrue(published?.apps.contains { $0 === app && $0.updateAvailable } == true)
      XCTAssertEqual(published?.checkingGeneration, 1)
      return published?.apps.count ?? 0
    }

    benchmark("app_list_snapshot_build_and_lookup", iterations: 30) {
      let snapshot = AppListSnapshot(
        withApps: snapshotApps, filterQuery: nil, settings: settings)
      var checksum = snapshot.entries.count
      for app in lookupApps {
        checksum &+= snapshot.firstIndex(of: app) ?? 0
      }
      return checksum
    }

    benchmark("app_list_checking_snapshot", iterations: 30) {
      AppListSnapshot(
        withApps: snapshotApps.reversed(), filterQuery: nil, settings: settings,
        checkingGeneration: 1
      ).entries.count
    }

    benchmark("app_list_search_refilter", iterations: 30) {
      var checksum = 0
      for query in searchQueries {
        checksum &+= searchSnapshot.refiltered(with: query).entries.count
      }
      return checksum
    }

    benchmark("app_list_search_typing", iterations: 30) {
      var current = searchSnapshot
      var checksum = 0
      for query in typingQueries {
        current = current.refiltered(with: query)
        checksum &+= current.entries.count
      }
      return checksum
    }

    // Drive the production sidebar synchronously without a window, keyboard
    // events, live providers or a run-loop delay. This measures invalidation
    // and offscreen layout work, not time to a composited frame.
    do {
      let model = UpdatesListViewModel(
        snapshot: searchSnapshot, settings: settings, appProvider: AppDataStore(),
        workspace: StubApplicationWorkspace())
      let host = NSHostingView(
        rootView: UpdatesSidebarView(
          viewModel: model, searchFocusController: SearchFocusController()))
      host.frame = CGRect(x: 0, y: 0, width: 308, height: 640)
      host.layoutSubtreeIfNeeded()
      benchmark(
        "app_list_search_offscreen", iterations: 30,
        prepare: { _ in
          model.setSearchQuery("")
          host.layoutSubtreeIfNeeded()
        }
      ) {
        var checksum = 0
        for query in typingQueries {
          model.setSearchQuery(query)
          host.layoutSubtreeIfNeeded()
          checksum &+= model.snapshot.entries.count
        }
        return checksum
      }
      XCTAssertNil(host.window)
    }

    let localizedNames = [
      "文件传输助手", "微信", "系统设置", "编辑器", "Éditeur", "Straße", "カレンダー", "Календарь", "단어장", "日历",
    ]
    let localizedApps = makeBundles(count: 1_500) { index in
      index < 300 ? "\(localizedNames[index % localizedNames.count]) \(index)" : "Example \(index)"
    }.map { App(bundle: $0, update: nil, isIgnored: false) }
    let localizedSnapshot = AppListSnapshot(
      withApps: localizedApps, filterQuery: nil, settings: settings)
    let queries = [
      "文件", "助手", "信", "微", "系统", "设置", "编辑", "器", "édit", "Straße", "カレン", "Кале", "단어", "日历",
      "🗂", "中文", "✦", "アプリ", "محرر", "简体",
    ]
    benchmark("app_list_search_multilingual", iterations: 30) {
      var checksum = 0
      for query in queries {
        for section in localizedSnapshot.refiltered(with: query).sections {
          checksum &+= section.apps.count
        }
      }
      return checksum
    }

    benchmark("app_list_search_full_rebuild", iterations: 30) {
      var checksum = 0
      for query in searchQueries {
        checksum &+=
          AppListSnapshot(
            withApps: snapshotApps, filterQuery: query, settings: settings
          ).entries.count
      }
      return checksum
    }

    let metadataVersions = (0..<2_000).map { "1.2.\($0)" }
    benchmark("version_metadata_parse", iterations: 30) {
      var checksum = 0
      for value in metadataVersions {
        let version = Version(
          versionNumber: VersionParser.parse(versionNumber: value),
          buildNumber: VersionParser.parse(buildNumber: value))
        checksum &+= version.versionNumber?.count ?? 0
      }
      return checksum
    }

    let vendorVersions = (0..<2_000).map { index in
      switch index % 4 {
      case 0: ("1.2.\(index)-stable.965abe", "IU-\(index)")
      case 1: ("v1.2.\(index)", "1.2/\(index)")
      case 2: ("1.2 (r\(index))", "1.2 (r\(index))")
      default: ("1.2.\(index)-rc1", "\(index)a")
      }
    }
    benchmark("version_vendor_metadata_parse", iterations: 30) {
      var checksum = 0
      for (display, build) in vendorVersions {
        let version = Version(
          versionNumber: VersionParser.parse(versionNumber: display),
          buildNumber: VersionParser.parse(buildNumber: build))
        checksum &+= version.versionNumber?.utf8.count ?? 0
        checksum &+= version.buildNumber?.utf8.count ?? 0
      }
      return checksum
    }

    let entityText = String(
      repeating: "Fixed &quot;Café&quot; &amp; &#x1F680; &#169; &lt;widget&gt;.\n", count: 1_000)
    benchmark("release_notes_entity_decode", iterations: 30) {
      ReleaseNotesMarkup.decodingHTMLEntities(in: entityText).utf8.count
    }

    let articles = (0..<200).map { index in
      """
      <article class="mac"><h2>Version 1.\(index).4</h2>
      <ul><li>Fixed a launch crash when reopening documents.</li>
      <li>Improved support for Café and 中文 in file names.</li></ul></article>
      """
    }
    let history = articles.joined(separator: "\n")
    let historyURL = URL(string: "https://example.invalid/releases")!
    benchmark("release_notes_article_selection", iterations: 30) {
      let match = ReleaseNotesMarkup.releaseContentHTML(
        fromHTML: history, version: "1.198.4", pageURL: historyURL)
      XCTAssertEqual(match, articles[198])
      return match?.utf8.count ?? 0
    }

    let links = (0..<500).map { index in
      #"<a href="/releases/\#(index)"><b>Desktop</b> v1.\#(index).4</a>"#
    }.joined(separator: "\n")
    benchmark("release_notes_link_selection", iterations: 30) {
      let match = ReleaseNotesMarkup.linkedChangelogURL(
        fromHTML: links, version: "1.498.4", pageURL: historyURL)
      return match.flatMap { Int($0.lastPathComponent) } ?? 0
    }

    await benchmarkAsync("update_progress_burst", iterations: 30) {
      let queue = UpdateQueue()
      let started = expectation(description: "Benchmark operation started")
      let operation = BenchmarkUpdateOperation(started: started)
      queue.addOperation(operation)
      await fulfillment(of: [started], timeout: 2)
      let stream = queue.stateChanges(for: operation.appIdentifier).changes
      let terminal = expectation(description: "Benchmark terminal progress")
      let observation = Task {
        for await state in stream {
          if case .error = state {
            terminal.fulfill()
            break
          }
        }
      }
      defer { observation.cancel() }
      for bytes in 0..<1_000 {
        operation.progressState = .downloading(loadedSize: Int64(bytes), totalSize: 1_000)
      }
      let progress = operation.progressState
      operation.finish(with: URLError(.cannotWriteToFile))
      await fulfillment(of: [terminal], timeout: 2)
      guard case .downloading(999, let total, _) = progress else {
        XCTFail("The last download progress was lost")
        return 0
      }
      return Int(total)
    }

    benchmark("version_comparison_repeated_parse", iterations: 30) {
      var checksum = 0
      for pair in versionPairs {
        if pair.local.comparisonForUpdate(to: pair.remote) == .older {
          checksum &+= 1
        }
      }
      return checksum
    }

    let expectedText = (0..<300).map { index in
      """
      Version \(index).0
      - Improved update discovery performance for application \(index).
      - Fixed a release note rendering issue in section \(index).
      - Added compatibility improvements for macOS \(index).
      """
    }.joined(separator: "\n")
    XCTAssertEqual(ReleaseNotesMarkup.plainText(fromHTML: releaseNotesMarkup), expectedText)
    benchmark("release_notes_plain_text", iterations: 30) {
      ReleaseNotesMarkup.plainText(fromHTML: releaseNotesMarkup)?.utf8.count ?? 0
    }

    let releaseLink = URL(string: "https://example.invalid/notes?a=1&b=2")!
    let styledNotes = ReleaseNotesContent(
      runs: (0..<1_000).map { index in
        .init(
          text: "Update \(index)\tFixed <preview> & \"export\" for Café and 中文. 🚀\n",
          style: ReleaseNotesStyle(
            bold: index.isMultiple(of: 2), italic: index.isMultiple(of: 3),
            monospaced: index.isMultiple(of: 5), strikethrough: index.isMultiple(of: 7)),
          link: index.isMultiple(of: 4) ? releaseLink : nil)
      })
    benchmark("release_notes_web_document", iterations: 30) {
      ReleaseNotesWebDocument.html(for: styledNotes).utf8.count
    }

    try benchmark("release_notes_markup_parse_and_render", iterations: 30) {
      try ReleaseNotesMarkup.attributedString(
        from: releaseNotesMarkup,
        baseURL: URL(string: "https://example.com/changelog"),
        relevantVersion: "150.0"
      ).get().length
    }

    let unmatched = String(repeating: "[", count: 1_024) + "]"
    let spaced = String(repeating: "\n", count: 1_024) + "- Keep"
    benchmark("release_notes_irregular_markdown", iterations: 30) {
      guard !ReleaseNotesMarkup.prefersMarkdown(unmatched) else { return 0 }
      return ReleaseNotesMarkup.cleaningInlineMarkdown(in: unmatched).utf8.count
        + ReleaseNotesMarkup.structuredMarkdown(spaced).utf8.count
    }

    let bulletNotes =
      "## Bug fixes\n\n"
      + (0..<250).map { index in
        "- Fixed opening **Café \(index)** in the `viewer` after a profile switch."
      }.joined(separator: "\n")
    let plainNotes = (0..<250).map { index in
      "Fixed opening the document in workspace \(index) after a profile switch."
    }.joined(separator: "\n")
    for (name, notes) in [("bullets", bulletNotes), ("plain", plainNotes)] {
      try benchmark("release_notes_prepare_\(name)_250", iterations: 30) {
        try ReleaseNotesMarkup.attributedString(
          from: notes, baseURL: nil, relevantVersion: "9.7.0"
        ).get().length
      }
    }

    for count in [50, 500] {
      let mixedMarkup = String(
        repeating: "Fixed <strong>important</strong> behavior using `<i>literal</i>`.\n\n",
        count: count)
      benchmark("release_notes_mixed_code_\(count)", iterations: 30) {
        ReleaseNotesDocument.prepare(mixedMarkup).string.count
      }
    }

    await benchmarkAsync("release_notes_persistent_cache_read", iterations: 30) {
      var checksum = 0
      for index in 0..<100 {
        checksum &+=
          await releaseNotesCache.payload(forKey: "benchmark-\(index)")?.richTextData.count ?? 0
      }
      return checksum
    }

    await benchmarkAsync("release_notes_persistent_cache_write", iterations: 30) {
      var checksum = 0
      for index in 0..<10 {
        let key = "rewrite-\(index)"
        await releaseNotesCache.store(releaseNotesCachePayload, forKey: key)
        checksum &+= await releaseNotesCache.payload(forKey: key)?.richTextData.count ?? 0
      }
      return checksum
    }

    let limitedDirectory = releaseNotesCacheDirectory.appending(component: "limited")
    let limitedCache = ReleaseNotesPersistentCache(
      directoryURL: limitedDirectory, maximumEntryCount: 128)
    for index in 0..<128 {
      await limitedCache.store(releaseNotesCachePayload, forKey: "initial-\(index)")
    }
    var nextKey = 0
    await benchmarkAsync("release_notes_persistent_cache_eviction", iterations: 30) {
      var checksum = 0
      for _ in 0..<10 {
        let key = "new-\(nextKey)"
        nextKey += 1
        await limitedCache.store(releaseNotesCachePayload, forKey: key)
        checksum &+= await limitedCache.payload(forKey: key)?.richTextData.count ?? 0
      }
      return checksum
    }
    XCTAssertEqual(
      try FileManager.default.contentsOfDirectory(atPath: limitedDirectory.path).count, 128)

    try benchmark("update_repository_catalog_decode", iterations: 30) {
      let entries = try UpdateRepository.decodeCatalog(repositoryCatalogData)
      return entries.reduce(into: 0) { checksum, entry in
        checksum &+= entry.names.count
        checksum &+= entry.bundleIdentifiers.count
      }
    }

    try benchmark("update_repository_compact_index_decode", iterations: 30) {
      let index = try PropertyListDecoder().decode(
        UpdateRepositoryCompactIndex.self, from: compactRepositoryData)
      let entries = index.entries
      return entries.reduce(into: 0) { checksum, entry in
        checksum &+= entry.names.count
        checksum &+= entry.bundleIdentifiers.count
      }
    }

    benchmark("update_repository_entry_metadata_and_matching", iterations: 30) {
      var checksum = 0
      for entry in repositoryEntries {
        checksum &+= entry.version.versionNumber?.count ?? 0
        if entry.releaseNotes != nil {
          checksum &+= 1
        }
      }

      for group in repositoryCandidateGroups {
        checksum &+=
          UpdateRepository.preferredEntry(from: group.entries, for: group.bundleIdentifier)?.token
          .count ?? 0
      }

      return checksum
    }

    benchmark("update_repository_lazy_metadata_and_matching", iterations: 30) {
      var checksum = 0
      for (index, group) in repositoryCandidateGroups.enumerated() {
        guard
          let entry = UpdateRepository.preferredEntry(
            from: group.entries, for: group.bundleIdentifier)
        else {
          continue
        }
        checksum &+= entry.token.count
        if index < 40 {
          checksum &+= entry.version.versionNumber?.count ?? 0
          if entry.releaseNotes != nil {
            checksum &+= 1
          }
        }
      }

      return checksum
    }

    let metadataPaths = BundleCollector.collectBundles(at: bundleCollectionRoot).map {
      $0.fileURL.appendingPathComponent("Contents/Info.plist").path
    }
    XCTAssertEqual(metadataPaths.count, 250)
    try benchmark(
      "bundle_collection_changed_metadata", iterations: 30,
      prepare: { sample in
        let date = Date(timeIntervalSinceReferenceDate: TimeInterval(sample))
        for path in metadataPaths {
          try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: path)
        }
      }
    ) {
      BundleCollector.collectBundles(at: bundleCollectionRoot).count
    }

    benchmark("bundle_collection_path_filtering", iterations: 30) {
      BundleCollector.collectBundles(at: bundleCollectionRoot).count
    }

    // Exercise the whole path from local disk through searching and selecting a
    // visible row without opening a window or contacting an update provider.
    benchmark("scan_search_and_select", iterations: 30) {
      let bundles = BundleCollector.collectBundles(at: bundleCollectionRoot)
      let apps = bundles.map { App(bundle: $0, update: nil, isIgnored: false) }
      let model = UpdatesListViewModel(
        snapshot: AppListSnapshot(withApps: apps, filterQuery: nil, settings: settings),
        settings: settings, appProvider: AppDataStore(), workspace: StubApplicationWorkspace())
      for query in ["S", "sy", "Synthetic", "Synthetic 1", "Synthetic 17"] {
        model.setSearchQuery(query)
      }
      XCTAssertEqual(model.selectedApp?.name, "Synthetic 17")
      return model.snapshot.entries.count
    }

    let inventory = AppInventoryCache(
      url: bundleCollectionRoot.appendingPathComponent("apps.plist"))
    inventory.store([bundleCollectionRoot: BundleCollector.collectBundles(at: bundleCollectionRoot)]
    )
    benchmark("inventory_preview_to_snapshot", iterations: 30) {
      let bundles = inventory.load(for: [bundleCollectionRoot])[bundleCollectionRoot] ?? []
      let apps = bundles.map { App(bundle: $0, update: nil, isIgnored: false) }
      return AppListSnapshot(
        withApps: apps, filterQuery: nil, settings: settings, checkingGeneration: 1
      ).entries.count
    }

    await benchmarkAsync("update_check_cached_batch", iterations: 30) {
      let execution = await BoundedUpdateCheckExecutor(maximumConcurrentTasks: 1)
        .run(Array(0..<500)) { $0 }
      return execution.results.reduce(0) { $0 + ((try? $1.result.get()) ?? 0) }
    }

    let localBundles = dataStoreBundles.prefix(500).map {
      App.Bundle(
        version: $0.version, name: $0.name, bundleIdentifier: $0.bundleIdentifier,
        fileURL: $0.fileURL, source: .none, modificationDate: .distantPast)
    }
    let remote = Version(versionNumber: "2.0", buildNumber: nil)
    await benchmarkAsync("update_check_local_scan", iterations: 30) {
      let coordinator = UpdateCheckCoordinator(
        check: { bundle, _ in
          App.Update(
            app: bundle, remoteVersion: remote, minimumOSVersion: nil, source: .homebrew,
            date: nil, releaseNotes: nil, updateAction: .builtIn { _ in })
        }, repositoryProvider: { nil })
      let service = UpdateCheckingService(coordinator: coordinator)
      service.startReportingProgress()
      defer { service.stopReportingProgress() }
      let updates = coordinator.appProvider.updates()
      let observation = Task {
        for await update in updates where update.checkingGeneration == nil && !update.apps.isEmpty {
          return update.apps.filter(\.updateAvailable).count
        }
        return 0
      }
      let timeout = Task {
        try await Task.sleep(for: .seconds(5))
        observation.cancel()
      }
      defer { timeout.cancel() }
      coordinator.updateDiscoveredBundles(localBundles)
      let count = await observation.value
      XCTAssertEqual(count, localBundles.count)
      XCTAssertEqual(service.totalApps, localBundles.count)
      XCTAssertFalse(service.isRunning)
      return count
    }

    let overlapBundles = Array(dataStoreBundles.prefix(100))
    benchmark("update_result_acceptance_overlap", iterations: 30) {
      let store = AppDataStore()
      let generations = UpdateCheckGenerationTracker()
      let staleGeneration = generations.begin()
      DispatchQueue.concurrentPerform(iterations: 8) { _ in
        let generation = generations.begin()
        for bundle in overlapBundles {
          _ = generations.withCurrent(generation) { store.set(appBundle: bundle) }
        }
      }
      let latest = generations.begin()
      for bundle in overlapBundles {
        _ = generations.withCurrent(latest) { store.set(appBundle: bundle) }
      }
      let rejected: Void? = generations.withCurrent(staleGeneration) { store.set(appBundles: []) }
      XCTAssertNil(rejected)
      XCTAssertEqual(store.apps.count, overlapBundles.count)
      return store.apps.count
    }

    await benchmarkAsync("update_check_scheduler_fixture", iterations: 30) {
      await self.runStructuredUpdateCheckBatch(taskCount: 120, maximumConcurrentChecks: 6)
    }
    await benchmarkSidebarRefresh(settings: settings)

    // The initial detail view has no release notes. Exercise layout before
    // the first result, separately from the cost of loading a web document.
    benchmark("release_notes_empty_offscreen", iterations: 30) {
      let host = NSHostingView(
        rootView: ReleaseNotesDetailSurface(app: nil, contentState: .message(.noSelection)))
      host.frame = CGRect(x: 0, y: 0, width: 720, height: 640)
      host.layoutSubtreeIfNeeded()
      XCTAssertNil(host.window)
      let size = host.fittingSize
      return size.width > 0 && size.height > 0 ? 1 : 0
    }
  }

  private func benchmarkSidebarRefresh(settings: AppListSettings) async {
    let bundles = makeBundles(count: 250)
    let store = AppDataStore()
    store.beginUpdateCheck(generation: 1)
    store.set(appBundles: Set(bundles))
    let model = UpdatesListViewModel(
      snapshot: AppListSnapshot(
        withApps: store.apps, filterQuery: nil, settings: settings, checkingGeneration: 1),
      settings: settings, appProvider: store, workspace: StubApplicationWorkspace())
    model.startObserving()
    defer { model.stopObserving() }
    let host = NSHostingView(
      rootView: UpdatesSidebarView(
        viewModel: model, searchFocusController: SearchFocusController()))
    host.frame = CGRect(x: 0, y: 0, width: 308, height: 640)
    host.layoutSubtreeIfNeeded()
    guard let bundle = model.snapshot.sections.first?.apps.first?.bundle else {
      return XCTFail("Missing visible fixture row")
    }
    var number = 0
    func refreshFirstRow() async -> Int {
      // Change the first visible row without changing section or path order.
      number += 1
      let update = makeUpdate(
        for: bundle, remoteVersion: Version(versionNumber: "2.\(number)", buildNumber: nil))
      let refreshed = store.set(.success(update), for: bundle)
      store.publishCurrentApps()
      let deadline = ContinuousClock.now + .seconds(2)
      while model.snapshot.app(withIdentifier: bundle.identifier) !== refreshed {
        guard ContinuousClock.now < deadline else {
          XCTFail("Missing sidebar update")
          return 0
        }
        await Task.yield()
      }
      host.layoutSubtreeIfNeeded()
      return model.snapshot.sections.reduce(0) { $0 + $1.apps.count }
    }
    // Let the initial stream values, icon tasks and first layout settle.
    for _ in 0..<3 {
      let count = await refreshFirstRow()
      XCTAssertEqual(count, bundles.count)
    }
    await benchmarkAsync("app_list_incremental_offscreen", iterations: 30, block: refreshFirstRow)
    XCTAssertNil(host.window)
  }

  private static var benchmarkFlagURL: URL {
    URL(fileURLWithPath: #filePath)
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .deletingLastPathComponent()
      .appendingPathComponent("build/run-complexity-benchmarks", isDirectory: false)
  }

  // Use the cooperative pool for both implementations. Running the old
  // AsyncBytes loop on XCTest's main actor measures an actor hop per byte.
  @concurrent
  private static func loadNotes(
    _ loader: URLSessionReleaseNotesHTTPDataLoader, _ request: URLRequest, limit: Int
  ) async throws -> ReleaseNotesFetchResponse {
    try await loader.load(request, maximumResponseSize: limit)
  }

  private func benchmark(
    _ name: String, iterations: Int, prepare: ((Int) throws -> Void)? = nil, block: () throws -> Int
  ) rethrows {
    var samples = [Double]()
    var checksum = 0
    var expected: Int?

    for sample in 0..<iterations {
      try prepare?(sample)
      let start = DispatchTime.now().uptimeNanoseconds
      let result = try autoreleasepool(invoking: block)
      let end = DispatchTime.now().uptimeNanoseconds
      if let expected { XCTAssertEqual(result, expected, name) } else { expected = result }
      checksum &+= result
      samples.append(Double(end - start) / 1_000_000)
    }

    let minSample = samples.min() ?? 0
    let maxSample = samples.max() ?? 0
    let average = samples.reduce(0, +) / Double(samples.count)
    let sortedSamples = samples.sorted()
    let median = percentile(0.50, in: sortedSamples)
    let p95 = percentile(0.95, in: sortedSamples)
    emitBenchmarkLine(
      name: name,
      iterations: iterations,
      minimum: minSample,
      average: average,
      median: median,
      p95: p95,
      maximum: maxSample,
      checksum: checksum
    )
  }

  private func benchmarkAsync(
    _ name: String,
    iterations: Int,
    block: () async throws -> Int
  ) async rethrows {
    var samples = [Double]()
    var checksum = 0
    var expected: Int?

    for _ in 0..<iterations {
      let start = DispatchTime.now().uptimeNanoseconds
      let result = try await block()
      let end = DispatchTime.now().uptimeNanoseconds
      if let expected { XCTAssertEqual(result, expected, name) } else { expected = result }
      checksum &+= result
      samples.append(Double(end - start) / 1_000_000)
    }

    let sortedSamples = samples.sorted()
    emitBenchmarkLine(
      name: name,
      iterations: iterations,
      minimum: samples.min() ?? 0,
      average: samples.reduce(0, +) / Double(samples.count),
      median: percentile(0.50, in: sortedSamples),
      p95: percentile(0.95, in: sortedSamples),
      maximum: samples.max() ?? 0,
      checksum: checksum
    )
  }

  /// Measures the production structured-concurrency scheduler with the same
  /// deterministic workload used for the before measurement.
  private func runStructuredUpdateCheckBatch(
    taskCount: Int,
    maximumConcurrentChecks: Int
  ) async -> Int {
    let execution = await BoundedUpdateCheckExecutor(
      maximumConcurrentTasks: maximumConcurrentChecks
    ).run(Array(0..<taskCount)) { index in
      try await Task.sleep(for: .milliseconds(1))
      return index
    }
    return execution.results.reduce(into: 0) { checksum, result in
      if case .success(let value) = result.result {
        checksum &+= value
      }
    }
  }

  private func percentile(_ percentile: Double, in sortedSamples: [Double]) -> Double {
    guard !sortedSamples.isEmpty else { return 0 }
    let index = Int((Double(sortedSamples.count - 1) * percentile).rounded(.up))
    return sortedSamples[index]
  }

  private func emitBenchmarkLine(
    name: String,
    iterations: Int,
    minimum: Double,
    average: Double,
    median: Double,
    p95: Double,
    maximum: Double,
    checksum: Int
  ) {
    let line = String(
      format:
        "BENCHMARK name=%@ iterations=%d min_ms=%.3f avg_ms=%.3f median_ms=%.3f p95_ms=%.3f max_ms=%.3f checksum=%d",
      name,
      iterations,
      minimum,
      average,
      median,
      p95,
      maximum,
      checksum
    )
    FileHandle.standardError.write(Data((line + "\n").utf8))
  }

  private func makeBundles(count: Int, name: (Int) -> String = { "Benchmark App \($0)" }) -> [App
    .Bundle]
  {
    (0..<count).map { index in
      App.Bundle(
        version: Version(versionNumber: "1.\(index)", buildNumber: "\(100_000 + index)"),
        name: name(index),
        bundleIdentifier: "com.example.benchmark.\(index)",
        fileURL: URL(fileURLWithPath: "/Applications/Benchmark-\(index).app", isDirectory: true),
        source: .sparkle,
        modificationDate: .distantPast
      )
    }
  }

  private func makeApps(count: Int) -> [App] {
    makeBundles(count: count).enumerated().map { index, bundle in
      let update: Result<App.Update, Error>?
      if index % 3 == 0 {
        update = .success(
          makeUpdate(
            for: bundle, remoteVersion: Version(versionNumber: "2.\(index)", buildNumber: nil)))
      } else {
        update = nil
      }

      return App(bundle: bundle, update: update, isIgnored: index % 17 == 0)
    }
  }

  private func makeUpdate(for bundle: App.Bundle, remoteVersion: Version) -> App.Update {
    App.Update(
      app: bundle,
      remoteVersion: remoteVersion,
      minimumOSVersion: nil,
      source: .sparkle,
      date: nil,
      releaseNotes: nil,
      updateAction: .external(label: "Benchmark") { _ in }
    )
  }

  private func makeVersionPairs(count: Int) -> [(local: Version, remote: Version)] {
    (0..<count).map { index in
      let major = index % 10
      let minor = (index / 10) % 50
      let patch = (index / 500) % 20
      return (
        local: Version(
          versionNumber: "\(major).\(minor).\(patch)-stable.\(index)", buildNumber: "\(index)"),
        remote: Version(
          versionNumber: "\(major).\(minor).\(patch + 1)-stable.\(index + 10)",
          buildNumber: "\(index + 10)")
      )
    }
  }

  private func makeReleaseNotesMarkup(sectionCount: Int) -> String {
    (0..<sectionCount).map { index in
      """
      <h2>Version \(index).0</h2>
      <ul>
      \t<li>Improved update discovery performance for application \(index).</li>
      \t<li>Fixed a release note rendering issue in section \(index).</li>
      \t<li>Added compatibility improvements for macOS \(index).</li>
      </ul>
      """
    }.joined(separator: "\n")
  }

  private func makeRepositoryEntries(count: Int) throws -> [UpdateRepository.Entry] {
    let data = try makeRepositoryData(count: count, appArtifactCount: count)
    return try JSONDecoder().decode([UpdateRepository.Entry].self, from: data)
  }

  private func makeRepositoryData(count: Int, appArtifactCount: Int) throws -> Data {
    let objects: [[String: Any]] = (0..<count).map { index in
      let group = index / 3
      let channel = index % 3
      let token: String
      switch channel {
      case 1:
        token = "repo-benchmark-\(group)@beta"
      case 2:
        token = "repo-benchmark-\(group)-for-it-admins"
      default:
        token = "repo-benchmark-\(group)"
      }

      let appName = "Repo Benchmark \(group).app"
      let bundleIdentifier = "com.example.repository.\(group)"
      let artifacts: [[String: Any]]
      if index < appArtifactCount {
        artifacts = [
          [
            "app": [appName],
            "uninstall": [
              [
                "quit": bundleIdentifier
              ]
            ],
          ]
        ]
      } else {
        artifacts = [["font": ["Benchmark-\(index).ttf"]]]
      }

      return [
        "token": token,
        "version": "\(group % 20).\(index % 50).\(index % 9),\(index)",
        "name": ["Repo Benchmark \(group)"],
        "homepage": "https://example.com/repo-\(group)",
        "url": "https://example.com/repo-\(group).zip",
        "desc": "Repository benchmark entry \(index) with metadata.",
        "artifacts": artifacts,
        "depends_on": [
          "macos": [:]
        ],
      ]
    }

    // Match the public export's one-cask-per-line layout. Use a stable
    // field order so both builds decode identical source bytes.
    var data = Data("[\n  ".utf8)
    for (index, item) in objects.enumerated() {
      if index > 0 { data.append(contentsOf: ",\n  ".utf8) }
      data.append(try JSONSerialization.data(withJSONObject: item, options: [.sortedKeys]))
    }
    data.append(contentsOf: "\n]".utf8)
    return data
  }

  private func makeRepositoryCandidateGroups(
    from entries: [UpdateRepository.Entry]
  ) -> [(bundleIdentifier: String, entries: [UpdateRepository.Entry])] {
    stride(from: 0, to: entries.count - 2, by: 3).map { index in
      (
        bundleIdentifier: "com.example.repository.\(index / 3)",
        entries: Array(entries[index..<(index + 3)])
      )
    }
  }

  private func makeBundleCollectionRoot(appCount: Int, fillerDirectoryCount: Int) throws -> URL {
    let fileManager = FileManager.default
    let rootURL = fileManager.temporaryDirectory
      .appendingPathComponent("LatestComplexityBenchmark-\(UUID().uuidString)", isDirectory: true)
    try fileManager.createDirectory(at: rootURL, withIntermediateDirectories: true)

    for index in 0..<fillerDirectoryCount {
      let directoryURL =
        rootURL
        .appendingPathComponent("Nested-\(index / 20)", isDirectory: true)
        .appendingPathComponent("Folder-\(index)", isDirectory: true)
      try fileManager.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    }

    let setappURL = rootURL.appendingPathComponent("Setapp", isDirectory: true)
    try fileManager.createDirectory(at: setappURL, withIntermediateDirectories: true)
    for index in 0..<50 {
      try makeSyntheticApp(
        at: setappURL.appendingPathComponent("Excluded-\(index).app", isDirectory: true),
        index: index
      )
    }

    for index in 0..<appCount {
      let parentURL = rootURL.appendingPathComponent("Apps-\(index / 25)", isDirectory: true)
      try makeSyntheticApp(
        at: parentURL.appendingPathComponent("Benchmark-\(index).app", isDirectory: true),
        index: index
      )
    }

    return rootURL
  }

  private func makeSyntheticApp(at appURL: URL, index: Int) throws {
    let contentsURL = appURL.appendingPathComponent("Contents", isDirectory: true)
    try FileManager.default.createDirectory(at: contentsURL, withIntermediateDirectories: true)
    let infoPlist: [String: Any] = [
      "CFBundleIdentifier": "com.example.synthetic.\(index)",
      "CFBundleName": "Synthetic \(index)",
      "CFBundleShortVersionString": "1.\(index)",
      "CFBundleVersion": "\(index)",
    ]
    let data = try PropertyListSerialization.data(
      fromPropertyList: infoPlist, format: .xml, options: 0)
    try data.write(to: contentsURL.appendingPathComponent("Info.plist", isDirectory: false))
  }

}

/// Delivers a fixed body in 16 KiB chunks without a network or Content-Length.
private final class BenchmarkNotesProtocol: URLProtocol, @unchecked Sendable {
  static let chunk = Data((0..<(16 * 1_024)).map { UInt8(truncatingIfNeeded: $0) })
  static let body = Data(Array(repeating: chunk, count: 32).joined())

  override class func canInit(with request: URLRequest) -> Bool { true }
  override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }
  override func startLoading() {
    let response = HTTPURLResponse(
      url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!
    client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
    for _ in 0..<32 { client?.urlProtocol(self, didLoad: Self.chunk) }
    client?.urlProtocolDidFinishLoading(self)
  }
  override func stopLoading() {}
}

private final class BenchmarkUpdateOperation: UpdateOperation, @unchecked Sendable {
  private let started: XCTestExpectation

  init(started: XCTestExpectation) {
    self.started = started
    super.init(appIdentifier: URL(fileURLWithPath: "/tmp/Benchmark.app"))
  }

  override func execute() {
    super.execute()
    started.fulfill()
  }
}
