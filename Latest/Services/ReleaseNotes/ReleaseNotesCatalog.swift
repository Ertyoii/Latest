//
//  ReleaseNotesCatalog.swift
//  Latest
//
//  Created by ertyoii on 18.07.26.
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-07-18.
//  Licensed under GPL-3.0; see LICENSE.md.

import CryptoKit
import Foundation
import Synchronization

struct ReleaseNotesSourceDefinition: Codable, Equatable, Sendable {
  enum Kind: String, Codable, Sendable {
    case changelog
    case github
    case none
  }

  enum VersionPrefix: String, Codable, Sendable {
    case exact
    case majorMinor
    case majorMinorPatch
    case none
  }

  enum Capability: String, Codable, CaseIterable, Sendable {
    case bundledFallback
    case changelogHTML
    case disabled
    case exactVersion
    case githubReleaseAPI
    case latestSectionFallback
    case majorMinorVersion
    case majorMinorPatchVersion
  }

  let keys: [String]
  let homebrewTokens: [String]
  let kind: Kind
  let urlTemplate: String?
  let versionPrefix: VersionPrefix?
  let knownFallbackKey: String?
  let allowsLatestFallback: Bool?
  let capabilities: Set<Capability>

  private enum CodingKeys: String, CodingKey {
    case keys
    case homebrewTokens
    case kind
    case urlTemplate
    case versionPrefix
    case knownFallbackKey
    case allowsLatestFallback
    case capabilities
  }

  init(
    keys: [String],
    homebrewTokens: [String],
    kind: Kind,
    urlTemplate: String?,
    versionPrefix: VersionPrefix?,
    knownFallbackKey: String?,
    allowsLatestFallback: Bool?,
    capabilities: Set<Capability>? = nil
  ) {
    self.keys = keys
    self.homebrewTokens = homebrewTokens
    self.kind = kind
    self.urlTemplate = urlTemplate
    self.versionPrefix = versionPrefix
    self.knownFallbackKey = knownFallbackKey
    self.allowsLatestFallback = allowsLatestFallback
    self.capabilities =
      capabilities
      ?? Self.legacyCapabilities(
        kind: kind,
        versionPrefix: versionPrefix,
        knownFallbackKey: knownFallbackKey,
        allowsLatestFallback: allowsLatestFallback
      )
  }

  init(from decoder: Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    keys = try container.decodeIfPresent([String].self, forKey: .keys) ?? []
    homebrewTokens = try container.decodeIfPresent([String].self, forKey: .homebrewTokens) ?? []
    kind = try container.decode(Kind.self, forKey: .kind)
    urlTemplate = try container.decodeIfPresent(String.self, forKey: .urlTemplate)
    versionPrefix = try container.decodeIfPresent(VersionPrefix.self, forKey: .versionPrefix)
    knownFallbackKey = try container.decodeIfPresent(String.self, forKey: .knownFallbackKey)
    allowsLatestFallback = try container.decodeIfPresent(Bool.self, forKey: .allowsLatestFallback)
    capabilities =
      try container.decodeIfPresent(Set<Capability>.self, forKey: .capabilities)
      ?? Self.legacyCapabilities(
        kind: kind,
        versionPrefix: versionPrefix,
        knownFallbackKey: knownFallbackKey,
        allowsLatestFallback: allowsLatestFallback
      )
  }

  func encode(to encoder: Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(keys, forKey: .keys)
    try container.encode(homebrewTokens, forKey: .homebrewTokens)
    try container.encode(kind, forKey: .kind)
    try container.encodeIfPresent(urlTemplate, forKey: .urlTemplate)
    try container.encodeIfPresent(versionPrefix, forKey: .versionPrefix)
    try container.encodeIfPresent(knownFallbackKey, forKey: .knownFallbackKey)
    try container.encodeIfPresent(allowsLatestFallback, forKey: .allowsLatestFallback)
    try container.encode(capabilities.sorted { $0.rawValue < $1.rawValue }, forKey: .capabilities)
  }

