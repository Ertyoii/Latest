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

    if !versionCandidates.isEmpty {
      func matchers(preferredSuffix: String?) -> [NSRegularExpression] {
        versionCandidates.compactMap { version in
          let escapedVersion = NSRegularExpression.escapedPattern(for: version)
          let pattern: String
          if let preferredSuffix {
            let escapedSuffix = NSRegularExpression.escapedPattern(for: preferredSuffix)
            pattern = #"(^|[^\w.])v?\#(escapedVersion)\s+\#(escapedSuffix)([^\w]|\z)"#
          } else {
            pattern = #"(^|[^\w.])v?\#(escapedVersion)([^\w.]|\z)"#
          }
          return try? NSRegularExpression(pattern: pattern, options: .caseInsensitive)
        }
      }

      let standardMatchers = matchers(preferredSuffix: nil)
      let preferredMatchers = preferredSuffix.map { matchers(preferredSuffix: $0) } ?? []

      // Keep the first match at each priority in a single pass. A preferred
      // platform wins over a heading for a different platform.
      var preferred: Int?
      var heading: Int?
      var boundary: Int?
      var anyMatch: Int?
      for (index, line) in lines.enumerated() {
        let range = NSRange(location: 0, length: line.utf16.count)
        guard standardMatchers.contains(where: { $0.firstMatch(in: line, range: range) != nil }),
          !Self.looksLikeVersionNavigation(line, at: index, in: lines)
        else { continue }

        let isBoundary = Self.looksLikeVersionBoundary(line)
        if !preferredMatchers.isEmpty {
          let trimmed = line.trimmingCharacters(in: .whitespaces)
          let trimmedRange = NSRange(location: 0, length: trimmed.utf16.count)
          if preferredMatchers.contains(where: {
            $0.firstMatch(in: trimmed, range: trimmedRange) != nil
          }) {
            if isBoundary {
              startIndex = index
              break
            }
            if preferred == nil { preferred = index }
          }
        }
        if isBoundary {
          if heading == nil, line.trimmingCharacters(in: .whitespaces).hasPrefix("#") {
            heading = index
            if preferredMatchers.isEmpty { break }
          }
          if boundary == nil { boundary = index }
        }
        if anyMatch == nil { anyMatch = index }
      }
      startIndex = startIndex ?? preferred ?? heading ?? boundary ?? anyMatch
    }

    if startIndex == nil, allowFirstSectionFallback {
      startIndex = lines.firstIndex { line in
        Self.looksLikeReleaseBoundary(line)
      }
    }

    guard let startIndex else { return nil }
    let exactVersion = version?.trimmingCharacters(in: .whitespacesAndNewlines)
    let startLine = lines[startIndex]
    let shouldEndAtVersionBoundary = Self.looksLikeVersionBoundary(startLine)
    var hasBody = false
    var endIndex = lines.endIndex
    for index in (startIndex + 1)..<lines.endIndex {
      let line = lines[index]
      let isDate = Self.looksLikeDateReleaseBoundary(line)
      let isImmediateDateAfterBareVersion = !hasBody && isDate
      let isBoundary =
        Self.looksLikeVersionBoundary(line)
        || (isDate && (!shouldEndAtVersionBoundary || hasBody))

      if isBoundary
        && (hasBody || !(exactVersion.map { line.localizedCaseInsensitiveContains($0) } ?? false))
      {
        endIndex = index
        break
      }
      if !line.trimmingCharacters(in: .whitespaces).isEmpty && !isImmediateDateAfterBareVersion {
        hasBody = true
      }
    }

    let selectedLines = lines[startIndex..<endIndex]
    guard !selectedLines.isEmpty else { return nil }

    return selectedLines.joined(separator: "\n")
  }

  static func lineContainsVersionCandidate(_ line: String, candidates: [String]) -> Bool {
    candidates.contains { candidate in
      let escapedCandidate = NSRegularExpression.escapedPattern(for: candidate)
      return line.range(
        of: #"(^|[^\w.])v?\#(escapedCandidate)([^\w.]|\z)"#,
        options: [.regularExpression, .caseInsensitive]) != nil
    }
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
      let range = label.range(
        of: #"(?i)^(?:[^\d\n]{0,65})v?\d+(?:\.\d+)+(?:[a-z]+\d*)?"#, options: .regularExpression)
    else { return false }
    let suffix = label[range.upperBound...].trimmingCharacters(in: .whitespaces)
    if line.hasPrefix("#") { return true }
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
