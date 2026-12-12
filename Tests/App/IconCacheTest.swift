// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import AppKit
import XCTest

@testable import Latest

@MainActor
final class IconCacheTest: XCTestCase {
  func testOversizedIconsDoNotOverflowTheCacheCostOrEvictNormalIcons() async {
    let ordinary = IconCache.Key(makeTestApp(name: "Ordinary", version: "1"))
    let huge = IconCache.Key(makeTestApp(name: "Huge", version: "1"))
    let cache = IconCache { url in
      let side: CGFloat = url == ordinary.url ? 32 : 4_000_000_000
      return NSImage(size: NSSize(width: side, height: side))
    }
    let regular = await cache.icon(for: ordinary)
    let oversized = await cache.icon(for: huge)
    XCTAssertNotNil(regular)
    XCTAssertNotNil(oversized)
    XCTAssertNil(cache.cachedIcon(for: huge))
    XCTAssertTrue(cache.cachedIcon(for: ordinary) === regular)
  }

  func testRowAndHeaderShareOneReadWhenAnotherReaderIsCancelled() async throws {
    let started = expectation(description: "Icon read started")
    let gate = AsyncStream<Void>.makeStream()
    var count = 0
    let cache = IconCache { _ in
      count += 1
      started.fulfill()
      for await _ in gate.stream { break }
      return NSImage(size: NSSize(width: 32, height: 32))
    }
    let key = IconCache.Key(makeTestApp(name: "Shared", version: "1"))
    let requests = (0..<12).map { _ in Task { await cache.icon(for: key) } }
    await fulfillment(of: [started], timeout: 2)
    requests[0].cancel()
    gate.continuation.finish()
    let cancelled = await requests[0].value
    XCTAssertNil(cancelled)
    for request in requests.dropFirst() {
      let icon = await request.value
      XCTAssertNotNil(icon)
      XCTAssertTrue(icon === cache.cachedIcon(for: key))
    }
    XCTAssertEqual(count, 1)
  }

  func testReplacedAppAtSamePathAndDateCannotReuseOldOrPendingIcon() async throws {
    let started = expectation(description: "Old icon started")
    var count = 0
    let cache = IconCache { _ in
      count += 1
      if count == 1 {
        started.fulfill()
        try? await Task.sleep(for: .seconds(1))
      }
      return NSImage(size: NSSize(width: 32, height: 32))
    }
    let old = IconCache.Key(makeTestApp(name: "Replaced", version: "1"))
    let new = IconCache.Key(makeTestApp(name: "Replaced", version: "2"))
    let pending = Task { await cache.icon(for: old) }
    await fulfillment(of: [started], timeout: 2)
    let updated = await cache.icon(for: new)
    let previous = await pending.value
    XCTAssertNil(previous)
    XCTAssertNotNil(updated)
    XCTAssertNil(cache.cachedIcon(for: old))
    XCTAssertTrue(cache.cachedIcon(for: new) === updated)
    XCTAssertEqual(count, 2)
  }

  func testMissingFileCanBeRetriedAndCancellingLastReaderStopsWork() async throws {
    let started = expectation(description: "Only reader started")
    let stopped = expectation(description: "Only reader cancelled")
    var count = 0
    let cache = IconCache { _ in
      count += 1
      if count == 1 {
        started.fulfill()
        do { try await Task.sleep(for: .seconds(2)) } catch { stopped.fulfill() }
        return nil
      }
      return count == 2 ? nil : NSImage(size: NSSize(width: 32, height: 32))
    }
    let key = IconCache.Key(makeTestApp(name: "Offline", version: "1"))
    let request = Task { await cache.icon(for: key) }
    await fulfillment(of: [started], timeout: 2)
    request.cancel()
    await fulfillment(of: [stopped], timeout: 1)
    let cancelled = await request.value
    XCTAssertNil(cancelled)
    let missing = await cache.icon(for: key)
    XCTAssertNil(missing)
    let retried = await cache.icon(for: key)
    XCTAssertNotNil(retried)
    XCTAssertEqual(count, 3)
  }
}