  private static func legacyCapabilities(
    kind: Kind,
    versionPrefix: VersionPrefix?,
    knownFallbackKey: String?,
    allowsLatestFallback: Bool?
  ) -> Set<Capability> {
    var result = Set<Capability>()
    switch kind {
    case .changelog:
      result.insert(.changelogHTML)
    case .github:
      result.insert(.githubReleaseAPI)
    case .none:
      result.insert(.disabled)
    }

    switch versionPrefix ?? .none {
    case .exact:
      result.insert(.exactVersion)
    case .majorMinor:
      result.insert(.majorMinorVersion)
    case .majorMinorPatch:
      result.insert(.majorMinorPatchVersion)
    case .none:
      break
    }
    if knownFallbackKey != nil {
      result.insert(.bundledFallback)
    }
    if allowsLatestFallback == true {
      result.insert(.latestSectionFallback)
    }
    return result
  }
}

struct ReleaseNotesCatalogDocument: Codable, Equatable, Sendable {
  static let supportedSchemaVersion = 1

  let schemaVersion: Int
  let definitions: [ReleaseNotesSourceDefinition]
}

enum ReleaseNotesCatalogValidationError: Error, Equatable {
  case duplicateKey(String)
  case empty
  case invalidCapabilityCombination
  case invalidKey
  case invalidSchemaVersion(Int)
  case invalidURLTemplate
  case tooManyDefinitions
}

enum ReleaseNotesCatalogCodec {
  static let maximumDefinitionCount = 2_048

  static func decodeBundled(_ data: Data) throws -> ReleaseNotesCatalogDocument {
    let decoder = JSONDecoder()
    let document: ReleaseNotesCatalogDocument
    if let decodedDocument = try? decoder.decode(ReleaseNotesCatalogDocument.self, from: data) {
      document = decodedDocument
    } else {
      let definitions = try decoder.decode([ReleaseNotesSourceDefinition].self, from: data)
      document = ReleaseNotesCatalogDocument(
        schemaVersion: ReleaseNotesCatalogDocument.supportedSchemaVersion,
        definitions: definitions
      )
    }
    try validate(document)
    return document
  }

  static func decodeRemotePayload(_ data: Data) throws -> ReleaseNotesCatalogDocument {
    let document = try JSONDecoder().decode(ReleaseNotesCatalogDocument.self, from: data)
    try validate(document)
    return document
  }

  static func validate(_ document: ReleaseNotesCatalogDocument) throws {
    guard document.schemaVersion == ReleaseNotesCatalogDocument.supportedSchemaVersion else {
      throw ReleaseNotesCatalogValidationError.invalidSchemaVersion(document.schemaVersion)
    }
    guard !document.definitions.isEmpty else {
      throw ReleaseNotesCatalogValidationError.empty
    }
    guard document.definitions.count <= maximumDefinitionCount else {
      throw ReleaseNotesCatalogValidationError.tooManyDefinitions
    }

    var definitionIndexByKey = [String: Int]()
    for (index, definition) in document.definitions.enumerated() {
      let sourceKeys = Set((definition.keys + definition.homebrewTokens).map(normalizedKey))
      guard !sourceKeys.isEmpty, !sourceKeys.contains("") else {
        throw ReleaseNotesCatalogValidationError.invalidKey
      }
      for key in sourceKeys {
        if let owner = definitionIndexByKey[key], owner != index {
          throw ReleaseNotesCatalogValidationError.duplicateKey(key)
        }
        definitionIndexByKey[key] = index
      }

      let contentCapabilities: Set<ReleaseNotesSourceDefinition.Capability> = [
        .changelogHTML, .githubReleaseAPI, .disabled,
      ]
      guard definition.capabilities.intersection(contentCapabilities).count == 1 else {
        throw ReleaseNotesCatalogValidationError.invalidCapabilityCombination
      }
      if definition.capabilities.contains(.disabled) {
        guard definition.urlTemplate == nil else {
          throw ReleaseNotesCatalogValidationError.invalidCapabilityCombination
        }
      } else {
        guard let template = definition.urlTemplate,
          isSafeURLTemplate(template)
        else {
          throw ReleaseNotesCatalogValidationError.invalidURLTemplate
        }
      }
      guard
        definition.capabilities.intersection([
          .exactVersion, .majorMinorVersion, .majorMinorPatchVersion,
        ]).count <= 1
      else {
        throw ReleaseNotesCatalogValidationError.invalidCapabilityCombination
      }
    }
  }

