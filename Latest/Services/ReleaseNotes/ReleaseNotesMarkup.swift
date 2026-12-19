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
      pattern: #"\bv?\d+(?:\.\d+)+\b"#, options: .caseInsensitive)
    static let namedDate = try! NSRegularExpression(
      pattern:
        #"\b(?:Jan|Feb|Mar|Apr|May|Jun|Jul|Aug|Sep|Oct|Nov|Dec)[a-z]*\s+\d{1,2},?\s+\d{4}\b"#,
      options: .caseInsensitive)
    static let isoDate = try! NSRegularExpression(pattern: #"\b\d{4}-\d{2}-\d{2}\b"#)
    static let firstRawURL = try! NSRegularExpression(pattern: #"https?://[^\s<>\"']+"#)
    static let nonBodyLine = try! NSRegularExpression(
      pattern:
        #"(?i)^(?:download\b|extended stable\b|release date\h*:|requires\b|for Intel & Apple|macOS.*Version|What's New in|What’s New in)|\brequires\s*$"#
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
    guard !Task.isCancelled, markup.utf8.count <= ReleaseNotesFetcher.maximumMarkupSize,
      let preparedMarkup = prepare(markup, baseURL: baseURL, relevantVersion: relevantVersion),
      !Task.isCancelled
    else {
      return .failure(LatestError.releaseNotesUnavailable)
    }
    return .success(preparedMarkup)
  }

  static func githubContent(
    from markup: String, title: String?, baseURL: URL?, relevantVersion: String?
  ) -> ReleaseNotesContent? {
    guard isUsefulReleaseNotesText(markup, relevantVersion: relevantVersion) else { return nil }
    let title = title?.trimmingCharacters(in: .whitespacesAndNewlines)
    let source = [title, markup].compactMap { $0 }.filter { !$0.isEmpty }.joined(separator: "\n\n")
    // This release was selected by tag. Versioned links inside it are not boundaries.
    return try? attributedString(from: source, baseURL: baseURL).get()
  }

  private static func prepare(_ markup: String, baseURL: URL?, relevantVersion: String?)
    -> ReleaseNotesContent?
  {

    let trimmedMarkup = markup.trimmingCharacters(in: .whitespacesAndNewlines)
    guard !trimmedMarkup.isEmpty else { return nil }

    let isHTML = trimmedMarkup.containsHTMLTag
    let source = isHTML ? trimmedMarkup : normalizedPlainText(trimmedMarkup)
    let selected: String?
    if let relevantVersion, isHTML {
      selected = relevantChangelogText(
        fromHTML: source, version: relevantVersion,
        pageURL: baseURL ?? URL(fileURLWithPath: "/"), allowFirstSectionFallback: false)
      if (baseURL?.releaseNotesSite ?? .other) != .other && selected == nil { return nil }
    } else {
      selected = relevantText(
        from: source, version: relevantVersion, allowFirstSectionFallback: false)
    }
    let normalizedMarkup = removingDuplicateLeadingLines(selected ?? source)
    let markdown: String
    if normalizedMarkup.containsHTMLTag {
      guard
        let converted = ReleaseNotesDocument.markdown(fromHTML: normalizedMarkup, baseURL: baseURL)
      else { return nil }
      markdown = converted
    } else if prefersMarkdown(normalizedMarkup) {
      markdown = structuredMarkdown(normalizedMarkup)
    } else {
      markdown = normalizedMarkup.replacingOccurrences(of: "\n", with: "  \n")
    }
    // A versionless appcast body is valid. An unmatched release history or
    // a page of version links must never be shown as a single release.
    if relevantVersion != nil, selected == nil, containsReleaseHistory(markdown) { return nil }
    // Validate the visible content once. Nested list markup can otherwise look
    // like a page full of empty separators before HTML conversion.
    guard
      (baseURL?.releaseNotesSite == .zed
        && ZedReleaseNotesExtractor.isUsefulZedReleaseArticleText(normalizedMarkup))
        || isUsefulReleaseNotesText(markdown, relevantVersion: relevantVersion)
    else { return nil }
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
