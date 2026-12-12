//
//  ReleaseNotesPersistentCacheTest.swift
//  Latest Tests
//
//  Structural split from the original implementation.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-08-29.
//  Licensed under GPL-3.0; see LICENSE.md.

import CryptoKit
import XCTest

@testable import Latest

final class ReleaseNotesPersistentCacheTest: XCTestCase {
  func testCacheReadsOnlyBoundedRegularFiles() throws {
    let manager = FileManager.default
    let directory = manager.temporaryDirectory.appending(component: UUID().uuidString)
    try manager.createDirectory(at: directory, withIntermediateDirectories: true)
    defer { try? manager.removeItem(at: directory) }
    let file = directory.appending(component: "notes")
    let link = directory.appending(component: "link")
    let pipe = directory.appending(component: "pipe")
    let payload = Data("notes".utf8)
    try payload.write(to: file)
    try manager.createSymbolicLink(at: link, withDestinationURL: file)
    XCTAssertEqual(mkfifo(pipe.path, 0o600), 0)
    XCTAssertNil(BoundedFile.read(directory, maximumSize: 1_024))
    XCTAssertNil(BoundedFile.read(link, maximumSize: 1_024))
    XCTAssertEqual(BoundedFile.read(link, maximumSize: 1_024, followSymlinks: true), payload)
    XCTAssertNil(BoundedFile.read(pipe, maximumSize: 1_024))
    XCTAssertNil(BoundedFile.read(file, maximumSize: -1))
    XCTAssertNil(BoundedFile.read(file, maximumSize: payload.count - 1))
    XCTAssertEqual(BoundedFile.read(file, maximumSize: payload.count), payload)
    try Data().write(to: file)
    XCTAssertEqual(BoundedFile.read(file, maximumSize: 0), Data())
  }

  func testCacheFilenamesStillUseLowercaseSHA256() {
    XCTAssertEqual(
      SHA256Hex.digest(of: "abc"),
      "ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad")
  }

