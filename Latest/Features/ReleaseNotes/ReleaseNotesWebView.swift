//
//  ReleaseNotesWebView.swift
//  Latest
//
//  Created by ertyoii on 19.07.26.
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-08-01.
//  Licensed under GPL-3.0; see LICENSE.md.

import Combine
import SwiftUI
import WebKit

/// Defer WebKit until the first document. Subsequent loading and message
/// states keep the page alive to preserve text selection and scroll position.
struct ReleaseNotesWebView: View {
  let text: ReleaseNotesContent?
  @State private var hasMountedPage = false

  var body: some View {
    if text != nil || hasMountedPage {
      ReleaseNotesRenderer(text: text)
        .onAppear { hasMountedPage = true }
    } else {
      Color.clear
    }
  }
}

private struct ReleaseNotesRenderer: View {
  let text: ReleaseNotesContent?
  @StateObject private var renderer = ReleaseNotesPage()
  @FocusState private var focus: SidebarFocus?
  @Environment(\.windowFocus) private var windowFocus

  var body: some View {
    WebView(renderer.page)
      // The native detail surface owns the background, including before first
      // paint. The HTML body must also stay transparent while appearance syncs.
      .webViewContentBackground(.hidden)
      .focused(windowFocus ?? $focus, equals: .releaseNotes)
      .webViewBackForwardNavigationGestures(.disabled)
      .webViewMagnificationGestures(.disabled)
      .accessibilityElement(children: .contain)
      .accessibilityLabel("Release Notes")
      .accessibilityIdentifier("release-notes.web")
      .onAppear { renderer.display(text) }
      .onChange(of: text.map(ObjectIdentifier.init)) { renderer.display(text) }
      .onDisappear { renderer.stop() }
  }
}

@MainActor
private final class ReleaseNotesPage: ObservableObject {
  let page: WebPage
  private var displayedText: ReleaseNotesContent?

  init() {
    var configuration = WebPage.Configuration()
    configuration.websiteDataStore = .nonPersistent()
    configuration.defaultNavigationPreferences.allowsContentJavaScript = false
    page = WebPage(configuration: configuration, navigationDecider: ReleaseNotesNavigationDecider())
  }

  func display(_ text: ReleaseNotesContent?) {
    guard let text, displayedText !== text else { return }
    displayedText = text
    page.load(html: ReleaseNotesWebDocument.html(for: text))
  }

  func stop() {
    page.stopLoading()
    displayedText = nil
  }
}

private struct ReleaseNotesNavigationDecider: WebPage.NavigationDeciding {
  func decidePolicy(
    for action: WebPage.NavigationAction, preferences: inout WebPage.NavigationPreferences
  ) async -> WKNavigationActionPolicy {
    if action.navigationType == .linkActivated,
      let url = ReleaseNotesContent.externalURL(action.request.url)
    {
      MacApplicationWorkspace.shared.open(url)
    }
    return action.navigationType == .other && action.request.url?.absoluteString == "about:blank"
      ? .allow : .cancel
  }
}

/// Serializes only the prepared rich text. No vendor scripts, styles, embeds or
/// network resources enter the display web view.
enum ReleaseNotesWebDocument {
  static func html(for text: ReleaseNotesContent) -> String {
    var body = [UInt8]()
    body.reserveCapacity(text.string.utf8.count + text.runs.count * 16)
    var atStart = true
    var wrapped = false
    for segment in text.runs {
      // Keep the original line breaks for selection and copying. A list item
      // can span multiple runs with different links and emphasis.
      if segment.text == "\n" {
        if wrapped { body.append(contentsOf: "</span>".utf8) }
        body.append(10)
        atStart = true
        wrapped = false
        continue
      }
      if atStart, let opening = paragraphOpening(for: segment) {
        body.append(contentsOf: opening.utf8)
        wrapped = true
      }
      atStart = false
      let link = ReleaseNotesContent.externalURL(segment.link)
      if let link {
        body.append(contentsOf: "<a href=\"".utf8)
        appendEscaped(link.absoluteString, to: &body)
        body.append(contentsOf: "\">".utf8)
      }
      if let style = segment.style {
        if style.strikethrough { body.append(contentsOf: "<s>".utf8) }
        if style.monospaced { body.append(contentsOf: "<code>".utf8) }
        if style.italic { body.append(contentsOf: "<em>".utf8) }
        if style.bold { body.append(contentsOf: "<strong>".utf8) }
      }
      appendEscaped(segment.text, to: &body, normalizingTabs: true)
      if let style = segment.style {
        if style.bold { body.append(contentsOf: "</strong>".utf8) }
        if style.italic { body.append(contentsOf: "</em>".utf8) }
        if style.monospaced { body.append(contentsOf: "</code>".utf8) }
        if style.strikethrough { body.append(contentsOf: "</s>".utf8) }
      }
      if link != nil { body.append(contentsOf: "</a>".utf8) }
    }
    if wrapped { body.append(contentsOf: "</span>".utf8) }
    return """
      <!doctype html><html><head><meta charset="utf-8">
      <meta name="color-scheme" content="light dark">
      <meta name="viewport" content="width=device-width, initial-scale=1">
      <meta http-equiv="Content-Security-Policy" content="default-src 'none'; style-src 'unsafe-inline'">
      <style>
      :root { color-scheme: light dark; overscroll-behavior: none; }
      body { margin: 0; padding: 14px 20px; font: 13px/1.6 -apple-system, sans-serif;
        color: CanvasText; background: transparent; overflow-wrap: anywhere; }
      main { white-space: pre-wrap; }
      main > span { display: inline-block; vertical-align: top; box-sizing: border-box; width: 100%; }
      .heading { padding-block-start: 6px; }
      a { color: -apple-system-blue; }
      code { font-family: ui-monospace, monospace; font-size: 12px; }
      </style></head><body><main aria-label="Release Notes">\(String(decoding: body, as: UTF8.self))</main></body></html>
      """
  }

  private static func paragraphOpening(for run: ReleaseNotesContent.Run) -> String? {
    guard let paragraph = run.style?.paragraph else { return nil }
    if paragraph.headIndent > 0, paragraph.firstLineHeadIndent >= 0,
      paragraph.firstLineHeadIndent <= paragraph.headIndent
    {
      let start = Int(min(paragraph.firstLineHeadIndent, 80))
      let continuation = paragraph.firstLineHeadIndent == paragraph.headIndent
      let marker = continuation ? 0 : (run.text.hasPrefix("• ") ? 10 : 14)
      return #"<span style="padding-inline-start:\#(start + marker)px;text-indent:-\#(marker)px">"#
    }
    return paragraph.spacingBefore > 0 ? #"<span class="heading">"# : nil
  }

  private static func appendEscaped(
    _ string: String, to result: inout [UInt8], normalizingTabs: Bool = false
  ) {
    var source = string
    source.makeContiguousUTF8()
    let bytes = source.utf8Span.span
    var start = 0
    for index in 0..<bytes.count {
      let replacement: String
      switch bytes[index] {
      case UInt8(ascii: "&"): replacement = "&amp;"
      case UInt8(ascii: "<"): replacement = "&lt;"
      case UInt8(ascii: ">"): replacement = "&gt;"
      case UInt8(ascii: "\""): replacement = "&quot;"
      case 9 where normalizingTabs: replacement = " "
      default: continue
      }
      bytes.extracting(start..<index).withUnsafeBufferPointer { result.append(contentsOf: $0) }
      result.append(contentsOf: replacement.utf8)
      start = index + 1
    }
    bytes.extracting(start...).withUnsafeBufferPointer { result.append(contentsOf: $0) }
  }
}
