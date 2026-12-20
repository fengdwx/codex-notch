import AppKit
import Combine
import Foundation

enum SharedAuthUnauthorizedRecovery: Equatable, Sendable {
    case retryWithUpdatedCredentials(CodexCredentials, CodexAuthFileFingerprint?)
    case deferredToRunningCodex
    case transientFailure
    case reauthRequired
}

private enum DeferredTokenRefreshError: Error {
    case awaitingRunningCodex
}

enum AccountSwitchPhase: Equatable, Sendable {
    case idle
    case switching(targetID: UUID)
    case relaunching
    case failed(targetID: UUID?, message: String)

    var isSwitching: Bool {
        switch self {
        case .switching, .relaunching:
            return true
        case .idle, .failed:
            return false
        }
    }
}

/// Owns the account list, the auth vault and the per-account Codex homes.
/// This is the only type that mutates account state; UI reads a snapshot.
final class AccountsService: ObservableObject {
    let paths: AccountPaths
    let vault: AccountVault
    let homeStore: AccountHomeStore

    static let postSwitchAuthGraceInterval: TimeInterval = 20

    private let repository: AccountRepository
    private let launcher: CodexLaunching
    private let sessionDetector: CodexSessionDetecting
    private let fileManager: FileManager
    private let defaultCodexHome: URL
    private let urlSession: URLSession
    private let usageEndpoint: URL
    private let tokenRefreshEndpoint: URL?
    private let codexBinaryProvider: () -> URL?
    private let isCodexAppRunning: () -> Bool
    private let nowProvider: () -> Date
    private var switchCompletionResetTask: Task<Void, Never>?
    private let identitiesLock = NSLock()
    private var cachedAccountIdentities: [UUID: AccountIdentity] = [:]
    @MainActor private var inFlightTokenRefreshes: [UUID: Task<Data, Error>] = [:]
    @MainActor private var lastSwitchCompletedAt: Date?
    private lazy var isolatedLoginService: IsolatedLoginService = IsolatedLoginService(
        rootDirectory: paths.root.appendingPathComponent("PendingLogins", isDirectory: true),
        fileManager: fileManager,
        codexBinaryProvider: codexBinaryProvider
    ) { [weak self] data in
        guard let self else { throw AccountError.accountNotFound }
        return try self.importSession(data)
    }

    @Published private(set) var accounts: [AccountProfile] = []
    @Published private(set) var activeAccountID: UUID?
    @Published private(set) var switchPhase: AccountSwitchPhase = .idle
    @Published private(set) var lastFailedActionWasSharedRelaunch = false
    @Published private(set) var recentSwitchCompletedAt: Date?
    @Published private(set) var isRefreshingQuotas = false
    @Published private(set) var refreshingAccountIDs: Set<UUID> = []
    @Published private(set) var failedQuotaAccountIDs: Set<UUID> = []
    @Published private(set) var isolatedLoginState = IsolatedLoginState()

    init(
        paths: AccountPaths = .default(),
        launcher: CodexLaunching? = nil,
        sessionDetector: CodexSessionDetecting = NoopCodexSessionDetector(),
        fileManager: FileManager = .default,
        defaultCodexHome: URL? = nil,
        urlSession: URLSession = CodexUsageClient.defaultSession,
        usageEndpoint: URL = CodexUsageClient.defaultEndpoint,
        tokenRefreshEndpoint: URL? = nil,
        codexBinaryProvider: @escaping () -> URL? = { CodexBinaryLocator.locate() },
        isCodexAppRunning: @escaping () -> Bool = {
            !NSRunningApplication.runningApplications(
                withBundleIdentifier: LiveCodexLauncher.bundleIdentifier
            ).isEmpty
        },
        nowProvider: @escaping () -> Date = { .now }
    ) {
        self.paths = paths
        self.vault = AccountVault(directory: paths.vaultDirectory, fileManager: fileManager)
        self.homeStore = AccountHomeStore(directory: paths.homesDirectory, fileManager: fileManager)
        self.repository = AccountRepository(paths: paths, fileManager: fileManager)
        self.launcher = launcher ?? LiveCodexLauncher()
        self.sessionDetector = sessionDetector
        self.fileManager = fileManager
        self.defaultCodexHome = defaultCodexHome ?? fileManager.homeDirectoryForCurrentUser
            .appendingPathComponent(".codex", isDirectory: true)
        self.urlSession = urlSession
        self.usageEndpoint = usageEndpoint
        self.tokenRefreshEndpoint = tokenRefreshEndpoint
        self.codexBinaryProvider = codexBinaryProvider
        self.isCodexAppRunning = isCodexAppRunning
        self.nowProvider = nowProvider
    }

    static let shared = AccountsService(sessionDetector: LiveCodexSessionDetector())

    /// All accounts share the original `~/.codex`, so there is no separate
    /// per-account home to report. The notch always reads the default home.
    var activeHomeURL: URL? { nil }

    var defaultCodexHomeURL: URL { defaultCodexHome }

    var sharedAuthURL: URL {
        defaultCodexHome.appendingPathComponent("auth.json")
    }

    var accountIdentities: [UUID: AccountIdentity] {
        identitiesLock.lock()
        defer { identitiesLock.unlock() }
        return cachedAccountIdentities
    }

    private func setCachedIdentity(_ identity: AccountIdentity?, for id: UUID) {
        identitiesLock.lock()
        cachedAccountIdentities[id] = identity
        identitiesLock.unlock()
    }

    /// Called after a successful switch so long-lived observers (the notch
    /// runtime, session monitoring) can re-point at the new Codex home.
    var onActiveAccountChanged: (() -> Void)?

