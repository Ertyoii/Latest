//
//  UpdateRepositoryCache.swift
//  Latest
//
//  Created by Max Langer on 10.12.23.
//  Copyright © 2023 Max Langer. All rights reserved.
//

import CryptoKit
import Foundation

final class UpdateRepositoryCache: Sendable {
  /// UserDefaults is thread-safe, but Foundation does not declare it Sendable.
  private struct UserDefaultsDependency: @unchecked Sendable {
    let value: UserDefaults
  }

  struct Validators: Equatable, Sendable {
    let eTag: String?
    let lastModified: String?
  }

  /// Duration after which the cache will be invalidated. (1 hour in seconds)
  static let lifetime: TimeInterval = 60 * 60

  init(cacheURL: URL?, userDefaultsKey: String, userDefaults: UserDefaults = .standard) {
    self.cacheURL = cacheURL
    self.userDefaultsKey = userDefaultsKey
    self.userDefaults = UserDefaultsDependency(value: userDefaults)
  }

  private let cacheURL: URL?
  private let userDefaultsKey: String
  private let userDefaults: UserDefaultsDependency
  // UserDefaults posts notifications synchronously. Observers can read the
  // cache on this thread before the write that triggered them returns.
  private let lock = NSRecursiveLock()

  func cachedData(
    allowExpired: Bool = false,
    maximumSize: Int = UpdateRepository.RemoteURL.repository.maximumResponseSize
  ) -> Data? {
    guard allowExpired || expirationDate > Date(), let cacheURL else {
      return nil
    }

    return BoundedFile.read(cacheURL, maximumSize: maximumSize)
  }

  func refreshRequest(for url: URL, staleData: Data?) -> URLRequest {
    // macOS may evict the cache file while its validators survive in preferences.
    // A 304 is useful only when we still have a usable copy of the response.
    guard staleData != nil else {
      return URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 20)
    }
    var request = URLRequest(
      url: url, cachePolicy: .reloadRevalidatingCacheData, timeoutInterval: 20)
    let validators = self.validators
    request.setValue(validators.eTag, forHTTPHeaderField: "If-None-Match")
    request.setValue(validators.lastModified, forHTTPHeaderField: "If-Modified-Since")
    return request
  }

  @discardableResult
  func store(_ data: Data, response: HTTPURLResponse? = nil) -> Date {
    let stored = Date()
    let expiration = stored.addingTimeInterval(Self.lifetime)
    guard let cacheURL else { return expiration }

    lock.withLock {
      do {
        try FileManager.default.createDirectory(
          at: cacheURL.deletingLastPathComponent(),
          withIntermediateDirectories: true
        )
        try data.write(to: cacheURL, options: .atomic)
        userDefaults.value.set(response?.value(forHTTPHeaderField: "ETag"), forKey: eTagKey)
        userDefaults.value.set(
          response?.value(forHTTPHeaderField: "Last-Modified"), forKey: lastModifiedKey)
        userDefaults.value.set(stored.timeIntervalSinceReferenceDate, forKey: userDefaultsKey)
      } catch {
        // An atomic write failure leaves the previous file and its validators intact.
      }
    }
    return expiration
  }

  var validators: Validators {
    lock.withLock {
      Validators(
        eTag: userDefaults.value.string(forKey: eTagKey),
        lastModified: userDefaults.value.string(forKey: lastModifiedKey)
      )
    }
  }

  func markFresh(response: HTTPURLResponse? = nil) {
    lock.withLock {
      if let eTag = response?.value(forHTTPHeaderField: "ETag") {
        userDefaults.value.set(eTag, forKey: eTagKey)
      }
      if let modified = response?.value(forHTTPHeaderField: "Last-Modified") {
        userDefaults.value.set(modified, forKey: lastModifiedKey)
      }
      userDefaults.value.set(Date.timeIntervalSinceReferenceDate, forKey: userDefaultsKey)
    }
  }

  /// A payload that cannot be decoded must be fetched again, including its validators.
  func invalidate() {
    lock.withLock {
      if let cacheURL { _ = unlink(cacheURL.path) }
      for key in [userDefaultsKey, eTagKey, lastModifiedKey] {
        userDefaults.value.removeObject(forKey: key)
      }
    }
  }

  private var eTagKey: String {
    userDefaultsKey + ".etag"
  }

  private var lastModifiedKey: String {
    userDefaultsKey + ".lastModified"
  }

  var expirationDate: Date {
    lock.withLock {
      let stored = userDefaults.value.double(forKey: userDefaultsKey)
      guard stored > 0, stored <= Date.timeIntervalSinceReferenceDate else { return .distantPast }
      return Date(timeIntervalSinceReferenceDate: stored + Self.lifetime)
    }
  }

}

