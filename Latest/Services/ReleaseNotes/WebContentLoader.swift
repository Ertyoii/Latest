//
//  WebContentLoader.swift
//  Latest
//
//  Created by Max Langer on 26.09.23.
//  Copyright © 2023 Max Langer. All rights reserved.
//

import WebKit

/// Object that loads websites for given URLs and returns their content as HTML.
@MainActor
final class WebContentLoader: NSObject {
  private let maximumMarkupSize: Int

  init(maximumMarkupSize: Int = ReleaseNotesFetcher.maximumMarkupSize) {
    self.maximumMarkupSize = maximumMarkupSize
  }

  deinit {
    pendingContentUpdateTask?.cancel()
    loadTimeoutTask?.cancel()
  }

  /// Each awaiting task owns a single navigation. Cancellation retires its
  /// continuation through the same path as navigation errors and timeouts.
  static func content(
    from url: URL, extractContent: (@Sendable (String) async -> String?)? = nil
  ) async throws -> String {
    let loader = WebContentLoader()
    return try await withTaskCancellationHandler {
      try Task.checkCancellation()
      return try await withCheckedThrowingContinuation { continuation in
        loader.load(from: url, extractContent: extractContent) { continuation.resume(with: $0) }
      }
    } onCancel: {
      Task { @MainActor in
        loader.finish(.failure(CancellationError()), for: loader.currentLoadID)
      }
    }
  }

  /// Loads contents for the given URL.
  ///
  /// A nil extraction waits for another mutation. Only the accepted snapshot is delivered.
  func load(
    from url: URL,
    extractContent: (@Sendable (String) async -> String?)? = nil,
    contentUpdateHandler: @escaping @MainActor (Result<String, Error>) -> Void
  ) {
    cancel()
    guard url.isFileURL || ReleaseNotesFetcher.permits(url) else {
      contentUpdateHandler(.failure(ReleaseNotesFetchError.invalidResponse))
      return
    }
    localDocument = url.isFileURL ? url : nil
    let loadID = UUID()
    currentLoadID = loadID
    currentUpdateHandler = contentUpdateHandler
    self.extractContent = extractContent
    let webView = makeWebView()
    self.webView = webView
    currentNavigation = webView.load(URLRequest(url: url))
    scheduleLoadTimeout(for: loadID)
  }

  /// Cancels any active load and suppresses delayed content updates.
  func cancel() {
    pendingContentUpdateTask?.cancel()
    pendingContentUpdateTask = nil
    loadTimeoutTask?.cancel()
    loadTimeoutTask = nil
    currentLoadID = UUID()
    currentNavigation = nil
    localDocument = nil
    observingDOM = false
    currentUpdateHandler = nil
    extractContent = nil
    guard let webView else { return }
    webView.stopLoading()
    webView.navigationDelegate = nil
    webView.configuration.userContentController.removeScriptMessageHandler(
      forName: "updateHandler", contentWorld: .defaultClient)
    self.webView = nil
  }

  // MARK: - Accessors

  /// The web view actually loading the web contents.
  ///
  /// Required for some websites that use scripts to populate the sites contents.
  private var webView: WKWebView?
  private var localDocument: URL?

  private func makeWebView() -> WKWebView {
    let config = WKWebViewConfiguration()
    config.websiteDataStore = .nonPersistent()
    config.mediaTypesRequiringUserActionForPlayback = .all

    // Invalidate an in-flight extraction at the first mutation. Send only
    // one more message when the burst ends, including changes to text nodes.
    let source = """
      (() => {
        const handler = window.webkit.messageHandlers.updateHandler;
        let timer;
        const changed = () => {
          if (timer === undefined) handler.postMessage("changing");
          clearTimeout(timer);
          timer = setTimeout(() => {
            timer = undefined;
            handler.postMessage("settled");
          }, 120);
        };
        new MutationObserver(changed).observe(document, {
          childList: true, characterData: true, subtree: true
        });
        changed();
      })();
      """

    let script = WKUserScript(
      source: source, injectionTime: .atDocumentEnd, forMainFrameOnly: true, in: .defaultClient)
    config.userContentController.addUserScript(script)
    config.userContentController.add(
      MessageHandler(loader: self), contentWorld: .defaultClient, name: "updateHandler")

    // Responsive pages may never mount their article in a zero-sized viewport.
    let webView = WKWebView(
      frame: CGRect(x: 0, y: 0, width: 800, height: 600), configuration: config)
    webView.navigationDelegate = self

    return webView
  }

  /// The current navigation object.
  private var currentNavigation: WKNavigation?

  /// The identifier for the most recent load.
  private var currentLoadID = UUID()

  private var extractContent: (@Sendable (String) async -> String?)?

  private var currentUpdateHandler: (@MainActor (Result<String, Error>) -> Void)?

  private var observingDOM = false
  private var pendingContentUpdateTask: Task<Void, Never>?

  /// Timeout work for dynamic pages that never finish or never settle.
  private var loadTimeoutTask: Task<Void, Never>?

  // MARK: - Utilities

