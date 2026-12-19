@testable import mergehawk
@testable import mergehawkcore
import AppKit
import XCTest

/// Each menu tab shows its list where the user left it after the menu closes and reopens, or after a tab switch.
@MainActor
final class MenuListScrollPositionTests: XCTestCase {
    private typealias MenuTab = DashboardController.MenuTab

    // MARK: - Reopening

    func testEachTabReopensAtItsOffsetFromTheFirstLayout() throws {
        let menu = try ScrollMenu(self)
        for (tab, offset) in [(MenuTab.myPRs, 400), (.reviewRequests, 250), (.notifications, 300)] as [(MenuTab, CGFloat)] {
            menu.controller.selectedTab = tab
            menu.open()
            try menu.scroll(to: offset)

            menu.close()
            menu.open()

            XCTAssertEqual(try menu.offset(), offset, accuracy: 0.5, "\(tab) directly after the first layout")
            menu.settle()
            XCTAssertEqual(try menu.offset(), offset, accuracy: 0.5, "\(tab) after the run loop ran")
            menu.close()
        }
    }

    func testNotificationsReopensSeveralPanelsDownWithTheRowsThereLaidOut() throws {
        let menu = try ScrollMenu(self)
        menu.controller.selectedTab = .notifications
        menu.open()
        let offset = (try menu.panelHeight() * 3.5).rounded()
        try menu.scroll(to: offset)
        let rows = try menu.visibleNotificationTitles()
        XCTAssertGreaterThan(rows.count, 3)
        XCTAssertFalse(rows.contains(ScrollMenu.notificationTitle(0)))

        menu.close()
        menu.open()

        XCTAssertEqual(try menu.offset(), offset, accuracy: 0.5)
        XCTAssertEqual(try menu.visibleNotificationTitles(), rows)
        menu.settle()
        XCTAssertEqual(try menu.offset(), offset, accuracy: 0.5)
        XCTAssertEqual(try menu.visibleNotificationTitles(), rows)
    }

    func testAListScrolledToItsEndReopensAtItsEnd() throws {
        let menu = try ScrollMenu(self)
        for tab in MenuTab.allCases {
            menu.controller.selectedTab = tab
            menu.open()
            // The lazy list's height is an estimate until its last rows are laid out.
            try menu.scroll(to: menu.maxOffset())
            try menu.scroll(to: menu.maxOffset())
            let end = try menu.offset()

            menu.close()
            menu.open()

            XCTAssertEqual(try menu.offset(), end, accuracy: 0.5, "\(tab)")
            menu.settle()
            XCTAssertEqual(try menu.offset(), end, accuracy: 0.5, "\(tab)")
            menu.close()
        }
    }

    func testReopeningTwiceWithoutScrollingKeepsTheOffset() throws {
        let menu = try ScrollMenu(self)
        for tab in MenuTab.allCases {
            menu.controller.selectedTab = tab
            menu.open()
            try menu.scroll(to: 300)
            for reopen in 1...2 {
                menu.close()
                menu.open()
                XCTAssertEqual(try menu.offset(), 300, accuracy: 0.5, "\(tab) reopen \(reopen)")
            }
            menu.close()
        }
    }

    func testEachTabShowsItsOwnOffsetAfterSwitchingTabsAndAfterAReopen() throws {
        let menu = try ScrollMenu(self)
        menu.controller.selectedTab = .notifications
        menu.open()
        let offsets: [(tab: MenuTab, offset: CGFloat)] = [
            (.notifications, (try menu.panelHeight() * 3.5).rounded()), (.myPRs, 420), (.reviewRequests, 180)
        ]
        for (tab, offset) in offsets {
            menu.switchTab(to: tab)
            try menu.scroll(to: offset)
        }

        for (tab, offset) in offsets {
            menu.switchTab(to: tab)
            XCTAssertEqual(try menu.offset(), offset, accuracy: 0.5, "\(tab) directly after the first layout")
            menu.settle()
            XCTAssertEqual(try menu.offset(), offset, accuracy: 0.5, "\(tab) after the run loop ran")
        }

        for (tab, offset) in offsets {
            menu.close()
            menu.controller.selectedTab = tab
            menu.open()
            XCTAssertEqual(try menu.offset(), offset, accuracy: 0.5, "\(tab) after a reopen")
        }
    }

