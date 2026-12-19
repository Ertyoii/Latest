//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-09-05.
//  Licensed under GPL-3.0; see LICENSE.md.

import Foundation

extension ReleaseNotesMarkup {
  static func removingOmittedElements(from html: String) -> String {
    var source = html
    source.makeContiguousUTF8()
    let bytes = source.utf8Span.span
    var scanner = HTMLScanner()
    var result = [UInt8]()
    var cursor = 0
    while let token = scanner.next(in: bytes, mode: .release) {
      guard token.omitted else { continue }
      if cursor == 0 { result.reserveCapacity(bytes.count) }
      bytes.extracting(cursor..<token.range.lowerBound).withUnsafeBufferPointer {
        result.append(contentsOf: $0)
      }
      cursor = token.range.upperBound
    }
    guard cursor != 0 else { return html }
    bytes.extracting(cursor...).withUnsafeBufferPointer { result.append(contentsOf: $0) }
    return String(decoding: result, as: UTF8.self)
  }

  struct Element {
    let range: Range<String.Index>
    let contentRange: Range<String.Index>
  }

  struct Tag: Equatable, Sendable {
    static let anchor = Tag("a")
    static let article = Tag("article")
    static let div = Tag("div")
    static let h1 = Tag("h1")
    static let pre = Tag("pre")
    static let section = Tag("section")
    static let script = Tag("script")
    static let noscript = Tag("noscript")
    fileprivate static let style = Tag("style")
    fileprivate static let svg = Tag("svg")
    static let main = Tag("main")
    fileprivate static let header = Tag("header")
    fileprivate static let nav = Tag("nav")
    fileprivate static let footer = Tag("footer")
    fileprivate static let video = Tag("video")
    fileprivate static let details = Tag("details")
    fileprivate static let aside = Tag("aside")

    private let name: [UInt8]
    private init(_ name: String) { self.name = Array(name.utf8) }

    fileprivate func matches(_ bytes: Span<UInt8>, at index: Int) -> Bool {
      guard index + name.count < bytes.count else { return false }
      // Tag names use lowercase ASCII letters and digits.
      for offset in name.indices where bytes[index + offset] | 0x20 != name[offset] { return false }
      switch bytes[index + name.count] {
      case 9...13, 32, UInt8(ascii: "/"), UInt8(ascii: ">"): return true
      default: return false
      }
    }
  }

  /// Scan the original UTF-8 once. Only construct String indices for the
  /// requested tag. Comments, attributes and raw script/style content may
  /// themselves contain complete examples of release markup.
  static func firstElement(
    in html: String, tag: Tag, startingAt start: String.Index? = nil,
    withAttribute attribute: (name: String, value: String)? = nil,
    where accepts: (Element) -> Bool = { _ in true }
  ) -> Element? {
    var source = html
    source.makeContiguousUTF8()
    let bytes = source.utf8Span.span
    var scanner = HTMLScanner(
      index: start.map { html.utf8.distance(from: html.startIndex, to: $0) } ?? 0)
    var opening: HTMLToken?
    var depth = 0
    let mode: HTMLScanner.Mode = tag == .script || tag == .noscript ? .raw : .release
    while let item = scanner.next(in: bytes, mode: mode) {
      guard !item.selfClosing, item.isTag(tag, in: bytes) else { continue }
      if !item.closing {
        if depth == 0 {
          if let attribute {
            guard let value = item.attribute(attribute.name, in: bytes) else { continue }
            if attribute.name == "class" {
              guard
                value.split(whereSeparator: \.isWhitespace).contains(where: {
                  $0.caseInsensitiveCompare(attribute.value) == .orderedSame
                })
              else { continue }
            } else if value.caseInsensitiveCompare(attribute.value) != .orderedSame {
              continue
            }
          }
          opening = item
        }
        depth += 1
      } else if depth > 0 {
        depth -= 1
        guard depth == 0, let opening else { continue }
        func position(_ offset: Int) -> String.Index {
          html.utf8.index(html.startIndex, offsetBy: offset)
        }
        let element = Element(
          range: position(opening.range.lowerBound)..<position(item.range.upperBound),
          contentRange: position(opening.range.upperBound)..<position(item.range.lowerBound))
        if accepts(element) { return element }
      }
    }
    return nil
  }