    var activeAccount: AccountProfile? {
        guard let activeAccountID else { return nil }
        return accounts.first { $0.id == activeAccountID }
    }

    func account(withID id: UUID) -> AccountProfile? {
        accounts.first { $0.id == id }
    }

    // MARK: - Loading

    func load() throws {
        try PrivateFileWriter.ensureDirectory(paths.root, fileManager: fileManager)

        var envelope = try repository.load()

        var didNormalize = false
        for index in envelope.accounts.indices {
            let fallbackCheckedAt = envelope.accounts[index].lastCheckedAt
            if envelope.accounts[index].quota?.normalizeLegacySingleWindowLayout(
                fallbackCheckedAt: fallbackCheckedAt
            ) == true {
                didNormalize = true
            }
        }
        if didNormalize {
            try? repository.save(envelope)
        }

        accounts = envelope.accounts
        rebuildCachedIdentities(for: envelope.accounts)
        activeAccountID = envelope.activeAccountID.flatMap { id in
            accounts.contains { $0.id == id } ? id : nil
        }
        try reconcileActiveAccount()
        captureActiveAuth()
    }

    private func rebuildCachedIdentities(for profiles: [AccountProfile]) {
        var resolved: [UUID: AccountIdentity] = [:]
        for profile in profiles {
            if let data = try? vault.retrieve(profile.id),
               let identity = try? AccountIdentityParser.parse(data) {
                resolved[profile.id] = identity
            }
        }
        identitiesLock.lock()
        cachedAccountIdentities = resolved
        identitiesLock.unlock()
    }

    private func reconcileActiveAccount() throws {
        let authURL = sharedAuthURL
        guard let data = try? Data(contentsOf: authURL),
              let identity = try? AccountIdentityParser.parse(data) else {
            return
        }
        let resolvedID = match(identity)?.id
        if activeAccountID != resolvedID {
            activeAccountID = resolvedID
            try persist()
        }
    }

    // MARK: - Switching

