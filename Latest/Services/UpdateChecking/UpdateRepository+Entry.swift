//
//  UpdateRepository.swift
//  Latest
//
//  Created by Max Langer on 01.10.23.
//  Copyright © 2023 Max Langer. All rights reserved.
//

import Foundation
import Synchronization

extension UpdateRepository {

  /// Represents one application within the repository.
  struct Entry: Decodable {
    struct CompactRecord: Equatable, Sendable {
      let token: String
      let rawVersion: String
      let urlString: String?
      let homepageString: String?
      let description: String?
      let names: [String]
      let bundleIdentifiers: [String]
      let requiresBundleIdentifierMatch: Bool
      let minimumOSVersion: [Int]?
    }

    // MARK:  - Structure

    enum CodingKeys: String, CodingKey {
      case artifacts
      case desc
      case homepage
      case names = "name"
      case token
      case url
      case rawVersion = "version"
      case minimumOSVersion = "depends_on"
    }

    private struct MinimumOS: Decodable {
      let macos: Version?

      struct Version: Decodable {
        let version: [String]?

        enum CodingKeys: String, CodingKey {
          case version = ">="
        }
      }
    }

    private final class LazyMetadata: Sendable {
      private enum ReleaseNotesState: Sendable {
        case uninitialized
        case value(catalogRevision: UInt64, App.Update.ReleaseNotes?)
      }

      private struct State: Sendable {
        var version: Version?
        var releaseNotes: ReleaseNotesState = .uninitialized
      }

      let rawVersion: String
      let urlString: String?
      let homepageString: String?
      let desc: String?
      let names: Set<String>
      let token: String
      private let state = Mutex(State())

      init(
        rawVersion: String,
        urlString: String?,
        homepageString: String?,
        desc: String?,
        names: Set<String>,
        token: String
      ) {
        self.rawVersion = rawVersion
        self.urlString = urlString
        self.homepageString = homepageString
        self.desc = desc
        self.names = names
        self.token = token
      }

      var version: Version {
        state.withLock { state in
          if let version = state.version {
            return version
          }
          let version = VersionParser.parse(combinedVersionNumber: rawVersion)
          state.version = version
          return version
        }
      }

      var releaseNotes: App.Update.ReleaseNotes? {
        state.withLock { state in
          let catalogRevision = ReleaseNotesSourceCatalog.revision
          if case .value(let cachedRevision, let releaseNotes) = state.releaseNotes,
            cachedRevision == catalogRevision
          {
            return releaseNotes
          }

          guard !names.isEmpty else {
            state.releaseNotes = .value(catalogRevision: catalogRevision, nil)
            return nil
          }

          let version: Version
          if let cachedVersion = state.version {
            version = cachedVersion
          } else {
            version = VersionParser.parse(combinedVersionNumber: rawVersion)
            state.version = version
          }

          let releaseNotes = makeReleaseNotes(version: version)
          state.releaseNotes = .value(catalogRevision: catalogRevision, releaseNotes)
          return releaseNotes
        }
      }

      private func makeReleaseNotes(version: Version) -> App.Update.ReleaseNotes? {
        if let catalogReleaseNotes = ReleaseNotesSourceCatalog.releaseNotes(
          forHomebrewToken: token,
          version: version
        ) {
          return catalogReleaseNotes
        }

        let url = urlString.flatMap { URL(string: $0) }
        let homepage = homepageString.flatMap { URL(string: $0) }
        if let githubReleaseURL = Entry.githubReleaseURL(fromDownloadURL: url)
          ?? Entry.githubReleaseURL(fromHomepage: homepage)
        {
          return .githubRelease(apiURL: githubReleaseURL, fallbackHTML: nil)
        }

        return Entry.genericMetadataHTML(
          version: version, names: names, token: token, desc: desc, homepage: homepage
        ).map { .genericMetadata(string: $0) }
      }
    }

    // MARK: - Accessors

    /// Possible names of the app.
    ///
    /// Used for matching app bundles with repository entries.
    let names: Set<String>

    /// Possible bundle identifiers of the app.
    ///
    /// Used for matching app bundles with repository entries.
    let bundleIdentifiers: Set<String>

    /// Whether this entry was matched through broad cask metadata and must be verified with its bundle identifier.
    let requiresBundleIdentifierMatch: Bool

    /// The current version of the app, parsed only after the entry matches an installed app.
    var version: Version {
      metadata.version
    }