    // MARK: - Lists that change

    func testAListShortenedWhileTheMenuIsClosedOpensAtItsEndAndKeepsThatPosition() throws {
        let menu = try ScrollMenu(self)
        for tab in [MenuTab.myPRs, .notifications] {
            menu.controller.selectedTab = tab
            menu.open()
            let oldEnd = try menu.maxOffset()
            try menu.scroll(to: oldEnd)
            menu.close()
            menu.shorten(tab)

            menu.open()
            XCTAssertEqual(try menu.offset(), try menu.maxOffset(), accuracy: 0.5, "\(tab)")
            menu.settle()
            let end = try menu.offset()
            XCTAssertEqual(end, try menu.maxOffset(), accuracy: 0.5, "\(tab)")
            XCTAssertGreaterThan(end, 100, "\(tab)")
            XCTAssertLessThan(end, oldEnd - 100, "\(tab)")

            menu.close()
            menu.lengthen(tab)
            menu.open()
            XCTAssertEqual(try menu.offset(), end, accuracy: 0.5, "\(tab)")
            menu.close()
        }
    }

    func testAListThatNowFitsOpensAtTheTop() throws {
        let menu = try ScrollMenu(self)
        menu.controller.selectedTab = .myPRs
        menu.open()
        try menu.scroll(to: 300)
        menu.close()
        menu.controller.selectedPullRequestFilters = [.changesRequested]

        menu.open()

        XCTAssertEqual(try menu.maxOffset(), 0)
        XCTAssertEqual(try menu.offset(), 0)
    }

    func testMarkingAVisibleNotificationReadOrUnreadKeepsTheListInPlace() throws {
        let menu = try ScrollMenu(self)
        menu.controller.selectedTab = .notifications
        menu.open()
        try menu.scroll(to: 900)
        let visible = try XCTUnwrap(try menu.visibleNotificationTitles().dropFirst().first)

        for isRead in [true, false] {
            let row = try XCTUnwrap(menu.controller.visiblePullRequestNotifications.first { $0.prTitle == visible })
            menu.controller.togglePullRequestNotificationRead(row)
            menu.settle()
            XCTAssertEqual(menu.controller.visiblePullRequestNotifications.first { $0.prTitle == visible }?.read, isRead)
            XCTAssertEqual(try menu.offset(), 900, accuracy: 0.5)
        }
    }

    // MARK: - Empty tabs

    func testAFilterThatMatchesNothingLeavesThePRTabsAtTheTop() throws {
        let menu = try ScrollMenu(self, requestedDrafts: false)
        let cases: [(tab: MenuTab, pinned: Set<String>)] = [(.myPRs, []), (.myPRs, ["MINE_3"]), (.reviewRequests, [])]
        for (tab, pinned) in cases {
            menu.controller.pinnedPullRequestIds = pinned
            menu.controller.selectedTab = tab
            menu.open()
            try menu.scroll(to: 400)

            menu.filterToNothing(tab)
            menu.settle()
            XCTAssertEqual(menu.showsList, tab == .reviewRequests || !pinned.isEmpty, "headings stay, \(tab) \(pinned)")
            menu.lengthen(tab)
            menu.settle()

            XCTAssertGreaterThan(try menu.maxOffset(), 400)
            XCTAssertEqual(try menu.offset(), 0, "\(tab) \(pinned)")
            menu.close()
            menu.open()
            XCTAssertEqual(try menu.offset(), 0, "\(tab) \(pinned) after a reopen")
            menu.close()
        }
    }

