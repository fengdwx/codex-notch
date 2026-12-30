import AppKit
import Combine
import Foundation
import UniformTypeIdentifiers

struct CodexHomeLocator {
    static func home(
        environment: [String: String],
        homeDirectory: URL
    ) -> URL {
        environment["CODEX_HOME"].map { URL(fileURLWithPath: $0) }
            ?? homeDirectory.appendingPathComponent(".codex", isDirectory: true)
    }
}

final class NotchRuntimeCoordinator {
    // Events publish state immediately. This tick advances whole-second clocks
    // and performs stale-state cleanup without a faster idle polling loop.
    static let sessionPollInterval: TimeInterval = 1
    // Recovery only stats unchanged files; normal events read just changed paths.
    static let rolloutRescanInterval: TimeInterval = 5
    static let usageRefreshInterval: TimeInterval = 60
    static let titleRefreshInterval: TimeInterval = 15
    static let hoverExpandDelay: TimeInterval = 0.18
    static let hoverCollapseDelay: TimeInterval = 0.12
    static let menuConfirmationGraceDelay: TimeInterval = 1.8
    static let menuActionGraceDelay: TimeInterval = 1.0
    static let accountNoticeAutoDismissDelay: TimeInterval = 2.8

    private let windowController: NotchWindowController
    private let frontmostMonitor: FrontmostAppMonitor
    private let threadNavigator: CodexThreadNavigator
    private let authReader: CodexAuthReader
    private let sessionStore: ActiveSessionStore
    private var threadTitleReader: ThreadTitleReading
    private var desktopStateReader: CodexDesktopStateReading
    private let hasCustomDesktopStateReader: Bool
    private var rolloutMonitor: RolloutActivityMonitor
    private let accountsService: AccountsService?
    private let urlSession: URLSession
    private let usageEndpoint: URL
    private let nowProvider: () -> Date
    private let runningCodexProcessProvider: () -> RunningCodexProcess?
    private let standaloneCodexLauncher: CodexLaunching
    private let userDefaults: UserDefaults
    private let viewModel: NotchViewModel
    private let notificationCenter: NotificationCenter
    private let screenMouseLocationProvider: () -> NSPoint
    private let presentBrowserLoginHandler: (AccountsService, AppLanguage) -> Void
    private let openSettingsHandler: (NotchSettingsView.SettingsTab, UUID?) -> Void
    private let openAuthFilePanelHandler: (@escaping (URL?) -> Void) -> Void
    private let screensProvider: () -> [NSScreen]
    private var primaryDisplayID: UInt32?
    private var additionalSurfaces: [UInt32: DisplaySurface] = [:]
    private weak var hoveredWindow: NotchWindowController?

    private struct DisplaySurface {
        let window: NotchWindowController
        let model: NotchViewModel
        let accountHoverObservation: AnyCancellable?
    }

    private static func displayID(_ screen: NSScreen) -> UInt32? {
        (screen.deviceDescription[NSDeviceDescriptionKey("NSScreenNumber")] as? NSNumber)?.uint32Value
    }

    private var allViewModels: [NotchViewModel] {
        [viewModel] + additionalSurfaces.values.map(\.model)
    }
    private let titleReadQueue = DispatchQueue(
        label: "com.david.codexnotch.thread-title-read",
        qos: .utility
    )

    private var sessionTimer: Timer?
    private var rolloutRescanTimer: Timer?
    private var usageTask: Task<Void, Never>?
    private var resetTask: Task<Void, Never>?
    private var resetController: ResetCreditRedemptionController?
    private let resetDialogs: ResetCreditDialogPresenter
    private var started = false
    private var isChatGPTFrontmost = false
    private var isHovered = false
    private var isPointerInside = false
    private var isResetScheduleExpanded = false
    private var activeSessions: [SessionActivity] = []
    private var recentCompletions: [CompletedSession] = []
    private var completionFeedback = CompletionFeedbackTracker()
    private var initialSessionScanComplete = false
    private var sessionObservationGeneration = UUID()
    private var lastSessionSnapshot: ActiveSessionStoreSnapshot?
    private var snapshotRequestSequence: UInt64 = 0
    private var lastAppliedSnapshotSequence: UInt64 = 0
    private var threadTitles: [String: String] = [:]
    private var lastTitleRefreshAt: Date?
    private var titleRefreshInFlight = false
    private var usage: UsageSnapshot?
    private var usageCredentials: CodexCredentials?
    private var lastObservedAuthFileFingerprint: CodexAuthFileFingerprint?
    private var cachedDiskAuthFingerprint: CodexAuthFileFingerprint?
    private var cachedDiskIdentity: AccountIdentity?
    private var observedDiskIdentityChangedAt: Date?
    private var processAccountBinding: ProcessAccountBinding?
    private var latestRolloutRateLimit: RolloutRateLimitObservation?
    private var latestDesktopRolloutRateLimit: RolloutRateLimitObservation?
    private var sessionAuthDrift: SessionAuthDrift?
    private var standaloneDriftRelaunchInFlight = false
    private var lastUsageRequestAt: Date?
    private var usageRequestID: UUID?
    private var hoverExpandWorkItem: DispatchWorkItem?
    private var hoverCollapseWorkItem: DispatchWorkItem?
    private var menuBeginObserver: NSObjectProtocol?
    private var menuEndObserver: NSObjectProtocol?
    private var isMenuTracking = false
    private var pendingMenuGraceDelay: TimeInterval?
    private var preferencesObserver: NSObjectProtocol?
    private var lastObservedPreferences: NotchRuntimePreferences?
    private var visibilityShortcut: NotchVisibilityShortcut?
    private var accountsCancellables: Set<AnyCancellable> = []
    private var accountRenderScheduled = false
    private var isAccountDrawerExpanded = false
    private var accountCardConfirmation: AccountCardConfirmation?
    private var accountDrawerNotice: AccountDrawerNotice?
    private var accountDrawerNoticeDismissTask: Task<Void, Never>?
    private lazy var accountPickerFilter: AccountPickerFilter = AccountPickerFilter.read(from: userDefaults)

    init(
        windowController: NotchWindowController = NotchWindowController(),
        frontmostMonitor: FrontmostAppMonitor = FrontmostAppMonitor(),
        threadNavigator: CodexThreadNavigator = CodexThreadNavigator(),
        authReader: CodexAuthReader = CodexAuthReader(),
        sessionStore: ActiveSessionStore = ActiveSessionStore(),
        threadTitleReader: ThreadTitleReading? = nil,
        desktopStateReader: CodexDesktopStateReading? = nil,
        urlSession: URLSession = CodexUsageClient.defaultSession,
        usageEndpoint: URL = CodexUsageClient.defaultEndpoint,
        nowProvider: @escaping () -> Date = { .now },
        runningCodexProcessProvider: @escaping () -> RunningCodexProcess? = {
            let apps = NSRunningApplication.runningApplications(
                withBundleIdentifier: AppIdentity.chatGPTCodexBundleIdentifier
            )
            guard let app = apps.max(by: {
                ($0.launchDate ?? .distantPast) < ($1.launchDate ?? .distantPast)
            }) else {
                return nil
            }
            return RunningCodexProcess(
                pid: app.processIdentifier,
                launchDate: app.launchDate
            )
        },
        standaloneCodexLauncher: CodexLaunching = LiveCodexLauncher(),
        userDefaults: UserDefaults = .standard,
        viewModel: NotchViewModel = NotchViewModel(),
        screensProvider: @escaping () -> [NSScreen] = { NSScreen.screens },
        resetDialogs: ResetCreditDialogPresenter = ResetCreditDialogPresenter(),
        accountsService: AccountsService? = nil,
        notificationCenter: NotificationCenter = .default,
        screenMouseLocationProvider: @escaping () -> NSPoint = { NSEvent.mouseLocation },
        presentBrowserLoginHandler: ((AccountsService, AppLanguage) -> Void)? = nil,
        openSettingsHandler: ((NotchSettingsView.SettingsTab, UUID?) -> Void)? = nil,
        openAuthFilePanelHandler: ((@escaping (URL?) -> Void) -> Void)? = nil
    ) {
        self.windowController = windowController
        self.frontmostMonitor = frontmostMonitor
        self.threadNavigator = threadNavigator
        self.authReader = authReader
        self.sessionStore = sessionStore
        self.urlSession = urlSession
        self.usageEndpoint = usageEndpoint
        self.nowProvider = nowProvider
        self.runningCodexProcessProvider = runningCodexProcessProvider
        self.standaloneCodexLauncher = standaloneCodexLauncher
        self.userDefaults = userDefaults
        self.viewModel = viewModel
        self.screensProvider = screensProvider
        self.resetDialogs = resetDialogs
        self.accountsService = accountsService
        self.notificationCenter = notificationCenter
        self.screenMouseLocationProvider = screenMouseLocationProvider
        self.presentBrowserLoginHandler = presentBrowserLoginHandler ?? { service, language in
            MainActor.assumeIsolated {
                IsolatedLoginWindowPresenter.shared.present(
                    service: service,
                    language: language
                )
            }
        }
        self.openSettingsHandler = openSettingsHandler ?? { tab, editingAccountID in
            MainActor.assumeIsolated {
                SettingsWindowPresenter.showNativeSettings(
                    tab: tab,
                    editingAccountID: editingAccountID
                )
            }
        }
        self.openAuthFilePanelHandler = openAuthFilePanelHandler ?? { completion in
            MainActor.assumeIsolated {
                let panel = NSOpenPanel()
                panel.allowedContentTypes = [.json]
                panel.allowsMultipleSelection = false
                panel.canChooseDirectories = false
                panel.level = .normal
                NSApp.activate(ignoringOtherApps: true)
                panel.begin { response in
                    completion(response == .OK ? panel.url : nil)
                }
            }
        }

        let codexHome = accountsService?.activeHomeURL ?? authReader.rootDirectory
        self.threadTitleReader = threadTitleReader ?? CodexThreadTitleReader(codexHomeURL: codexHome)
        self.hasCustomDesktopStateReader = desktopStateReader != nil
        self.desktopStateReader = desktopStateReader ?? CodexDesktopStateReader(codexHomeURL: codexHome)
        self.rolloutMonitor = RolloutActivityMonitor(
            rootURL: codexHome.appendingPathComponent("sessions", isDirectory: true),
            store: sessionStore
        )
    }

