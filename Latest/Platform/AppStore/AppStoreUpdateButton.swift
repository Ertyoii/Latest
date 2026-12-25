// Copyright © 2026 Max Langer and ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import ApplicationServices
import Foundation

/// Match only the primary offer on the selected product page. Other sections can
/// advertise unrelated apps and in-app purchases with their own offer buttons.
struct AppStoreUpdateButton: Sendable {
  private let name: String
  private let developer: String
  private let version: String
  private let updateTitle: String

  init?(name: String?, developer: String?, version: String, updateTitle: String) {
    guard let name, !name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      let developer,
      !developer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
      version.first?.isNumber == true, !updateTitle.isEmpty
    else { return nil }
    self.name = name
    self.developer = developer
    self.version = version
    self.updateTitle = updateTitle
  }

  enum Intent: Sendable { case inspect, update }

  enum Outcome: Equatable, Sendable {
    case verified
    case pressed(AXError)
  }

  enum Lookup<Element: StoreElement>: Equatable {
    case loading
    case manual
    case ready(Element)
  }

  func lookup<Element: StoreElement>(in window: Element) -> Lookup<Element> {
    guard window.role == "AXWindow", let contents = window.children,
      !contents.contains(where: { $0.role == "AXSheet" })
    else { return .manual }
    var pages = [Element]()
    for split in contents where split.role == "AXSplitGroup" {
      guard let items = split.children else { return .manual }
      for item in items {
        let views = item.role == "AXGroup" ? item.children : [item]
        guard let views else { return .manual }
        pages += views.filter { $0.role == "AXList" && $0.identifier == "AppStore.productPage" }
      }
    }
    // During navigation the outgoing and incoming product pages can coexist.
    guard pages.count == 1 else { return .loading }
    guard let sections = pages[0].children else { return .manual }

    var headers = [Element]()
    var developers = [Element]()
    var versions = [Element]()
    for section in sections where section.role == "AXList" {
      guard let cells = section.children else { return .manual }
      for cell in cells {
        switch cell.identifier {
        case "AppStore.shelfItem.ProductLockupCollectionViewCell":
          headers.append(cell)
        case "AppStore.shelfItem.BadgeCollectionViewCell":
          guard let badges = cell.children else { return .manual }
          developers += badges.filter { $0.identifier == "AppStore.productPage.badge.artwork" }
        case "AppStore.shelfItem.TitledParagraphCollectionViewCell":
          // Only the current release's section has this Version History link.
          if cells.contains(where: { $0.hasVersionHistory }) { versions.append(cell) }
        default: continue
        }
      }
    }
    guard !headers.isEmpty, !developers.isEmpty, !versions.isEmpty else { return .loading }
    guard headers.count == 1, developers.count == 1, versions.count == 1,
      let items = headers[0].children,
      let badge = developers[0].children
    else { return .manual }
    let titles = items.filter { $0.identifier == "AppStore.shelfItemSubComponent.title" }
    guard titles.count == 1, titles[0].role == "AXStaticText" else { return .manual }
    // An earlier product can remain visible during navigation.
    guard titles[0].value == name else { return .loading }
    guard badge.last?.role == "AXStaticText", badge.last?.value == developer,
      matchesRelease(versions[0])
    else { return .manual }
    let offers = items.filter { $0.identifier?.hasPrefix("AppStore.offerButton") == true }
    guard offers.count == 1, offers[0].isUpdateButton(title: updateTitle) else { return .manual }
    return .ready(offers[0])
  }

  private func matchesRelease<Element: StoreElement>(_ cell: Element) -> Bool {
    // On macOS 27.3 the paragraph can be a group wrapping a single text node
    // with the same identifier. Never search arbitrary descendants for a version.
    let text: Element
    switch cell.role {
    case "AXStaticText": text = cell
    case "AXGroup":
      guard let children = cell.children, children.count == 1,
        children[0].role == "AXStaticText", children[0].identifier == cell.identifier
      else { return false }
      text = children[0]
    default: return false
    }
    let fields = [text.detail, text.value].compactMap { $0 }
    return !fields.isEmpty && fields.allSatisfy(matchesVersion)
  }

  private func matchesVersion(_ description: String) -> Bool {
    // AX groups the localized version, release age and notes into a single description.
    // Read only the first field. A version mentioned in the notes is not sufficient.
    let field = description.prefix { $0 != "," && $0 != "，" }
    guard field.endIndex < description.endIndex,
      let firstDigit = field.firstIndex(where: { $0.isNumber })
    else { return false }
    return field[firstDigit...].trimmingCharacters(in: .whitespacesAndNewlines) == version
  }

