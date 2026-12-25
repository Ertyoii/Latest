// Copyright © 2026 Max Langer and ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import ApplicationServices
import SwiftUI
import XCTest

@testable import Latest

@MainActor
final class AppStoreHandoffTest: XCTestCase {
  func testGeneralSettingsOnlyOfferOneClickForAppStoreInstallation() throws {
    let model = SettingsViewModel(settings: try isolatedAppListSettings(for: self))
    func size(store: Bool, assist: Bool) throws -> CGSize {
      let suite = "LatestTests.Store.\(UUID())"
      let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
      defer { defaults.removePersistentDomain(forName: suite) }
      defaults.setPersistentDomain(
        [
          AppStoreUpdateSettings.alwaysPerformManualUpdates.rawValue: store,
          AppStoreUpdateSettings.pressUpdateInAppStore.rawValue: assist,
        ], forName: suite)
      let view = SettingsRootView(viewModel: model).defaultAppStorage(defaults)
      let host = NSHostingView(rootView: view)
      host.frame.size = host.fittingSize
      host.layoutSubtreeIfNeeded()
      XCTAssertNil(host.window)
      return host.fittingSize
    }
    let standard = try size(store: false, assist: false)
    XCTAssertEqual(standard, try size(store: false, assist: true))
    let manual = try size(store: true, assist: false)
    let assisted = try size(store: true, assist: true)
    XCTAssertEqual(manual.width, standard.width)
    XCTAssertEqual(assisted.width, standard.width)
    if #available(macOS 27.3, *) {
      XCTAssertGreaterThan(manual.height, standard.height)
      XCTAssertGreaterThanOrEqual(assisted.height, manual.height)
    } else {
      XCTAssertEqual(manual, standard)
      XCTAssertEqual(assisted, standard)
    }
  }

  func testBothSettingsAreRequiredAndOnlyAppStoreAccessIsRequested() throws {
    let suite = "LatestTests.Store.\(UUID())"
    let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
    defer { defaults.removePersistentDomain(forName: suite) }
    let store = AppStoreUpdateSettings.alwaysPerformManualUpdates.rawValue
    let assist = AppStoreUpdateSettings.pressUpdateInAppStore.rawValue
    XCTAssertEqual(AppStoreUpdateSettings.installer(in: defaults), .latest)
    defaults.set(true, forKey: assist)
    XCTAssertEqual(AppStoreUpdateSettings.installer(in: defaults), .latest)
    defaults.set(false, forKey: assist)
    defaults.set(true, forKey: store)
    XCTAssertEqual(AppStoreUpdateSettings.installer(in: defaults), .appStore)
    defaults.set(true, forKey: assist)
    if #available(macOS 27.3, *) {
      XCTAssertEqual(AppStoreUpdateSettings.installer(in: defaults), .assistedAppStore)
      for prompt in [false, true] {
        let options = try XCTUnwrap(AppStoreHandoff.accessOptions(prompt: prompt))
        XCTAssertEqual(options.count, 2)
        XCTAssertEqual(
          options["AXTrustedCheckOptionTargetBundleIdentifier"] as? String, "com.apple.AppStore")
        XCTAssertEqual(options["AXTrustedCheckOptionPrompt"] as? Bool, prompt)
      }
    } else {
      XCTAssertEqual(AppStoreUpdateSettings.installer(in: defaults), .appStore)
      XCTAssertNil(AppStoreHandoff.accessOptions(prompt: true))
      XCTAssertNil(AppStoreHandoff.accessOptions(prompt: false))
    }
  }

  func testLaunchConfigurationRequestsBackgroundNavigationOnly() {
    let config = AppStoreHandoff.backgroundConfiguration()
    XCTAssertFalse(config.activates)
    XCTAssertFalse(config.addsToRecentItems)
    XCTAssertFalse(config.allowsRunningApplicationSubstitution)
    XCTAssertFalse(config.promptsUserIfNeeded)
  }

  func testOnlyTheRequestedProductAndCurrentReleaseMatch() throws {
    let button = try target()
    let page = window([header()])
    XCTAssertEqual(button.lookup(in: page), .ready(update))
    XCTAssertEqual(button.lookup(in: window([header("Example Pro")])), .loading)
    XCTAssertEqual(button.lookup(in: window([])), .loading)
    XCTAssertEqual(button.lookup(in: window([header()], developer: "Other Developer")), .manual)
    XCTAssertEqual(
      button.lookup(in: window([header()], release: "Version 2.1, Today, Notes for 2")), .manual)
    XCTAssertEqual(
      button.lookup(in: window([header()], release: "Version 12, Today, Notes for 2")), .manual)
    XCTAssertEqual(
      button.lookup(in: window([header()], release: "Version 1, Today, Upgrade to 2")), .manual)
    XCTAssertEqual(button.lookup(in: window([header()], history: false)), .loading)
    XCTAssertEqual(button.lookup(in: window([header(), header()])), .manual)
    let chinese = try target(title: "更新")
    let translated = action("update", "更新")
    let chinesePage = window([header(button: translated)], release: "版本2，今天，优化性能")
    XCTAssertEqual(chinese.lookup(in: chinesePage), .ready(translated))
    XCTAssertEqual(chinese.lookup(in: page), .manual)
  }

  func testProductPageWithTheObservedKindleLayoutRejectsOpenAndRecommendations() throws {
    let data = Data(
      #"""
      {"bundleId":"com.amazon.Lassen","version":"7.72","trackName":"Amazon Kindle: Reading App",
        "trackId":302584613,"artistName":"AMZN Mobile LLC","minimumOsVersion":"14.0",
        "trackViewUrl":"https://apps.apple.com/us/app/amazon-kindle-reading-app/id302584613?uo=4"}
      """#.utf8)
    let entry = try JSONDecoder().decode(AppStoreEntry.self, from: data)
    let button = try XCTUnwrap(AppStoreUpdateButton(entry: entry, updateTitle: "Update"))
    func page(_ action: Element) -> Element {
      window(
        [header("Amazon Kindle: Reading App", button: action)], developer: "AMZN Mobile LLC",
        release: "Version 7.72, 1w ago, Several experience improvements and bug fixes")
    }
    XCTAssertEqual(button.lookup(in: page(action("open", "Open"))), .manual)
    XCTAssertEqual(button.lookup(in: page(update)), .ready(update))
  }

  func testWhatsAppHandoffOnlyProposesTheSelectedRelease() async throws {
    let data = Data(
      #"""
      {"bundleId":"net.whatsapp.WhatsApp","version":"26.49.75","trackName":"WhatsApp",
       "trackId":310633997,"artistName":"WhatsApp Inc.","minimumOsVersion":"14.0",
       "trackViewUrl":"https://apps.apple.com/us/app/whatsapp/id310633997?uo=4"}
      """#.utf8)
    let product = try JSONDecoder().decode(AppStoreEntry.self, from: data)
    let app = App.Bundle(
      version: Version(versionNumber: "26.49.74", buildNumber: nil), name: "WhatsApp",
      bundleIdentifier: product.bundleIdentifier,
      fileURL: URL(fileURLWithPath: "/Fixtures/WhatsApp.app"),
      source: .appStore, modificationDate: .distantPast)
    let offer = action("update", NSLocalizedString("UpdateAction", comment: ""))
    let page = window(
      [header("WhatsApp", button: offer)], developer: "WhatsApp Inc.",
      release: "Version 26.49.75, Today, Fixes")
    var proposed = [Element]()
    let handoff = AppStoreHandoff {
      _, entry, button, intent in
      XCTAssertEqual(entry.pageURL.lastPathComponent, "id310633997")
      guard case .ready(let candidate) = button.lookup(in: page) else {
        XCTFail("Expected a match for the WhatsApp release")
        return .manual
      }
      let attempted = button.confirm(
        candidate, in: page, intent: intent, backgroundWindow: { page }, isAllowed: { true },
        press: {
          proposed.append($0)
          return .success
        })
      if attempted == .verified { return .verified }
      return attempted == .pressed(.success) ? .sent : .manual
    }
    await handoff.start(app: app, entry: product, intent: .inspect)
    XCTAssertEqual(handoff.notice(for: app, version: product.versionNumber)?.result, .verified)
    XCTAssertTrue(proposed.isEmpty)
    await handoff.start(app: app, entry: product, intent: .update)
    await handoff.start(app: app, entry: product, intent: .update)
    XCTAssertEqual(proposed, [offer])
    let notice = try XCTUnwrap(handoff.notice(for: app, version: product.versionNumber))
    XCTAssertEqual(notice.result, .sent)
    XCTAssertEqual(notice.pageURL, product.pageURL)
    XCTAssertNil(handoff.notice(for: app, version: "26.49.76"))
  }

  func testOtherActionsAndDisabledButtonsAreNeverEligible() throws {
    let target = try target()
    var disabled = update
    disabled.canPress = false
    var noIdentifier = update
    noIdentifier.identifier = nil
    for control in [
      action("open", "Open"), action("get", "Get"), action("buy", "Buy"),
      action("redownload", "Update"),
      action("cancel", "Cancel"), action("update", "Update All"), action("update", "Open"),
      action("update", ""), disabled, noIdentifier, Element("AXStaticText", value: "Update"),
    ] {
      XCTAssertEqual(target.lookup(in: window([header(button: control)])), .manual, "\(control)")
    }
    var multiple = header()
    multiple.children?.append(action("open", "Open"))
    XCTAssertEqual(target.lookup(in: window([multiple])), .manual)
  }

  func testUnknownPagesSheetsAndUnreadableHeadersNeverMatch() throws {
    let target = try target()
    XCTAssertEqual(target.lookup(in: window([header()], listID: "AppStore.search")), .loading)
    XCTAssertEqual(target.lookup(in: window([header()], sheet: true)), .manual)
    var unreadable = header()
    unreadable.children = nil
    XCTAssertEqual(target.lookup(in: window([header(), unreadable])), .manual)
    XCTAssertEqual(
      target.lookup(in: window([Element("AXGroup", id: "other", children: header().children)])),
      .loading)
    XCTAssertEqual(target.lookup(in: Element("AXWindow", children: nil)), .manual)
  }

  func testCaffeinatedNavigationWaitsForOneProductPageAndRejectsOverlapAtPress() throws {
    let name = "Caffeinated: Anti Sleep App"
    let button = try XCTUnwrap(
      AppStoreUpdateButton(
        name: name, developer: "Yugen GmbH", version: "3.5.0", updateTitle: "Update"))
    let notes = Element(
      "AXStaticText", id: "AppStore.shelfItem.TitledParagraphCollectionViewCell",
      detail: "Version 3.5.0, 15h ago, Changes")
    func product(copies: Int) -> Element {
      window([header(name)], developer: "Yugen GmbH", copies: copies, paragraph: notes)
    }
    let overlap = product(copies: 2)
    let settled = product(copies: 1)
    XCTAssertEqual(button.lookup(in: overlap), .loading)
    XCTAssertEqual(button.lookup(in: settled), .ready(update))
    XCTAssertNil(
      button.confirm(
        update, in: settled, intent: .update, backgroundWindow: { overlap }, isAllowed: { true },
        press: { _ in
          XCTFail("Never press while two product pages are visible")
          return .failure
        }))
  }

  func testConfirmationRechecksFocusIdentityConsentAndTheProduct() throws {
    let button = try target()
    let first = window([header()])
    var presses = [Element]()
    func attempt(_ current: Element?, allowed: Bool = true, loseFocus: Bool = false) -> Bool {
      var reads = 0
      return button.confirm(
        update, in: first, intent: .update,
        backgroundWindow: {
          reads += 1
          return loseFocus && reads > 1 ? nil : current
        }, isAllowed: { allowed },
        press: {
          presses.append($0)
          return .success
        }) == .pressed(.success)
    }
    XCTAssertFalse(attempt(nil))
    XCTAssertFalse(attempt(first, allowed: false))
    XCTAssertFalse(attempt(first, loseFocus: true))
    XCTAssertFalse(attempt(window([header()], identity: 3)))
    XCTAssertFalse(attempt(window([header("Other App")])))
    XCTAssertFalse(attempt(window([header()], developer: "Someone else")))
    XCTAssertFalse(attempt(window([header()], release: "Version 3, Today, Improved")))
    XCTAssertFalse(attempt(window([header(button: action("open", "Open"))])))
    XCTAssertFalse(attempt(window([header(button: action("update", "Update", identity: 3))])))
    XCTAssertFalse(attempt(window([header()], sheet: true)))
    XCTAssertTrue(presses.isEmpty)
    XCTAssertTrue(attempt(first))
    XCTAssertEqual(presses, [update])
  }

  func testFlatAndNestedVersionFieldsMustAgree() throws {
    let button = try target()
    let id = "AppStore.shelfItem.TitledParagraphCollectionViewCell"
    let release = "Version 2, 5h ago, Fixes"
    let text = Element("AXStaticText", id: id, value: release)
    XCTAssertEqual(button.lookup(in: window([header()], paragraph: text)), .ready(update))
    func group(_ children: [Element]) -> Element {
      Element("AXGroup", id: id, children: children)
    }
    XCTAssertEqual(button.lookup(in: window([header()], paragraph: group([text]))), .ready(update))
    var conflicting = text
    conflicting.detail = "Version 1, Today, Fixes"
    var wrongID = text
    wrongID.identifier = "AppStore.description"
    for invalid in [
      group([]), group([text, text]), group([wrongID]), group([conflicting]),
      group([Element("AXButton", id: id, value: release)]), group([group([text])]),
    ] {
      XCTAssertEqual(button.lookup(in: window([header()], paragraph: invalid)), .manual)
    }
  }

  func testMissingCatalogDataAndStaleVersionsOnlyOfferAManualLink() async throws {
    let handoff = AppStoreHandoff { _, _, _, _ in
      XCTFail("Missing or stale data must not start the handoff")
      return .manual
    }
    let app = makeTestApp(name: "Example", version: "1").bundle
    for product in try [
      entry(name: nil), entry(name: "  "), entry(developer: nil), entry(developer: "\n "),
      entry(version: "1"), entry(version: "0.9"),
    ] {
      await handoff.start(app: app, entry: product, intent: .update)
      let notice = try XCTUnwrap(handoff.notice(for: app, version: product.versionNumber))
      XCTAssertEqual(notice.result, .manual)
      XCTAssertEqual(notice.pageURL, product.pageURL)
    }
    let other = makeTestApp(name: "Wrong", version: "1").bundle
    await handoff.start(app: other, entry: try entry(), intent: .update)
    XCTAssertNil(handoff.notice(for: other, version: "2"))
  }

  func testAnUncertainPressIsNeverRepeatedForTheSameRelease() async throws {
    var requested = [String]()
    let handoff = AppStoreHandoff { _, entry, _, _ in
      requested.append(entry.versionNumber)
      return .uncertain
    }
    let app = makeTestApp(name: "Example", version: "1").bundle
    let product = try entry()
    await handoff.start(app: app, entry: product, intent: .update)
    await handoff.start(app: app, entry: product, intent: .update)
    await handoff.start(app: app, entry: try entry(version: "3"), intent: .update)
    await handoff.start(app: app, entry: product, intent: .update)
    XCTAssertEqual(requested, ["2", "3"])
    XCTAssertEqual(handoff.notice(for: app, version: "2")?.result, .uncertain)
    let updated = makeTestApp(name: "Example", version: "2").bundle
    XCTAssertNil(handoff.notice(for: updated, version: "2"))
  }

  func testRetryRequiresAnotherExplicitRequestAndNoPriorPress() async throws {
    var requests = 0
    let handoff = AppStoreHandoff { _, _, _, _ in
      requests += 1
      switch requests {
      case 1: return .accessRequired
      case 2: return .manual
      default: return .sent
      }
    }
    let app = makeTestApp(name: "Example", version: "1").bundle
    let product = try entry()
    for result in [AppStoreHandoff.Result.accessRequired, .manual, .sent, .sent] {
      await handoff.start(app: app, entry: product, intent: .update)
      let notice = try XCTUnwrap(handoff.notice(for: app, version: "2"))
      XCTAssertEqual(notice.result, result)
      XCTAssertFalse(notice.message.isEmpty)
    }
    XCTAssertEqual(requests, 3)
  }

  func testRepeatedRequestsCoalesceAndSwitchingProductsCancelsThePendingPress() async throws {
    var requests = 0
    let app = makeTestApp(name: "Example", version: "1").bundle
    let first = try entry()
    let second = try entry(id: 456)
    var resume: CheckedContinuation<Void, Never>?
    let started = expectation(description: "First handoff started")
    let handoff = AppStoreHandoff { _, _, _, _ in
      requests += 1
      guard requests == 1 else { return .manual }
      await withCheckedContinuation { continuation in
        resume = continuation
        started.fulfill()
      }
      XCTAssertTrue(Task.isCancelled)
      return .manual
    }
    let pending = Task { await handoff.start(app: app, entry: first, intent: .update) }
    await fulfillment(of: [started], timeout: 2)
    await handoff.start(app: app, entry: first, intent: .update)
    let notice = try XCTUnwrap(handoff.notice(for: app, version: "2"))
    XCTAssertNil(notice.result)
    XCTAssertFalse(notice.message.isEmpty)
    await handoff.start(app: app, entry: second, intent: .update)
    XCTAssertEqual(handoff.notice(for: app, version: "2")?.pageURL, second.pageURL)
    resume?.resume()
    await pending.value
    XCTAssertEqual(requests, 1)
    XCTAssertEqual(handoff.notice(for: app, version: "2")?.result, .manual)
  }

  private func entry(
    name: String? = "Example", developer: String? = "Example Inc.",
    version: String = "2", id: Int = 123
  ) throws -> AppStoreEntry {
    var values: [String: Any] = [
      "bundleId": "com.example.Example", "version": version, "trackId": id,
      "minimumOsVersion": "14.0",
      "trackViewUrl": "https://apps.apple.com/us/app/example/id\(id)",
    ]
    values["trackName"] = name
    values["artistName"] = developer
    return try JSONDecoder().decode(
      AppStoreEntry.self, from: JSONSerialization.data(withJSONObject: values))
  }

  private func target(title: String = "Update") throws -> AppStoreUpdateButton {
    try XCTUnwrap(AppStoreUpdateButton(entry: entry(), updateTitle: title))
  }

  private var update: Element { action("update", "Update") }

  private func action(_ state: String, _ title: String, identity: Int = 1) -> Element {
    Element(
      "AXButton", id: "AppStore.offerButton[state=\(state)]", title: title, identity: identity)
  }

  private func header(_ name: String = "Example", button: Element? = nil) -> Element {
    Element(
      "AXUnknown", id: "AppStore.shelfItem.ProductLockupCollectionViewCell",
      children: [
        Element("AXStaticText", id: "AppStore.shelfItemSubComponent.title", value: name),
        Element("AXButton", id: "AppStore.shelfItemSubComponent.subtitle", title: "Subtitle"),
        button ?? update,
      ])
  }

  private func window(
    _ headers: [Element], developer: String = "Example Inc.",
    release: String = "Version 2, Today, Changes",
    history: Bool = true, listID: String = "AppStore.productPage", sheet: Bool = false,
    copies: Int = 1, identity: Int = 100, paragraph: Element? = nil
  ) -> Element {
    let badge = Element(
      "AXStaticText", id: "AppStore.productPage.badge.artwork",
      children: [
        Element("AXStaticText", value: "DEVELOPER"), Element("AXImage"),
        Element("AXStaticText", value: developer),
      ])
    let versionHistory = Element(
      "AXButton", id: "AppStore.shelf.seeAllButton[id=2,parentId=mostRecentVersion]")
    let paragraphID = "AppStore.shelfItem.TitledParagraphCollectionViewCell"
    let notes =
      paragraph
      ?? Element(
        "AXGroup", id: paragraphID,
        children: [
          Element("AXStaticText", id: paragraphID, value: release, detail: release)
        ])
    let list = Element(
      "AXList", id: listID,
      children: [
        Element("AXList", children: headers),
        Element(
          "AXList",
          children: [
            Element(
              "AXUnknown", id: "AppStore.shelfItem.BadgeCollectionViewCell", children: [badge])
          ]),
        Element(
          "AXList",
          children: [Element("AXGroup", children: history ? [versionHistory] : []), notes]),
        Element(
          "AXList",
          children: [Element("AXGroup", children: [action("update", "Update", identity: 99)])]),
      ])
    let group = Element("AXGroup", children: Array(repeating: list, count: copies))
    let contents =
      [Element("AXSplitGroup", children: [group])] + (sheet ? [Element("AXSheet")] : [])
    return Element("AXWindow", children: contents, identity: identity)
  }

  private struct Element: StoreElement {
    var role: String?
    var identifier: String?
    var children: [Self]?
    var title: String?
    var value: String?
    var detail: String?
    var canPress = true
    let identity: Int

    init(
      _ role: String, id: String? = nil, title: String? = nil, value: String? = nil,
      detail: String? = nil, children: [Self]? = [], identity: Int = 0
    ) {
      self.role = role
      self.identifier = id
      self.title = title
      self.value = value
      self.detail = detail
      self.children = children
      self.identity = identity
    }

    // AX element identity survives changes to the content of the same window or cell.
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.identity == rhs.identity }
  }
}
