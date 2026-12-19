import Foundation

enum ReleaseNotesSite {
  case acrobat, chrome, iterm, navicat, obsidian, raycast, waveLink, zed, zoom, other
}

extension URL {
  private static let acrobatRoot = ["/", "devnet-docs", "acrobatetk", "tools", "ReleaseNotesDC"]

  var releaseNotesSite: ReleaseNotesSite {
    guard var name = host?.lowercased() else { return .other }
    if name.last == "." { name.removeLast() }
    func matches(_ domain: String) -> Bool {
      name == domain || name.hasSuffix("." + domain)
    }
    if name == "www.adobe.com", pathComponents.starts(with: Self.acrobatRoot) {
      return .acrobat
    }
    if matches("chromereleases.googleblog.com") { return .chrome }
    if name == "help.elgato.com", path.contains("Wave-Link-") { return .waveLink }
    if matches("iterm2.com"), path == "/downloads.html" { return .iterm }
    if matches("raycast.com"), path.hasPrefix("/changelog") { return .raycast }
    if matches("navicat.com") { return .navicat }
    if matches("obsidian.md") { return .obsidian }
    if matches("zed.dev") { return .zed }
    if matches("zoom.com") { return .zoom }
    return .other
  }

  var isAcrobatContinuousRelease: Bool {
    releaseNotesSite == .acrobat && pathExtension == "html"
      && pathComponents.dropLast().elementsEqual(Self.acrobatRoot + ["continuous"])
  }
}

