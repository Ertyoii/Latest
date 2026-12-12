// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import CoreGraphics

/// Rows have fixed heights. Store one position per section instead of allocating
/// a frame for every installed app whenever search results change.
@MainActor
struct SidebarLayout {
  private static let headerHeight =
    VisualMetrics.sectionHeaderHeight + VisualMetrics.sectionHeaderSpacing
  private let headers: [Int]
  let contentHeight: CGFloat

  init(sections: [AppListSnapshot.SectionContent]) {
    var count = 0
    headers = sections.map { section in
      defer { count += section.apps.count + 1 }
      return count
    }
    contentHeight =
      CGFloat(count - headers.count) * VisualMetrics.appRowHeight
      + CGFloat(headers.count) * Self.headerHeight
  }

  func frame(forAppAt index: Int) -> CGRect {
    let preceding = headers.count { $0 < index }
    let y =
      CGFloat(index - preceding) * VisualMetrics.appRowHeight
      + CGFloat(preceding) * Self.headerHeight
    return CGRect(
      x: 0, y: y, width: VisualMetrics.sidebarIdealWidth, height: VisualMetrics.appRowHeight)
  }
}
