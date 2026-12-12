//
//  ReleaseNotesMarkup.swift
//  Latest
//
//  Structural split from the original implementation.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-08-29.
//  Licensed under GPL-3.0; see LICENSE.md.

import Foundation
import OSLog

struct StructuredArticle: Decodable {
  let articleBody: String?
}

enum ReleaseNotesMarkup {
  // These developer-authored literals are exercised by markup tests. An invalid
  // pattern is a programming error; it must not silently disable extraction.
  // swiftlint:disable force_try
  enum Regexes {
    static let rawURL = try! NSRegularExpression(pattern: #"https?://\S+"#)
    static let versionNumber = try! NSRegularExpression(
      pattern: #"\bv?\d+(?:\.\d+){1,}(?:\.\d+)?\b"#, options: .caseInsensitive)
    static let namedDate = try! NSRegularExpression(
      pattern:
        #"\b(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\s+\d{1,2},?\s+\d{4}\b"#,
      options: .caseInsensitive)
    static let isoDate = try! NSRegularExpression(pattern: #"\b\d{4}-\d{2}-\d{2}\b"#)
    static let firstRawURL = try! NSRegularExpression(pattern: #"https?://[^\s<>\"']+"#)
    static let nonBodyLine = try! NSRegularExpression(
      pattern:
        #"(?i)^(?:download\b|extended stable\b|requires\b|for Intel & Apple|macOS.*Version|What's New in|What’s New in)|\brequires\s*$"#
    )
    static let mdxDeclaration = try! NSRegularExpression(pattern: #"(?i)^(import|export)\s+"#)
    static let codeLabel = try! NSRegularExpression(pattern: #"`([^`\n]+)`"#)
    static let boldLabel = try! NSRegularExpression(pattern: #"\*\*([^*]+)\*\*"#)
    static let strongLabel = try! NSRegularExpression(pattern: #"__([^_]+)__"#)
    static let markdownDisclosureTag = try! NSRegularExpression(
      pattern: #"(?i)</?(?:details|summary)\b"#)
  }
  // swiftlint:enable force_try

  static func replacingMatches(
    in string: String,
    matching regex: NSRegularExpression,
    with replacement: String
  ) -> String {
    regex.stringByReplacingMatches(
      in: string,
      range: NSRange(string.startIndex..<string.endIndex, in: string),
      withTemplate: replacement
    )
  }

  static let genericReleaseNoteWords: Set<String> = [
    "changelog", "changes", "details", "history", "latest", "link", "links",
    "more", "note", "notes", "public", "recent", "release", "releases",
    "version", "versions", "view", "whats", "what",
  ]
  static let releaseSentenceBodyVerbs: Set<String> = [
    "adds", "allows", "applies", "brings", "changes", "fixes",
    "improves", "introduces", "lets", "makes", "resolves", "updates",
  ]
  static let repeatedHeadingBodyVerbs: Set<String> = [
    "adds", "allows", "applies", "are", "brings", "can", "changes",
    "fixes", "has", "have", "improves", "introduces", "is", "lets",
    "makes", "now", "updates", "uses", "was", "were", "will",
  ]
  static let versionNavigationWords: Set<String> = [
    "versions", "version", "channel", "stable", "preview", "releases",
  ]
  static let zedReleaseChromeLines: Set<String> = [
    "linux", "loading...", "loading…", "macos", "windows",
  ]
  static let webPageChromeReleaseTerms = [
    "fixed", "improved", "added", "release", "changelog", "change log", "bug", "security",
    "resolved",
  ]

  static func attributedString(from markup: String, baseURL: URL?, relevantVersion: String? = nil)
    -> ReleaseNotesProvider.ReleaseNotes
  {
    let signpostID = releaseNotesSignposter.makeSignpostID()
    let interval = releaseNotesSignposter.beginInterval("Render Release Notes", id: signpostID)
    defer { releaseNotesSignposter.endInterval("Render Release Notes", interval) }
    guard let preparedMarkup = prepare(markup, baseURL: baseURL, relevantVersion: relevantVersion)
    else {
      return .failure(LatestError.releaseNotesUnavailable)
    }
    return .success(preparedMarkup)
  }

  @concurrent
  static func attributedStringByPreparingOffMain(
    from markup: String,
    baseURL: URL?,
    relevantVersion: String?
  ) async -> ReleaseNotesProvider.ReleaseNotes {
    let preparedMarkup = withPreparationInterval {
      prepare(markup, baseURL: baseURL, relevantVersion: relevantVersion)
    }
    guard let preparedMarkup else {
      return .failure(LatestError.releaseNotesUnavailable)
    }
    return .success(preparedMarkup)
  }

  @concurrent
  static func githubAttributedStringByPreparingOffMain(
    from markup: String,
    title: String?,
    baseURL: URL?,
    relevantVersion: String?
  ) async -> ReleaseNotesProvider.ReleaseNotes? {
    let preparedMarkup = withPreparationInterval {
      guard isUsefulReleaseNotesText(markup, relevantVersion: relevantVersion) else {
        return nil
      }

      let title = title?.trimmingCharacters(in: .whitespacesAndNewlines)
      let renderedMarkup = [title, markup].compactMap { $0 }.filter { !$0.isEmpty }
        .joined(separator: "\n\n")
      // The API/tag page already selected this release. Version mentions in links
      // or download buttons must not replace its body with a trailing fragment.
      return prepare(renderedMarkup, baseURL: baseURL, relevantVersion: nil)
    }
    guard let preparedMarkup else { return nil }
    return .success(preparedMarkup)
  }

  @concurrent
  static func attributedStringFromChangelogByPreparingOffMain(
    fromHTML html: String,
    baseURL: URL,
    relevantVersion: String?,
    allowFirstSectionFallback: Bool
  ) async -> ReleaseNotesProvider.ReleaseNotes? {
    let preparedMarkup = withPreparationInterval {
      guard
        let relevantText = relevantChangelogText(
          fromHTML: html,
          version: relevantVersion,
          pageURL: baseURL,
          allowFirstSectionFallback: allowFirstSectionFallback
        )
      else { return nil }
      return prepare(relevantText, baseURL: baseURL, relevantVersion: nil)
    }
    guard let preparedMarkup else { return nil }
    return .success(preparedMarkup)
  }

  private static func withPreparationInterval(
    _ operation: () -> ReleaseNotesContent?
  ) -> ReleaseNotesContent? {
    guard !Task.isCancelled else { return nil }
    let signpostID = releaseNotesSignposter.makeSignpostID()
    let interval = releaseNotesSignposter.beginInterval("Prepare Release Notes", id: signpostID)
    defer { releaseNotesSignposter.endInterval("Prepare Release Notes", interval) }
    let text = operation()
    return Task.isCancelled ? nil : text
  }

  private static func prepare(_ markup: String, baseURL: URL?, relevantVersion: String?)
    -> ReleaseNotesContent?
  {

    let trimmedMarkup = markup.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedMarkup.isEmpty else { return nil }

    let isHTML = trimmedMarkup.containsHTMLTag
    let sourceMarkup = isHTML ? trimmedMarkup : Self.normalizedPlainText(trimmedMarkup)
    let markup: String
    if isHTML || sourceMarkup.containsHTMLTag,
      let relevantVersion,
      let text = Self.relevantChangelogText(
        fromHTML: sourceMarkup, version: relevantVersion,
        pageURL: baseURL ?? URL(fileURLWithPath: "/"), allowFirstSectionFallback: false)
    {
      markup = text
    } else {
      markup =
        Self.relevantText(
          from: sourceMarkup, version: relevantVersion, allowFirstSectionFallback: false)
        ?? sourceMarkup
    }

    let normalizedMarkup = Self.removingDuplicateLeadingLines(markup)
    let isValidatedZedArticle =
      baseURL?.releaseNotesSite == .zed
      && ZedReleaseNotesExtractor.isUsefulZedReleaseArticleText(normalizedMarkup)
    guard
      isValidatedZedArticle
        || Self.isUsefulReleaseNotesText(normalizedMarkup, relevantVersion: relevantVersion)
    else {
      return nil
    }

    let markdown: String
    if Self.prefersMarkdown(normalizedMarkup) {
      markdown = Self.structuredMarkdown(normalizedMarkup)
    } else if !normalizedMarkup.containsHTMLTag {
      markdown = normalizedMarkup.replacingOccurrences(of: "\n", with: "  \n")
    } else {
      guard
        let converted = ReleaseNotesDocument.markdown(fromHTML: normalizedMarkup, baseURL: baseURL),
        isUsefulReleaseNotesText(converted)
      else { return nil }
      markdown = converted
    }
    return ReleaseNotesDocument.prepare(markdown, baseURL: baseURL)
  }

}

extension String {

  var containsHTMLTag: Bool {
    guard utf8.contains(UInt8(ascii: "<")) else { return false }
    // Markdown can contain inline HTML/MDX. Do not flatten the whole document
    // simply because a later paragraph includes a tag.
    let trimmed = trimmingCharacters(in: .whitespacesAndNewlines)
    if !trimmed.hasPrefix("<"),
      trimmed.range(of: #"(?m)^\h*(?:#{1,6} |[-*] |---\h*$)"#, options: .regularExpression) != nil
    {
      return false
    }
    return range(
      of: #"<\s*/?\s*(html|body|p|br|div|span|ul|ol|li|h[1-6]|a|strong|em|table)\b"#,
      options: [.regularExpression, .caseInsensitive]) != nil
  }

}

extension ReleaseNotesContent {
  func mapToResolved(
    quality: ReleaseNotesQuality,
    provenance: ReleaseNotesProvenance
  ) -> ResolvedReleaseNotes {
    ResolvedReleaseNotes(content: self, quality: quality, provenance: provenance)
  }
}