    func start() {
        guard !started else { return }
        started = true
        initialSessionScanComplete = false
        completionFeedback = CompletionFeedbackTracker()
        completionFeedback.observe(
            ActiveSessionStoreSnapshot(activeSessions: [], recentCompletions: []),
            initialScanComplete: false, now: nowProvider()
        )
        sessionObservationGeneration = UUID()
        let observationGeneration = sessionObservationGeneration
        observePreferenceChanges()
        observeMenuTracking()
        visibilityShortcut = NotchVisibilityShortcut { [weak self] in
            self?.toggleNotchDisplay()
        }

        configureSurface(windowController, model: viewModel)
        observeAccountsService()
        windowController.onScreenParametersChanged = { [weak self] in
            self?.render()
        }

        frontmostMonitor.onChange = { [weak self] isFrontmost in
            DispatchQueue.main.async {
                self?.setChatGPTFrontmost(isFrontmost)
            }
        }
        frontmostMonitor.start()
        installRolloutCallbacks(generation: observationGeneration)
        rolloutMonitor.start()

        sessionTimer = Timer.scheduledTimer(
            withTimeInterval: Self.sessionPollInterval,
            repeats: true
        ) { [weak self] _ in
            self?.handleTimerTick()
        }
        rolloutRescanTimer = Timer.scheduledTimer(
            withTimeInterval: Self.rolloutRescanInterval,
            repeats: true
        ) { [weak self] _ in
            guard let self else { return }
            self.rolloutMonitor.rescan()
            self.checkSharedAuthFileChangeIfNeeded()
            if self.recomputeSessionAuthDrift() {
                self.render()
            }
        }

        let startupNow = nowProvider()
        lastObservedAuthFileFingerprint = activeAuthReader.authFileFingerprint()
        refreshDiskAuthIdentityIfNeeded(now: startupNow, recordTransition: false)
        recomputeSessionAuthDrift(now: startupNow)
        refreshUsage()
        pollSessions()
        render(now: startupNow)
    }

    /// Re-points session monitoring at the active account's Codex home after a
    /// successful account switch. The old monitor and its cached titles are
    /// discarded so no conversation from the previous account can leak into
    /// the notch.
    func reloadCodexHome() {
        guard started else { return }
        let generation = UUID()
        sessionObservationGeneration = generation
        initialSessionScanComplete = false
        threadTitles.removeAll()
        lastTitleRefreshAt = nil
        rolloutMonitor.stop()

        let home = accountsService?.activeHomeURL ?? authReader.rootDirectory
        threadTitleReader = CodexThreadTitleReader(codexHomeURL: home)
        if !hasCustomDesktopStateReader {
            desktopStateReader = CodexDesktopStateReader(codexHomeURL: home)
        }
        rolloutMonitor = RolloutActivityMonitor(
            rootURL: home.appendingPathComponent("sessions", isDirectory: true),
            store: sessionStore
        )
        usageTask?.cancel()
        usageRequestID = nil
        usageCredentials = nil
        let reloadNow = nowProvider()
        let authFingerprint = activeAuthReader.authFileFingerprint()
        lastObservedAuthFileFingerprint = authFingerprint
        cachedDiskAuthFingerprint = nil
        cachedDiskIdentity = nil
        observedDiskIdentityChangedAt = nil
        processAccountBinding = nil
        refreshDiskAuthIdentityIfNeeded(now: reloadNow, recordTransition: false)
        latestRolloutRateLimit = nil
        latestDesktopRolloutRateLimit = nil
        sessionAuthDrift = nil
        recomputeSessionAuthDrift(now: reloadNow)
        resetTask?.cancel()
        resetController = nil
        usage = accountsService?.activeAccount?.quota?.previewUsageSnapshot(preservingResetCreditsFrom: nil)
        Task { await sessionStore.reset() }
        installRolloutCallbacks(generation: generation)
        rolloutMonitor.start()
        pollSessions()
        refreshUsage()
        render(now: reloadNow)
    }

    private func installRolloutCallbacks(generation: UUID) {
        rolloutMonitor.onChange = { [weak self] in
            guard let self, self.started else { return }
            self.pollSessions()
        }
        rolloutMonitor.onInitialScanCompleted = { [weak self] snapshot in
            guard let self, self.started,
                  self.sessionObservationGeneration == generation else { return }
            self.lastAppliedSnapshotSequence = self.snapshotRequestSequence
            self.initialSessionScanComplete = true
            self.completionFeedback.observe(snapshot, initialScanComplete: true, now: self.nowProvider())
            self.pollSessions()
        }
    }

    private func configureSurface(_ window: NotchWindowController, model: NotchViewModel) {
        model.onOpenThread = { [weak self] threadID in
            self?.openThread(threadID)
        }
        model.onActivateChatGPT = { [weak self] in
            self?.activateChatGPT()
        }
        model.onHoverChanged = { [weak self, weak window] hovered in
            guard let window else { return }
            self?.setHovered(hovered, on: window)
        }
        model.accountsService = accountsService
        model.onResetScheduleExpandedChanged = { [weak self] isExpanded in
            self?.setResetScheduleExpanded(isExpanded)
        }
        model.onUseResetCredit = { [weak self] credit in
            Task { @MainActor [weak self] in self?.useResetCredit(credit) }
        }
        model.onAccountDrawerExpandedChanged = { [weak self] isExpanded in
            self?.setAccountDrawerExpanded(isExpanded)
        }
        model.onAccountPickerFilterChanged = { [weak self] filter in
            self?.setAccountPickerFilter(filter)
        }
        model.onAccountCardConfirmationChanged = { [weak self] confirmation in
            self?.setAccountCardConfirmation(confirmation, fromMenu: false)
        }
        model.onRequestMenuAccountCardConfirmation = { [weak self] confirmation in
            self?.setAccountCardConfirmation(confirmation, fromMenu: true)
        }
        model.onConfirmAccountSwitch = { [weak self] id in
            self?.confirmAccountSwitch(id)
        }
        model.onConfirmAccountDelete = { [weak self] id in
            self?.confirmAccountDelete(id)
        }
        model.onRefreshAllAccountQuotas = { [weak self] in
            self?.refreshAllAccountQuotas()
        }
        model.onRefreshSingleAccountQuota = { [weak self] id in
            self?.refreshSingleAccountQuota(id)
        }
        model.onAddAccountByBrowserLogin = { [weak self] in
            self?.addAccountByBrowserLogin()
        }
        model.onAdoptLocalAccountLogin = { [weak self] in
            self?.adoptLocalAccountLogin()
        }
        model.onImportAccountAuthFile = { [weak self] in
            self?.importAccountAuthFile()
        }
        model.onOpenAccountSettings = { [weak self] accountID in
            self?.openAccountSettings(editingAccountID: accountID)
        }
        model.onDismissAccountSwitchError = { [weak self] in
            self?.dismissAccountSwitchError()
        }
        model.onDismissAccountDrawerNotice = { [weak self] in
            self?.dismissAccountDrawerNotice()
        }
        model.onRelaunchCodexForAuthDrift = { [weak self] in
            self?.relaunchCodexForAuthDrift()
        }

        window.onOpenThread = model.onOpenThread
        window.onActivateChatGPT = model.onActivateChatGPT
        window.setRootView(NotchView(model: model))
    }

