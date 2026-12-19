//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-09-05.
//  Licensed under GPL-3.0; see LICENSE.md.

import Foundation

extension ReleaseNotesMarkup {
  static func releaseContentHTML(fromHTML html: String, version: String?, pageURL: URL) -> String? {
    let candidates = versionCandidates(from: version)
    func matches(_ body: Substring) -> Bool {
      guard let title = singleReleaseTitle(in: body, candidates: candidates) else { return false }
      return lineContainsVersionCandidate(title, candidates: candidates)
    }
    // Vendor sites may append download menus or cross-promotions after the notes.
    switch pageURL.host?.lowercased() {
    case "code.visualstudio.com":
      // Patch notices within the monthly release belong to the same article.
      if let notes = firstElement(
        in: html, tag: .main, withAttribute: ("class", "docs-main-content")),
        matches(html[notes.contentRange])
      {
        return String(html[notes.range])
      }
    case "www.firefox.com":
      if let summary = firstElement(
        in: html, tag: .div, withAttribute: ("class", "fl-c-release-notes-summary")),
        matches(html[summary.contentRange]),
        let notes = firstElement(
          in: html, tag: .section, withAttribute: ("class", "c-release-notes"))
      {
        return String(html[summary.range]) + html[notes.range]
      }
    case "www.apptorium.com":
      if let notes = firstElement(
        in: html, tag: .section, withAttribute: ("class", "release-notes")),
        matches(html[notes.contentRange])
      {
        return String(html[notes.range])
      }
    case "www.obdev.at":
      if let entry = firstElement(
        in: html, tag: .div, withAttribute: ("class", "changelog-entry"),
        where: { entry in
          guard
            let heading = singleReleaseTitle(in: html[entry.contentRange], candidates: candidates)
          else { return false }
          if lineContainsVersionCandidate(heading, candidates: candidates) { return true }
          guard let version, version.hasSuffix(".0") else { return false }
          return heading.hasPrefix("Little Snitch \(version.dropLast(2)) (")
        })
      {
        return String(html[entry.range])
      }
    default: break
    }
    let isObsidianChangelog = pageURL.releaseNotesSite == .obsidian
    if isObsidianChangelog && pageURL.path.localizedCaseInsensitiveContains("mobile") { return nil }
    if let article = Self.versionedReleaseArticleHTML(
      fromHTML: html, version: version, prefersDesktop: isObsidianChangelog)
    {
      return article
    }

    guard isObsidianChangelog,
      pageURL.path.contains("desktop-"),
      lineContainsVersionCandidate(pageURL.path, candidates: candidates),
      let element = Self.firstElement(in: html, tag: .div, withAttribute: ("class", "typeset"))
    else { return nil }
    let content = String(html[element.range])
    return Self.isUsefulReleaseNotesText(content, relevantVersion: version) ? content : nil
  }

  static func plainText(fromHTML html: String) -> String? {
    guard html.utf8.contains(UInt8(ascii: "<")) else { return normalizedText(html) }
    var source = html
    source.makeContiguousUTF8()
    let bytes = source.utf8Span.span
    var scanner = HTMLScanner()
    var text = [UInt8]()
    text.reserveCapacity(bytes.count)
    var cursor = 0
    while let token = scanner.next(in: bytes) {
      bytes.extracting(cursor..<token.range.lowerBound).withUnsafeBufferPointer {
        text.append(contentsOf: $0)
      }
      cursor = token.range.upperBound
      guard let tag = token.name(in: bytes) else {
        text.append(token.omitted ? 10 : 32)
        continue
      }
      switch tag {
      case "http:", "https:":
        // A Markdown autolink is visible text.
        bytes.extracting(token.range).withUnsafeBufferPointer { text.append(contentsOf: $0) }
      case "li" where !token.closing:
        text.append(contentsOf: "\n- ".utf8)
      case "br", "p", "div", "li", "h1", "h2", "h3", "h4", "h5", "h6", "tr", "section",
        "article", "header", "footer", "table", "ul", "ol", "dl", "dt", "dd":
        text.append(10)
      default:
        text.append(32)
      }
    }
    bytes.extracting(cursor...).withUnsafeBufferPointer { text.append(contentsOf: $0) }
    return normalizedText(String(decoding: text, as: UTF8.self))
  }

