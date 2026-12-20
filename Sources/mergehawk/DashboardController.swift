import AppKit
import Combine
import Foundation
import mergehawkcore

@MainActor
final class DashboardController: ObservableObject {
    private struct PublishedPresentation: Equatable {
        var dashboard: DashboardState
        var notificationHistory: [PullRequestNotification]

        static let empty = PublishedPresentation(dashboard: .empty, notificationHistory: [])
    }
    enum MenuTab: String, CaseIterable, Identifiable {
        case notifications = "Notifications"
        case myPRs = "Authored"
        case reviewRequests = "Requested"

        var id: String { rawValue }
    }

    enum GitHubAppRepositoryAccessStatus: Equatable {
        case notApplicable
        case unknown
        case checking
        case noInstallations
        case noVisibleRepositories
        case configured

        var needsUserAction: Bool {
            switch self {
            case .noInstallations, .noVisibleRepositories:
                true
            case .notApplicable, .unknown, .checking, .configured:
                false
            }
        }

        static func resolved(installations: GitHubAppInstallations, sourceCatalog: SourceCatalog) -> Self {
            guard !installations.installations.isEmpty else {
                return .noInstallations
            }
            guard sourceCatalog.repositoryCount > 0 else {
                return .noVisibleRepositories
            }
            return .configured
        }
    }

    enum DeviceFlowPhase {
        case enterCode
        case loadingApp
    }

    enum PullRequestSortOption: String, CaseIterable, Identifiable {
        case createdDate
        case updatedDate
        case changeSize

        var id: String { rawValue }

        var label: String {
            switch self {
            case .createdDate:
                "Created"
            case .updatedDate:
                "Updated"
            case .changeSize:
                "Change size"
            }
        }

        func directionHelp(for direction: PullRequestSortDirection) -> String {
            switch self {
            case .createdDate, .updatedDate:
                direction.isAscending ? "Sorted oldest first" : "Sorted newest first"
            case .changeSize:
                direction.isAscending ? "Sorted smallest first" : "Sorted largest first"
            }
        }
    }

    enum PullRequestSortDirection: String, CaseIterable, Identifiable {
        case descending
        case ascending

        var id: String { rawValue }

        var isAscending: Bool { self == .ascending }

        var toggled: PullRequestSortDirection {
            self == .ascending ? .descending : .ascending
        }
    }

    enum PullRequestFilterOption: String, CaseIterable, Identifiable {
        case all
        case needsAttention
        case draft
        case ready
        case changesRequested
        case reviewRequired = "reviewRequired"
        case approved
        case ciFailing

        var id: String { rawValue }

        var label: String {
            switch self {
            case .all:
                "All"
            case .needsAttention:
                "Attention"
            case .draft:
                "Draft"
            case .ready:
                "Ready"
            case .changesRequested:
                "Changes requested"
            case .reviewRequired:
                "Review required"
            case .approved:
                "Approved"
            case .ciFailing:
                "CI failing"
            }
        }
    }

    enum ReviewRequestFilterOption: String, CaseIterable, Identifiable {
        case all
        case draft
        case ready

        var id: String { rawValue }

        var label: String {
            switch self {
            case .all:
                "All"
            case .draft:
                "Draft"
            case .ready:
                "Ready"
            }
        }
    }

    enum RequestedSection: String, CaseIterable, Identifiable {
        case assigned
        case direct
        case team

        var id: String { rawValue }

        var title: String {
            switch self {
            case .assigned: "Assigned"
            case .direct: "Direct"
            case .team: "Team"
            }
        }

        static func section(for pullRequest: PullRequest) -> Self? {
            guard !pullRequest.isMine else { return nil }
            if pullRequest.isAssignedToViewer { return .assigned }
            if pullRequest.reviewRequestKind.includesDirect { return .direct }
            if pullRequest.reviewRequestKind.includesTeam { return .team }
            return nil
        }
    }

    struct ReviewTeamRow: Identifiable, Equatable {
        let team: TeamReference
        /// Nesting level under the team's top-level ancestor among the viewer's teams.
        let depth: Int
        let isCounting: Bool
        /// Fetched PRs requesting this team, whatever relationship brought them in.
        let pullRequestCount: Int
        var avatarURL: URL? = nil
        var organizationAvatarURL: URL? = nil

        var id: String { team.id }
    }

    @Published private var presentation: PublishedPresentation
    var state: DashboardState { presentation.dashboard }
    @Published private(set) var isRefreshing = false
    @Published private(set) var errorMessage: String?
    /// Set only by a failed complete PR refresh, so the refresh control never reports unrelated errors.
    @Published private(set) var refreshErrorMessage: String?
    /// The GitHub API budget of the current provider generation.
    @Published private(set) var budgetState = GitHubBudgetState()
    /// Set when a local change (such as marking a notification read) could not be saved.
    @Published private(set) var saveErrorMessage: String?
    @Published private(set) var launchAtLoginErrorMessage: String?
    @Published var selectedTab: MenuTab = .notifications
    @Published var preferences: NotificationPreferences {
        didSet {
            preferencesStore.notificationPreferences = preferences
        }
    }
    @Published var muteBotNotifications: Bool {
        didSet { preferencesStore.muteBotNotifications = muteBotNotifications }
    }
    @Published var refreshIntervalMinutes: Int {
        didSet {
            guard oldValue != refreshIntervalMinutes else {
                return
            }
            preferencesStore.refreshIntervalMinutes = refreshIntervalMinutes
            startAutomaticRefresh()
        }
    }
    @Published var menuSize: MenuSize {
        didSet {
            preferencesStore.menuSize = menuSize
        }
    }
    @Published var appearance: AppAppearance {
        didSet {
            preferencesStore.appearance = appearance
            applyAppearance(appearance)
        }
    }
    @Published var pullRequestSortOption: PullRequestSortOption {
        didSet {
            preferencesStore.pullRequestSortOption = pullRequestSortOption
        }
    }
    @Published var pullRequestSortDirection: PullRequestSortDirection {
        didSet {
            preferencesStore.pullRequestSortDirection = pullRequestSortDirection
        }
    }
    @Published var reviewRequestSortOption: PullRequestSortOption {
        didSet {
            preferencesStore.reviewRequestSortOption = reviewRequestSortOption
        }
    }
    @Published var reviewRequestSortDirection: PullRequestSortDirection {
        didSet {
            preferencesStore.reviewRequestSortDirection = reviewRequestSortDirection
        }
    }
    @Published var selectedPullRequestFilters: Set<PullRequestFilterOption> {
        didSet {
            preferencesStore.selectedPullRequestFilters = selectedPullRequestFilters
        }
    }
    @Published var selectedReviewRequestFilters: Set<ReviewRequestFilterOption> {
        didSet {
            preferencesStore.selectedReviewRequestFilters = selectedReviewRequestFilters
        }
    }
    /// Sections whose collapse state differs from their default, per PR tab, in memory only.
    @Published private(set) var sectionExpansionOverrides: [MenuTab: Set<PullRequestSectionID>] = [:]
    private var sectionOverridePruning: AnyCancellable?
    private var isSectionPruneScheduled = false
    /// Expanded stack groups, shared by both PR tabs and in memory only like collapsed sections.
    @Published private(set) var expandedStackIDs: Set<String> = []
    /// Not published: a scroll must not redraw the menu.
    let menuListScrollPositions = MenuListScrollPositions()
    @Published var pinnedPullRequestIds: Set<String> {
        didSet {
            preferencesStore.pinnedPullRequestIds = pinnedPullRequestIds
        }
    }
    @Published var hiddenPullRequestIds: Set<String> {
        didSet {
            preferencesStore.hiddenPullRequestIds = hiddenPullRequestIds
        }
    }
    @Published var turnedOffReviewTeamIDs: Set<String> {
        didSet {
            preferencesStore.turnedOffReviewTeamIDs = turnedOffReviewTeamIDs
        }
    }
    @Published var sourcePreferences: SourcePreferences {
        didSet {
            preferencesStore.sourcePreferences = sourcePreferences
        }
    }
    @Published var hideArchivedRepositories: Bool {
        didSet {
            preferencesStore.hideArchivedRepositories = hideArchivedRepositories
        }
    }
    @Published var ignoresBotPullRequests: Bool {
        didSet {
            preferencesStore.ignoresBotPullRequests = ignoresBotPullRequests
        }
    }
    /// Cleaned logins in the order they were added. Change it through `addIgnoredAccount` and `removeIgnoredAccount`.
    @Published private(set) var ignoredAccounts: [String] {
        didSet {
            preferencesStore.ignoredAccounts = ignoredAccounts
        }
    }
    @Published var sourceCatalog: SourceCatalog {
        didSet {
            preferencesStore.sourceCatalog = sourceCatalog
        }
    }
    @Published var macOSLocalNotificationsEnabled: Bool {
        didSet {
            preferencesStore.macOSLocalNotificationsEnabled = macOSLocalNotificationsEnabled
        }
    }
    @Published private(set) var isRefreshingSources = false
    @Published private(set) var sourceCatalogSyncedAt: Date?
    private var sourceCatalogAccountLogin: String?
    @Published private(set) var sourceErrorMessage: String?
    @Published private(set) var gitHubAppRepositoryAccessStatus: GitHubAppRepositoryAccessStatus = .notApplicable
    private var gitHubAppRepositoryAccessURL = MergeHawkAuthDefaults.installURL
    @Published private(set) var startsAtLogin: Bool
    @Published private(set) var authMethod: GitHubAuthMethod = .oauth

    var openSettingsWindow: ((SettingsTab) -> Void)?
    var openSettingsWindowPreservingSelection: (() -> Void)?
    var applyAppearance: (AppAppearance) -> Void = { _ in }
    var openGitHubSettingsInPATMode = false
    var showDeviceFlowSignInMenu: (() -> Void)?

    @Published private(set) var deviceFlowChallenge: DeviceFlowChallenge?
    @Published private(set) var deviceFlowPhase: DeviceFlowPhase?
    @Published private(set) var deviceFlowCodeCopiedAt: Date?
    @Published private(set) var isRequestingDeviceCode = false
    @Published private(set) var isSigningInWithToken = false
    private var signInTask: Task<Void, Never>?
    private var deviceFlowCodeCopiedClearTask: Task<Void, Never>?
    private var signInAttemptID = 0

