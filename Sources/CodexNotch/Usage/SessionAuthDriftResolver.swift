import Foundation

struct RunningCodexProcess: Equatable, Sendable {
    let pid: Int32
    let launchDate: Date?
}

struct ProcessAccountBinding: Equatable, Sendable {
    let pid: Int32
    let identity: AccountIdentity
}

struct RolloutRateLimitObservation: Equatable, Sendable {
    let observedAt: Date
    let windows: [UsageWindow]
    let planType: String?
    var threadID: String? = nil
    var originator: String? = nil

    var weeklyWindow: UsageWindow? {
        windows.first { window in
            if case .weekly = window.kind { return true }
            return false
        }
    }

    var fiveHourWindow: UsageWindow? {
        windows.first { window in
            if case .rolling(hours: 5) = window.kind { return true }
            return false
        }
    }

    var isFromCodexDesktop: Bool {
        guard let originator = originator?.trimmingCharacters(in: .whitespacesAndNewlines),
              !originator.isEmpty else {
            return true
        }
        return originator.caseInsensitiveCompare("Codex Desktop") == .orderedSame
    }

    func withSessionContext(threadID: String?, originator: String?) -> RolloutRateLimitObservation {
        RolloutRateLimitObservation(
            observedAt: observedAt,
            windows: windows,
            planType: planType,
            threadID: threadID ?? self.threadID,
            originator: originator ?? self.originator
        )
    }

    func usageSnapshot() -> UsageSnapshot {
        UsageSnapshot(
            windows: windows,
            resetCreditsAvailable: nil,
            resetCredits: [],
            fetchedAt: observedAt
        )
    }
}

struct SessionAuthDrift: Equatable, Sendable {
    let liveUsage: UsageSnapshot?
    let liveAccountID: UUID?
    let liveAccountName: String?
    var isDesktopSignedOut: Bool = false
    let diskAccountID: UUID?
    let diskAccountName: String?
    let observedAt: Date

    func bannerText(language: AppLanguage, hasInlineRestartAction: Bool = false) -> String {
        if isDesktopSignedOut {
            if let disk = diskAccountName {
                return language.localized(
                    chinese: hasInlineRestartAction
                        ? "Codex 尚未登录，凭据已切至 \(disk)"
                        : "Codex 尚未登录，凭据已切至 \(disk)（重启 Codex 生效）",
                    english: hasInlineRestartAction
                        ? "Codex signed out · auth.json is \(disk)"
                        : "Codex signed out · auth.json is \(disk) (restart Codex)"
                )
            }
            return language.localized(
                chinese: hasInlineRestartAction
                    ? "Codex 尚未登录，磁盘凭据已就绪"
                    : "Codex 尚未登录，磁盘凭据已就绪（重启 Codex 生效）",
                english: hasInlineRestartAction
                    ? "Codex signed out · auth.json updated"
                    : "Codex signed out · auth.json updated (restart Codex)"
            )
        }

        switch (liveAccountName, diskAccountName) {
        case let (live?, disk?):
            return language.localized(
                chinese: hasInlineRestartAction
                    ? "运行中为 \(live)，凭据已切至 \(disk)"
                    : "运行中为 \(live)，凭据已切至 \(disk)（重启 Codex 生效）",
                english: hasInlineRestartAction
                    ? "Running \(live) · auth.json is \(disk)"
                    : "Running \(live) · auth.json is \(disk) (restart Codex)"
            )
        case let (live?, nil):
            return language.localized(
                chinese: hasInlineRestartAction
                    ? "运行中为 \(live)，磁盘凭据已变更"
                    : "运行中为 \(live)，磁盘凭据已变更（重启 Codex 生效）",
                english: hasInlineRestartAction
                    ? "Running \(live) · auth.json changed"
                    : "Running \(live) · auth.json changed (restart Codex)"
            )
        case let (nil, disk?):
            return language.localized(
                chinese: hasInlineRestartAction
                    ? "运行中账号与凭据 \(disk) 不一致"
                    : "运行中账号与凭据 \(disk) 不一致（重启 Codex 生效）",
                english: hasInlineRestartAction
                    ? "Live session differs from \(disk)"
                    : "Live session differs from \(disk) (restart Codex)"
            )
        case (nil, nil):
            return language.localized(
                chinese: hasInlineRestartAction
                    ? "运行中账号与磁盘凭据不一致"
                    : "运行中账号与磁盘凭据不一致（重启 Codex 生效）",
                english: hasInlineRestartAction
                    ? "Live session differs from auth.json"
                    : "Live session differs from auth.json (restart Codex)"
            )
        }
    }
}