  private func scheduleContentUpdate(after delay: Duration = .zero) {
    let loadID = currentLoadID
    pendingContentUpdateTask?.cancel()
    pendingContentUpdateTask = Task { @MainActor [weak self] in
      if delay > .zero { try? await Task.sleep(for: delay) }
      guard !Task.isCancelled, let self, loadID == self.currentLoadID else { return }
      await self.notifyContentUpdate(for: loadID)
    }
  }

  private func scheduleLoadTimeout(for loadID: UUID) {
    loadTimeoutTask = Task { @MainActor [weak self] in
      try? await Task.sleep(for: .seconds(8))
      guard !Task.isCancelled, let self else { return }
      self.finish(.failure(WebContentLoaderError.timedOut), for: loadID)
    }
  }

  /// Forwards the current page contents to the caller of the load method.
  private func notifyContentUpdate(for loadID: UUID) async {
    guard loadID == currentLoadID,
      currentUpdateHandler != nil,
      let webView
    else { return }

    do {
      // Bound IPC before copying the DOM into the app. JavaScript counts UTF-16
      // code units, so check the actual byte budget for multibyte text as well.
      let result = try await webView.callAsyncJavaScript(
        """
        const html = document.documentElement.outerHTML;
        return html.length > limit ? null : html;
        """, arguments: ["limit": maximumMarkupSize], in: nil, contentWorld: .defaultClient)
      guard !Task.isCancelled, loadID == currentLoadID, currentUpdateHandler != nil else { return }
      guard let html = result as? String, html.utf8.count <= maximumMarkupSize else {
        throw ReleaseNotesFetchError.oversized
      }
      guard !html.isEmpty else { return }

      let content: String
      if let extractContent {
        guard let extracted = await extractContent(html) else { return }
        content = extracted
      } else {
        content = html
      }
      guard !Task.isCancelled else { return }
      finish(.success(content), for: loadID)
    } catch {
      guard !Task.isCancelled else { return }
      finish(.failure(error), for: loadID)
    }
  }

  private func finish(_ result: Result<String, Error>, for loadID: UUID) {
    guard loadID == currentLoadID, let handler = currentUpdateHandler else { return }
    // Clear ownership before invoking a callback that may start another load.
    cancel()
    handler(result)
  }

}

extension WebContentLoader: WKNavigationDelegate {

  func webView(_ webView: WKWebView, decidePolicyFor action: WKNavigationAction) async
    -> WKNavigationActionPolicy
  {
    guard webView === self.webView, action.targetFrame?.isMainFrame == true else { return .cancel }
    guard let url = action.request.url, !action.shouldPerformDownload,
      localDocument.map({ $0 == url }) ?? ReleaseNotesFetcher.permits(url)
    else {
      finish(.failure(ReleaseNotesFetchError.invalidResponse), for: currentLoadID)
      return .cancel
    }
    return .allow
  }

  func webView(_ webView: WKWebView, decidePolicyFor navigation: WKNavigationResponse) async
    -> WKNavigationResponsePolicy
  {
    guard webView === self.webView, navigation.isForMainFrame else { return .cancel }
    do {
      let response = navigation.response
      if let localDocument {
        guard response.url == localDocument else { throw ReleaseNotesFetchError.invalidResponse }
      } else {
        try ReleaseNotesFetcher.validate(response, maximumSize: maximumMarkupSize)
      }
      guard navigation.canShowMIMEType else { throw ReleaseNotesFetchError.invalidResponse }
      return .allow
    } catch {
      finish(.failure(error), for: currentLoadID)
      return .cancel
    }
  }

  func webViewWebContentProcessDidTerminate(_ webView: WKWebView) {
    guard webView === self.webView else { return }
    finish(.failure(ReleaseNotesFetchError.invalidResponse), for: currentLoadID)
  }

  func webView(_ webView: WKWebView, didFinish navigation: WKNavigation!) {
    // Only fall back to a native timer if the injected observer never started.
    guard webView === self.webView, navigation == currentNavigation, !observingDOM else { return }
    scheduleContentUpdate(after: .milliseconds(150))
  }

  func webView(_ webView: WKWebView, didFail navigation: WKNavigation!, withError error: Error) {
    guard webView === self.webView, navigation == currentNavigation else { return }
    finish(.failure(error), for: currentLoadID)
  }

  func webView(
    _ webView: WKWebView, didFailProvisionalNavigation navigation: WKNavigation!,
    withError error: Error
  ) {
    guard webView === self.webView, navigation == currentNavigation else { return }
    finish(.failure(error), for: currentLoadID)
  }

}

extension WebContentLoader {
  /// WebKit retains script handlers; forwarding weakly avoids owning the loader.
  private final class MessageHandler: NSObject, WKScriptMessageHandler {
    weak var loader: WebContentLoader?
    init(loader: WebContentLoader) { self.loader = loader }
    func userContentController(
      _ userContentController: WKUserContentController, didReceive message: WKScriptMessage
    ) {
      guard let loader, message.webView === loader.webView, message.name == "updateHandler" else {
        return
      }
      switch message.body as? String {
      case "changing":
        loader.observingDOM = true
        loader.pendingContentUpdateTask?.cancel()
        loader.pendingContentUpdateTask = nil
      case "settled":
        loader.scheduleContentUpdate()
      default:
        break
      }
    }
  }
}

private enum WebContentLoaderError: Error {
  case timedOut
}
