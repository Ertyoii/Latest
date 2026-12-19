//
//  ReleaseNotesPipeline.swift
//  Latest
//
//  Created by ertyoii on 18.07.26.
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-07-18.
//  Licensed under GPL-3.0; see LICENSE.md.

import Foundation

enum ReleaseNotesProvenance: String, Sendable {
  case appStore
  case bundledFallback
  case changelog
  case githubRelease
  case homebrewMetadata
  case remoteURL
  case sparkleEmbedded
  case webKit
}

enum ReleaseNotesQuality: Int, Comparable, Sendable {
  case rejected
  case genericMetadata
  case degraded
  case genuine

  static func < (lhs: ReleaseNotesQuality, rhs: ReleaseNotesQuality) -> Bool {
    lhs.rawValue < rhs.rawValue
  }
}

struct ResolvedReleaseNotes: Sendable {
  let content: ReleaseNotesContent
  let quality: ReleaseNotesQuality
  let provenance: ReleaseNotesProvenance
}

struct ReleaseNotesPipeline: Sendable {
  let remote: ReleaseNotesRemote

  @concurrent
  func resolve(
    _ primary: App.Update.ReleaseNotes, fallback: App.Update.ReleaseNotes?, for app: App
  ) async -> Result<ResolvedReleaseNotes, Error> {
    let first = await load(primary, for: app)
    let quality = (try? first.get().quality) ?? .rejected
    guard !Task.isCancelled, quality < .genuine, let fallback,
      fallback.cacheIdentifier != primary.cacheIdentifier,
      case .success(let alternative) = await load(fallback, for: app),
      alternative.quality > quality
    else { return first }
    return .success(alternative)
  }

  private func load(_ source: App.Update.ReleaseNotes, for app: App) async
    -> Result<ResolvedReleaseNotes, Error>
  {
    let version = app.releaseNotesVersion
    let number = version.versionNumber ?? version.buildNumber
    do {
      try Task.checkCancellation()
      let notes: ResolvedReleaseNotes
      switch source {
      case .html(let markup):
        notes = try render(
          markup, version: number,
          provenance: app.source == .appStore ? .appStore : .sparkleEmbedded)
      case .genericMetadata(let markup):
        notes = try render(
          markup, version: number,
          provenance: .homebrewMetadata, quality: .genericMetadata)
      case .githubRelease(let url, let fallback):
        notes = try await remote.githubReleaseNotes(
          from: url, relevantVersion: number, fallbackHTML: fallback
        ).get()
      case .url(let url) where url.releaseNotesSite == .other:
        notes = try await directNotes(from: url, version: version.versionNumber)
      case .url(let url):
        notes = try await changelog(
          from: [url], version: number, allowsLatest: false,
          fallback: nil, quality: .genuine)
      case .changelog(let urls, let prefix, let allowsLatest, let fallback):
        let broad = prefix.map { !ReleaseNotesMarkup.versionCandidates(from: number).contains($0) }
        notes = try await changelog(
          from: urls, version: prefix ?? version.versionNumber,
          allowsLatest: allowsLatest, fallback: fallback,
          quality: allowsLatest || broad == true ? .degraded : .genuine)
      }
      guard !notes.content.isBlank else { throw LatestError.releaseNotesUnavailable }
      return .success(notes)
    } catch {
      return .failure(error)
    }
  }

  private func directNotes(from url: URL, version: String?) async throws -> ResolvedReleaseNotes {
    let html: String
    let provenance: ReleaseNotesProvenance
    do {
      html = try await remote.fetchHTML(from: url)
      provenance = .remoteURL
    } catch FetchHTMLError.unusableText {
      throw LatestError.releaseNotesUnavailable
    } catch {
      try Task.checkCancellation()
      html = try await WebContentLoader.content(from: url)
      provenance = .webKit
    }
    if let notes = try? render(html, baseURL: url, version: version, provenance: provenance) {
      return notes
    }
    guard let linked = await remote.linkedChangelog(in: html, at: url, version: version)
    else { throw LatestError.releaseNotesUnavailable }
    return try render(linked.text, baseURL: linked.baseURL, provenance: .changelog)
  }

  private func changelog(
    from urls: [URL], version: String?, allowsLatest: Bool, fallback: String?,
    quality: ReleaseNotesQuality
  ) async throws -> ResolvedReleaseNotes {
    if let content = await remote.fetchChangelogContent(
      from: urls, versionPrefix: version, allowsLatestFallback: allowsLatest)
    {
      return try render(
        content.text, baseURL: content.baseURL, provenance: .changelog, quality: quality)
    }
    if let fallback {
      return try render(
        fallback, version: version, provenance: .bundledFallback, quality: .degraded)
    }

    // Dynamic pages may populate their release history after navigation.
    var seen = Set<URL>()
    for url in urls where ReleaseNotesFetcher.permits(url) && seen.insert(url).inserted {
      try Task.checkCancellation()
      guard
        let text = try? await WebContentLoader.content(
          from: url,
          extractContent: { @concurrent html in
            ReleaseNotesMarkup.relevantChangelogText(
              fromHTML: html, version: version, pageURL: url,
              allowFirstSectionFallback: allowsLatest)
          }), let notes = try? render(text, baseURL: url, provenance: .webKit, quality: quality)
      else { continue }
      return notes
    }
    throw LatestError.releaseNotesUnavailable
  }

