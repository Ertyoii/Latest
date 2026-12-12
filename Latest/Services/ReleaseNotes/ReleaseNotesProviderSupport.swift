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

}

extension ReleaseNotesRemote {
  static func githubReleaseAPIURL(owner: String, repository: String, tag: String? = nil) -> URL? {
    func validComponent(_ component: String) -> Bool {
      !component.isEmpty && component != "." && component != ".."
        && component.allSatisfy {
          $0.isLetter || $0.isNumber || $0 == "-" || $0 == "_" || $0 == "."
        }
    }
    guard validComponent(owner), validComponent(repository) else { return nil }
    let releases = URL(string: "https://api.github.com/repos")!
      .appending(component: owner)
      .appending(component: repository)
      .appending(component: "releases")
    guard let tag else { return releases.appending(component: "latest") }
    guard !tag.isEmpty, tag != ".", tag != ".." else { return nil }
    return releases.appending(component: "tags").appending(component: tag)
  }

  static func githubReleaseWebURL(fromAPIURL apiURL: URL) -> URL? {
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

    let releases = URL(string: "https://github.com")!
      .appending(component: components[2])
      .appending(component: components[3])
      .appending(component: "releases")
    if components.count == 6, components[5] == "latest" {
      return releases.appending(component: "latest")
    }

    guard components.count >= 7, components[5] == "tags" else { return nil }
    // A decoded tag may contain slashes or URL delimiters. Encode it once
    // as a complete tag, including every component of an unescaped ref.
    let tag = components.dropFirst(6).joined(separator: "/")
    return releases.appending(component: "tag").appending(component: tag)
  }

  static func githubReleaseBodyHTML(fromHTML html: String) -> String? {
    guard
      let body = ReleaseNotesMarkup.firstElement(
        in: html, tag: .div, withAttribute: ("data-test-selector", "body-content"))
    else { return nil }
    return String(html[body.contentRange]).trimmingCharacters(in: .whitespacesAndNewlines)
  }

  static func isLikelyDownloadURL(_ url: URL) -> Bool {
    ReleaseNotesProviderConstants.downloadExtensions.contains(url.pathExtension.lowercased())
  }

  static func deduplicating(title: String?, in body: String) -> String {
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
  let body: String?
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
      return "html:\(SHA256Hex.digest(of: string))"
    case .genericMetadata(let string):
      return "homebrew-metadata:\(SHA256Hex.digest(of: string))"
    case .githubRelease(let apiURL, let fallbackHTML):
      let fallbackDigest =
        fallbackHTML.map { SHA256Hex.digest(of: $0) } ?? ""
      return "github:\(apiURL.absoluteString):\(fallbackDigest)"
    case .changelog(let urls, let versionPrefix, let allowsLatestFallback, let fallbackHTML):
      let urlList = urls.map(\.absoluteString).joined(separator: "|")
      let fallbackDigest =
        fallbackHTML.map { SHA256Hex.digest(of: $0) } ?? ""
      return "changelog:\(urlList):\(versionPrefix ?? ""):\(allowsLatestFallback):\(fallbackDigest)"
    }
  }
}

// Use installed-payload notes unless a newer update is actually available.
extension App {
  var releaseNotesVersion: Version { updateAvailable ? (remoteVersion ?? version) : version }
}