    func testNotificationsStartsAtTheTopAfterItWasEmpty() throws {
        let menu = try ScrollMenu(self)
        menu.controller.selectedTab = .notifications
        menu.open()
        try menu.scroll(to: 400)

        menu.ignoreAllAuthors()
        menu.settle()
        XCTAssertFalse(menu.showsList)
        menu.stopIgnoringAuthors()
        menu.settle()

        XCTAssertEqual(try menu.offset(), 0)
    }

    func testAFilterThatLeavesAShorterListKeepsWhereThatListEnded() throws {
        let menu = try ScrollMenu(self)
        for tab in [MenuTab.myPRs, .reviewRequests] {
            menu.controller.selectedTab = tab
            menu.open()
            let oldEnd = try menu.maxOffset()
            try menu.scroll(to: oldEnd)

            menu.shorten(tab)
            menu.settle()
            let end = try menu.maxOffset()
            XCTAssertGreaterThan(end, 100, "\(tab)")
            XCTAssertLessThan(end, oldEnd - 100, "\(tab)")
            XCTAssertEqual(try menu.offset(), end, accuracy: 0.5, "\(tab)")
            menu.lengthen(tab)
            menu.settle()

            XCTAssertEqual(try menu.offset(), end, accuracy: 0.5, "\(tab)")
            menu.close()
        }
    }

    func testATabBecomingEmptyKeepsTheOtherTabsPositions() throws {
        let menu = try ScrollMenu(self)
        menu.controller.selectedTab = .reviewRequests
        menu.open()
        try menu.scroll(to: 250)
        menu.switchTab(to: .notifications)
        try menu.scroll(to: 900)
        menu.switchTab(to: .myPRs)
        try menu.scroll(to: 400)

        menu.filterToNothing(.myPRs)
        menu.settle()
        XCTAssertFalse(menu.showsList)

        menu.switchTab(to: .reviewRequests)
        XCTAssertEqual(try menu.offset(), 250, accuracy: 0.5)
        menu.switchTab(to: .notifications)
        XCTAssertEqual(try menu.offset(), 900, accuracy: 0.5)
    }

    func testATabEmptyOnlyWhileTheMenuIsClosedReopensAtItsOffset() throws {
        let menu = try ScrollMenu(self)
        menu.controller.selectedTab = .myPRs
        menu.open()
        try menu.scroll(to: 400)
        menu.statusBar.menuDidClose(NSMenu())

        menu.filterToNothing(.myPRs)
        menu.settle()
        XCTAssertFalse(menu.showsList)
        menu.lengthen(.myPRs)
        menu.settle()
        menu.detach()

        menu.open()
        XCTAssertEqual(try menu.offset(), 400, accuracy: 0.5)
    }

    // MARK: - Content that was never shown

    func testContentThatWasNeverPutInAWindowKeepsThePosition() throws {
        let menu = try ScrollMenu(self)
        menu.controller.selectedTab = .myPRs
        menu.open()
        try menu.scroll(to: 300)
        menu.close()

        menu.build().layoutSubtreeIfNeeded()
        menu.settle()

        menu.open()
        XCTAssertEqual(try menu.offset(), 300, accuracy: 0.5)
    }

    func testAListCreatedAgainInTheClosedMenusOldContentChangesNothing() throws {
        let menu = try ScrollMenu(self)
        menu.controller.selectedTab = .myPRs
        menu.open()
        try menu.scroll(to: 300)
        menu.statusBar.menuDidClose(NSMenu())

        menu.switchTab(to: .reviewRequests)
        menu.settle()
        menu.switchTab(to: .myPRs)
        menu.settle()
        try menu.scroll(to: 120)
        menu.detach()

        menu.open()
        XCTAssertEqual(try menu.offset(), 300, accuracy: 0.5)
    }

    func testContentHostedAgainStillSavesItsOffset() throws {
        let menu = try ScrollMenu(self)
        menu.controller.selectedTab = .myPRs
        let view = menu.open()
        try menu.scroll(to: 300)
        menu.detach()
        menu.host(view)
        menu.settle()
        XCTAssertEqual(try menu.offset(), 300, accuracy: 0.5)

        try menu.scroll(to: 450)
        menu.close()
        menu.open()

        XCTAssertEqual(try menu.offset(), 450, accuracy: 0.5)
    }

