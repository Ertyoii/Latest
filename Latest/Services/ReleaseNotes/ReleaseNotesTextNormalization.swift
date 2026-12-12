//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-09-05.
//  Licensed under GPL-3.0; see LICENSE.md.

import Foundation

extension ReleaseNotesMarkup {
  static func isUsefulReleaseNotesText(_ text: String, relevantVersion: String? = nil) -> Bool {
    let displayText: String
    if text.containsHTMLTag {
      guard let plainText = Self.plainText(fromHTML: text) else {
        return false
      }
      displayText = plainText
    } else {
      displayText = Self.decodingHTMLEntities(in: text)
    }
    guard !Self.looksLikeBinaryOrMojibakeText(displayText) else { return false }
    let sourceLines = displayText.components(separatedBy: .newlines)
    guard !Self.looksLikeWebPageChrome(displayText, lines: sourceLines)
    else {
      return false
    }

    let lines = sourceLines.map {
      cleaningInlineMarkdown(in: $0).trimmingCharacters(in: .whitespaces)
    }
    let lowercasedLines = lines.map { $0.lowercased() }
    let navigation = Set(lowercasedLines)
    if navigation.contains("conversation")
      && (navigation.contains("files changed") || navigation.contains("checks"))
    {
      return false
    }
    if navigation.contains("products") && navigation.contains("shop")
      && navigation.contains("support")
    {
      return false
    }
    if displayText.localizedCaseInsensitiveContains("If you are not redirected automatically") {
      return false
    }
    let title = lines.prefix(5).joined(separator: " ")
    if title.range(
      of:
        #"(?i)(Firefox for Android|\(Windows\) Release Notes|for Apple Vision Pro|Requires visionOS)"#,
      options: .regularExpression) != nil
    {
      return false
    }
    let bodyLines = lines.enumerated().filter { index, line in
      if index > 0, lowercasedLines[index - 1].hasSuffix("requires") { return false }
      if looksLikeVersionBoundary(line) || looksLikeDateReleaseBoundary(line) { return false }
      let label =
        line.hasPrefix("#")
        ? line.replacingOccurrences(
          of: #"^#{1,6}\s+"#, with: "", options: .regularExpression) : line
      let range = NSRange(location: 0, length: label.utf16.count)
      if Regexes.nonBodyLine.firstMatch(in: label, range: range) != nil { return false }
      return ![
        "download", "release notes", "changelog", "description", "platforms", "type",
        "what it makes", "the manifest",
      ].contains(label.lowercased())
    }
    var informationText = bodyLines.map(\.element).joined(separator: "\n")
    if informationText.utf8.contains(UInt8(ascii: ":")) {
      informationText = replacingMatches(in: informationText, matching: Regexes.rawURL, with: " ")
    }
    if informationText.utf8.contains(UInt8(ascii: "[")) {
      informationText = replacingMarkdownLinks(in: informationText, with: .space)
    }
    informationText = replacingMatches(
      in: informationText, matching: Regexes.versionNumber, with: " ")
    if let relevantVersion, !relevantVersion.isEmpty {
      informationText = informationText.replacingOccurrences(
        of: relevantVersion, with: " ", options: [.caseInsensitive])
    }
    informationText = replacingMatches(in: informationText, matching: Regexes.namedDate, with: " ")
    informationText = replacingMatches(in: informationText, matching: Regexes.isoDate, with: " ")

    let lowercasedInformationText = informationText.lowercased()
    // CJK languages can express a complete change in a few characters without
    // spaces. Keep the existing word/length checks for other scripts.
    var foundWord = false
    var remaining = lowercasedInformationText[...]
    while let match = remaining.firstMatch(of: /\p{L}[\p{L}\p{M}\p{N}+-]{1,}/) {
      let word = remaining[match.range]
      remaining = remaining[match.range.upperBound...]
      guard !genericReleaseNoteWords.contains(String(word)) else { continue }
      if foundWord || word.count >= 14 || word.unicodeScalars.filter(Self.isCJKCharacter).count >= 6
      {
        return true
      }
      foundWord = true
    }
    return false
  }

  static func normalizedReleaseLine(_ line: String) -> String {
    var normalized = line.trimmingCharacters(in: .whitespacesAndNewlines)
    normalized = normalized.replacingOccurrences(
      of: #"^#{1,6}\s+"#, with: "", options: .regularExpression)
    normalized = normalized.replacingOccurrences(
      of: #"^(\*|-|•)\s+"#, with: "", options: .regularExpression)
    normalized = normalized.replacingOccurrences(
      of: #"\s+"#, with: " ", options: .regularExpression)
    return normalized.trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
      .lowercased()
  }

  static func looksLikeBinaryOrMojibakeText(_ text: String) -> Bool {
    // Printable ASCII and ordinary whitespace cannot trigger either rejection rule.
    if text.utf8.allSatisfy({ (32...126).contains($0) || (9...13).contains($0) }) {
      return false
    }
    var scalarCount = 0
    var containsControlCharacter = false
    var cjkCount = 0
    var latin1SupplementCount = 0

    for scalar in text.unicodeScalars where !scalar.properties.isWhitespace {
      scalarCount += 1

      if (scalar.value < 32 || scalar.value == 127) && scalar.value != 10 && scalar.value != 9
        && scalar.value != 13
      {
        containsControlCharacter = true
      }
      if Self.isCJKCharacter(scalar) {
        cjkCount += 1
      }
      if (0x00A0...0x00FF).contains(scalar.value) {
        latin1SupplementCount += 1
      }
    }

    guard scalarCount > 40 else { return false }

    if containsControlCharacter {
      return true
    }

    let cjkRatio = Double(cjkCount) / Double(scalarCount)
    if cjkRatio > 0.2 {
      return false
    }

    let latin1Ratio = Double(latin1SupplementCount) / Double(scalarCount)
    // Non-ASCII text is normal for localized notes, including unspaced scripts.
    // Retain the specific Latin-1 corruption signal rather than rejecting it.
    return latin1Ratio > 0.22 && text.matches(of: /[A-Za-z][A-Za-z0-9+-]{2,}/).count < 8
  }

  private static func isCJKCharacter(_ scalar: Unicode.Scalar) -> Bool {
    (0x4E00...0x9FFF).contains(scalar.value) || (0x3040...0x30FF).contains(scalar.value)
      || (0xAC00...0xD7AF).contains(scalar.value)
  }

  private static func looksLikeWebPageChrome(_ text: String, lines source: [String]) -> Bool {
    guard source.count >= 12 else { return false }
    let lines = source.map {
      $0.trimmingCharacters(in: .whitespacesAndNewlines)
    }.filter { !$0.isEmpty }
    guard lines.count >= 12 else { return false }

    let separatorLineCount = lines.filter { $0 == "-" || $0 == "–" || $0 == "—" }.count
    if separatorLineCount >= 4 {
      return true
    }

    let lowercased = text.lowercased()
    let hasReleaseTerms = Self.webPageChromeReleaseTerms.contains { lowercased.contains($0) }
    guard !hasReleaseTerms else { return false }
    if lines.count >= 30 { return true }
    guard lines.count >= 18 else { return false }

    let shortNavigationLikeLines = lines.filter { line in
      let wordCount = line.split(separator: " ").count
      return wordCount <= 5 && !line.contains(".") && !line.contains(":")
    }
    return shortNavigationLikeLines.count >= 12
  }

  static func removingDuplicateLeadingLines(_ text: String) -> String {
    let lines = text.components(separatedBy: .newlines)
    guard let title = lines.first else { return text }
    let normalizedTitle = Self.normalizedReleaseLine(title)
    var body = lines.dropFirst()
    if !normalizedTitle.isEmpty {
      body = body.drop { Self.normalizedReleaseLine($0) == normalizedTitle }
    }

    var result = [title]
    if let firstLine = body.first,
      let releaseTitle = Self.releaseTitleText(from: title),
      let bodyWithoutRepeatedTitle = Self.bodyLineWithoutRepeatedTitle(
        firstLine, releaseTitle: releaseTitle)
    {
      result.append(bodyWithoutRepeatedTitle)
      body = body.dropFirst()
    }
    result.append(contentsOf: body)
    return result.joined(separator: "\n")
  }

  private static func releaseTitleText(from line: String) -> String? {
    var title = line.trimmingCharacters(in: .whitespacesAndNewlines)
    title = title.replacingOccurrences(of: #"^#{1,6}\s+"#, with: "", options: .regularExpression)
    title = title.replacingOccurrences(of: #"^(\*|-|•)\s+"#, with: "", options: .regularExpression)
    title = title.trimmingCharacters(in: .punctuationCharacters.union(.whitespacesAndNewlines))
    return title.isEmpty ? nil : title
  }

  private static func bodyLineWithoutRepeatedTitle(_ line: String, releaseTitle: String) -> String?
  {
    let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
    guard
      let range = trimmedLine.range(
        of: releaseTitle, options: [.anchored, .caseInsensitive, .diacriticInsensitive])
    else {
      return nil
    }

    let suffix = trimmedLine[range.upperBound...]
    guard suffix.first.map({ $0.isWhitespace || "-–—:".contains($0) }) ?? false else {
      return nil
    }

    let remainder =
      suffix
      .trimmingCharacters(in: CharacterSet(charactersIn: " -–—:").union(.whitespacesAndNewlines))
    guard Self.looksLikeReleaseSentence(remainder) else {
      return nil
    }

    return Self.capitalizingFirstLetter(remainder)
  }

  private static func looksLikeReleaseSentence(_ text: String) -> Bool {
    guard let firstWord = text.split(separator: " ").first else { return false }
    return Self.releaseSentenceBodyVerbs.contains(Self.normalizedToken(firstWord))
  }

  private static func capitalizingFirstLetter(_ text: String) -> String {
    guard let first = text.first else { return text }
    return first.uppercased() + text.dropFirst()
  }

  static func normalizedPlainText(_ text: String) -> String {
    var result = Self.removingMarkdownFrontMatter(from: text)
    result = Self.removingMDXScaffolding(from: result)
    if result.contains("·") {
      result = result.replacingOccurrences(
        of: #"(?i)(\s·\s*Changelog)\s+"#, with: "$1\n", options: .regularExpression)
    }
    if result.utf8.contains(UInt8(ascii: ",")), result.utf8.contains(UInt8(ascii: ".")) {
      result = result.replacingOccurrences(
        of: #"(?i)(^|\s)(v?\d+(?:\.\d+){1,}\s+[A-Z][a-z]+\s+\d{1,2},\s+\d{4})\s+(?!·)"#,
        with: "$1$2\n", options: .regularExpression)
      result = result.replacingOccurrences(
        of: #"(\S)\s+(?=v?\d+(?:\.\d+){1,}\s+[A-Z][a-z]+\s+\d{1,2},\s+\d{4}\b)"#, with: "$1\n",
        options: [.regularExpression, .caseInsensitive])
    }

    let lines = result.components(separatedBy: .newlines).map {
      Self.splittingRepeatedHeadingPrefix(in: $0)
    }
    return lines.joined(separator: "\n")
  }

  private static func removingMarkdownFrontMatter(from text: String) -> String {
    guard text.range(of: "---", options: .literal) != nil else { return text }
    let normalizedText = text.replacingOccurrences(of: "\r\n", with: "\n")
    if let compactRange = normalizedText.range(
      of: #"(?s)\A---\s+.*?\s+---\s*"#, options: .regularExpression)
    {
      return String(normalizedText[compactRange.upperBound...]).trimmingCharacters(
        in: .whitespacesAndNewlines)
    }

    let lines = normalizedText.components(separatedBy: "\n")
    let firstLine = lines.first?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    if firstLine == "---" {
      for index in lines.indices.dropFirst() {
        if lines[index].trimmingCharacters(in: .whitespacesAndNewlines) == "---" {
          return lines.dropFirst(index + 1).joined(separator: "\n").trimmingCharacters(
            in: .whitespacesAndNewlines)
        }
      }

      return text
    }

    if firstLine?.hasPrefix("title:") == true || firstLine?.hasPrefix("description:") == true {
      for index in lines.indices {
        if lines[index].trimmingCharacters(in: .whitespacesAndNewlines) == "---" {
          return lines.dropFirst(index + 1).joined(separator: "\n").trimmingCharacters(
            in: .whitespacesAndNewlines)
        }
      }
    }

    return text
  }

  private static func removingMDXScaffolding(from text: String) -> String {
    let lines = text.components(separatedBy: .newlines).compactMap { line -> String? in
      let trimmedLine = line.trimmingCharacters(in: .whitespacesAndNewlines)
      let range = NSRange(location: 0, length: trimmedLine.utf16.count)
      if Regexes.mdxDeclaration.firstMatch(in: trimmedLine, range: range) != nil { return nil }
      if trimmedLine.hasPrefix("<"),
        trimmedLine.range(
          of: #"^</?[A-Z][A-Za-z0-9]*(?:\s+[^>]*)?/?>$"#, options: .regularExpression) != nil
      {
        return nil
      }
      return line
    }
    return lines.joined(separator: "\n")
  }

  /// Locate a [label]( prefix. A failed closing bracket also rules out every
  /// opening bracket inside its label, so malformed input needs only one pass.
  static func firstMarkdownLabel(
    in bytes: Substring.UTF8View, imageOnly: Bool = false, allowEmpty: Bool = false
  ) -> Range<String.Index>? {
    var cursor = bytes.startIndex
    while let open = bytes[cursor...].firstIndex(of: UInt8(ascii: "[")) {
      let start = bytes.index(after: open)
      if imageOnly && (open == cursor || bytes[bytes.index(before: open)] != UInt8(ascii: "!")) {
        cursor = start
        continue
      }
      guard let end = bytes[start...].firstIndex(of: UInt8(ascii: "]")) else { break }
      cursor = bytes.index(after: end)
      guard allowEmpty || start < end, cursor < bytes.endIndex,
        bytes[cursor] == UInt8(ascii: "(")
      else { continue }
      return start..<end
    }
    return nil
  }

  private enum MarkdownReplacement { case imageLabel, linkLabel, space }

  private static func replacingMarkdownLinks(in text: String, with replacement: MarkdownReplacement)
    -> String
  {
    let bytes = text.utf8
    var cursor = bytes.startIndex
    var copied = cursor
    var output = [UInt8]()
    let image = replacement == .imageLabel
    while let label = firstMarkdownLabel(
      in: bytes[cursor...], imageOnly: image, allowEmpty: replacement != .linkLabel)
    {
      let destination = bytes.index(label.upperBound, offsetBy: 2)
      guard let close = bytes[destination...].firstIndex(of: UInt8(ascii: ")")) else { break }
      cursor = bytes.index(after: close)
      guard destination < close else { continue }
      let start = bytes.index(label.lowerBound, offsetBy: image ? -2 : -1)
      output.append(contentsOf: bytes[copied..<start])
      if replacement == .space {
        output.append(UInt8(ascii: " "))
      } else {
        output.append(contentsOf: bytes[label])
      }
      copied = cursor
    }
    guard copied != bytes.startIndex else { return text }
    output.append(contentsOf: bytes[copied...])
    return String(decoding: output, as: UTF8.self)
  }

  static func cleaningInlineMarkdown(in text: String) -> String {
    guard
      text.utf8.contains(where: {
        $0 == UInt8(ascii: "[") || $0 == UInt8(ascii: "`") || $0 == UInt8(ascii: "*")
          || $0 == UInt8(ascii: "_")
      })
    else { return text }
    var result = text
    if result.utf8.contains(UInt8(ascii: "[")) {
      if result.utf8.contains(UInt8(ascii: "!")) {
        result = replacingMarkdownLinks(in: result, with: .imageLabel)
      }
      result = replacingMarkdownLinks(in: result, with: .linkLabel)
    }
    if result.utf8.contains(UInt8(ascii: "`")) {
      result = replacingMatches(in: result, matching: Regexes.codeLabel, with: "$1")
    }
    if result.utf8.contains(UInt8(ascii: "*")) {
      result = replacingMatches(in: result, matching: Regexes.boldLabel, with: "$1")
    }
    if result.utf8.contains(UInt8(ascii: "_")) {
      result = replacingMatches(in: result, matching: Regexes.strongLabel, with: "$1")
    }
    if result.utf8.contains(UInt8(ascii: "*")) {
      result = result.replacingOccurrences(of: "**", with: "")
    }
    if result.utf8.contains(UInt8(ascii: "_")) {
      result = result.replacingOccurrences(of: "__", with: "")
    }
    return result
  }

  private static func splittingRepeatedHeadingPrefix(in line: String) -> String {
    let tokens = line.split(separator: " ")
    guard tokens.count >= 6 else { return line }

    let firstToken = Self.normalizedToken(tokens[0])
    for headingLength in 2...min(8, tokens.count - 3) {
      let repeatedTokenIndex = headingLength
      guard firstToken == Self.normalizedToken(tokens[repeatedTokenIndex]),
        Self.looksLikeBodyStart(tokens[repeatedTokenIndex...])
      else {
        continue
      }

      let heading = tokens[..<headingLength].joined(separator: " ")
      let body = tokens[repeatedTokenIndex...].joined(separator: " ")
      return heading + "\n" + body
    }

    return line
  }

  private static func normalizedToken(_ token: Substring) -> String {
    let punctuation = CharacterSet.punctuationCharacters
    if let first = token.unicodeScalars.first, let last = token.unicodeScalars.last,
      !punctuation.contains(first), !punctuation.contains(last)
    {
      return token.lowercased()
    }
    return token.trimmingCharacters(in: punctuation).lowercased()
  }

  private static func looksLikeBodyStart(_ tokens: ArraySlice<Substring>) -> Bool {
    guard tokens.count >= 2 else { return false }

    return Self.repeatedHeadingBodyVerbs.contains(
      Self.normalizedToken(tokens[tokens.index(after: tokens.startIndex)]))
  }
}