  /// Some sites wrap their entire archive in one article. Leave sibling
  /// releases to the section selector, but keep nested feature headings.
  static func singleReleaseTitle(in html: Substring, candidates: [String]) -> String? {
    var source = html
    source.makeContiguousUTF8()
    let bytes = source.utf8Span.span
    var scanner = HTMLScanner()
    var opening: (level: UInt8, start: Int)?
    var title: (level: UInt8, text: String)?
    while let token = scanner.next(in: bytes, mode: .release) {
      guard !token.selfClosing, let level = token.headingLevel(in: bytes) else { continue }
      if let title, level > title.level { continue }
      if !token.closing {
        opening = (level, token.range.upperBound)
        continue
      }
      guard let heading = opening, heading.level == level else { continue }
      opening = nil
      let content = bytes.extracting(heading.start..<token.range.lowerBound)
      guard
        let text = content.withUnsafeBufferPointer({
          plainText(fromHTML: String(decoding: $0, as: UTF8.self))
        })
      else { continue }
      if title == nil {
        title = (level, text)
      } else if looksLikeVersionBoundary(text),
        !lineContainsVersionCandidate(text, candidates: candidates)
      {
        return nil
      }
    }
    if let title { return title.text }
    guard let line = plainText(fromHTML: String(html))?.split(separator: "\n").first,
      looksLikeVersionBoundary(String(line))
    else { return nil }
    return String(line)
  }

  struct HTMLToken {
    let range: Range<Int>
    fileprivate let nameStart: Int?
    fileprivate enum Kind { case opening, closing, selfClosing, comment, omitted }
    fileprivate let kind: Kind
    var closing: Bool { kind == .closing }
    var selfClosing: Bool { kind == .selfClosing }
    var omitted: Bool { kind == .omitted }

    func isTag(_ tag: Tag, in bytes: Span<UInt8>) -> Bool {
      guard let nameStart else { return false }
      return tag.matches(bytes, at: nameStart)
    }

    /// Tidy HTML unwraps HTML5 containers and loses their attributes. Filter
    /// those subtrees before selecting a release or converting it to Markdown.
    fileprivate func excludedContainer(in bytes: Span<UInt8>) -> Tag? {
      let tag: Tag
      switch name(in: bytes) {
      case "nav": return .nav
      case "aside": return .aside
      case "footer": return .footer
      case "video": return .video
      case "details":
        let classes = attribute("class", in: bytes)?.split(whereSeparator: \.isWhitespace)
        return classes?.contains("release-downloads") == true ? .details : nil
      case "article": tag = .article
      case "section": tag = .section
      case "main": tag = .main
      case "header": tag = .header
      case "div": tag = .div
      default: return nil
      }
      if attribute("aria-hidden", in: bytes)?.lowercased() == "true" { return tag }
      if tag == .section || tag == .article, let classes = attribute("class", in: bytes) {
        let words = classes.lowercased().split { !$0.isLetter && !$0.isNumber && $0 != "_" }
        if words.contains(where: { ["visionos", "ios", "windows", "android"].contains($0) }) {
          return tag
        }
      }
      return nil
    }

    private func nameEnd(in bytes: Span<UInt8>, at start: Int) -> Int {
      var end = start
      while end < range.upperBound, bytes[end] > 32, bytes[end] != UInt8(ascii: "/"),
        bytes[end] != UInt8(ascii: ">")
      { end += 1 }
      return end
    }

    func headingLevel(in bytes: Span<UInt8>) -> UInt8? {
      guard let nameStart, bytes[nameStart] | 0x20 == UInt8(ascii: "h"),
        nameEnd(in: bytes, at: nameStart) == nameStart + 2,
        (49...54).contains(bytes[nameStart + 1])
      else { return nil }
      return bytes[nameStart + 1] - 48
    }

    func name(in bytes: Span<UInt8>) -> String? {
      guard let nameStart else { return nil }
      return bytes.extracting(nameStart..<nameEnd(in: bytes, at: nameStart)).withUnsafeBufferPointer
      {
        String(decoding: $0, as: UTF8.self).lowercased()
      }
    }

    /// Read an exact ASCII attribute, bypassing unrelated values even if
    /// they contain markup or attribute examples. The first occurrence wins.
    func attribute(_ name: String, in bytes: Span<UInt8>) -> String? {
      guard let nameStart, !closing else { return nil }
      var index = nameEnd(in: bytes, at: nameStart)
      let end = range.upperBound - 1
      while index < end {
        if bytes[index] <= 32 || bytes[index] == UInt8(ascii: "/") {
          index += 1
          continue
        }
        let start = index
        index += 1
        while index < end, bytes[index] > 32, bytes[index] != UInt8(ascii: "/"),
          bytes[index] != UInt8(ascii: "=")
        { index += 1 }
        let matches =
          index - start == name.utf8.count
          && name.utf8.enumerated().allSatisfy {
            bytes[start + $0.offset] | 0x20 == $0.element
          }
        while index < end, bytes[index] <= 32 { index += 1 }
        guard index < end, bytes[index] == UInt8(ascii: "=") else {
          if matches { return "" }
          continue
        }
        index += 1
        while index < end, bytes[index] <= 32 { index += 1 }
        let quote = bytes[index]
        let quoted = quote == UInt8(ascii: "'") || quote == UInt8(ascii: "\"")
        if quoted { index += 1 }
        let value = index
        if quoted {
          while index < end, bytes[index] != quote { index += 1 }
        } else {
          while index < end, bytes[index] > 32 { index += 1 }
        }
        if matches {
          return bytes.extracting(value..<index).withUnsafeBufferPointer {
            decodingHTMLEntities(in: String(decoding: $0, as: UTF8.self))
          }
        }
        if quoted { index += 1 }
      }
      return nil
    }
  }

