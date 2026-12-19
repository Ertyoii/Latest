// Copyright © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import Foundation

extension ReleaseNotesMarkup {
  static func structuredMarkdown(_ markdown: String) -> String {
    mapProseLines(markdown) { line in
      let label = line.trimmingCharacters(in: .whitespaces)
      guard !label.isEmpty else { return line }
      if label.hasPrefix("#") {
        return line.replacingOccurrences(
          of: #"\h+\{#[\w.-]+\}\h*$"#, with: "", options: .regularExpression)
      }
      if let first = label.first, "-*•◦".contains(first) {
        return line.replacingOccurrences(
          of: #"^(\h*)(?:[-*•]\h+[-*•]|[•◦])\h+"#, with: "$1- ", options: .regularExpression)
      }
      if looksLikeVersionBoundary(label) {
        return "## " + label
      }
      if [
        "Features", "New", "Improvements", "Bug Fixes", "Bug fixes", "Fixes", "Changes",
        "Highlights", "Resolved issues", "Security", "Security Fixes and Rewards",
        "No longer broken", "Maintenance",
      ].contains(label) {
        return "### " + label
      }
      return line
    }
  }

  /// Keep literal examples intact when stripping MDX and formatting headings.
  static func mapProseLines(_ text: String, transform: (String) -> String?) -> String {
    var fence: Substring?
    return text.components(separatedBy: .newlines).compactMap { line in
      let content = line.drop(while: { $0 == " " })
      if let opening = fence {
        if content.hasPrefix(opening),
          content.dropFirst(opening.count).allSatisfy({
            $0 == opening.first || $0.isWhitespace
          })
        {
          fence = nil
        }
        return line
      }
      if let first = content.first, first == "`" || first == "~" {
        let prefix = content.prefix(while: { $0 == first })
        if prefix.count >= 3 {
          fence = prefix
          return line
        }
      }
      return transform(line)
    }.joined(separator: "\n")
  }

  static func prefersMarkdown(_ string: String) -> Bool {
    guard !string.containsHTMLTag else { return false }
    var possibleBlock = false
    var possibleLink = false
    for byte in string.utf8 {
      switch byte {
      case UInt8(ascii: "*"), UInt8(ascii: "_"), UInt8(ascii: "`"): return true
      case UInt8(ascii: "["): possibleLink = true
      // Both bullet markers (• and ◦) start with 0xE2 in UTF-8.
      case UInt8(ascii: "#"), UInt8(ascii: "-"), 0xE2: possibleBlock = true
      default: break
      }
    }
    if possibleLink, firstMarkdownLabel(in: string.utf8[...]) != nil { return true }
    guard possibleBlock || string.range(of: ". ", options: .literal) != nil else { return false }
    return string.range(
      of: #"(?m)^\h*(?:#{1,6} |[-•◦] |\d+\. )"#,
      options: .regularExpression) != nil
  }
}