struct UpdateRepositoryCompactIndex: Codable, DecodableWithConfiguration, Sendable {
  // The index is disposable. A schema change rebuilds it from the cached JSON.
  private static let schemaVersion = 3
  private let sourceFingerprint: Data
  private let sourceByteCount: Int
  let sourceEntryCount: Int
  let entries: [UpdateRepository.Entry]

  private enum CodingKeys: CodingKey {
    case schemaVersion, sourceFingerprint, sourceByteCount, sourceEntryCount, records, recordsDigest
  }

  init(sourceData: Data, sourceEntryCount: Int, entries: [UpdateRepository.Entry]) {
    self.sourceFingerprint = Self.fingerprint(sourceData)
    self.sourceByteCount = sourceData.count
    self.sourceEntryCount = sourceEntryCount
    self.entries = entries
  }

  init(from decoder: Decoder) throws {
    try self.init(from: decoder, configuration: nil)
  }

  init(from decoder: Decoder, configuration sourceData: Data?) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    guard try container.decode(Int.self, forKey: .schemaVersion) == Self.schemaVersion else {
      throw CocoaError(.coderReadCorrupt)
    }
    sourceByteCount = try container.decode(Int.self, forKey: .sourceByteCount)
    sourceFingerprint = try container.decode(Data.self, forKey: .sourceFingerprint)
    // Reject a changed catalog before touching the record buffer.
    if let sourceData,
      sourceByteCount != sourceData.count || sourceFingerprint != Self.fingerprint(sourceData)
    {
      throw CocoaError(.coderInvalidValue)
    }
    sourceEntryCount = try container.decode(Int.self, forKey: .sourceEntryCount)
    let records = try container.decode(Data.self, forKey: .records)
    guard try container.decode(Data.self, forKey: .recordsDigest) == Self.fingerprint(records)
    else {
      throw CocoaError(.coderReadCorrupt)
    }
    var reader = RecordReader(data: records)
    entries = try reader.readEntries(maximum: sourceEntryCount)
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(Self.schemaVersion, forKey: .schemaVersion)
    try container.encode(sourceByteCount, forKey: .sourceByteCount)
    try container.encode(sourceFingerprint, forKey: .sourceFingerprint)
    try container.encode(sourceEntryCount, forKey: .sourceEntryCount)
    var writer = RecordWriter()
    let records = try writer.encode(entries)
    try container.encode(records, forKey: .records)
    try container.encode(Self.fingerprint(records), forKey: .recordsDigest)
  }

  func matches(_ sourceData: Data) -> Bool {
    sourceByteCount == sourceData.count && sourceFingerprint == Self.fingerprint(sourceData)
  }

  private static func fingerprint(_ data: Data) -> Data {
    Data(SHA256.hash(data: data))
  }
}

// A flat buffer avoids building thousands of nested plist containers. Counts
// are little-endian UInt32. A string length of zero means nil, otherwise the
// following length - 1 bytes are UTF-8. Empty strings and nil stay distinct.
private struct RecordWriter {
  private var bytes = [UInt8]()

  mutating func encode(_ entries: [UpdateRepository.Entry]) throws -> Data {
    try write(entries.count)
    for entry in entries {
      let row = entry.compactRecord
      try write(row.token)
      try write(row.rawVersion)
      try write(row.urlString)
      try write(row.homepageString)
      try write(row.description)
      try write(row.names.count)
      for name in row.names { try write(name) }
      try write(row.bundleIdentifiers.count)
      for identifier in row.bundleIdentifiers { try write(identifier) }
      try write(row.requiresBundleIdentifierMatch ? 1 : 0)
      try write(row.minimumOSVersion?.count ?? 0)
      for component in row.minimumOSVersion ?? [] { try write(component) }
    }
    return Data(bytes)
  }

  private mutating func write(_ value: Int) throws {
    guard let number = UInt32(exactly: value) else { throw CocoaError(.coderInvalidValue) }
    withUnsafeBytes(of: number.littleEndian) { bytes.append(contentsOf: $0) }
  }