  private func render(
    _ markup: String, baseURL: URL? = nil, version: String? = nil,
    provenance: ReleaseNotesProvenance, quality: ReleaseNotesQuality = .genuine
  ) throws -> ResolvedReleaseNotes {
    try Task.checkCancellation()
    let content = try ReleaseNotesMarkup.attributedString(
      from: markup, baseURL: baseURL, relevantVersion: version
    ).get()
    return ResolvedReleaseNotes(content: content, quality: quality, provenance: provenance)
  }
}

struct ReleaseNotesFetchResponse: Sendable {
  let data: Data
  let response: URLResponse
}

protocol ReleaseNotesHTTPDataLoading: Sendable {
  func load(_ request: URLRequest, maximumResponseSize: Int) async throws
    -> ReleaseNotesFetchResponse
}

struct URLSessionReleaseNotesHTTPDataLoader: ReleaseNotesHTTPDataLoading {
  let session: URLSession

  init(session: URLSession = .shared) {
    self.session = session
  }

  func load(_ request: URLRequest, maximumResponseSize: Int) async throws
    -> ReleaseNotesFetchResponse
  {
    do {
      let (data, response) = try await session.data(
        for: request, maximumResponseSize: maximumResponseSize)
      return ReleaseNotesFetchResponse(data: data, response: response)
    } catch let error as URLError where error.code == .dataLengthExceedsMaximum {
      throw ReleaseNotesFetchError.oversized
    }
  }
}

enum ReleaseNotesFetchError: Error, Equatable {
  case invalidResponse
  case oversized
  case unusableText
}

struct ReleaseNotesFetcher: Sendable {
  static let maximumMarkupSize = 2 * 1_024 * 1_024
  private static let downloadExtensions: Set<String> = [
    "7z", "bz2", "dmg", "exe", "gz", "msi", "msp", "pkg", "rar", "tbz", "tgz", "xip", "xz", "zip",
  ]

  private let loader: any ReleaseNotesHTTPDataLoading
  private let maximumResponseSize: Int

  init(
    loader: any ReleaseNotesHTTPDataLoading = URLSessionReleaseNotesHTTPDataLoader(),
    maximumResponseSize: Int = Self.maximumMarkupSize
  ) {
    self.loader = loader
    self.maximumResponseSize = maximumResponseSize
  }

  static func permits(_ url: URL) -> Bool {
    url.isHTTPSWithoutCredentials && !downloadExtensions.contains(url.pathExtension.lowercased())
  }

  static func validate(_ response: URLResponse, maximumSize: Int) throws {
    guard let response = response as? HTTPURLResponse, response.statusCode == 200,
      let finalURL = response.url, permits(finalURL)
    else { throw ReleaseNotesFetchError.invalidResponse }
    guard response.expectedContentLength <= Int64(maximumSize) else {
      throw ReleaseNotesFetchError.oversized
    }
    if let mimeType = response.mimeType?.lowercased(),
      !mimeType.hasPrefix("text/"),
      ![
        "application/atom+xml",
        "application/json",
        "application/rss+xml",
        "application/xhtml+xml",
        "application/xml",
      ].contains(mimeType)
    {
      throw ReleaseNotesFetchError.invalidResponse
    }
  }

  @concurrent
  func fetchMarkup(
    from url: URL,
    accept: String = "text/html,application/xhtml+xml,application/xml;q=0.9,text/plain;q=0.9"
  ) async throws -> String {
    guard Self.permits(url) else { throw ReleaseNotesFetchError.invalidResponse }
    var request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 6)
    request.setValue(accept, forHTTPHeaderField: "Accept")
    request.setValue("Latest", forHTTPHeaderField: "User-Agent")
    let result = try await loader.load(request, maximumResponseSize: maximumResponseSize)

    try Task.checkCancellation()
    try Self.validate(result.response, maximumSize: maximumResponseSize)
    guard result.data.count <= maximumResponseSize else { throw ReleaseNotesFetchError.oversized }
    let declaredEncoding = result.response.textEncodingName.flatMap(
      String.Encoding.ianaCharacterSetName)
    let text =
      declaredEncoding.flatMap { String(data: result.data, encoding: $0) } ?? String(
        data: result.data, encoding: .utf8) ?? String(data: result.data, encoding: .isoLatin1)
    guard let text,
      !text.unicodeScalars.allSatisfy({ CharacterSet.whitespacesAndNewlines.contains($0) }),
      !ReleaseNotesMarkup.looksLikeBinaryOrMojibakeText(text)
    else {
      throw ReleaseNotesFetchError.unusableText
    }
    return text
  }
}

extension String.Encoding {
  fileprivate static func ianaCharacterSetName(_ name: String) -> String.Encoding? {
    let encoding = CFStringConvertIANACharSetNameToEncoding(name as CFString)
    guard encoding != kCFStringEncodingInvalidId else { return nil }
    return String.Encoding(rawValue: CFStringConvertEncodingToNSStringEncoding(encoding))
  }
}