/// Deterministic identity-based detector for split-brain sessions where a
/// running Codex Desktop (`com.openai.codex`) process holds a different
/// account in memory than disk `~/.codex/auth.json`.
///
/// Never compares mutable rate-limit `reset_at` timestamps or treats same-account
/// OAuth token refreshes (`auth.json` mtime updates) as account switches.
enum SessionAuthDriftResolver {
    static let launchClockTolerance: TimeInterval = 2
    static let startupFlushGraceInterval: TimeInterval = 15
    static let threadCreationGraceInterval: TimeInterval = 1

    struct Resolution: Equatable, Sendable {
        let drift: SessionAuthDrift?
        let updatedProcessBinding: ProcessAccountBinding?
    }

    static func resolve(
        runningProcess: RunningCodexProcess?,
        diskIdentity: AccountIdentity?,
        effectiveAuthChangedAt: Date?,
        diskAccount: AccountProfile?,
        desktopSnapshot: CodexDesktopAuthSnapshot,
        previousProcessBinding: ProcessAccountBinding?,
        accounts: [AccountProfile],
        accountIdentities: [UUID: AccountIdentity] = [:],
        latestDesktopRollout: RolloutRateLimitObservation? = nil,
        now: Date = .now
    ) -> Resolution {
        guard let runningProcess else {
            return Resolution(drift: nil, updatedProcessBinding: nil)
        }

        let activeBinding: ProcessAccountBinding? =
            (previousProcessBinding?.pid == runningProcess.pid) ? previousProcessBinding : nil

        guard let diskIdentity else {
            return Resolution(drift: nil, updatedProcessBinding: activeBinding)
        }

        let launchedAfterAuthChange: Bool = {
            guard let launchDate = runningProcess.launchDate,
                  let effectiveAuthChangedAt else {
                return false
            }
            return launchDate >= effectiveAuthChangedAt.addingTimeInterval(-launchClockTolerance)
        }()

        // 1. Hard proof from a brand-new `Codex Desktop` thread created strictly
        // after both Codex launched and `auth.json` last changed identity/mtime.
        let postSwitchCutoff = max(
            runningProcess.launchDate ?? .distantPast,
            effectiveAuthChangedAt ?? .distantPast
        )
        if let thread = desktopSnapshot.latestDesktopThreadCreation,
           thread.createdAt > postSwitchCutoff.addingTimeInterval(threadCreationGraceInterval) {
            let threadIdentity = AccountIdentity(
                accountIdentifier: thread.creatorAccountID,
                userIdentifier: thread.creatorUserID,
                email: nil,
                planType: nil,
                fingerprint: thread.creatorAccountID
            )
            if identitiesMatch(desktop: threadIdentity, disk: diskIdentity) {
                return Resolution(
                    drift: nil,
                    updatedProcessBinding: ProcessAccountBinding(
                        pid: runningProcess.pid,
                        identity: diskIdentity
                    )
                )
            }

            let matchedLive = matchSavedAccount(
                ownerHash: threadIdentity.ownerHash,
                accountIdentifier: thread.creatorAccountID,
                accounts: accounts,
                accountIdentities: accountIdentities,
                excludingAccountID: diskAccount?.id
            )
            let resolvedIdentity = matchedLive.flatMap { accountIdentities[$0.id] } ?? threadIdentity
            let liveUsage = resolveDriftLiveUsage(
                runningProcess: runningProcess,
                liveAccount: matchedLive,
                latestDesktopRollout: latestDesktopRollout
            )
            return Resolution(
                drift: SessionAuthDrift(
                    liveUsage: liveUsage,
                    liveAccountID: matchedLive?.id,
                    liveAccountName: matchedLive?.shortLabel,
                    isDesktopSignedOut: false,
                    diskAccountID: diskAccount?.id,
                    diskAccountName: diskAccount?.shortLabel,
                    observedAt: thread.createdAt
                ),
                updatedProcessBinding: ProcessAccountBinding(
                    pid: runningProcess.pid,
                    identity: resolvedIdentity
                )
            )
        }

        // 2. Startup boot race protection: when Codex Desktop relaunched after
        // `auth.json` was written, Electron may still hold the previous account's
        // `electron-renderer-content-owner` in `.codex-global-state` for a few
        // seconds until `app-server` finishes reading `auth.json` and flushes it.
        if launchedAfterAuthChange {
            let withinStartupGrace: Bool = {
                guard let launchDate = runningProcess.launchDate else { return false }
                return now.timeIntervalSince(launchDate) < startupFlushGraceInterval
            }()
            let desktopStatePredatesLaunch: Bool = {
                guard let launchDate = runningProcess.launchDate else { return false }
                guard let stateModifiedAt = desktopSnapshot.stateModifiedAt else { return true }
                return stateModifiedAt < launchDate.addingTimeInterval(1)
            }()
            if withinStartupGrace || desktopStatePredatesLaunch {
                return Resolution(
                    drift: nil,
                    updatedProcessBinding: ProcessAccountBinding(
                        pid: runningProcess.pid,
                        identity: diskIdentity
                    )
                )
            }
        }

        // 3. Primary persistent truth: Codex Desktop's `electron-renderer-content-owner`
        // in `.codex-global-state.sqlite` / `.codex-global-state.json`.
        switch desktopSnapshot.ownerState {
        case let .account(ownerHash, snapshotAccountID, snapshotUserID):
            let matchedProfile = matchSavedAccount(
                ownerHash: ownerHash,
                accountIdentifier: snapshotAccountID,
                accounts: accounts,
                accountIdentities: accountIdentities,
                excludingAccountID: nil
            )
            let resolvedLiveAcctID = snapshotAccountID ?? matchedProfile?.accountIdentifier
            let desktopIdentity = matchedProfile.flatMap { profile -> AccountIdentity? in
                guard let id = accountIdentities[profile.id],
                      id.ownerHash == nil || id.ownerHash == ownerHash else {
                    return nil
                }
                return id
            } ?? AccountIdentity(
                accountIdentifier: resolvedLiveAcctID,
                userIdentifier: snapshotUserID,
                email: matchedProfile?.email,
                planType: matchedProfile?.planType,
                fingerprint: ownerHash
            )

            let matchesDisk: Bool = {
                if let diskOwner = diskIdentity.ownerHash {
                    return diskOwner == ownerHash
                }
                if let resolvedLiveAcctID, !resolvedLiveAcctID.isEmpty,
                   let diskAcct = diskIdentity.accountIdentifier, !diskAcct.isEmpty {
                    return resolvedLiveAcctID == diskAcct
                }
                if let matchedProfile, let diskAccount {
                    return matchedProfile.id == diskAccount.id
                }
                if let activeBinding {
                    return activeBinding.identity.matches(diskIdentity)
                }
                return true
            }()

            if matchesDisk {
                return Resolution(
                    drift: nil,
                    updatedProcessBinding: ProcessAccountBinding(
                        pid: runningProcess.pid,
                        identity: diskIdentity
                    )
                )
            }

            let liveAccount = (matchedProfile?.id == diskAccount?.id) ? nil : matchedProfile
            let liveUsage = resolveDriftLiveUsage(
                runningProcess: runningProcess,
                liveAccount: liveAccount,
                latestDesktopRollout: latestDesktopRollout
            )
            return Resolution(
                drift: SessionAuthDrift(
                    liveUsage: liveUsage,
                    liveAccountID: liveAccount?.id,
                    liveAccountName: liveAccount?.shortLabel,
                    isDesktopSignedOut: false,
                    diskAccountID: diskAccount?.id,
                    diskAccountName: diskAccount?.shortLabel,
                    observedAt: desktopSnapshot.stateModifiedAt ?? effectiveAuthChangedAt ?? now
                ),
                updatedProcessBinding: ProcessAccountBinding(
                    pid: runningProcess.pid,
                    identity: desktopIdentity
                )
            )

        case .signedOut:
            return Resolution(
                drift: SessionAuthDrift(
                    liveUsage: nil,
                    liveAccountID: nil,
                    liveAccountName: nil,
                    isDesktopSignedOut: true,
                    diskAccountID: diskAccount?.id,
                    diskAccountName: diskAccount?.shortLabel,
                    observedAt: desktopSnapshot.stateModifiedAt ?? effectiveAuthChangedAt ?? now
                ),
                updatedProcessBinding: activeBinding
            )

        case .unknown:
            // 4. Fallback for minimal/legacy environments without `.codex-global-state`:
            // rely on the observed PID-to-AccountIdentity binding. Same-account token
            // refreshes preserve `identity.matches(diskIdentity)` and never trigger drift.
            guard let activeBinding else {
                return Resolution(
                    drift: nil,
                    updatedProcessBinding: ProcessAccountBinding(
                        pid: runningProcess.pid,
                        identity: diskIdentity
                    )
                )
            }

            if activeBinding.identity.matches(diskIdentity) {
                return Resolution(
                    drift: nil,
                    updatedProcessBinding: ProcessAccountBinding(
                        pid: runningProcess.pid,
                        identity: diskIdentity
                    )
                )
            }

            let matchedLive = matchSavedAccount(
                ownerHash: activeBinding.identity.ownerHash,
                accountIdentifier: activeBinding.identity.accountIdentifier,
                accounts: accounts,
                accountIdentities: accountIdentities,
                excludingAccountID: diskAccount?.id
            )
            let liveUsage = resolveDriftLiveUsage(
                runningProcess: runningProcess,
                liveAccount: matchedLive,
                latestDesktopRollout: latestDesktopRollout
            )
            return Resolution(
                drift: SessionAuthDrift(
                    liveUsage: liveUsage,
                    liveAccountID: matchedLive?.id,
                    liveAccountName: matchedLive?.shortLabel,
                    isDesktopSignedOut: false,
                    diskAccountID: diskAccount?.id,
                    diskAccountName: diskAccount?.shortLabel,
                    observedAt: effectiveAuthChangedAt ?? now
                ),
                updatedProcessBinding: activeBinding
            )
        }
    }

