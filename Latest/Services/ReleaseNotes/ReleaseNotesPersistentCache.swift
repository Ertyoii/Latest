//
//  ReleaseNotesPersistentCache.swift
//  Latest
//
//  Structural split from the original implementation.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-08-29.
//  Licensed under GPL-3.0; see LICENSE.md.

import CryptoKit
import Darwin
import Foundation
import OSLog

struct ReleaseNotesPersistentPayload: Codable, Sendable {
  let richTextData: Data
  let semanticContent: ReleaseNotesContent?
  let qualityRawValue: Int
  let provenanceRawValue: String
  let storedAt: Date

  init(
    richTextData: Data = Data(), semanticContent: ReleaseNotesContent? = nil,
    qualityRawValue: Int, provenanceRawValue: String, storedAt: Date
  ) {
    self.richTextData = richTextData
    self.semanticContent = semanticContent
    self.qualityRawValue = qualityRawValue
    self.provenanceRawValue = provenanceRawValue
    self.storedAt = storedAt
  }
}

actor ReleaseNotesPersistentCache {
  private let directoryURL: URL
  private let lifetime: TimeInterval
  private let maximumEntryCount: Int
  private let maximumStoredBytes: Int
  private struct File {
    let name: String
    let size: Int
  }
  private var indexedDirectory: FileSystemItemSignature?
  private var oldestFirst: [File] = []
  private var storedBytes = 0

  init(
    directoryURL: URL? = nil,
    lifetime: TimeInterval = 30 * 24 * 60 * 60,
    maximumEntryCount: Int = 256,
    maximumStoredBytes: Int = 32 * 1_024 * 1_024
  ) {
    let cachesDirectory =
      FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first
      ?? FileManager.default.temporaryDirectory
    self.directoryURL =
      directoryURL
      ?? cachesDirectory.appendingPathComponent(
        "com.max-langer.Latest/ReleaseNotes-v2", isDirectory: true)
    self.lifetime = lifetime
    self.maximumEntryCount = maximumEntryCount
    self.maximumStoredBytes = maximumStoredBytes
  }

  func payload(forKey key: String) -> ReleaseNotesPersistentPayload? {
    let fileURL = fileURL(forKey: key)
    guard let data = BoundedFile.read(fileURL, maximumSize: maximumStoredBytes) else { return nil }
    guard
      let payload = try? PropertyListDecoder().decode(
        ReleaseNotesPersistentPayload.self, from: data),
      lifetime > 0, (0..<lifetime).contains(Date().timeIntervalSince(payload.storedAt))
    else {
      if unlink(fileURL.path) == 0 { indexedDirectory = nil }
      return nil
    }
    return payload
  }

  func store(_ payload: ReleaseNotesPersistentPayload, forKey key: String) {
    do {
      let data = try PropertyListEncoder().encode(payload)
      guard data.count <= maximumStoredBytes else { return }
      try indexExistingFilesIfNeeded()
      let url = fileURL(forKey: key)
      try data.write(to: url, options: .atomic)
      let name = url.lastPathComponent
      if let existing = oldestFirst.firstIndex(where: { $0.name == name }) {
        storedBytes -= oldestFirst.remove(at: existing).size
      }
      oldestFirst.append(File(name: name, size: data.count))
      storedBytes += data.count
      trimToLimits()
      indexedDirectory = FileSystemItemSignature(url: directoryURL)
    } catch {
      indexedDirectory = nil
      releaseNotesLogger.debug(
        "Unable to persist rendered release notes: \(error.localizedDescription, privacy: .public)")
    }
  }

  nonisolated static func payload(from releaseNotes: ResolvedReleaseNotes)
    -> ReleaseNotesPersistentPayload
  {
    ReleaseNotesPersistentPayload(
      semanticContent: releaseNotes.content,
      qualityRawValue: releaseNotes.quality.rawValue,
      provenanceRawValue: releaseNotes.provenance.rawValue,
      storedAt: Date()
    )
  }

  @MainActor
  static func resolvedReleaseNotes(from payload: ReleaseNotesPersistentPayload)
    -> ResolvedReleaseNotes?
  {
    guard let quality = ReleaseNotesQuality(rawValue: payload.qualityRawValue),
      let provenance = ReleaseNotesProvenance(rawValue: payload.provenanceRawValue),
      let content = payload.semanticContent
        ?? (try? ReleaseNotesLegacyBridge.decodeRTF(payload.richTextData))
    else {
      return nil
    }
    return ResolvedReleaseNotes(content: content, quality: quality, provenance: provenance)
  }

  private func fileURL(forKey key: String) -> URL {
    directoryURL.appending(
      component: SHA256Hex.digest(of: key) + ".plist", directoryHint: .notDirectory)
  }

  /// Atomic writes change the directory signature. Rebuild the bounded
  /// index once on startup or after an external write, deletion or replacement.
  private func indexExistingFilesIfNeeded() throws {
    if let indexedDirectory, indexedDirectory == FileSystemItemSignature(url: directoryURL) {
      return
    }
    try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: true)
    let keys: Set<URLResourceKey> = [
      .contentModificationDateKey, .fileSizeKey, .isRegularFileKey, .isSymbolicLinkKey,
    ]
    let urls = try FileManager.default.contentsOfDirectory(
      at: directoryURL, includingPropertiesForKeys: Array(keys), options: [.skipsHiddenFiles])
    let files = urls.compactMap { url -> (date: Date, file: File)? in
      let name = url.lastPathComponent
      let digestLength = SHA256.Digest.byteCount * 2
      guard name.utf8.count == digestLength + ".plist".utf8.count, name.hasSuffix(".plist"),
        name.prefix(digestLength).allSatisfy(\.isHexDigit),
        let values = try? url.resourceValues(forKeys: keys),
        values.isRegularFile == true, values.isSymbolicLink != true,
        let size = values.fileSize
      else { return nil }
      return (values.contentModificationDate ?? .distantPast, File(name: name, size: size))
    }
    oldestFirst = files.sorted { $0.date < $1.date }.map(\.file)
    storedBytes = oldestFirst.reduce(0) { $0 + $1.size }
  }

  private func trimToLimits() {
    var count = oldestFirst.count
    guard count > maximumEntryCount || storedBytes > maximumStoredBytes else { return }
    oldestFirst.removeAll { file in
      guard count > maximumEntryCount || storedBytes > maximumStoredBytes else { return false }
      let url = directoryURL.appending(component: file.name, directoryHint: .notDirectory)
      // Never recursively remove a directory that replaced a cache entry.
      guard unlink(url.path) == 0 || errno == ENOENT else {
        // A locked file still occupies space. Try the next oldest entry.
        releaseNotesLogger.debug("Unable to evict cached release notes")
        return false
      }
      count -= 1
      storedBytes -= file.size
      return true
    }
  }
}
