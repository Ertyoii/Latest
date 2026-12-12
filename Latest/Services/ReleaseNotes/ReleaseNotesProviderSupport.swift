//
//  ReleaseNotesProviderSupport.swift
//  Latest
//
//  Parsing and cache-key support kept separate from provider orchestration.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-09-04.
//  Licensed under GPL-3.0; see LICENSE.md.

import Foundation

enum ReleaseNotesProviderConstants {
  static let downloadExtensions: Set<String> = [
    "7z", "bz2", "dmg", "exe", "gz", "msi", "pkg", "rar", "tbz", "tgz", "xip", "xz", "zip",
  ]
}

enum FetchHTMLError: LocalizedError {
  case unusableText
  case fetchFailed

  var errorDescription: String? { LatestError.releaseNotesUnavailable.errorDescription }
  var failureReason: String? { LatestError.releaseNotesUnavailable.failureReason }
}

enum GitHubReleaseFetchError: Error {
  case notFound
}

extension ReleaseNotesProvider {

  private static let bundledAppReleaseNotes: [String: String] = {
    guard let url = Bundle.main.url(forResource: "LatestReleaseNotes", withExtension: "json"),
      let data = try? Data(contentsOf: url),
      let notes = try? JSONDecoder().decode([String: String].self, from: data)
    else { return [:] }
    return notes
  }()

  /// Local fork builds have no appcast. Match the installed version exactly,
  /// independently of updater support, and never substitute upstream notes.
  static func bundledReleaseNotes(for app: App) -> String? {
    guard app.bundleIdentifier == "com.max-langer.Latest.dev",
      !app.updateAvailable, app.releaseNotes == nil,
      let version = app.version.versionNumber
    else { return nil }
    return bundledAppReleaseNotes[version]
  }

  nonisolated static func githubReleaseWebURL(fromAPIURL apiURL: URL) -> URL? {
    guard apiURL.host?.caseInsensitiveCompare("api.github.com") == .orderedSame else {
      return nil
    }

    let components = apiURL.pathComponents
    guard components.count >= 6,
      components[1] == "repos",
      components[4] == "releases"
    else {
      return nil
    }

    let owner = components[2]
    let repository = components[3]
    if components[5] == "latest" {
      return URL(string: "https://github.com/\(owner)/\(repository)/releases/latest")
    }

    guard components.count >= 7, components[5] == "tags" else { return nil }
    let tag = components[6]
    return URL(string: "https://github.com/\(owner)/\(repository)/releases/tag/\(tag)")
  }