    /// The brew identifier for the app.
    let token: String

    /// The minimum os version required for the update.
    let minimumOSVersion: OperatingSystemVersion?

    /// Release notes derived from upstream metadata where possible.
    ///
    /// Repository decoding touches thousands of casks, while only installed apps ever use
    /// this value. Keep source construction demand-driven so decoding does not build fallback
    /// HTML and speculative URL arrays for every catalog entry.
    var releaseNotes: App.Update.ReleaseNotes? {
      metadata.releaseNotes
    }

    private let metadata: LazyMetadata

    init(compactRecord: CompactRecord) {
      token = compactRecord.token
      names = Set(compactRecord.names)
      bundleIdentifiers = Set(compactRecord.bundleIdentifiers)
      requiresBundleIdentifierMatch = compactRecord.requiresBundleIdentifierMatch
      if let components = compactRecord.minimumOSVersion, let major = components.first {
        minimumOSVersion = OperatingSystemVersion(
          majorVersion: major,
          minorVersion: components.count > 1 ? components[1] : 0,
          patchVersion: components.count > 2 ? components[2] : 0
        )
      } else {
        minimumOSVersion = nil
      }
      metadata = LazyMetadata(
        rawVersion: compactRecord.rawVersion,
        urlString: compactRecord.urlString,
        homepageString: compactRecord.homepageString,
        desc: compactRecord.description,
        names: names,
        token: token
      )
    }

    var compactRecord: CompactRecord {
      let minimumOSVersion = minimumOSVersion.map {
        [$0.majorVersion, $0.minorVersion, $0.patchVersion]
      }
      return CompactRecord(
        token: token,
        rawVersion: metadata.rawVersion,
        urlString: metadata.urlString,
        homepageString: metadata.homepageString,
        description: metadata.desc,
        names: names.sorted(),
        bundleIdentifiers: bundleIdentifiers.sorted(),
        requiresBundleIdentifierMatch: requiresBundleIdentifierMatch,
        minimumOSVersion: minimumOSVersion
      )
    }

    init(from decoder: Decoder) throws {
      let container = try decoder.container(keyedBy: CodingKeys.self)

      // Decode only matching metadata first. Non-app casks never enter the repository index.
      token = try container.decode(String.self, forKey: .token)

      // Artifacts: Contains application names and bundle identifiers.
      var artifacts = try container.nestedUnkeyedContainer(forKey: .artifacts)
      var artifactNames = Set<String>()
      var identifiers = Set<String>()
      while !artifacts.isAtEnd {
        let artifact = try artifacts.decode(Artifact.self)
        artifactNames.formUnion(artifact.names)
        identifiers.formUnion(artifact.identifiers)
      }
      bundleIdentifiers = identifiers

      if artifactNames.isEmpty, !bundleIdentifiers.isEmpty {
        let displayNames = try container.decodeIfPresent([String].self, forKey: .names) ?? []
        names = Set(displayNames.compactMap(\.homebrewAppBundleName))
        requiresBundleIdentifierMatch = !names.isEmpty
      } else {
        names = artifactNames
        requiresBundleIdentifierMatch = false
      }

      guard !names.isEmpty else {
        minimumOSVersion = nil
        metadata = LazyMetadata(
          rawVersion: "",
          urlString: nil,
          homepageString: nil,
          desc: nil,
          names: names,
          token: token
        )
        return
      }

      let rawVersion = try container.decode(String.self, forKey: .rawVersion)
      let urlString = try container.decodeIfPresent(String.self, forKey: .url)
      let homepageString = try container.decodeIfPresent(String.self, forKey: .homepage)
      let desc = try container.decodeIfPresent(String.self, forKey: .desc)

      // OS Version
      if let osVersion = try container.decode(MinimumOS.self, forKey: .minimumOSVersion).macos?
        .version?.first
      {
        minimumOSVersion = try OperatingSystemVersion(string: osVersion)
      } else {
        minimumOSVersion = nil
      }

      metadata = LazyMetadata(
        rawVersion: rawVersion,
        urlString: urlString,
        homepageString: homepageString,
        desc: desc,
        names: names,
        token: token
      )

    }

    /// Whether the cask represents the default stable channel.
    var isStableRelease: Bool {
      return !token.utf8.contains(UInt8(ascii: "@"))
    }

  }

}

extension UpdateRepository.Entry {

