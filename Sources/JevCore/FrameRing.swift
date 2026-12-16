import Foundation
import os

public protocol RingItem: Sendable {
    var byteCount: Int { get }
}

/// The last few frames, held in memory only. Bounded by count and by bytes, whichever bites first.
public final class FrameRing<Item: RingItem>: Sendable {
    public let maxCount: Int
    public let maxBytes: Int
    private let items = OSAllocatedUnfairLock<[Item]>(initialState: [])

    public init(maxCount: Int, maxBytes: Int) { self.maxCount = max(1, maxCount); self.maxBytes = maxBytes }

    /// Returns false, and keeps nothing new, when one item is larger than the whole budget.
    @discardableResult
    public func append(_ item: Item) -> Bool {
        guard item.byteCount <= maxBytes else { return false }
        items.withLock { held in
            var bytes = held.reduce(item.byteCount) { $0 + $1.byteCount }
            while !held.isEmpty, held.count >= maxCount || bytes > maxBytes { bytes -= held.removeFirst().byteCount }
            held.append(item)
        }
        return true
    }

    public var latest: Item? { items.withLock { $0.last } }
    public var all: [Item] { items.withLock { $0 } }
    public var byteCount: Int { items.withLock { $0.reduce(0) { $0 + $1.byteCount } } }
    public func removeAll() { items.withLock { $0 = [] } }
    public func trim(to count: Int) { items.withLock { $0 = Array($0.suffix(count)) } }
}