  // Collapse repeated whitespace and blank lines without allocating and
  // applying a regular expression for each line. Preserve single localized
  // spaces, including the ideographic space.
  private static func normalizedText(_ raw: String) -> String? {
    let text = decodingHTMLEntities(in: raw)
    var result = [UInt8]()
    result.reserveCapacity(text.utf8.count)
    func append(_ scalar: Unicode.Scalar) {
      if scalar.isASCII {
        result.append(UInt8(scalar.value))
      } else {
        result.append(contentsOf: scalar.utf8)
      }
    }
    var pending: Unicode.Scalar?
    for scalar in text.unicodeScalars {
      let whitespace =
        scalar.isASCII
        ? scalar.value == 32 || (9...13).contains(scalar.value)
        : scalar.properties.isWhitespace
      if whitespace {
        guard !result.isEmpty, pending != "\n" else { continue }
        switch scalar.value {
        case 10...13, 0x85, 0x2028, 0x2029: pending = "\n"
        default: pending = pending == nil && scalar != "\u{00a0}" ? scalar : " "
        }
      } else {
        if let pending { append(pending) }
        pending = nil
        append(scalar)
      }
    }
    return result.isEmpty ? nil : String(decoding: result, as: UTF8.self)
  }

  static func firstReleaseNotesURL(in markup: String, baseURL: URL?, version: String? = nil) -> URL?
  {
    let visible: String
    if markup.utf8.contains(UInt8(ascii: "<")) {
      if let baseURL, let version,
        let match = linkedChangelogURL(fromHTML: markup, version: version, pageURL: baseURL)
      {
        return match
      }
      var source = markup
      source.makeContiguousUTF8()
      let bytes = source.utf8Span.span
      var scanner = HTMLScanner()
      while let token = scanner.next(in: bytes, mode: .release) {
        guard token.isTag(.anchor, in: bytes), let href = token.attribute("href", in: bytes),
          !href.isEmpty, let url = URL(string: href, relativeTo: baseURL)?.absoluteURL,
          isReleaseNotesLink(url)
        else { continue }
        return url
      }
      guard let text = plainText(fromHTML: markup) else { return nil }
      visible = text
    } else {
      visible = markup
    }

    let range = NSRange(location: 0, length: visible.utf16.count)
    var result: URL?
    Regexes.firstRawURL.enumerateMatches(in: visible, range: range) { match, _, stop in
      guard let match, let matchRange = Range(match.range, in: visible) else { return }
      let urlString = String(visible[matchRange]).trimmingCharacters(
        in: CharacterSet(charactersIn: ".,;)"))
      if let url = URL(string: urlString), isReleaseNotesLink(url) {
        result = url
        stop.pointee = true
      }
    }
    return result
  }

  static func linkedChangelogURL(fromHTML html: String, version: String?, pageURL: URL) -> URL? {
    guard let version else { return nil }
    let candidates = versionCandidates(from: version)
    guard !candidates.isEmpty else { return nil }
    let prefix = numericPrefix(of: candidates)
    var source = html
    source.makeContiguousUTF8()
    let bytes = source.utf8Span.span
    var scanner = HTMLScanner()
    var fallback: URL?
    var opening: HTMLToken?
    while let token = scanner.next(in: bytes, mode: .release) {
      guard token.isTag(.anchor, in: bytes) else { continue }
      if !token.closing {
        // In an unquoted href the final slash is part of the path.
        opening = token
        continue
      }
      guard let start = opening else { continue }
      opening = nil
      if let prefix {
        let body = bytes.extracting(start.range.lowerBound..<token.range.lowerBound)
        guard body.withUnsafeBufferPointer({ mayContainVersion($0, prefix: prefix) }) else {
          continue
        }
      }
      guard let href = start.attribute("href", in: bytes), !href.isEmpty, !href.hasPrefix("#")
      else { continue }
      let label = bytes.extracting(start.range.upperBound..<token.range.lowerBound)
        .withUnsafeBufferPointer {
          plainText(fromHTML: String(decoding: $0, as: UTF8.self)) ?? ""
        }
      let searchText = href + "\n" + label
      guard lineContainsVersionCandidate(searchText, candidates: candidates),
        let url = URL(string: href, relativeTo: pageURL)?.absoluteURL, isReleaseNotesLink(url)
      else { continue }
      let site = pageURL.releaseNotesSite
      guard site == .other || url.releaseNotesSite == site else { continue }
      if site == .waveLink, !label.contains("(macOS)") { continue }
      if site == .acrobat {
        guard url.isAcrobatContinuousRelease, url.port == pageURL.port,
          label.split(whereSeparator: \.isWhitespace).first == version[...]
        else { continue }
        var components = URLComponents(url: url, resolvingAgainstBaseURL: true)
        components?.fragment = nil
        return components?.url
      }
      if site == .obsidian, searchText.localizedCaseInsensitiveContains("mobile") {
        continue
      }
      if searchText.range(of: "desktop", options: [.caseInsensitive, .diacriticInsensitive]) != nil
      {
        return url
      }
      if fallback == nil { fallback = url }
    }
    return fallback
  }