  struct HTMLScanner {
    enum Mode { case visible, release, raw }
    var index = 0
    var rawText: Tag?

    /// Treat a hidden subtree as a single boundary. The Chrome extractor
    /// explicitly opts into raw script and noscript templates.
    mutating func next(in bytes: Span<UInt8>, mode: Mode = .visible) -> HTMLToken? {
      guard let item = readToken(in: bytes) else { return nil }
      guard mode != .raw, !item.closing, let name = item.nameStart else { return item }
      let tag: Tag?
      switch bytes[name] | 0x20 {
      case UInt8(ascii: "s") where Tag.script.matches(bytes, at: name): tag = .script
      case UInt8(ascii: "s") where Tag.style.matches(bytes, at: name): tag = .style
      case UInt8(ascii: "s") where Tag.svg.matches(bytes, at: name): tag = .svg
      case UInt8(ascii: "n") where Tag.noscript.matches(bytes, at: name): tag = .noscript
      default: tag = mode == .release ? item.excludedContainer(in: bytes) : nil
      }
      guard let tag else { return item }
      var end = item.range.upperBound
      if !item.selfClosing {
        end = bytes.count
        var depth = 1
        while let token = readToken(in: bytes) {
          guard !token.selfClosing, token.isTag(tag, in: bytes) else { continue }
          depth += token.closing ? -1 : 1
          if depth == 0 {
            end = token.range.upperBound
            break
          }
        }
      }
      return HTMLToken(range: item.range.lowerBound..<end, nameStart: nil, kind: .omitted)
    }

    private mutating func readToken(in bytes: Span<UInt8>) -> HTMLToken? {
      while index + 1 < bytes.count {
        guard bytes[index] == UInt8(ascii: "<") else {
          index += 1
          continue
        }
        let start = index
        index += 1
        let closing = bytes[index] == UInt8(ascii: "/")
        if closing { index += 1 }
        if let rawText {
          guard closing, rawText.matches(bytes, at: index) else { continue }
        } else if !closing, bytes[index] == UInt8(ascii: "!") || bytes[index] == UInt8(ascii: "?") {
          if !skipComment(bytes, at: &index) { _ = skipTag(bytes, at: &index) }
          return HTMLToken(range: start..<min(bytes.count, index), nameStart: nil, kind: .comment)
        }

        guard index < bytes.count,
          (UInt8(ascii: "a")...UInt8(ascii: "z")).contains(bytes[index] | 0x20)
        else { continue }
        let name = index
        guard skipTag(bytes, at: &index) else { continue }
        let selfClosing = bytes[index - 2] == UInt8(ascii: "/")
        if closing {
          rawText = nil
        } else if !selfClosing {
          if Tag.script.matches(bytes, at: name) {
            rawText = .script
          } else if Tag.style.matches(bytes, at: name) {
            rawText = .style
          }
        }
        return HTMLToken(
          range: start..<index, nameStart: name,
          kind: closing ? .closing : selfClosing ? .selfClosing : .opening)
      }
      return nil
    }
  }

  private static func skipComment(_ bytes: Span<UInt8>, at index: inout Int) -> Bool {
    guard index + 2 < bytes.count, bytes[index] == UInt8(ascii: "!"),
      bytes[index + 1] == UInt8(ascii: "-"), bytes[index + 2] == UInt8(ascii: "-")
    else { return false }
    index += 3
    while index + 2 < bytes.count {
      if bytes[index] == UInt8(ascii: "-"), bytes[index + 1] == UInt8(ascii: "-"),
        bytes[index + 2] == UInt8(ascii: ">")
      {
        break
      }
      index += 1
    }
    index += 3
    return true
  }

  private static func skipTag(_ bytes: Span<UInt8>, at index: inout Int) -> Bool {
    while index < bytes.count {
      let byte = bytes[index]
      if byte == UInt8(ascii: "<") { return false }
      index += 1
      if byte == UInt8(ascii: ">") { return true }
      if byte == UInt8(ascii: "'") || byte == UInt8(ascii: "\"") {
        while index < bytes.count, bytes[index] != byte { index += 1 }
        index += 1
      }
    }
    return false
  }
}
