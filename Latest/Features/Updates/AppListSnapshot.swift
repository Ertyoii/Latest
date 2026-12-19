//
//  AppListSnapshot.swift
//  Latest
//
//  Created by Max Langer on 08.01.22.
//  Copyright © 2022 Max Langer. All rights reserved.
//

import Foundation

/// Describes the contents of the app list.
///
/// This structure supports the following states:
/// - All apps with updates available
/// - All installed apps, separated from the ones with updates through sections
/// - A filtered list of apps based on a given filter string
@MainActor
struct AppListSnapshot {
  private struct PreparedSections {
    let availableUpdates: [App]
    let installedUpdates: [App]
    let ignoredUpdates: [App]
    let components: Components
  }

  /// Keep the original discovery inventory intact. Group only known companion
  /// paths with their actual installed parent, and never hide an independent update.
  private struct Components {
    var byParent = [URL: [App]]()
    var parents = [URL: App]()

    init(_ apps: [App]) {
      for child in apps where !child.updateAvailable && child.bundle.source == .none {
        let parentID: String
        let path: String
        switch child.bundleIdentifier {
        case "com.amazon.SendToKindleUninstaller", "com.amazon.UsbFileManager":
          let file =
            child.bundleIdentifier == "com.amazon.UsbFileManager"
            ? "USB File Manager.app" : "Uninstall Send to Kindle.app"
          guard child.fileURL.lastPathComponent == file else { continue }
          parentID = "com.amazon.SendToKindle"
          path =
            child.fileURL.deletingLastPathComponent().appending(path: "Send to Kindle.app").path
        case "com.logi.pluginservice":
          guard child.fileURL.path == "/Applications/Utilities/LogiPluginService.app" else {
            continue
          }
          parentID = "com.logi.optionsplus"
          path = "/Applications/logioptionsplus.app"
        default: continue
        }
        guard
          let parent = apps.first(where: {
            $0.bundleIdentifier == parentID && $0.fileURL.path == path
          })
        else { continue }
        byParent[parent.identifier, default: []].append(child)
        parents[child.identifier] = parent
      }
      for key in byParent.keys {
        byParent[key]?.sort { $0.name < $1.name }
      }
    }
  }

  func components(of app: App) -> [App] {
    preparedSections.components.byParent[app.identifier] ?? []
  }

  func parent(of app: App) -> App? {
    preparedSections.components.parents[app.identifier]
  }

  /// The query after which apps can be filtered
  let filterQuery: String?

  /// The apps from which the content is created
  let apps: [App]

  let checkingGeneration: Int?

  private let settings: any AppListSettingsProviding

  /// Initializes the snapshot with the given list of apps and filter query.
  init(
    withApps apps: [App],
    filterQuery: String?,
    settings: any AppListSettingsProviding = AppListSettings.shared,
    checkingGeneration: Int? = nil
  ) {
    self.init(
      apps: apps,
      filterQuery: filterQuery,
      settings: settings,
      checkingGeneration: checkingGeneration,
      preparedSections: Self.prepareSections(
        from: apps, settings: settings, checkingGeneration: checkingGeneration),
      appsByIdentifier: Dictionary(
        apps.lazy.map { ($0.identifier, $0) }, uniquingKeysWith: { first, _ in first })
    )
  }

  private init(
    apps: [App],
    filterQuery: String?,
    settings: any AppListSettingsProviding,
    checkingGeneration: Int?,
    preparedSections: PreparedSections,
    appsByIdentifier: [App.Bundle.Identifier: App],
    previous: AppListSnapshot? = nil
  ) {
    self.filterQuery = filterQuery
    self.apps = apps
    self.settings = settings
    self.checkingGeneration = checkingGeneration
    self.preparedSections = preparedSections
    let sections = Self.generateSections(from: preparedSections, filterQuery: filterQuery)
    self.appsByIdentifier = appsByIdentifier
    // Successive keystrokes often leave every visible row in the same place.
    // Compare object identity so refreshed metadata can never be hidden.
    if let previous,
      sections.elementsEqual(
        previous.sections,
        by: { left, right in
          left.section == right.section && left.apps.elementsEqual(right.apps, by: { $0 === $1 })
        })
    {
      rows = previous.rows
    } else {
      rows = Rows(sections: sections)
    }
  }

  /// Returns a new snapshot containing an updated filter query.
  func updated(with filterQuery: String?) -> AppListSnapshot {
    AppListSnapshot(
      apps: apps, filterQuery: filterQuery, settings: settings,
      checkingGeneration: checkingGeneration,
      preparedSections: Self.prepareSections(
        from: apps, settings: settings, checkingGeneration: checkingGeneration),
      appsByIdentifier: appsByIdentifier, previous: self)
  }

  /// Refilters the existing snapshot without recategorizing or resorting unchanged apps.
  func refiltered(with filterQuery: String?) -> AppListSnapshot {
    AppListSnapshot(
      apps: apps,
      filterQuery: filterQuery,
      settings: settings,
      checkingGeneration: checkingGeneration,
      preparedSections: preparedSections,
      appsByIdentifier: appsByIdentifier,
      previous: self
    )
  }