  nonisolated static func githubReleaseBodyHTML(fromHTML html: String) -> String? {
    guard
      let markerRange = html.range(of: #"data-test-selector="body-content""#)
        ?? html.range(of: #"data-test-selector='body-content'"#)
    else {
      return nil
    }

    guard
      let openingDivRange = html[..<markerRange.lowerBound].range(
        of: "<div", options: [.backwards, .caseInsensitive]),
      let openingTagEndRange = html.range(
        of: ">", range: openingDivRange.lowerBound..<html.endIndex)
    else {
      return nil
    }

    var depth = 1
    var searchStart = openingTagEndRange.upperBound
    while searchStart < html.endIndex {
      let nextOpeningDiv = html.range(
        of: "<div", options: .caseInsensitive, range: searchStart..<html.endIndex)
      let nextClosingDiv = html.range(
        of: "</div>", options: .caseInsensitive, range: searchStart..<html.endIndex)

      guard let closingDiv = nextClosingDiv else {
        return nil
      }

      if let openingDiv = nextOpeningDiv, openingDiv.lowerBound < closingDiv.lowerBound {
        depth += 1
        searchStart = openingDiv.upperBound
        continue
      }

      depth -= 1
      if depth == 0 {
        return String(html[openingTagEndRange.upperBound..<closingDiv.lowerBound])
          .trimmingCharacters(in: .whitespacesAndNewlines)
      }

      searchStart = closingDiv.upperBound
    }

    return nil
  }

  nonisolated static func isLikelyDownloadURL(_ url: URL) -> Bool {
    ReleaseNotesProviderConstants.downloadExtensions.contains(url.pathExtension.lowercased())
  }

  nonisolated static func deduplicating(title: String?, in body: String) -> String {
    guard let title = title?.trimmingCharacters(in: .whitespacesAndNewlines), !title.isEmpty else {
      return body
    }

    let normalizedTitle = ReleaseNotesMarkup.normalizedReleaseLine(title)
    let lines = body.components(separatedBy: .newlines).drop { line in
      ReleaseNotesMarkup.normalizedReleaseLine(line) == normalizedTitle
    }

    return lines.joined(separator: "\n").trimmingCharacters(in: .whitespacesAndNewlines)
  }

}

struct GitHubRelease: Decodable {
  let name: String?
  let body: String
  let tagName: String?

  enum CodingKeys: String, CodingKey {
    case name, body
    case tagName = "tag_name"
  }

  /// A moving latest URL can describe a newer release than the selected app.
  func matches(version: String?) -> Bool {
    func normalized(_ value: String?) -> [Substring]? {
      guard let value else { return nil }
      let number = value.first == "v" || value.first == "V" ? value.dropFirst() : value[...]
      guard number.first?.isNumber == true else { return nil }
      var parts = number.split(separator: ".", omittingEmptySubsequences: false)
      while parts.count > 2, parts.last == "0" { parts.removeLast() }
      return parts
    }
    guard let tag = normalized(tagName) else { return false }
    return tag == normalized(version)
  }
}

struct ChangelogContent: Sendable {
  let text: String
  let baseURL: URL
}

final class ResolvedReleaseNotesBox: NSObject {
  weak var app: App?
  let value: ResolvedReleaseNotes

  init(_ value: ResolvedReleaseNotes, for app: App) {
    self.app = app
    self.value = value
  }
}

final class ReleaseNotesCacheKey: NSObject {
  private let baseIdentifier: String
  let selectionIdentifier: String

  init(app: App) {
    let installedVersionKey: String
    if app.source == .appStore, case .html(let html) = app.releaseNotes, !html.isEmpty,
      let remote = app.remoteVersion, app.version.comparisonForUpdate(to: remote) != .newer,
      let release = remote.versionNumber, release == app.releaseNotesVersion.versionNumber
    {
      // Store notes describe the same release before and after its package is installed.
      installedVersionKey = "app-store-release"
    } else {
      installedVersionKey = app.version.debugDescription
    }
    baseIdentifier = [
      "vendor-fallback-v4",
      app.bundleIdentifier,
      app.identifier.absoluteString,
      installedVersionKey,
      app.remoteVersion?.debugDescription ?? "",
      app.releaseNotes?.cacheIdentifier ?? "",
    ].joined(separator: "\u{1f}")
    selectionIdentifier = baseIdentifier + "\u{1f}" + String(ReleaseNotesSourceCatalog.revision)
  }

  // A process-local revision can repeat across launches with different catalog or Electron URLs.
  func persistentIdentifier(catalog: App.Update.ReleaseNotes?) -> String {
    baseIdentifier + "\u{1f}" + (catalog?.cacheIdentifier ?? "")
  }

  override var hash: Int { selectionIdentifier.hashValue }

  override func isEqual(_ object: Any?) -> Bool {
    (object as? ReleaseNotesCacheKey)?.selectionIdentifier == selectionIdentifier
  }
}

extension App.Update.ReleaseNotes {
  var cacheIdentifier: String {
    switch self {
    case .url(let url):
      return "url:\(url.absoluteString)"
    case .html(let string):
      return "html:\(ReleaseNotesStableDigest.hex(of: Data(string.utf8)))"
    case .genericMetadata(let string):
      return "homebrew-metadata:\(ReleaseNotesStableDigest.hex(of: Data(string.utf8)))"
    case .githubRelease(let apiURL, let fallbackHTML):
      let fallbackDigest =
        fallbackHTML.map { ReleaseNotesStableDigest.hex(of: Data($0.utf8)) } ?? ""
      return "github:\(apiURL.absoluteString):\(fallbackDigest)"
    case .changelog(let urls, let versionPrefix, let allowsLatestFallback, let fallbackHTML):
      let urlList = urls.map(\.absoluteString).joined(separator: "|")
      let fallbackDigest =
        fallbackHTML.map { ReleaseNotesStableDigest.hex(of: Data($0.utf8)) } ?? ""
      return "changelog:\(urlList):\(versionPrefix ?? ""):\(allowsLatestFallback):\(fallbackDigest)"
    }
  }
}

// Use installed-payload notes unless a newer update is actually available.
extension App {
  var releaseNotesVersion: Version { updateAvailable ? (remoteVersion ?? version) : version }
}