    @discardableResult
    @MainActor
    func beginSwitch(to id: UUID, language: AppLanguage = .chinese) -> Task<Void, Never>? {
        guard !switchPhase.isSwitching else { return nil }
        guard accounts.contains(where: { $0.id == id }) else {
            switchPhase = .failed(
                targetID: nil,
                message: Self.sanitizedSwitchErrorMessage(
                    for: AccountError.accountNotFound,
                    language: language
                )
            )
            return nil
        }

        switchCompletionResetTask?.cancel()
        recentSwitchCompletedAt = nil
        lastFailedActionWasSharedRelaunch = false
        switchPhase = .switching(targetID: id)

        return Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.switchTo(id)
                self.switchPhase = .idle
                let completedAt = Date()
                self.recentSwitchCompletedAt = completedAt
                self.switchCompletionResetTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1.8))
                    guard !Task.isCancelled, let self else { return }
                    if self.recentSwitchCompletedAt == completedAt {
                        self.recentSwitchCompletedAt = nil
                    }
                }
            } catch {
                self.switchPhase = .failed(
                    targetID: id,
                    message: Self.sanitizedSwitchErrorMessage(for: error, language: language)
                )
            }
        }
    }

    @discardableResult
    @MainActor
    func beginRelaunchForSharedAuth(
        sourceIdentity: AccountIdentity? = nil,
        language: AppLanguage = .chinese
    ) -> Task<Void, Never>? {
        guard !switchPhase.isSwitching else { return nil }

        switchCompletionResetTask?.cancel()
        recentSwitchCompletedAt = nil
        lastFailedActionWasSharedRelaunch = false
        switchPhase = .relaunching

        return Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                try await self.relaunchForSharedAuth(sourceIdentity: sourceIdentity)
                self.switchPhase = .idle
                let completedAt = Date()
                self.recentSwitchCompletedAt = completedAt
                self.switchCompletionResetTask = Task { @MainActor [weak self] in
                    try? await Task.sleep(for: .seconds(1.8))
                    guard !Task.isCancelled, let self else { return }
                    if self.recentSwitchCompletedAt == completedAt {
                        self.recentSwitchCompletedAt = nil
                    }
                }
            } catch {
                self.lastFailedActionWasSharedRelaunch = true
                self.switchPhase = .failed(
                    targetID: self.activeAccountID,
                    message: Self.sanitizedQuickActionErrorMessage(for: error, language: language)
                )
            }
        }
    }

    @MainActor
    func dismissSwitchError() {
        guard case .failed = switchPhase else { return }
        lastFailedActionWasSharedRelaunch = false
        switchPhase = .idle
    }

    static func sanitizedSwitchErrorMessage(
        for error: Error,
        language: AppLanguage
    ) -> String {
        if let accountError = error as? AccountError {
            switch accountError {
            case .accountNotFound:
                return language.localized(
                    chinese: "该账号已不存在",
                    english: "Account no longer exists"
                )
            case .invalidAuthFile:
                return language.localized(
                    chinese: "认证凭据无效，请重新导入",
                    english: "Invalid auth credentials; please re-import"
                )
            case .authDataMissing:
                return language.localized(
                    chinese: "缺少已保存的登录凭据，请重新导入",
                    english: "Saved credentials missing; please re-import"
                )
            case .launchFailed:
                return language.localized(
                    chinese: "重启 Codex 失败，请重试",
                    english: "Failed to relaunch Codex"
                )
            case .externalSessionsRunning(let count):
                return language.localized(
                    chinese: "检测到 \(count) 个 Codex CLI/IDE 会话，请先结束它们再切换",
                    english: "\(count) Codex CLI/IDE session(s) are running; end them first"
                )
            }
        }
        return language.localized(
            chinese: "切换失败，请重试或前往设置检查",
            english: "Switch failed; retry or check Settings"
        )
    }

    /// Privacy-safe error copy for quick account actions inside the notch
    /// drawer. Never exposes raw file paths, URLs, or auth tokens.
    static func sanitizedQuickActionErrorMessage(
        for error: Error,
        language: AppLanguage
    ) -> String {
        if let authError = error as? CodexAuthError {
            switch authError {
            case .authFileUnavailable:
                return language.localized(
                    chinese: "未找到本地 Codex 登录凭据",
                    english: "No local Codex login found"
                )
            case .invalidAuthFormat, .missingAccessToken:
                return language.localized(
                    chinese: "本地登录凭据无效，请重新登录",
                    english: "Invalid local credentials; please sign in again"
                )
            }
        }
        if let accountError = error as? AccountError {
            switch accountError {
            case .accountNotFound:
                return language.localized(
                    chinese: "该账号已不存在",
                    english: "Account no longer exists"
                )
            case .invalidAuthFile:
                return language.localized(
                    chinese: "凭据文件格式无效",
                    english: "Invalid auth.json file"
                )
            case .authDataMissing:
                return language.localized(
                    chinese: "缺少已保存凭据，请重新登录",
                    english: "Saved credentials missing; please sign in again"
                )
            case .launchFailed:
                return language.localized(
                    chinese: "重启 Codex 失败，请重试",
                    english: "Failed to relaunch Codex"
                )
            case .externalSessionsRunning(let count):
                return language.localized(
                    chinese: "检测到 \(count) 个 Codex CLI/IDE 会话，请先结束它们",
                    english: "\(count) Codex CLI/IDE session(s) running; end them first"
                )
            }
        }
        if let usageError = error as? CodexUsageError {
            switch usageError {
            case .reauthenticationRequired:
                return language.localized(
                    chinese: "该账号已退出，请重新登录",
                    english: "Account signed out; please sign in again"
                )
            case .httpStatus(402), .httpStatus(403):
                return language.localized(
                    chinese: "该账号当前不可用",
                    english: "Account currently unavailable"
                )
            default:
                break
            }
        }
        if let refreshError = error as? CodexTokenRefreshError {
            switch refreshError {
            case .missingRefreshToken, .permanent:
                return language.localized(
                    chinese: "该账号已退出，请重新登录",
                    english: "Account signed out; please sign in again"
                )
            case .transientHTTPStatus, .invalidResponse, .identityMismatch:
                break
            }
        }
        return language.localized(
            chinese: "操作失败，请稍后重试",
            english: "Action failed; please try again"
        )
    }

    /// Switches the shared `~/.codex` account.
    ///
    /// Ordering matters: Codex is quit first so the renderer/app-server flush
    /// any rotated token, then the freshest auth payload is captured into the
    /// vault, then the target auth is written and the project continuation
    /// state is synchronized before Codex relaunches.
    ///
    /// `force` bypasses the external-session guard (CLI/IDE processes that
    /// would otherwise race on `auth.json`). The UI only passes `true` after
    /// showing the detected sessions to the user.
    func switchTo(_ id: UUID, force: Bool = false) async throws {
        guard accounts.contains(where: { $0.id == id }) else {
            throw AccountError.accountNotFound
        }

        if !force {
            let sessions = sessionDetector.externalSessions()
            if !sessions.isEmpty {
                throw AccountError.externalSessionsRunning(sessions.count)
            }
        }

        let sourceAuthURL = sharedAuthURL
        var sourceAuthData = try? Data(contentsOf: sourceAuthURL)

        // Safety net in case quitting fails before the authoritative capture.
        captureActiveAuth()

        await launcher.quit()
        if let postQuitAuthData = try? Data(contentsOf: sourceAuthURL) {
            if let existingSource = sourceAuthData {
                if AccountAuthFreshness.shouldReplace(
                    existing: existingSource,
                    with: postQuitAuthData,
                    preferCandidateOnTie: true
                ) {
                    sourceAuthData = postQuitAuthData
                }
            } else {
                sourceAuthData = postQuitAuthData
            }
        }
        let sourceIdentity = sourceAuthData.flatMap { try? AccountIdentityParser.parse($0) }
        captureActiveAuth()

        // Wait for any in-flight OAuth token rotation touching the target or
        // outgoing account so `switchTo` never writes a pre-rotation refresh_token.
        let pendingRefreshes: [Task<Data, Error>] = await MainActor.run {
            var tasks: [Task<Data, Error>] = []
            if let targetRefresh = inFlightTokenRefreshes[id] {
                tasks.append(targetRefresh)
            }
            if let activeAccountID,
               activeAccountID != id,
               let activeRefresh = inFlightTokenRefreshes[activeAccountID] {
                tasks.append(activeRefresh)
            }
            return tasks
        }
        for pending in pendingRefreshes {
            _ = try? await pending.value
        }

        let authData = try authDataForLaunch(id)
        let targetIdentity = try AccountIdentityParser.parse(authData)

        do {
            try PrivateFileWriter.write(authData, to: sourceAuthURL, fileManager: fileManager)
            _ = try? SidebarProjectSynchronizer.synchronizeCodexHome(
                defaultCodexHome,
                sourceIdentity: sourceIdentity,
                targetIdentity: targetIdentity,
                fileManager: fileManager
            )
            try await launcher.launchShared()
        } catch {
            // Codex is already closed and auth.json may point at the target.
            // Restore the previous credentials and bring the old session back
            // so a failed switch never leaves the user without Codex.
            if let sourceAuthData {
                try? PrivateFileWriter.write(
                    sourceAuthData,
                    to: sourceAuthURL,
                    fileManager: fileManager
                )
            }
            try? await launcher.launchShared()
            throw error
        }

        try await MainActor.run {
            guard let index = accounts.firstIndex(where: { $0.id == id }) else {
                throw AccountError.accountNotFound
            }
            let completedAt = nowProvider()
            activeAccountID = id
            lastSwitchCompletedAt = completedAt
            accounts[index].lastUsedAt = completedAt
            try persist()
            onActiveAccountChanged?()
        }
    }

    /// Quits and relaunches Codex Desktop so it picks up the credentials already
    /// present in `~/.codex/auth.json` (used when resolving external auth drift,
    /// including unimported `codex login` accounts). Protects the desired
    /// `auth.json` if the outgoing Codex instance flushes an older account's
    /// token during shutdown.
    func relaunchForSharedAuth(
        sourceIdentity: AccountIdentity? = nil,
        force: Bool = false
    ) async throws {
        if !force {
            let sessions = sessionDetector.externalSessions()
            if !sessions.isEmpty {
                throw AccountError.externalSessionsRunning(sessions.count)
            }
        }

        let authURL = sharedAuthURL
        guard let desiredAuthData = try? Data(contentsOf: authURL) else {
            throw CodexAuthError.authFileUnavailable
        }
        let targetIdentity = try AccountIdentityParser.parse(desiredAuthData)
        if let matchedTarget = match(targetIdentity) {
            syncVaultIfFresher(desiredAuthData, for: matchedTarget.id, preferCandidateOnTie: true)
        }

        await launcher.quit()

        var finalAuthData = desiredAuthData
        var outgoingIdentity = sourceIdentity
        if let postQuitData = try? Data(contentsOf: authURL),
           let postQuitIdentity = try? AccountIdentityParser.parse(postQuitData) {
            if postQuitIdentity.matches(targetIdentity) {
                if AccountAuthFreshness.shouldReplace(
                    existing: desiredAuthData,
                    with: postQuitData,
                    preferCandidateOnTie: true
                ) {
                    finalAuthData = postQuitData
                }
            } else {
                outgoingIdentity = outgoingIdentity ?? postQuitIdentity
                if let outgoingProfile = match(postQuitIdentity) {
                    syncVaultIfFresher(postQuitData, for: outgoingProfile.id, preferCandidateOnTie: true)
                }
            }
        }

        try PrivateFileWriter.write(finalAuthData, to: authURL, fileManager: fileManager)
        if let matchedTarget = match(targetIdentity) {
            syncVaultIfFresher(finalAuthData, for: matchedTarget.id, preferCandidateOnTie: true)
        }
        _ = try? SidebarProjectSynchronizer.synchronizeCodexHome(
            defaultCodexHome,
            sourceIdentity: outgoingIdentity,
            targetIdentity: targetIdentity,
            fileManager: fileManager
        )
        try await launcher.launchShared()

        try await MainActor.run {
            let completedAt = nowProvider()
            let resolvedID = match(targetIdentity)?.id
            activeAccountID = resolvedID
            lastSwitchCompletedAt = completedAt
            if let resolvedID,
               let index = accounts.firstIndex(where: { $0.id == resolvedID }) {
                accounts[index].lastUsedAt = completedAt
            }
            try persist()
            onActiveAccountChanged?()
        }
    }

    /// Persists the tokens the running Codex refreshed inside `~/.codex`
    /// without ever downgrading a fresher Vault copy.
    private func captureActiveAuth() {
        guard let data = try? Data(contentsOf: sharedAuthURL),
              let identity = try? AccountIdentityParser.parse(data),
              let profile = match(identity) else {
            return
        }
        syncVaultIfFresher(data, for: profile.id, preferCandidateOnTie: true)
    }

    private func syncVaultIfFresher(
        _ candidate: Data,
        for id: UUID,
        preferCandidateOnTie: Bool
    ) {
        if let existing = try? vault.retrieve(id) {
            guard AccountAuthFreshness.shouldReplace(
                existing: existing,
                with: candidate,
                preferCandidateOnTie: preferCandidateOnTie
            ) else {
                return
            }
        }
        try? vault.store(candidate, for: id)
        if let identity = try? AccountIdentityParser.parse(candidate) {
            setCachedIdentity(identity, for: id)
        }
    }

    private func authDataForLaunch(_ id: UUID) throws -> Data {
        do {
            return try vault.retrieve(id)
        } catch {
            throw AccountError.authDataMissing(displayName(for: id))
        }
    }

    // MARK: - Import / export

    @discardableResult
    func importSession(_ data: Data) throws -> AccountProfile {
        let identity = try AccountIdentityParser.parse(data)
        let profile: AccountProfile

        if let index = accounts.firstIndex(where: { matches(identity, $0) }) {
            var updated = accounts[index]
            apply(identity, to: &updated)
            updated.importedAt = .now
            updated.availabilityStatus = .available
            accounts[index] = updated
            profile = updated
        } else {
            let created = AccountProfile(
                displayName: suggestedName(for: identity),
                email: identity.email,
                accountIdentifier: identity.accountIdentifier,
                planType: identity.planType,
                fingerprint: identity.fingerprint,
                availabilityStatus: .available
            )
            accounts.append(created)
            profile = created
        }

        failedQuotaAccountIDs.remove(profile.id)
        try vault.store(data, for: profile.id)
        setCachedIdentity(identity, for: profile.id)
        try persist()
        return profile
    }

    func exportSession(_ id: UUID) throws -> Data {
        guard let profile = account(withID: id) else {
            throw AccountError.accountNotFound
        }
        if let best = sharedAuthDataIfMatching(profile) {
            return best
        }
        return try vault.retrieve(id)
    }

    @MainActor
    func importCurrentCodexSession() throws -> AccountProfile {
        guard let data = try? Data(contentsOf: sharedAuthURL) else {
            throw CodexAuthError.authFileUnavailable
        }
        let profile = try importSession(data)
        if !switchPhase.isSwitching, activeAccountID != profile.id {
            activeAccountID = profile.id
            try persist()
        }
        Task { @MainActor [weak self] in
            try? await self?.refreshQuota(for: profile.id)
        }
        return profile
    }

    // MARK: - Ephemeral Browser OAuth Login

    @MainActor
    func startWebLogin(language: AppLanguage = .chinese) {
        isolatedLoginState = IsolatedLoginState(phase: .startingServer)
        isolatedLoginService.startLogin(language: language) { [weak self] nextState in
            guard let self else { return }
            self.isolatedLoginState = nextState
            if case let .completed(profile) = nextState.phase {
                Task { @MainActor [weak self] in
                    try? await self?.refreshQuota(for: profile.id)
                }
            }
        }
    }

    @MainActor
    func cancelWebLogin(language: AppLanguage = .chinese) {
        isolatedLoginService.cancel(language: language)
        if isolatedLoginState.phase.isInProgress {
            isolatedLoginState.phase = .cancelled
        }
    }

    @MainActor
    func resetWebLoginState() {
        if !isolatedLoginState.phase.isInProgress {
            isolatedLoginState = IsolatedLoginState()
        }
    }

    // MARK: - Quota

    static func availabilityStatus(for error: Error) -> AccountAvailabilityStatus? {
        if error is DeferredTokenRefreshError {
            return nil
        }
        if let refreshError = error as? CodexTokenRefreshError {
            switch refreshError {
            case .missingRefreshToken, .permanent:
                return .reauthRequired
            case .transientHTTPStatus, .invalidResponse, .identityMismatch:
                return nil
            }
        }
        if let usageError = error as? CodexUsageError {
            switch usageError {
            case .reauthenticationRequired:
                return .reauthRequired
            case .httpStatus(402), .httpStatus(403):
                return .unavailable
            default:
                return nil
            }
        }
        if let accountError = error as? AccountError {
            switch accountError {
            case .authDataMissing, .invalidAuthFile:
                return .reauthRequired
            default:
                return nil
            }
        }
        if error is CodexAuthError {
            return .reauthRequired
        }
        return nil
    }

    func refreshQuota(for id: UUID) async throws {
        guard accounts.contains(where: { $0.id == id }) else {
            throw AccountError.accountNotFound
        }

        await MainActor.run {
            _ = refreshingAccountIDs.insert(id)
        }
        defer {
            Task { @MainActor [weak self] in
                self?.refreshingAccountIDs.remove(id)
            }
        }

        do {
            let initialData = try quotaAuthData(for: id)
            let initialCredentials = try CodexAuthReader.credentials(from: initialData)
            let activeData: Data
            let snapshot: UsageSnapshot

            do {
                snapshot = try await CodexUsageClient(
                    credentials: initialCredentials,
                    session: urlSession,
                    endpoint: usageEndpoint
                ).fetch()
                activeData = initialData
            } catch CodexUsageError.reauthenticationRequired {
                let recoveredData = try await recoverAccountAuthDataAfterUnauthorized(
                    for: id,
                    failedAccessToken: initialCredentials.accessToken
                )
                let recoveredCredentials = try CodexAuthReader.credentials(from: recoveredData)
                snapshot = try await CodexUsageClient(
                    credentials: recoveredCredentials,
                    session: urlSession,
                    endpoint: usageEndpoint
                ).fetch()
                activeData = recoveredData
            }

            let identity = try? AccountIdentityParser.parse(activeData)
            try await MainActor.run {
                guard let index = accounts.firstIndex(where: { $0.id == id }) else {
                    throw AccountError.accountNotFound
                }
                accounts[index].quota = AccountQuota(
                    snapshot: snapshot,
                    planType: identity?.planType ?? accounts[index].planType,
                    checkedAt: nowProvider()
                )
                accounts[index].lastCheckedAt = nowProvider()
                accounts[index].availabilityStatus = .available
                if let identity {
                    apply(identity, to: &accounts[index])
                }
                failedQuotaAccountIDs.remove(id)
                try persist()
            }
        } catch {
            let status = Self.availabilityStatus(for: error)
            await MainActor.run {
                if let status, let index = accounts.firstIndex(where: { $0.id == id }) {
                    accounts[index].availabilityStatus = status
                    accounts[index].lastCheckedAt = nowProvider()
                    failedQuotaAccountIDs.remove(id)
                    try? persist()
                } else {
                    failedQuotaAccountIDs.insert(id)
                }
            }
            throw error
        }
    }

    func recoverSharedAuthAfterUnauthorized(
        failedCredentials: CodexCredentials,
        previousFingerprint: CodexAuthFileFingerprint?
    ) async -> SharedAuthUnauthorizedRecovery {
        let reader = CodexAuthReader(codexHome: defaultCodexHome)
        let currentFingerprint = reader.authFileFingerprint(fileManager: fileManager)
        guard let sharedData = try? Data(contentsOf: sharedAuthURL) else {
            return .reauthRequired
        }

        // If Codex already refreshed `~/.codex/auth.json` on disk while our
        // `/wham/usage` call was in flight, immediately retry with the new token.
        if let diskCredentials = try? CodexAuthReader.credentials(from: sharedData),
           diskCredentials.accessToken != failedCredentials.accessToken
            || (previousFingerprint != nil && currentFingerprint != previousFingerprint) {
            if let identity = try? AccountIdentityParser.parse(sharedData),
               let matched = await MainActor.run(body: { self.match(identity) }) {
                syncVaultIfFresher(sharedData, for: matched.id, preferCandidateOnTie: true)
            }
            return .retryWithUpdatedCredentials(diskCredentials, currentFingerprint)
        }

        // Never call `/oauth/token` concurrently with a running Codex Desktop or
        // standalone CLI session on `~/.codex/auth.json`; rotating a single-use
        // refresh_token under a running Codex process risks `refresh_token_reused`.
        if await hasRunningCodexProcess() {
            let shouldDefer = await MainActor.run {
                shouldDeferUnauthorizedToRunningCodex(authData: sharedData)
            }
            return shouldDefer ? .deferredToRunningCodex : .reauthRequired
        }

        guard CodexOAuthTokenRefresher.hasRefreshToken(in: sharedData) else {
            return .reauthRequired
        }

        let matchedID: UUID? = await MainActor.run {
            guard let identity = try? AccountIdentityParser.parse(sharedData) else {
                return nil
            }
            return match(identity)?.id
        }

        do {
            let updatedData: Data
            if let matchedID {
                let task = try await acquireTokenRefreshTask(
                    for: matchedID,
                    failedAccessToken: failedCredentials.accessToken,
                    updateSharedAuth: true,
                    expectedSharedData: sharedData
                )
                updatedData = try await task.value
            } else {
                let refresher = CodexOAuthTokenRefresher(
                    session: urlSession,
                    endpointOverride: tokenRefreshEndpoint,
                    nowProvider: nowProvider
                )
                updatedData = try await refresher.refresh(authData: sharedData)
                // The server has already rotated `sharedData`'s refresh_token;
                // update `~/.codex/auth.json` atomically as long as disk still
                // holds that exact pre-rotation payload.
                if let currentOnDisk = try? Data(contentsOf: sharedAuthURL),
                   currentOnDisk == sharedData {
                    try? PrivateFileWriter.write(
                        updatedData,
                        to: sharedAuthURL,
                        fileManager: fileManager
                    )
                }
            }

            let updatedCredentials = try CodexAuthReader.credentials(from: updatedData)
            let updatedFingerprint = reader.authFileFingerprint(fileManager: fileManager)
            return .retryWithUpdatedCredentials(updatedCredentials, updatedFingerprint)
        } catch {
            if error is DeferredTokenRefreshError {
                return .deferredToRunningCodex
            }
            if Self.availabilityStatus(for: error) == .reauthRequired {
                return .reauthRequired
            }
            return .transientFailure
        }
    }

    @MainActor
    func recordSharedAuthUsageTransientFailure(credentials: CodexCredentials?) {
        guard let index = reconcileTargetAccountIndex(for: credentials) else { return }
        failedQuotaAccountIDs.insert(accounts[index].id)
    }

    private func recoverAccountAuthDataAfterUnauthorized(
        for id: UUID,
        failedAccessToken: String
    ) async throws -> Data {
        let sharedData = await MainActor.run {
            matchingSharedAuthData(for: id)
        }

        if let sharedData {
            if let diskCredentials = try? CodexAuthReader.credentials(from: sharedData),
               diskCredentials.accessToken != failedAccessToken {
                syncVaultIfFresher(sharedData, for: id, preferCandidateOnTie: true)
                return sharedData
            }

            if await hasRunningCodexProcess() {
                let shouldDefer = await MainActor.run {
                    shouldDeferUnauthorizedToRunningCodex(authData: sharedData)
                }
                if shouldDefer {
                    throw DeferredTokenRefreshError.awaitingRunningCodex
                }
                throw CodexUsageError.reauthenticationRequired
            }

            let task = try await acquireTokenRefreshTask(
                for: id,
                failedAccessToken: failedAccessToken,
                updateSharedAuth: true,
                expectedSharedData: sharedData
            )
            return try await task.value
        }

        let task = try await acquireTokenRefreshTask(
            for: id,
            failedAccessToken: failedAccessToken,
            updateSharedAuth: false,
            expectedSharedData: nil
        )
        return try await task.value
    }

    @MainActor
    private func acquireTokenRefreshTask(
        for id: UUID,
        failedAccessToken: String,
        updateSharedAuth: Bool,
        expectedSharedData: Data?
    ) throws -> Task<Data, Error> {
        if switchPhase.isSwitching {
            throw DeferredTokenRefreshError.awaitingRunningCodex
        }
        if let existing = inFlightTokenRefreshes[id] {
            return existing
        }

        let currentData = try quotaAuthData(for: id)
        if let currentCredentials = try? CodexAuthReader.credentials(from: currentData),
           currentCredentials.accessToken != failedAccessToken {
            return Task { currentData }
        }
        guard CodexOAuthTokenRefresher.hasRefreshToken(in: currentData) else {
            throw CodexTokenRefreshError.missingRefreshToken
        }

        let refresher = CodexOAuthTokenRefresher(
            session: urlSession,
            endpointOverride: tokenRefreshEndpoint,
            nowProvider: nowProvider
        )
        let task = Task<Data, Error> { [weak self] in
            do {
                let updatedData = try await refresher.refresh(authData: currentData)
                guard let self else { return updatedData }

                let stillManaged = await MainActor.run {
                    self.accounts.contains(where: { $0.id == id })
                }
                if stillManaged {
                    // Persist rotated credentials to Vault (0600) immediately so
                    // caller cancellation or follow-up network errors never lose
                    // a newly issued refresh_token.
                    try self.vault.store(updatedData, for: id)
                    if let updatedIdentity = try? AccountIdentityParser.parse(updatedData) {
                        self.setCachedIdentity(updatedIdentity, for: id)
                    }
                }

                // Once `/oauth/token` succeeds, `expectedSharedData`'s refresh_token
                // is consumed on the server. Update `~/.codex/auth.json` atomically
                // whenever disk still holds that exact pre-rotation payload.
                if updateSharedAuth,
                   let expectedSharedData,
                   let currentOnDisk = try? Data(contentsOf: self.sharedAuthURL),
                   currentOnDisk == expectedSharedData {
                    try? PrivateFileWriter.write(
                        updatedData,
                        to: self.sharedAuthURL,
                        fileManager: self.fileManager
                    )
                }

                await MainActor.run { [weak self] in
                    guard let self else { return }
                    self.inFlightTokenRefreshes.removeValue(forKey: id)
                    if let index = self.accounts.firstIndex(where: { $0.id == id }) {
                        if let updatedIdentity = try? AccountIdentityParser.parse(updatedData) {
                            self.apply(updatedIdentity, to: &self.accounts[index])
                        }
                        if self.accounts[index].availabilityStatus == .reauthRequired {
                            self.accounts[index].availabilityStatus = .available
                        }
                        try? self.persist()
                    }
                }
                return updatedData
            } catch {
                await MainActor.run { [weak self] in
                    _ = self?.inFlightTokenRefreshes.removeValue(forKey: id)
                }
                throw error
            }
        }
        inFlightTokenRefreshes[id] = task
        return task
    }

    private func hasRunningCodexProcess() async -> Bool {
        let desktopRunning = await MainActor.run { isCodexAppRunning() }
        if desktopRunning { return true }
        let detector = sessionDetector
        return await Task.detached(priority: .utility) {
            !detector.externalSessions().isEmpty
        }.value
    }

    @MainActor
    private func shouldDeferUnauthorizedToRunningCodex(authData: Data) -> Bool {
        guard CodexOAuthTokenRefresher.hasRefreshToken(in: authData) else {
            return false
        }
        let now = nowProvider()
        if AccountAuthFreshness.parse(authData).needsTokenRefresh(at: now) {
            return true
        }
        if let lastSwitchCompletedAt,
           now.timeIntervalSince(lastSwitchCompletedAt) < Self.postSwitchAuthGraceInterval {
            return true
        }
        return false
    }

    private func matchingSharedAuthData(for id: UUID) -> Data? {
        guard let profile = account(withID: id),
              let sharedData = try? Data(contentsOf: sharedAuthURL),
              let identity = try? AccountIdentityParser.parse(sharedData),
              matches(identity, profile) else {
            return nil
        }
        return sharedData
    }

    @MainActor
    func recordSharedAuthUsageSuccess(
        credentials: CodexCredentials,
        snapshot: UsageSnapshot
    ) {
        guard let index = reconcileTargetAccountIndex(for: credentials) else { return }
        if accounts[index].id == activeAccountID {
            captureActiveAuth()
        }
        accounts[index].quota = AccountQuota(
            snapshot: snapshot,
            planType: accounts[index].planType,
            checkedAt: snapshot.fetchedAt
        )
        accounts[index].lastCheckedAt = snapshot.fetchedAt
        accounts[index].availabilityStatus = .available
        failedQuotaAccountIDs.remove(accounts[index].id)
        try? persist()
    }

    @MainActor
    func recordSharedAuthUsageFailure(
        credentials: CodexCredentials?,
        error: Error
    ) {
        guard let status = Self.availabilityStatus(for: error),
              let index = reconcileTargetAccountIndex(for: credentials) else {
            return
        }
        accounts[index].availabilityStatus = status
        accounts[index].lastCheckedAt = .now
        failedQuotaAccountIDs.remove(accounts[index].id)
        try? persist()
    }

    @MainActor
    private func reconcileTargetAccountIndex(for credentials: CodexCredentials?) -> Int? {
        let sharedIdentity: AccountIdentity? = (try? Data(contentsOf: sharedAuthURL))
            .flatMap { try? AccountIdentityParser.parse($0) }

        if let rawAccountID = credentials?.accountID?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawAccountID.isEmpty {
            if let matched = accounts.firstIndex(where: { $0.accountIdentifier == rawAccountID }) {
                reconcileActiveAccountIDIfIdle(to: accounts[matched].id)
                return matched
            }
            if let sharedIdentity,
               sharedIdentity.accountIdentifier == nil || sharedIdentity.accountIdentifier == rawAccountID,
               let matchedProfile = match(sharedIdentity),
               let matched = accounts.firstIndex(where: { $0.id == matchedProfile.id }) {
                reconcileActiveAccountIDIfIdle(to: accounts[matched].id)
                return matched
            }
            // The shared auth belongs to a real external account that has not
            // been imported into CodexNotch. Never overwrite an unrelated
            // saved account's quota or keep a stale active badge pointing at it.
            reconcileActiveAccountIDIfIdle(to: nil)
            return nil
        }

        if credentials != nil, let sharedIdentity {
            if let matchedProfile = match(sharedIdentity),
               let matched = accounts.firstIndex(where: { $0.id == matchedProfile.id }) {
                reconcileActiveAccountIDIfIdle(to: accounts[matched].id)
                return matched
            }
            reconcileActiveAccountIDIfIdle(to: nil)
            return nil
        }

        if let activeAccountID,
           let activeIndex = accounts.firstIndex(where: { $0.id == activeAccountID }) {
            return activeIndex
        }
        return nil
    }

    @MainActor
    private func reconcileActiveAccountIDIfIdle(to resolvedID: UUID?) {
        guard !switchPhase.isSwitching, activeAccountID != resolvedID else { return }
        activeAccountID = resolvedID
        try? persist()
    }

    @MainActor
    func refreshAllQuotas() async {
        guard !isRefreshingQuotas else { return }
        isRefreshingQuotas = true
        defer { isRefreshingQuotas = false }

        let targetIDs = accounts.map(\.id)
        for id in targetIDs {
            try? await refreshQuota(for: id)
        }
    }

    /// Refreshes every account whose quota is older than `ttl`. The notch calls
    /// this when it opens the account drawer so the list stays current without
    /// continuous background polling.
    @MainActor
    func refreshStaleQuotas(ttl: TimeInterval = 120) async {
        guard !isRefreshingQuotas else { return }
        isRefreshingQuotas = true
        defer { isRefreshingQuotas = false }

        let now = Date()
        let snapshot = accounts
        for account in snapshot {
            let hasCurrentQuotaLayout = account.quota.map {
                $0.windowLayoutVersion == AccountQuota.currentWindowLayoutVersion
            } ?? true
            let checkedAt = account.quota?.checkedAt ?? account.lastCheckedAt
            if let checkedAt,
               now.timeIntervalSince(checkedAt) < ttl,
               hasCurrentQuotaLayout,
               account.isUsableAccount,
               !failedQuotaAccountIDs.contains(account.id) {
                continue
            }
            try? await refreshQuota(for: account.id)
        }
    }

    private func quotaAuthData(for id: UUID) throws -> Data {
        let profile = account(withID: id)
        // Prefer `~/.codex/auth.json` whenever it belongs to `id` because Codex
        // refreshes active tokens in place. Never fall back to a stale vault
        // copy once the active account has been observed as signed out with no
        // `~/.codex/auth.json` present.
        if let best = sharedAuthDataIfMatching(profile) {
            return best
        }
        if activeAccountID == id,
           profile?.availabilityStatus == .reauthRequired,
           !fileManager.fileExists(atPath: sharedAuthURL.path) {
            throw CodexAuthError.authFileUnavailable
        }
        return try vault.retrieve(id)
    }

    private func sharedAuthDataIfMatching(_ profile: AccountProfile?) -> Data? {
        guard let profile,
              let sharedData = try? Data(contentsOf: sharedAuthURL),
              let identity = try? AccountIdentityParser.parse(sharedData),
              matches(identity, profile) else {
            return nil
        }
        syncVaultIfFresher(sharedData, for: profile.id, preferCandidateOnTie: true)
        return (try? vault.retrieve(profile.id)) ?? sharedData
    }

    // MARK: - Editing

    func rename(_ id: UUID, to name: String) throws {
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        guard let index = accounts.firstIndex(where: { $0.id == id }) else {
            throw AccountError.accountNotFound
        }
        accounts[index].displayName = trimmed
        try persist()
    }

    func updateNote(_ id: UUID, note: String) throws {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else {
            throw AccountError.accountNotFound
        }
        let trimmed = note.trimmingCharacters(in: .whitespacesAndNewlines)
        accounts[index].note = trimmed.isEmpty ? nil : trimmed
        try persist()
    }

    func delete(_ id: UUID, removeHome: Bool = true) throws {
        guard let index = accounts.firstIndex(where: { $0.id == id }) else {
            throw AccountError.accountNotFound
        }
        if activeAccountID == id {
            activeAccountID = nil
        }
        failedQuotaAccountIDs.remove(id)
        refreshingAccountIDs.remove(id)
        switch switchPhase {
        case let .switching(targetID) where targetID == id,
             let .failed(targetID?, _) where targetID == id:
            switchPhase = .idle
        default:
            break
        }
        accounts.remove(at: index)
        setCachedIdentity(nil, for: id)
        try? vault.delete(id)
        if removeHome {
            try? homeStore.removeHome(for: id)
        }
        try persist()
    }

    // MARK: - Lookup helpers

    func homeURL(for id: UUID) -> URL {
        defaultCodexHome
    }

    private func match(_ identity: AccountIdentity) -> AccountProfile? {
        if let accountIdentifier = identity.accountIdentifier,
           let profile = accounts.first(where: { $0.accountIdentifier == accountIdentifier }) {
            return profile
        }
        if let profile = accounts.first(where: { $0.fingerprint == identity.fingerprint }) {
            return profile
        }
        if let email = identity.email {
            return accounts.first {
                $0.email?.caseInsensitiveCompare(email) == .orderedSame
            }
        }
        return nil
    }

    private func matches(_ identity: AccountIdentity, _ profile: AccountProfile) -> Bool {
        if let accountIdentifier = identity.accountIdentifier,
           let profileIdentifier = profile.accountIdentifier {
            return accountIdentifier == profileIdentifier
        }
        if identity.fingerprint == profile.fingerprint { return true }
        if let email = identity.email, let profileEmail = profile.email {
            return email.caseInsensitiveCompare(profileEmail) == .orderedSame
        }
        return false
    }

    private func apply(_ identity: AccountIdentity, to profile: inout AccountProfile) {
        profile.email = identity.email ?? profile.email
        profile.accountIdentifier = identity.accountIdentifier ?? profile.accountIdentifier
        profile.planType = identity.planType ?? profile.planType
        profile.fingerprint = identity.fingerprint
    }

    private func suggestedName(for identity: AccountIdentity) -> String {
        if let email = identity.email, let name = email.split(separator: "@").first, !name.isEmpty {
            return String(name)
        }
        return "Codex \(accounts.count + 1)"
    }

    private func displayName(for id: UUID) -> String {
        account(withID: id)?.shortLabel ?? id.uuidString
    }

    private func persist() throws {
        try repository.save(
            AccountEnvelope(
                accounts: accounts,
                activeAccountID: activeAccountID
            )
        )
    }
}
