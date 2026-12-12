// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import Foundation

/// Stateless selection and parsing off the main actor. Production providers
/// share bounded request caches. Each injected transport gets its own caches.
struct ReleaseNotesRemote: Sendable {
  static let shared = ReleaseNotesRemote(loader: URLSessionReleaseNotesHTTPDataLoader())

  private let htmlCache = ReleaseNotesHTMLCache()
  private let githubCache = ReleaseNotesGitHubCache()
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
    if let pageSource,
      let notes = await githubReleasePageNotes(
        fromAPIURL: pageSource, relevantVersion: relevantVersion)
    {
      return .success(notes)
    }
    guard !Task.isCancelled else { return .failure(CancellationError()) }
    guard let fallbackHTML else { return .failure(failure) }
    return await ReleaseNotesMarkup.attributedStringByPreparingOffMain(
      from: fallbackHTML, baseURL: nil, relevantVersion: relevantVersion
    ).map {
      ResolvedReleaseNotes(content: $0, quality: .degraded, provenance: .bundledFallback)
    }
  }

  private func githubReleaseNotes(
    fromBody body: String, title: String?, baseURL: URL?, relevantVersion: String?
  ) async -> ResolvedReleaseNotes? {
    let body = Self.deduplicating(
      title: title, in: body.trimmingCharacters(in: .whitespacesAndNewlines))
    if let releaseNotes = await githubReleaseNotes(
      fromUsefulMarkup: body, title: title, baseURL: baseURL, relevantVersion: relevantVersion)
    {
      return releaseNotes
    }

    return await linkedReleaseNotes(
      fromMarkup: body, baseURL: baseURL, relevantVersion: relevantVersion)
  }

  private func githubReleasePageNotes(fromAPIURL apiURL: URL, relevantVersion: String?) async
    -> ResolvedReleaseNotes?
  {
    guard let webURL = Self.githubReleaseWebURL(fromAPIURL: apiURL),
      let html = try? await fetchHTML(from: webURL)
    else {
      return nil
    }
    guard !Task.isCancelled, let bodyHTML = Self.githubReleaseBodyHTML(fromHTML: html) else {
      return nil
    }

    if let releaseNotes = await githubReleaseNotes(
      fromUsefulMarkup: bodyHTML, title: nil, baseURL: webURL, relevantVersion: relevantVersion)
    {
      return releaseNotes
    }

    return await linkedReleaseNotes(
      fromMarkup: bodyHTML, baseURL: webURL, relevantVersion: relevantVersion)
  }

  private func githubReleaseNotes(
    fromUsefulMarkup markup: String, title: String?, baseURL: URL?, relevantVersion: String?
  ) async -> ResolvedReleaseNotes? {
    guard
      let releaseNotes = await ReleaseNotesMarkup.githubAttributedStringByPreparingOffMain(
        from: markup,
        title: title,
        baseURL: baseURL,
        relevantVersion: relevantVersion
      )
    else { return nil }
    return try? releaseNotes.get().mapToResolved(quality: .genuine, provenance: .githubRelease)
  }

  private func linkedReleaseNotes(
    fromMarkup markup: String, baseURL: URL?, relevantVersion: String?
  ) async -> ResolvedReleaseNotes? {
    guard !Task.isCancelled,
      let linkedURL = ReleaseNotesMarkup.firstReleaseNotesURL(in: markup, baseURL: baseURL),
      linkedURL != baseURL,
      let linkedHTML = try? await fetchHTML(from: linkedURL)
    else {
      return nil
    }

    if let result = await ReleaseNotesMarkup.attributedStringFromChangelogByPreparingOffMain(
      fromHTML: linkedHTML,
      baseURL: linkedURL,
      relevantVersion: relevantVersion,
      allowFirstSectionFallback: false
    ) {
      return try? result.get().mapToResolved(quality: .genuine, provenance: .changelog)
    }

    return nil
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
    func content(in page: String, at url: URL, allowFirstSection: Bool) -> ChangelogContent? {
      guard !Task.isCancelled else { return nil }
      func text() -> String? {
        ReleaseNotesMarkup.relevantChangelogText(
          fromHTML: page, version: versionPrefix, pageURL: url,
          allowFirstSectionFallback: allowFirstSection)
      }
      func article() -> String? {
        ReleaseNotesMarkup.releaseContentHTML(fromHTML: page, version: versionPrefix, pageURL: url)
      }
      let prefersText = ReleaseNotesMarkup.usesSourceSpecificTextExtraction(for: url)
      let selected = prefersText ? text() ?? article() : article() ?? text()
      return selected.map { ChangelogContent(text: $0, baseURL: url) }
    }

    // Use the same platform and version rules on the index and a linked page.
    if let selected = content(in: html, at: url, allowFirstSection: allowsLatestFallback) {
      return selected
    }
    guard !Task.isCancelled,
      let linkedURL = ReleaseNotesMarkup.linkedChangelogURL(
        fromHTML: html, version: versionPrefix, pageURL: url),
      linkedURL != url,
      let linkedHTML = try? await fetchHTML(from: linkedURL)
    else { return nil }
    return content(in: linkedHTML, at: linkedURL, allowFirstSection: false)
  }

  func fetchHTML(from url: URL) async throws -> String {
    try await htmlCache.html(for: url) {
      do {
        return try await ReleaseNotesFetcher(loader: loader).fetchMarkup(from: url)
      } catch is ReleaseNotesFetchError {
        throw FetchHTMLError.unusableText
      }
    }
  }

  private func fetchGitHubReleaseData(from url: URL) async throws -> Data {
    guard url.isHTTPSWithoutCredentials else { throw FetchHTMLError.unusableText }
    return try await githubCache.data(for: url) {
      var request = URLRequest(url: url, cachePolicy: .useProtocolCachePolicy, timeoutInterval: 6)
      request.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
      request.setValue("Latest", forHTTPHeaderField: "User-Agent")

      let limit = ReleaseNotesCandidateScorer.maximumMarkupSize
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
