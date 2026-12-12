// Copyright © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import Foundation

extension ReleaseNotesMarkup {
  static func structuredMarkdown(_ markdown: String) -> String {
    let cleaned = markdown.replacingOccurrences(
      of: #"(?m)^(\h*)[-*•]\h+[-*•]\h+"#, with: "$1- ", options: .regularExpression
    )
    .replacingOccurrences(of: #"(?m)^(\h*)[•◦]\h+"#, with: "$1- ", options: .regularExpression)
    return cleaned.components(separatedBy: .newlines).map { line in
      let label = line.trimmingCharacters(in: .whitespaces)
      if !label.hasPrefix("#"), ReleaseNotesMarkup.looksLikeVersionBoundary(label) {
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
