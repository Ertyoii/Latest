//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-09-05.
//  Licensed under GPL-3.0; see LICENSE.md.

import Foundation

extension ReleaseNotesMarkup {
  static func relevantText(
    from text: String, version: String?, allowFirstSectionFallback: Bool,
    preferredSuffix: String? = nil
  ) -> String? {
    let versionCandidates = Self.versionCandidates(from: version)
    guard !versionCandidates.isEmpty || allowFirstSectionFallback else { return nil }
    // App Store notes often describe only the current release and omit the
    // version. Every numeric candidate must contain its shortest prefix.
    if !allowFirstSectionFallback, let prefix = Self.numericPrefix(of: versionCandidates) {
      var source = text
      guard source.withUTF8({ bytes in prefix.withUnsafeBufferPointer { bytes.containsBytes($0) } })
      else { return nil }
    }
    let lines = text.components(separatedBy: .newlines)
    var startIndex: Int?

    if let matcher = versionMatcher(versionCandidates, suffix: preferredSuffix) {
      // Only a release label can select a version. Body references, linked
      // downloads and issue descriptions may mention entirely different builds.
      for (index, line) in lines.enumerated() {
        let range = NSRange(location: 0, length: line.utf16.count)
        guard matcher.firstMatch(in: line, range: range) != nil,
          !looksLikeVersionNavigation(line, at: index, in: lines)
        else { continue }
        let label = cleaningInlineMarkdown(in: line).trimmingCharacters(in: .whitespaces)
        guard
          matcher.firstMatch(in: label, range: NSRange(location: 0, length: label.utf16.count))
            != nil
        else { continue }
        if looksLikeVersionBoundary(label) || looksLikeDateReleaseBoundary(label) {
          if label.hasPrefix("#") || preferredSuffix != nil {
            startIndex = index
            break
          }
          if startIndex == nil { startIndex = index }
        } else if let preferredSuffix, label.hasSuffix(" " + preferredSuffix), startIndex == nil {
          startIndex = index
        }
      }
    }

    if startIndex == nil, allowFirstSectionFallback, preferredSuffix == nil {
      startIndex = lines.firstIndex(where: looksLikeReleaseBoundary)
    }

    guard let startIndex else { return nil }
    let startLine = lines[startIndex]
    let shouldEndAtVersionBoundary = Self.looksLikeVersionBoundary(startLine)
    let headingLevel = startLine.prefix(while: { $0 == "#" }).count
    var hasBody = false
    var endIndex = lines.endIndex
    for index in (startIndex + 1)..<lines.endIndex {
      let line = lines[index]
      let isDate = Self.looksLikeDateReleaseBoundary(line)
      let isImmediateDateAfterBareVersion = !hasBody && isDate
      let nestedHeading = headingLevel > 0 && line.prefix(while: { $0 == "#" }).count > headingLevel
      let isBoundary =
        (!nestedHeading && looksLikeVersionBoundary(line))
        || (isDate && (!shouldEndAtVersionBoundary || hasBody))

      if isBoundary
        && (hasBody || !lineContainsVersionCandidate(line, candidates: versionCandidates))
      {
        endIndex = index
        break
      }
      if !line.trimmingCharacters(in: .whitespaces).isEmpty && !isImmediateDateAfterBareVersion {
        hasBody = true
      }
    }

    return lines[startIndex..<endIndex].joined(separator: "\n")
  }

  static func containsReleaseHistory(_ text: String) -> Bool {
    guard text.utf8.contains(UInt8(ascii: ".")) else { return false }
    var labels = 0
    for (index, line) in text.split(separator: "\n").enumerated() {
      guard line.utf8.contains(UInt8(ascii: ".")), line.utf8.count < 512 else { continue }
      let label = cleaningInlineMarkdown(in: String(line)).trimmingCharacters(in: .whitespaces)
      if label.range(
        of: #"(?i)^(?:#{1,6}\h+)?(?:version\h+|release\h+)?v?\d+(?:\.\d+)+(?:\h*|\h+[-:(–—].*)$"#,
        options: .regularExpression) != nil
      {
        return true
      }
      if looksLikeVersionBoundary(label) {
        // A feature name such as “Smart Group 3.0” can have its own version.
        if index == 0, label.hasPrefix("#"), label.last?.isNumber == true { return true }
        labels += 1
        if labels > 1 { return true }
      }
    }
    return false
  }