    // MARK: - Menu size and lifetime

    func testTheOffsetScalesWithTheMenuSize() throws {
        let menu = try ScrollMenu(self)
        menu.controller.selectedTab = .myPRs
        menu.open()
        try menu.scroll(to: 300)
        menu.close()

        menu.controller.menuSize = .larger
        menu.open()

        XCTAssertEqual(try menu.offset(), 390, accuracy: 0.5)
    }

    func testANewControllerStartsEveryTabAtTheTop() throws {
        let menu = try ScrollMenu(self)
        for tab in MenuTab.allCases {
            menu.controller.selectedTab = tab
            menu.open()
            try menu.scroll(to: 300)
            menu.close()
        }

        let relaunched = try ScrollMenu(self, defaults: menu.defaults)
        for tab in MenuTab.allCases {
            relaunched.controller.selectedTab = tab
            relaunched.open()
            XCTAssertGreaterThan(try relaunched.maxOffset(), 300, "\(tab)")
            XCTAssertEqual(try relaunched.offset(), 0, "\(tab)")
            relaunched.close()
        }
    }
}

/// The menu of a signed-in GitHub account whose three tabs all scroll, opened and closed the way the status item does
/// it. The history has 80 rows, one minute apart and unread.
@MainActor
private final class ScrollMenu {
    /// Large enough for every menu size, so the menu's scale never depends on the screen.
    private static let availableFrame = CGRect(x: 0, y: 0, width: 2560, height: 1410)
    private static let newestRowDate = Date(timeIntervalSince1970: 1_800_000_000)

    let defaults: UserDefaults
    let provider: ReviewTeamGitHubProvider
    let controller: DashboardController
    let statusBar: StatusBarController
    private var hosted: OffScreenHost?

    init(_ test: XCTestCase, defaults existing: UserDefaults? = nil, requestedDrafts: Bool = true) throws {
        let pullRequests = Self.pullRequests(requestedDrafts: requestedDrafts)
        if let existing {
            defaults = existing
        } else {
            let suite = "menu-list-scroll-position-\(UUID().uuidString)"
            let created = try XCTUnwrap(UserDefaults(suiteName: suite))
            test.addTeardownBlock { created.removePersistentDomain(forName: suite) }
            defaults = created
        }
        var store = PreferencesStore(defaults: defaults)
        if existing == nil {
            let account = GitHubAccount(login: "rw")
            store.authMethod = .pat
            try store.storePullRequestSyncState(PullRequestSyncState(
                account: account,
                dashboard: DashboardState(
                    pullRequests: pullRequests, events: [], syncedAt: Date(timeIntervalSince1970: 10), source: .github,
                    account: account, authStatus: .signedIn
                ),
                processedActivityByPullRequestID: Dictionary(uniqueKeysWithValues: pullRequests.map {
                    ($0.id, PRActivityDetector.processedActivity(for: $0))
                }),
                notificationHistory: (0..<80).map(Self.notification)
            ))
        }
        let provider = ReviewTeamGitHubProvider(result: CompletePullRequestFetchResult(activePullRequests: pullRequests))
        self.provider = provider
        controller = DashboardController(
            tokenStore: InMemoryTokenStore(token: "pat"),
            preferencesStore: store,
            launchConfiguration: LaunchConfiguration(usesMockData: false, suppressesMacOSNotifications: true),
            automaticRefreshInterval: 0,
            patGitHubClientFactory: { _ in provider }
        )
        statusBar = StatusBarController(controller: controller)
        test.addTeardownBlock { @MainActor [self] in detach() }
        wait { provider.fetchCount == 1 && !self.controller.isRefreshing }
        XCTAssertEqual(controller.pullRequestNotificationHistory.count, 80)
    }

    // MARK: Opening and closing

