import Darwin
import Foundation

/// Counts every malloc in the process (all threads) while `measure` runs, through libmalloc's
/// `malloc_logger` hook (what MallocStackLogging uses). For cost tests: allocations and bytes
/// allocated per operation, not what stays live.
///
/// The hook runs inside malloc: it must not allocate or touch Swift globals that need exclusivity
/// checks, so the counters live behind a pointer made once beforehand.
enum DeckAllocationCounter {
    typealias Logger = @convention(c) (UInt32, UInt, UInt, UInt, UInt, UInt32) -> Void

    private enum Slots {
        static let counters: UnsafeMutablePointer<Int> = {
            let p = UnsafeMutablePointer<Int>.allocate(capacity: 2)
            p.initialize(repeating: 0, count: 2)
            return p
        }()
    }

    private static let hook: Logger = { type, _, size, newSize, _, _ in
        // MALLOC_LOG_TYPE_ALLOCATE = 2; with DEALLOCATE (4) too it is a realloc, its size in arg3.
        guard type & 2 != 0 else { return }
        let p = Slots.counters
        p[0] &+= 1
        p[1] &+= Int(bitPattern: (type & 4 != 0) ? newSize : size)
    }

    private static let slot: UnsafeMutablePointer<Logger?>? = {
        guard let sym = dlsym(UnsafeMutableRawPointer(bitPattern: -2), "malloc_logger") else { return nil }
        return sym.assumingMemoryBound(to: Optional<Logger>.self)
    }()

    struct Count { var allocations: Int; var bytes: Int }

    static var isAvailable: Bool { slot != nil }

    /// Allocations made (by every thread) while `body` ran.
    static func measure<T>(_ body: () throws -> T) rethrows -> (T, Count) {
        let counters = Slots.counters
        guard let slot, slot.pointee == nil else { return (try body(), Count(allocations: -1, bytes: -1)) }
        counters[0] = 0
        counters[1] = 0
        slot.pointee = hook
        defer { slot.pointee = nil }
        let value = try body()
        slot.pointee = nil
        return (value, Count(allocations: counters[0], bytes: counters[1]))
    }

    /// Starts counting; `stop()` returns the count. For async bodies.
    static func start() {
        let counters = Slots.counters
        counters[0] = 0
        counters[1] = 0
        if let slot, slot.pointee == nil { slot.pointee = hook }
    }

    static func stop() -> Count {
        if let slot { slot.pointee = nil }
        return Count(allocations: Slots.counters[0], bytes: Slots.counters[1])
    }
}