    private let tokenStore: TokenStore
    private let oauthSignIn: GitHubOAuthSigningIn
    private let oauthAccessTokenCache: OAuthAccessTokenCache
    private let patGitHubClientFactory: (String) -> any GitHubProviding
    private let oauthGitHubClientFactory: (@escaping @Sendable () async throws -> String) -> any GitHubProviding
    private let automaticRefreshIntervalOverride: TimeInterval?
    private let launchConfiguration: LaunchConfiguration
    private var preferencesStore: PreferencesStore
    private let launchAtLoginService: LaunchAtLoginServicing
    private let notificationClient: NotificationPosting
    private var sourceCatalogProvider: SourceCatalogProviding?
    private var gitHubAppInstallationProvider: GitHubAppInstallationProviding?
    private let openURL: @MainActor (URL) -> Void
    private let openPullRequestRequest: @MainActor (PullRequestOpenRequest) -> Void
    private let openDeviceFlowURL: @MainActor (URL) -> Void
    private let copyStringToClipboard: @MainActor (String) -> Void
    private let now: () -> Date
    private var syncEngine: SyncEngine?
    private var account: GitHubAccount?
    private var automaticRefreshTask: Task<Void, Never>?
    private let sleep: (TimeInterval) async throws -> Void
    struct AutomaticRefreshDeferral: Equatable {
        let generation: Int
        let accountLogin: String
        let retryAt: Date
    }
    @Published private(set) var automaticRefreshDeferral: AutomaticRefreshDeferral?
    /// Where a complete PR refresh takes its budget baseline from.
    private enum BudgetBaseline {
        /// The refresh sends the budget read first.
        case readFirst
        /// The automatic loop already sent the budget read. Nil means that read failed.
        case alreadyRead(GitHubBudgetReading?)
    }
    private var refreshTask: Task<Void, Never>?
    /// Whether `refreshTask` forces a team read.
    private var refreshTaskForcesTeamRead = false
    private var refreshAttemptID = 0
    private var catalogTask: Task<Void, Never>?
    private var providerGeneration = 0
    private var refreshingGeneration: Int?
    private static let sourceCatalogFreshnessInterval: TimeInterval = 60 * 60
    private var committedSyncState: PullRequestSyncState?
    var pullRequestNotificationHistory: [PullRequestNotification] { presentation.notificationHistory }

    /// The presentation clock: views compute relative times and countdowns against it.
    func currentDate() -> Date {
        now()
    }