    func stop() {
        guard started else { return }
        started = false
        initialSessionScanComplete = false
        completionFeedback = CompletionFeedbackTracker()

        sessionTimer?.invalidate()
        sessionTimer = nil
        rolloutRescanTimer?.invalidate()
        rolloutRescanTimer = nil
        usageTask?.cancel()
        usageTask = nil
        usageRequestID = nil
        lastObservedAuthFileFingerprint = nil
        cachedDiskAuthFingerprint = nil
        cachedDiskIdentity = nil
        observedDiskIdentityChangedAt = nil
        processAccountBinding = nil
        latestRolloutRateLimit = nil
        latestDesktopRolloutRateLimit = nil
        sessionAuthDrift = nil
        standaloneDriftRelaunchInFlight = false
        resetTask?.cancel()
        resetTask = nil
        resetDialogs.dismiss()
        viewModel.isAwaitingResetConfirmation = false
        viewModel.isUsingResetCredit = false
        hoverExpandWorkItem?.cancel()
        hoverExpandWorkItem = nil
        hoverCollapseWorkItem?.cancel()
        hoverCollapseWorkItem = nil
        accountDrawerNoticeDismissTask?.cancel()
        accountDrawerNoticeDismissTask = nil
        visibilityShortcut = nil
        stopObservingPreferenceChanges()
        stopObservingMenuTracking()
        accountsCancellables.removeAll()
        isPointerInside = false
        isHovered = false
        isMenuTracking = false
        pendingMenuGraceDelay = nil
        isResetScheduleExpanded = false
        isAccountDrawerExpanded = false
        accountCardConfirmation = nil
        accountDrawerNotice = nil
        allViewModels.filter { $0.hoveredAccountID != nil }.forEach { $0.hoveredAccountID = nil }

        frontmostMonitor.stop()
        rolloutMonitor.stop()
        viewModel.update(
            state: .hidden,
            now: nowProvider(),
            animationsEnabled: animationsEnabled
        )
        windowController.hideNotchPanel()
        additionalSurfaces.values.forEach { $0.window.hideNotchPanel() }
        additionalSurfaces.removeAll()
        primaryDisplayID = nil
        hoveredWindow = nil
    }

    deinit {
        sessionTimer?.invalidate()
        rolloutRescanTimer?.invalidate()
        usageTask?.cancel()
        resetTask?.cancel()
        hoverExpandWorkItem?.cancel()
        hoverCollapseWorkItem?.cancel()
        accountDrawerNoticeDismissTask?.cancel()
        visibilityShortcut = nil
        accountsCancellables.removeAll()
        stopObservingPreferenceChanges()
        stopObservingMenuTracking()
        frontmostMonitor.stop()
        rolloutMonitor.stop()
    }

    private func handleTimerTick() {
        let now = nowProvider()
        if completionFeedback.expire(now: now) { render(now: now) }
        pollSessions()
        if now.timeIntervalSince(lastUsageRequestAt ?? .distantPast) >= Self.usageRefreshInterval {
            refreshUsage()
        }
    }

    private func pollSessions() {
        snapshotRequestSequence += 1
        let sequence = snapshotRequestSequence
        let observationGeneration = sessionObservationGeneration
        let store = sessionStore
        let now = nowProvider()
        Task {
            let snapshot = await store.snapshot(now: now)
            await MainActor.run { [weak self] in
                guard let self, self.started,
                      self.sessionObservationGeneration == observationGeneration,
                      sequence > self.lastAppliedSnapshotSequence else { return }
                self.lastAppliedSnapshotSequence = sequence
                self.apply(snapshot: snapshot, now: now)
            }
        }
    }

    private func apply(snapshot: ActiveSessionStoreSnapshot, now: Date) {
        guard started else { return }
        let feedbackChanged = completionFeedback.observe(
            snapshot, initialScanComplete: initialSessionScanComplete, now: now
        )
        guard snapshot != lastSessionSnapshot else {
            allViewModels.forEach { $0.updateClock(now: now) }
            refreshTitlesIfNeeded(now: now)
            if feedbackChanged { render(now: now) }
            return
        }

        let sessionsChanged = snapshot.activeSessions != lastSessionSnapshot?.activeSessions
            || snapshot.recentCompletions != lastSessionSnapshot?.recentCompletions
        let rateLimitChanged = snapshot.latestRateLimit != lastSessionSnapshot?.latestRateLimit
            || snapshot.latestDesktopRateLimit != lastSessionSnapshot?.latestDesktopRateLimit
        lastSessionSnapshot = snapshot
        latestRolloutRateLimit = snapshot.latestRateLimit
        latestDesktopRolloutRateLimit = snapshot.latestDesktopRateLimit
        let driftChanged = recomputeSessionAuthDrift(now: now)
        guard sessionsChanged || driftChanged || rateLimitChanged || feedbackChanged else {
            allViewModels.forEach { $0.updateClock(now: now) }
            refreshTitlesIfNeeded(now: now)
            return
        }
        let hadActiveSessions = !activeSessions.isEmpty
        activeSessions = snapshot.activeSessions.map {
            $0.withTitle(threadTitles[$0.threadID])
        }
        if hadActiveSessions, activeSessions.isEmpty {
            resetHoverState()
        }
        recentCompletions = snapshot.recentCompletions.map { completion in
            CompletedSession(
                session: completion.session.withTitle(threadTitles[completion.session.threadID]),
                completedAt: completion.completedAt
            )
        }
        refreshTitlesIfNeeded(now: now)
        render(now: now)
    }

    private func refreshTitlesIfNeeded(now: Date) {
        guard !titleRefreshInFlight,
              now.timeIntervalSince(lastTitleRefreshAt ?? .distantPast) >= Self.titleRefreshInterval else {
            return
        }

        let threadIDs = visibleThreadIDs
        guard !threadIDs.isEmpty else { return }

        titleRefreshInFlight = true
        lastTitleRefreshAt = now
        let reader = threadTitleReader
        titleReadQueue.async { [weak self] in
            let titles = reader.titles(for: threadIDs)
            DispatchQueue.main.async {
                guard let self else { return }
                self.titleRefreshInFlight = false
                guard self.started else { return }
                self.applyResolvedTitles(titles)
            }
        }
    }

    private var visibleThreadIDs: [String] {
        Array(
            Set(
                activeSessions.map(\.threadID)
                    + recentCompletions.map(\.session.threadID)
            )
        ).sorted()
    }

    private func applyResolvedTitles(_ titles: [String: String]) {
        let visibleIDs = Set(visibleThreadIDs)
        // This is a full lookup for the visible set. Drop names rejected by the
        // reader so unavailable/invalid metadata returns to the project label.
        let resolvedTitles = titles.filter { visibleIDs.contains($0.key) }
        guard resolvedTitles != threadTitles else { return }
        threadTitles = resolvedTitles

        let resolvedActiveSessions = activeSessions.map {
            $0.withTitle(threadTitles[$0.threadID])
        }
        let resolvedRecentCompletions = recentCompletions.map { completion in
            CompletedSession(
                session: completion.session.withTitle(threadTitles[completion.session.threadID]),
                completedAt: completion.completedAt
            )
        }
        guard resolvedActiveSessions != activeSessions
            || resolvedRecentCompletions != recentCompletions else {
            return
        }
        activeSessions = resolvedActiveSessions
        recentCompletions = resolvedRecentCompletions
        render()
    }