  private static func normalizedKey(_ value: String) -> String {
    value.lowercased().filter { $0.isLetter || $0.isNumber }
  }

  private static func isSafeURLTemplate(_ template: String) -> Bool {
    guard template.count <= 2_048,
      template.lowercased().hasPrefix("https://")
    else {
      return false
    }
    let expanded =
      template
      .replacingOccurrences(of: "{version}", with: "1.2.3")
      .replacingOccurrences(of: "{version-dashes}", with: "1-2-3")
      .replacingOccurrences(of: "{major}", with: "1")
      .replacingOccurrences(of: "{major-minor}", with: "1.2")
      .replacingOccurrences(of: "{major-minor-dashes}", with: "1-2")
      .replacingOccurrences(of: "{major-minor-underscores}", with: "1_2")
    guard let components = URLComponents(string: expanded),
      components.scheme?.lowercased() == "https",
      components.host != nil,
      components.user == nil,
      components.password == nil
    else {
      return false
    }
    return true
  }
}

struct SignedReleaseNotesCatalogEnvelope: Codable, Equatable, Sendable {
  static let supportedSchemaVersion = 1

  let schemaVersion: Int
  let payload: Data
  let signature: Data
}

enum ReleaseNotesCatalogRemoteRejection: Error, Equatable, Sendable {
  case disabled
  case http
  case invalidCatalog
  case invalidConfiguration
  case invalidEnvelopeSchema
  case invalidSignature
  case network
  case oversized
}

enum ReleaseNotesCatalogOrigin: Equatable, Sendable {
  case remote
  case remoteCache
  case remoteCacheFallback(ReleaseNotesCatalogRemoteRejection)
  case bundledFallback(ReleaseNotesCatalogRemoteRejection)
}

struct LoadedReleaseNotesCatalog: Equatable, Sendable {
  let document: ReleaseNotesCatalogDocument
  let origin: ReleaseNotesCatalogOrigin
}

struct SignedReleaseNotesCatalogClient: Sendable {
  struct Configuration: Sendable {
    let isEnabled: Bool
    let remoteURL: URL?
    let publicKey: Data?
    let maximumEnvelopeSize: Int

    static let disabled = Configuration(
      isEnabled: false,
      remoteURL: nil,
      publicKey: nil,
      maximumEnvelopeSize: 1 * 1_024 * 1_024
    )

    static func live(
      bundle: Bundle = .main, environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Configuration {
      let urlString =
        environment["LATEST_RELEASE_NOTES_CATALOG_URL"]
        ?? bundle.object(forInfoDictionaryKey: "ReleaseNotesCatalogURL") as? String
      let publicKeyString =
        environment["LATEST_RELEASE_NOTES_CATALOG_PUBLIC_KEY"]
        ?? bundle.object(forInfoDictionaryKey: "ReleaseNotesCatalogPublicKey") as? String
      guard let urlString,
        let remoteURL = URL(string: urlString),
        remoteURL.isHTTPSWithoutCredentials,
        let publicKeyString,
        let publicKey = Data(base64Encoded: publicKeyString),
        (try? Curve25519.Signing.PublicKey(rawRepresentation: publicKey)) != nil
      else {
        return .disabled
      }

      return Configuration(
        isEnabled: true,
        remoteURL: remoteURL,
        publicKey: publicKey,
        maximumEnvelopeSize: 1 * 1_024 * 1_024
      )
    }
  }

  private let configuration: Configuration
  private let bundledCatalogData: Data
  private let loader: any ReleaseNotesHTTPDataLoading
  private let cache: ReleaseNotesCatalogDiskCache?

  init(
    configuration: Configuration,
    bundledCatalogData: Data,
    loader: any ReleaseNotesHTTPDataLoading = URLSessionReleaseNotesHTTPDataLoader(),
    cache: ReleaseNotesCatalogDiskCache? = nil
  ) {
    self.configuration = configuration
    self.bundledCatalogData = bundledCatalogData
    self.loader = loader
    self.cache = cache
  }

