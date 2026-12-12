// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import SwiftUI

/// A cache hit renders in the first frame without starting a view task.
/// Never show the previous selection's image while a new icon is loading.
struct AppIconView: View {
  private let key: IconCache.Key
  private let showsPlaceholder: Bool
  @State private var loaded: IconCache.Icon?

  init(app: App, showsPlaceholder: Bool) {
    key = IconCache.Key(app)
    self.showsPlaceholder = showsPlaceholder
  }

  var body: some View {
    let cache = IconCache.shared
    if let icon = loaded?.key == key ? loaded : cache.cachedIcon(for: key) {
      Image(nsImage: icon.image).resizable().scaledToFit()
    } else {
      Group {
        if showsPlaceholder {
          Image(nsImage: cache.placeholder).resizable().scaledToFit()
        } else {
          Color.clear
        }
      }
      .task(id: key) {
        let icon = await cache.icon(for: key)
        guard !Task.isCancelled else { return }
        loaded = icon ?? IconCache.Icon(key: key, image: cache.placeholder)
      }
    }
  }
}