  /// An immutable presentation shared by queries that leave the sidebar unchanged.
  @MainActor
  final class Rows {
    let sections: [SectionContent]
    let entries: [Entry]
    fileprivate let indexes: [App.Bundle.Identifier: Int]

    fileprivate init(sections: [SectionContent]) {
      self.sections = sections
      (entries, indexes) = AppListSnapshot.generateEntries(from: sections)
    }

    func app(withIdentifier identifier: App.Bundle.Identifier) -> App? {
      guard let index = indexes[identifier], case .app(let app) = entries[index] else { return nil }
      return app
    }
  }

  let rows: Rows
  var entries: [Entry] { rows.entries }
  var sections: [SectionContent] { rows.sections }

  private let appsByIdentifier: [App.Bundle.Identifier: App]

  private let preparedSections: PreparedSections

  /// Sorts and filters all available apps based on the given filter criteria.
  private static func prepareSections(
    from apps: [App],
    settings: any AppListSettingsProviding,
    checkingGeneration: Int?
  ) -> PreparedSections {
    let showInstalledUpdates = settings.showInstalledUpdates
    let showIgnoredUpdates = settings.showIgnoredUpdates
    let includeUnsupportedApps = settings.includeUnsupportedApps
    let includeAppsWithLimitedSupport = settings.includeAppsWithLimitedSupport
    let sortOrder = settings.sortOrder

    var availableUpdates = [App]()
    var installedUpdates = [App]()
    var ignoredUpdates = [App]()
    let components = Components(apps)

    for app in apps {
      if !components.parents.isEmpty && components.parents[app.identifier] != nil { continue }
      // Filter installed updates
      if !showInstalledUpdates && !(app.updateAvailable || app.isIgnored) {
        continue
      }

      // Filter ignored apps
      if !showIgnoredUpdates && app.isIgnored {
        continue
      }

      // Filter unsupported apps
      if !includeUnsupportedApps && !app.supported
        && !(checkingGeneration != nil && app.isSourcePending)
      {
        continue
      }

      // Filter apps not using the builtin updater
      if !includeAppsWithLimitedSupport && app.updateAvailable && !app.usesBuiltInUpdater {
        continue
      }

      if checkingGeneration != nil {
        installedUpdates.append(app)
      } else if app.isIgnored {
        ignoredUpdates.append(app)
      } else if app.updateAvailable {
        availableUpdates.append(app)
      } else {
        installedUpdates.append(app)
      }
    }

    if checkingGeneration != nil {
      // Only local metadata determines the position of a row while remote
      // results arrive. Newly visible rows obey the same order as existing ones.
      Self.sort(&installedUpdates, by: sortOrder, usingInstalledDate: true)
      return PreparedSections(
        availableUpdates: [], installedUpdates: installedUpdates, ignoredUpdates: [],
        components: components)
    }

    Self.sort(&availableUpdates, by: sortOrder)
    Self.sort(&ignoredUpdates, by: sortOrder)
    Self.sort(&installedUpdates, by: sortOrder)
    return PreparedSections(
      availableUpdates: availableUpdates,
      installedUpdates: installedUpdates,
      ignoredUpdates: ignoredUpdates, components: components
    )
  }

  private static func generateSections(
    from preparedSections: PreparedSections, filterQuery: String?
  ) -> [SectionContent] {
    let filter = filterQuery.flatMap {
      $0.isEmpty ? nil : NameFilter(query: $0, components: preparedSections.components)
    }
    let availableUpdates =
      filter?.apply(to: preparedSections.availableUpdates)
      ?? preparedSections.availableUpdates
    let installedUpdates =
      filter?.apply(to: preparedSections.installedUpdates)
      ?? preparedSections.installedUpdates
    let ignoredUpdates =
      filter?.apply(to: preparedSections.ignoredUpdates)
      ?? preparedSections.ignoredUpdates

    return [
      SectionContent(
        section: Self.updatableAppsSection(withCount: availableUpdates.count),
        apps: availableUpdates),
      SectionContent(
        section: Self.updatedAppsSection(withCount: installedUpdates.count), apps: installedUpdates),
      SectionContent(
        section: Self.ignoredAppsSection(withCount: ignoredUpdates.count), apps: ignoredUpdates),
    ].filter { !$0.apps.isEmpty }
  }

  private static func generateEntries(from sections: [SectionContent]) -> (
    [Entry], [App.Bundle.Identifier: Int]
  ) {
    let capacity = sections.reduce(sections.count) { $0 + $1.apps.count }
    var entries = [Entry]()
    entries.reserveCapacity(capacity)
    var indexes = [App.Bundle.Identifier: Int](minimumCapacity: capacity - sections.count)
    for section in sections {
      entries.append(.section(section.section))
      for app in section.apps {
        if indexes[app.identifier] == nil { indexes[app.identifier] = entries.count }
        entries.append(.app(app))
      }
    }
    return (entries, indexes)
  }

