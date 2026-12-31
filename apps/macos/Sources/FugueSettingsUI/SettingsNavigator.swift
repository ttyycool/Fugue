import Combine
import Foundation

/// A place in a Settings window's history: a page (and whatever subpage the app has), or the
/// search results opened on top of one.
public protocol SettingsRouteDestination: Equatable {
    /// The search results page.
    var isSearch: Bool { get }
    /// The search results opened from this place.
    var searchDestination: Self { get }
    /// Where a Settings window starts.
    static var home: Self { get }
}

/// A Settings window's history, as Build 1853 keeps it: Back and Forward walk the pages visited,
/// opening a page drops the pages ahead, the search results are one place in the history while a
/// query is typed, and `focusTarget` names the setting the page scrolls to (`revision` changes with
/// every request, so asking for the same setting again scrolls again).
public struct SettingsHistory<Destination: SettingsRouteDestination>: Equatable {
    public var destinations: [Destination] = [.home]
    public var index = 0
    public var focusTarget: String?
    public var revision: UInt64 = 0

    public init() {}

    /// A history that starts at `start` instead of `home`.
    public init(start: Destination) { destinations = [start] }

    public var current: Destination { destinations[index] }
    public var search: Bool { current.isSearch }
    public var canGoBack: Bool { index > 0 }
    public var canGoForward: Bool { index + 1 < destinations.count }

    /// Opens the search results on top of the current place.
    mutating func beginSearch() {
        destinations = Array(destinations.prefix(index + 1))
        destinations.append(current.searchDestination)
        index += 1
        focusTarget = nil
        revision &+= 1
    }

    /// Leaves the search results for the place they were opened from.
    mutating func endSearch() {
        destinations.remove(at: index)
        if index > 0 {
            index -= 1
        } else {
            destinations.insert(.home, at: 0)
        }
        focusTarget = nil
        revision &+= 1
    }

    mutating func open(_ destination: Destination, target: String?) {
        if current != destination {
            destinations = Array(destinations.prefix(index + 1))
            destinations.append(destination)
            index += 1
        }
        focusTarget = target
        revision &+= 1
    }

    mutating func refocus(_ target: String) {
        focusTarget = target
        revision &+= 1
    }

    mutating func back() {
        guard index > 0 else { return }
        index -= 1
        focusTarget = nil
    }

    mutating func forward() {
        guard canGoForward else { return }
        index += 1
        focusTarget = nil
    }
}

/// The navigation state of a Settings window, shared by the Terminal app's Settings and the
/// server settings of Deck and the menu bar helper. Navigation is UI state only: visiting or
/// searching a page never changes a setting.
open class SettingsNavigator<Destination: SettingsRouteDestination>: ObservableObject {
    @Published public private(set) var route = SettingsHistory<Destination>()
    /// Build 1853: typing a query opens a Search page in the history and filters the
    /// sidebar; opening a result keeps the query, so Back returns to the results.
    /// Clearing the query leaves the Search page.
    @Published public var query = "" { didSet { queryChanged() } }
    @Published public private(set) var searchFocusRevision: UInt64 = 0

    public init() {}

    /// A window that opens at `start` (Back has nowhere to go from there).
    public init(start: Destination) { route = SettingsHistory(start: start) }

    private func queryChanged() {
        if searching && !route.search {
            var next = route
            next.beginSearch()
            route = next
        } else if !searching && route.search {
            var next = route
            next.endSearch()
            route = next
        }
    }

    public var searching: Bool { !query.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
    public var canGoBack: Bool { route.canGoBack }
    public var canGoForward: Bool { route.canGoForward }

    /// Asks the sidebar's search field to take the keyboard focus (⌘F).
    public func requestSearchFocus() { searchFocusRevision &+= 1 }

    /// Opens `destination`, scrolled to `target` when one is named.
    public func open(_ destination: Destination, target: String? = nil) {
        var next = route
        next.open(destination, target: target)
        route = next
    }

    /// Scrolls the current page to `target` again (after the page is rebuilt).
    public func refocus(_ target: String) {
        var next = route
        next.refocus(target)
        route = next
    }

    public func back() {
        if route.search {
            query = ""
            return
        }
        guard route.canGoBack else { return }
        var next = route
        next.back()
        route = next
    }

    public func forward() {
        guard route.canGoForward else { return }
        var next = route
        next.forward()
        route = next
    }
}
