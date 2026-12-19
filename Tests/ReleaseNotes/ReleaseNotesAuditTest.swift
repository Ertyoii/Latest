//
//  ReleaseNotesAuditTest.swift
//  Latest Tests
//
//  Created by ertyoii on 30.05.26.
//  Copyright © 2026 Max Langer. All rights reserved.
//
//  Fork contributions © 2026 ertyoii. First committed in this fork 2026-05-30.
//  Licensed under GPL-3.0; see LICENSE.md.

// Opt-in live catalog audit. Ordinary tests never contact vendor websites.
import AppKit
import Foundation
import XCTest

@testable import Latest

final class ReleaseNotesAuditTest: XCTestCase {

  func testInstalledApplicationReleaseNotesAudit() async throws {
    #if LATEST_RELEASE_NOTES_AUDIT
      let directories = AppDirectoryStore(updateHandler: {}).URLs
      let bundles = Self.discoveredBundles(in: directories)
      XCTAssertFalse(bundles.isEmpty, "Expected at least one discoverable app bundle.")

      let updateResults = await Self.updateResults(for: bundles)
      let cacheDirectory = FileManager.default.temporaryDirectory.appendingPathComponent(
        UUID().uuidString)
      defer { try? FileManager.default.removeItem(at: cacheDirectory) }
      let provider = await MainActor.run {
        ReleaseNotesProvider(
          persistentCache: ReleaseNotesPersistentCache(directoryURL: cacheDirectory))
      }
      var rows = [AuditRow]()

      for bundle in bundles {
        guard let updateResult = updateResults[bundle.identifier] else {
          rows.append(
            AuditRow(
              bundle: bundle, status: "not-checked",
              detail: "No update checker operation completed.", excerpt: nil))
          continue
        }

        let app = App(bundle: bundle, update: updateResult, isIgnored: false)
        let rendered = await Self.renderedReleaseNotes(for: app, provider: provider)
        switch rendered {
        case .failure(let error):
          rows.append(
            AuditRow(
              bundle: bundle, status: app.error == nil ? "unavailable" : "update-check-failed",
              detail: String(describing: app.error ?? error), excerpt: nil))
        case .success(let resolved):
          let text = resolved.content.string
          let issues = Self.issues(in: text, quality: resolved.quality, for: bundle)
          rows.append(
            AuditRow(
              bundle: bundle,
              status: issues.isEmpty
                ? (resolved.quality == .genericMetadata ? "metadata-only" : "accepted")
                : "malformed",
              detail: issues.isEmpty
                ? "source=\(app.source.rawValue) quality=\(resolved.quality) provenance=\(resolved.provenance.rawValue)"
                : issues.joined(separator: ", "), excerpt: text))
        }
      }

      let report = Self.report(for: rows, directories: directories)
      try Self.write(report: report)

      let malformedRows = rows.filter { $0.status == "malformed" }
      XCTAssertTrue(
        malformedRows.isEmpty,
        "Malformed release notes remain:\n\(malformedRows.map(\.summary).joined(separator: "\n"))")

      let regressionKeys = Set(["acrobat", "betterdisplay", "telegram", "zed", "zoomus"])
      let installedRegressionRows = rows.filter {
        regressionKeys.contains(ReleaseNotesCatalogCodec.normalizedKey($0.bundle.name))
      }
      let unresolvedRegressionRows = installedRegressionRows.filter { $0.status != "accepted" }
      XCTAssertTrue(
        unresolvedRegressionRows.isEmpty,
        "Current release-note regressions remain:\n\(unresolvedRegressionRows.map(\.summary).joined(separator: "\n"))"
      )
    #else
      throw XCTSkip("Run script/audit_release_notes.sh to audit installed app release notes.")
    #endif
  }

  private static func discoveredBundles(in directories: [URL]) -> [App.Bundle] {
    let bundles = directories.flatMap(BundleCollector.collectBundles)
    var seen = Set<App.Bundle.Identifier>()
    return
      bundles
      .sorted { lhs, rhs in
        lhs.name.localizedCaseInsensitiveCompare(rhs.name) == .orderedAscending
      }
      .filter { bundle in
        seen.insert(bundle.identifier).inserted
      }
  }