  private static func versionMatcher(_ candidates: [String], suffix: String? = nil)
    -> NSRegularExpression?
  {
    guard !candidates.isEmpty else { return nil }
    let versions = candidates.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "|")
    let ending =
      suffix.map { #"\s+\#(NSRegularExpression.escapedPattern(for: $0))([^\w]|\z)"# }
      ?? #"([^\w.]|\z)"#
    return try? NSRegularExpression(
      pattern: #"(^|[^\w.])v?(?:\#(versions))"# + ending, options: .caseInsensitive)
  }

  static func lineContainsVersionCandidate(_ line: String, candidates: [String]) -> Bool {
    let range = NSRange(location: 0, length: line.utf16.count)
    return versionMatcher(candidates)?.firstMatch(in: line, range: range) != nil
  }

  static func versionCandidates(from version: String?) -> [String] {
    guard let version = version?.trimmingCharacters(in: .whitespacesAndNewlines), !version.isEmpty
    else {
      return []
    }

    var candidates = [version]
    var parts = version.split(separator: ".").map(String.init)
    while parts.count > 2, parts.last == "0" {
      parts.removeLast()
      candidates.append(parts.joined(separator: "."))
    }
    return candidates
  }

  private static func looksLikeReleaseBoundary(_ line: String) -> Bool {
    Self.looksLikeVersionBoundary(line) || Self.looksLikeDateReleaseBoundary(line)
  }

  static func looksLikeDateReleaseBoundary(_ line: String) -> Bool {
    guard line.utf8.count >= 9 else { return false }
    var line = line.trimmingCharacters(in: .whitespaces)
    if line.hasPrefix("#") {
      line = line.replacingOccurrences(
        of: #"^#{1,6}\s+"#, with: "", options: .regularExpression)
    }
    if line.hasPrefix("[") { line = cleaningInlineMarkdown(in: line) }
    guard let first = line.utf8.first,
      (65...90).contains(first)
        || (48...57).contains(first) || first >= 128
    else { return false }
    return line.range(
      of:
        #"^(?:[A-Z][a-z]+ \d{1,2},? \d{4}|\d{4} [A-Z][a-z]+ \d{1,2}|\d{4}-\d{2}-\d{2})(?:\s*(?:·.*|version\b.*))?\s*$"#,
      options: .regularExpression) != nil
  }

  static func looksLikeVersionBoundary(_ line: String) -> Bool {
    guard line.utf8.contains(UInt8(ascii: ".")) else { return false }
    let line = line.trimmingCharacters(in: .whitespaces)
    guard !line.hasPrefix("-"), !line.hasPrefix("•") else { return false }
    var label = cleaningInlineMarkdown(in: line)
    if label.hasPrefix("#") {
      label = label.replacingOccurrences(
        of: #"^#{1,6}\s+"#, with: "", options: .regularExpression)
    }
    // A sentence-ending period alone cannot introduce a version component.
    guard let firstDot = label.utf8.firstIndex(of: UInt8(ascii: ".")),
      label.utf8.index(after: firstDot) != label.utf8.endIndex,
      label.count < 180, !label.hasPrefix("-"), !label.hasPrefix("•"),
      !label.lowercased().hasPrefix("download"),
      !label.lowercased().hasPrefix("changes since "),
      let range = label.range(
        of: #"(?i)^(?:[^.\n]{0,65}?\b)v?\d+(?:\.\d+)+(?:[a-z]+\d*)?"#, options: .regularExpression)
    else { return false }
    let suffix = label[range.upperBound...].trimmingCharacters(in: .whitespaces)
    if line.hasPrefix("#") { return true }
    // A wrapped paragraph ending in a version is not a release heading.
    guard label[range].split(whereSeparator: \.isWhitespace).count <= 6 else { return false }
    if suffix.isEmpty || suffix.first.map({ ":(-–—".contains($0) }) == true { return true }
    if ["desktop", "mobile", "release", "release notes"].contains(suffix.lowercased()) {
      return true
    }
    return suffix.range(of: #"^[A-Z][a-z]+ \d{1,2},? \d{4}"#, options: .regularExpression) != nil
  }

  private static func looksLikeVersionNavigation(_ line: String, at index: Int, in lines: [String])
    -> Bool
  {
    if Self.looksLikeDenseVersionNavigation(line) {
      return true
    }

    guard Self.isBareVersionLine(line) else { return false }

    if lines.indices.contains(index + 1), Self.looksLikeDateReleaseBoundary(lines[index + 1]) {
      return false
    }

    if index > lines.startIndex, Self.isBareVersionLine(lines[index - 1]) {
      return true
    }

    if lines.indices.contains(index + 1), Self.isBareVersionLine(lines[index + 1]) {
      return true
    }

    return index > lines.startIndex
      && Self.versionNavigationWords.contains(lines[index - 1].lowercased())
  }

  static func looksLikeDenseVersionNavigation(_ line: String) -> Bool {
    guard line.utf8.lazy.filter({ $0 == UInt8(ascii: ".") }).prefix(4).count == 4 else {
      return false
    }
    let matches = line.matches(of: /\bv?\d+(?:\.\d+){1,}\b/)
    guard matches.count >= 4 else { return false }

    let words = line.matches(of: /[A-Za-z]{3,}/).map { String(line[$0.range]) }
    let meaningfulWords = words.filter { !Self.versionNavigationWords.contains($0.lowercased()) }

    return meaningfulWords.count <= 2
  }

  static func isBareVersionLine(_ line: String) -> Bool {
    line.range(of: #"^v?\d+(\.\d+){1,}$"#, options: [.regularExpression, .caseInsensitive]) != nil
  }
}
