import Foundation
import os

/// O(1) bounded FIFO ring cache that preserves hot entries instead of wiping the table on capacity.
public struct BoundedCache<Key: Hashable, Value> {
    public let capacity: Int
    private var entries: [Key: Value] = [:]
    private var order: [Key] = []
    private var head = 0

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { entries.count }

    public subscript(key: Key) -> Value? {
        entries[key]
    }

    public mutating func set(_ value: Value, for key: Key) {
        if entries[key] != nil {
            entries[key] = value
            return
        }
        if order.count < capacity {
            order.append(key)
            entries[key] = value
            return
        }
        let evicted = order[head]
        entries.removeValue(forKey: evicted)
        order[head] = key
        head = (head + 1) % capacity
        entries[key] = value
    }

    @discardableResult
    public mutating func removeValue(forKey key: Key) -> Value? {
        guard let removed = entries.removeValue(forKey: key) else { return nil }
        if head != 0 {
            order = Array(order[head...]) + Array(order[..<head])
            head = 0
        }
        if let index = order.firstIndex(of: key) {
            order.remove(at: index)
        }
        return removed
    }

    public mutating func removeAll(keepingCapacity: Bool = false) {
        entries.removeAll(keepingCapacity: keepingCapacity)
        order.removeAll(keepingCapacity: keepingCapacity)
        head = 0
    }
}

extension BoundedCache: Sendable where Key: Sendable, Value: Sendable {}

/// O(1) bounded LRU cache backed by an array-indexed doubly-linked list (no per-hit allocations).
public struct LRUCache<Key: Hashable, Value> {
    public let capacity: Int
    fileprivate struct Node {
        var key: Key?
        var value: Value?
        var prev: Int
        var next: Int
    }
    private var nodes: [Node] = []
    private var freeIndices: [Int] = []
    private var indexByKey: [Key: Int] = [:]
    private var head = -1
    private var tail = -1

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
    }

    public var count: Int { indexByKey.count }

    public subscript(key: Key) -> Value? {
        indexByKey[key].flatMap { nodes[$0].value }
    }

    public mutating func value(for key: Key) -> Value? {
        guard let index = indexByKey[key] else { return nil }
        moveToFront(index)
        return nodes[index].value
    }

    public mutating func set(_ value: Value, for key: Key) {
        if let index = indexByKey[key] {
            nodes[index].value = value
            moveToFront(index)
            return
        }
        if let freeIndex = freeIndices.popLast() {
            nodes[freeIndex] = Node(key: key, value: value, prev: -1, next: head)
            if head != -1 { nodes[head].prev = freeIndex } else { tail = freeIndex }
            head = freeIndex
            indexByKey[key] = freeIndex
            return
        }
        if nodes.count < capacity {
            let index = nodes.count
            nodes.append(Node(key: key, value: value, prev: -1, next: head))
            if head != -1 { nodes[head].prev = index } else { tail = index }
            head = index
            indexByKey[key] = index
            return
        }
        let index = tail
        if let evicted = nodes[index].key {
            indexByKey.removeValue(forKey: evicted)
        }
        nodes[index].key = key
        nodes[index].value = value
        indexByKey[key] = index
        moveToFront(index)
    }

    @discardableResult
    public mutating func removeValue(forKey key: Key) -> Value? {
        guard let index = indexByKey.removeValue(forKey: key) else { return nil }
        let removed = nodes[index].value
        unlink(index)
        nodes[index].key = nil
        nodes[index].value = nil
        freeIndices.append(index)
        return removed
    }

    public mutating func removeAll(keepingCapacity: Bool = false) {
        indexByKey.removeAll(keepingCapacity: keepingCapacity)
        nodes.removeAll(keepingCapacity: keepingCapacity)
        freeIndices.removeAll(keepingCapacity: keepingCapacity)
        head = -1
        tail = -1
    }

    private mutating func unlink(_ index: Int) {
        let prev = nodes[index].prev
        let next = nodes[index].next
        if prev != -1 { nodes[prev].next = next } else { head = next }
        if next != -1 { nodes[next].prev = prev } else { tail = prev }
        nodes[index].prev = -1
        nodes[index].next = -1
    }

    private mutating func moveToFront(_ index: Int) {
        guard index != head else { return }
        let prev = nodes[index].prev
        let next = nodes[index].next
        if prev != -1 { nodes[prev].next = next }
        if next != -1 { nodes[next].prev = prev }
        if tail == index { tail = prev }
        nodes[index].prev = -1
        nodes[index].next = head
        if head != -1 { nodes[head].prev = index }
        head = index
        if tail == -1 { tail = index }
    }
}

extension LRUCache.Node: Sendable where Key: Sendable, Value: Sendable {}
extension LRUCache: Sendable where Key: Sendable, Value: Sendable {}

/// Thread-safe O(1) bounded LRU cache backed by `OSAllocatedUnfairLock`.
public final class LockedLRUCache<Key: Hashable, Value>: @unchecked Sendable {
    private let storage: OSAllocatedUnfairLock<LRUCache<Key, Value>>
    public let capacity: Int

    public init(capacity: Int) {
        self.capacity = max(1, capacity)
        self.storage = OSAllocatedUnfairLock(uncheckedState: LRUCache<Key, Value>(capacity: capacity))
    }

    public var count: Int {
        storage.withLockUnchecked { $0.count }
    }

    public subscript(key: Key) -> Value? {
        storage.withLockUnchecked { $0[key] }
    }

    public func value(for key: Key) -> Value? {
        storage.withLockUnchecked { $0.value(for: key) }
    }

    public func set(_ value: Value, for key: Key) {
        storage.withLockUnchecked { $0.set(value, for: key) }
    }