    private var activeAuthReader: CodexAuthReader {
        accountsService?.activeHomeURL.map { CodexAuthReader(codexHome: $0) } ?? authReader
    }

    private var effectiveUsage: UsageSnapshot? {
        EffectiveUsageResolver.resolve(
            apiUsage: usage,
            latestRollout: latestRolloutRateLimit,
            drift: sessionAuthDrift,
            lastIdentityChangeAt: observedDiskIdentityChangedAt
        )
    }

    private func refreshDiskAuthIdentityIfNeeded(now: Date, recordTransition: Bool) {
        let fingerprint = activeAuthReader.authFileFingerprint()
        guard fingerprint != cachedDiskAuthFingerprint else { return }
        let previousIdentity = cachedDiskIdentity
        cachedDiskAuthFingerprint = fingerprint
        let parsedIdentity = (try? Data(contentsOf: activeAuthReader.authFileURL))
            .flatMap { try? AccountIdentityParser.parse($0) }
        cachedDiskIdentity = parsedIdentity

        if recordTransition {
            if let previousIdentity, let parsedIdentity {
                if !previousIdentity.matches(parsedIdentity) {
                    observedDiskIdentityChangedAt = max(now, fingerprint?.modifiedAt ?? now)
                }
            } else if previousIdentity == nil, parsedIdentity != nil {
                observedDiskIdentityChangedAt = max(now, fingerprint?.modifiedAt ?? now)
            } else if parsedIdentity == nil {
                observedDiskIdentityChangedAt = nil
            }
        }
    }

    private func resolvedDiskAccount(for diskIdentity: AccountIdentity?) -> AccountProfile? {
        guard let accountsService else { return nil }
        guard let diskIdentity else { return accountsService.activeAccount }
        let profiles = accountsService.accounts
        let identities = accountsService.accountIdentities

        if let ownerHash = diskIdentity.ownerHash {
            let matches = profiles.filter { identities[$0.id]?.ownerHash == ownerHash }
            if matches.count == 1 {
                return matches[0]
            }
        }
        if let accountID = diskIdentity.accountIdentifier, !accountID.isEmpty {
            if let matched = profiles.first(where: {
                $0.accountIdentifier == accountID || identities[$0.id]?.accountIdentifier == accountID
            }) {
                return matched
            }
            return nil
        }
        if let email = diskIdentity.email, !email.isEmpty {
            return profiles.first {
                $0.email?.caseInsensitiveCompare(email) == .orderedSame
            }
        }
        return profiles.first { $0.fingerprint == diskIdentity.fingerprint }
    }

    private func checkSharedAuthFileChangeIfNeeded() {
        guard started, !viewModel.isUsingResetCredit else { return }
        let current = activeAuthReader.authFileFingerprint()
        guard current != lastObservedAuthFileFingerprint else { return }
        let now = nowProvider()
        lastObservedAuthFileFingerprint = current
        refreshDiskAuthIdentityIfNeeded(now: now, recordTransition: true)
        if recomputeSessionAuthDrift(now: now) {
            render(now: now)
        }
        refreshUsage()
    }

    @discardableResult
    private func recomputeSessionAuthDrift(now: Date? = nil) -> Bool {
        let checkNow = now ?? nowProvider()
        refreshDiskAuthIdentityIfNeeded(now: checkNow, recordTransition: true)
        let effectiveAuthChangedAt = [
            cachedDiskAuthFingerprint?.modifiedAt,
            observedDiskIdentityChangedAt
        ].compactMap { $0 }.max()

        let resolution = SessionAuthDriftResolver.resolve(
            runningProcess: runningCodexProcessProvider(),
            diskIdentity: cachedDiskIdentity,
            effectiveAuthChangedAt: effectiveAuthChangedAt,
            diskAccount: resolvedDiskAccount(for: cachedDiskIdentity),
            desktopSnapshot: desktopStateReader.readSnapshot(),
            previousProcessBinding: processAccountBinding,
            accounts: accountsService?.accounts ?? [],
            accountIdentities: accountsService?.accountIdentities ?? [:],
            latestDesktopRollout: latestDesktopRolloutRateLimit,
            now: checkNow
        )
        processAccountBinding = resolution.updatedProcessBinding
        let changed = sessionAuthDrift != resolution.drift
        sessionAuthDrift = resolution.drift
        return changed
    }

    private func refreshUsage() {
        guard !viewModel.isUsingResetCredit else { return }
        let requestID = UUID()
        usageRequestID = requestID
        lastUsageRequestAt = nowProvider()
        usageTask?.cancel()

        let reader = activeAuthReader
        let urlSession = self.urlSession
        let endpoint = usageEndpoint
        let accountsService = self.accountsService
        usageTask = Task { [weak self] in
            var readCredentials: CodexCredentials?
            var authFingerprint = reader.authFileFingerprint()
            do {
                let credentials = try reader.read()
                readCredentials = credentials
                let snapshot: UsageSnapshot
                do {
                    snapshot = try await CodexUsageClient(
                        credentials: credentials,
                        session: urlSession,
                        endpoint: endpoint
                    ).fetch()
                } catch CodexUsageError.reauthenticationRequired {
                    guard let accountsService else {
                        throw CodexUsageError.reauthenticationRequired
                    }
                    let recovery = await accountsService.recoverSharedAuthAfterUnauthorized(
                        failedCredentials: credentials,
                        previousFingerprint: authFingerprint
                    )
                    switch recovery {
                    case let .retryWithUpdatedCredentials(updatedCredentials, updatedFingerprint):
                        readCredentials = updatedCredentials
                        authFingerprint = updatedFingerprint
                        snapshot = try await CodexUsageClient(
                            credentials: updatedCredentials,
                            session: urlSession,
                            endpoint: endpoint
                        ).fetch()
                    case .deferredToRunningCodex, .transientFailure:
                        guard !Task.isCancelled else { return }
                        let resolvedCredentials = readCredentials
                        let resolvedFingerprint = authFingerprint
                        await MainActor.run { [weak self] in
                            guard let self, self.usageRequestID == requestID else { return }
                            self.lastObservedAuthFileFingerprint = resolvedFingerprint
                            self.accountsService?.recordSharedAuthUsageTransientFailure(
                                credentials: resolvedCredentials
                            )
                            self.recomputeSessionAuthDrift()
                            self.render()
                        }
                        return
                    case .reauthRequired:
                        throw CodexUsageError.reauthenticationRequired
                    }
                }
                guard !Task.isCancelled else { return }
                let finalCredentials = readCredentials ?? credentials
                let finalFingerprint = authFingerprint
                await MainActor.run { [weak self] in
                    guard let self, self.usageRequestID == requestID else { return }
                    self.usage = snapshot
                    self.usageCredentials = finalCredentials
                    self.lastObservedAuthFileFingerprint = finalFingerprint
                    self.accountsService?.recordSharedAuthUsageSuccess(
                        credentials: finalCredentials,
                        snapshot: snapshot
                    )
                    self.recomputeSessionAuthDrift()
                    self.render()
                }
            } catch {
                guard !Task.isCancelled else { return }
                let resolvedCredentials = readCredentials
                let resolvedFingerprint = authFingerprint
                await MainActor.run { [weak self] in
                    guard let self, self.usageRequestID == requestID else { return }
                    self.lastObservedAuthFileFingerprint = resolvedFingerprint
                    self.accountsService?.recordSharedAuthUsageFailure(
                        credentials: resolvedCredentials,
                        error: error
                    )
                    // Keep the last successful snapshot. A transient usage failure
                    // must not hide an otherwise valid session indicator.
                    self.recomputeSessionAuthDrift()
                    self.render()
                }
            }
        }
    }

    @MainActor
    private func useResetCredit(_ credit: ResetCredit) {
        guard started else { return }
        if resetDialogs.isPresenting {
            resetDialogs.bringToFront()
            return
        }
        guard !viewModel.isUsingResetCredit,
              sessionAuthDrift == nil,
              credit.canRedeem(at: nowProvider()),
              usage?.resetCredits.contains(credit) == true,
              let expectedCredentials = usageCredentials else { return }

        // Confirmation is a nonblocking native window; hover and clock updates
        // keep running, and no request is submitted before its explicit action.
        viewModel.isUsingResetCredit = true
        viewModel.isAwaitingResetConfirmation = true
        usageTask?.cancel()
        usageRequestID = nil
        resetHoverState()
        render()
        let language = AppLanguage.fromStoredValue(userDefaults.string(forKey: AppLanguage.storageKey))
        resetDialogs.confirm(language: language) { [weak self] confirmed in
            guard let self else { return }
            self.viewModel.isAwaitingResetConfirmation = false
            guard self.started, confirmed else {
                self.viewModel.isUsingResetCredit = false
                if self.started { self.refreshUsage() }
                return
            }
            self.submitResetCredit(credit, expectedCredentials: expectedCredentials, language: language)
        }
    }

