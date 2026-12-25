// Copyright © 2026 Max Langer and ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import AppKit
import ApplicationServices
import Synchronization

private enum Scenario: String, CaseIterable {
  case inspect, update, open, disabled, modal, minimized, multipleWindows, changedInstallation,
    slowResponse

  var expectedPresses: Int { self == .update || self == .slowResponse ? 1 : 0 }
}

/// A virtual AX tree backed by one real NSButton. No displayed windows, URLs or installers.
@MainActor
private final class Fixture: NSObject {
  private let app = NSApplication.shared
  private var button: NSButton?
  private var presses = 0
  private let scenario: Scenario

  init(_ scenario: Scenario) { self.scenario = scenario }

  func run() {
    alarm(10)
    guard app.activationPolicy() == .prohibited || app.setActivationPolicy(.prohibited)
    else { exit(1) }
    let window = NSAccessibilityElement()
    window.setAccessibilityRole(.window)
    window.setAccessibilityParent(app)
    window.setAccessibilityModal(scenario == .modal)
    window.setAccessibilityMinimized(scenario == .minimized)
    app.setAccessibilityWindows(scenario == .multipleWindows ? [window, window] : [window])
    app.setAccessibilityChildren([window])
    buildProduct(in: window)

    DispatchQueue.main.async {
      print("ready")
      fflush(stdout)
    }
    // Report the actual callback count after the parent finishes its AX requests.
    DispatchQueue.global().async {
      _ = FileHandle.standardInput.readDataToEndOfFile()
      DispatchQueue.main.async { [self] in
        guard !app.isActive, app.windows.isEmpty else { exit(1) }
        print("\(presses)")
        exit(0)
      }
    }
    app.run()
  }

  private func buildProduct(in window: NSAccessibilityElement) {
    func node(
      _ parent: NSAccessibilityElement, _ role: NSAccessibility.Role,
      _ id: String? = nil, _ value: String? = nil
    ) -> NSAccessibilityElement {
      let child = NSAccessibilityElement()
      child.setAccessibilityRole(role)
      child.setAccessibilityParent(parent)
      child.setAccessibilityIdentifier(id)
      child.setAccessibilityValue(value)
      parent.accessibilityAddChildElement(child)
      return child
    }
    let split = node(window, .splitGroup)
    let page = node(node(split, .group), .list, "AppStore.productPage")
    let header = node(
      node(page, .list), .group, "AppStore.shelfItem.ProductLockupCollectionViewCell")
    let name = node(header, .staticText, "AppStore.shelfItemSubComponent.title", "Sample")
    let offer = NSButton(
      title: scenario == .open ? "Open" : "Update", target: self, action: #selector(receive))
    offer.isEnabled = scenario != .disabled
    offer.setAccessibilityIdentifier(
      scenario == .open ? "AppStore.offerButton[state=open]" : "AppStore.offerButton[state=update]")
    offer.setAccessibilityParent(header)
    button = offer
    guard let cell = offer.cell else { exit(1) }
    header.setAccessibilityChildren([name, cell])
    let badgeCell = node(node(page, .list), .group, "AppStore.shelfItem.BadgeCollectionViewCell")
    let badge = node(badgeCell, .staticText, "AppStore.productPage.badge.artwork")
    _ = node(badge, .staticText, nil, "Sample Inc.")
    let section = node(page, .list)
    _ = node(
      node(section, .group), .button, "AppStore.shelf.seeAllButton[id=2,parentId=mostRecentVersion]"
    )
    let id = "AppStore.shelfItem.TitledParagraphCollectionViewCell"
    _ = node(node(section, .group, id), .staticText, id, "Version 2, Today, Fixes")
  }

  @objc private func receive(_ sender: NSButton) {
    presses += 1
    sender.title = "Updating"
    sender.setAccessibilityIdentifier("AppStore.offerButton[state=progress]")
    if scenario == .slowResponse { Thread.sleep(forTimeInterval: 0.85) }
  }
}

@main
private enum Probe {
  private enum Failure: Error { case setup, focusChanged, noAccess, unexpectedResult(Scenario) }

  @MainActor
  static func main() async {
    let args = CommandLine.arguments
    if args.count == 3, args[1] == "--fixture", let scenario = Scenario(rawValue: args[2]) {
      Fixture(scenario).run()
      return
    }
    guard args.count == 1 else { exit(1) }
    do {
      for scenario in Scenario.allCases { try await check(scenario) }
    } catch {
      print("App Store handoff probe failed (\(error))")
      exit(1)
    }
  }

  @MainActor
  private static func check(_ scenario: Scenario) async throws {
    let workspace = NSWorkspace.shared
    guard let original = workspace.frontmostApplication?.processIdentifier,
      let target = AppStoreUpdateButton(
        name: "Sample", developer: "Sample Inc.", version: "2", updateTitle: "Update")
    else { throw Failure.setup }
    let changed = Mutex(false)
    let observer = workspace.notificationCenter.addObserver(
      forName: NSWorkspace.didActivateApplicationNotification, object: nil, queue: nil
    ) { _ in changed.withLock { $0 = true } }
    defer { workspace.notificationCenter.removeObserver(observer) }

    // Accept no target PID or path. The only target is this invocation's own child.
    let child = Process()
    child.executableURL = Bundle.main.executableURL
    child.arguments = ["--fixture", scenario.rawValue]
    let input = Pipe()
    let output = Pipe()
    child.standardInput = input
    child.standardOutput = output
    try child.run()
    defer {
      try? input.fileHandleForWriting.close()
      child.waitUntilExit()
    }
    let response = output.fileHandleForReading
    guard String(decoding: response.availableData, as: UTF8.self) == "ready\n", child.isRunning
    else { throw Failure.setup }
    let pid = child.processIdentifier
    let element = AppStoreElement(AXUIElementCreateApplication(pid))
    guard element.role == "AXApplication" else { throw Failure.noAccess }
    let blocksNavigation = [.modal, .minimized, .multipleWindows].contains(scenario)
    guard element.canNavigate != blocksNavigation else { throw Failure.unexpectedResult(scenario) }
    let result = await target.perform(
      scenario == .inspect ? .inspect : .update, pid: pid, until: .now + .seconds(3),
      isAllowed: { child.isRunning && !changed.withLock { $0 } },
      validateInstallation: { scenario != .changedInstallation })
    try input.fileHandleForWriting.close()
    let report = String(decoding: response.readDataToEndOfFile(), as: UTF8.self)
    child.waitUntilExit()
    guard !changed.withLock({ $0 }), workspace.frontmostApplication?.processIdentifier == original
    else { throw Failure.focusChanged }
    guard child.terminationStatus == 0, report == "\(scenario.expectedPresses)\n"
    else { throw Failure.unexpectedResult(scenario) }
    let outcome: String
    switch result {
    case .verified where scenario == .inspect: outcome = "verified"
    case .pressed(let status) where scenario.expectedPresses == 1:
      guard status == .success || (scenario == .slowResponse && status == .cannotComplete)
      else { throw Failure.unexpectedResult(scenario) }
      outcome = String(status.rawValue)
    case nil where scenario.expectedPresses == 0 && scenario != .inspect: outcome = "skipped"
    default: throw Failure.unexpectedResult(scenario)
    }
    print("PASS \(scenario)  AX=\(outcome)  callbacks=\(scenario.expectedPresses)  focus unchanged")
  }
}
