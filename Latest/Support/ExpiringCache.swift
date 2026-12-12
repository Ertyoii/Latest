// Fork contributions © 2026 ertyoii. Licensed under GPL-3.0; see LICENSE.md.

import Foundation

/// Small, bounded caches owned by an actor or lock. A hit changes eviction
/// priority, never the deadline. Use monotonic time so clock changes cannot
/// make stale network responses or directory counts appear fresh.
struct ExpiringCache<Key: Hashable & Sendable, Value: Sendable>: Sendable {
  private struct Entry: Sendable {
    let value: Value
    let cost: Int
    let expires: ContinuousClock.Instant
    var accessed: ContinuousClock.Instant
  }

  private let countLimit: Int
  private let costLimit: Int
  private var entries = [Key: Entry]()
  private var totalCost = 0

  init(countLimit: Int, costLimit: Int = .max) {
    precondition(countLimit > 0 && costLimit >= 0)
    self.countLimit = countLimit
    self.costLimit = costLimit
  }

  mutating func value(for key: Key, at now: ContinuousClock.Instant = .now) -> Value? {
    guard let entry = entries[key] else { return nil }
    guard now < entry.expires else {
      remove(key)
      return nil
    }
    entries[key]?.accessed = now
    return entry.value
  }

  mutating func store(
    _ value: Value, for key: Key, lifetime: Duration, cost: Int = 0,
    at now: ContinuousClock.Instant = .now
  ) {
    remove(key)
    guard (0...costLimit).contains(cost), lifetime > .zero else { return }

    // A normal insertion needs no scan. Under pressure prefer expired values
    // to the least recently accessed live value, even for negative lookups.
    while entries.count >= countLimit || totalCost > costLimit - cost {
      guard
        let oldest = entries.min(by: {
          let a = $0.value
          let b = $1.value
          if (a.expires <= now) != (b.expires <= now) { return a.expires <= now }
          return a.accessed < b.accessed
        })
      else { break }
      remove(oldest.key)
    }
    entries[key] = Entry(value: value, cost: cost, expires: now + lifetime, accessed: now)
    totalCost += cost
  }

  mutating func remove(_ key: Key) {
    if let entry = entries.removeValue(forKey: key) { totalCost -= entry.cost }
  }

  mutating func removeAll() {
    entries.removeAll(keepingCapacity: true)
    totalCost = 0
  }
}
