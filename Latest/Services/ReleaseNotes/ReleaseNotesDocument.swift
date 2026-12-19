// Copyright © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import Foundation

/// A shared semantic input for HTML, Markdown and plain-text release notes.
/// Foundation parses Markdown inline/block intents; vendor CSS never reaches the view.
enum ReleaseNotesDocument {
  static func markdown(fromHTML html: String, baseURL: URL? = nil) -> String? {
    guard html.containsHTMLTag else { return html }
    let cleaned = ReleaseNotesMarkup.removingOmittedElements(from: html)
    guard let document = try? XMLDocument(xmlString: cleaned, options: .documentTidyHTML),
      let root = document.rootElement()
    else { return nil }
    let text = markdown(root, baseURL: baseURL)
      .replacingOccurrences(of: #"\n[ \t]+\n"#, with: "\n\n", options: .regularExpression)
      .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)
    return text.isEmpty ? nil : text
  }

  /// XML has already decoded entities. Preserve literal Markdown punctuation
  /// and collapse HTML whitespace in a single pass over each text node.
  private static func escapedText(_ text: String) -> String {
    var output = ""
    output.reserveCapacity(text.utf8.count)
    var inWhitespace = false
    for scalar in text.unicodeScalars {
      if scalar.properties.isWhitespace {
        if !inWhitespace { output.append(" ") }
        inWhitespace = true
        continue
      }
      inWhitespace = false
      switch scalar {
      case "\\", "*", "_", "[", "]", "`":
        output.append("\\")
        output.unicodeScalars.append(scalar)
      case "<": output += "&lt;"
      case ">": output += "&gt;"
      default: output.unicodeScalars.append(scalar)
      }
    }
    return output
  }

  private static func codeMarkdown(_ text: String, block: Bool) -> String {
    guard !text.isEmpty else { return "" }
    // CommonMark requires a delimiter longer than any run inside the literal.
    var length = block ? 3 : 1
    var consecutive = 0
    for byte in text.utf8 {
      consecutive = byte == UInt8(ascii: "`") ? consecutive + 1 : 0
      length = max(length, consecutive + 1)
    }
    let delimiter = String(repeating: "`", count: length)
    if block { return "\n\n\(delimiter)\n\(text)\n\(delimiter)\n\n" }
    let pad = text.hasPrefix("`") || text.hasSuffix("`") ? " " : ""
    return delimiter + pad + text + pad + delimiter
  }