  private static func updateResults(for bundles: [App.Bundle]) async -> [App.Bundle.Identifier:
    Result<App.Update, Error>]
  {
    let repository = UpdateRepository.newRepository()
    let execution = await BoundedUpdateCheckExecutor(maximumConcurrentTasks: 6).run(bundles) {
      bundle in
      try await UpdateCheckCoordinator.check(bundle, repository: repository)
    }
    return execution.results.reduce(into: [:]) { results, indexedResult in
      guard bundles.indices.contains(indexedResult.index) else { return }
      results[bundles[indexedResult.index].identifier] = indexedResult.result
    }
  }

  @MainActor
  private static func renderedReleaseNotes(for app: App, provider: ReleaseNotesProvider) async
    -> Result<ResolvedReleaseNotes, Error>
  {
    await withCheckedContinuation { continuation in
      provider.resolvedReleaseNotes(for: app) { result in
        continuation.resume(returning: result)
      }
    }
  }

  func testAuditDistinguishesReleaseIndexesFromLongIndividualNotes() {
    let bundle = App.Bundle(
      version: Version(versionNumber: "26.003.22210", buildNumber: nil),
      name: "Acrobat", bundleIdentifier: "com.adobe.Acrobat.Pro",
      fileURL: URL(filePath: "/tmp/Acrobat.app"), source: .none)
    let index =
      "26.003.22210\nNone\nAdobe Acrobat 2024 Track Installers\u{f0c1}\n24.001.30529 Planned update"
    let issues = Self.issues(in: index, quality: .genuine, for: bundle)
    XCTAssertTrue(issues.contains("unrendered-anchor"))
    XCTAssertTrue(issues.contains("vendor-page-controls"))
    let metadata = "Visual Studio Code 1.151\nRelease date: December 15, 2026 Stable"
    XCTAssertTrue(
      Self.issues(in: metadata, quality: .degraded, for: bundle).contains("not-release-content"))
    let notes =
      "26.003.22210\nBug fixes\n"
      + String(repeating: "• Fixed a crash when opening a PDF.\n", count: 650)
    XCTAssertEqual(Self.issues(in: notes, quality: .genuine, for: bundle), [])
    let archive = "2.2\nFixed crashes\n2.1\nAdded shortcuts\n2.0\nNew features"
    XCTAssertTrue(
      Self.issues(in: archive, quality: .genuine, for: bundle).contains("multiple-releases"))
  }