  private mutating func write(_ string: String?) throws {
    guard let string else { return try write(0) }
    try write(string.utf8.count + 1)
    bytes.append(contentsOf: string.utf8)
  }
}

private struct RecordReader {
  let data: Data
  var offset = 0

  mutating func readEntries(maximum: Int) throws -> [UpdateRepository.Entry] {
    let count = try number()
    // Each row has at least nine length/count fields. Never allocate based on
    // an unvalidated count, even when a file has a matching digest.
    guard count <= maximum, count <= (data.count - offset) / 36 else {
      throw CocoaError(.coderReadCorrupt)
    }
    var entries = [UpdateRepository.Entry]()
    entries.reserveCapacity(count)
    for _ in 0..<count {
      let token = try requiredString()
      let rawVersion = try requiredString()
      let url = try string()
      let homepage = try string()
      let description = try string()
      let names = try strings()
      let identifiers = try strings()
      let requiresMatch = try number()
      let components = try number()
      guard !names.isEmpty, requiresMatch <= 1, components == 0 || components == 3 else {
        throw CocoaError(.coderReadCorrupt)
      }
      let row = try UpdateRepository.Entry.CompactRecord(
        token: token, rawVersion: rawVersion, urlString: url, homepageString: homepage,
        description: description, names: names, bundleIdentifiers: identifiers,
        requiresBundleIdentifierMatch: requiresMatch == 1,
        minimumOSVersion: components == 0 ? nil : [number(), number(), number()])
      entries.append(UpdateRepository.Entry(compactRecord: row))
    }
    guard offset == data.count else { throw CocoaError(.coderReadCorrupt) }
    return entries
  }

  private mutating func number() throws -> Int {
    let bytes = data.span
    guard offset <= bytes.count - 4 else { throw CocoaError(.coderReadCorrupt) }
    let start = offset
    offset += 4
    return Int(bytes[start]) | Int(bytes[start + 1]) << 8
      | Int(bytes[start + 2]) << 16 | Int(bytes[start + 3]) << 24
  }

  private mutating func string() throws -> String? {
    let length = try number()
    guard length > 0 else { return nil }
    let bytes = data.span
    guard length - 1 <= bytes.count - offset else { throw CocoaError(.coderReadCorrupt) }
    let end = offset + length - 1
    let text = try UTF8Span(validating: bytes.extracting(offset..<end))
    offset = end
    return String(copying: text)
  }

  private mutating func requiredString() throws -> String {
    guard let text = try string() else { throw CocoaError(.coderReadCorrupt) }
    return text
  }

  private mutating func strings() throws -> [String] {
    let count = try number()
    guard count <= (data.count - offset) / 4 else { throw CocoaError(.coderReadCorrupt) }
    var result = [String]()
    result.reserveCapacity(min(count, 16))
    for _ in 0..<count { result.append(try requiredString()) }
    return result
  }
}

final class UpdateRepositoryCompactIndexCache: Sendable {
  private let cacheURL: URL?

  init(cacheURL: URL?) {
    self.cacheURL = cacheURL
  }

  func load(matching sourceData: Data) -> UpdateRepositoryCompactIndex? {
    guard let cacheURL,
      let data = BoundedFile.read(
        cacheURL, maximumSize: UpdateRepository.RemoteURL.repository.maximumResponseSize)
    else { return nil }
    return try? PropertyListDecoder().decode(
      UpdateRepositoryCompactIndex.self, from: data, configuration: sourceData)
  }

  private static let writer = DispatchQueue(label: "Latest.RepositoryIndex", qos: .utility)

  func scheduleStore(sourceData: Data, sourceEntryCount: Int, entries: [UpdateRepository.Entry]) {
    Self.writer.async {
      self.store(
        UpdateRepositoryCompactIndex(
          sourceData: sourceData, sourceEntryCount: sourceEntryCount, entries: entries))
    }
  }

  func store(_ index: UpdateRepositoryCompactIndex) {
    guard let cacheURL else { return }
    do {
      let encoder = PropertyListEncoder()
      encoder.outputFormat = .binary
      let data = try encoder.encode(index)
      try FileManager.default.createDirectory(
        at: cacheURL.deletingLastPathComponent(),
        withIntermediateDirectories: true
      )
      try data.write(to: cacheURL, options: .atomic)
    } catch {
      // Keep the previous index on failure. Its fingerprint prevents stale reads.
    }
  }
}