extension ReleaseNotesMarkup {
  static func relevantChangelogText(
    fromHTML html: String, version: String?, pageURL: URL, allowFirstSectionFallback: Bool
  ) -> String? {
    let site = pageURL.releaseNotesSite
    // These sites mix products, platforms or channels. A rejected page cannot
    // safely be retried as a generic article or a text match.
    switch site {
    case .acrobat:
      guard pageURL.isAcrobatContinuousRelease else { return nil }
      return acrobatRelease(from: html, version: version, pageURL: pageURL)
    case .waveLink:
      guard let title = firstElement(in: html, tag: .h1, withAttribute: ("itemprop", "name")),
        let heading = plainText(fromHTML: String(html[title.contentRange])),
        heading.contains("(macOS)"),
        lineContainsVersionCandidate(heading, candidates: versionCandidates(from: version)),
        let article = firstElement(in: html, tag: .div, withAttribute: ("itemprop", "articleBody")),
        let body = ReleaseNotesDocument.markdown(
          fromHTML: String(html[article.contentRange]), baseURL: pageURL)
      else { return nil }
      return relevantText(from: body, version: version, allowFirstSectionFallback: false)
    case .iterm:
      guard let version,
        let notes = firstElement(
          in: html, tag: .pre,
          where: {
            html[$0.contentRange].hasPrefix("Version \(version) ")
          })
      else { return nil }
      let body = html[notes.contentRange]
      let end = body.range(of: "\nYou can use the following to verify the zip file")?.lowerBound
      return decodingHTMLEntities(in: String(body[..<(end ?? body.endIndex)]))
    case .raycast:
      guard let version else { return nil }
      let path = "/changelog/macos/" + version.replacingOccurrences(of: ".", with: "-")
      guard
        let article = firstElement(
          in: html, tag: .article,
          where: { element in
            let body = String(html[element.contentRange])
            return firstElement(in: body, tag: .anchor, withAttribute: ("href", path)) != nil
          })
      else { return nil }
      let body = String(html[article.contentRange])
      guard let notes = firstElement(in: body, tag: .div, withAttribute: ("class", "markdown"))
      else { return nil }
      return "<h2>Raycast \(version)</h2>" + body[notes.range]
    case .navicat:
      return NavicatReleaseNotesExtractor.navicatMacReleaseText(
        fromHTML: html, version: version)
    case .zed:
      return ZedReleaseNotesExtractor.zedReleaseText(fromHTML: html, version: version)
    case .zoom:
      return ZoomReleaseNotesExtractor.zoomReleaseText(fromHTML: html, version: version)
    case .chrome:
      return ChromeReleaseNotesExtractor.chromeDesktopReleaseText(
        fromHTML: html, version: version, pageURL: pageURL)
    case .obsidian, .other:
      if site == .obsidian && pageURL.path.localizedCaseInsensitiveContains("mobile") { return nil }
      if let article = releaseContentHTML(fromHTML: html, version: version, pageURL: pageURL) {
        return article
      }
    }

    let fileExtension = pageURL.pathExtension.lowercased()
    if fileExtension == "md" || fileExtension == "mdx" {
      let markdown = Self.normalizedPlainText(html)
      // An individually named release file is already scoped to one version.
      // References to its major or minor version in prose are not boundaries.
      let name = pageURL.deletingPathExtension().lastPathComponent
      if let version, name == version || name == version.replacingOccurrences(of: ".", with: "-") {
        return isUsefulReleaseNotesText(markdown) ? markdown : nil
      }
      guard
        let selected = relevantText(
          from: markdown, version: version, allowFirstSectionFallback: allowFirstSectionFallback)
      else { return nil }
      return selected.replacingOccurrences(
        of: #"(?im)^Download [^\n:]+:\h*\n(?:- \[[^\n]+\]\(https://[^\n]+\)\h*\n)+"#,
        with: "", options: .regularExpression)
    }
    let preferredSuffix = site == .obsidian ? "Desktop" : nil
    func select(in source: String, allowFirstSection: Bool) -> String? {
      guard let text = ReleaseNotesDocument.markdown(fromHTML: source, baseURL: pageURL),
        let selected = Self.relevantText(
          from: text, version: version, allowFirstSectionFallback: allowFirstSection,
          preferredSuffix: preferredSuffix),
        Self.isUsefulReleaseNotesText(selected, relevantVersion: version)
      else { return nil }
      return removingPageControls(from: selected, on: pageURL)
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

  private static func removingPageControls(from text: String, on page: URL) -> String {
    switch page.host?.lowercased() {
    case "www.jetbrains.com":
      let release = text.prefix(upTo: text.range(of: "\n## Start now")?.lowerBound ?? text.endIndex)
      let controls = [
        "[Download](", "[Download ", "[Open in browser](", "[Free for non-commercial use](",
        "[Try Air", "Free forever,", "Free 30-day trial",
      ]
      return release.components(separatedBy: "\n").filter { line in
        !controls.contains(where: line.hasPrefix)
          && line != "Free for non-commercial use" && line != "plus one month of Pro included"
          && !line.contains("(Current Item:")
      }.joined(separator: "\n")
    case "ghostty.org":
      return String(
        text.prefix(upTo: text.range(of: "\n[Edit on GitHub](")?.lowerBound ?? text.endIndex))
    case "bjango.com":
      return text.replacingOccurrences(
        of: #"(?m)^\[Download iStat Menus [^\n]+\n"#, with: "", options: .regularExpression)
    case "obsidian.md":
      return text.replacingOccurrences(
        of: #"\A([^\n]+)\n+(?:public|\[catalyst\]\([^\n]+\))\n+"#,
        with: "$1\n\n", options: .regularExpression)
    default:
      return text
    }
  }

  private static func acrobatRelease(from html: String, version: String?, pageURL: URL) -> String? {
    guard let version, let title = firstElement(in: html, tag: .h1),
      let heading = plainText(fromHTML: String(html[title.contentRange])),
      heading.split(whereSeparator: \.isWhitespace).first == version[...]
    else { return nil }

    // Adobe also publishes track instructions, download tables and navigation
    // in this document. Keep only populated release sections, including links.
    let sections = ["new-product-features", "security-bulletin", "bug-fixes"].compactMap {
      id -> String? in
      guard let section = firstElement(in: html, tag: .section, withAttribute: ("id", id))
      else { return nil }
      guard
        let body = ReleaseNotesDocument.markdown(
          fromHTML: String(html[section.contentRange]), baseURL: pageURL),
        isUsefulReleaseNotesText(body.split(separator: "\n").dropFirst().joined(separator: "\n"))
      else { return nil }
      return body
    }
    guard !sections.isEmpty else { return nil }
    guard
      let header = ReleaseNotesDocument.markdown(
        fromHTML: String(html[title.range]), baseURL: pageURL)
    else { return nil }
    return ([header] + sections).joined(separator: "\n\n")
  }
}