  func load(isCurrent: @Sendable () -> Bool = { true }) async throws -> LoadedReleaseNotesCatalog {
    func bundled(_ reason: ReleaseNotesCatalogRemoteRejection) throws -> LoadedReleaseNotesCatalog {
      LoadedReleaseNotesCatalog(
        document: try ReleaseNotesCatalogCodec.decodeBundled(bundledCatalogData),
        origin: .bundledFallback(reason))
    }
    try Task.checkCancellation()
    guard configuration.isEnabled else {
      return try bundled(.disabled)
    }
    guard let remoteURL = configuration.remoteURL, remoteURL.isHTTPSWithoutCredentials,
      configuration.publicKey != nil
    else { return try bundled(.invalidConfiguration) }
    let sourceKey = SHA256Hex.digest(of: remoteURL.absoluteString)

    // Only revalidate a previously verified catalog. A damaged envelope or
    // changed public key otherwise leaves us stuck on a 304 indefinitely.
    let cached = cache?.load(maximumEnvelopeSize: configuration.maximumEnvelopeSize).flatMap {
      record -> VerifiedCache? in
      guard record.sourceKey == sourceKey,
        let document = try? verifiedDocument(from: record.envelopeData)
      else { return nil }
      return VerifiedCache(record: record, document: document)
    }
    do {
      return try await loadRemote(
        from: remoteURL, sourceKey: sourceKey, cached: cached, isCurrent: isCurrent)
    } catch {
      try Task.checkCancellation()
      let rejection = error as? ReleaseNotesCatalogRemoteRejection ?? .network
      guard let cached else { return try bundled(rejection) }
      return LoadedReleaseNotesCatalog(
        document: cached.document, origin: .remoteCacheFallback(rejection))
    }
  }

  private struct VerifiedCache {
    let record: ReleaseNotesCatalogDiskCache.Record
    let document: ReleaseNotesCatalogDocument
  }

  private func loadRemote(
    from remoteURL: URL, sourceKey: String, cached: VerifiedCache?, isCurrent: @Sendable () -> Bool
  ) async throws -> LoadedReleaseNotesCatalog {
    var request = URLRequest(
      url: remoteURL,
      cachePolicy: cached == nil ? .reloadIgnoringLocalCacheData : .reloadRevalidatingCacheData,
      timeoutInterval: 10
    )
    if let eTag = cached?.record.eTag {
      request.setValue(eTag, forHTTPHeaderField: "If-None-Match")
    }
    if let lastModified = cached?.record.lastModified {
      request.setValue(lastModified, forHTTPHeaderField: "If-Modified-Since")
    }
    let response: ReleaseNotesFetchResponse
    do {
      response = try await loader.load(
        request,
        maximumResponseSize: configuration.maximumEnvelopeSize
      )
    } catch ReleaseNotesFetchError.oversized {
      throw ReleaseNotesCatalogRemoteRejection.oversized
    } catch {
      throw ReleaseNotesCatalogRemoteRejection.network
    }
    try Task.checkCancellation()
    guard let httpResponse = response.response as? HTTPURLResponse,
      httpResponse.url?.isHTTPSWithoutCredentials == true
    else {
      throw ReleaseNotesCatalogRemoteRejection.http
    }
    if httpResponse.statusCode == 304 {
      guard let cached else {
        throw ReleaseNotesCatalogRemoteRejection.http
      }
      return LoadedReleaseNotesCatalog(document: cached.document, origin: .remoteCache)
    }
    guard httpResponse.statusCode == 200 else {
      throw ReleaseNotesCatalogRemoteRejection.http
    }
    guard response.data.count <= configuration.maximumEnvelopeSize,
      httpResponse.expectedContentLength <= Int64(configuration.maximumEnvelopeSize)
    else {
      throw ReleaseNotesCatalogRemoteRejection.oversized
    }

    let document = try verifiedDocument(from: response.data)
    try Task.checkCancellation()
    cache?.store(
      ReleaseNotesCatalogDiskCache.Record(
        sourceKey: sourceKey,
        envelopeData: response.data,
        eTag: httpResponse.value(forHTTPHeaderField: "ETag"),
        lastModified: httpResponse.value(forHTTPHeaderField: "Last-Modified")
      ), isCurrent: isCurrent
    )
    return LoadedReleaseNotesCatalog(document: document, origin: .remote)
  }