  /// AX makes synchronous IPC calls. Keep both the polling and the press off the UI thread.
  @concurrent
  func perform(
    _ intent: Intent, pid: pid_t, until deadline: ContinuousClock.Instant,
    isAllowed: @Sendable () -> Bool, validateInstallation: @Sendable () async -> Bool
  ) async -> Outcome? {
    func allowed() -> Bool {
      !Task.isCancelled && isAllowed() && ContinuousClock.now < deadline
    }
    guard allowed() else { return nil }
    let store = AppStoreElement(AXUIElementCreateApplication(pid))
    var initialWindow: AppStoreElement?
    var previousCandidate: AppStoreElement?
    while allowed() {
      if initialWindow == nil && store.isOpeningFirstWindow {
        try? await Task.sleep(for: .milliseconds(100))
        continue
      }
      guard let window = store.backgroundWindow, initialWindow == nil || initialWindow == window
      else { return nil }
      initialWindow = window
      switch lookup(in: window) {
      case .loading:
        previousCandidate = nil
      case .manual:
        return nil
      case .ready(let candidate):
        if previousCandidate == candidate {
          guard allowed(), await validateInstallation() else { return nil }
          return confirm(
            candidate, in: window, intent: intent, backgroundWindow: { store.backgroundWindow },
            isAllowed: allowed, press: { $0.press() })
        }
        previousCandidate = candidate
      }
      try? await Task.sleep(for: .milliseconds(150))
    }
    return nil
  }

  /// Re-read the product after navigation. A sheet, reused cell or focus change
  /// must not redirect a press. A press counts as attempted even on an AX timeout.
  func confirm<Element: StoreElement>(
    _ candidate: Element, in window: Element, intent: Intent, backgroundWindow: () -> Element?,
    isAllowed: () -> Bool, press: (Element) -> AXError
  ) -> Outcome? {
    guard let current = backgroundWindow(), current == window,
      lookup(in: current) == .ready(candidate), candidate.isUpdateButton(title: updateTitle),
      backgroundWindow() == current, isAllowed()
    else { return nil }
    switch intent {
    case .inspect: return .verified
    case .update: return .pressed(press(candidate))
    }
  }

}

protocol StoreElement: Equatable {
  var role: String? { get }
  var identifier: String? { get }
  var children: [Self]? { get }
  var title: String? { get }
  var value: String? { get }
  var detail: String? { get }
  var canPress: Bool { get }
}

extension StoreElement {
  fileprivate var hasVersionHistory: Bool {
    role == "AXGroup"
      && children?.contains {
        $0.role == "AXButton" && $0.identifier?.hasPrefix("AppStore.shelf.seeAllButton[") == true
          && $0.identifier?.hasSuffix(",parentId=mostRecentVersion]") == true
      } == true
  }

  fileprivate func isUpdateButton(title expected: String) -> Bool {
    role == "AXButton" && identifier == "AppStore.offerButton[state=update]"
      && title == expected && canPress
  }
}

struct AppStoreElement: StoreElement {
  private let element: AXUIElement

  init(_ element: AXUIElement) {
    self.element = element
    AXUIElementSetMessagingTimeout(element, 0.4)
  }

  static func == (lhs: Self, rhs: Self) -> Bool { CFEqual(lhs.element, rhs.element) }

  var role: String? { attribute(kAXRoleAttribute) as? String }
  var identifier: String? { attribute(kAXIdentifierAttribute) as? String }
  var title: String? { attribute(kAXTitleAttribute) as? String }
  var value: String? { attribute(kAXValueAttribute) as? String }
  var detail: String? { attribute(kAXDescriptionAttribute) as? String }
  var children: [Self]? { (attribute(kAXChildrenAttribute) as? [AXUIElement])?.map(Self.init) }

  private func attribute(_ key: String) -> CFTypeRef? {
    var value: CFTypeRef?
    guard AXUIElementCopyAttributeValue(element, key as CFString, &value) == .success else {
      return nil
    }
    return value
  }

  var canNavigate: Bool {
    isOpeningFirstWindow
      || backgroundWindow?.children?.contains(where: { $0.role == "AXSheet" }) == false
  }

  var isOpeningFirstWindow: Bool {
    attribute(kAXFrontmostAttribute) as? Bool == false
      && (attribute(kAXWindowsAttribute) as? [AXUIElement])?.isEmpty == true
  }

  var backgroundWindow: Self? {
    guard attribute(kAXFrontmostAttribute) as? Bool == false,
      let windows = attribute(kAXWindowsAttribute) as? [AXUIElement], windows.count == 1
    else { return nil }
    let window = Self(windows[0])
    guard window.attribute(kAXModalAttribute) as? Bool == false,
      window.attribute(kAXMinimizedAttribute) as? Bool != true
    else { return nil }
    return window
  }

  var canPress: Bool {
    // App Store offer buttons on macOS 27 may omit AXEnabled altogether.
    var enabled: CFTypeRef?
    let status = AXUIElementCopyAttributeValue(element, kAXEnabledAttribute as CFString, &enabled)
    guard status == .attributeUnsupported || (status == .success && enabled as? Bool == true)
    else { return false }
    var actions: CFArray?
    return AXUIElementCopyActionNames(element, &actions) == .success
      && (actions as? [String])?.contains(kAXPressAction) == true
  }

  func press() -> AXError {
    AXUIElementPerformAction(element, kAXPressAction as CFString)
  }
}
