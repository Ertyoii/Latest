//
//  ReleaseNotesDetailViewModel.swift
//  Latest
//
//  Created by ertyoii on 19.07.26.
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-08-01.
//  Licensed under GPL-3.0; see LICENSE.md.

import AppKit
import Combine

struct ReleaseNotesMessage: Equatable {
  let title: String?
  let description: String

  init(error: Error) {
    if let localizedError = error as? LocalizedError,
      let failureReason = localizedError.failureReason
    {
      title = localizedError.localizedDescription
      description = failureReason
    } else {
      title = nil
      description = error.localizedDescription
    }
  }

  static let noSelection = ReleaseNotesMessage(
    title: NSLocalizedString(
      "NoAppSelectedTitle",
      comment: "Title of release notes empty state"
    ),
    description: NSLocalizedString(
      "NoAppSelectedDescription",
      comment: "Description of release notes empty state"
    )
  )

  init(title: String?, description: String) {
    self.title = title
    self.description = description
  }
}

enum ReleaseNotesDetailContentState {
  case message(ReleaseNotesMessage)
  case loading
  case text(ReleaseNotesContent)
}

@MainActor
protocol ReleaseNotesProviding: AnyObject {
  func cancel()
  func releaseNotes(
    for app: App,
    cacheKey: ReleaseNotesCacheKey?,
    with completion: @escaping ReleaseNotesProvider.Completion
  )
}

extension ReleaseNotesProvider: ReleaseNotesProviding {}

@MainActor
final class ReleaseNotesDetailViewModel: ObservableObject {
  @Published private(set) var app: App?
  @Published private(set) var contentState: ReleaseNotesDetailContentState = .message(.noSelection)

  private let releaseNotesProvider: ReleaseNotesProviding
  private var loadingTask: Task<Void, Never>?
  private var requestTask: Task<Void, Never>?
  private var displayRequestID: UInt64 = 0
  private var displayedKey: String?
  private var selectionCatalogRevision = ReleaseNotesSourceCatalog.revision

  init(releaseNotesProvider: ReleaseNotesProviding = ReleaseNotesProvider()) {
    self.releaseNotesProvider = releaseNotesProvider
  }

  deinit {
    loadingTask?.cancel()
    requestTask?.cancel()
  }

  func display(_ app: App?, waitForSelectionToSettle: Bool = false) {
    let catalogRevision = ReleaseNotesSourceCatalog.revision
    let confirmedPendingSelection = !waitForSelectionToSettle && requestTask != nil
    guard
      self.app !== app || catalogRevision != selectionCatalogRevision || confirmedPendingSelection
    else { return }
    selectionCatalogRevision = catalogRevision
    // Rediscovery can change the bundle's Electron feed at the same path and version.
    if let app, app.releaseNotes == nil, self.app?.bundle !== app.bundle { displayedKey = nil }
    if self.app !== app { self.app = app }
    let nextKey =
      waitForSelectionToSettle ? nil : app.map(ReleaseNotesCacheKey.init(app:))
    // Presentation-only refreshes keep an equivalent request in flight. A
    // pending keyboard selection still needs cancellation when a click returns
    // to the notes already on screen.
    if !waitForSelectionToSettle && nextKey?.selectionIdentifier == displayedKey
      && requestTask == nil
    {
      return
    }

    displayRequestID &+= 1
    let requestID = displayRequestID
    // A cancelled request has no reusable result. Returning to that app must
    // request its notes again; a completed result can remain visible and reused.
    if loadingTask != nil {
      displayedKey = nil
      if app == nil || waitForSelectionToSettle { releaseNotesProvider.cancel() }
    }
    loadingTask?.cancel()
    loadingTask = nil
    requestTask?.cancel()
    requestTask = nil
    MigrationTelemetry.shared.detailCommitted()

    guard let app else {
      displayedKey = nil
      contentState = .message(.noSelection)
      return
    }

    if waitForSelectionToSettle {
      // Wait beyond the real repeat interval; passing rows update the header
      // immediately but never start notes decoding or a loading timer.
      let quietInterval = max(0.12, NSEvent.keyRepeatInterval * 1.5)
      requestTask = Task { [weak self] in
        try? await Task.sleep(for: .seconds(quietInterval))
        guard !Task.isCancelled, let self, self.displayRequestID == requestID else { return }
        self.requestTask = nil
        self.requestNotes(for: app, requestID: requestID)
      }
    } else {
      requestNotes(for: app, requestID: requestID, key: nextKey)
    }
  }

  private func requestNotes(for app: App, requestID: UInt64, key: ReleaseNotesCacheKey? = nil) {
    // App metadata is immutable. Hash embedded notes only after keyboard
    // selection settles, rather than doing work proportional to every passed
    // changelog's size on the main thread.
    let nextKey = key ?? ReleaseNotesCacheKey(app: app)
    guard nextKey.selectionIdentifier != displayedKey else { return }
    displayedKey = nextKey.selectionIdentifier
    if app.error != nil {
      // The background catalog lookup can still recover notes for a failed update check.
      contentState = .message(ReleaseNotesMessage(error: LatestError.releaseNotesUnavailable))
    }
    loadingTask = Task { [weak self] in
      try? await Task.sleep(for: .milliseconds(200))
      guard !Task.isCancelled,
        let self,
        self.displayRequestID == requestID
      else { return }
      self.contentState = .loading
    }
    releaseNotesProvider.releaseNotes(for: app, cacheKey: nextKey) { [weak self] result in
      guard let self,
        self.displayRequestID == requestID,
        self.app?.identifier == app.identifier
      else { return }
      self.loadingTask?.cancel()
      self.loadingTask = nil

      switch result {
      case .success(let text) where !text.isBlank:
        self.contentState = .text(text)
      case .success:
        self.contentState = .message(
          ReleaseNotesMessage(error: LatestError.releaseNotesUnavailable))
      case .failure(let error):
        self.contentState = .message(ReleaseNotesMessage(error: error))
      }
    }
  }

}