  fileprivate static func githubReleaseURL(fromDownloadURL url: URL?) -> URL? {
    guard let url, url.host?.caseInsensitiveCompare("github.com") == .orderedSame else {
      return nil
    }

    let components = url.pathComponents
    guard components.count > 5, components[3] == "releases" else { return nil }

    let owner = components[1]
    let repository = components[2]
    if components[4] == "latest", components[5] == "download" {
      return ReleaseNotesRemote.githubReleaseAPIURL(owner: owner, repository: repository)
    }

    guard components[4] == "download", components.count >= 7 else { return nil }

    let tag = components.dropFirst(5).dropLast().joined(separator: "/")
    return ReleaseNotesRemote.githubReleaseAPIURL(owner: owner, repository: repository, tag: tag)
  }

  fileprivate static func githubReleaseURL(fromHomepage homepage: URL?) -> URL? {
    guard let homepage, homepage.host?.caseInsensitiveCompare("github.com") == .orderedSame else {
      return nil
    }
    let components = homepage.pathComponents.filter { $0 != "/" }
    guard components.count == 2 else { return nil }

    let owner = components[0]
    let name = components[1]
    let repository = name.hasSuffix(".git") ? String(name.dropLast(4)) : name
    return ReleaseNotesRemote.githubReleaseAPIURL(owner: owner, repository: repository)
  }

  fileprivate static func genericMetadataHTML(
    version: Version, names: Set<String>, token: String, desc: String?, homepage: URL?
  ) -> String? {
    guard let versionNumber = version.versionNumber ?? version.buildNumber else {
      return nil
    }

    let title = names.min()?.homebrewDisplayName ?? token
    let description = desc?.trimmingCharacters(in: .whitespacesAndNewlines)

    var paragraphs = [
      "<p><strong>\(title.htmlEscaped) \(versionNumber.htmlEscaped)</strong> is available from Homebrew.</p>"
    ]

    if let description, !description.isEmpty {
      paragraphs.append("<p>\(description.htmlEscaped)</p>")
    }

    if let homepage {
      let homepageString = homepage.absoluteString
      paragraphs.append(
        "<p><a href=\"\(homepageString.htmlEscaped)\">\(homepageString.htmlEscaped)</a></p>")
    }

    return paragraphs.joined()
  }

}

extension String {

  fileprivate var homebrewDisplayName: String {
    if hasSuffix(".app") {
      return String(dropLast(4))
    }

    return self
  }

}

extension String {

  fileprivate var htmlEscaped: String {
    replacingOccurrences(of: "&", with: "&amp;")
      .replacingOccurrences(of: "<", with: "&lt;")
      .replacingOccurrences(of: ">", with: "&gt;")
      .replacingOccurrences(of: "\"", with: "&quot;")
  }

}

extension UpdateRepository.Entry {