    init(
        tokenStore: TokenStore = KeychainTokenStore(),
        preferencesStore: PreferencesStore = PreferencesStore(),
        launchAtLoginService: LaunchAtLoginServicing? = nil,
        launchConfiguration: LaunchConfiguration = LaunchConfiguration.current(),
        notificationClient: NotificationPosting? = nil,
        automaticRefreshInterval: TimeInterval? = nil,
        oauthSignIn: GitHubOAuthSigningIn? = nil,
        patGitHubClientFactory: @escaping (String) -> any GitHubProviding = { GitHubClient(token: $0) },
        oauthGitHubClientFactory: @escaping (@escaping @Sendable () async throws -> String) -> any GitHubProviding = {
            GitHubClient(tokenProvider: $0)
        },
        urlOpener: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
        pullRequestOpener: (@MainActor (PullRequestOpenRequest) -> Void)? = nil,
        deviceFlowURLOpener: @escaping @MainActor (URL) -> Void = { NSWorkspace.shared.open($0) },
        clipboardWriter: @escaping @MainActor (String) -> Void = DashboardController.copyToPasteboard,
        now: @escaping () -> Date = Date.init,
        sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }
    ) {
        self.tokenStore = tokenStore
        self.oauthSignIn = oauthSignIn ?? GitHubDeviceFlowSignIn()
        self.oauthAccessTokenCache = OAuthAccessTokenCache(tokenStore: tokenStore)
        self.preferencesStore = preferencesStore
        let storedSyncState = preferencesStore.pullRequestSyncState ?? preferencesStore.importedLegacySyncState()
        self.committedSyncState = storedSyncState
        self.presentation = storedSyncState.map {
            PublishedPresentation(dashboard: $0.dashboard, notificationHistory: $0.notificationHistory)
        } ?? PublishedPresentation(
            dashboard: .empty,
            notificationHistory: preferencesStore.pullRequestNotificationHistory
        )
        self.launchConfiguration = launchConfiguration
        self.openURL = urlOpener
        self.openPullRequestRequest = pullRequestOpener ?? { urlOpener($0.targetURL) }
        self.openDeviceFlowURL = deviceFlowURLOpener
        self.copyStringToClipboard = clipboardWriter
        self.now = now
        self.sleep = sleep
        self.patGitHubClientFactory = patGitHubClientFactory
        self.oauthGitHubClientFactory = oauthGitHubClientFactory
        self.launchAtLoginService = launchAtLoginService
            ?? (launchConfiguration.usesMockData ? InMemoryLaunchAtLoginService() : LaunchAtLoginService())
        if let notificationClient {
            self.notificationClient = notificationClient
        } else if launchConfiguration.usesMockData || launchConfiguration.notificationLogPath != nil {
            self.notificationClient = RecordingNotificationClient(logPath: launchConfiguration.notificationLogPath)
        } else if launchConfiguration.suppressesMacOSNotifications {
            self.notificationClient = NoOpNotificationClient()
        } else {
            self.notificationClient = NotificationCenterClient()
        }
        self.automaticRefreshIntervalOverride = automaticRefreshInterval
        self.muteBotNotifications = preferencesStore.muteBotNotifications
        self.preferences = preferencesStore.loadAndPersistNotificationPreferences()
        self.refreshIntervalMinutes = preferencesStore.refreshIntervalMinutes
        self.menuSize = preferencesStore.menuSize
        self.appearance = preferencesStore.appearance
        self.pullRequestSortOption = preferencesStore.pullRequestSortOption
        self.pullRequestSortDirection = preferencesStore.pullRequestSortDirection
        self.reviewRequestSortOption = preferencesStore.reviewRequestSortOption
        self.reviewRequestSortDirection = preferencesStore.reviewRequestSortDirection
        self.selectedPullRequestFilters = preferencesStore.selectedPullRequestFilters
        self.selectedReviewRequestFilters = preferencesStore.selectedReviewRequestFilters
        self.pinnedPullRequestIds = preferencesStore.pinnedPullRequestIds
        self.hiddenPullRequestIds = preferencesStore.hiddenPullRequestIds
        self.turnedOffReviewTeamIDs = preferencesStore.turnedOffReviewTeamIDs
        self.sourcePreferences = preferencesStore.sourcePreferences
        self.hideArchivedRepositories = preferencesStore.hideArchivedRepositories
        self.ignoresBotPullRequests = preferencesStore.ignoresBotPullRequests
        self.ignoredAccounts = preferencesStore.ignoredAccounts
        self.sourceCatalog = preferencesStore.sourceCatalog
        self.sourceCatalogSyncedAt = preferencesStore.sourceCatalogSyncedAt
        self.sourceCatalogAccountLogin = preferencesStore.sourceCatalogAccountLogin
        self.macOSLocalNotificationsEnabled = preferencesStore.macOSLocalNotificationsEnabled
        self.startsAtLogin = self.launchAtLoginService.isEnabled
        self.authMethod = preferencesStore.authMethod
        self.notificationClient.requestAuthorization()
        configureInitialSource()
        startAutomaticRefresh()
        observeSectionsForOverridePruning()
    }

    deinit {
        automaticRefreshTask?.cancel()
        catalogTask?.cancel()
    }

    var hasAttention: Bool {
        visiblePullRequestNotifications.contains { !$0.read }
    }

    var attentionCount: Int {
        visiblePullRequestNotifications.filter { !$0.read }.count
    }

    /// Stored rows the Sources settings allow, without rows about ignored authors' PRs. Hidden rows stay stored.
    var visiblePullRequestNotifications: [PullRequestNotification] {
        let preferences = effectiveSourcePreferences
        let ignored = ignoredAuthors
        return pullRequestNotificationHistory
            .filter {
                preferences.allowsNotifications(for: $0.repo)
                    && !ignored.ignores(author: $0.prAuthor, isBot: $0.prAuthorIsBot)
            }
            .sorted(by: Self.compareNotifications)
    }

    /// The ignore rule for the current settings. Read it once per computation, never per element.
    var ignoredAuthors: IgnoredAuthors {
        IgnoredAuthors(
            ignoresBots: ignoresBotPullRequests,
            accounts: ignoredAccounts,
            knownBotLogins: IgnoredAuthors.knownBotLogins(
                pullRequests: state.pullRequests,
                notifications: pullRequestNotificationHistory
            )
        )
    }

    func canAddIgnoredAccount(_ input: String) -> Bool {
        guard let login = IgnoredAuthors.cleanedLogin(input) else {
            return false
        }
        return !ignoredAccounts.contains { $0.caseInsensitiveCompare(login) == .orderedSame }
    }

    @discardableResult
    func addIgnoredAccount(_ input: String) -> Bool {
        guard canAddIgnoredAccount(input), let login = IgnoredAuthors.cleanedLogin(input) else {
            return false
        }
        ignoredAccounts.append(login)
        return true
    }

    func removeIgnoredAccount(_ login: String) {
        ignoredAccounts.removeAll { $0.caseInsensitiveCompare(login) == .orderedSame }
    }

    private var effectiveSourcePreferences: SourcePreferences {
        guard hideArchivedRepositories else { return sourcePreferences }
        var effective = sourcePreferences
        for repository in Set(state.pullRequests.filter { $0.repositoryIsArchived == true }.map(\.repo)) {
            effective.repositories[repository] = RepositorySourcePreferences(
                notifications: .disabled,
                myPullRequests: .disabled,
                reviewRequests: .disabled
            )
        }
        return effective
    }

    var showsGitHubAppRepositoryAccessPrompt: Bool {
        guard state.authStatus == .signedIn
            && authMethod == .oauth
            && !launchConfiguration.usesMockData
        else {
            return false
        }

        switch gitHubAppRepositoryAccessStatus {
        case .noInstallations:
            return true
        case .noVisibleRepositories, .unknown:
            return !hasGitHubAppVisiblePullRequestData && sourceCatalog.repositoryCount == 0
        case .notApplicable, .checking, .configured:
            return false
        }
    }

    private var hasGitHubAppVisiblePullRequestData: Bool {
        !sourcePreferenceMyPullRequests.isEmpty
            || sourcePreferenceReviewRequests.contains(where: Self.isRequestedPullRequest)
    }

    var accountLabel: String {
        state.account?.login ?? "Not signed in"
    }

    var sourceLabel: String {
        switch state.source {
        case .none:
            return "None"
        case .github:
            return "GitHub"
        case .mock:
            return "Mock"
        }
    }

    var refreshIntervalOptions: [Int] {
        PreferencesStore.refreshIntervalMinuteOptions
    }

    /// Authored PRs the Sources settings allow, without ignored authors.
    var sourceFilteredMyPullRequests: [PullRequest] {
        let ignored = ignoredAuthors
        return sourcePreferenceMyPullRequests.filter { !ignored.ignores(author: $0.author, isBot: $0.authorIsBot) }
    }

    /// Counted PRs the Sources settings allow, without ignored authors. A team request only counts for one of the
    /// viewer's teams that is not turned off.
    var sourceFilteredReviewRequests: [PullRequest] {
        let ignored = ignoredAuthors
        return sourcePreferenceReviewRequests.filter { !ignored.ignores(author: $0.author, isBot: $0.authorIsBot) }
    }

    /// Authored PRs the Sources settings allow, ignored authors included.
    private var sourcePreferenceMyPullRequests: [PullRequest] {
        let preferences = effectiveSourcePreferences
        return state.pullRequests.filter { pr in
            pr.isMine && preferences.allowsMyPullRequests(for: pr.repo)
        }
    }

    /// Counted PRs the Sources settings allow, ignored authors included.
    private var sourcePreferenceReviewRequests: [PullRequest] {
        let preferences = effectiveSourcePreferences
        let counting = teamReviewCounting
        return state.pullRequests.map(counting.applied(to:)).filter { pr in
            preferences.allowsReviewRequests(for: pr.repo)
        }
    }

    var teamReviewCounting: TeamReviewCounting {
        TeamReviewCounting(viewerTeams: state.viewerTeams, turnedOffTeamIDs: turnedOffReviewTeamIDs)
    }

    /// The viewer's teams from the last complete PR refresh in Settings order (`settingsOrder(of:)`), with their PR
    /// counts.
    var reviewTeamRows: [ReviewTeamRow] {
        settingsOrder(of: state.viewerTeams).map { viewerTeam, depth in
            ReviewTeamRow(
                team: viewerTeam.team,
                depth: depth,
                isCounting: !turnedOffReviewTeamIDs.contains(viewerTeam.team.id),
                pullRequestCount: state.pullRequests.filter { pr in
                    pr.requestedTeams.contains { $0.id == viewerTeam.team.id }
                }.count,
                avatarURL: viewerTeam.avatarURL,
                organizationAvatarURL: viewerTeam.organizationAvatarURL
            )
        }
    }

    func setReviewTeam(_ id: String, counting: Bool) {
        if counting {
            turnedOffReviewTeamIDs.remove(id)
        } else {
            turnedOffReviewTeamIDs.insert(id)
        }
    }

    var requestedSections: [PullRequestListSection] {
        PullRequestStackGrouping.requestedSections(
            requested: sourceFilteredReviewRequests.filter(Self.isRequestedPullRequest),
            matching: filteredReviewRequests,
            stacks: state.pullRequestStacks,
            teamCounting: teamReviewCounting,
            hiddenIDs: hiddenPullRequestIds,
            pinnedIDs: pinnedPullRequestIds,
            unreadIDs: unreadPullRequestNotificationIds,
            sortOption: reviewRequestSortOption,
            sortDirection: reviewRequestSortDirection
        )
    }

    var authoredSections: [PullRequestListSection] {
        PullRequestStackGrouping.authoredSections(
            members: sourceFilteredMyPullRequests,
            matching: filteredMyPullRequests,
            stacks: state.pullRequestStacks,
            hiddenIDs: hiddenPullRequestIds,
            pinnedIDs: pinnedPullRequestIds,
            unreadIDs: unreadPullRequestNotificationIds,
            sortOption: pullRequestSortOption,
            sortDirection: pullRequestSortDirection
        )
    }

    func isStackExpanded(_ stackID: String) -> Bool {
        expandedStackIDs.contains(stackID)
    }

    func toggleStackExpanded(_ stackID: String) {
        if expandedStackIDs.contains(stackID) {
            expandedStackIDs.remove(stackID)
        } else {
            expandedStackIDs.insert(stackID)
        }
    }

    /// Option-click on a stack control: the clicked stack's state decides, as Option-click on a section heading does.
    /// Expanding opens every stack, including ones the filters hide, and collapsing closes them all.
    func toggleAllStacks(from stackID: String) {
        expandedStackIDs = isStackExpanded(stackID) ? [] : Set(state.pullRequestStacks.map(\.id))
    }

    func isSectionExpanded(_ section: PullRequestSectionID, in tab: MenuTab) -> Bool {
        section.isExpandedByDefault != sectionExpansionOverrides[tab, default: []].contains(section)
    }

    func toggleSection(_ section: PullRequestSectionID, in tab: MenuTab) {
        sectionExpansionOverrides[tab, default: []].formSymmetricDifference([section])
    }

    /// Option-click on a section heading: the clicked section's state decides for every section the tab shows.
    func toggleAllSections(from section: PullRequestSectionID, in tab: MenuTab) {
        let expands = !isSectionExpanded(section, in: tab)
        var overrides = sectionExpansionOverrides[tab, default: []]
        for shown in shownSectionIDs(in: tab) {
            if expands == shown.isExpandedByDefault {
                overrides.remove(shown)
            } else {
                overrides.insert(shown)
            }
        }
        sectionExpansionOverrides[tab] = overrides
    }

    /// The sections with a heading in a PR tab. Authored without headings has none.
    private func shownSectionIDs(in tab: MenuTab) -> [PullRequestSectionID] {
        let sections: [PullRequestListSection]
        switch tab {
        case .reviewRequests: sections = requestedSections
        case .myPRs: sections = authoredSections
        case .notifications: return []
        }
        return PullRequestListSection.showsHeadings(sections) ? sections.map(\.id) : []
    }

    /// The one place collapse overrides are pruned: after a change, a section that is no longer shown loses its
    /// override, so it comes back in its default state. Changes in one run loop turn are pruned once, after them.
    private func observeSectionsForOverridePruning() {
        sectionOverridePruning = objectWillChange.sink { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, !self.isSectionPruneScheduled else { return }
                self.isSectionPruneScheduled = true
                DispatchQueue.main.async {
                    MainActor.assumeIsolated {
                        self.isSectionPruneScheduled = false
                        self.pruneSectionExpansionOverrides()
                    }
                }
            }
        }
    }

    private func pruneSectionExpansionOverrides() {
        guard sectionExpansionOverrides.values.contains(where: { !$0.isEmpty }) else { return }
        let countedTeamIDs = Set(teamReviewCounting.sectionTeams.map(\.id))
        var pruned = sectionExpansionOverrides
        for (tab, overrides) in sectionExpansionOverrides where !overrides.isEmpty {
            var presence: (hasPinned: Bool, hasHidden: Bool)?
            pruned[tab] = overrides.filter { section in
                Self.showsHeading(for: section, in: tab, countedTeamIDs: countedTeamIDs) {
                    if let presence { return presence }
                    let found = pinnedAndHiddenPresence(in: tab)
                    presence = found
                    return found
                }
            }
        }
        if pruned != sectionExpansionOverrides {
            sectionExpansionOverrides = pruned
        }
    }

    /// Whether the tab shows a heading for the section, as the collapse prune sees it. Assigned and Direct always
    /// show in Requested, and a team section shows while its team counts, so only Pinned, Hidden and Active ask
    /// `pinnedAndHidden`, the cheap grouping.
    func showsHeading(for section: PullRequestSectionID, in tab: MenuTab) -> Bool {
        Self.showsHeading(
            for: section, in: tab, countedTeamIDs: Set(teamReviewCounting.sectionTeams.map(\.id))
        ) { pinnedAndHiddenPresence(in: tab) }
    }

    private static func showsHeading(
        for section: PullRequestSectionID,
        in tab: MenuTab,
        countedTeamIDs: Set<String>,
        pinnedAndHidden: () -> (hasPinned: Bool, hasHidden: Bool)
    ) -> Bool {
        switch (tab, section) {
        case (.reviewRequests, .assigned), (.reviewRequests, .direct): true
        case (.reviewRequests, .team(let teamID)): countedTeamIDs.contains(teamID)
        case (.reviewRequests, .pinned), (.myPRs, .pinned): pinnedAndHidden().hasPinned
        case (.reviewRequests, .hidden), (.myPRs, .hidden): pinnedAndHidden().hasHidden
        // Active has a heading only while Pinned or Hidden shows.
        case (.myPRs, .active): pinnedAndHidden().hasPinned || pinnedAndHidden().hasHidden
        default: false
        }
    }

    private func pinnedAndHiddenPresence(in tab: MenuTab) -> (hasPinned: Bool, hasHidden: Bool) {
        let members: [PullRequest]
        switch tab {
        case .reviewRequests: members = sourceFilteredReviewRequests.filter(Self.isRequestedPullRequest)
        case .myPRs: members = sourceFilteredMyPullRequests
        case .notifications: return (false, false)
        }
        return PullRequestStackGrouping.pinnedAndHiddenPresence(
            members: members,
            stacks: state.pullRequestStacks,
            hiddenIDs: hiddenPullRequestIds,
            pinnedIDs: pinnedPullRequestIds
        )
    }

    private var filteredMyPullRequests: [PullRequest] {
        Self.filtered(
            sourceFilteredMyPullRequests,
            by: selectedPullRequestFilters,
            attentionPullRequestIds: unreadPullRequestNotificationIds
        )
    }

    private var filteredReviewRequests: [PullRequest] {
        Self.filteredReviewRequests(
            sourceFilteredReviewRequests,
            by: selectedReviewRequestFilters
        )
    }

    private var unreadPullRequestNotificationIds: Set<String> {
        Set(visiblePullRequestNotifications.filter { !$0.read }.map(\.prId))
    }

    static func filtered(
        _ pullRequests: [PullRequest],
        by selectedFilters: Set<PullRequestFilterOption>,
        events: [PullRequestEvent]
    ) -> [PullRequest] {
        filtered(
            pullRequests,
            by: selectedFilters,
            attentionPullRequestIds: Set(events.map(\.prId))
        )
    }

    static func filtered(
        _ pullRequests: [PullRequest],
        by selectedFilters: Set<PullRequestFilterOption>,
        attentionPullRequestIds: Set<String>
    ) -> [PullRequest] {
        let selectedFilters = selectedFilters.subtracting([.all])
        guard !selectedFilters.isEmpty else {
            return pullRequests
        }
        return pullRequests.filter { pr in
            selectedFilters.contains { option in
                matches(pr, option: option, attentionIds: attentionPullRequestIds)
            }
        }
    }

    private static func matches(
        _ pr: PullRequest,
        option: PullRequestFilterOption,
        attentionIds: Set<String>
    ) -> Bool {
        switch option {
        case .all:
            true
        case .needsAttention:
            attentionIds.contains(pr.id)
        case .draft:
            pr.draft
        case .ready:
            !pr.draft
        case .changesRequested:
            pr.reviewDecision == .changesRequested
        case .reviewRequired:
            pr.reviewDecision == .reviewRequired
        case .approved:
            pr.reviewDecision == .approved
        case .ciFailing:
            pr.ciState == .failing
        }
    }

    static func filteredReviewRequests(
        _ pullRequests: [PullRequest],
        by selectedFilters: Set<ReviewRequestFilterOption>
    ) -> [PullRequest] {
        let selectedFilters = selectedFilters.subtracting([.all])
        return pullRequests.filter { pr in
            guard isRequestedPullRequest(pr) else {
                return false
            }
            guard !selectedFilters.isEmpty else {
                return true
            }
            return selectedFilters.contains { option in
                matchesReviewRequest(pr, option: option)
            }
        }
    }

    static func isRequestedPullRequest(_ pr: PullRequest) -> Bool {
        RequestedSection.section(for: pr) != nil
    }

    private static func matchesReviewRequest(
        _ pr: PullRequest,
        option: ReviewRequestFilterOption
    ) -> Bool {
        switch option {
        case .all:
            true
        case .draft:
            pr.draft
        case .ready:
            !pr.draft
        }
    }

    static func sorted(
        _ pullRequests: [PullRequest],
        by option: PullRequestSortOption,
        direction: PullRequestSortDirection = .descending
    ) -> [PullRequest] {
        let ascending = direction.isAscending
        return pullRequests.sorted { lhs, rhs in
            switch option {
            case .createdDate:
                compare(lhs, rhs, by: \.createdAt, ascending: ascending)
            case .updatedDate:
                compare(lhs, rhs, by: \.updatedAt, ascending: ascending)
            case .changeSize:
                compare(lhs, rhs, by: changeSize, ascending: ascending)
            }
        }
    }

    func refresh() {
        Task {
            await refreshDashboard(appliesMockRefreshDelay: true)
        }
    }

    /// A refresh that reads the viewer's teams even when the stored teams are still fresh.
    func refreshTeams() {
        Task {
            await refreshDashboard(appliesMockRefreshDelay: true, forcesTeamRead: true)
        }
    }

    func signInWithToken(_ token: String) async {
        guard !isSigningInWithToken else { return }
        cancelDeviceFlowSignIn()
        errorMessage = nil
        let trimmed = token.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            errorMessage = "Paste a GitHub personal access token."
            return
        }
        isSigningInWithToken = true
        defer { isSigningInWithToken = false }

        do {
            let client = patGitHubClientFactory(trimmed)
            let viewer = try await client.fetchViewer()
            oauthAccessTokenCache.clear()
            try tokenStore.clearOAuthTokens()
            try tokenStore.storePAT(trimmed)
            acceptVerifiedAccount(viewer)
            configureGitHubSource(
                client: client,
                authMethod: .pat,
                loginProvider: { viewer.login },
                accountProvider: { viewer }
            )
            // Teams stored under an earlier credential are not reused, even for the same account.
            await refreshDashboard(forcesTeamRead: true)
            startCatalogRefreshIfNeeded(force: true)
        } catch {
            errorMessage = error.localizedDescription
        }
    }

    func signInWithGitHub(keepsMenuVisible: Bool = false) async {
        guard !isSigningInWithToken else { return }
        cancelDeviceFlowSignIn()
        let attemptID = signInAttemptID
        errorMessage = nil
        isRequestingDeviceCode = true

        let challenge: DeviceFlowChallenge
        do {
            challenge = try await oauthSignIn.requestDeviceCode()
        } catch {
            guard isCurrentSignInAttempt(attemptID) else { return }
            isRequestingDeviceCode = false
            errorMessage = error.localizedDescription
            return
        }
        guard isCurrentSignInAttempt(attemptID) else { return }

        deviceFlowChallenge = challenge
        deviceFlowPhase = .enterCode
        isRequestingDeviceCode = false
        openDeviceFlowURL(challenge.verificationURI)
        if keepsMenuVisible {
            showDeviceFlowSignInMenu?()
        }

        signInTask = Task { [weak self] in
            await self?.completeDeviceFlowSignIn(challenge: challenge, attemptID: attemptID)
        }
    }

    func copyDeviceFlowUserCode() {
        guard let code = deviceFlowChallenge?.userCode else {
            return
        }
        copyStringToClipboard(code)
        let copiedAt = now()
        deviceFlowCodeCopiedAt = copiedAt
        deviceFlowCodeCopiedClearTask?.cancel()
        deviceFlowCodeCopiedClearTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await MainActor.run {
                guard self?.deviceFlowCodeCopiedAt == copiedAt else {
                    return
                }
                self?.deviceFlowCodeCopiedAt = nil
                self?.deviceFlowCodeCopiedClearTask = nil
            }
        }
    }

    private func completeDeviceFlowSignIn(challenge: DeviceFlowChallenge, attemptID: Int) async {
        defer {
            if isCurrentSignInAttempt(attemptID) {
                signInTask = nil
            }
        }

        do {
            let tokens = try await oauthSignIn.pollForTokens(challenge: challenge)
            guard shouldContinueSignIn(attemptID) else { return }
            deviceFlowPhase = .loadingApp
            oauthAccessTokenCache.store(tokens)
            let client = makeOAuthGitHubClient()
            let viewer = try await client.fetchViewer()
            guard shouldContinueSignIn(attemptID) else { return }
            acceptVerifiedAccount(viewer)
            configureGitHubSource(
                client: client,
                authMethod: .oauth,
                loginProvider: { viewer.login },
                accountProvider: { viewer }
            )
            // Teams stored under an earlier credential are not reused, even for the same account.
            await refreshDashboard(forcesTeamRead: true)
            guard shouldContinueSignIn(attemptID) else { return }
            startCatalogRefreshIfNeeded(force: true)
            try tokenStore.storeOAuthTokens(tokens)
            try tokenStore.clearPAT()
            deviceFlowChallenge = nil
            deviceFlowPhase = nil
            clearDeviceFlowCodeCopiedState()
        } catch {
            guard isCurrentSignInAttempt(attemptID) else { return }
            deviceFlowChallenge = nil
            deviceFlowPhase = nil
            clearDeviceFlowCodeCopiedState()
            if Task.isCancelled || error is CancellationError { return }
            errorMessage = error.localizedDescription
        }
    }

    func cancelDeviceFlowSignIn() {
        signInAttemptID += 1
        signInTask?.cancel()
        signInTask = nil
        deviceFlowChallenge = nil
        deviceFlowPhase = nil
        clearDeviceFlowCodeCopiedState()
        isRequestingDeviceCode = false
    }

    private func clearDeviceFlowCodeCopiedState() {
        deviceFlowCodeCopiedClearTask?.cancel()
        deviceFlowCodeCopiedClearTask = nil
        deviceFlowCodeCopiedAt = nil
    }

    func signOut() {
        cancelDeviceFlowSignIn()
        beginProviderGeneration()
        do {
            oauthAccessTokenCache.clear()
            try tokenStore.clear()
        } catch {
            errorMessage = error.localizedDescription
        }
        account = nil
        preferencesStore.pullRequestSnapshotCache = .empty
        preferencesStore.clearPullRequestSyncState()
        committedSyncState = nil
        presentation = .empty
        setAuthMethod(.oauth)
        sourceCatalogProvider = nil
        gitHubAppInstallationProvider = nil
        gitHubAppRepositoryAccessStatus = .notApplicable
        gitHubAppRepositoryAccessURL = MergeHawkAuthDefaults.installURL
        sourceCatalog = .empty
        sourceCatalogSyncedAt = nil
        sourceCatalogAccountLogin = nil
        preferencesStore.sourceCatalogSyncedAt = nil
        preferencesStore.sourceCatalogAccountLogin = nil
        sourceErrorMessage = nil
        configureSignedOutSource()
        refresh()
    }

    func showSettings(selection: SettingsTab = .general) {
        openSettingsWindow?(selection)
    }

    /// Keeps the Settings budget readout current while it is visible. It reads once when it starts, unless a
    /// rate-limit deferral is active. After that it reads once more 5 s after the reading's reset, as long as that
    /// is still ahead, so a readout that starts in the 5 s after a reset reads again once they pass. It ends when
    /// there is no reading, a read fails, or GitHub has not reset yet. Refreshes keep the readout current from then on.
    func runBudgetReadout() async {
        var readsNow = true
        while !Task.isCancelled {
            guard let syncEngine, syncEngine.sourceKind != .none else { return }
            if readsNow, rateLimitRetryAt == nil {
                let generation = providerGeneration
                do {
                    switch try await readBudget(syncEngine: syncEngine, generation: generation) {
                    case .superseded:
                        guard !Task.isCancelled else { return }
                        // A reading from an earlier account is dropped, and the new account is read at once.
                        continue
                    case .noHeaders:
                        return
                    case .recorded, .allStray:
                        break
                    }
                } catch {
                    guard !Task.isCancelled, !(error is CancellationError) else { return }
                    guard providerGeneration == generation else { continue }
                    _ = recordBudgetReadFailure(
                        error,
                        generation: generation,
                        syncEngine: syncEngine,
                        reportsRateLimit: false
                    )
                    return
                }
            }
            let date = now()
            guard let readAt = budgetState.reading?.resetAt.addingTimeInterval(RefreshPacingPolicy.resetMargin),
                  readAt > date
            else {
                return
            }
            do {
                try await sleep(readAt.timeIntervalSince(date))
            } catch {
                return
            }
            readsNow = true
        }
    }

    func showSettingsPreservingSelection() {
        openSettingsWindowPreservingSelection?()
    }

    func showGitHubSettings(patMode: Bool = false) {
        openGitHubSettingsInPATMode = patMode
        openSettingsWindow?(.github)
    }

    private func isCurrentSignInAttempt(_ attemptID: Int) -> Bool {
        signInAttemptID == attemptID
    }

    private func shouldContinueSignIn(_ attemptID: Int) -> Bool {
        isCurrentSignInAttempt(attemptID) && !Task.isCancelled
    }

    func setStartsAtLogin(_ startsAtLogin: Bool) {
        launchAtLoginErrorMessage = nil
        do {
            try launchAtLoginService.setEnabled(startsAtLogin)
            self.startsAtLogin = launchAtLoginService.isEnabled
        } catch {
            self.startsAtLogin = launchAtLoginService.isEnabled
            launchAtLoginErrorMessage = error.localizedDescription
        }
    }

    func dismissSaveError() {
        saveErrorMessage = nil
    }

    func setOwnerPreferences(owner: String, preferences: OwnerSourcePreferences) {
        sourcePreferences.owners[owner] = preferences
        trimVisibleEvents()
    }

    func setRepositoryPreferences(repo: String, preferences: RepositorySourcePreferences) {
        sourcePreferences.repositories[repo] = preferences
        trimVisibleEvents()
    }

    func refreshSources() {
        startCatalogRefreshIfNeeded(force: true, appliesMockRefreshDelay: true)
    }

    func refreshSourcesIfNeeded() {
        startCatalogRefreshIfNeeded()
    }

    func open(_ url: URL) {
        openURL(url)
    }

    func openGitHubAppInstallation() {
        open(gitHubAppRepositoryAccessURL)
    }

    func isUnreadPullRequest(_ pullRequest: PullRequest) -> Bool {
        unreadPullRequestNotificationIds.contains(pullRequest.id)
    }

    func isPinned(_ pullRequest: PullRequest) -> Bool {
        pinnedPullRequestIds.contains(pullRequest.id)
    }

    func isHidden(_ pullRequest: PullRequest) -> Bool {
        hiddenPullRequestIds.contains(pullRequest.id)
    }

    /// Group actions set state on every full member of a stack group, or on the standalone PR.
    /// Hiding also unpins, and pinning also unhides.
    func setHidden(_ row: PullRequestListItem, hidden: Bool) {
        let ids = Self.actionIDs(for: row)
        if hidden {
            pinnedPullRequestIds.subtract(ids)
            hiddenPullRequestIds.formUnion(ids)
        } else {
            hiddenPullRequestIds.subtract(ids)
        }
    }

    func setPinned(_ row: PullRequestListItem, pinned: Bool) {
        let ids = Self.actionIDs(for: row)
        if pinned {
            hiddenPullRequestIds.subtract(ids)
            pinnedPullRequestIds.formUnion(ids)
        } else {
            pinnedPullRequestIds.subtract(ids)
        }
    }

    private static func actionIDs(for row: PullRequestListItem) -> Set<String> {
        row.stack?.fullMemberIDs ?? [row.representative.id]
    }

    /// A full member opens like any PR; a context member only has its stack entry URL.
    func openStackMember(_ member: StackGroup.Member) {
        switch member {
        case .full(let pullRequest):
            openPullRequest(pullRequest)
        case .context(let entry):
            openPullRequest(PullRequestOpenRequest(pullRequestURL: entry.url))
        }
    }

    func openPullRequest(_ pullRequest: PullRequest) {
        markPullRequestNotificationsRead(for: pullRequest)
        openPullRequest(PullRequestOpenRequest(pullRequestURL: pullRequest.url))
    }

    func openPullRequestNotification(_ notification: PullRequestNotification) {
        markPullRequestNotificationRead(notification)
        openPullRequest(PullRequestOpenRequest(
            pullRequestURL: notification.url,
            destinationURL: notification.destinationURL
        ))
    }

    func openPullRequest(_ request: PullRequestOpenRequest) {
        openPullRequestRequest(request)
    }

    func markPullRequestNotificationRead(_ notification: PullRequestNotification) {
        updatePullRequestNotification(notification.id) { $0.read = true }
    }

    func togglePullRequestNotificationRead(_ notification: PullRequestNotification) {
        updatePullRequestNotification(notification.id) { $0.read.toggle() }
    }

    private func markPullRequestNotificationsRead(for pullRequest: PullRequest) {
        updateNotificationHistory(pullRequestNotificationHistory.map { notification in
            guard notification.prId == pullRequest.id else {
                return notification
            }
            var copy = notification
            copy.read = true
            return copy
        })
    }

    func markAllNotificationsRead() {
        let visibleIds = Set(visiblePullRequestNotifications.map(\.id))
        updateNotificationHistory(pullRequestNotificationHistory.map { notification in
            var copy = notification
            if visibleIds.contains(copy.id) {
                copy.read = true
            }
            return copy
        })
    }

    private func trimVisibleEvents() {
        var dashboard = state
        let pullRequestsByID = Dictionary(uniqueKeysWithValues: dashboard.pullRequests.map { ($0.id, $0) })
        dashboard.events.removeAll { event in
            guard let pullRequest = pullRequestsByID[event.prId] else {
                return false
            }
            return !sourcePreferences.allowsNotifications(for: pullRequest.repo)
        }
        updateDashboard(dashboard)
    }

    private func configureInitialSource() {
        if launchConfiguration.usesMockData {
            configureMockSource()
            Task {
                await refreshDashboard()
            }
            return
        }

        do {
            if let tokens = try tokenStore.loadOAuthTokens() {
                oauthAccessTokenCache.store(tokens)
                configureStoredOAuthSource()
            } else if preferencesStore.authMethod == .pat, let token = try tokenStore.loadPAT() {
                configureStoredPATSource(token: token)
            } else {
                configureSignedOutSource()
                refresh()
            }
        } catch {
            errorMessage = error.localizedDescription
            configureSignedOutSource()
            refresh()
        }
    }

    private static func copyToPasteboard(_ value: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(value, forType: .string)
    }

    private func configureStoredOAuthSource() {
        configureStoredGitHubSource(
            client: makeOAuthGitHubClient(),
            authMethod: .oauth
        )
    }

    private func configureStoredPATSource(token: String) {
        configureStoredGitHubSource(
            client: patGitHubClientFactory(token),
            authMethod: .pat
        )
    }

    private func configureStoredGitHubSource(
        client: any GitHubProviding,
        authMethod: GitHubAuthMethod
    ) {
        restoreCachedGitHubDashboardIfAvailable()
        configureGitHubSource(
            client: client,
            authMethod: authMethod,
            loginProvider: { [weak self] in
                if let login = self?.account?.login {
                    return login
                }
                let viewer = try await client.fetchViewer()
                await MainActor.run {
                    self?.acceptVerifiedAccount(viewer)
                }
                return viewer.login
            },
            accountProvider: { [weak self] in self?.account }
        )
        Task {
            await refreshDashboard()
        }
    }

    private func configureGitHubSource(
        client: any GitHubProviding,
        authMethod: GitHubAuthMethod,
        loginProvider: @escaping () async throws -> String,
        accountProvider: @escaping () async throws -> GitHubAccount?
    ) {
        beginProviderGeneration()
        sourceCatalogProvider = client
        if authMethod == .oauth {
            gitHubAppInstallationProvider = client
            gitHubAppRepositoryAccessStatus = .unknown
            gitHubAppRepositoryAccessURL = MergeHawkAuthDefaults.installURL
        } else {
            gitHubAppInstallationProvider = nil
            gitHubAppRepositoryAccessStatus = .notApplicable
            gitHubAppRepositoryAccessURL = MergeHawkAuthDefaults.installURL
        }
        setAuthMethod(authMethod)
        syncEngine = SyncEngine(
            source: client,
            loginProvider: loginProvider,
            accountProvider: accountProvider,
            now: now
        )
    }

    private func acceptVerifiedAccount(_ verifiedAccount: GitHubAccount) {
        let committedAccountChanged = committedSyncState.map {
            $0.account.login.caseInsensitiveCompare(verifiedAccount.login) != .orderedSame
        } == true
        if committedAccountChanged {
            preferencesStore.pullRequestSnapshotCache = .empty
            preferencesStore.pullRequestNotificationHistory = []
            preferencesStore.clearPullRequestSyncState()
            committedSyncState = nil
            presentation = .empty
        }
        let catalogAccountChanged = sourceCatalogAccountLogin.map {
            $0.caseInsensitiveCompare(verifiedAccount.login) != .orderedSame
        } == true
        if committedAccountChanged || catalogAccountChanged {
            sourceCatalog = .empty
            sourceCatalogSyncedAt = nil
            sourceCatalogAccountLogin = nil
            preferencesStore.sourceCatalogSyncedAt = nil
            preferencesStore.sourceCatalogAccountLogin = nil
            sourceErrorMessage = nil
        }
        account = verifiedAccount
        restoreCachedGitHubDashboardIfAvailable()
    }

    private func configureSignedOutSource() {
        beginProviderGeneration()
        let retainedHistory = presentation.notificationHistory
        presentation = PublishedPresentation(dashboard: .empty, notificationHistory: retainedHistory)
        setAuthMethod(.oauth)
        sourceCatalog = .empty
        sourceCatalogProvider = nil
        gitHubAppInstallationProvider = nil
        gitHubAppRepositoryAccessStatus = .notApplicable
        gitHubAppRepositoryAccessURL = MergeHawkAuthDefaults.installURL
        let source = EmptyPullRequestSource()
        syncEngine = SyncEngine(
            source: source,
            loginProvider: { "" },
            accountProvider: { nil },
            now: now
        )
    }

    private func configureMockSource() {
        beginProviderGeneration()
        let account = GitHubAccount(login: "agent-fixture")
        if committedSyncState.map({
            $0.account.login.caseInsensitiveCompare(account.login) != .orderedSame
        }) == true
            || committedSyncState?.dashboard.source != .mock {
            committedSyncState = nil
            presentation = .empty
        }
        self.account = account
        setAuthMethod(.oauth)
        let source = MockPullRequestSource(
            showsNotificationTypeFixtures: launchConfiguration.showsNotificationTypeFixtures,
            referenceDate: now(),
            scenario: launchConfiguration.mockPullRequestScenario,
            now: now
        )
        sourceCatalogProvider = source
        gitHubAppInstallationProvider = nil
        gitHubAppRepositoryAccessStatus = .notApplicable
        gitHubAppRepositoryAccessURL = MergeHawkAuthDefaults.installURL
        sourceCatalog = source.mockSourceCatalog(accountLogin: account.login)
        sourceCatalogSyncedAt = now()
        sourceCatalogAccountLogin = account.login
        if launchConfiguration.showsNotificationTypeFixtures {
            let history = MockPullRequestSource.notificationTypeFixturePullRequestNotifications
            // Already tracking the first refresh's PRs keeps that refresh from adding rows above the fixtures.
            let dashboard = committedSyncState?.dashboard ?? DashboardState(
                pullRequests: source.firstRefreshPullRequests.map(\.withoutActivityHistory),
                events: [],
                syncedAt: nil,
                source: .mock,
                account: account,
                authStatus: .signedIn,
                viewerTeams: source.viewerTeams,
                pullRequestStacks: source.stacks
            )
            committedSyncState = PullRequestSyncState(
                account: account,
                dashboard: dashboard,
                processedActivityByPullRequestID: committedSyncState?.processedActivityByPullRequestID ?? [:],
                notificationHistory: history
            )
            presentation = PublishedPresentation(dashboard: dashboard, notificationHistory: history)
        }
        syncEngine = SyncEngine(
            source: source,
            loginProvider: { account.login },
            accountProvider: { account },
            now: now
        )
    }

    private func makeOAuthGitHubClient() -> any GitHubProviding {
        oauthGitHubClientFactory(makeOAuthAccessTokenProvider())
    }

    private func beginProviderGeneration() {
        providerGeneration += 1
        automaticRefreshDeferral = nil
        budgetState = GitHubBudgetState()
        refreshTask?.cancel()
        refreshTask = nil
        refreshAttemptID += 1
        catalogTask?.cancel()
        catalogTask = nil
        isRefreshingSources = false
        refreshingGeneration = nil
        isRefreshing = false
        refreshErrorMessage = nil
        saveErrorMessage = nil
    }

    private func makeOAuthAccessTokenProvider() -> @Sendable () async throws -> String {
        let oauthAccessTokenCache = oauthAccessTokenCache
        return {
            try await oauthAccessTokenCache.accessToken()
        }
    }

    private func setAuthMethod(_ authMethod: GitHubAuthMethod) {
        self.authMethod = authMethod
        preferencesStore.authMethod = authMethod
    }

    private func restoreCachedGitHubDashboardIfAvailable() {
        guard let committedSyncState else { return }
        presentation = PublishedPresentation(
            dashboard: committedSyncState.dashboard,
            notificationHistory: committedSyncState.notificationHistory
        )
    }

    private func startCatalogRefreshIfNeeded(
        force: Bool = false,
        appliesMockRefreshDelay: Bool = false
    ) {
        guard catalogTask == nil, sourceCatalogProvider != nil else {
            return
        }
        let expectedLogin = account?.login ?? state.account?.login
        guard let expectedLogin else {
            return
        }
        if sourceCatalogAccountLogin?.caseInsensitiveCompare(expectedLogin) != .orderedSame {
            sourceCatalog = .empty
            sourceCatalogSyncedAt = nil
            sourceCatalogAccountLogin = nil
            preferencesStore.sourceCatalogSyncedAt = nil
            preferencesStore.sourceCatalogAccountLogin = nil
        }
        if !force,
           let sourceCatalogSyncedAt,
           now() < sourceCatalogSyncedAt.addingTimeInterval(Self.sourceCatalogFreshnessInterval) {
            return
        }

        let generation = providerGeneration
        isRefreshingSources = true
        sourceErrorMessage = nil
        catalogTask = Task { [weak self] in
            await self?.performCatalogRefresh(
                expectedLogin: expectedLogin,
                generation: generation,
                appliesMockRefreshDelay: appliesMockRefreshDelay
            )
            guard let self, self.providerGeneration == generation else { return }
            self.isRefreshingSources = false
            self.catalogTask = nil
        }
    }

    private func performCatalogRefresh(
        expectedLogin: String,
        generation: Int,
        appliesMockRefreshDelay: Bool
    ) async {
        guard let sourceCatalogProvider else { return }
        let installations = await fetchGitHubAppInstallationsForAccessStatus(
            generation: generation,
            expectedLogin: expectedLogin
        )
        guard isCurrentProvider(generation, login: expectedLogin) else { return }
        await delayMockRefreshIfNeeded(applies: appliesMockRefreshDelay)
        guard isCurrentProvider(generation, login: expectedLogin) else { return }
        do {
            let fetchedCatalog = try await sourceCatalogProvider.fetchSourceCatalog(accountLogin: expectedLogin)
            guard isCurrentProvider(generation, login: expectedLogin) else { return }
            sourceCatalog = fetchedCatalog
            sourceCatalogSyncedAt = now()
            sourceCatalogAccountLogin = expectedLogin
            preferencesStore.sourceCatalogSyncedAt = sourceCatalogSyncedAt
            preferencesStore.sourceCatalogAccountLogin = expectedLogin
            updateGitHubAppRepositoryAccessStatus(
                installations: installations,
                sourceCatalog: fetchedCatalog
            )
        } catch {
            guard isCurrentProvider(generation, login: expectedLogin), !(error is CancellationError) else { return }
            updateGitHubAppRepositoryAccessStatus(
                installations: installations,
                sourceCatalog: nil
            )
            sourceErrorMessage = error.localizedDescription
        }
    }

    private func isCurrentProvider(_ generation: Int, login: String) -> Bool {
        providerGeneration == generation
            && !Task.isCancelled
            && (account?.login ?? state.account?.login)?.caseInsensitiveCompare(login) == .orderedSame
    }

    private var canCheckGitHubAppRepositoryAccess: Bool {
        (state.authStatus == .signedIn || account != nil)
            && authMethod == .oauth
            && !launchConfiguration.usesMockData
    }

    private func fetchGitHubAppInstallationsForAccessStatus(
        generation: Int,
        expectedLogin: String
    ) async -> GitHubAppInstallations? {
        guard isCurrentProvider(generation, login: expectedLogin) else { return nil }
        guard canCheckGitHubAppRepositoryAccess else {
            gitHubAppRepositoryAccessStatus = .notApplicable
            gitHubAppRepositoryAccessURL = MergeHawkAuthDefaults.installURL
            return nil
        }
        guard let gitHubAppInstallationProvider else {
            gitHubAppRepositoryAccessStatus = .unknown
            gitHubAppRepositoryAccessURL = MergeHawkAuthDefaults.installURL
            return nil
        }

        gitHubAppRepositoryAccessStatus = .checking
        do {
            let installations = try await gitHubAppInstallationProvider.fetchGitHubAppInstallations()
            return isCurrentProvider(generation, login: expectedLogin) ? installations : nil
        } catch {
            guard isCurrentProvider(generation, login: expectedLogin) else { return nil }
            gitHubAppRepositoryAccessStatus = .unknown
            sourceErrorMessage = error.localizedDescription
            gitHubAppRepositoryAccessURL = MergeHawkAuthDefaults.installURL
            return nil
        }
    }

    private func updateGitHubAppRepositoryAccessStatus(
        installations: GitHubAppInstallations?,
        sourceCatalog: SourceCatalog?
    ) {
        guard canCheckGitHubAppRepositoryAccess else {
            gitHubAppRepositoryAccessStatus = .notApplicable
            gitHubAppRepositoryAccessURL = MergeHawkAuthDefaults.installURL
            return
        }
        guard let installations else {
            gitHubAppRepositoryAccessStatus = .unknown
            gitHubAppRepositoryAccessURL = MergeHawkAuthDefaults.installURL
            return
        }
        guard !installations.installations.isEmpty else {
            gitHubAppRepositoryAccessStatus = .noInstallations
            gitHubAppRepositoryAccessURL = MergeHawkAuthDefaults.installURL
            return
        }
        guard let sourceCatalog else {
            gitHubAppRepositoryAccessStatus = .unknown
            gitHubAppRepositoryAccessURL = MergeHawkAuthDefaults.installURL
            return
        }
        let status = GitHubAppRepositoryAccessStatus.resolved(
            installations: installations,
            sourceCatalog: sourceCatalog
        )
        gitHubAppRepositoryAccessStatus = status
        gitHubAppRepositoryAccessURL = status == .noVisibleRepositories
            ? installations.installations.first?.htmlURL ?? MergeHawkAuthDefaults.installURL
            : MergeHawkAuthDefaults.installURL
    }

    private func performSync(
        syncEngine: SyncEngine,
        generation: Int,
        appliesMockRefreshDelay: Bool,
        forcesTeamRead: Bool = false,
        baseline: BudgetBaseline = .readFirst
    ) async {
        await delayMockRefreshIfNeeded(applies: appliesMockRefreshDelay)
        guard !Task.isCancelled else { return }
        do {
            let baselineReading: GitHubBudgetReading?
            switch baseline {
            case .alreadyRead(let reading):
                baselineReading = reading
            case .readFirst where syncEngine.sourceKind == .none:
                baselineReading = nil
            case .readFirst:
                // Authentication and rate-limit errors end the refresh in the catch below, before any refresh query.
                do {
                    let outcome = try await readBudget(syncEngine: syncEngine, generation: generation)
                    if case .superseded = outcome { return }
                    baselineReading = outcome.baseline
                } catch where !isAuthenticationFailure(error) && !isGitHubReadRateLimitError(error) {
                    guard !Task.isCancelled, providerGeneration == generation, !(error is CancellationError) else {
                        return
                    }
                    budgetState.recordReadFailure()
                    // The failed response may still carry budget headers.
                    budgetState.recordLatest(syncEngine.latestBudgetReading())
                    baselineReading = nil
                }
            }
            let previousState = committedSyncState
            let fetched = try await syncEngine.fetchRefresh(
                previousState: previousState,
                forcesTeamRead: forcesTeamRead
            )
            guard !Task.isCancelled, providerGeneration == generation else { return }
            budgetState.recordCompleteRefresh(baseline: baselineReading, fetched: fetched.fetchResult.budgetReading)
            budgetState.recordLatest(syncEngine.latestBudgetReading())
            // Read after the fetch, so a team turned off or on during a suspended refresh applies to it.
            let prepared = try syncEngine.prepare(
                previousState: previousState,
                fetched: fetched,
                turnedOffTeamIDs: turnedOffReviewTeamIDs
            )

            let archivedRepositories = Set(
                (prepared.activePullRequests + prepared.retiringPullRequests)
                    .filter { $0.repositoryIsArchived == true }
                    .map(\.repo)
            )
            // Read after the fetch too, so an ignore changed during a suspended refresh applies to it.
            let ignored = ignoredAuthors
            let allowed = prepared.events.filter { value in
                let mutedBotActivity = muteBotNotifications && value.event.actorIsBot == true
                return !mutedBotActivity && preferences.allows(event: value.event, for: value.filteringContext)
                    && sourcePreferences.allowsNotifications(for: value.filteringContext.repo)
                    && (!hideArchivedRepositories || !archivedRepositories.contains(value.filteringContext.repo))
                    && !ignored.ignores(author: value.filteringContext.author, isBot: value.filteringContext.authorIsBot)
            }
            let notifications = allowed.map { value in
                PullRequestNotification(
                    event: value.event,
                    pullRequest: value.filteringContext,
                    createdAt: value.event.happenedAt ?? prepared.syncedAt
                )
            }
            let isSignedOut = prepared.source == .none
            let retainedHistory = isSignedOut || committedSyncState?.trusted(for: prepared.account.login) != nil
                ? presentation.notificationHistory
                : []
            let history = Self.trimPullRequestNotifications(notifications + retainedHistory)
            // Detection reads processed IDs, so the stored dashboard omits per-PR comment and review lists.
            let dashboard = DashboardState(
                pullRequests: prepared.activePullRequests.map(\.withoutActivityHistory),
                events: allowed.map(\.event),
                syncedAt: prepared.syncedAt,
                source: prepared.source,
                account: isSignedOut ? nil : prepared.account,
                authStatus: isSignedOut ? .signedOut : .signedIn,
                viewerTeams: prepared.viewerTeams,
                pullRequestStacks: prepared.stacks,
                viewerTeamsReadAt: prepared.viewerTeamsReadAt
            )
            if isSignedOut {
                presentation = PublishedPresentation(dashboard: dashboard, notificationHistory: history)
                account = nil
                automaticRefreshDeferral = nil
                refreshErrorMessage = nil
                return
            }
            let nextState = PullRequestSyncState(
                account: prepared.account,
                dashboard: dashboard,
                processedActivityByPullRequestID: prepared.processedActivityByPullRequestID,
                notificationHistory: history
            )
            try preferencesStore.storePullRequestSyncState(nextState)
            guard !Task.isCancelled, providerGeneration == generation else { return }
            committedSyncState = nextState
            presentation = PublishedPresentation(dashboard: dashboard, notificationHistory: history)
            // A new row can land below older ones, and the history limit can drop it, so look for the rows themselves.
            let newNotificationIDs = Set(notifications.map(\.id))
            if history.contains(where: { newNotificationIDs.contains($0.id) }) {
                menuListScrollPositions.notificationsArrived()
            }
            account = dashboard.account
            automaticRefreshDeferral = nil
            refreshErrorMessage = nil

            if authMethod == .oauth,
               !launchConfiguration.usesMockData,
               gitHubAppRepositoryAccessStatus != .noInstallations,
               !dashboard.pullRequests.isEmpty {
                gitHubAppRepositoryAccessStatus = .configured
                gitHubAppRepositoryAccessURL = MergeHawkAuthDefaults.installURL
            }
            if macOSLocalNotificationsEnabled {
                notificationClient.post(
                    events: allowed.map(\.event),
                    pullRequests: prepared.activePullRequests + prepared.retiringPullRequests
                )
            }
        } catch {
            guard !Task.isCancelled, providerGeneration == generation, !(error is CancellationError) else { return }
            budgetState.recordLatest(syncEngine.latestBudgetReading())
            recordRateLimitDeferral(for: error, generation: generation)
            if isAuthenticationFailure(error) {
                handleAuthenticationFailure(error)
            } else {
                refreshErrorMessage = error.localizedDescription
            }
        }
    }

    private func refreshDashboard(
        appliesMockRefreshDelay: Bool = false,
        isAutomatic: Bool = false,
        forcesTeamRead: Bool = false,
        baseline: BudgetBaseline = .readFirst
    ) async {
        if isAutomatic, shouldDeferAutomaticRefresh() { return }
        if let running = refreshTask {
            let runningForcesTeamRead = refreshTaskForcesTeamRead
            await running.value
            // The running refresh may have reused teams, so a forced team read runs once more after it.
            guard forcesTeamRead, !runningForcesTeamRead else { return }
            // Its owner clears `refreshTask` when it resumes; rejoining the finished task would never start the read.
            while refreshTask == running {
                await Task.yield()
            }
            await refreshDashboard(appliesMockRefreshDelay: appliesMockRefreshDelay, forcesTeamRead: true)
            return
        }
        guard let syncEngine else { return }
        let generation = providerGeneration
        refreshAttemptID += 1
        let attemptID = refreshAttemptID
        refreshingGeneration = generation
        isRefreshing = true
        let task = Task { @MainActor [weak self] in
            guard let self else { return }
            await self.performSync(
                syncEngine: syncEngine,
                generation: generation,
                appliesMockRefreshDelay: appliesMockRefreshDelay,
                forcesTeamRead: forcesTeamRead,
                baseline: baseline
            )
        }
        refreshTask = task
        refreshTaskForcesTeamRead = forcesTeamRead
        await task.value
        guard refreshAttemptID == attemptID else { return }
        refreshTask = nil
        refreshingGeneration = nil
        isRefreshing = false
        startCatalogRefreshIfNeeded()
    }

    private func delayMockRefreshIfNeeded(applies: Bool) async {
        guard applies,
              launchConfiguration.usesMockData,
              launchConfiguration.mockRefreshDelaySeconds > 0 else {
            return
        }

        let nanoseconds = UInt64(launchConfiguration.mockRefreshDelaySeconds * 1_000_000_000)
        try? await Task.sleep(nanoseconds: nanoseconds)
    }

    private func isAuthenticationFailure(_ error: Error) -> Bool {
        if isGitHubReadAuthenticationError(error) {
            return true
        }
        if let error = error as? GitHubClientError, error.rejectsCredentials {
            return true
        }
        if let error = error as? GitHubOAuthError {
            switch error {
            case .missingStoredCredentials:
                return true
            case .missingClientCredentials:
                break
            }
        }
        return false
    }

    /// Signs out without discarding the committed state: signing back in as the same account restores it,
    /// and `acceptVerifiedAccount` clears it if a different account signs in.
    private func handleAuthenticationFailure(_ error: Error) {
        oauthAccessTokenCache.clear()
        try? tokenStore.clearOAuthTokens()
        account = nil
        preferencesStore.pullRequestSnapshotCache = .empty
        sourceCatalog = .empty
        sourceErrorMessage = nil
        configureSignedOutSource()
        errorMessage = error.localizedDescription
    }

    /// The automatic refresh interval the user chose, before pacing.
    private var userInterval: TimeInterval {
        automaticRefreshIntervalOverride ?? TimeInterval(refreshIntervalMinutes * 60)
    }

    /// When GitHub permits automatic refreshes again after refusing one. Nil when no deferral applies.
    var rateLimitRetryAt: Date? {
        rateLimitRetryAt(at: currentDate())
    }

    private func rateLimitRetryAt(at date: Date) -> Date? {
        guard let deferral = automaticRefreshDeferral,
              deferral.generation == providerGeneration,
              let currentLogin = account?.login ?? committedSyncState?.account.login,
              deferral.accountLogin.caseInsensitiveCompare(currentLogin) == .orderedSame,
              deferral.retryAt > date
        else {
            return nil
        }
        return deferral.retryAt
    }

    /// The pacing Settings and the menu show at a presentation date.
    func pacingDisplay(at date: Date) -> PacingDisplay {
        PacingDisplay(
            pacing: pacing(at: date),
            canRefreshManually: RefreshPacingPolicy.canAffordOneRefresh(
                reading: budgetState.usableReading(at: date),
                estimatedCost: budgetState.estimatedCost
            ),
            rateLimitRetryAt: rateLimitRetryAt(at: date)
        )
    }

    func budgetPresentation(at date: Date) -> GitHubBudgetPresentation {
        GitHubBudgetPresentation(budgetState: budgetState, pacing: pacingDisplay(at: date), now: date)
    }

    private func pacing(at date: Date) -> RefreshPacing {
        RefreshPacingPolicy.decide(
            reading: budgetState.reading,
            estimatedCost: budgetState.estimatedCost,
            userInterval: userInterval,
            now: date
        )
    }

    private func nextAutomaticRefreshDate(anchor: Date) -> Date {
        let date = now()
        return RefreshPacingPolicy.nextAutomaticRefreshDate(
            pacing: pacing(at: date),
            anchor: anchor,
            userInterval: userInterval,
            deferralRetryAt: rateLimitRetryAt,
            now: date
        )
    }

    /// Waits for the paced date measured from the start of the previous automatic refresh, then decides again
    /// on a fresh budget read before any refresh query.
    private func startAutomaticRefresh() {
        guard userInterval > 0 else {
            return
        }

        automaticRefreshTask?.cancel()
        automaticRefreshTask = Task { [weak self] in
            guard var anchor = self?.now() else { return }
            while !Task.isCancelled {
                guard let self else { break }
                let wakeAt = self.nextAutomaticRefreshDate(anchor: anchor)
                do {
                    try await self.sleep(max(wakeAt.timeIntervalSince(self.now()), 0))
                } catch {
                    break
                }

                guard !Task.isCancelled else {
                    break
                }

                anchor = await self.automaticRefreshWake(anchor: anchor)
            }
        }
    }

    /// One wake of the automatic loop. Returns the anchor for the next wait: the start of the refresh it sent,
    /// the old anchor when pacing or a deferral still holds, or now when the wake ended early, so the loop
    /// never wakes again at once.
    private func automaticRefreshWake(anchor: Date) async -> Date {
        if shouldDeferAutomaticRefresh() { return anchor }
        // A running refresh serves this wake, as it did before pacing.
        if refreshTask != nil { return now() }
        guard let syncEngine else { return now() }
        var baseline: GitHubBudgetReading?
        // The read and its decision run before the refresh counts as running, so a manual refresh started
        // meanwhile is never absorbed by an automatic refresh that then stops.
        if syncEngine.sourceKind != .none {
            let generation = providerGeneration
            do {
                let outcome = try await readBudget(syncEngine: syncEngine, generation: generation)
                if case .superseded = outcome { return now() }
                baseline = outcome.baseline
            } catch {
                guard !Task.isCancelled, providerGeneration == generation, !(error is CancellationError) else {
                    return now()
                }
                guard recordBudgetReadFailure(
                    error,
                    generation: generation,
                    syncEngine: syncEngine,
                    reportsRateLimit: true
                ) else {
                    return now()
                }
            }
        }
        if nextAutomaticRefreshDate(anchor: anchor) > now() { return anchor }
        let startedAt = now()
        await refreshDashboard(isAutomatic: true, baseline: .alreadyRead(baseline))
        return startedAt
    }

    private enum BudgetReadOutcome {
        /// A reading was recorded. It is the read's own reading, merged into the state.
        case recorded(GitHubBudgetReading)
        /// The response carried no budget headers, which counts as a failed read.
        case noHeaders
        /// Every answer came from a stray counter, so nothing new was recorded.
        case allStray
        /// The provider generation changed or the task was cancelled while reading.
        case superseded

        /// The cost baseline the read gives a complete PR refresh.
        var baseline: GitHubBudgetReading? {
            if case .recorded(let reading) = self { reading } else { nil }
        }
    }

    private static let maximumBudgetReads = 3

    /// Sends the budget read, and again when GitHub answers from a stray counter, up to 3 reads in total. They
    /// are free. The first answer that is not stray is recorded. Errors are thrown to the caller's handling.
    private func readBudget(syncEngine: SyncEngine, generation: Int) async throws -> BudgetReadOutcome {
        for _ in 0..<Self.maximumBudgetReads {
            let reading = try await syncEngine.fetchBudgetReading()
            guard !Task.isCancelled, providerGeneration == generation else { return .superseded }
            guard let reading else {
                budgetState.recordRead(nil)
                return .noHeaders
            }
            guard isStray(reading) else {
                budgetState.recordRead(reading)
                return .recorded(budgetState.reading ?? reading)
            }
        }
        return .allStray
    }

    /// A reading from another counter than the current one: it loses the merge and has a different reset.
    private func isStray(_ reading: GitHubBudgetReading) -> Bool {
        guard let current = budgetState.reading else { return false }
        return reading.resetAt != current.resetAt && current.merged(with: reading) == current
    }

    /// Handles a budget read that failed outside a refresh. Authentication failures sign out and rate-limit
    /// errors set the deferral, which ends the caller's work (false). A rate-limit error also sets the refresh
    /// error message when `reportsRateLimit` is true, which only the automatic refresh path asks for. Any other
    /// failure is recorded and the caller continues on the latest reading (true). Unless the failure signs out,
    /// the latest reading includes the headers the failed response carried.
    private func recordBudgetReadFailure(
        _ error: Error,
        generation: Int,
        syncEngine: SyncEngine,
        reportsRateLimit: Bool
    ) -> Bool {
        if isAuthenticationFailure(error) {
            handleAuthenticationFailure(error)
            return false
        }
        if isGitHubReadRateLimitError(error) {
            budgetState.recordLatest(syncEngine.latestBudgetReading())
            recordRateLimitDeferral(for: error, generation: generation)
            if reportsRateLimit {
                refreshErrorMessage = error.localizedDescription
            }
            return false
        }
        budgetState.recordReadFailure()
        budgetState.recordLatest(syncEngine.latestBudgetReading())
        return true
    }

    private func recordRateLimitDeferral(for error: Error, generation: Int) {
        guard let retryAt = gitHubReadRateLimitRetryDate(error),
              retryAt > now(),
              let login = account?.login ?? committedSyncState?.account.login
        else {
            return
        }
        automaticRefreshDeferral = AutomaticRefreshDeferral(
            generation: generation,
            accountLogin: login,
            retryAt: retryAt
        )
    }

    private func shouldDeferAutomaticRefresh() -> Bool {
        guard let deferral = currentAutomaticRefreshDeferral() else { return false }
        if deferral.retryAt > now() { return true }
        automaticRefreshDeferral = nil
        return false
    }

    private func currentAutomaticRefreshDeferral() -> AutomaticRefreshDeferral? {
        guard let deferral = automaticRefreshDeferral,
              deferral.generation == providerGeneration,
              let currentLogin = account?.login ?? committedSyncState?.account.login,
              deferral.accountLogin.caseInsensitiveCompare(currentLogin) == .orderedSame else {
            automaticRefreshDeferral = nil
            return nil
        }
        return deferral
    }

    private static func compare<Value: Comparable>(
        _ lhs: PullRequest,
        _ rhs: PullRequest,
        by value: (PullRequest) -> Value,
        ascending: Bool = false
    ) -> Bool {
        let lhsValue = value(lhs)
        let rhsValue = value(rhs)
        if lhsValue != rhsValue {
            return ascending ? lhsValue < rhsValue : lhsValue > rhsValue
        }
        return compareTieBreak(lhs, rhs)
    }

    private static func changeSize(_ pullRequest: PullRequest) -> Int {
        // The sort value treats unavailable counts like zero; the row still displays them as unavailable.
        guard let additions = pullRequest.additions,
              let deletions = pullRequest.deletions else { return 0 }
        return additions + deletions
    }

    private static func compareTieBreak(_ lhs: PullRequest, _ rhs: PullRequest) -> Bool {
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt > rhs.createdAt
        }
        if lhs.repo != rhs.repo {
            return lhs.repo < rhs.repo
        }
        return lhs.number > rhs.number
    }

    static let pullRequestNotificationHistoryLimit = 100

    private static func trimPullRequestNotifications(
        _ notifications: [PullRequestNotification]
    ) -> [PullRequestNotification] {
        Array(notifications.sorted(by: compareNotifications).prefix(pullRequestNotificationHistoryLimit))
    }

    private static func compareNotifications(
        _ lhs: PullRequestNotification,
        _ rhs: PullRequestNotification
    ) -> Bool {
        if lhs.createdAt != rhs.createdAt {
            return lhs.createdAt > rhs.createdAt
        }
        if lhs.activityId != rhs.activityId {
            return (lhs.activityId ?? "") > (rhs.activityId ?? "")
        }
        if lhs.eventType.rawValue != rhs.eventType.rawValue {
            return lhs.eventType.rawValue < rhs.eventType.rawValue
        }
        if lhs.repo != rhs.repo {
            return lhs.repo < rhs.repo
        }
        if lhs.prNumber != rhs.prNumber {
            return lhs.prNumber > rhs.prNumber
        }
        return lhs.id < rhs.id
    }

    private func updatePullRequestNotification(
        _ id: PullRequestNotification.ID,
        update: (inout PullRequestNotification) -> Void
    ) {
        updateNotificationHistory(pullRequestNotificationHistory.map { notification in
            guard notification.id == id else {
                return notification
            }
            var copy = notification
            update(&copy)
            return copy
        })
    }

    private func updateNotificationHistory(_ history: [PullRequestNotification]) {
        var nextPresentation = presentation
        nextPresentation.notificationHistory = history
        guard var nextState = committedSyncState else {
            preferencesStore.pullRequestNotificationHistory = history
            presentation = nextPresentation
            return
        }
        nextState.notificationHistory = history
        do {
            try preferencesStore.storePullRequestSyncState(nextState)
            committedSyncState = nextState
            presentation = nextPresentation
            saveErrorMessage = nil
        } catch {
            saveErrorMessage = error.localizedDescription
        }
    }

    private func updateDashboard(_ dashboard: DashboardState) {
        var nextPresentation = presentation
        nextPresentation.dashboard = dashboard
        guard var nextState = committedSyncState else {
            presentation = nextPresentation
            return
        }
        nextState.dashboard = dashboard
        do {
            try preferencesStore.storePullRequestSyncState(nextState)
            committedSyncState = nextState
            presentation = nextPresentation
            saveErrorMessage = nil
        } catch {
            saveErrorMessage = error.localizedDescription
        }
    }

}