  static func numericPrefix(of candidates: [String]) -> [UInt8]? {
    guard let shortest = candidates.last,
      shortest.utf8.allSatisfy({ $0 == UInt8(ascii: ".") || (48...57).contains($0) }),
      candidates.allSatisfy({ $0.hasPrefix(shortest) })
    else { return nil }
    return Array(shortest.utf8)
  }

  // Digits and dots survive tag stripping unchanged. An entity can
  // encode a missing digit, so always decode those sections normally.
  private static func mayContainVersion(_ bytes: UnsafeBufferPointer<UInt8>, prefix: [UInt8])
    -> Bool
  {
    prefix.withUnsafeBufferPointer { bytes.containsBytes($0) } || bytes.contains(UInt8(ascii: "&"))
  }

  private static func isReleaseNotesLink(_ url: URL) -> Bool {
    guard ReleaseNotesFetcher.permits(url) else { return false }
    let path = url.path.lowercased()
    guard !path.contains("/pull/"), !path.contains("/issues/"), !path.contains("/compare/")
    else { return false }
    return ["release", "changelog", "change-log", "notes", "whatsnew", "what-s-new", "updates"]
      .contains { path.contains($0) }
  }

  static func isReactServerReference(_ text: String) -> Bool {
    text.range(of: #"^\$[0-9A-Za-z]+$"#, options: .regularExpression) != nil
  }

  /// Long appcast histories often consist of sibling headings and lists. Bound
  /// XML conversion to the matching section, including the next release heading
  /// so the normal Markdown selector can apply its existing boundary rules.
  static func flatReleaseSection(in html: String, version: String) -> String? {
    let candidates = versionCandidates(from: version)
    guard let prefix = numericPrefix(of: candidates) else { return nil }
    var source = html
    source.makeContiguousUTF8()
    let bytes = source.utf8Span.span
    var scanner = HTMLScanner()
    var containers = [String]()
    var start: (offset: Int, level: UInt8)?
    func section(through end: Int) -> String? {
      guard let start else { return nil }
      return bytes.extracting(start.offset..<end).withUnsafeBufferPointer {
        String(decoding: $0, as: UTF8.self)
      }
    }
    while let token = scanner.next(in: bytes) {
      if token.selfClosing || token.omitted { continue }
      guard let level = token.headingLevel(in: bytes) else {
        guard let tag = token.name(in: bytes) else { continue }
        if tag == "br" || tag == "hr" || tag == "img" { continue }
        if token.closing {
          guard containers.popLast() == tag else { return nil }
        } else {
          guard containers.count < 64 else { return nil }
          containers.append(tag)
        }
        continue
      }
      // Let the document parser handle nested, hidden and decorated headings.
      guard containers.isEmpty, !token.closing, token.range.count == 4,
        let close = scanner.next(in: bytes), close.closing,
        close.headingLevel(in: bytes) == level
      else { return nil }
      if let start, level > start.level { continue }
      let content = bytes.extracting(token.range.upperBound..<close.range.lowerBound)
      if start == nil, !content.withUnsafeBufferPointer({ mayContainVersion($0, prefix: prefix) }) {
        continue
      }
      let text = content.withUnsafeBufferPointer { String(decoding: $0, as: UTF8.self) }
      guard !text.contains("&"), !text.contains("<") else { return nil }
      let heading = "# " + text.trimmingCharacters(in: .whitespacesAndNewlines)
      guard looksLikeVersionBoundary(heading) else { continue }
      if start != nil {
        if !lineContainsVersionCandidate(heading, candidates: candidates) {
          return section(through: close.range.upperBound)
        }
      } else if lineContainsVersionCandidate(heading, candidates: candidates),
        !looksLikeDenseVersionNavigation(heading)
      {
        start = (token.range.lowerBound, level)
      }
    }
    return containers.isEmpty ? section(through: bytes.count) : nil
  }

  private static func versionedReleaseArticleHTML(
    fromHTML html: String, version: String?, prefersDesktop: Bool
  ) -> String? {
    let candidates = Self.versionCandidates(from: version)
    guard !candidates.isEmpty else { return nil }
    let prefix = numericPrefix(of: candidates)
    var fallback: String?
    let article = firstElement(in: html, tag: .article) { element in
      var body = html[element.contentRange]
      if let prefix, !body.withUTF8({ mayContainVersion($0, prefix: prefix) }) { return false }
      guard let heading = singleReleaseTitle(in: body, candidates: candidates),
        lineContainsVersionCandidate(heading, candidates: candidates)
      else { return false }
      if prefersDesktop && heading.localizedCaseInsensitiveContains("Mobile") { return false }
      let article = String(html[element.range])
      guard Self.isUsefulReleaseNotesText(article, relevantVersion: version) else { return false }
      if prefersDesktop && !heading.localizedCaseInsensitiveContains("Desktop") {
        if fallback == nil { fallback = article }
        return false
      }
      return true
    }
    return article.map { String(html[$0.range]) } ?? fallback
  }

  static func reactServerText(for reference: String, in html: String) -> String? {
    let identifier = String(reference.dropFirst())
    guard !identifier.isEmpty else { return nil }

    let markerPattern = NSRegularExpression.escapedPattern(for: identifier) + #":T[0-9A-Fa-f]+,"#
    guard let markerRange = html.range(of: markerPattern, options: .regularExpression) else {
      return nil
    }

    let remainingHTML = String(html[markerRange.upperBound...])
    let textPattern = #"(?s)self\.__next_f\.push\(\[1,"((?:\\.|[^"\\])*)"\]\)</script>"#
    guard let regex = try? NSRegularExpression(pattern: textPattern),
      let match = regex.firstMatch(
        in: remainingHTML,
        range: NSRange(remainingHTML.startIndex..<remainingHTML.endIndex, in: remainingHTML)),
      let textRange = Range(match.range(at: 1), in: remainingHTML)
    else {
      return nil
    }

    let escapedText = String(remainingHTML[textRange])
    let jsonString = "\"\(escapedText)\""
    guard let data = jsonString.data(using: .utf8),
      let decodedText = try? JSONDecoder().decode(String.self, from: data)
    else {
      return nil
    }

    return decodedText.trimmingCharacters(in: .whitespacesAndNewlines)
  }

  private static let namedEntities = [
    "&nbsp;": " ",
    "&amp;": "&",
    "&lt;": "<",
    "&gt;": ">",
    "&quot;": "\"",
    "&#39;": "'",
    "&apos;": "'",
    "&rsquo;": "’", "&lsquo;": "‘", "&ldquo;": "“", "&rdquo;": "”",
    "&mdash;": "—", "&ndash;": "–", "&middot;": "·", "&copy;": "©",
    "&hellip;": "…", "&bull;": "•", "&reg;": "®",
  ]

  static func decodingHTMLEntities(in string: String) -> String {
    let bytes = string.utf8
    guard let first = bytes.firstIndex(of: UInt8(ascii: "&")) else { return string }
    var result = [UInt8]()
    var cursor = bytes.startIndex
    var start: String.Index?
    // Scan the original bytes once. A second ampersand starts a new candidate,
    // so malformed input stays linear and replacements are never decoded twice.
    for index in bytes[first...].indices {
      if bytes[index] == UInt8(ascii: "&") {
        start = index
      } else if bytes[index] == UInt8(ascii: ";"), let begin = start {
        start = nil
        let end = bytes.index(after: index)
        guard let value = decodedEntity(bytes[begin..<end]) else { continue }
        if cursor == bytes.startIndex { result.reserveCapacity(bytes.count) }
        result.append(contentsOf: bytes[cursor..<begin])
        result.append(contentsOf: value.utf8)
        cursor = end
      }
    }
    guard cursor != bytes.startIndex else { return string }
    result.append(contentsOf: bytes[cursor...])
    return String(decoding: result, as: UTF8.self)
  }

  private static func decodedEntity(_ entity: Substring.UTF8View) -> String? {
    guard entity.dropFirst().first == UInt8(ascii: "#") else {
      guard entity.count <= 8 else { return nil }
      return namedEntities[String(decoding: entity, as: UTF8.self)]
    }
    let number = entity.dropFirst(2).dropLast()
    let hexadecimal = number.first == UInt8(ascii: "x") || number.first == UInt8(ascii: "X")
    let digits = hexadecimal ? number.dropFirst() : number
    guard digits.first != UInt8(ascii: "+"), digits.first != UInt8(ascii: "-"),
      let value = UInt32(String(decoding: digits, as: UTF8.self), radix: hexadecimal ? 16 : 10),
      let scalar = UnicodeScalar(value)
    else { return nil }
    return String(scalar)
  }
}