  /// One entry datapoint containing possible application names and bundle identifiers.
  fileprivate struct Artifact: Decodable {

    /// Possible application names.
    let names: [String]

    /// Possible bundle identifiers.
    let identifiers: [String]

    private enum CodingKeys: String, CodingKey {
      /// Contains application names
      case app

      /// Contains paths to files and folders that should be deleted upon deinstallation.
      ///
      /// These paths usually contain the bundle identifier of an app so we extract those from the paths.
      case zap

      /// Contains file paths and identifiers.
      ///
      /// Both app names and identifiers can be extracted from this data set.
      case uninstall
    }

    init(from decoder: Decoder) {
      // Casks can contain nulls and script steps alongside file artifacts.
      guard let container = try? decoder.container(keyedBy: CodingKeys.self) else {
        names = []
        identifiers = []
        return
      }
      var names = [String]()
      var identifiers = [String]()

      // Most artifacts only have one of these keys. A missing key is routine,
      // so avoid constructing and throwing a DecodingError for every other one.
      if container.contains(.app), let appNames = try? Self.decodeAppNames(container) {
        names.append(contentsOf: appNames)
      }
      if container.contains(.zap), let paths = try? Self.decodeZap(container) {
        for path in paths { Self.appendIdentifiers(from: path, to: &identifiers) }
      }
      if container.contains(.uninstall), let uninstall = try? Self.decodeUninstall(container) {
        names.append(contentsOf: uninstall.names)
        identifiers.append(contentsOf: uninstall.identifiers)
      }

      self.names = names
      self.identifiers = identifiers

    }

    // MARK: - Decoding

    /// Most cleanup paths are simple ASCII identifiers or plists. Split
    /// those once, leaving unusual extensions and paths to Foundation.
    private static func appendIdentifiers(from path: String, to identifiers: inout [String]) {
      let bytes = path.utf8
      if path.isContiguousUTF8, path.utf8Span.isKnownASCII, bytes.last != UInt8(ascii: "/") {
        let start =
          bytes.lastIndex(of: UInt8(ascii: "/")).map { bytes.index(after: $0) } ?? bytes.startIndex
        guard let dot = bytes[start...].lastIndex(of: UInt8(ascii: ".")), dot > start else {
          return
        }
        let suffix = bytes[bytes.index(after: dot)...]
        if !suffix.isEmpty,
          suffix.allSatisfy({ (48...57).contains($0) || (97...122).contains($0 | 0x20) })
        {
          identifiers.append(String(path[start...]))
          identifiers.append(String(path[start..<dot]))
          return
        }
      }
      let string = path as NSString
      guard !string.pathExtension.isEmpty else { return }
      let identifier = string.lastPathComponent
      identifiers.append(identifier)
      identifiers.append((identifier as NSString).deletingPathExtension)
    }

    private static func decodeAppNames(_ container: KeyedDecodingContainer<CodingKeys>) throws
      -> [String]
    {
      struct Target: Decodable {
        let target: String
      }

      var appContainer = try container.nestedUnkeyedContainer(forKey: .app)
      var names: [String] = []
      while !appContainer.isAtEnd {
        if let stringValue = try? appContainer.decode(String.self) {
          names.append(stringValue)
        } else {
          names.append(try appContainer.decode(Target.self).target)
        }
      }

      return names
    }

    private static func decodeZap(_ container: KeyedDecodingContainer<CodingKeys>) throws
      -> [String]
    {
      enum ZapKeys: String, CodingKey {
        case trash
        case delete
      }

      var nestedContainer = try container.nestedUnkeyedContainer(forKey: .zap)
      let zapContainer = try nestedContainer.nestedContainer(keyedBy: ZapKeys.self)
      return ((try? zapContainer.decodeVariable(String.self, forKey: .trash)) ?? [])
        + ((try? zapContainer.decodeVariable(String.self, forKey: .delete)) ?? [])
    }

    private static func decodeUninstall(_ container: KeyedDecodingContainer<CodingKeys>) throws -> (
      names: [String], identifiers: [String]
    ) {
      enum UninstallKeys: String, CodingKey {
        /// List of bundle identifiers of binaries to be closed before uninstallation.
        case quit

        /// List of binary paths to be deleted separately.
        case delete

        /// List of bundle identifiers of binaries to be deleted separately..
        case pkgutil
      }

      guard var a = try? container.nestedUnkeyedContainer(forKey: .uninstall),
        let uninstallContainer = try? a.nestedContainer(keyedBy: UninstallKeys.self)
      else { return ([], []) }

      // Try to get application names
      let names: [String] =
        (try? uninstallContainer.decodeVariable(String.self, forKey: .delete))?.compactMap { path in
          let item = (path as NSString).lastPathComponent
          return item.hasSuffix(".app") && item != ".app" ? item : nil
        } ?? []

      // Try to get bundle identifiers
      let identifiers = [UninstallKeys.pkgutil, .quit].flatMap { key in
        (try? uninstallContainer.decodeVariable(String.self, forKey: key)) ?? []
      }

      return (names, identifiers)
    }

  }

}

extension KeyedDecodingContainer {

  /// Returns an array with objects of the given type for the given key.
  ///
  /// Can decode single objects and arrays.
  fileprivate func decodeVariable<T>(_ type: T.Type, forKey key: KeyedDecodingContainer<K>.Key)
    throws -> [T] where T: Decodable
  {
    guard contains(key) else { return [] }
    if let value = try? decode(T.self, forKey: key) { return [value] }
    return try decode([T].self, forKey: key)
  }

}

extension String {

  /// Returns the value as an application bundle name.
  fileprivate var homebrewAppBundleName: String? {
    let name = trimmingCharacters(in: .whitespacesAndNewlines)
    guard !name.isEmpty else { return nil }
    guard (name as NSString).pathExtension.caseInsensitiveCompare("app") != .orderedSame else {
      return name
    }

    return name + ".app"
  }

}
