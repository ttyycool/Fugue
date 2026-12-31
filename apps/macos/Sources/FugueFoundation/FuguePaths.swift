import Darwin
import Foundation
import os

/// Pure-Foundation home-directory and symlink-aware path abbreviation helpers shared across targets.
public enum FuguePaths: Sendable {
    private struct HomeAliasCacheState: Sendable {
        var cache = BoundedCache<String, [(prefix: String, slashPrefix: String)]>(capacity: 32)
        var resolutionCountForTesting = 0
    }

    private static let homeAliasState = OSAllocatedUnfairLock(initialState: HomeAliasCacheState())

    public static var homeAliasResolutionCountForTesting: Int {
        homeAliasState.withLock { $0.resolutionCountForTesting }
    }

    public static func resetHomeAliasCacheForTesting() {
        homeAliasState.withLock { state in
            state.cache.removeAll()
            state.resolutionCountForTesting = 0
        }
    }

    public static func effectiveHomeDirectoryURL(
        environment: [String: String] = ProcessInfo.processInfo.environment,
        fallback: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> URL {
        if let raw = environment["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines),
           raw.hasPrefix("/"), !raw.contains("\0") {
            let trimmed = raw.count > 1 && raw.hasSuffix("/") ? String(raw.dropLast()) : raw
            return URL(fileURLWithPath: trimmed, isDirectory: true)
        }
        return fallback
    }

    private static func resolvedHomeAliases(for home: String) -> [(prefix: String, slashPrefix: String)] {
        if let cached = homeAliasState.withLock({ $0.cache[home] }) {
            return cached
        }

        var aliases: [(prefix: String, slashPrefix: String)] = []
        let nsResolved = URL(fileURLWithPath: home, isDirectory: true).resolvingSymlinksInPath().path
        if nsResolved != home && !nsResolved.isEmpty && nsResolved != "/" {
            aliases.append((nsResolved, nsResolved + "/"))
        }
        if let cPtr = Darwin.realpath(home, nil) {
            defer { free(cPtr) }
            let real = String(cString: cPtr)
            if real != home && real != nsResolved && !real.isEmpty && real != "/" {
                aliases.append((real, real + "/"))
            }
        }

        let resolvedAliases = aliases
        homeAliasState.withLock { state in
            state.resolutionCountForTesting += 1
            state.cache.set(resolvedAliases, for: home)
        }
        return resolvedAliases
    }

    public static func abbreviatedPath(_ path: String, home: String) -> String {
        if !home.isEmpty && home != "/" {
            if path == home { return "~" }
            if path.hasPrefix(home),
               let slashIndex = path.index(path.startIndex, offsetBy: home.count, limitedBy: path.endIndex),
               slashIndex < path.endIndex,
               path[slashIndex] == "/" {
                return "~" + path[slashIndex...]
            }
        }
        if home.hasPrefix("/") {
            for alias in resolvedHomeAliases(for: home) {
                if path == alias.prefix { return "~" }
                if path.hasPrefix(alias.slashPrefix) { return "~" + path.dropFirst(alias.prefix.count) }
            }
        }
        return path
    }
}
