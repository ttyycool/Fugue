import Foundation
import os

/// Actor-backed sidecar exit-cache store with an in-memory write-through snapshot.
/// Eliminates `@MainActor` blocking on `.utility` QoS disk queues during normal sync/exit/recovery,
/// while preserving crash-safe synchronous flush/cleanup at explicit shutdown/unbind boundaries.
actor FeishuExitCacheStore {
    nonisolated static let maxExitCacheBytes = 16 * 1024

    nonisolated let directory: URL
    nonisolated let usesTempIsolation: Bool

    private struct MemoryState: Sendable {
        var pendingWrites: [UUID: (text: String, generation: UInt64)] = [:]
        var lastWritten: [UUID: String] = [:]
        var paneGenerations: [UUID: UInt64] = [:]
        var clearEpoch: UInt64 = 0
        var flushInterval: TimeInterval = 5.0
        var flushScheduled = false
    }

    nonisolated private let stateLock = OSAllocatedUnfairLock(initialState: MemoryState())
    nonisolated private let ioLock = OSAllocatedUnfairLock()
    private var scheduledFlushTask: Task<Void, Never>?

    init(directory: URL, usesTempIsolation: Bool, flushInterval: TimeInterval = 5.0) {
        self.directory = directory
        self.usesTempIsolation = usesTempIsolation
        self.stateLock.withLock { $0.flushInterval = flushInterval }
    }

    nonisolated var flushInterval: TimeInterval {
        get { stateLock.withLock { $0.flushInterval } }
        set { stateLock.withLock { $0.flushInterval = newValue } }
    }

    nonisolated func fileURL(for paneID: UUID) -> URL {
        directory.appendingPathComponent("\(paneID.uuidString.lowercased()).txt", isDirectory: false)
    }

    nonisolated static func cappedText(_ text: String, maxBytes: Int = maxExitCacheBytes) -> String {
        guard text.utf8.count > maxBytes else { return text }
        var byteCount = 0
        var endIndex = text.startIndex
        for idx in text.indices {
            let next = text.index(after: idx)
            let charBytes = text[idx..<next].utf8.count
            if byteCount + charBytes > maxBytes {
                break
            }
            byteCount += charBytes
            endIndex = next
        }
        return String(text[..<endIndex])
    }

    /// Preloads existing sidecar files from disk into the in-memory write-through snapshot off-main
    /// so subsequent lookups/unbinds avoid disk reads. Guards against concurrent deletion/clear via
    /// per-pane generation and global `clearEpoch` snapshots.
    func preload(paneIDs: [UUID]) {
        guard !paneIDs.isEmpty else { return }
        for paneID in paneIDs {
            let snapshot: (alreadyLoaded: Bool, generation: UInt64, clearEpoch: UInt64) = stateLock.withLock { state in
                let loaded = state.pendingWrites[paneID] != nil || state.lastWritten[paneID] != nil
                return (loaded, state.paneGenerations[paneID] ?? 0, state.clearEpoch)
            }
            guard !snapshot.alreadyLoaded else { continue }
            if let diskText = readFileFromDisk(for: paneID) {
                stateLock.withLock { state in
                    guard state.clearEpoch == snapshot.clearEpoch,
                          (state.paneGenerations[paneID] ?? 0) == snapshot.generation,
                          state.pendingWrites[paneID] == nil,
                          state.lastWritten[paneID] == nil else {
                        return
                    }
                    state.lastWritten[paneID] = diskText
                }
            }
        }
    }

    /// Updates the write-through snapshot synchronously and schedules a debounced actor flush.
    nonisolated func record(_ text: String, for paneID: UUID) {
        let capped = Self.cappedText(text)
        let shouldSchedule: Bool = stateLock.withLock { state in
            if let pending = state.pendingWrites[paneID] {
                if pending.text == capped { return false }
            } else if let lastWritten = state.lastWritten[paneID], lastWritten == capped {
                return false
            }
            let nextGen = (state.paneGenerations[paneID] ?? 0) &+ 1
            state.paneGenerations[paneID] = nextGen
            state.pendingWrites[paneID] = (capped, nextGen)
            if state.flushScheduled {
                return false
            }
            state.flushScheduled = true
            return true
        }
        if shouldSchedule {
            Task(priority: .utility) {
                await self.scheduleDebouncedFlush()
            }
        }
    }

    private func scheduleDebouncedFlush() {
        scheduledFlushTask?.cancel()
        let delay = max(0.05, flushInterval)
        scheduledFlushTask = Task(priority: .utility) { [weak self] in
            try? await Task.sleep(nanoseconds: UInt64(delay * 1_000_000_000))
            guard !Task.isCancelled, let self else { return }
            await self.flush()
        }
    }

    /// Flushes all pending sidecar writes to disk on the actor (off `@MainActor`).
    func flush() {
        scheduledFlushTask?.cancel()
        scheduledFlushTask = nil
        drainAndWritePendingBatch()
    }

    /// Async read from memory snapshot, falling back to disk inside the actor.
    func read(for paneID: UUID) -> String? {
        if let memory = readMemorySnapshot(for: paneID) {
            return memory.isEmpty ? nil : memory
        }
        return readFileFromDisk(for: paneID)
    }

    /// Async take-and-delete for `finalizeExitedTopic`: reads from memory or disk inside the actor,
    /// then deletes the sidecar file and advances the pane's generation so in-flight flushes cannot resurrect it.
    func takeAndDelete(for paneID: UUID, needRead: Bool) -> String? {
        takeAndDeleteInternal(for: paneID, needRead: needRead)
    }

    /// Async clear-all for cleanup/tests.
    func clearAll() {
        scheduledFlushTask?.cancel()
        scheduledFlushTask = nil
        clearAllInternal()
    }

    // MARK: - Synchronous Lifecycle Boundaries (Priority-Inheriting Lock, No `.utility` Queue `.sync`)

    nonisolated func flushForShutdown() {
        drainAndWritePendingBatch()
    }

    nonisolated func takeAndDeleteImmediately(for paneID: UUID, needRead: Bool) -> String? {
        takeAndDeleteInternal(for: paneID, needRead: needRead)
    }

    nonisolated func clearAllImmediately() {
        clearAllInternal()
    }

    // MARK: - Internal Implementation

    nonisolated private func readMemorySnapshot(for paneID: UUID) -> String? {
        stateLock.withLock { state in
            if let pending = state.pendingWrites[paneID] {
                return pending.text
            }
            return state.lastWritten[paneID]
        }
    }

    nonisolated private func readFileFromDisk(for paneID: UUID) -> String? {
        let url = fileURL(for: paneID)
        return ioLock.withLock {
            guard let data = try? Data(contentsOf: url),
                  let decoded = String(data: data, encoding: .utf8),
                  !decoded.isEmpty else {
                return nil
            }
            return decoded
        }
    }

    nonisolated private func drainAndWritePendingBatch() {
        let batch: [UUID: (text: String, generation: UInt64)] = stateLock.withLock { state in
            state.flushScheduled = false
            let drained = state.pendingWrites
            state.pendingWrites.removeAll(keepingCapacity: true)
            for (paneID, entry) in drained {
                state.lastWritten[paneID] = entry.text
            }
            return drained
        }
        guard !batch.isEmpty else { return }

        ioLock.withLock {
            let fm = FileManager.default
            var createdDir = false
            for (paneID, entry) in batch {
                let isStillCurrent = stateLock.withLock { state in
                    state.paneGenerations[paneID] == entry.generation
                }
                guard isStillCurrent else { continue }
                let targetURL = fileURL(for: paneID)
                if entry.text.isEmpty {
                    do {
                        if fm.fileExists(atPath: targetURL.path) {
                            try fm.removeItem(at: targetURL)
                        }
                    } catch {
                        FeishuBridgeLogger.exitCache.error("Failed to remove cleared exit cache file: \(error.localizedDescription, privacy: .public)")
                    }
                    continue
                }
                if !createdDir {
                    if !fm.fileExists(atPath: directory.path) {
                        do {
                            try fm.createDirectory(
                                at: directory,
                                withIntermediateDirectories: true,
                                attributes: [.posixPermissions: 0o700]
                            )
                        } catch {
                            FeishuBridgeLogger.exitCache.error("Failed to create exit cache directory: \(error.localizedDescription, privacy: .public)")
                        }
                    }
                    createdDir = true
                }
                do {
                    try Data(entry.text.utf8).write(to: targetURL, options: [.atomic])
                } catch {
                    FeishuBridgeLogger.exitCache.error("Failed to write exit cache file: \(error.localizedDescription, privacy: .public)")
                }
            }
        }
    }

    nonisolated private func takeAndDeleteInternal(for paneID: UUID, needRead: Bool) -> String? {
        let removed: (pending: String?, lastWritten: String?) = stateLock.withLock { state in
            let p = state.pendingWrites.removeValue(forKey: paneID)?.text
            let lw = state.lastWritten.removeValue(forKey: paneID)
            state.paneGenerations[paneID] = (state.paneGenerations[paneID] ?? 0) &+ 1
            if state.pendingWrites.isEmpty {
                state.flushScheduled = false
            }
            return (p, lw)
        }

        let targetURL = fileURL(for: paneID)
        let diskText: String? = ioLock.withLock {
            var readValue: String?
            if needRead && removed.pending == nil && removed.lastWritten == nil {
                if let data = try? Data(contentsOf: targetURL),
                   let decoded = String(data: data, encoding: .utf8),
                   !decoded.isEmpty {
                    readValue = decoded
                }
            }
            if FileManager.default.fileExists(atPath: targetURL.path) {
                do {
                    try FileManager.default.removeItem(at: targetURL)
                } catch {
                    FeishuBridgeLogger.exitCache.error("Failed to delete exit cache file: \(error.localizedDescription, privacy: .public)")
                }
            }
            return readValue
        }

        if let pending = removed.pending {
            return pending.isEmpty ? nil : pending
        }
        if let lastWritten = removed.lastWritten {
            return lastWritten.isEmpty ? nil : lastWritten
        }
        return diskText
    }

    nonisolated private func clearAllInternal() {
        stateLock.withLock { state in
            state.clearEpoch &+= 1
            let allKeys = Set(state.pendingWrites.keys).union(state.lastWritten.keys).union(state.paneGenerations.keys)
            for key in allKeys {
                state.paneGenerations[key] = (state.paneGenerations[key] ?? 0) &+ 1
            }
            state.pendingWrites.removeAll()
            state.lastWritten.removeAll()
            state.flushScheduled = false
        }
        ioLock.withLock {
            let fm = FileManager.default
            if usesTempIsolation {
                if fm.fileExists(atPath: directory.path) {
                    do {
                        try fm.removeItem(at: directory)
                    } catch {
                        FeishuBridgeLogger.exitCache.error("Failed to delete isolated exit cache dir: \(error.localizedDescription, privacy: .public)")
                    }
                }
            } else if let entries = try? fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                for entry in entries where entry.pathExtension == "txt" {
                    try? fm.removeItem(at: entry)
                }
            }
        }
    }
}
