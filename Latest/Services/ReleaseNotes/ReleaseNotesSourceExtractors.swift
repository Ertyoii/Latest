import Foundation

enum ReleaseNotesSite {
  case chrome, navicat, obsidian, zed, zoom, other
}

extension URL {
  var releaseNotesSite: ReleaseNotesSite {
    guard var name = host?.lowercased() else { return .other }
    if name.last == "." { name.removeLast() }
    func matches(_ domain: String) -> Bool {
      name == domain || name.hasSuffix("." + domain)
    }
    if matches("chromereleases.googleblog.com") { return .chrome }
    if matches("navicat.com") { return .navicat }
    if matches("obsidian.md") { return .obsidian }
    if matches("zed.dev") { return .zed }
    if matches("zoom.com") { return .zoom }
    return .other
  }
}

extension ReleaseNotesMarkup {
  static func usesSourceSpecificTextExtraction(for url: URL) -> Bool {
    switch url.releaseNotesSite {
    case .chrome, .navicat, .zed, .zoom: true
    case .obsidian, .other: false
    }
  }

  static func relevantChangelogText(
    fromHTML html: String, version: String?, pageURL: URL, allowFirstSectionFallback: Bool
  ) -> String? {
    let site = pageURL.releaseNotesSite
    let extracted: String?
    switch site {
    case .navicat:
      extracted = NavicatReleaseNotesExtractor.navicatMacReleaseText(
        fromHTML: html, version: version)
    case .zed:
      extracted = ZedReleaseNotesExtractor.zedReleaseText(fromHTML: html, version: version)
    case .zoom:
      extracted = ZoomReleaseNotesExtractor.zoomReleaseText(fromHTML: html, version: version)
    case .chrome:
      // A Chrome blog page also lists releases for several other channels.
      return ChromeReleaseNotesExtractor.chromeDesktopReleaseText(
        fromHTML: html, version: version, pageURL: pageURL)
    case .obsidian, .other:
      extracted = nil
    }
    if let extracted { return extracted }

    let fileExtension = pageURL.pathExtension.lowercased()
    if fileExtension == "md" || fileExtension == "mdx" {
      let markdown = Self.normalizedPlainText(html)
      return Self.relevantText(
        from: markdown, version: version, allowFirstSectionFallback: allowFirstSectionFallback)
        ?? (Self.isUsefulReleaseNotesText(markdown, relevantVersion: version)
          && fileExtension == "mdx" ? markdown : nil)
    }
    let preferredSuffix = site == .obsidian ? "Desktop" : nil
    func select(in source: String, allowFirstSection: Bool) -> String? {
      guard let text = ReleaseNotesDocument.markdown(fromHTML: source, baseURL: pageURL),
        let selected = Self.relevantText(
          from: text, version: version, allowFirstSectionFallback: allowFirstSection,
          preferredSuffix: preferredSuffix),
        Self.isUsefulReleaseNotesText(selected, relevantVersion: version)
      else { return nil }
      return selected
    }

    if site == .other, let version, html.utf8.count >= 4096,
      html.utf8.first(where: { $0 > 32 }) == UInt8(ascii: "<"),
      let section = flatReleaseSection(in: html, version: version),
      let selected = select(in: section, allowFirstSection: false)
    {
      return selected
    }
    return select(in: html, allowFirstSection: allowFirstSectionFallback)
  }
}