    // MARK: - Helpers

    private static func identitiesMatch(desktop: AccountIdentity, disk: AccountIdentity) -> Bool {
        if let lhsOwner = desktop.ownerHash, let rhsOwner = disk.ownerHash {
            return lhsOwner == rhsOwner
        }
        if let lhsAccount = desktop.accountIdentifier, !lhsAccount.isEmpty,
           let rhsAccount = disk.accountIdentifier, !rhsAccount.isEmpty {
            if lhsAccount != rhsAccount { return false }
            if let lhsUser = desktop.userIdentifier, !lhsUser.isEmpty,
               let rhsUser = disk.userIdentifier, !rhsUser.isEmpty {
                return lhsUser == rhsUser
            }
            return true
        }
        return desktop.matches(disk)
    }

    private static func matchSavedAccount(
        ownerHash: String?,
        accountIdentifier: String?,
        accounts: [AccountProfile],
        accountIdentities: [UUID: AccountIdentity],
        excludingAccountID: UUID?
    ) -> AccountProfile? {
        if let ownerHash, !ownerHash.isEmpty {
            let ownerMatches = accounts.filter { profile in
                guard profile.id != excludingAccountID else { return false }
                return accountIdentities[profile.id]?.ownerHash == ownerHash
            }
            if ownerMatches.count == 1 {
                return ownerMatches[0]
            }
        }

        if let accountIdentifier = accountIdentifier?.trimmingCharacters(in: .whitespacesAndNewlines),
           !accountIdentifier.isEmpty {
            let idMatches = accounts.filter { profile in
                guard profile.id != excludingAccountID else { return false }
                return profile.accountIdentifier == accountIdentifier
                    || accountIdentities[profile.id]?.accountIdentifier == accountIdentifier
            }
            if idMatches.count == 1 {
                return idMatches[0]
            }
        }

        return nil
    }