  private struct NameFilter {
    let query: CFString
    let locale: CFLocale
    let asciiQuery: String?
    let requiresUnicodeName: Bool
    let invalid: Bool
    private var matchingParents = Set<URL>()

    init(query: String, components: Components) {
      let current = Locale.current
      self.query = query as CFString
      locale = current as CFLocale
      // An embedded NUL cannot be part of a filename. Some localized
      // searches return an invalid UTF-16 range for a trailing NUL.
      invalid = query.utf8.contains(0)
      // Turkic locales distinguish dotted and dotless I even in ASCII text.
      let language = current.language.languageCode?.identifier
      let ascii = query.utf8.allSatisfy { $0 < 128 }
      asciiQuery =
        language != "tr" && language != "az" && ascii ? query.lowercased() : nil
      // Case folding can map ß to ss, but never an ideograph to ASCII.
      requiresUnicodeName = !ascii && query.unicodeScalars.contains { $0.properties.isIdeographic }
      guard !invalid else { return }
      for (parent, children) in components.byParent
      where children.contains(where: {
        localizedMatch($0.name)
          || localizedMatch($0.fileURL.deletingPathExtension().lastPathComponent)
      }) {
        matchingParents.insert(parent)
      }
    }

    func apply(to apps: [App]) -> [App] {
      guard !invalid, !apps.isEmpty else { return [] }
      guard var asciiQuery else {
        return matching(apps) {
          (!matchingParents.isEmpty && matchingParents.contains($0.identifier))
            || (!(requiresUnicodeName && $0.bundle.nameIsASCII) && localizedMatch($0.name))
        }
      }
      return asciiQuery.withUTF8 { needle in
        matching(apps) { app in
          if !matchingParents.isEmpty && matchingParents.contains(app.identifier) { return true }
          guard app.bundle.nameIsASCII else { return localizedMatch(app.name) }
          var name = app.bundle.lowercasedName
          return name.withUTF8 { $0.containsBytes(needle) }
        }
      }
    }

    // Share the locale and query across rows and ask only for a Boolean.
    // Nonliteral matching preserves composed and decomposed spellings.
    private func localizedMatch(_ name: String) -> Bool {
      let string = name as CFString
      return CFStringFindWithOptionsAndLocale(
        string, query, CFRange(location: 0, length: CFStringGetLength(string)),
        [.compareCaseInsensitive, .compareNonliteral], locale, nil)
    }

    /// Share the original array until the first exclusion.
    private func matching(_ apps: [App], where matches: (App) -> Bool) -> [App] {
      guard let firstMiss = apps.firstIndex(where: { !matches($0) }) else { return apps }
      var result = Array(apps[..<firstMiss])
      for app in apps[(firstMiss + 1)...] where matches(app) { result.append(app) }
      return result
    }
  }

  private static func sort(
    _ apps: inout [App], by sortOrder: AppListSettings.SortOptions, usingInstalledDate: Bool = false
  ) {
    apps.sort { lhs, rhs in
      if sortOrder == .updateDate {
        let leftDate = usingInstalledDate ? lhs.bundle.modificationDate : lhs.updateDate
        let rightDate = usingInstalledDate ? rhs.bundle.modificationDate : rhs.updateDate
        if leftDate != rightDate { return leftDate > rightDate }
      }
      let leftName = lhs.bundle.lowercasedName
      let rightName = rhs.bundle.lowercasedName
      if leftName != rightName { return leftName < rightName }
      return lhs.identifier.absoluteString < rhs.identifier.absoluteString
    }
  }

  // MARK: - Accessors

  func firstIndex(of app: App) -> Int? {
    rows.indexes[app.identifier]
  }

  func app(withIdentifier identifier: App.Bundle.Identifier?) -> App? {
    guard let identifier else { return nil }
    return appsByIdentifier[identifier]
  }

  // MARK: - Section Builder

  private static func updatableAppsSection(withCount numberOfApps: Int) -> Section {
    let title = NSLocalizedString(
      "AvailableUpdatesSection", comment: "Table Section Header for available updates")
    return Section(title: title, numberOfApps: numberOfApps)
  }

  private static func updatedAppsSection(withCount numberOfApps: Int) -> Section {
    let title = NSLocalizedString(
      "InstalledAppsSection", comment: "Table Section Header for already installed apps")
    return Section(title: title, numberOfApps: numberOfApps)
  }

  private static func ignoredAppsSection(withCount numberOfApps: Int) -> Section {
    let title = NSLocalizedString(
      "IgnoredAppsSection", comment: "Table Section Header for ignored apps")
    return Section(title: title, numberOfApps: numberOfApps)
  }

}

extension AppListSnapshot {
  struct SectionContent: Identifiable {
    let section: Section
    let apps: [App]

    var id: String { section.title }
  }

  /// Defines one entry in the filtered update.
  enum Entry: Equatable, Hashable {
    /// Represents one app in the list.
    case app(App)

    /// Represents one section header in the list.
    case section(Section)

  }

  /// A section used for grouping multiple results.
  struct Section: Equatable, Hashable {

    /// The title of the section.
    let title: String

    /// The number of apps this section encloses.
    let numberOfApps: Int

  }
}
