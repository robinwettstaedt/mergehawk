import AppKit

/// Where the user left each menu tab's list, in memory only. The menu content is built again on every open and a
/// tab's list on every tab switch, so the position has to live outside them. It is read when a list leaves the
/// screen, not on every scroll.
@MainActor
final class MenuListScrollPositions {
    private struct OnScreenList {
        weak var view: PullRequestListScrollerStyleView?
    }

    /// Offsets from the top of the list at menu scale 1.
    private var offsets: [DashboardController.MenuTab: CGFloat] = [:]
    private var onScreenLists: [DashboardController.MenuTab: OnScreenList] = [:]
    /// A closed menu keeps its content until the next rebuild, and SwiftUI can still create lists in it. Those
    /// were never shown, so they must not count as on screen.
    private var isMenuClosed = false

    /// Puts a list that appears at its tab's position. The clip view limits the offset to the content.
    func show(_ view: PullRequestListScrollerStyleView) {
        guard !isMenuClosed, let scrollView = view.enclosingScrollView else { return }
        onScreenLists[view.tab] = OnScreenList(view: view)
        let clipView = scrollView.contentView
        var target = clipView.bounds
        target.origin.y = offsets[view.tab, default: 0] * view.menuScale
        clipView.setBoundsOrigin(clipView.constrainBoundsRect(target).origin)
        scrollView.reflectScrolledClipView(clipView)
    }

    /// Remembers where a list was when it leaves the screen. Content that was replaced or never shown is not its
    /// tab's on-screen list and changes nothing.
    func leave(_ view: PullRequestListScrollerStyleView) {
        guard onScreenLists[view.tab]?.view === view else { return }
        onScreenLists[view.tab] = nil
        guard let scrollView = view.enclosingScrollView else { return }
        offsets[view.tab] = scrollView.contentView.bounds.minY / view.menuScale
    }

    /// A tab that shows its empty state counts as being at the top. In a closed menu the user did not see it.
    func emptyStateAppeared(in tab: DashboardController.MenuTab) {
        guard !isMenuClosed else { return }
        reset(tab)
    }

    /// New in-app notifications must not be hidden above the visible rows the next time the list appears. A list on
    /// screen stays where it is.
    func notificationsArrived() {
        guard onScreenLists[.notifications]?.view == nil else { return }
        reset(.notifications)
    }

    /// Puts a tab at the top the next time its list appears. The list on screen is forgotten, because it can leave
    /// after this: an empty state appears before the list it replaces leaves, and a macOS local notification click
    /// resets the tab before the menu content is replaced.
    func reset(_ tab: DashboardController.MenuTab) {
        offsets[tab] = 0
        onScreenLists[tab] = nil
    }

    func menuDidClose() {
        for list in onScreenLists.values {
            list.view.map(leave)
        }
        isMenuClosed = true
    }

    /// Called once the previous content has left the menu.
    func menuWasRebuilt() {
        isMenuClosed = false
    }
}