    /// The menu content built again, not yet in a window.
    func build() -> NSView {
        statusBar.rebuildMenuForTesting(availableFrame: Self.availableFrame)[0].view!
    }

    /// Opens the menu up to the first layout. The run loop does not run.
    @discardableResult
    func open() -> NSView {
        let view = build()
        host(view)
        return view
    }

    /// Fails while other content is still in its window: it would observe the same controller and hide overwrites.
    func host(_ view: NSView) {
        XCTAssertNil(hosted, "close or detach the old content first")
        hosted = OffScreenHost(view, settles: false)
    }

    /// Closes the menu and takes its content out of the window, so its lists leave as they do in the app.
    func close() {
        statusBar.menuDidClose(NSMenu())
        detach()
    }

    func detach() {
        hosted?.detach()
        hosted = nil
    }

    func settle() {
        hosted?.settle()
    }

    /// Switches the tab up to the new list's first layout.
    func switchTab(to tab: DashboardController.MenuTab) {
        controller.selectedTab = tab
        hosted?.window.contentView?.layoutSubtreeIfNeeded()
    }

    // MARK: The list on screen

    private var lists: [PullRequestListScrollerStyleView] {
        func find(in view: NSView) -> [PullRequestListScrollerStyleView] {
            ((view as? PullRequestListScrollerStyleView).map { [$0] } ?? []) + view.subviews.flatMap(find)
        }
        return hosted?.window.contentView.map(find) ?? []
    }

    /// False while the tab shows its empty state.
    var showsList: Bool { !lists.isEmpty }

    private func scrollView() throws -> NSScrollView {
        XCTAssertEqual(lists.map(\.tab), [controller.selectedTab])
        return try XCTUnwrap(lists.first?.enclosingScrollView)
    }

    func offset() throws -> CGFloat { try scrollView().contentView.bounds.minY }

    func panelHeight() throws -> CGFloat { try scrollView().contentView.bounds.height }

    func maxOffset() throws -> CGFloat {
        let scrollView = try scrollView()
        return max(0, try XCTUnwrap(scrollView.documentView).frame.height - scrollView.contentView.bounds.height)
    }

    func scroll(to offset: CGFloat) throws {
        settle()
        let scrollView = try scrollView()
        scrollView.contentView.scroll(to: CGPoint(x: 0, y: offset))
        scrollView.reflectScrolledClipView(scrollView.contentView)
        settle()
        XCTAssertEqual(try self.offset(), offset, accuracy: 0.5, "the list scrolls this far")
    }