  private static func issues(in text: String, quality: ReleaseNotesQuality, for bundle: App.Bundle)
    -> [String]
  {
    let trimmedText = text.trimmingCharacters(in: .whitespacesAndNewlines)
    var issues = [String]()

    if trimmedText.isEmpty {
      issues.append("empty")
    }

    if ReleaseNotesMarkup.looksLikeBinaryOrMojibakeText(trimmedText) {
      issues.append("mojibake")
    }

    if !trimmedText.contains(where: \.isLetter) {
      issues.append("no-readable-text")
    }

    let lines = trimmedText.components(separatedBy: .newlines).map {
      $0.trimmingCharacters(in: .whitespacesAndNewlines)
    }.filter { !$0.isEmpty }

    if lines.count > 1,
      ReleaseNotesMarkup.normalizedReleaseLine(lines[0])
        == ReleaseNotesMarkup.normalizedReleaseLine(lines[1])
    {
      issues.append("duplicate-leading-title")
    }

    if lines.filter({ $0 == "-" || $0 == "–" || $0 == "—" }).count >= 4 {
      issues.append("navigation-separators")
    }

    if trimmedText.range(
      of: #"<\s*/?\s*(html|body|p|br|div|span|ul|ol|li|h[1-6]|a|strong|em|table)\b"#,
      options: [.regularExpression, .caseInsensitive]) != nil
    {
      issues.append("raw-html")
    }

    if !ReleaseNotesMarkup.isUsefulReleaseNotesText(trimmedText) {
      issues.append("not-release-content")
    }

    // A single detailed release can be long. Flag actual history, controls
    // and installer indexes instead of treating text length as a defect.
    if lines.lazy.filter({ ReleaseNotesMarkup.isBareVersionLine($0) }).prefix(3).count == 3 {
      issues.append("multiple-releases")
    }
    if trimmedText.contains("\u{f0c1}") || trimmedText.contains("¶\n")
      || trimmedText.range(of: #"(?m) \{#[\w.-]+\}$"#, options: .regularExpression) != nil
    {
      issues.append("unrendered-anchor")
    }
    if [
      "Track Installers", "Available installers", "Get the most recent version",
      "More apps from Apptorium", "Show Changelog", "Hide Changelog",
      "Download Docker Desktop:", "don't currently generate release notes",
    ].contains(where: trimmedText.contains) {
      issues.append("vendor-page-controls")
    }

    let key = ReleaseNotesCatalogCodec.normalizedKey(bundle.name)
    if specificSources.contains(key), quality == .genericMetadata {
      issues.append("generic-known-source")
    }

    if key == "obsidian",
      trimmedText.range(
        of: #"Includes all new features and bug fixes up to Obsidian Desktop|(?m)^\s*•?\s*iOS:"#,
        options: [.regularExpression, .caseInsensitive]) != nil
    {
      issues.append("obsidian-mobile-release-notes")
    }

    if key == "zed" {
      if trimmedText.range(
        of:
          #"Version\s*:|Trusted by world-class developers|Creator of Elixir|(?m)^\s*Loading[.…]?\s*$"#,
        options: [.regularExpression, .caseInsensitive]) != nil
      {
        issues.append("zed-page-chrome")
      }
      if trimmedText.range(
        of: #"This week's release includes|(?m)^\s*Features\s*$"#,
        options: [.regularExpression, .caseInsensitive]) == nil
      {
        issues.append("zed-release-body-missing")
      }
    }

    if key == "zoomus" {
      if trimmedText.range(
        of:
          #"(?s)Windows\s+macOS\s+Linux\s+Android|Type Feature title Description Platforms|Full versions"#,
        options: [.regularExpression, .caseInsensitive]) != nil
      {
        issues.append("zoom-version-matrix")
      }
      if trimmedText.range(
        of: #"Show or hide icon labels|New, enhanced, and changed features|Resolved issues"#,
        options: [.regularExpression, .caseInsensitive]) == nil
      {
        issues.append("zoom-release-body-missing")
      }
    }

    return issues
  }

  private static let specificSources: Set<String> = [
    "1password", "acrobat", "appcleaner", "betterdisplay", "bruno", "chrome", "codexbar",
    "cursor", "docker", "eqmac", "ghostty", "iina", "latestdev", "obsidian", "pdfexpert",
    "rectangle", "surge", "telegram", "zed", "zoomus",
  ]

  private static func report(for rows: [AuditRow], directories: [URL]) -> String {
    var report = [String]()
    report.append("Release Notes Audit")
    report.append("===================")
    report.append("Directories:")
    report.append(contentsOf: directories.map { "- \($0.path)" })
    report.append("")
    report.append("Summary:")

    let statuses = Dictionary(grouping: rows, by: \.status).mapValues(\.count).sorted {
      $0.key < $1.key
    }
    report.append(contentsOf: statuses.map { "- \($0.key): \($0.value)" })
    report.append("")
    report.append("Apps:")

    for row in rows {
      report.append(row.summary)
      if let excerpt = row.excerpt {
        report.append(Self.indentedExcerpt(excerpt))
      }
    }

    return report.joined(separator: "\n") + "\n"
  }

  private static func indentedExcerpt(_ text: String) -> String {
    let normalized =
      text
      .replacingOccurrences(of: #"\n{3,}"#, with: "\n\n", options: .regularExpression)
      .trimmingCharacters(in: .whitespacesAndNewlines)

    let excerpt = String(normalized.prefix(700))
    return excerpt.components(separatedBy: .newlines).map { "    \($0)" }.joined(separator: "\n")
  }

  private static func write(report: String) throws {
    let url: URL
    if let path = ProcessInfo.processInfo.environment["LATEST_RELEASE_NOTES_AUDIT_REPORT"] {
      url = URL(fileURLWithPath: path)
    } else {
      url = URL(fileURLWithPath: #filePath)
        .deletingLastPathComponent()
        .deletingLastPathComponent()
        .appendingPathComponent("build/release-notes-audit.txt")
    }
    try FileManager.default.createDirectory(
      at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
    try report.write(to: url, atomically: true, encoding: .utf8)
    print("Release notes audit report: \(url.path)")
  }

}

private struct AuditRow {
  let bundle: App.Bundle
  let status: String
  let detail: String
  let excerpt: String?

  var summary: String {
    "- \(status): \(bundle.name) \(bundle.version.debugDescription) [\(bundle.source.rawValue)] - \(detail)"
  }
}

extension ReleaseNotesAuditTest {
  @MainActor
  func testCatalogReleaseNotesAudit() async throws {
    #if LATEST_RELEASE_NOTES_AUDIT
      guard
        let catalogPath = ProcessInfo.processInfo.environment["LATEST_RELEASE_NOTES_CASK_CATALOG"],
        let reportPath = ProcessInfo.processInfo.environment["LATEST_RELEASE_NOTES_CATALOG_REPORT"]
      else {
        throw XCTSkip("Pass --catalog PATH to script/audit_release_notes.sh.")
      }
      struct Cask: Decodable {
        let token: String
        let version: String
        let name: [String]
      }
      let casks = try JSONDecoder().decode(
        [Cask].self, from: Data(contentsOf: URL(fileURLWithPath: catalogPath)))
      let tokens = Set(ReleaseNotesSourceCatalog.catalogHomebrewTokens)
      let selected = casks.filter { tokens.contains($0.token) }
      let output = URL(fileURLWithPath: reportPath).deletingLastPathComponent()
        .appendingPathComponent("catalog-rendered", isDirectory: true)
      try FileManager.default.createDirectory(at: output, withIntermediateDirectories: true)
      var rows = [[String: String]]()
      for start in stride(from: 0, to: selected.count, by: 6) {
        let tasks = selected[start..<min(start + 6, selected.count)].map { cask in
          Task { @MainActor () -> [String: String] in
            let version = VersionParser.parse(combinedVersionNumber: cask.version)
            var row = [
              "token": cask.token, "version": cask.version, "name": cask.name.first ?? cask.token,
            ]
            guard
              let source = ReleaseNotesSourceCatalog.releaseNotes(
                forHomebrewToken: cask.token, version: version)
            else {
              row["status"] = "no-route"
              return row
            }
            row["route"] = String(describing: source)
            let bundle = App.Bundle(
              version: version, name: cask.name.first ?? cask.token,
              bundleIdentifier: "audit.catalog." + cask.token,
              fileURL: output.appendingPathComponent(cask.token + ".app"), source: .homebrew)
            let update = App.Update(
              app: bundle, remoteVersion: version, minimumOSVersion: nil,
              source: .homebrew, date: nil, releaseNotes: source,
              updateAction: .external(label: "Audit") { _ in })
            let app = App(bundle: bundle, update: .success(update), isIgnored: false)
            let provider = ReleaseNotesProvider(
              persistentCache: ReleaseNotesPersistentCache(
                directoryURL: output.appendingPathComponent(UUID().uuidString)))
            let result = await Self.renderedReleaseNotes(for: app, provider: provider)
            switch result {
            case .failure(let error):
              row["status"] = "rejected"
              row["error"] = String(describing: error)
            case .success(let resolved):
              let issues = Self.issues(
                in: resolved.content.string, quality: resolved.quality, for: bundle)
              row["status"] = issues.isEmpty ? "rendered" : "malformed"
              if !issues.isEmpty { row["error"] = issues.joined(separator: ", ") }
              row["quality"] = String(describing: resolved.quality)
              row["provenance"] = resolved.provenance.rawValue
              row["text"] = resolved.content.string
              try ReleaseNotesWebDocument.html(for: resolved.content).write(
                to: output.appendingPathComponent(cask.token + ".html"),
                atomically: true, encoding: .utf8)
            }
            print("CATALOG_PROBE " + cask.token + " " + (row["status"] ?? "unknown"))
            return row
          }
        }
        for task in tasks { rows.append(try await task.value) }
        let data = try JSONSerialization.data(
          withJSONObject: rows, options: [.prettyPrinted, .sortedKeys])
        try data.write(to: URL(fileURLWithPath: reportPath), options: .atomic)
      }
      for row in rows where row["status"] == "malformed" {
        XCTFail(
          "\(row["token"] ?? "unknown") rendered malformed notes: \(row["error"] ?? "unknown")")
      }
      XCTAssertEqual(rows.count, selected.count)
      XCTAssertFalse(rows.isEmpty)
    #else
      throw XCTSkip("Pass --catalog PATH to script/audit_release_notes.sh.")
    #endif
  }
}
