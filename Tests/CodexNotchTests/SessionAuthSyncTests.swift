import AppKit
import Foundation
import SQLite3
import XCTest
@testable import CodexNotch

@MainActor
final class SessionAuthSyncTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexnotch-auth-sync-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        SyncMockURLProtocol.handler = nil
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Option 1: AccountsService reconciliation with ~/.codex/auth.json

    func testStartupLoadReconcilesActiveAccountWhenSharedAuthChangedExternally() async throws {
        let sharedHome = root.appendingPathComponent("shared-codex", isDirectory: true)
        let accountsRoot = root.appendingPathComponent("Accounts", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedHome, withIntermediateDirectories: true)

        let authA = makeAuthData(email: "alice@example.com", accountID: "acct-a", userID: "user-a", accessToken: "tok-a")
        let authB = makeAuthData(email: "bob@example.com", accountID: "acct-b", userID: "user-b", accessToken: "tok-b")

        let initial = AccountsService(
            paths: AccountPaths(root: accountsRoot),
            launcher: SyncFakeCodexLauncher(),
            defaultCodexHome: sharedHome
        )
        let acctA = try initial.importSession(authA)
        let acctB = try initial.importSession(authB)
        try await initial.switchTo(acctA.id)
        XCTAssertEqual(initial.activeAccountID, acctA.id)

        // External tool (e.g. magpie / codex login) overwrites ~/.codex/auth.json to acctB.
        try authB.write(to: sharedHome.appendingPathComponent("auth.json"), options: .atomic)

        let reloaded = AccountsService(
            paths: AccountPaths(root: accountsRoot),
            launcher: SyncFakeCodexLauncher(),
            defaultCodexHome: sharedHome
        )
        try reloaded.load()

        XCTAssertEqual(reloaded.activeAccountID, acctB.id)
    }

    func testStartupLoadClearsActiveAccountWhenSharedAuthIsUnimportedExternalAccount() async throws {
        let sharedHome = root.appendingPathComponent("shared-codex-ext", isDirectory: true)
        let accountsRoot = root.appendingPathComponent("Accounts-ext", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedHome, withIntermediateDirectories: true)

        let authA = makeAuthData(email: "alice@example.com", accountID: "acct-a", userID: "user-a", accessToken: "tok-a")
        let authC = makeAuthData(email: "external@example.com", accountID: "acct-c", userID: "user-c", accessToken: "tok-c")

        let initial = AccountsService(
            paths: AccountPaths(root: accountsRoot),
            launcher: SyncFakeCodexLauncher(),
            defaultCodexHome: sharedHome
        )
        let acctA = try initial.importSession(authA)
        try await initial.switchTo(acctA.id)
        XCTAssertEqual(initial.activeAccountID, acctA.id)

        try authC.write(to: sharedHome.appendingPathComponent("auth.json"), options: .atomic)

        let reloaded = AccountsService(
            paths: AccountPaths(root: accountsRoot),
            launcher: SyncFakeCodexLauncher(),
            defaultCodexHome: sharedHome
        )
        try reloaded.load()

        XCTAssertNil(reloaded.activeAccountID)
    }

    func testRecordSharedAuthUsageSuccessReconcilesActiveAccountAndIsolatesUnimportedAccount() async throws {
        let sharedHome = root.appendingPathComponent("shared-codex-runtime", isDirectory: true)
        let accountsRoot = root.appendingPathComponent("Accounts-runtime", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedHome, withIntermediateDirectories: true)

        let authA = makeAuthData(email: "alice@example.com", accountID: "acct-a", userID: "user-a", accessToken: "tok-a")
        let authB = makeAuthData(email: "bob@example.com", accountID: "acct-b", userID: "user-b", accessToken: "tok-b")
        let authC = makeAuthData(email: "other@example.com", accountID: "acct-c", userID: "user-c", accessToken: "tok-c")

        let service = AccountsService(
            paths: AccountPaths(root: accountsRoot),
            launcher: SyncFakeCodexLauncher(),
            defaultCodexHome: sharedHome
        )
        let acctA = try service.importSession(authA)
        let acctB = try service.importSession(authB)
        try await service.switchTo(acctA.id)

        let snapA = UsageSnapshot(
            windows: [UsageWindow(id: "secondary", kind: .weekly, usedPercent: 55, resetAt: Date(timeIntervalSince1970: 1_795_619_862))],
            fetchedAt: Date(timeIntervalSince1970: 1_795_500_000)
        )
        service.recordSharedAuthUsageSuccess(
            credentials: CodexCredentials(accessToken: "tok-a", accountID: "acct-a"),
            snapshot: snapA
        )
        XCTAssertEqual(service.activeAccountID, acctA.id)
        XCTAssertEqual(service.account(withID: acctA.id)?.quota?.secondaryUsedPercent, 55)

        // External rewrite to acctB: runtime usage sync must move activeAccountID to B
        // and update B without touching A.
        try authB.write(to: sharedHome.appendingPathComponent("auth.json"), options: .atomic)
        let snapB = UsageSnapshot(
            windows: [UsageWindow(id: "secondary", kind: .weekly, usedPercent: 44, resetAt: Date(timeIntervalSince1970: 1_795_678_183))],
            fetchedAt: Date(timeIntervalSince1970: 1_795_501_000)
        )
        service.recordSharedAuthUsageSuccess(
            credentials: CodexCredentials(accessToken: "tok-b", accountID: "acct-b"),
            snapshot: snapB
        )
        XCTAssertEqual(service.activeAccountID, acctB.id)
        XCTAssertEqual(service.account(withID: acctB.id)?.quota?.secondaryUsedPercent, 44)
        XCTAssertEqual(service.account(withID: acctA.id)?.quota?.secondaryUsedPercent, 55)

        // External rewrite to unimported acctC: activeAccountID clears and neither A nor B is overwritten.
        try authC.write(to: sharedHome.appendingPathComponent("auth.json"), options: .atomic)
        let snapC = UsageSnapshot(
            windows: [UsageWindow(id: "secondary", kind: .weekly, usedPercent: 90, resetAt: Date(timeIntervalSince1970: 1_795_700_000))],
            fetchedAt: Date(timeIntervalSince1970: 1_795_502_000)
        )
        service.recordSharedAuthUsageSuccess(
            credentials: CodexCredentials(accessToken: "tok-c", accountID: "acct-c"),
            snapshot: snapC
        )
        XCTAssertNil(service.activeAccountID)
        XCTAssertEqual(service.account(withID: acctA.id)?.quota?.secondaryUsedPercent, 55)
        XCTAssertEqual(service.account(withID: acctB.id)?.quota?.secondaryUsedPercent, 44)
    }

    func testRecordSharedAuthUsageFailureForUnimportedAccountDoesNotCorruptSavedAccountStatus() async throws {
        let sharedHome = root.appendingPathComponent("shared-codex-fail", isDirectory: true)
        let accountsRoot = root.appendingPathComponent("Accounts-fail", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedHome, withIntermediateDirectories: true)

        let authA = makeAuthData(email: "alice@example.com", accountID: "acct-a", userID: "user-a", accessToken: "tok-a")
        let authC = makeAuthData(email: "other@example.com", accountID: "acct-c", userID: "user-c", accessToken: "tok-c")

        let service = AccountsService(
            paths: AccountPaths(root: accountsRoot),
            launcher: SyncFakeCodexLauncher(),
            defaultCodexHome: sharedHome
        )
        let acctA = try service.importSession(authA)
        try await service.switchTo(acctA.id)

        try authC.write(to: sharedHome.appendingPathComponent("auth.json"), options: .atomic)
        service.recordSharedAuthUsageFailure(
            credentials: CodexCredentials(accessToken: "tok-c", accountID: "acct-c"),
            error: CodexUsageError.reauthenticationRequired
        )

        XCTAssertNil(service.activeAccountID)
        XCTAssertEqual(service.account(withID: acctA.id)?.resolvedAvailabilityStatus, .available)
    }

    // MARK: - Option 2: Rollout rate_limits parsing, originator tagging & subagent filtering

    func testRolloutEventParserParsesCodexRateLimitsAndIgnoresOtherLimitIDs() {
        let codexLine = Data("""
        {"timestamp":"2026-11-24T07:08:54.184Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":11.0,"window_minutes":300,"resets_at":1795521582},"secondary":{"used_percent":55.0,"window_minutes":10080,"resets_at":1795619862},"plan_type":"plus"}}}
        """.utf8)

        XCTAssertNil(RolloutEventParser.parseLine(codexLine), "token_count must not emit a session lifecycle event")
        guard case let .rateLimit(observation) = RolloutEventParser.parseRecord(codexLine) else {
            return XCTFail("Expected parsed rateLimit observation")
        }
        XCTAssertEqual(observation.fiveHourWindow?.usedPercent, 11)
        XCTAssertEqual(observation.fiveHourWindow?.resetAt, Date(timeIntervalSince1970: 1_795_521_582))
        XCTAssertEqual(observation.weeklyWindow?.usedPercent, 55)
        XCTAssertEqual(observation.weeklyWindow?.resetAt, Date(timeIntervalSince1970: 1_795_619_862))
        XCTAssertEqual(observation.planType, "plus")

        let codeReviewLine = Data("""
        {"timestamp":"2026-11-24T07:09:00.000Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"code_review","primary":{"used_percent":99.0,"window_minutes":300,"resets_at":1795529999}}}}
        """.utf8)
        XCTAssertNil(RolloutEventParser.parseRecord(codeReviewLine))
    }

    func testRolloutActivityMonitorSeparatesDesktopVsCLIRateLimitsAndIgnoresSubagents() async throws {
        let sessionsRoot = root.appendingPathComponent("sessions", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsRoot, withIntermediateDirectories: true)

        let desktopRollout = sessionsRoot.appendingPathComponent("desktop.jsonl")
        let desktopLines = """
        {"timestamp":"2026-11-24T07:00:00Z","type":"session_meta","payload":{"id":"thread-desktop","cwd":"/tmp/app","originator":"Codex Desktop"}}
        {"timestamp":"2026-11-24T07:05:00Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":11,"window_minutes":300,"resets_at":1795521582},"secondary":{"used_percent":55,"window_minutes":10080,"resets_at":1795619862}}}}

        """
        try Data(desktopLines.utf8).write(to: desktopRollout)

        let cliRollout = sessionsRoot.appendingPathComponent("cli.jsonl")
        let cliLines = """
        {"timestamp":"2026-11-24T07:06:00Z","type":"session_meta","payload":{"id":"thread-cli","cwd":"/tmp/app","originator":"codex_cli_rs"}}
        {"timestamp":"2026-11-24T07:06:30Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":2,"window_minutes":300,"resets_at":1795521883},"secondary":{"used_percent":44,"window_minutes":10080,"resets_at":1795678183}}}}

        """
        try Data(cliLines.utf8).write(to: cliRollout)

        let subagentRollout = sessionsRoot.appendingPathComponent("subagent.jsonl")
        let subagentLines = """
        {"timestamp":"2026-11-24T07:07:00Z","type":"session_meta","payload":{"id":"thread-sub","cwd":"/tmp/app","source":{"subagent":{"thread_spawn":{"parent_thread_id":"thread-desktop"}}}}}
        {"timestamp":"2026-11-24T07:07:30Z","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":99,"window_minutes":300,"resets_at":1795599999},"secondary":{"used_percent":99,"window_minutes":10080,"resets_at":1795699999}}}}

        """
        try Data(subagentLines.utf8).write(to: subagentRollout)

        let store = ActiveSessionStore()
        let monitor = RolloutActivityMonitor(rootURL: sessionsRoot, store: store)
        let ready = expectation(description: "Initial rollout scan completed")
        monitor.onInitialScanCompleted = { _ in ready.fulfill() }
        monitor.start()
        defer { monitor.stop() }
        await fulfillment(of: [ready], timeout: 3)

        let snapshot = await store.snapshot()
        XCTAssertEqual(snapshot.latestRateLimit?.originator, "codex_cli_rs")
        XCTAssertEqual(snapshot.latestRateLimit?.weeklyWindow?.usedPercent, 44)
        XCTAssertEqual(snapshot.latestDesktopRateLimit?.originator, "Codex Desktop")
        XCTAssertEqual(snapshot.latestDesktopRateLimit?.threadID, "thread-desktop")
        XCTAssertEqual(snapshot.latestDesktopRateLimit?.fiveHourWindow?.usedPercent, 11)
        XCTAssertEqual(snapshot.latestDesktopRateLimit?.weeklyWindow?.usedPercent, 55)
    }

    // MARK: - Option 3: CodexDesktopStateReader & Deterministic SessionAuthDriftResolver

    func testDesktopStateReaderReadsSQLiteGlobalOwnerAndLatestDesktopThreadCreation() throws {
        let codexHome = root.appendingPathComponent("reader-home", isDirectory: true)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)

        let identityA = AccountIdentity(
            accountIdentifier: "acct-alpha",
            userIdentifier: "user-alpha",
            email: "alpha@example.com",
            planType: "plus",
            fingerprint: "fp-alpha"
        )
        let ownerHashA = try XCTUnwrap(identityA.ownerHash)
        try writeGlobalStateSQLite(
            at: codexHome.appendingPathComponent(".codex-global-state.sqlite"),
            ownerHash: ownerHashA,
            accountID: "acct-alpha",
            userID: "user-alpha"
        )
        try writeState5SQLite(
            at: codexHome.appendingPathComponent("state_5.sqlite"),
            threads: [
                (id: "t-cli", createdAt: 1_797_700_500, accountID: "acct-beta", userID: "user-beta", originator: "codex_cli_rs"),
                (id: "t-desktop", createdAt: 1_797_700_100, accountID: "acct-alpha", userID: "user-alpha", originator: "Codex Desktop")
            ]
        )

        let reader = CodexDesktopStateReader(codexHomeURL: codexHome)
        let snapshot = reader.readSnapshot()
        XCTAssertEqual(
            snapshot.ownerState,
            .account(ownerHash: ownerHashA, accountIdentifier: "acct-alpha", userIdentifier: "user-alpha")
        )
        XCTAssertEqual(snapshot.latestDesktopThreadCreation?.threadID, "t-desktop")
        XCTAssertEqual(snapshot.latestDesktopThreadCreation?.creatorAccountID, "acct-alpha")
    }

    func testSameAccountTokenRefreshAndServerEarlyWeeklyResetNeverTriggerFalseDrift() {
        // Reproduces the exact real-machine bug:
        // - ChatGPT.app launched at Dec 19 21:15 (`1797686137`).
        // - Same account `ioueva527` refreshed OAuth tokens at Dec 20 00:12 (`1797696739`).
        // - Last local rollout at Dec 20 03:14 (`1797707669`) had weekly reset Dec 24 19:42Z (`23%`).
        // - Live API at Dec 20 14:15 (`1797747300`) shifted the same account's weekly reset +51h to Dec 26 22:42Z (`8%`) and 5h to `35%`.
        let launchAt = Date(timeIntervalSince1970: 1_797_686_137)
        let tokenRefreshedAt = Date(timeIntervalSince1970: 1_797_696_739)
        let oldRolloutAt = Date(timeIntervalSince1970: 1_797_707_669)
        let now = Date(timeIntervalSince1970: 1_797_747_300)

        let identity = AccountIdentity(
            accountIdentifier: "7fdfa282-7175-48a1-bd32-bd365b90a0bf",
            userIdentifier: "user-GvLOSrE9UCgGMVOGL7wMFhgT",
            email: "ioueva527@gmail.com",
            planType: "plus",
            fingerprint: "fp-rotated-token"
        )
        let ownerHash = identity.ownerHash!
        let profile = AccountProfile(
            displayName: "ioueva527",
            email: "ioueva527@gmail.com",
            accountIdentifier: identity.accountIdentifier,
            planType: "plus",
            fingerprint: "fp-older-token"
        )

        let staleRollout = RolloutRateLimitObservation(
            observedAt: oldRolloutAt,
            windows: [
                UsageWindow(id: "primary", kind: .rolling(hours: 5), usedPercent: 58, resetAt: Date(timeIntervalSince1970: 1_797_709_355)),
                UsageWindow(id: "secondary", kind: .weekly, usedPercent: 23, resetAt: Date(timeIntervalSince1970: 1_798_141_350))
            ],
            planType: "plus",
            threadID: "01a28fba",
            originator: "Codex Desktop"
        )
        let freshAPIUsage = UsageSnapshot(
            windows: [
                UsageWindow(id: "primary", kind: .rolling(hours: 5), usedPercent: 35, resetAt: Date(timeIntervalSince1970: 1_797_757_965)),
                UsageWindow(id: "secondary", kind: .weekly, usedPercent: 8, resetAt: Date(timeIntervalSince1970: 1_798_324_952))
            ],
            resetCreditsAvailable: 1,
            resetCredits: [ResetCredit(id: "rc-1")],
            fetchedAt: now
        )

        let resolution = SessionAuthDriftResolver.resolve(
            runningProcess: RunningCodexProcess(pid: 10350, launchDate: launchAt),
            diskIdentity: identity,
            effectiveAuthChangedAt: tokenRefreshedAt,
            diskAccount: profile,
            desktopSnapshot: CodexDesktopAuthSnapshot(
                ownerState: .account(
                    ownerHash: ownerHash,
                    accountIdentifier: identity.accountIdentifier,
                    userIdentifier: identity.userIdentifier
                ),
                stateModifiedAt: now.addingTimeInterval(-60),
                latestDesktopThreadCreation: nil
            ),
            previousProcessBinding: nil,
            accounts: [profile],
            accountIdentities: [profile.id: identity],
            latestDesktopRollout: staleRollout,
            now: now
        )

        XCTAssertNil(resolution.drift, "Same-account OAuth refresh + early server weekly reset must never report drift")

        let effective = EffectiveUsageResolver.resolve(
            apiUsage: freshAPIUsage,
            latestRollout: staleRollout,
            drift: resolution.drift,
            lastIdentityChangeAt: nil
        )
        XCTAssertEqual(effective?.fiveHourWindow?.remainingPercent, 65, "11h-old rollout must not override fresher API 5h quota")
        XCTAssertEqual(effective?.weeklyWindow?.remainingPercent, 92, "11h-old rollout must not override fresher API weekly quota")
        XCTAssertEqual(effective?.resetCredits.count, 1)
    }

    func testDriftResolverDetectsImmediatePreTurnSplitBrainAndIgnoresCLIRollouts() {
        let launchAt = Date(timeIntervalSince1970: 1_795_497_120)
        let externalSwitchAt = Date(timeIntervalSince1970: 1_795_500_838)
        let now = externalSwitchAt.addingTimeInterval(2)

        let alphaIdentity = AccountIdentity(
            accountIdentifier: "acct-alpha",
            userIdentifier: "user-alpha",
            email: "alpha@example.com",
            planType: "plus",
            fingerprint: "fp-alpha"
        )
        let betaIdentity = AccountIdentity(
            accountIdentifier: "acct-beta",
            userIdentifier: "user-beta",
            email: "beta@example.com",
            planType: "plus",
            fingerprint: "fp-beta"
        )

        let alpha = AccountProfile(
            displayName: "alpha",
            accountIdentifier: "acct-alpha",
            fingerprint: "fp-alpha",
            quota: AccountQuota(
                primaryUsedPercent: 10,
                primaryResetsAt: Date(timeIntervalSince1970: 1_795_521_582),
                secondaryUsedPercent: 55,
                secondaryResetsAt: Date(timeIntervalSince1970: 1_795_619_862),
                planType: "plus",
                checkedAt: launchAt.addingTimeInterval(60)
            )
        )
        let beta = AccountProfile(
            displayName: "beta",
            accountIdentifier: "acct-beta",
            fingerprint: "fp-beta",
            quota: AccountQuota(
                primaryUsedPercent: 0,
                primaryResetsAt: Date(timeIntervalSince1970: 1_795_521_883),
                secondaryUsedPercent: 0,
                secondaryResetsAt: Date(timeIntervalSince1970: 1_795_678_183),
                planType: "plus",
                checkedAt: externalSwitchAt
            )
        )

        // 1. Zero post-switch turns yet (and beta is at 0%): drift is STILL detected immediately!
        let preTurn = SessionAuthDriftResolver.resolve(
            runningProcess: RunningCodexProcess(pid: 500, launchDate: launchAt),
            diskIdentity: betaIdentity,
            effectiveAuthChangedAt: externalSwitchAt,
            diskAccount: beta,
            desktopSnapshot: CodexDesktopAuthSnapshot(
                ownerState: .account(
                    ownerHash: alphaIdentity.ownerHash!,
                    accountIdentifier: "acct-alpha",
                    userIdentifier: "user-alpha"
                ),
                stateModifiedAt: launchAt.addingTimeInterval(120),
                latestDesktopThreadCreation: nil
            ),
            previousProcessBinding: nil,
            accounts: [alpha, beta],
            accountIdentities: [alpha.id: alphaIdentity, beta.id: betaIdentity],
            latestDesktopRollout: nil,
            now: now
        )

        XCTAssertEqual(preTurn.drift?.liveAccountID, alpha.id)
        XCTAssertEqual(preTurn.drift?.liveAccountName, "alpha")
        XCTAssertEqual(preTurn.drift?.diskAccountID, beta.id)
        XCTAssertEqual(preTurn.drift?.diskAccountName, "beta")
        XCTAssertEqual(preTurn.drift?.liveUsage?.fiveHourWindow?.remainingPercent, 90)
        XCTAssertEqual(preTurn.drift?.liveUsage?.weeklyWindow?.remainingPercent, 45)
        XCTAssertEqual(preTurn.drift?.liveUsage?.resetCredits, [])
        XCTAssertTrue(preTurn.drift?.bannerText(language: .chinese, hasInlineRestartAction: true).contains("alpha") == true)
        XCTAssertTrue(preTurn.drift?.bannerText(language: .chinese, hasInlineRestartAction: true).contains("beta") == true)

        // 2. When Codex Desktop IS closed (`runningProcess == nil`), stale `.codex-global-state` must NOT report drift.
        let desktopClosed = SessionAuthDriftResolver.resolve(
            runningProcess: nil,
            diskIdentity: betaIdentity,
            effectiveAuthChangedAt: externalSwitchAt,
            diskAccount: beta,
            desktopSnapshot: CodexDesktopAuthSnapshot(
                ownerState: .account(ownerHash: alphaIdentity.ownerHash!, accountIdentifier: "acct-alpha", userIdentifier: "user-alpha"),
                stateModifiedAt: launchAt,
                latestDesktopThreadCreation: nil
            ),
            previousProcessBinding: preTurn.updatedProcessBinding,
            accounts: [alpha, beta],
            accountIdentities: [alpha.id: alphaIdentity, beta.id: betaIdentity],
            latestDesktopRollout: nil,
            now: now
        )
        XCTAssertNil(desktopClosed.drift)

        // 3. Immediately after Codex Desktop relaunches (`launchDate >= externalSwitchAt`), before Electron flushes
        // `.codex-global-state`, startup boot grace prevents any false drift flicker.
        let relaunchAt = externalSwitchAt.addingTimeInterval(20)
        let bootingAfterRelaunch = SessionAuthDriftResolver.resolve(
            runningProcess: RunningCodexProcess(pid: 501, launchDate: relaunchAt),
            diskIdentity: betaIdentity,
            effectiveAuthChangedAt: externalSwitchAt,
            diskAccount: beta,
            desktopSnapshot: CodexDesktopAuthSnapshot(
                ownerState: .account(ownerHash: alphaIdentity.ownerHash!, accountIdentifier: "acct-alpha", userIdentifier: "user-alpha"),
                stateModifiedAt: relaunchAt.addingTimeInterval(1), // e.g. window-bounds flush before account/read completes
                latestDesktopThreadCreation: nil
            ),
            previousProcessBinding: preTurn.updatedProcessBinding,
            accounts: [alpha, beta],
            accountIdentities: [alpha.id: alphaIdentity, beta.id: betaIdentity],
            latestDesktopRollout: nil,
            now: relaunchAt.addingTimeInterval(3)
        )
        XCTAssertNil(bootingAfterRelaunch.drift)

        // 4. User signs into beta inside Codex Desktop UI itself without restarting PID 500 -> both disk and global-state match beta -> no drift.
        let inAppSignIn = SessionAuthDriftResolver.resolve(
            runningProcess: RunningCodexProcess(pid: 500, launchDate: launchAt),
            diskIdentity: betaIdentity,
            effectiveAuthChangedAt: externalSwitchAt,
            diskAccount: beta,
            desktopSnapshot: CodexDesktopAuthSnapshot(
                ownerState: .account(ownerHash: betaIdentity.ownerHash!, accountIdentifier: "acct-beta", userIdentifier: "user-beta"),
                stateModifiedAt: externalSwitchAt.addingTimeInterval(1),
                latestDesktopThreadCreation: nil
            ),
            previousProcessBinding: preTurn.updatedProcessBinding,
            accounts: [alpha, beta],
            accountIdentities: [alpha.id: alphaIdentity, beta.id: betaIdentity],
            latestDesktopRollout: nil,
            now: externalSwitchAt.addingTimeInterval(5)
        )
        XCTAssertNil(inAppSignIn.drift)
    }

    func testEffectiveUsageResolverOverlaysNewerIntraPollRolloutAndYieldsToNextAPIPoll() {
        let t0 = Date(timeIntervalSince1970: 1_795_500_000)
        let apiPoll1 = UsageSnapshot(
            windows: [
                UsageWindow(id: "primary", kind: .rolling(hours: 5), usedPercent: 20, resetAt: t0.addingTimeInterval(10_000)),
                UsageWindow(id: "secondary", kind: .weekly, usedPercent: 40, resetAt: t0.addingTimeInterval(400_000))
            ],
            resetCreditsAvailable: 2,
            resetCredits: [ResetCredit(id: "rc-1"), ResetCredit(id: "rc-2")],
            fetchedAt: t0
        )

        let midTurnRollout = RolloutRateLimitObservation(
            observedAt: t0.addingTimeInterval(12),
            windows: [
                UsageWindow(id: "primary", kind: .rolling(hours: 5), usedPercent: 24, resetAt: t0.addingTimeInterval(10_000)),
                UsageWindow(id: "secondary", kind: .weekly, usedPercent: 41, resetAt: t0.addingTimeInterval(400_000))
            ],
            planType: "plus",
            originator: "Codex Desktop"
        )

        let duringTurn = EffectiveUsageResolver.resolve(
            apiUsage: apiPoll1,
            latestRollout: midTurnRollout,
            drift: nil,
            lastIdentityChangeAt: nil
        )
        XCTAssertEqual(duringTurn?.fiveHourWindow?.remainingPercent, 76)
        XCTAssertEqual(duringTurn?.weeklyWindow?.remainingPercent, 59)
        XCTAssertEqual(duringTurn?.resetCredits.count, 2, "Intra-poll rollout overlay must preserve API reset credits")

        let apiPoll2 = UsageSnapshot(
            windows: [
                UsageWindow(id: "primary", kind: .rolling(hours: 5), usedPercent: 25, resetAt: t0.addingTimeInterval(10_000)),
                UsageWindow(id: "secondary", kind: .weekly, usedPercent: 1, resetAt: t0.addingTimeInterval(604_860))
            ],
            resetCreditsAvailable: 1,
            resetCredits: [ResetCredit(id: "rc-2")],
            fetchedAt: t0.addingTimeInterval(60)
        )
        let afterNextPoll = EffectiveUsageResolver.resolve(
            apiUsage: apiPoll2,
            latestRollout: midTurnRollout,
            drift: nil,
            lastIdentityChangeAt: nil
        )
        XCTAssertEqual(afterNextPoll?.fiveHourWindow?.remainingPercent, 75)
        XCTAssertEqual(afterNextPoll?.weeklyWindow?.remainingPercent, 99)
        XCTAssertEqual(afterNextPoll?.resetCredits.count, 1)
    }

    func testState5NewDesktopThreadOverridesGlobalStateWhilePreSwitchResumedThreadIsIgnoredAndUnimportedRelaunchWorks() async throws {
        let codexHome = root.appendingPathComponent("fallback-home", isDirectory: true)
        let accountsRoot = root.appendingPathComponent("fallback-accounts", isDirectory: true)
        try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)

        let authAlpha = makeAuthData(email: "alpha@example.com", accountID: "acct-alpha", userID: "user-alpha", accessToken: "tok-alpha")
        let authExternal = makeAuthData(email: "ext@example.com", accountID: "acct-ext", userID: "user-ext", accessToken: "tok-ext")
        let alphaIdentity = try AccountIdentityParser.parse(authAlpha)
        let extIdentity = try AccountIdentityParser.parse(authExternal)

        // 1. JSON global-state fallback + pre-switch thread (`createdAt < switchAt`) must NOT cause false drift when accounts match.
        let jsonState: [String: Any] = [
            "electron-renderer-content-owner": try XCTUnwrap(extIdentity.ownerHash),
            "electron-owner-atoms:\(extIdentity.ownerHash!)": [
                "account-section-import-owner:acct-ext": "user-ext"
            ]
        ]
        try JSONSerialization.data(withJSONObject: jsonState)
            .write(to: codexHome.appendingPathComponent(".codex-global-state.json"))

        let switchAt = Date(timeIntervalSince1970: 1_797_700_000)
        try writeState5SQLite(
            at: codexHome.appendingPathComponent("state_5.sqlite"),
            threads: [
                // Created BEFORE switchAt under alpha, resumed later: must be ignored!
                (id: "t-old-resumed", createdAt: Int(switchAt.timeIntervalSince1970) - 3_600, accountID: "acct-alpha", userID: "user-alpha", originator: "Codex Desktop")
            ]
        )

        let reader = CodexDesktopStateReader(codexHomeURL: codexHome)
        let alignedWithOldThread = SessionAuthDriftResolver.resolve(
            runningProcess: RunningCodexProcess(pid: 777, launchDate: switchAt.addingTimeInterval(-7_200)),
            diskIdentity: extIdentity,
            effectiveAuthChangedAt: switchAt,
            diskAccount: nil,
            desktopSnapshot: reader.readSnapshot(),
            previousProcessBinding: nil,
            accounts: [],
            accountIdentities: [:],
            latestDesktopRollout: nil,
            now: switchAt.addingTimeInterval(60)
        )
        XCTAssertNil(alignedWithOldThread.drift, "Pre-switch resumed thread creator_account_id must not trigger false drift")

        // 2. A brand-new Desktop thread created AFTER switchAt with `creator_account_id = acct-alpha` proves in-memory drift even if global-state JSON was forged.
        try writeState5SQLite(
            at: codexHome.appendingPathComponent("state_5.sqlite"),
            threads: [
                (id: "t-new-desktop", createdAt: Int(switchAt.timeIntervalSince1970) + 30, accountID: "acct-alpha", userID: "user-alpha", originator: "Codex Desktop")
            ]
        )
        let readerAfterNewThread = CodexDesktopStateReader(codexHomeURL: codexHome)
        let launcher = SyncTrackingCodexLauncher()
        let service = AccountsService(
            paths: AccountPaths(root: accountsRoot),
            launcher: launcher,
            defaultCodexHome: codexHome
        )
        let alphaProfile = try service.importSession(authAlpha)
        try authExternal.write(to: codexHome.appendingPathComponent("auth.json"), options: .atomic)

        let detectedByNewThread = SessionAuthDriftResolver.resolve(
            runningProcess: RunningCodexProcess(pid: 777, launchDate: switchAt.addingTimeInterval(-7_200)),
            diskIdentity: extIdentity,
            effectiveAuthChangedAt: switchAt,
            diskAccount: nil,
            desktopSnapshot: readerAfterNewThread.readSnapshot(),
            previousProcessBinding: nil,
            accounts: service.accounts,
            accountIdentities: [alphaProfile.id: alphaIdentity],
            latestDesktopRollout: nil,
            now: switchAt.addingTimeInterval(60)
        )
        XCTAssertEqual(detectedByNewThread.drift?.liveAccountID, alphaProfile.id)
        XCTAssertEqual(detectedByNewThread.drift?.liveAccountName, "alpha")
        XCTAssertNil(detectedByNewThread.drift?.diskAccountID)

        // 3. `relaunchForSharedAuth` works cleanly even when `auth.json` belongs to an unimported external account.
        try await service.relaunchForSharedAuth(sourceIdentity: alphaIdentity)
        XCTAssertEqual(launcher.quitCount, 1)
        XCTAssertEqual(launcher.launchCount, 1)
        XCTAssertNil(service.activeAccountID)
        let finalDisk = try AccountIdentityParser.parse(Data(contentsOf: codexHome.appendingPathComponent("auth.json")))
        XCTAssertEqual(finalDisk.accountIdentifier, "acct-ext")
    }

    // MARK: - End-to-End Runtime Coordinator Integration (including One-Click Banner Relaunch)

    func testRuntimeDetectsExternalDriftImmediatelyUpdatesDesktopRolloutBlocksResetAndRelaunchesOnBannerAction() async throws {
        _ = NSApplication.shared
        let codexHome = root.appendingPathComponent("codex-home", isDirectory: true)
        let sessionsDir = codexHome.appendingPathComponent("sessions", isDirectory: true)
        let accountsRoot = root.appendingPathComponent("accounts", isDirectory: true)
        try FileManager.default.createDirectory(at: sessionsDir, withIntermediateDirectories: true)

        let authAlpha = makeAuthData(
            email: "alpha@example.com",
            accountID: "acct-alpha",
            userID: "user-alpha",
            accessToken: "tok-alpha"
        )
        let authBeta = makeAuthData(
            email: "beta@example.com",
            accountID: "acct-beta",
            userID: "user-beta",
            accessToken: "tok-beta"
        )
        let alphaIdentity = try AccountIdentityParser.parse(authAlpha)
        let betaIdentity = try AccountIdentityParser.parse(authBeta)

        let baseNow = Date(timeIntervalSince1970: floor(Date().timeIntervalSince1970))
        var runningProcess = RunningCodexProcess(
            pid: 1001,
            launchDate: baseNow.addingTimeInterval(-7_080)
        )
        let globalStateURL = codexHome.appendingPathComponent(".codex-global-state.sqlite")
        try writeGlobalStateSQLite(
            at: globalStateURL,
            ownerHash: try XCTUnwrap(alphaIdentity.ownerHash),
            accountID: "acct-alpha",
            userID: "user-alpha"
        )

        let launcher = SyncTrackingCodexLauncher(
            onQuit: {
                // Simulate outgoing Codex Desktop (alpha) flushing an old/rotated alpha token on shutdown:
                // `relaunchForSharedAuth` must capture alpha to Vault without clobbering beta's auth.json!
                let rotatedAlpha = self.makeAuthData(
                    email: "alpha@example.com",
                    accountID: "acct-alpha",
                    userID: "user-alpha",
                    accessToken: "tok-alpha-rotated-on-quit",
                    lastRefresh: "2026-12-20T06:30:00Z"
                )
                try? rotatedAlpha.write(to: codexHome.appendingPathComponent("auth.json"), options: .atomic)
            },
            onLaunch: {
                runningProcess = RunningCodexProcess(
                    pid: 1002,
                    launchDate: baseNow.addingTimeInterval(120)
                )
                if let betaOwner = betaIdentity.ownerHash {
                    try? self.writeGlobalStateSQLite(
                        at: globalStateURL,
                        ownerHash: betaOwner,
                        accountID: "acct-beta",
                        userID: "user-beta"
                    )
                }
            }
        )

        let accountsService = AccountsService(
            paths: AccountPaths(root: accountsRoot),
            launcher: SyncFakeCodexLauncher(),
            defaultCodexHome: codexHome
        )
        let alpha = try accountsService.importSession(authAlpha)
        let beta = try accountsService.importSession(authBeta)
        try await accountsService.switchTo(alpha.id)

        // Rebuild service with the tracking launcher now that initial setup is on alpha.
        let liveAccountsService = AccountsService(
            paths: AccountPaths(root: accountsRoot),
            launcher: launcher,
            defaultCodexHome: codexHome
        )
        try liveAccountsService.load()

        let alphaPrimaryReset = baseNow.addingTimeInterval(17_382)
        let alphaWeeklyReset = baseNow.addingTimeInterval(115_662)
        let betaPrimaryReset = baseNow.addingTimeInterval(17_683)
        let betaWeeklyReset = baseNow.addingTimeInterval(173_983)
        let alphaPrimaryResetEpoch = Int(alphaPrimaryReset.timeIntervalSince1970)
        let alphaWeeklyResetEpoch = Int(alphaWeeklyReset.timeIntervalSince1970)
        let betaPrimaryResetEpoch = Int(betaPrimaryReset.timeIntervalSince1970)
        let betaWeeklyResetEpoch = Int(betaWeeklyReset.timeIntervalSince1970)

        liveAccountsService.recordSharedAuthUsageSuccess(
            credentials: CodexCredentials(accessToken: "tok-alpha", accountID: "acct-alpha"),
            snapshot: UsageSnapshot(
                windows: [
                    UsageWindow(id: "primary", kind: .rolling(hours: 5), usedPercent: 10, resetAt: alphaPrimaryReset),
                    UsageWindow(id: "secondary", kind: .weekly, usedPercent: 55, resetAt: alphaWeeklyReset)
                ],
                fetchedAt: baseNow.addingTimeInterval(-3_600)
            )
        )
        XCTAssertEqual(liveAccountsService.activeAccountID, alpha.id)

        // External tool rewrites ~/.codex/auth.json to beta while Codex Desktop (pid 1001) is still running alpha.
        let authURL = codexHome.appendingPathComponent("auth.json")
        try authBeta.write(to: authURL, options: .atomic)
        let authModifiedAt = baseNow.addingTimeInterval(-600)
        try FileManager.default.setAttributes([.modificationDate: authModifiedAt], ofItemAtPath: authURL.path)

        var resetPostCount = 0
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [SyncMockURLProtocol.self]
        config.urlCache = nil
        let usageEndpoint = URL(string: "https://sync-fixture.test/backend-api/wham/usage")!
        SyncMockURLProtocol.handler = { request in
            let body: String
            switch (request.httpMethod, request.url?.lastPathComponent) {
            case ("GET", "usage"):
                body = """
                {
                  "rate_limit": {
                    "primary_window": {"used_percent": 0, "limit_window_seconds": 18000, "reset_at": \(betaPrimaryResetEpoch)},
                    "secondary_window": {"used_percent": 44, "limit_window_seconds": 604800, "reset_at": \(betaWeeklyResetEpoch)}
                  },
                  "rate_limit_reset_credits": {"available_count": 1}
                }
                """
            case ("GET", "rate-limit-reset-credits"):
                body = #"{"available_count":1,"credits":[{"id":"beta-credit","status":"available","expires_at":null}]}"#
            case ("POST", "consume"):
                resetPostCount += 1
                body = #"{"code":"reset"}"#
            default:
                body = "{}"
            }
            let response = HTTPURLResponse(
                url: request.url ?? usageEndpoint,
                statusCode: 200,
                httpVersion: nil,
                headerFields: ["Content-Type": "application/json"]
            )!
            return (response, Data(body.utf8))
        }
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let suiteName = "SessionAuthSyncTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(AppLanguage.chinese.rawValue, forKey: AppLanguage.storageKey)
        defaults.set(false, forKey: AppAnimationPreference.storageKey)
        defaults.set(true, forKey: NotchDisplayPreference.storageKey)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let viewModel = NotchViewModel()
        let dialogs = ResetCreditDialogPresenter()
        let windowController = NotchWindowController()
        let coordinator = NotchRuntimeCoordinator(
            windowController: windowController,
            authReader: CodexAuthReader(codexHome: codexHome),
            sessionStore: ActiveSessionStore(),
            urlSession: session,
            usageEndpoint: usageEndpoint,
            nowProvider: { baseNow.addingTimeInterval(150) },
            runningCodexProcessProvider: { runningProcess },
            userDefaults: defaults,
            viewModel: viewModel,
            resetDialogs: dialogs,
            accountsService: liveAccountsService
        )
        liveAccountsService.onActiveAccountChanged = { [weak coordinator] in
            coordinator?.reloadCodexHome()
        }
        defer {
            coordinator.stop()
            dialogs.dismiss()
            windowController.close()
        }

        coordinator.start()

        // 1. Even BEFORE any rollout turn runs, drift is detected immediately via `.codex-global-state.sqlite`!
        try await waitUntil {
            liveAccountsService.activeAccountID == beta.id
                && viewModel.sessionAuthDrift != nil
                && self.usage(in: viewModel.state)?.fiveHourWindow?.remainingPercent == 90
                && self.usage(in: viewModel.state)?.weeklyWindow?.remainingPercent == 45
        }
        XCTAssertEqual(viewModel.sessionAuthDrift?.liveAccountName, "alpha")
        XCTAssertEqual(viewModel.sessionAuthDrift?.diskAccountName, "beta")
        XCTAssertEqual(usage(in: viewModel.state)?.resetCredits, [])

        // Reset credit redemption must be blocked during split-brain.
        viewModel.onUseResetCredit(ResetCredit(id: "beta-credit"))
        try await Task.sleep(nanoseconds: 50_000_000)
        XCTAssertFalse(dialogs.isPresenting)
        XCTAssertEqual(resetPostCount, 0)

        // 2. A terminal CLI turn (`originator: "codex_cli_rs"`) using beta must NOT clear Desktop drift or pollute alpha's quota.
        let isoFormatter = ISO8601DateFormatter()
        isoFormatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let cliRollout = sessionsDir.appendingPathComponent("cli.jsonl")
        let cliTurn = """
        {"timestamp":"\(isoFormatter.string(from: baseNow.addingTimeInterval(-50)))","type":"session_meta","payload":{"id":"t-cli","cwd":"/tmp/app","originator":"codex_cli_rs"}}
        {"timestamp":"\(isoFormatter.string(from: baseNow.addingTimeInterval(-49)))","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":0,"window_minutes":300,"resets_at":\(betaPrimaryResetEpoch)},"secondary":{"used_percent":44,"window_minutes":10080,"resets_at":\(betaWeeklyResetEpoch)},"plan_type":"plus"}}}

        """
        try Data(cliTurn.utf8).write(to: cliRollout, options: .atomic)
        try await Task.sleep(nanoseconds: 250_000_000)
        XCTAssertNotNil(viewModel.sessionAuthDrift, "CLI session must not clear Desktop session auth drift")
        XCTAssertEqual(usage(in: viewModel.state)?.weeklyWindow?.remainingPercent, 45)

        // 3. A Codex Desktop turn on alpha updates alpha's live quota in real time.
        let desktopRollout = sessionsDir.appendingPathComponent("desktop.jsonl")
        let desktopTurn = """
        {"timestamp":"\(isoFormatter.string(from: baseNow.addingTimeInterval(-30)))","type":"session_meta","payload":{"id":"t-desktop","cwd":"/tmp/app","originator":"Codex Desktop"}}
        {"timestamp":"\(isoFormatter.string(from: baseNow.addingTimeInterval(-25)))","type":"event_msg","payload":{"type":"token_count","rate_limits":{"limit_id":"codex","primary":{"used_percent":15,"window_minutes":300,"resets_at":\(alphaPrimaryResetEpoch)},"secondary":{"used_percent":56,"window_minutes":10080,"resets_at":\(alphaWeeklyResetEpoch)},"plan_type":"plus"}}}

        """
        try Data(desktopTurn.utf8).write(to: desktopRollout, options: .atomic)

        try await waitUntil {
            self.usage(in: viewModel.state)?.fiveHourWindow?.remainingPercent == 85
                && self.usage(in: viewModel.state)?.weeklyWindow?.remainingPercent == 44
        }

        // 4. Clicking the one-click `立即重启` banner action quits & relaunches Codex Desktop, preserves beta's
        // `auth.json` (while saving alpha's shutdown-rotated token to Vault), clears drift, and restores beta's quota + reset credits.
        viewModel.onRelaunchCodexForAuthDrift()

        try await waitUntil {
            launcher.quitCount == 1
                && launcher.launchCount == 1
                && viewModel.sessionAuthDrift == nil
                && self.usage(in: viewModel.state)?.fiveHourWindow?.remainingPercent == 100
                && self.usage(in: viewModel.state)?.weeklyWindow?.remainingPercent == 56
                && self.usage(in: viewModel.state)?.resetCredits.count == 1
        }

        let finalDiskIdentity = try AccountIdentityParser.parse(Data(contentsOf: authURL))
        XCTAssertEqual(finalDiskIdentity.accountIdentifier, "acct-beta")
        let savedAlphaCreds = try CodexAuthReader.credentials(from: liveAccountsService.vault.retrieve(alpha.id))
        XCTAssertEqual(savedAlphaCreds.accessToken, "tok-alpha-rotated-on-quit")
    }

    // MARK: - Helpers

    private func usage(in state: NotchPresentationState) -> UsageSnapshot? {
        switch state {
        case .hidden: return nil
        case let .quotaCompact(usage), let .workingCompact(_, _, usage), let .completedCompact(_, usage):
            return usage
        case let .expanded(content):
            return content.usage
        }
    }

    private func waitUntil(
        _ condition: () -> Bool,
        file: StaticString = #filePath,
        line: UInt = #line
    ) async throws {
        let deadline = Date().addingTimeInterval(4)
        while !condition() && Date() < deadline {
            try await Task.sleep(nanoseconds: 20_000_000)
        }
        _ = try XCTUnwrap(condition() ? true : nil, "Timed out waiting for expected runtime state", file: file, line: line)
    }

    private func makeAuthData(
        email: String,
        accountID: String,
        userID: String = "user-default",
        accessToken: String,
        plan: String = "plus",
        lastRefresh: String = "2026-11-18T16:09:36Z"
    ) -> Data {
        let header = base64URL(#"{"alg":"none","typ":"JWT"}"#)
        let payloadJSON = """
        {"email":"\(email)","https://api.openai.com/auth":{"chatgpt_account_id":"\(accountID)","chatgpt_user_id":"\(userID)","chatgpt_plan_type":"\(plan)"}}
        """
        let idToken = "\(header).\(base64URL(payloadJSON)).sig"
        let rootObject: [String: Any] = [
            "auth_mode": "chatgpt",
            "last_refresh": lastRefresh,
            "tokens": [
                "id_token": idToken,
                "access_token": accessToken,
                "account_id": accountID
            ]
        ]
        return try! JSONSerialization.data(withJSONObject: rootObject, options: [.sortedKeys])
    }

    private func base64URL(_ text: String) -> String {
        Data(text.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }

    private func writeGlobalStateSQLite(
        at url: URL,
        ownerHash: String,
        accountID: String,
        userID: String
    ) throws {
        try? FileManager.default.removeItem(at: url)
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw NSError(domain: "SessionAuthSyncTests", code: 1)
        }
        defer { sqlite3_close(db) }

        let statements = [
            "PRAGMA user_version = 1;",
            "CREATE TABLE settings (scope TEXT NOT NULL, key TEXT NOT NULL, value TEXT NOT NULL, PRIMARY KEY (scope, key));",
            "INSERT INTO settings (scope, key, value) VALUES ('global', 'electron-renderer-content-owner', '\"\(ownerHash)\"');",
            "INSERT INTO settings (scope, key, value) VALUES ('electron-owner-atoms:\(ownerHash)', 'account-section-import-owner:\(accountID)', '\"\(userID)\"');"
        ]
        for sql in statements {
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "SessionAuthSyncTests", code: 2)
            }
        }
    }

    private func writeState5SQLite(
        at url: URL,
        threads: [(id: String, createdAt: Int, accountID: String, userID: String, originator: String)]
    ) throws {
        try? FileManager.default.removeItem(at: url)
        var db: OpaquePointer?
        guard sqlite3_open(url.path, &db) == SQLITE_OK, let db else {
            if let db { sqlite3_close(db) }
            throw NSError(domain: "SessionAuthSyncTests", code: 3)
        }
        defer { sqlite3_close(db) }

        guard sqlite3_exec(
            db,
            "CREATE TABLE threads (id TEXT PRIMARY KEY, created_at INTEGER, creator_account_id TEXT, creator_user_id TEXT, originator TEXT, title TEXT);",
            nil,
            nil,
            nil
        ) == SQLITE_OK else {
            throw NSError(domain: "SessionAuthSyncTests", code: 4)
        }

        for thread in threads {
            let sql = "INSERT INTO threads (id, created_at, creator_account_id, creator_user_id, originator, title) VALUES ('\(thread.id)', \(thread.createdAt), '\(thread.accountID)', '\(thread.userID)', '\(thread.originator)', 'Test');"
            guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else {
                throw NSError(domain: "SessionAuthSyncTests", code: 5)
            }
        }
    }
}

private final class SyncFakeCodexLauncher: CodexLaunching {
    func quit() async {}
    func launchShared() async throws {}
}

private final class SyncTrackingCodexLauncher: CodexLaunching {
    private(set) var quitCount = 0
    private(set) var launchCount = 0
    private let onQuit: () -> Void
    private let onLaunch: () -> Void

    init(onQuit: @escaping () -> Void = {}, onLaunch: @escaping () -> Void = {}) {
        self.onQuit = onQuit
        self.onLaunch = onLaunch
    }

    func quit() async {
        quitCount += 1
        onQuit()
    }

    func launchShared() async throws {
        launchCount += 1
        onLaunch()
    }
}

private final class SyncMockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) -> (HTTPURLResponse, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.badServerResponse))
            return
        }
        let (response, data) = handler(request)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: data)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