    private static func resolveDriftLiveUsage(
        runningProcess: RunningCodexProcess,
        liveAccount: AccountProfile?,
        latestDesktopRollout: RolloutRateLimitObservation?
    ) -> UsageSnapshot? {
        let validDesktopRollout: RolloutRateLimitObservation? = {
            guard let rollout = latestDesktopRollout,
                  !rollout.windows.isEmpty,
                  rollout.isFromCodexDesktop else {
                return nil
            }
            if let launchDate = runningProcess.launchDate,
               rollout.observedAt < launchDate.addingTimeInterval(-launchClockTolerance) {
                return nil
            }
            return rollout
        }()

        let savedQuotaSnapshot: (snapshot: UsageSnapshot, checkedAt: Date)? = {
            guard let quota = liveAccount?.quota else {
                return nil
            }
            let preview = quota.previewUsageSnapshot(preservingResetCreditsFrom: nil)
            let stripped = UsageSnapshot(
                windows: preview.windows,
                resetCreditsAvailable: nil,
                resetCredits: [],
                fetchedAt: quota.checkedAt ?? preview.fetchedAt
            )
            return (stripped, quota.checkedAt ?? .distantPast)
        }()

        switch (validDesktopRollout, savedQuotaSnapshot) {
        case let (rollout?, saved?):
            return rollout.observedAt >= saved.checkedAt
                ? rollout.usageSnapshot()
                : saved.snapshot
        case let (rollout?, nil):
            return rollout.usageSnapshot()
        case let (nil, saved?):
            return saved.snapshot
        case (nil, nil):
            return nil
        }
    }
}