    /// Returns the cached value for `key` (promoting it to MRU) or computes, inserts, and returns a new value.
    /// Note: `compute` runs outside the lock so callers performing I/O never stall concurrent readers.
    public func getOrInsert(_ key: Key, compute: () throws -> Value) rethrows -> Value {
        if let existing = value(for: key) {
            return existing
        }
        let created = try compute()
        set(created, for: key)
        return created
    }

    @discardableResult
    public func removeValue(forKey key: Key) -> Value? {
        storage.withLockUnchecked { $0.removeValue(forKey: key) }
    }

    public func removeAll(keepingCapacity: Bool = false) {
        storage.withLockUnchecked { $0.removeAll(keepingCapacity: keepingCapacity) }
    }
}

/// Thread-safe bounded LRU cache with per-entry TTL expiration and epoch invalidation.
public final class LockedTTLCache<Key: Hashable, Value>: @unchecked Sendable {
    private struct Entry {
        var value: Value
        var expiresAt: TimeInterval
        var epoch: UInt64
    }

    private struct State {
        var cache: LRUCache<Key, Entry>
        var epoch: UInt64 = 0
        var trackedKeys: Set<Key> = []
    }

    public let capacity: Int
    public let defaultTTL: TimeInterval
    private let now: () -> TimeInterval
    private let storage: OSAllocatedUnfairLock<State>

    public init(
        capacity: Int,
        defaultTTL: TimeInterval,
        now: @escaping () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) {
        self.capacity = max(1, capacity)
        self.defaultTTL = max(0, defaultTTL)
        self.now = now
        self.storage = OSAllocatedUnfairLock(uncheckedState: State(cache: LRUCache<Key, Entry>(capacity: capacity)))
    }

    public var count: Int {
        storage.withLockUnchecked { $0.cache.count }
    }

    public func value(for key: Key) -> Value? {
        let current = now()
        return storage.withLockUnchecked { state in
            guard let entry = state.cache.value(for: key) else { return nil }
            if entry.epoch != state.epoch || current >= entry.expiresAt {
                state.cache.removeValue(forKey: key)
                state.trackedKeys.remove(key)
                return nil
            }
            return entry.value
        }
    }

    public func set(_ value: Value, for key: Key, ttl: TimeInterval? = nil) {
        let expiresAt = now() + max(0, ttl ?? defaultTTL)
        storage.withLockUnchecked { state in
            state.cache.set(Entry(value: value, expiresAt: expiresAt, epoch: state.epoch), for: key)
            state.trackedKeys.insert(key)
            if state.trackedKeys.count > state.cache.count * 2 {
                state.trackedKeys = state.trackedKeys.filter { state.cache[$0] != nil }
            }
        }
    }

    /// Returns a live (non-expired) cached value for `key` or computes, caches, and returns a new value.
    /// `compute` runs outside the lock to avoid blocking concurrent cache readers. If `invalidateAll()`
    /// runs while `compute` is in flight, the stale pre-invalidation value is returned to the caller
    /// without being inserted under the newer epoch.
    public func getOrInsert(_ key: Key, ttl: TimeInterval? = nil, compute: () throws -> Value) rethrows -> Value {
        let current = now()
        let lookup: (value: Value?, epoch: UInt64) = storage.withLockUnchecked { state in
            if let entry = state.cache.value(for: key) {
                if entry.epoch != state.epoch || current >= entry.expiresAt {
                    state.cache.removeValue(forKey: key)
                    state.trackedKeys.remove(key)
                    return (nil, state.epoch)
                }
                return (entry.value, state.epoch)
            }
            return (nil, state.epoch)
        }
        if let existing = lookup.value {
            return existing
        }
        let created = try compute()
        let expiresAt = now() + max(0, ttl ?? defaultTTL)
        storage.withLockUnchecked { state in
            guard state.epoch == lookup.epoch else { return }
            state.cache.set(Entry(value: created, expiresAt: expiresAt, epoch: state.epoch), for: key)
            state.trackedKeys.insert(key)
            if state.trackedKeys.count > state.cache.count * 2 {
                state.trackedKeys = state.trackedKeys.filter { state.cache[$0] != nil }
            }
        }
        return created
    }

    /// Removes all entries whose TTL has elapsed or whose epoch is stale. Returns the number removed.
    @discardableResult
    public func pruneExpired() -> Int {
        let current = now()
        return storage.withLockUnchecked { state in
            var removed = 0
            var surviving = Set<Key>()
            surviving.reserveCapacity(state.cache.count)
            for key in state.trackedKeys {
                guard let entry = state.cache[key] else { continue }
                if entry.epoch != state.epoch || current >= entry.expiresAt {
                    state.cache.removeValue(forKey: key)
                    removed += 1
                } else {
                    surviving.insert(key)
                }
            }
            state.trackedKeys = surviving
            return removed
        }
    }

    @discardableResult
    public func removeValue(forKey key: Key) -> Value? {
        storage.withLockUnchecked { state in
            state.trackedKeys.remove(key)
            return state.cache.removeValue(forKey: key)?.value
        }
    }

    public func invalidateAll(keepingCapacity: Bool = true) {
        storage.withLockUnchecked { state in
            state.epoch &+= 1
            state.trackedKeys.removeAll(keepingCapacity: keepingCapacity)
            state.cache.removeAll(keepingCapacity: keepingCapacity)
        }
    }

    public func removeAll(keepingCapacity: Bool = false) {
        storage.withLockUnchecked { state in
            state.trackedKeys.removeAll(keepingCapacity: keepingCapacity)
            state.cache.removeAll(keepingCapacity: keepingCapacity)
        }
    }
}