    /// The in-app notification rows in the visible part of the list, top first, read without running the run loop.
    func visibleNotificationTitles() throws -> [String] {
        let enhancedInterface = NSAccessibility.Attribute(rawValue: "AXEnhancedUserInterface")
        NSApplication.shared.accessibilitySetValue(true, forAttribute: enhancedInterface)
        defer { NSApplication.shared.accessibilitySetValue(false, forAttribute: enhancedInterface) }
        let window = try XCTUnwrap(hosted?.window)
        let scrollView = try scrollView()
        let visible = window.convertToScreen(scrollView.convert(scrollView.bounds, to: nil))
        var queue: [AnyObject] = [try XCTUnwrap(window.contentView)]
        var visited: Set<ObjectIdentifier> = []
        var rows: [(title: String, y: CGFloat)] = []
        while let object = queue.popLast() {
            guard visited.insert(ObjectIdentifier(object)).inserted else { continue }
            if let label = object.accessibilityLabel?(), let element = object as? NSAccessibilityElementProtocol,
               let title = label.firstMatch(of: #/Notification \d+/#).map({ String($0.output) }),
               element.accessibilityFrame().intersects(visible) {
                rows.append((title, element.accessibilityFrame().maxY))
            }
            queue += ((object.accessibilityChildren?() ?? nil) ?? []).map { $0 as AnyObject }
        }
        return rows.sorted { $0.y > $1.y }.map(\.title)
    }

    // MARK: Changing the lists

    /// Leaves the tab with a list that is shorter but still scrolls.
    func shorten(_ tab: DashboardController.MenuTab) {
        switch tab {
        case .myPRs: controller.selectedPullRequestFilters = [.draft]
        case .reviewRequests: controller.selectedReviewRequestFilters = [.draft]
        case .notifications: controller.addIgnoredAccount("nora")
        }
    }

    func lengthen(_ tab: DashboardController.MenuTab) {
        switch tab {
        case .myPRs: controller.selectedPullRequestFilters = []
        case .reviewRequests: controller.selectedReviewRequestFilters = []
        case .notifications: controller.removeIgnoredAccount("nora")
        }
    }

    /// No authored PR fails its CI. For Requested, build the menu with `requestedDrafts: false`.
    func filterToNothing(_ tab: DashboardController.MenuTab) {
        switch tab {
        case .myPRs: controller.selectedPullRequestFilters = [.ciFailing]
        case .reviewRequests: controller.selectedReviewRequestFilters = [.draft]
        case .notifications: XCTFail("Notifications has no filter")
        }
    }

    func ignoreAllAuthors() {
        controller.addIgnoredAccount("nora")
        controller.addIgnoredAccount("teammate")
    }

    func stopIgnoringAuthors() {
        controller.removeIgnoredAccount("nora")
        controller.removeIgnoredAccount("teammate")
    }

    private func wait(_ condition: () -> Bool) {
        let deadline = Date().addingTimeInterval(5)
        while !condition() {
            guard Date() < deadline else { return XCTFail("Timed out waiting for the refresh") }
            RunLoop.main.run(mode: .default, before: Date().addingTimeInterval(0.01))
        }
    }

    // MARK: Fixtures

    /// 30 authored and 30 requested PRs. Two thirds of each are drafts, and one authored PR has changes requested.
    private static func pullRequests(requestedDrafts: Bool) -> [PullRequest] {
        (0..<30).flatMap { index in
            let isDraft = index % 3 != 0
            return [
                pullRequest("MINE_\(index)", index, isMine: true, isDraft: isDraft),
                pullRequest("ASKED_\(index)", index, isMine: false, isDraft: isDraft && requestedDrafts)
            ]
        }
    }

    private static func pullRequest(_ id: String, _ index: Int, isMine: Bool, isDraft: Bool) -> PullRequest {
        PullRequest(
            id: id, title: id, number: index + 1, url: URL(string: "https://github.com/acme/app/pull/\(index + 1)")!,
            repo: "acme/app", ciState: .passing,
            reviewDecision: isMine && index == 0 ? .changesRequested : .reviewRequired,
            commentCount: 0, reviewCount: 0, reviewRequestKind: isMine ? .none : .direct, isMine: isMine,
            author: isMine ? "rw" : "teammate", mergeable: .mergeable, draft: isDraft,
            createdAt: Date(timeIntervalSince1970: TimeInterval(index)),
            updatedAt: Date(timeIntervalSince1970: TimeInterval(index))
        )
    }

    static func notificationTitle(_ index: Int) -> String { "Notification \(index)" }

    /// Every second row is about a PR by `nora`.
    private static func notification(_ index: Int) -> PullRequestNotification {
        PullRequestNotification(
            id: "ROW_\(index)",
            event: PullRequestEvent(type: .newComment, prId: "OLD_\(index)", activityId: "OLD_COMMENT_\(index)"),
            pullRequest: PullRequest(
                id: "OLD_\(index)", title: notificationTitle(index), number: index + 1,
                url: URL(string: "https://github.com/acme/app/pull/\(index + 1)")!, repo: "acme/app",
                ciState: .passing, reviewDecision: .reviewRequired, commentCount: 0, reviewCount: 0,
                reviewRequestKind: .direct, isMine: false, author: index % 2 == 0 ? "nora" : "teammate",
                mergeable: .mergeable, draft: false
            ),
            createdAt: newestRowDate.addingTimeInterval(TimeInterval(-60 * index))
        )
    }
}