  private static func markdown(_ node: XMLNode, baseURL: URL?, listDepth: Int = 0) -> String {
    guard let element = node as? XMLElement else {
      return node.kind == .text ? escapedText(node.stringValue ?? "") : ""
    }
    let tag = element.localName?.lowercased() ?? ""
    if [
      "head", "script", "style", "nav", "footer", "aside", "form", "button", "svg", "img", "video",
      "iframe", "noscript",
    ].contains(tag) {
      return ""
    }
    if element.attribute(forName: "aria-hidden")?.stringValue == "true" { return "" }
    if tag == "pre" || tag == "code" {
      return codeMarkdown(element.stringValue ?? "", block: tag == "pre")
    }
    let children = element.children ?? []
    if tag == "ul" || tag == "ol" {
      var ordinal = Int(element.attribute(forName: "start")?.stringValue ?? "1") ?? 1
      let indentation = String(repeating: "    ", count: listDepth)
      var result = "\n"
      for child in children where child.name == "li" {
        let body = (child.children ?? []).map {
          markdown($0, baseURL: baseURL, listDepth: listDepth + 1)
        }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        guard !body.isEmpty else { continue }
        let marker = tag == "ol" ? "\(ordinal). " : "- "
        let lines = body.components(separatedBy: .newlines)
        result += indentation + marker + (lines.first ?? "") + "\n"
        for line in lines.dropFirst() {
          result += line.hasPrefix("    ") ? line + "\n" : indentation + "    " + line + "\n"
        }
        if ordinal < Int.max { ordinal += 1 }
      }
      return result + (listDepth == 0 ? "\n" : "")
    }
    if tag.count == 2, tag.first == "h", let level = Int(tag.suffix(1)), (1...6).contains(level) {
      // Heading spans can be visually separated version badges without source whitespace.
      let heading = children.map { child in
        let text = markdown(child, baseURL: baseURL, listDepth: listDepth)
        return child.name?.lowercased() == "span" ? " " + text + " " : text
      }.joined().trimmingCharacters(in: .whitespacesAndNewlines)
      guard !heading.isEmpty else { return "" }
      return "\n\n" + String(repeating: "#", count: level) + " "
        + heading.replacingOccurrences(of: #"\s+"#, with: " ", options: .regularExpression) + "\n\n"
    }
    let body = children.map { markdown($0, baseURL: baseURL, listDepth: listDepth) }.joined()
    let trimmed = body.trimmingCharacters(in: .whitespacesAndNewlines)
    // Keep whitespace and <br> outside Markdown delimiters, even when an
    // inline element contains only a line break.
    func inline(_ opening: String, _ closing: String) -> String {
      guard !trimmed.isEmpty else { return body }
      let marked = opening + trimmed + closing
      guard body.utf8.count != trimmed.utf8.count else { return marked }
      return body.replacingOccurrences(of: trimmed, with: marked, options: .literal)
    }
    switch tag {
    case "br": return "  \n"
    case "p", "div", "section", "article", "main", "header", "tr", "dl":
      return "\n\n" + trimmed + "\n\n"
    case "td", "th", "dt", "dd": return trimmed + "\n"
    case "strong", "b": return inline("**", "**")
    case "em", "i": return inline("*", "*")
    case "summary": return trimmed.isEmpty ? "" : "\n\n### " + trimmed + "\n\n"
    case "span":
      switch element.attribute(forName: "class")?.stringValue {
      case "badge": return " " + trimmed + " "
      case "changelog-fold-count": return ""
      default: return body
      }
    case "a":
      guard !trimmed.isEmpty, let href = element.attribute(forName: "href")?.stringValue else {
        return body
      }
      // Documentation generators add icon-only permalinks to headings and tables.
      if href.hasPrefix("#") {
        if !trimmed.contains(where: { $0.isLetter || $0.isNumber }) { return "" }
        if element.attribute(forName: "class")?.stringValue == "hash-link" { return body }
      }
      guard let url = ReleaseNotesContent.externalURL(URL(string: href, relativeTo: baseURL))
      else { return body }
      return inline("[", "](" + url.absoluteString.replacingOccurrences(of: " ", with: "%20") + ")")
    case "hr": return "\n\n"
    default: return body
    }
  }

  /// Consume Foundation's Markdown attributes in their native ranges. Building
  /// a second attributed string would copy and reindex every style run.
  private struct MarkdownRuns: Sequence, IteratorProtocol {
    let source: NSAttributedString
    private var offset = 0

    init(_ source: NSAttributedString) { self.source = source }

    mutating func next() -> Run? {
      guard offset < source.length else { return nil }
      var range = NSRange()
      let attributes = source.attributes(
        at: offset, longestEffectiveRange: &range,
        in: NSRange(location: offset, length: source.length - offset))
      offset = NSMaxRange(range)
      return Run(range: range, attributes: attributes)
    }

    struct Run {
      private typealias Keys = AttributeScopes.FoundationAttributes
      private static let presentationKey = NSAttributedString.Key(
        Keys.PresentationIntentAttribute.name)
      private static let linkKey = NSAttributedString.Key(Keys.LinkAttribute.name)

      let range: NSRange
      let attributes: [NSAttributedString.Key: Any]
      var presentation: PresentationIntent? {
        attributes[Self.presentationKey] as? PresentationIntent
      }
      var inline: InlinePresentationIntent {
        InlinePresentationIntent(rawValue: attributes[.inlinePresentationIntent] as? UInt ?? 0)
      }
      var position: AttributedString.MarkdownSourcePosition? {
        attributes[.markdownSourcePosition] as? AttributedString.MarkdownSourcePosition
      }
      var link: URL? { attributes[Self.linkKey] as? URL }
    }
  }

  /// Let Foundation identify actual Markdown code blocks/spans, including
  /// delimiter lengths and paragraph boundaries, before rewriting mixed HTML.
  private static func protectCodeHTML(_ source: String, marker: String) -> String {
    // These wrappers are removed below. Neutralize their HTML-block behavior
    // for code detection, retaining every source offset (including inside code).
    let detectionSource = NSMutableString(string: source)
    for match in ReleaseNotesMarkup.Regexes.markdownDisclosureTag.matches(
      in: source, range: NSRange(location: 0, length: detectionSource.length))
    {
      detectionSource.replaceCharacters(
        in: NSRange(location: match.range.location, length: 1), with: "x")
    }
    guard
      let parsed = try? NSAttributedString(
        markdown: detectionSource as String,
        options: .init(interpretedSyntax: .full, appliesSourcePositionAttributes: true))
    else { return source }
    // Markdown positions use one-based UTF-8 columns. Index line starts once,
    // avoiding repeated String/UTF-16 traversal for documents with many spans.
    let input = Array(source.utf8)
    let markerBytes = Array(marker.utf8)
    var lineStarts = [0]
    for index in input.indices
    where input[index] == 10
      || (input[index] == 13 && (index + 1 == input.count || input[index + 1] != 10))
    { lineStarts.append(index + 1) }
    var result = [UInt8]()
    result.reserveCapacity(input.count)
    var cursor = 0
    for run in MarkdownRuns(parsed) {
      let code =
        run.inline.contains(.code)
        || run.presentation?.components.contains {
          if case .codeBlock = $0.kind { return true }
          return false
        } == true
      guard code, let position = run.position else { continue }
      guard lineStarts.indices.contains(position.startLine - 1),
        lineStarts.indices.contains(position.endLine - 1),
        position.startColumn > 0, position.endColumn > 0
      else { continue }
      let start = lineStarts[position.startLine - 1] + position.startColumn - 1
      let end = lineStarts[position.endLine - 1] + position.endColumn
      guard start >= cursor, end >= start, end <= input.count else { continue }
      result.append(contentsOf: input[cursor..<start])
      for byte in input[start..<end] {
        if byte == UInt8(ascii: "<") {
          result.append(contentsOf: markerBytes)
        } else {
          result.append(byte)
        }
      }
      cursor = end
    }
    guard cursor > 0 else { return source }
    result.append(contentsOf: input[cursor...])
    return String(decoding: result, as: UTF8.self)
  }

  private static func rewritingInlineHTML(in markdown: String) -> String {
    var codeMarker = "LATEST-CODE-" + UUID().uuidString
    while markdown.contains(codeMarker) { codeMarker += "-" }
    let protected = protectCodeHTML(markdown, marker: codeMarker)
    var inComment = false
    var source = protected.components(separatedBy: .newlines).compactMap { line -> String? in
      guard inComment || line.utf8.contains(UInt8(ascii: "<")) else { return line }
      let trimmed = line.trimmingCharacters(in: .whitespaces)
      if inComment || trimmed.hasPrefix("<!--") {
        inComment = !trimmed.contains("-->")
        return nil
      }
      guard trimmed.hasPrefix("<") else { return line }
      // Code literals are shielded, so only real HTML wrappers are removed.
      if trimmed.range(
        of: #"(?i)^<a\b[^>]*>\s*<img\b[^>]*>\s*</a>$"#, options: .regularExpression) != nil
      {
        return nil
      }
      if trimmed.range(of: #"^</?details\b[^>]*>$"#, options: .regularExpression) != nil {
        return nil
      }
      return line.replacingOccurrences(
        of: #"^\s*<summary>(.*?)</summary>\s*$"#, with: "**$1**", options: .regularExpression)
    }.joined(separator: "\n")
    for (tag, marker) in [("code", "`"), ("strong", "**"), ("b", "**"), ("em", "*"), ("i", "*")] {
      source = source.replacingOccurrences(
        of: "(?is)<" + tag + "\\b[^>]*>(.*?)</" + tag + ">", with: marker + "$1" + marker,
        options: .regularExpression)
    }
    return source.replacingOccurrences(of: codeMarker, with: "<")
  }

  /// Foundation supplies Markdown intents. Emit the same semantic runs consumed
  /// by both WebKit and the disk cache without building a second styled document.
  static func prepare(_ markdown: String, baseURL: URL? = nil) -> ReleaseNotesContent {
    func render(_ source: String, inlineHTML: Bool = false) -> ReleaseNotesContent? {
      guard !source.isEmpty else { return ReleaseNotesContent(runs: []) }
      guard
        let parsed = try? NSAttributedString(
          markdown: source, options: .init(interpretedSyntax: .full), baseURL: baseURL)
      else { return nil }
      return content(from: parsed, inlineHTML: inlineHTML)
    }

    let hasOtherNewlines =
      markdown.rangeOfCharacter(
        from: .newlines.subtracting(CharacterSet(charactersIn: "\n"))) != nil
    let source: String
    if markdown.utf8.contains(UInt8(ascii: "<")) {
      // Foundation distinguishes actual tags from literal code. For simple emphasis
      // we can consume those intents directly, without a source map or a second parse.
      if !hasOtherNewlines,
        markdown.range(of: #"(?i)<(?!/?(?:strong|b|i|em)>)"#, options: .regularExpression) == nil,
        let result = render(markdown, inlineHTML: true)
      {
        return result
      }
      source = rewritingInlineHTML(in: markdown)
    } else {
      source =
        hasOtherNewlines
        ? markdown.components(separatedBy: .newlines).joined(separator: "\n") : markdown
    }
    return render(source)
      ?? ReleaseNotesContent(runs: [.init(text: markdown, style: ReleaseNotesStyle())])
  }

  private static func content(from parsed: NSAttributedString, inlineHTML: Bool)
    -> ReleaseNotesContent?
  {
    let string = parsed.string
    var offset = string.startIndex
    var start = string.startIndex
    var pendingCharacterEnd = start
    // Markdown can put a formatting boundary inside a composed character.
    // Keep the entire character in the run where it ends, as Swift's
    // AttributedString.characters does, without splitting emoji or accents.
    func text(for range: NSRange) -> String {
      string.utf16.formIndex(&offset, offsetBy: range.length)
      guard offset >= pendingCharacterEnd else { return "" }
      var end = offset
      if end.samePosition(in: string) == nil {
        // A single grapheme can span many styles. Walk it once, even if
        // there is a separate attribute on each combining mark.
        end = start
        while end < offset {
          let next = string.index(after: end)
          if next > offset {
            pendingCharacterEnd = next
            break
          }
          end = next
        }
      }
      defer { start = end }
      return String(string[start..<end])
    }
    var runs = [ReleaseNotesContent.Run]()
    func append(_ text: String, style: ReleaseNotesStyle? = nil, link: URL? = nil) {
      guard !text.isEmpty else { return }
      if let previous = runs.last, previous.style == style, previous.link == link {
        runs[runs.count - 1].text += text
      } else {
        runs.append(.init(text: text, style: style, link: link))
      }
    }
    var previousBlock: Int?
    var emittedListItems = Set<Int>()
    var emphasis: (closing: String, block: Int?, intent: InlinePresentationIntent)?
    for run in MarkdownRuns(parsed) {
      let value = text(for: run.range)
      let components = run.presentation?.components ?? []
      let block = components.first?.identity
      var inline = run.inline
      if inlineHTML {
        guard !inline.contains(.blockHTML) else { return nil }
        if let emphasis, emphasis.block != block { return nil }
        if inline.contains(.inlineHTML) {
          let tag = value.lowercased()
          if let active = emphasis {
            guard tag == active.closing else { return nil }
            emphasis = nil
          } else {
            switch tag {
            case "<strong>": emphasis = ("</strong>", block, .stronglyEmphasized)
            case "<b>": emphasis = ("</b>", block, .stronglyEmphasized)
            case "<em>": emphasis = ("</em>", block, .emphasized)
            case "<i>": emphasis = ("</i>", block, .emphasized)
            default: return nil
            }
          }
          continue
        }
        if let emphasis { inline.formUnion(emphasis.intent) }
      }
      let newBlock = block != previousBlock || runs.isEmpty
      let heading = components.contains {
        if case .header = $0.kind { return true }
        return false
      }
      let code = components.contains {
        if case .codeBlock = $0.kind { return true }
        return false
      }
      let lists = components.filter { $0.kind == .orderedList || $0.kind == .unorderedList }
      var style = ReleaseNotesStyle(
        bold: heading || inline.contains(.stronglyEmphasized),
        italic: inline.contains(.emphasized),
        monospaced: code || inline.contains(.code),
        strikethrough: inline.contains(.strikethrough),
        paragraph: .init(
          spacing: lists.isEmpty ? 8 : 4,
          spacingBefore: heading && !runs.isEmpty ? 5 : 0,
          headIndent: lists.isEmpty ? 0 : Double(lists.count - 1) * 16 + 14,
          firstLineHeadIndent: lists.isEmpty ? 0 : Double(lists.count - 1) * 16))
      let link = ReleaseNotesContent.externalURL(run.link)
      if newBlock {
        if !runs.isEmpty { append("\n") }
        if let list = lists.first,
          let item = components.first(where: {
            if case .listItem = $0.kind { return true }
            return false
          }), case .listItem(let ordinal) = item.kind
        {
          if emittedListItems.insert(item.identity).inserted {
            append(list.kind == .orderedList ? "\(ordinal). " : "• ", style: style, link: link)
          } else if var paragraph = style.paragraph {
            paragraph.firstLineHeadIndent = paragraph.headIndent
            style.paragraph = paragraph
          }
        }
      }
      append(value, style: style, link: link)
      previousBlock = block
    }
    guard emphasis == nil else { return nil }
    if !runs.isEmpty { append("\n") }
    return ReleaseNotesContent(runs: runs)
  }
}

/// Semantic formatting survives preparation without constructing AppKit text objects.
struct ReleaseNotesStyle: Codable, Hashable, Sendable {
  struct Paragraph: Codable, Hashable, Sendable {
    let spacing: Double
    let spacingBefore: Double
    let headIndent: Double
    var firstLineHeadIndent: Double
  }
  var bold = false
  var italic = false
  var monospaced = false
  var strikethrough = false
  var paragraph: Paragraph?
}

/// Immutable semantic content shared by preparation, caching and WebKit.
/// Reference identity preserves the page's existing reload/scroll-reset contract.
final class ReleaseNotesContent: Codable, Sendable {
  /// Apply the same policy at parsing, serialization and navigation, including
  /// cached content prepared by older versions of the app.
  static func externalURL(_ url: URL?) -> URL? {
    switch url?.scheme?.lowercased() {
    case "http", "https", "mailto": return url?.absoluteURL
    default: return nil
    }
  }

  struct Run: Codable, Hashable, Sendable {
    var text: String
    let style: ReleaseNotesStyle?
    let link: URL?

    init(text: String, style: ReleaseNotesStyle? = nil, link: URL? = nil) {
      self.text = text
      self.style = style
      self.link = link
    }
  }

  let runs: [Run]
  let string: String
  let length: Int
  var isBlank: Bool {
    string.unicodeScalars.allSatisfy(CharacterSet.whitespacesAndNewlines.contains)
  }

  init(runs: [Run]) {
    self.runs = runs
    string = runs.lazy.map(\.text).joined()
    length = string.utf16.count
  }

  convenience init(string: String) {
    self.init(runs: [Run(text: string)])
  }

  private enum CodingKeys: String, CodingKey { case runs }

  convenience init(from decoder: any Decoder) throws {
    let container = try decoder.container(keyedBy: CodingKeys.self)
    try self.init(runs: container.decode([Run].self, forKey: .runs))
  }

  func encode(to encoder: any Encoder) throws {
    var container = encoder.container(keyedBy: CodingKeys.self)
    try container.encode(runs, forKey: .runs)
  }
}