  private func verifiedDocument(from envelopeData: Data) throws -> ReleaseNotesCatalogDocument {
    guard envelopeData.count <= configuration.maximumEnvelopeSize else {
      throw ReleaseNotesCatalogRemoteRejection.oversized
    }
    guard let publicKeyData = configuration.publicKey else {
      throw ReleaseNotesCatalogRemoteRejection.invalidConfiguration
    }
    let envelope: SignedReleaseNotesCatalogEnvelope
    do {
      envelope = try JSONDecoder().decode(
        SignedReleaseNotesCatalogEnvelope.self, from: envelopeData)
    } catch {
      throw ReleaseNotesCatalogRemoteRejection.invalidCatalog
    }
    guard envelope.schemaVersion == SignedReleaseNotesCatalogEnvelope.supportedSchemaVersion else {
      throw ReleaseNotesCatalogRemoteRejection.invalidEnvelopeSchema
    }
    guard envelope.payload.count <= configuration.maximumEnvelopeSize else {
      throw ReleaseNotesCatalogRemoteRejection.oversized
    }

    let publicKey: Curve25519.Signing.PublicKey
    do {
      publicKey = try Curve25519.Signing.PublicKey(rawRepresentation: publicKeyData)
    } catch {
      throw ReleaseNotesCatalogRemoteRejection.invalidConfiguration
    }
    guard publicKey.isValidSignature(envelope.signature, for: envelope.payload) else {
      throw ReleaseNotesCatalogRemoteRejection.invalidSignature
    }

    do {
      return try ReleaseNotesCatalogCodec.decodeRemotePayload(envelope.payload)
    } catch {
      throw ReleaseNotesCatalogRemoteRejection.invalidCatalog
    }
  }
}

final class ReleaseNotesCatalogDiskCache: Sendable {
  struct Record: Codable, Equatable, Sendable {
    let sourceKey: String
    let envelopeData: Data
    let eTag: String?
    let lastModified: String?
  }

  private let url: URL?
  // Successive live clients are separate instances pointing at the same
  // catalog file. Only serialize generation checks and atomic replacements.
  private static let writeLock = Mutex(())

  init(url: URL?) {
    self.url = url
  }

  static func live(bundleIdentifier: String? = Bundle.main.bundleIdentifier)
    -> ReleaseNotesCatalogDiskCache
  {
    let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask).first?
      .appendingPathComponent(bundleIdentifier ?? "com.max-langer.Latest", isDirectory: true)
      .appendingPathComponent("ReleaseNotesCatalog", isDirectory: false)
      .appendingPathExtension("plist")
    return ReleaseNotesCatalogDiskCache(url: url)
  }

  func load(maximumEnvelopeSize: Int = 1_024 * 1_024) -> Record? {
    // Allow a bounded amount of plist and HTTP validator overhead.
    let (limit, overflow) = maximumEnvelopeSize.addingReportingOverflow(64 * 1_024)
    guard !overflow, let url,
      let data = BoundedFile.read(url, maximumSize: limit),
      let record = try? PropertyListDecoder().decode(Record.self, from: data),
      record.envelopeData.count <= maximumEnvelopeSize
    else {
      return nil
    }
    return record
  }

  func store(_ record: Record, isCurrent: @Sendable () -> Bool = { true }) {
    guard let url else { return }
    do {
      let encoder = PropertyListEncoder()
      encoder.outputFormat = .binary
      let data = try encoder.encode(record)
      try Self.writeLock.withLock { _ in
        guard !Task.isCancelled, isCurrent() else { return }
        try FileManager.default.createDirectory(
          at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try data.write(to: url, options: .atomic)
      }
    } catch {
      // Atomic write failures must leave the previous cache intact.
    }
  }
}