/// Time-ordered quota merger that uses rollout `rate_limits` solely for
/// intra-poll live turn responsiveness, always yielding back to `/wham/usage`
/// once a fresher HTTP snapshot arrives.
enum EffectiveUsageResolver {
    static func resolve(
        apiUsage: UsageSnapshot?,
        latestRollout: RolloutRateLimitObservation?,
        drift: SessionAuthDrift?,
        lastIdentityChangeAt: Date? = nil
    ) -> UsageSnapshot? {
        if let drift {
            return drift.liveUsage
        }
        guard let apiUsage else {
            return nil
        }
        guard let latestRollout,
              !latestRollout.windows.isEmpty,
              latestRollout.observedAt > apiUsage.fetchedAt,
              latestRollout.observedAt > (lastIdentityChangeAt ?? .distantPast) else {
            return apiUsage
        }

        var mergedWindows: [UsageWindow] = []
        var usedRolloutKinds = Set<Int>()
        for apiWindow in apiUsage.windows {
            if let index = latestRollout.windows.firstIndex(where: { $0.kind == apiWindow.kind }) {
                mergedWindows.append(latestRollout.windows[index])
                usedRolloutKinds.insert(index)
            } else {
                mergedWindows.append(apiWindow)
            }
        }
        for (index, rolloutWindow) in latestRollout.windows.enumerated() where !usedRolloutKinds.contains(index) {
            mergedWindows.append(rolloutWindow)
        }

        return UsageSnapshot(
            windows: mergedWindows,
            resetCreditsAvailable: apiUsage.resetCreditsAvailable,
            resetCredits: apiUsage.resetCredits,
            fetchedAt: latestRollout.observedAt
        )
    }
}