  func testCachedFreeSpaceIsInvalidatedByAnotherWriterAndDirectoryRemoval() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let payload = makePayload()
    let size = try PropertyListEncoder().encode(payload).count
    let cache = ReleaseNotesPersistentCache(
      directoryURL: directory, maximumEntryCount: 3, maximumStoredBytes: size * 2)
    let other = ReleaseNotesPersistentCache(directoryURL: directory)
    await cache.store(payload, forKey: "first")
    await other.store(payload, forKey: "external")
    // Force distinct timestamps even on filesystems with coarse clocks.
    try FileManager.default.setAttributes(
      [.modificationDate: Date.distantPast], ofItemAtPath: directory.path)
    await cache.store(payload, forKey: "second")
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 2)

    try FileManager.default.removeItem(at: directory)
    await cache.store(payload, forKey: "third")
    let restored = await cache.payload(forKey: "third")
    XCTAssertEqual(restored?.richTextData, payload.richTextData)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
  }

  @MainActor
  func testPersistentReleaseNotesCacheRoundTripsRenderedContentAndProvenance() async throws {
    let directoryURL = FileManager.default.temporaryDirectory
      .appendingPathComponent(UUID().uuidString, isDirectory: true)
    defer { try? FileManager.default.removeItem(at: directoryURL) }
    let cache = ReleaseNotesPersistentCache(directoryURL: directoryURL)
    let source = ReleaseNotesContent(runs: [
      .init(text: "Version 2.0", link: URL(string: "https://example.com/releases/2.0")!),
      .init(text: "\nFixed repeated release-note parsing."),
    ])
    let resolved = ResolvedReleaseNotes(content: source, quality: .genuine, provenance: .changelog)
    let payload = ReleaseNotesPersistentCache.payload(from: resolved)

    await cache.store(payload, forKey: "com.example.app-2.0")
    let loadedPayload = await cache.payload(forKey: "com.example.app-2.0")
    let storedPayload = try XCTUnwrap(loadedPayload)
    let restored = try XCTUnwrap(
      ReleaseNotesPersistentCache.resolvedReleaseNotes(from: storedPayload))

    XCTAssertEqual(restored.content.string, source.string)
    XCTAssertEqual(restored.quality, .genuine)
    XCTAssertEqual(restored.provenance, .changelog)
    XCTAssertEqual(
      restored.content.runs.first?.link, URL(string: "https://example.com/releases/2.0"))
    XCTAssertTrue(storedPayload.richTextData.isEmpty, "New cache entries must not serialize RTF")
    XCTAssertNotNil(storedPayload.semanticContent)
  }

  func testExpiredPayloadIsRemovedWithoutRenewingIt() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = ReleaseNotesPersistentCache(directoryURL: directory, lifetime: 60)
    await cache.store(makePayload(storedAt: Date(timeIntervalSinceNow: -120)), forKey: "expired")
    let loaded = await cache.payload(forKey: "expired")
    XCTAssertNil(loaded)
    XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: directory.path).isEmpty)
  }

  func testEvictionHonorsCountAndEncodedByteLimits() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = ReleaseNotesPersistentCache(directoryURL: directory, maximumEntryCount: 2)
    for index in 0..<4 {
      await cache.store(makePayload(), forKey: "item-\(index)")
      // Give deterministic ages without depending on filesystem clock resolution.
      let path = directory.appendingPathComponent(
        SHA256Hex.digest(of: "item-\(index)") + ".plist")
      try FileManager.default.setAttributes(
        [.modificationDate: Date(timeIntervalSince1970: Double(index))], ofItemAtPath: path.path)
    }
    let files = try FileManager.default.contentsOfDirectory(
      at: directory, includingPropertiesForKeys: nil)
    XCTAssertEqual(files.count, 2)
    let evicted = await cache.payload(forKey: "item-0")
    let retained = await cache.payload(forKey: "item-3")
    XCTAssertNil(evicted)
    XCTAssertNotNil(retained)
    let payload = makePayload()
    let size = try PropertyListEncoder().encode(payload).count
    let byteLimited = ReleaseNotesPersistentCache(
      directoryURL: directory,
      maximumEntryCount: 100, maximumStoredBytes: size)
    await byteLimited.store(payload, forKey: "new")
    let remaining = try FileManager.default.contentsOfDirectory(
      at: directory,
      includingPropertiesForKeys: [.fileSizeKey])
    let total = try remaining.reduce(0) {
      try $0 + ($1.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0)
    }
    XCTAssertLessThanOrEqual(total, size)
  }

  func testFailedEvictionStillCountsBytesAndTriesNextFile() async throws {
    let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
    let cache = ReleaseNotesPersistentCache(directoryURL: directory, maximumEntryCount: 1)
    await cache.store(makePayload(), forKey: "locked")
    let file = directory.appendingPathComponent(
      SHA256Hex.digest(of: "locked") + ".plist")
    defer {
      try? FileManager.default.setAttributes([.immutable: false], ofItemAtPath: file.path)
      try? FileManager.default.removeItem(at: directory)
    }
    try FileManager.default.setAttributes(
      [.modificationDate: Date.distantPast, .immutable: true], ofItemAtPath: file.path)
    await cache.store(makePayload(), forKey: "new")
    let locked = await cache.payload(forKey: "locked")
    let newer = await cache.payload(forKey: "new")
    XCTAssertNotNil(locked)
    XCTAssertNil(newer)
    XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: directory.path).count, 1)
  }

  func testEvictionTouchesOnlyRegularCacheFilesAndAccountsForOverwrites() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    let folder = directory.appending(component: SHA256Hex.digest(of: "other") + ".plist")
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: directory) }
    let file = directory.appending(component: "unrelated.plist")
    try Data([42]).write(to: file)
    let link = directory.appending(component: SHA256Hex.digest(of: "link") + ".plist")
    try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
    let payload = makePayload()
    let size = try PropertyListEncoder().encode(payload).count
    let cache = ReleaseNotesPersistentCache(
      directoryURL: directory, maximumEntryCount: 2, maximumStoredBytes: 2 * size)
    for key in ["first", "second", "first", "third"] {
      await cache.store(payload, forKey: key)
    }
    let first = await cache.payload(forKey: "first")
    let second = await cache.payload(forKey: "second")
    let third = await cache.payload(forKey: "third")
    XCTAssertNotNil(first)
    XCTAssertNil(second)
    XCTAssertNotNil(third)
    XCTAssertEqual(try Data(contentsOf: link), Data([42]))
    XCTAssertTrue(try folder.checkResourceIsReachable())
  }

  func testFutureDatedPayloadIsNotFreshIndefinitely() async throws {
    let directory = FileManager.default.temporaryDirectory.appending(component: UUID().uuidString)
    defer { try? FileManager.default.removeItem(at: directory) }
    let cache = ReleaseNotesPersistentCache(directoryURL: directory)
    await cache.store(makePayload(storedAt: .distantFuture), forKey: "future")
    let loaded = await cache.payload(forKey: "future")
    XCTAssertNil(loaded)
  }

  private func makePayload(storedAt: Date = Date()) -> ReleaseNotesPersistentPayload {
    ReleaseNotesPersistentPayload(
      richTextData: Data(repeating: 65, count: 128),
      qualityRawValue: 3, provenanceRawValue: "changelog", storedAt: storedAt)
  }

}