    @MainActor
    private func submitResetCredit(
        _ credit: ResetCredit,
        expectedCredentials: CodexCredentials,
        language: AppLanguage
    ) {
        let reader = activeAuthReader
        let session = urlSession
        let endpoint = usageEndpoint
        if resetController == nil {
            resetController = ResetCreditRedemptionController(
                readCredentials: { try reader.read() },
                fetchCredits: { credentials in
                    try await CodexUsageClient(credentials: credentials, session: session, endpoint: endpoint)
                        .fetchResetCredits().availableCredits
                },
                consume: { credentials, creditID, key in
                    try await CodexUsageClient(credentials: credentials, session: session, endpoint: endpoint)
                        .consumeResetCredit(creditID: creditID, idempotencyKey: key)
                },
                now: nowProvider
            )
        }
        guard let controller = resetController else { return }
        resetTask = Task { @MainActor [weak self] in
            let result: Result<ResetCreditConsumptionOutcome, Error>
            do {
                result = .success(try await controller.redeem(credit, expectedCredentials: expectedCredentials))
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, let self, self.started else { return }
            // Keep polling paused until the post-action read completes. Never
            // fabricate 100% or decrement a count from the POST response alone.
            var refreshed = false
            do {
                let credentials = try reader.read()
                guard ResetCreditRedemptionController.sameAccount(credentials, expectedCredentials) else {
                    throw ResetCreditRedemptionError.accountChanged
                }
                let snapshot = try await CodexUsageClient(
                    credentials: credentials, session: session, endpoint: endpoint
                ).fetch(requireResetCredits: true)
                try Task.checkCancellation()
                guard ResetCreditRedemptionController.sameAccount(credentials, try reader.read()) else {
                    throw ResetCreditRedemptionError.accountChanged
                }
                let authFingerprint = reader.authFileFingerprint()
                self.usage = snapshot
                self.usageCredentials = credentials
                self.lastObservedAuthFileFingerprint = authFingerprint
                self.lastUsageRequestAt = self.nowProvider()
                self.recomputeSessionAuthDrift()
                refreshed = true
            } catch { /* The result dialog explicitly reports a failed refresh. */ }
            guard !Task.isCancelled, self.started else { return }
            self.viewModel.isUsingResetCredit = false
            self.resetTask = nil
            self.render()
            self.resetDialogs.showResult(
                message: ResetCreditFeedback.message(result, refreshed: refreshed, language: language),
                language: language
            )
        }
    }

    private func setChatGPTFrontmost(_ isFrontmost: Bool) {
        let frontmostStateChanged = isChatGPTFrontmost != isFrontmost
        if isChatGPTFrontmost != isFrontmost {
            isChatGPTFrontmost = isFrontmost
            if isFrontmost {
                recomputeSessionAuthDrift()
                refreshUsage()
            }
        }
        if frontmostStateChanged {
            render()
        }
        // The monitor calls this for every app switch, including transitions
        // between two non-Codex apps that both map to `false`.
        for window in [windowController] + additionalSurfaces.values.map(\.window) {
            window.reassertNotchPanelAfterApplicationSwitch(
                displayIsEnabled: runtimePreferences.notchDisplayEnabled
            )
        }
    }

    private func toggleNotchDisplay() {
        userDefaults.set(
            NotchDisplayPreference.toggledValue(
                for: runtimePreferences.notchDisplayEnabled
            ),
            forKey: NotchDisplayPreference.storageKey
        )
    }

    private func setHovered(_ hovered: Bool, on window: NotchWindowController) {
        guard started else { return }
        if hovered, hoveredWindow !== window {
            guard window === windowController || additionalSurfaces.values.contains(where: { $0.window === window }) else {
                return
            }
            resetHoverState()
            hoveredWindow = window
        }
        guard hoveredWindow === window, isPointerInside != hovered else { return }
        isPointerInside = hovered

        // Prepare the hover canvas before publishing the small shell response.
        // Reentry during a card transition keeps its accepted curve intact.
        if !isHovered && runtimePreferences.notchDisplayEnabled && !window.isCardTransitionInFlight {
            render()
        }

        if hovered {
            hoverCollapseWorkItem?.cancel()
            hoverCollapseWorkItem = nil
            pendingMenuGraceDelay = nil
            checkSharedAuthFileChangeIfNeeded()
            if recomputeSessionAuthDrift() {
                render()
            }

            guard !isHovered, hoverExpandWorkItem == nil else { return }
            let workItem = DispatchWorkItem { [weak self] in
                guard let self else { return }
                self.hoverExpandWorkItem = nil
                guard self.started, self.isPointerInside, !self.isHovered else { return }
                self.isHovered = true
                self.render()
            }
            hoverExpandWorkItem = workItem
            DispatchQueue.main.asyncAfter(
                deadline: .now() + Self.hoverExpandDelay,
                execute: workItem
            )
            return
        }

        hoverExpandWorkItem?.cancel()
        hoverExpandWorkItem = nil
        guard isHovered, !isMenuTracking else { return }
        scheduleHoverCollapse(after: Self.hoverCollapseDelay, recheckPointerBeforeCollapse: false)
    }

    private func scheduleHoverCollapse(
        after delay: TimeInterval,
        recheckPointerBeforeCollapse: Bool
    ) {
        hoverCollapseWorkItem?.cancel()
        let workItem = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.hoverCollapseWorkItem = nil
            guard self.isHovered, !self.isPointerInside, !self.isMenuTracking else { return }
            if recheckPointerBeforeCollapse,
               self.hoveredWindow?.containsScreenPoint(self.screenMouseLocationProvider()) == true {
                self.isPointerInside = true
                return
            }
            self.resetHoverState()
            self.render()
        }
        hoverCollapseWorkItem = workItem
        DispatchQueue.main.asyncAfter(
            deadline: .now() + delay,
            execute: workItem
        )
    }

