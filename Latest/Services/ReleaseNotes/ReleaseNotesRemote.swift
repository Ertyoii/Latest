// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import Foundation

/// Stateless selection and parsing off the main actor. Production providers
/// share bounded request caches. Each injected transport gets its own caches.
struct ReleaseNotesRemote: Sendable {
  static let shared = ReleaseNotesRemote(loader: URLSessionReleaseNotesHTTPDataLoader())

  private let htmlCache = ReleaseNotesResponseCache<String>()
  private let githubCache = ReleaseNotesResponseCache<Data>()
  private let loader: any ReleaseNotesHTTPDataLoading

  init(loader: any ReleaseNotesHTTPDataLoading) {
    self.loader = loader
  }

  @concurrent
  func githubReleaseNotes(
    from url: URL,
    relevantVersion: String?,
    fallbackHTML: String?
  ) async -> Result<ResolvedReleaseNotes, Error> {
    let latest = url.path.hasSuffix("/releases/latest")
    var pageSource: URL? = latest ? nil : url
    var failure: Error = LatestError.releaseNotesUnavailable
    do {
      let data = try await fetchGitHubReleaseData(from: url)
      try Task.checkCancellation()
      let release = try JSONDecoder().decode(GitHubRelease.self, from: data)
      if latest {
        guard release.matches(version: relevantVersion), let tag = release.tagName else {
          throw GitHubReleaseFetchError.notFound
        }
        // Even the HTML fallback must be pinned to the verified tag.
        pageSource = url.deletingLastPathComponent().appending(component: "tags").appending(
          component: tag)
      }
      if let releaseNotes = await githubReleaseNotes(
        fromBody: release.body ?? "",
        title: release.name,
        baseURL: pageSource.flatMap(Self.githubReleaseWebURL(fromAPIURL:)),
        relevantVersion: relevantVersion
      ) {
        return .success(releaseNotes)
      }
    } catch GitHubReleaseFetchError.notFound {
      pageSource = nil
    } catch {
      failure = error
    }

    guard !Task.isCancelled else { return .failure(CancellationError()) }
    if let pageSource, let page = Self.githubReleaseWebURL(fromAPIURL: pageSource),
      let html = try? await fetchHTML(from: page), !Task.isCancelled,
      let body = Self.githubReleaseBodyHTML(fromHTML: html),
      let notes = await githubReleaseNotes(
        fromBody: body, title: nil, baseURL: page, relevantVersion: relevantVersion)
    {
      return .success(notes)
    }
    guard !Task.isCancelled else { return .failure(CancellationError()) }
    guard let fallbackHTML else { return .failure(failure) }
    return ReleaseNotesMarkup.attributedString(
      from: fallbackHTML, baseURL: nil, relevantVersion: relevantVersion
    ).map { ResolvedReleaseNotes(content: $0, quality: .degraded, provenance: .bundledFallback) }
  }

  private func githubReleaseNotes(
    fromBody body: String, title: String?, baseURL: URL?, relevantVersion: String?
  ) async -> ResolvedReleaseNotes? {
    let body = Self.deduplicating(
      title: title, in: body.trimmingCharacters(in: .whitespacesAndNewlines))
    if let content = ReleaseNotesMarkup.githubContent(
      from: body, title: title, baseURL: baseURL, relevantVersion: relevantVersion)
    {
      return ResolvedReleaseNotes(content: content, quality: .genuine, provenance: .githubRelease)
    }
    guard !Task.isCancelled,
      let url = ReleaseNotesMarkup.firstReleaseNotesURL(
        in: body, baseURL: baseURL, version: relevantVersion), url != baseURL,
      let linked = await fetchChangelogContent(
        from: [url], versionPrefix: relevantVersion, allowsLatestFallback: false),
      let content = try? ReleaseNotesMarkup.attributedString(
        from: linked.text, baseURL: linked.baseURL
      ).get()
    else { return nil }
    return ResolvedReleaseNotes(content: content, quality: .genuine, provenance: .changelog)
  }

  @concurrent
  func fetchChangelogContent(
    from urls: [URL], versionPrefix: String?, allowsLatestFallback: Bool
  ) async -> ChangelogContent? {
    await withTaskGroup(of: ChangelogContent?.self) { group in
      var seen = Set<URL>()
      var remaining = urls.filter { seen.insert($0).inserted }.makeIterator()
      func scheduleNext() {
        guard let url = remaining.next() else { return }
        _ = group.addTaskUnlessCancelled {
          guard let html = try? await fetchHTML(from: url), !Task.isCancelled else { return nil }
          return await changelogContent(
            fromHTML: html, url: url, versionPrefix: versionPrefix,
            allowsLatestFallback: allowsLatestFallback)
        }
      }

      // Keep at most two candidates active and stop as soon as one succeeds.
      scheduleNext()
      scheduleNext()
      while let content = await group.next(), !Task.isCancelled {
        if let content {
          group.cancelAll()
          return content
        }
        scheduleNext()
      }
      return nil
    }
  }

  private func changelogContent(
    fromHTML html: String, url: URL, versionPrefix: String?, allowsLatestFallback: Bool
  ) async -> ChangelogContent? {
    guard !Task.isCancelled else { return nil }
    if let selected = ReleaseNotesMarkup.relevantChangelogText(
      fromHTML: html, version: versionPrefix, pageURL: url,
      allowFirstSectionFallback: allowsLatestFallback)
    {
      return ChangelogContent(text: selected, baseURL: url)
    }
    return await linkedChangelog(in: html, at: url, version: versionPrefix)
  }

  func linkedChangelog(in html: String, at url: URL, version: String?) async -> ChangelogContent? {
    guard !Task.isCancelled,
      let link = ReleaseNotesMarkup.linkedChangelogURL(
        fromHTML: html, version: version, pageURL: url),
      link != url, let page = try? await fetchHTML(from: link), !Task.isCancelled,
      let selected = ReleaseNotesMarkup.relevantChangelogText(
        fromHTML: page, version: version, pageURL: link, allowFirstSectionFallback: false)
    else { return nil }
    return ChangelogContent(text: selected, baseURL: link)
  }

  func fetchHTML(from url: URL) async throws -> String {
    try await htmlCache.value(for: url) {
      do {
        return try await ReleaseNotesFetcher(loader: loader).fetchMarkup(from: url)
      } catch is ReleaseNotesFetchError {
        throw FetchHTMLError.unusableText
      }
    }
  }

  private func fetchGitHubReleaseData(from url: URL) async throws -> Data {
    guard url.isHTTPSWithoutCredentials else { throw FetchHTMLError.unusableText }
    return try await githubCache.value(for: url) {
      var request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 6)
      request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
      request.setValue("Latest", forHTTPHeaderField: "User-Agent")

      let limit = ReleaseNotesFetcher.maximumMarkupSize
      let result = try await loader.load(request, maximumResponseSize: limit)
      guard let response = result.response as? HTTPURLResponse,
        response.url?.isHTTPSWithoutCredentials == true
      else { throw FetchHTMLError.unusableText }
      if response.statusCode == 404 { throw GitHubReleaseFetchError.notFound }
      guard response.statusCode == 200, result.data.count <= limit,
        response.expectedContentLength <= Int64(limit)
      else { throw FetchHTMLError.unusableText }
      return result.data
    }
  }
}