    private func observeMenuTracking() {
        guard menuBeginObserver == nil, menuEndObserver == nil else { return }
        // Use `queue: nil` so tracking notifications run synchronously during
        // `NSEventTrackingRunLoopMode` instead of being deferred until after
        // the menu closes.
        menuBeginObserver = notificationCenter.addObserver(
            forName: NSMenu.didBeginTrackingNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                self?.handleMenuDidBeginTracking()
            } else {
                DispatchQueue.main.async { self?.handleMenuDidBeginTracking() }
            }
        }
        menuEndObserver = notificationCenter.addObserver(
            forName: NSMenu.didEndTrackingNotification,
            object: nil,
            queue: nil
        ) { [weak self] _ in
            if Thread.isMainThread {
                self?.handleMenuDidEndTracking()
            } else {
                DispatchQueue.main.async { self?.handleMenuDidEndTracking() }
            }
        }
    }

    private func stopObservingMenuTracking() {
        if let menuBeginObserver {
            notificationCenter.removeObserver(menuBeginObserver)
        }
        if let menuEndObserver {
            notificationCenter.removeObserver(menuEndObserver)
        }
        menuBeginObserver = nil
        menuEndObserver = nil
    }

    private func handleMenuDidBeginTracking() {
        guard started, isHovered else { return }
        isMenuTracking = true
        pendingMenuGraceDelay = nil
        hoverCollapseWorkItem?.cancel()
        hoverCollapseWorkItem = nil
    }

    private func handleMenuDidEndTracking() {
        guard isMenuTracking else { return }
        isMenuTracking = false
        let graceDelay = pendingMenuGraceDelay
        pendingMenuGraceDelay = nil
        guard started, isHovered else { return }

        if hoveredWindow?.containsScreenPoint(screenMouseLocationProvider()) == true {
            isPointerInside = true
            hoverCollapseWorkItem?.cancel()
            hoverCollapseWorkItem = nil
        } else {
            isPointerInside = false
            scheduleHoverCollapse(
                after: graceDelay ?? Self.hoverCollapseDelay,
                recheckPointerBeforeCollapse: true
            )
        }
    }

    private func keepNotchAliveAfterMenuAction(graceDelay: TimeInterval) {
        guard started, isHovered else { return }
        hoverCollapseWorkItem?.cancel()
        hoverCollapseWorkItem = nil
        if isMenuTracking {
            pendingMenuGraceDelay = max(pendingMenuGraceDelay ?? 0, graceDelay)
            return
        }
        if hoveredWindow?.containsScreenPoint(screenMouseLocationProvider()) == true {
            isPointerInside = true
        } else {
            isPointerInside = false
            scheduleHoverCollapse(after: graceDelay, recheckPointerBeforeCollapse: true)
        }
    }

    private func resetHoverState() {
        hoveredWindow = nil
        hoverExpandWorkItem?.cancel()
        hoverExpandWorkItem = nil
        hoverCollapseWorkItem?.cancel()
        hoverCollapseWorkItem = nil
        isMenuTracking = false
        pendingMenuGraceDelay = nil
        isPointerInside = false
        isHovered = false
        isResetScheduleExpanded = false
        clearAccountDrawerInteractionState()
    }

    private func clearAccountDrawerInteractionState() {
        isAccountDrawerExpanded = false
        accountCardConfirmation = nil
        allViewModels.filter { $0.hoveredAccountID != nil }.forEach { $0.hoveredAccountID = nil }
    }

    private func setResetScheduleExpanded(_ isExpanded: Bool) {
        guard isHovered, isPointerInside,
              isResetScheduleExpanded != isExpanded else {
            return
        }
        isResetScheduleExpanded = isExpanded
        render()
    }

    private func setAccountDrawerExpanded(_ isExpanded: Bool) {
        guard started, isHovered, isPointerInside,
              isAccountDrawerExpanded != isExpanded else {
            return
        }
        isAccountDrawerExpanded = isExpanded
        if !isExpanded {
            accountCardConfirmation = nil
            allViewModels.filter { $0.hoveredAccountID != nil }.forEach { $0.hoveredAccountID = nil }
        } else if let accountsService {
            Task { @MainActor [weak accountsService] in
                await accountsService?.refreshStaleQuotas(ttl: 120)
            }
        }
        render()
    }

    private func setAccountPickerFilter(_ filter: AccountPickerFilter) {
        guard accountPickerFilter != filter else { return }
        accountPickerFilter = filter
        filter.save(to: userDefaults)
        if let accountCardConfirmation, let accountsService {
            let pickerSnapshot = AccountPickerLogic.snapshot(
                accounts: accountsService.accounts,
                activeAccountID: accountsService.activeAccountID,
                filter: filter
            )
            if !accountCardConfirmation.applies(
                toDisplayedAccounts: pickerSnapshot.displayedAccounts,
                activeAccountID: accountsService.activeAccountID
            ) {
                self.accountCardConfirmation = nil
            }
        }
        render()
    }

    private func setAccountCardConfirmation(
        _ confirmation: AccountCardConfirmation?,
        fromMenu: Bool
    ) {
        guard started, isHovered else { return }
        if fromMenu, confirmation != nil {
            keepNotchAliveAfterMenuAction(graceDelay: Self.menuConfirmationGraceDelay)
        }
        guard accountCardConfirmation != confirmation else { return }
        accountCardConfirmation = confirmation
        render()
    }

    private var currentLanguage: AppLanguage {
        AppLanguage.fromStoredValue(
            userDefaults.string(forKey: AppLanguage.storageKey)
        )
    }

    private func confirmAccountSwitch(_ id: UUID) {
        guard started, let accountsService else { return }
        let language = currentLanguage
        clearAccountDrawerInteractionState()
        Task { @MainActor [weak self, weak accountsService] in
            if accountsService?.lastFailedActionWasSharedRelaunch == true {
                self?.relaunchCodexForAuthDrift()
                return
            }
            accountsService?.beginSwitch(to: id, language: language)
            self?.render()
        }
    }

    private func relaunchCodexForAuthDrift() {
        guard started else { return }
        let language = currentLanguage
        clearAccountDrawerInteractionState()

        if let accountsService {
            guard !accountsService.switchPhase.isSwitching else { return }
            let sourceIdentity = sessionAuthDrift?.liveAccountID
                .flatMap { accountsService.accountIdentities[$0] }
                ?? processAccountBinding?.identity
            Task { @MainActor [weak self, weak accountsService] in
                accountsService?.beginRelaunchForSharedAuth(
                    sourceIdentity: sourceIdentity,
                    language: language
                )
                self?.render()
            }
            return
        }

        guard !standaloneDriftRelaunchInFlight else { return }
        standaloneDriftRelaunchInFlight = true
        let launcher = standaloneCodexLauncher
        Task { @MainActor [weak self] in
            defer { self?.standaloneDriftRelaunchInFlight = false }
            try? await launcher.restartShared()
            guard let self, self.started else { return }
            self.recomputeSessionAuthDrift()
            self.refreshUsage()
            self.render()
        }
    }

    private func confirmAccountDelete(_ id: UUID) {
        guard started, let accountsService else { return }
        guard !accountsService.switchPhase.isSwitching else { return }
        let language = currentLanguage
        let label = accountsService.account(withID: id)?.shortLabel ?? ""
        accountCardConfirmation = nil
        for model in allViewModels where model.hoveredAccountID == id {
            model.hoveredAccountID = nil
        }
        do {
            try accountsService.delete(id)
            showAccountDrawerNotice(
                message: language.localized(
                    chinese: "已删除「\(label)」的本地凭据",
                    english: "Removed credentials for \(label)"
                ),
                isError: false
            )
        } catch {
            showAccountDrawerNotice(
                message: AccountsService.sanitizedQuickActionErrorMessage(
                    for: error,
                    language: language
                ),
                isError: true
            )
        }
    }

    private func refreshAllAccountQuotas() {
        guard started, let accountsService else { return }
        Task { @MainActor [weak accountsService] in
            await accountsService?.refreshAllQuotas()
        }
    }

    private func refreshSingleAccountQuota(_ id: UUID) {
        guard started, let accountsService else { return }
        guard !accountsService.switchPhase.isSwitching else { return }
        keepNotchAliveAfterMenuAction(graceDelay: Self.menuActionGraceDelay)
        let language = currentLanguage
        Task { @MainActor [weak self, weak accountsService] in
            guard let accountsService else { return }
            guard !accountsService.refreshingAccountIDs.contains(id) else { return }
            do {
                try await accountsService.refreshQuota(for: id)
            } catch {
                self?.showAccountDrawerNotice(
                    message: AccountsService.sanitizedQuickActionErrorMessage(
                        for: error,
                        language: language
                    ),
                    isError: true
                )
            }
        }
    }

    private func addAccountByBrowserLogin() {
        guard started, let accountsService else { return }
        let language = currentLanguage
        resetHoverState()
        render()
        presentBrowserLoginHandler(accountsService, language)
    }

    private func adoptLocalAccountLogin() {
        guard started, let accountsService else { return }
        let language = currentLanguage
        keepNotchAliveAfterMenuAction(graceDelay: Self.menuActionGraceDelay)
        Task { @MainActor [weak self, weak accountsService] in
            guard let self, let accountsService else { return }
            do {
                let profile = try accountsService.importCurrentCodexSession()
                self.showAccountDrawerNotice(
                    message: language.localized(
                        chinese: "已导入当前登录「\(profile.shortLabel)」",
                        english: "Adopted local login \(profile.shortLabel)"
                    ),
                    isError: false
                )
            } catch {
                self.showAccountDrawerNotice(
                    message: AccountsService.sanitizedQuickActionErrorMessage(
                        for: error,
                        language: language
                    ),
                    isError: true
                )
            }
        }
    }

    private func importAccountAuthFile() {
        guard started, let accountsService else { return }
        let language = currentLanguage
        resetHoverState()
        render()
        openAuthFilePanelHandler { [weak self, weak accountsService] url in
            guard let self, let accountsService, let url else { return }
            Task { @MainActor in
                self.importAccountAuthFile(at: url, using: accountsService, language: language)
            }
        }
    }

    @MainActor
    private func importAccountAuthFile(
        at url: URL,
        using accountsService: AccountsService,
        language: AppLanguage
    ) {
        do {
            let data = try Data(contentsOf: url)
            let profile = try accountsService.importSession(data)
            showAccountDrawerNotice(
                message: language.localized(
                    chinese: "已导入账号「\(profile.shortLabel)」",
                    english: "Imported account \(profile.shortLabel)"
                ),
                isError: false,
                autoDismissAfter: 4.0
            )
            Task { @MainActor [weak accountsService] in
                try? await accountsService?.refreshQuota(for: profile.id)
            }
        } catch {
            showAccountDrawerNotice(
                message: AccountsService.sanitizedQuickActionErrorMessage(
                    for: error,
                    language: language
                ),
                isError: true
            )
        }
    }

    private func openAccountSettings(editingAccountID: UUID?) {
        guard started else { return }
        resetHoverState()
        render()
        openSettingsHandler(.accounts, editingAccountID)
    }

    private func showAccountDrawerNotice(
        message: String,
        isError: Bool,
        autoDismissAfter delay: TimeInterval = NotchRuntimeCoordinator.accountNoticeAutoDismissDelay
    ) {
        accountDrawerNoticeDismissTask?.cancel()
        accountDrawerNoticeDismissTask = nil
        let notice = AccountDrawerNotice(message: message, isError: isError)
        accountDrawerNotice = notice
        render()
        if !isError {
            accountDrawerNoticeDismissTask = Task { @MainActor [weak self] in
                try? await Task.sleep(for: .seconds(delay))
                guard !Task.isCancelled, let self, self.accountDrawerNotice?.id == notice.id else { return }
                self.accountDrawerNotice = nil
                self.render()
            }
        }
    }

    private func dismissAccountDrawerNotice() {
        accountDrawerNoticeDismissTask?.cancel()
        accountDrawerNoticeDismissTask = nil
        guard accountDrawerNotice != nil else { return }
        accountDrawerNotice = nil
        render()
    }

    private func dismissAccountSwitchError() {
        guard let accountsService else { return }
        Task { @MainActor [weak self, weak accountsService] in
            accountsService?.dismissSwitchError()
            self?.render()
        }
    }

    private func observeAccountsService() {
        accountsCancellables.removeAll()
        guard let accountsService else { return }

        Publishers.MergeMany([
            accountsService.$accounts.map { _ in () }.eraseToAnyPublisher(),
            accountsService.$activeAccountID.map { _ in () }.eraseToAnyPublisher(),
            accountsService.$switchPhase.map { _ in () }.eraseToAnyPublisher(),
            accountsService.$failedQuotaAccountIDs.map { _ in () }.eraseToAnyPublisher()
        ])
        .receive(on: DispatchQueue.main)
        .sink { [weak self] _ in
            self?.allViewModels.forEach { $0.bumpAccountsRevision() }
            self?.scheduleRenderForAccountChange()
        }
        .store(in: &accountsCancellables)

        observeAccountHover(viewModel).store(in: &accountsCancellables)
    }

    private func observeAccountHover(_ model: NotchViewModel) -> AnyCancellable {
        model.$hoveredAccountID
            .removeDuplicates()
            .receive(on: DispatchQueue.main)
            .sink { [weak self] _ in
                guard let self, self.started, self.isAccountDrawerExpanded else { return }
                self.scheduleRenderForAccountChange()
            }
    }

    private func scheduleRenderForAccountChange() {
        guard started, !accountRenderScheduled else { return }
        accountRenderScheduled = true
        DispatchQueue.main.async { [weak self] in
            guard let self else { return }
            self.accountRenderScheduled = false
            guard self.started else { return }
            self.recomputeSessionAuthDrift()
            self.render()
        }
    }

    private func openThread(_ threadID: String) {
        _ = threadNavigator.open(threadID: threadID)
    }

    private func activateChatGPT() {
        _ = threadNavigator.activateCodex()
    }

    private var recentConversationLimit: RecentConversationLimit {
        runtimePreferences.recentConversationLimit
    }

    private var animationsEnabled: Bool {
        AppAnimationPreference.allowsMotion(
            animationsEnabled: runtimePreferences.animationsEnabled
        )
    }

    private var runtimePreferences: NotchRuntimePreferences {
        NotchRuntimePreferences.read(from: userDefaults)
    }

    private func observePreferenceChanges() {
        guard preferencesObserver == nil else { return }
        lastObservedPreferences = runtimePreferences
        preferencesObserver = NotificationCenter.default.addObserver(
            forName: UserDefaults.didChangeNotification,
            object: userDefaults,
            queue: .main
        ) { [weak self] _ in
            guard let self, self.started else { return }
            let preferences = self.runtimePreferences
            guard preferences != self.lastObservedPreferences else { return }
            self.lastObservedPreferences = preferences
            self.render()
        }
    }

    private func stopObservingPreferenceChanges() {
        if let preferencesObserver {
            NotificationCenter.default.removeObserver(preferencesObserver)
        }
        preferencesObserver = nil
        lastObservedPreferences = nil
    }

    private func expandedContentSize(
        for state: NotchPresentationState,
        isResetScheduleExpanded: Bool,
        accountLayout: AccountSectionLayoutInputs
    ) -> NSSize {
        guard case let .expanded(content) = state,
              !content.conversations.isEmpty else {
            return NotchExpandedLayout.taskContentSize(
                conversationCount: 2,
                isResetScheduleExpanded: isResetScheduleExpanded,
                resetCreditCount: resetCreditCount(in: state),
                hasFiveHourWindow: hasFiveHourWindow(in: state, accountLayout: accountLayout),
                accountCount: accountLayout.accountCount,
                isAccountDrawerExpanded: accountLayout.isDrawerExpanded,
                displayedAccountCount: accountLayout.displayedAccountCount,
                isConfirmingAccount: accountLayout.isConfirmingAccount,
                showsAccountStatusBanner: accountLayout.showsStatusBanner
            )
        }
        return NotchExpandedLayout.taskContentSize(
            conversationCount: content.conversations.count,
            isResetScheduleExpanded: isResetScheduleExpanded,
            resetCreditCount: content.usage?.resetCredits.count ?? 0,
            hasFiveHourWindow: hasFiveHourWindow(in: state, accountLayout: accountLayout),
            accountCount: accountLayout.accountCount,
            isAccountDrawerExpanded: accountLayout.isDrawerExpanded,
            displayedAccountCount: accountLayout.displayedAccountCount,
            isConfirmingAccount: accountLayout.isConfirmingAccount,
            showsAccountStatusBanner: accountLayout.showsStatusBanner
        )
    }

    private func quotaExpandedContentSize(
        for state: NotchPresentationState,
        isResetScheduleExpanded: Bool,
        accountLayout: AccountSectionLayoutInputs
    ) -> NSSize {
        NotchExpandedLayout.quotaContentSize(
            isResetScheduleExpanded: isResetScheduleExpanded,
            resetCreditCount: resetCreditCount(in: state),
            hasFiveHourWindow: hasFiveHourWindow(in: state, accountLayout: accountLayout),
            accountCount: accountLayout.accountCount,
            isAccountDrawerExpanded: accountLayout.isDrawerExpanded,
            displayedAccountCount: accountLayout.displayedAccountCount,
            isConfirmingAccount: accountLayout.isConfirmingAccount,
            showsAccountStatusBanner: accountLayout.showsStatusBanner
        )
    }

    private struct AccountSectionLayoutInputs {
        let accountCount: Int
        let isDrawerExpanded: Bool
        let displayedAccountCount: Int
        let isConfirmingAccount: Bool
        let showsStatusBanner: Bool
        let reservesFiveHourRow: Bool
    }

    private var currentAccountSectionLayout: AccountSectionLayoutInputs {
        guard let accountsService else {
            return AccountSectionLayoutInputs(
                accountCount: 0,
                isDrawerExpanded: false,
                displayedAccountCount: 0,
                isConfirmingAccount: false,
                showsStatusBanner: sessionAuthDrift != nil,
                reservesFiveHourRow: false
            )
        }
        let accounts = accountsService.accounts
        let accountCount = accounts.count
        let drawerExpanded = accountCount >= 1 && isAccountDrawerExpanded
        let snapshot = AccountPickerLogic.snapshot(
            accounts: accounts,
            activeAccountID: accountsService.activeAccountID,
            filter: accountPickerFilter
        )
        let isConfirming = drawerExpanded
            && (accountCardConfirmation?.applies(
                toDisplayedAccounts: snapshot.displayedAccounts,
                activeAccountID: accountsService.activeAccountID
            ) ?? false)
        let showsBanner: Bool
        switch accountsService.switchPhase {
        case .idle:
            showsBanner = accountDrawerNotice != nil || sessionAuthDrift != nil
        case .relaunching:
            showsBanner = true
        case .switching:
            showsBanner = accountCount >= 1
        case .failed:
            showsBanner = accountCount >= 1 || accountsService.lastFailedActionWasSharedRelaunch
        }
        let reservesFiveHourRow = false
        return AccountSectionLayoutInputs(
            accountCount: accountCount,
            isDrawerExpanded: drawerExpanded,
            displayedAccountCount: snapshot.displayedAccounts.count,
            isConfirmingAccount: isConfirming,
            showsStatusBanner: showsBanner,
            reservesFiveHourRow: reservesFiveHourRow
        )
    }

    private func resetCreditCount(in state: NotchPresentationState) -> Int {
        guard case let .expanded(content) = state else { return 0 }
        return content.usage?.resetCredits.count ?? 0
    }

    private func hasFiveHourWindow(
        in state: NotchPresentationState,
        accountLayout: AccountSectionLayoutInputs
    ) -> Bool {
        guard case let .expanded(content) = state else { return false }
        return content.usage?.fiveHourWindow != nil || accountLayout.reservesFiveHourRow
    }

    private func render(now: Date? = nil) {
        guard started else { return }
        let screens = screensProvider().compactMap { screen in
            Self.displayID(screen).map { (id: $0, screen: screen) }
        }
        let connectedIDs = Set(screens.map(\.id))
        let newPrimaryID = primaryDisplayID.flatMap { connectedIDs.contains($0) ? $0 : nil }
            ?? NotchScreenMetrics.preferredScreen().flatMap(Self.displayID).flatMap {
                connectedIDs.contains($0) ? $0 : nil
            }
            ?? screens.first?.id

        if primaryDisplayID != newPrimaryID {
            if hoveredWindow === windowController { resetHoverState() }
            primaryDisplayID = newPrimaryID
        }
        for id in Array(additionalSurfaces.keys) where !connectedIDs.contains(id) || id == newPrimaryID {
            guard let surface = additionalSurfaces.removeValue(forKey: id) else { continue }
            if hoveredWindow === surface.window { resetHoverState() }
            surface.window.hideNotchPanel()
        }
        guard newPrimaryID != nil else {
            windowController.hideNotchPanel()
            return
        }

        let renderDate = now ?? nowProvider()
        if !isHovered {
            isResetScheduleExpanded = false
            clearAccountDrawerInteractionState()
        }
        let feedback = completionFeedback.feedback.map {
            CompletedSession(session: $0.session.withTitle(threadTitles[$0.session.threadID]), completedAt: $0.completedAt)
        }
        for (id, screen) in screens {
            if id == newPrimaryID {
                renderSurface(windowController, model: viewModel, screen: screen, now: renderDate, feedback: feedback)
            } else {
                if additionalSurfaces[id] == nil {
                    let window = NotchWindowController()
                    let model = NotchViewModel()
                    configureSurface(window, model: model)
                    additionalSurfaces[id] = DisplaySurface(
                        window: window,
                        model: model,
                        accountHoverObservation: accountsService.map { _ in observeAccountHover(model) }
                    )
                }
                if let surface = additionalSurfaces[id] {
                    renderSurface(surface.window, model: surface.model, screen: screen, now: renderDate, feedback: feedback)
                }
            }
        }
    }

    private func renderSurface(
        _ window: NotchWindowController,
        model: NotchViewModel,
        screen: NSScreen,
        now: Date,
        feedback: CompletedSession?
    ) {
        let preferences = runtimePreferences
        let metrics = NotchScreenMetrics(screen: screen)
        let baseLayout = NotchGeometry.layout(metrics: metrics, leftIndicatorEnabled: preferences.leftIndicatorEnabled)
        if NotchPanelVisibilityPolicy.shouldUseMenuBarFallback(
            layoutMode: baseLayout.mode,
            displayIsEnabled: preferences.notchDisplayEnabled
        ) {
            if hoveredWindow === window { resetHoverState() }
            model.update(state: .hidden, now: now, layoutMode: baseLayout.mode, animationsEnabled: false)
            if window === windowController {
                window.showDisplayDisabledFallback()
            } else {
                window.hideNotchPanel()
            }
            return
        }
        let isActiveSurface = hoveredWindow === window
        let isExpandedByHover = isActiveSurface && isHovered
        let isHiddenSensor = NotchPanelVisibilityPolicy.shouldKeepHiddenHoverSensor(
            layoutMode: baseLayout.mode,
            displayIsEnabled: preferences.notchDisplayEnabled
        ) && !isExpandedByHover
        let displayState: NotchPresentationState
        if isHiddenSensor {
            displayState = .hidden
        } else {
            displayState = NotchPresentationReducer.reduce(
                NotchPresentationInput(
                    now: now,
                    isChatGPTFrontmost: isChatGPTFrontmost,
                    activeSessions: activeSessions,
                    recentCompletions: recentCompletions,
                    usage: effectiveUsage,
                    isHovered: isExpandedByHover,
                    completionFeedback: feedback
                )
            ).limitingRecentConversations(to: recentConversationLimit)
        }
        let isExpanded: Bool
        if case .expanded = displayState { isExpanded = true } else { isExpanded = false }
        let accountLayout = currentAccountSectionLayout
        if isExpanded && resetCreditCount(in: displayState) == 0 {
            isResetScheduleExpanded = false
        }
        if isExpanded && !accountLayout.isConfirmingAccount {
            accountCardConfirmation = nil
        }
        let layout = isExpanded ? NotchGeometry.layout(
            metrics: metrics,
            leftIndicatorEnabled: preferences.leftIndicatorEnabled,
            quotaExpandedSize: quotaExpandedContentSize(
                for: displayState,
                isResetScheduleExpanded: isResetScheduleExpanded,
                accountLayout: accountLayout
            ),
            expandedSize: expandedContentSize(
                for: displayState,
                isResetScheduleExpanded: isResetScheduleExpanded,
                accountLayout: accountLayout
            )
        ) : baseLayout
        let targetFrame = layout.frame(for: displayState)
        let isHovering = isActiveSurface && isPointerInside && displayState != .hidden
        let shouldAnimate = animationsEnabled && !isHiddenSensor

        if model !== viewModel {
            if model.isUsingResetCredit != viewModel.isUsingResetCredit {
                model.isUsingResetCredit = viewModel.isUsingResetCredit
            }
            if model.isAwaitingResetConfirmation != viewModel.isAwaitingResetConfirmation {
                model.isAwaitingResetConfirmation = viewModel.isAwaitingResetConfirmation
            }
        }

        // Allocate the canvas before SwiftUI animates the surface inside it.
        let transitionIdentifier = window.prepare(
            layout: layout,
            state: displayState,
            isHovering: isHovering,
            animationsEnabled: shouldAnimate
        )
        let animationWillComplete = model.update(
            state: displayState,
            now: now,
            layoutMode: layout.mode,
            cameraSafeAreaInset: layout.mode == .notch ? max(0, screen.safeAreaInsets.top) : 0,
            compactWidth: layout.compactFrame.width,
            compactHeight: layout.compactFrame.height,
            compactLeadingInset: layout.compactLeadingInset,
            surfaceSize: isExpanded || displayState == .hidden ? targetFrame.size : layout.compactFrame.size,
            isResetScheduleExpanded: isExpanded && isResetScheduleExpanded,
            isAccountDrawerExpanded: isExpanded && accountLayout.isDrawerExpanded,
            accountPickerFilter: isExpanded ? accountPickerFilter : .defaultFilter,
            accountCardConfirmation: isExpanded ? accountCardConfirmation : nil,
            accountDrawerNotice: accountDrawerNotice,
            sessionAuthDrift: isHiddenSensor ? nil : sessionAuthDrift,
            isPointerInside: isHovering,
            animationsEnabled: shouldAnimate,
            onSurfaceAnimationCompleted: { [weak window] in
                window?.finishSurfaceAnimation(identifier: transitionIdentifier, targetFrame: targetFrame)
            }
        )
        window.settleFrame(
            layout: layout,
            state: displayState,
            animationsEnabled: shouldAnimate,
            animationWillComplete: animationWillComplete
        )
    }
}
