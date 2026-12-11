import AppKit
import Foundation
import XCTest
@testable import CodexNotch

final class CodexOAuthTokenRefreshTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        root = FileManager.default.temporaryDirectory
            .appendingPathComponent("codexnotch-oauth-refresh-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        OAuthRefreshMockURLProtocol.handler = nil
        try? FileManager.default.removeItem(at: root)
    }

    // MARK: - Standby Account Auto-Refresh Recovery

    @MainActor
    func testStandbyAccount401RefreshesOAuthTokenPersistsVaultAndRecoversAvailable() async throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let expiredExp = now.addingTimeInterval(-3_600)
        let freshExp = now.addingTimeInterval(10 * 86_400)

        let oldAccessJWT = makeJWT(claims: [
            "client_id": "app_EMoamEEZ73f0CkXaXp7hrann",
            "iat": Int(now.addingTimeInterval(-11 * 86_400).timeIntervalSince1970),
            "exp": Int(expiredExp.timeIntervalSince1970)
        ])
        let newAccessJWT = makeJWT(claims: [
            "client_id": "app_EMoamEEZ73f0CkXaXp7hrann",
            "iat": Int(now.timeIntervalSince1970),
            "exp": Int(freshExp.timeIntervalSince1970)
        ])
        let newIDToken = makeIDToken(
            email: "fengdwx@example.com",
            accountID: "acct-feng",
            plan: "plus",
            iat: now
        )

        let activeAuth = makeAuthData(
            email: "active@example.com",
            accountID: "acct-active",
            accessToken: "tok-active",
            refreshToken: "rt-active"
        )
        let standbyAuth = makeAuthData(
            email: "fengdwx@example.com",
            accountID: "acct-feng",
            accessToken: oldAccessJWT,
            refreshToken: "rt-feng-old",
            lastRefresh: "2026-11-30T14:44:55Z",
            extraTokenFields: [
                "login_owner_id": "owner-123",
                "oauth_provenance": [
                    "issuer": "https://auth.openai.com",
                    "client_id": "app_EMoamEEZ73f0CkXaXp7hrann"
                ]
            ]
        )

        let (service, sharedHome, usageEndpoint, tokenEndpoint) = try makeService(
            isCodexRunning: true,
            now: now
        )
        let active = try service.importSession(activeAuth)
        let standby = try service.importSession(standbyAuth)
        try await service.switchTo(active.id)

        var tokenRefreshCalls = 0
        var capturedRefreshBody: [String: Any]?
        var usageCallsByToken: [String: Int] = [:]
        let healthyJSON = makeUsageJSON(fiveHourUsed: 15, weeklyUsed: 30)

        OAuthRefreshMockURLProtocol.handler = { request in
            if request.url == tokenEndpoint {
                tokenRefreshCalls += 1
                XCTAssertEqual(request.httpMethod, "POST")
                XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
                capturedRefreshBody = self.readJSONBody(of: request)
                let body = """
                {
                  "access_token": "\(newAccessJWT)",
                  "id_token": "\(newIDToken)",
                  "refresh_token": "rt-feng-rotated"
                }
                """
                return (.success(self.httpResponse(url: tokenEndpoint, status: 200)), Data(body.utf8))
            }

            if request.url == usageEndpoint {
                let bearer = request.value(forHTTPHeaderField: "Authorization")?
                    .replacingOccurrences(of: "Bearer ", with: "") ?? ""
                usageCallsByToken[bearer, default: 0] += 1
                if bearer == oldAccessJWT {
                    return (.success(self.httpResponse(url: usageEndpoint, status: 401)), Data())
                }
                if bearer == newAccessJWT {
                    return (.success(self.httpResponse(url: usageEndpoint, status: 200)), healthyJSON)
                }
                return (.success(self.httpResponse(url: usageEndpoint, status: 500)), Data())
            }
            return (.success(self.httpResponse(url: request.url ?? usageEndpoint, status: 200)), Data(#"{"available_count":0,"credits":[]}"#.utf8))
        }

        try await service.refreshQuota(for: standby.id)

        XCTAssertEqual(tokenRefreshCalls, 1)
        XCTAssertEqual(capturedRefreshBody?["grant_type"] as? String, "refresh_token")
        XCTAssertEqual(capturedRefreshBody?["client_id"] as? String, "app_EMoamEEZ73f0CkXaXp7hrann")
        XCTAssertEqual(capturedRefreshBody?["refresh_token"] as? String, "rt-feng-old")
        XCTAssertEqual(capturedRefreshBody?["refresh_reason"] as? String, "unauthorized_recovery")
        XCTAssertEqual(usageCallsByToken[oldAccessJWT], 1)
        XCTAssertEqual(usageCallsByToken[newAccessJWT], 1)

        let updated = try XCTUnwrap(service.account(withID: standby.id))
        XCTAssertEqual(updated.resolvedAvailabilityStatus, .available)
        XCTAssertTrue(updated.isUsableAccount)
        XCTAssertTrue(updated.isAvailableForPool)
        XCTAssertEqual(updated.quota?.primaryRemainingPercent, 85)
        XCTAssertEqual(updated.quota?.secondaryRemainingPercent, 70)
        XCTAssertFalse(service.failedQuotaAccountIDs.contains(standby.id))

        // Verify Vault atomically persisted rotated tokens while preserving non-token metadata.
        let storedVaultData = try service.vault.retrieve(standby.id)
        let storedRoot = try XCTUnwrap(
            JSONSerialization.jsonObject(with: storedVaultData) as? [String: Any]
        )
        let storedTokens = try XCTUnwrap(storedRoot["tokens"] as? [String: Any])
        XCTAssertEqual(storedTokens["access_token"] as? String, newAccessJWT)
        XCTAssertEqual(storedTokens["refresh_token"] as? String, "rt-feng-rotated")
        XCTAssertEqual(storedTokens["id_token"] as? String, newIDToken)
        XCTAssertEqual(storedTokens["login_owner_id"] as? String, "owner-123")
        XCTAssertEqual(storedTokens["account_id"] as? String, "acct-feng")
        XCTAssertNotNil(storedRoot["last_refresh"] as? String)
        XCTAssertFalse(AccountAuthFreshness.parse(storedVaultData).isExpired(at: now))

        // Verify shared `~/.codex/auth.json` was untouched (still holds active account).
        let sharedAfter = try Data(contentsOf: sharedHome.appendingPathComponent("auth.json"))
        let sharedIdentity = try AccountIdentityParser.parse(sharedAfter)
        XCTAssertEqual(sharedIdentity.accountIdentifier, "acct-active")
    }

    // MARK: - Permanent vs Transient OAuth Failure Classification

    @MainActor
    func testPermanentOAuthRejectionsMarkAccountReauthRequiredAndKeepCachedQuota() async throws {
        let permanentCases: [(Int, String, CodexTokenRefreshFailureReason)] = [
            (401, #"{"error":"refresh_token_expired"}"#, .expired),
            (401, #"{"error":{"code":"refresh_token_reused"}}"#, .reused),
            (401, #"{"code":"refresh_token_invalidated"}"#, .revoked),
            (400, #"{"error":"refresh_token_revoked"}"#, .revoked),
            (400, #"{"error":"invalid_grant"}"#, .invalidGrant),
            (401, #"{"error":"unknown_auth_failure"}"#, .unauthorized)
        ]

        for (status, errorBody, expectedReason) in permanentCases {
            XCTAssertEqual(
                CodexOAuthTokenRefresher.classifyFailure(statusCode: status, body: Data(errorBody.utf8)),
                .permanent(expectedReason)
            )
        }

        let (service, _, usageEndpoint, tokenEndpoint) = try makeService(isCodexRunning: true)
        let standby = try service.importSession(
            makeAuthData(email: "revoked@example.com", accountID: "acct-revoked", accessToken: "tok-rev", refreshToken: "rt-rev")
        )
        let noRefresh = try service.importSession(
            makeAuthData(email: "noref@example.com", accountID: "acct-noref", accessToken: "tok-noref", refreshToken: nil)
        )

        let healthyJSON = makeUsageJSON(fiveHourUsed: 10, weeklyUsed: 20)
        var shouldReturn401 = false
        var tokenCalls = 0

        OAuthRefreshMockURLProtocol.handler = { request in
            if request.url == tokenEndpoint {
                tokenCalls += 1
                return (
                    .success(self.httpResponse(url: tokenEndpoint, status: 401)),
                    Data(#"{"error":{"code":"refresh_token_reused"}}"#.utf8)
                )
            }
            if shouldReturn401 {
                return (.success(self.httpResponse(url: usageEndpoint, status: 401)), Data())
            }
            return (.success(self.httpResponse(url: usageEndpoint, status: 200)), healthyJSON)
        }

        // Seed cached quota first
        try await service.refreshQuota(for: standby.id)
        try await service.refreshQuota(for: noRefresh.id)
        XCTAssertEqual(service.account(withID: standby.id)?.quota?.secondaryRemainingPercent, 80)

        shouldReturn401 = true
        do {
            try await service.refreshQuota(for: standby.id)
            XCTFail("Expected permanent refresh error")
        } catch let error as CodexTokenRefreshError {
            XCTAssertEqual(error, .permanent(.reused))
        }

        let afterRevoked = try XCTUnwrap(service.account(withID: standby.id))
        XCTAssertEqual(afterRevoked.resolvedAvailabilityStatus, .reauthRequired)
        XCTAssertFalse(afterRevoked.isUsableAccount)
        XCTAssertEqual(afterRevoked.quota?.secondaryRemainingPercent, 80)
        XCTAssertFalse(service.failedQuotaAccountIDs.contains(standby.id))
        XCTAssertEqual(tokenCalls, 1)

        // Account without a refresh_token goes directly to .reauthRequired without hitting /oauth/token.
        do {
            try await service.refreshQuota(for: noRefresh.id)
            XCTFail("Expected missingRefreshToken error")
        } catch let error as CodexTokenRefreshError {
            XCTAssertEqual(error, .missingRefreshToken)
        }
        XCTAssertEqual(tokenCalls, 1)
        XCTAssertEqual(service.account(withID: noRefresh.id)?.resolvedAvailabilityStatus, .reauthRequired)
    }

    @MainActor
    func testTransientOAuthRefreshFailuresDoNotMarkAccountSignedOut() async throws {
        let (service, _, usageEndpoint, tokenEndpoint) = try makeService(isCodexRunning: true)
        let standby = try service.importSession(
            makeAuthData(email: "transient@example.com", accountID: "acct-trans", accessToken: "tok-trans", refreshToken: "rt-trans")
        )

        let transientOutcomes: [Result<HTTPURLResponse, Error>] = [
            .success(httpResponse(url: tokenEndpoint, status: 500)),
            .success(httpResponse(url: tokenEndpoint, status: 429)),
            .success(httpResponse(url: tokenEndpoint, status: 503)),
            .failure(URLError(.timedOut))
        ]

        for outcome in transientOutcomes {
            OAuthRefreshMockURLProtocol.handler = { request in
                if request.url == tokenEndpoint {
                    return (outcome, Data(#"{"error":"server_error"}"#.utf8))
                }
                return (.success(self.httpResponse(url: usageEndpoint, status: 401)), Data())
            }

            do {
                try await service.refreshQuota(for: standby.id)
                XCTFail("Expected transient refresh error")
            } catch {}

            let account = try XCTUnwrap(service.account(withID: standby.id))
            XCTAssertEqual(account.resolvedAvailabilityStatus, .available)
            XCTAssertTrue(account.isUsableAccount)
            XCTAssertTrue(service.failedQuotaAccountIDs.contains(standby.id))
        }
    }

    @MainActor
    func testRotatedRefreshTokenIsPersistedEvenWhenUsageRetryFails() async throws {
        let (service, _, usageEndpoint, tokenEndpoint) = try makeService(isCodexRunning: true)
        let standby = try service.importSession(
            makeAuthData(email: "retryfail@example.com", accountID: "acct-retry", accessToken: "tok-old", refreshToken: "rt-old")
        )

        OAuthRefreshMockURLProtocol.handler = { request in
            if request.url == tokenEndpoint {
                let body = #"{"access_token":"tok-rotated","refresh_token":"rt-rotated"}"#
                return (.success(self.httpResponse(url: tokenEndpoint, status: 200)), Data(body.utf8))
            }
            let bearer = request.value(forHTTPHeaderField: "Authorization")?
                .replacingOccurrences(of: "Bearer ", with: "") ?? ""
            if bearer == "tok-old" {
                return (.success(self.httpResponse(url: usageEndpoint, status: 401)), Data())
            }
            return (.success(self.httpResponse(url: usageEndpoint, status: 500)), Data())
        }

        do {
            try await service.refreshQuota(for: standby.id)
            XCTFail("Expected 500 on usage retry")
        } catch let error as CodexUsageError {
            XCTAssertEqual(error, .httpStatus(500))
        }

        // Rotated refresh_token MUST already be persisted in Vault and account must stay .available.
        let vaultData = try service.vault.retrieve(standby.id)
        let vaultRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: vaultData) as? [String: Any])
        let vaultTokens = try XCTUnwrap(vaultRoot["tokens"] as? [String: Any])
        XCTAssertEqual(vaultTokens["access_token"] as? String, "tok-rotated")
        XCTAssertEqual(vaultTokens["refresh_token"] as? String, "rt-rotated")
        XCTAssertEqual(service.account(withID: standby.id)?.resolvedAvailabilityStatus, .available)
        XCTAssertTrue(service.failedQuotaAccountIDs.contains(standby.id))
    }

    @MainActor
    func testSecond401AfterSuccessfulTokenRefreshMarksReauthRequiredWithoutLooping() async throws {
        let (service, _, usageEndpoint, tokenEndpoint) = try makeService(isCodexRunning: true)
        let standby = try service.importSession(
            makeAuthData(email: "still401@example.com", accountID: "acct-401", accessToken: "tok-1", refreshToken: "rt-1")
        )

        var tokenCalls = 0
        OAuthRefreshMockURLProtocol.handler = { request in
            if request.url == tokenEndpoint {
                tokenCalls += 1
                let body = #"{"access_token":"tok-2","refresh_token":"rt-2"}"#
                return (.success(self.httpResponse(url: tokenEndpoint, status: 200)), Data(body.utf8))
            }
            return (.success(self.httpResponse(url: usageEndpoint, status: 401)), Data())
        }

        do {
            try await service.refreshQuota(for: standby.id)
            XCTFail("Expected second 401 to throw")
        } catch let error as CodexUsageError {
            XCTAssertEqual(error, .reauthenticationRequired)
        }

        XCTAssertEqual(tokenCalls, 1, "Must never loop infinitely when fresh access token also gets 401")
        XCTAssertEqual(service.account(withID: standby.id)?.resolvedAvailabilityStatus, .reauthRequired)
    }

    // MARK: - Single-Flight Concurrency & Switch Coordination

    @MainActor
    func testConcurrentQuotaRefreshesDeduplicateSingleFlightOAuthCall() async throws {
        let (service, _, usageEndpoint, tokenEndpoint) = try makeService(isCodexRunning: true)
        let standby = try service.importSession(
            makeAuthData(email: "conc@example.com", accountID: "acct-conc", accessToken: "tok-old", refreshToken: "rt-old")
        )

        let lock = NSLock()
        var tokenCalls = 0
        let healthyJSON = makeUsageJSON(fiveHourUsed: 25, weeklyUsed: 40)

        OAuthRefreshMockURLProtocol.handler = { request in
            if request.url == tokenEndpoint {
                lock.lock()
                tokenCalls += 1
                lock.unlock()
                Thread.sleep(forTimeInterval: 0.15)
                let body = #"{"access_token":"tok-fresh","refresh_token":"rt-fresh"}"#
                return (.success(self.httpResponse(url: tokenEndpoint, status: 200)), Data(body.utf8))
            }
            let bearer = request.value(forHTTPHeaderField: "Authorization")?
                .replacingOccurrences(of: "Bearer ", with: "") ?? ""
            if bearer == "tok-fresh" {
                return (.success(self.httpResponse(url: usageEndpoint, status: 200)), healthyJSON)
            }
            return (.success(self.httpResponse(url: usageEndpoint, status: 401)), Data())
        }

        async let r1: Void = service.refreshQuota(for: standby.id)
        async let r2: Void = service.refreshQuota(for: standby.id)
        async let r3: Void = service.refreshQuota(for: standby.id)
        _ = try await (r1, r2, r3)

        XCTAssertEqual(tokenCalls, 1, "Single-use refresh_token must be submitted at most once across concurrent refreshes")
        XCTAssertEqual(service.account(withID: standby.id)?.resolvedAvailabilityStatus, .available)
        XCTAssertEqual(service.account(withID: standby.id)?.quota?.secondaryRemainingPercent, 60)
    }

    @MainActor
    func testSwitchToAwaitsInFlightTokenRefreshAndWritesRotatedCredentials() async throws {
        let (service, sharedHome, usageEndpoint, tokenEndpoint) = try makeService(isCodexRunning: true)
        let active = try service.importSession(
            makeAuthData(email: "active@example.com", accountID: "acct-active", accessToken: "tok-active", refreshToken: "rt-active")
        )
        let target = try service.importSession(
            makeAuthData(email: "target@example.com", accountID: "acct-target", accessToken: "tok-old", refreshToken: "rt-old")
        )
        try await service.switchTo(active.id)

        let stateLock = NSLock()
        var refreshStarted = false
        let allowRefreshFinish = DispatchSemaphore(value: 0)
        let healthyJSON = makeUsageJSON(fiveHourUsed: 5, weeklyUsed: 10)

        OAuthRefreshMockURLProtocol.handler = { request in
            if request.url == tokenEndpoint {
                stateLock.lock()
                refreshStarted = true
                stateLock.unlock()
                _ = allowRefreshFinish.wait(timeout: .now() + 3)
                let body = #"{"access_token":"tok-rotated","refresh_token":"rt-rotated"}"#
                return (.success(self.httpResponse(url: tokenEndpoint, status: 200)), Data(body.utf8))
            }
            let bearer = request.value(forHTTPHeaderField: "Authorization")?
                .replacingOccurrences(of: "Bearer ", with: "") ?? ""
            if bearer == "tok-rotated" {
                return (.success(self.httpResponse(url: usageEndpoint, status: 200)), healthyJSON)
            }
            return (.success(self.httpResponse(url: usageEndpoint, status: 401)), Data())
        }

        let refreshTask = Task { try await service.refreshQuota(for: target.id) }
        try await waitUntil {
            stateLock.lock()
            defer { stateLock.unlock() }
            return refreshStarted
        }

        let switchTask = Task { try await service.switchTo(target.id) }
        try await Task.sleep(nanoseconds: 50_000_000)
        allowRefreshFinish.signal()

        try await switchTask.value
        try await refreshTask.value

        let sharedData = try Data(contentsOf: sharedHome.appendingPathComponent("auth.json"))
        let sharedRoot = try XCTUnwrap(JSONSerialization.jsonObject(with: sharedData) as? [String: Any])
        let sharedTokens = try XCTUnwrap(sharedRoot["tokens"] as? [String: Any])
        XCTAssertEqual(sharedTokens["access_token"] as? String, "tok-rotated")
        XCTAssertEqual(sharedTokens["refresh_token"] as? String, "rt-rotated")
    }

    @MainActor
    func testRefreshStaleQuotasHealsPreviouslyMarkedReauthRequiredStandbyAccount() async throws {
        let (service, _, usageEndpoint, tokenEndpoint) = try makeService(isCodexRunning: true)
        let standby = try service.importSession(
            makeAuthData(email: "healed@example.com", accountID: "acct-heal", accessToken: "tok-old", refreshToken: "rt-old")
        )

        // First simulate an earlier permanent failure marking the account `.reauthRequired`.
        OAuthRefreshMockURLProtocol.handler = { request in
            if request.url == tokenEndpoint {
                return (.success(self.httpResponse(url: tokenEndpoint, status: 401)), Data(#"{"error":"refresh_token_expired"}"#.utf8))
            }
            return (.success(self.httpResponse(url: usageEndpoint, status: 401)), Data())
        }
        try? await service.refreshQuota(for: standby.id)
        XCTAssertEqual(service.account(withID: standby.id)?.resolvedAvailabilityStatus, .reauthRequired)

        // Now token refresh succeeds on drawer open (`refreshStaleQuotas`), healing `.reauthRequired` -> `.available`.
        let healthyJSON = makeUsageJSON(fiveHourUsed: 8, weeklyUsed: 18)
        OAuthRefreshMockURLProtocol.handler = { request in
            if request.url == tokenEndpoint {
                let body = #"{"access_token":"tok-healed","refresh_token":"rt-healed"}"#
                return (.success(self.httpResponse(url: tokenEndpoint, status: 200)), Data(body.utf8))
            }
            let bearer = request.value(forHTTPHeaderField: "Authorization")?
                .replacingOccurrences(of: "Bearer ", with: "") ?? ""
            if bearer == "tok-healed" {
                return (.success(self.httpResponse(url: usageEndpoint, status: 200)), healthyJSON)
            }
            return (.success(self.httpResponse(url: usageEndpoint, status: 401)), Data())
        }

        await service.refreshStaleQuotas(ttl: 120)

        let healed = try XCTUnwrap(service.account(withID: standby.id))
        XCTAssertEqual(healed.resolvedAvailabilityStatus, .available)
        XCTAssertEqual(healed.quota?.secondaryRemainingPercent, 82)
    }

    @MainActor
    func testActiveAccountRunningCodexDefersWithinPostSwitchGraceAndEightDayThreshold() async throws {
        var currentNow = Date(timeIntervalSince1970: 1_800_000_000)
        let (service, sharedHome, _, tokenEndpoint) = try makeService(
            isCodexRunning: true,
            nowProvider: { currentNow }
        )

        let freshJWT = makeJWT(claims: [
            "iat": Int(currentNow.addingTimeInterval(-3_600).timeIntervalSince1970),
            "exp": Int(currentNow.addingTimeInterval(9 * 86_400).timeIntervalSince1970)
        ])
        let activeAuth = makeAuthData(
            email: "grace@example.com",
            accountID: "acct-grace",
            accessToken: freshJWT,
            refreshToken: "rt-grace",
            lastRefresh: iso8601(currentNow.addingTimeInterval(-3_600))
        )
        let active = try service.importSession(activeAuth)
        try await service.switchTo(active.id)

        var tokenCalls = 0
        OAuthRefreshMockURLProtocol.handler = { request in
            if request.url == tokenEndpoint { tokenCalls += 1 }
            return (.success(self.httpResponse(url: tokenEndpoint, status: 500)), Data())
        }

        // 5 seconds after switch -> inside 20s startup grace window -> deferred.
        currentNow = currentNow.addingTimeInterval(5)
        let duringGrace = await service.recoverSharedAuthAfterUnauthorized(
            failedCredentials: CodexCredentials(accessToken: freshJWT, accountID: "acct-grace"),
            previousFingerprint: CodexAuthReader(codexHome: sharedHome).authFileFingerprint()
        )
        XCTAssertEqual(duringGrace, .deferredToRunningCodex)

        // Past grace window, but `last_refresh` is >8 days old (even though `exp` is still in future) -> deferred.
        currentNow = currentNow.addingTimeInterval(60)
        let agedAuth = makeAuthData(
            email: "grace@example.com",
            accountID: "acct-grace",
            accessToken: freshJWT,
            refreshToken: "rt-grace",
            lastRefresh: iso8601(currentNow.addingTimeInterval(-(8 * 86_400 + 600)))
        )
        try agedAuth.write(to: sharedHome.appendingPathComponent("auth.json"), options: .atomic)
        let agedRecovery = await service.recoverSharedAuthAfterUnauthorized(
            failedCredentials: CodexCredentials(accessToken: freshJWT, accountID: "acct-grace"),
            previousFingerprint: CodexAuthReader(codexHome: sharedHome).authFileFingerprint()
        )
        XCTAssertEqual(agedRecovery, .deferredToRunningCodex)
        XCTAssertEqual(tokenCalls, 0)
    }

    @MainActor
    func testIdleActiveRefreshDoesNotOverwriteExternallyReplacedSharedAuth() async throws {
        let (service, sharedHome, usageEndpoint, tokenEndpoint) = try makeService(isCodexRunning: false)
        let active = try service.importSession(
            makeAuthData(email: "cas@example.com", accountID: "acct-cas", accessToken: "tok-old", refreshToken: "rt-old")
        )
        try await service.switchTo(active.id)

        let externalOtherAuth = makeAuthData(
            email: "other@example.com",
            accountID: "acct-other-ext",
            accessToken: "tok-other-ext",
            refreshToken: "rt-other-ext"
        )
        let healthyJSON = makeUsageJSON(fiveHourUsed: 10, weeklyUsed: 20)

        OAuthRefreshMockURLProtocol.handler = { request in
            if request.url == tokenEndpoint {
                // External tool overwrites ~/.codex/auth.json while /oauth/token is in flight.
                try? externalOtherAuth.write(to: sharedHome.appendingPathComponent("auth.json"), options: .atomic)
                let body = #"{"access_token":"tok-new","refresh_token":"rt-new"}"#
                return (.success(self.httpResponse(url: tokenEndpoint, status: 200)), Data(body.utf8))
            }
            let bearer = request.value(forHTTPHeaderField: "Authorization")?
                .replacingOccurrences(of: "Bearer ", with: "") ?? ""
            if bearer == "tok-new" {
                return (.success(self.httpResponse(url: usageEndpoint, status: 200)), healthyJSON)
            }
            return (.success(self.httpResponse(url: usageEndpoint, status: 401)), Data())
        }

        try await service.refreshQuota(for: active.id)

        // Vault got the rotated token for `acct-cas`, while `~/.codex/auth.json` kept the external account untouched.
        let vaultAfter = try service.vault.retrieve(active.id)
        XCTAssertEqual(try CodexAuthReader.credentials(from: vaultAfter).accessToken, "tok-new")

        let sharedAfter = try Data(contentsOf: sharedHome.appendingPathComponent("auth.json"))
        let sharedIdentity = try AccountIdentityParser.parse(sharedAfter)
        XCTAssertEqual(sharedIdentity.accountIdentifier, "acct-other-ext")
    }

    // MARK: - Active Account & Running Codex Guards

    @MainActor
    func testActiveAccountWithRunningCodexNeverCallsOAuthAndDefersExpiredOrAgedToken() async throws {
        var currentNow = Date(timeIntervalSince1970: 1_800_000_000)
        let (service, sharedHome, usageEndpoint, tokenEndpoint) = try makeService(
            isCodexRunning: true,
            nowProvider: { currentNow }
        )

        let expiredJWT = makeJWT(claims: [
            "iat": Int(currentNow.addingTimeInterval(-11 * 86_400).timeIntervalSince1970),
            "exp": Int(currentNow.addingTimeInterval(-3_600).timeIntervalSince1970)
        ])
        let activeAuth = makeAuthData(
            email: "active@example.com",
            accountID: "acct-active",
            accessToken: expiredJWT,
            refreshToken: "rt-active",
            lastRefresh: iso8601(currentNow.addingTimeInterval(-11 * 86_400))
        )
        let active = try service.importSession(activeAuth)
        try await service.switchTo(active.id)
        // Advance past the 20s post-switch grace window so expiry deferral itself is verified.
        currentNow = currentNow.addingTimeInterval(60)

        var tokenCalls = 0
        OAuthRefreshMockURLProtocol.handler = { request in
            if request.url == tokenEndpoint {
                tokenCalls += 1
                return (.success(self.httpResponse(url: tokenEndpoint, status: 200)), Data(#"{"access_token":"unexpected"}"#.utf8))
            }
            return (.success(self.httpResponse(url: usageEndpoint, status: 401)), Data())
        }

        do {
            try await service.refreshQuota(for: active.id)
            XCTFail("Expected deferred refresh error")
        } catch {}

        XCTAssertEqual(tokenCalls, 0, "Must never call /oauth/token on active auth.json while Codex is running")
        XCTAssertEqual(service.account(withID: active.id)?.resolvedAvailabilityStatus, .available)
        XCTAssertTrue(service.failedQuotaAccountIDs.contains(active.id))

        let expiredRecovery = await service.recoverSharedAuthAfterUnauthorized(
            failedCredentials: CodexCredentials(accessToken: expiredJWT, accountID: "acct-active"),
            previousFingerprint: CodexAuthReader(codexHome: sharedHome).authFileFingerprint()
        )
        XCTAssertEqual(expiredRecovery, .deferredToRunningCodex)
        XCTAssertEqual(tokenCalls, 0)

        // Fresh token (exp in future, last_refresh 1h ago, outside post-switch grace) getting 401 -> genuinely reauthRequired.
        let freshJWT = makeJWT(claims: [
            "iat": Int(currentNow.addingTimeInterval(-3_600).timeIntervalSince1970),
            "exp": Int(currentNow.addingTimeInterval(9 * 86_400).timeIntervalSince1970)
        ])
        let freshAuth = makeAuthData(
            email: "active@example.com",
            accountID: "acct-active",
            accessToken: freshJWT,
            refreshToken: "rt-active",
            lastRefresh: iso8601(currentNow.addingTimeInterval(-3_600))
        )
        try freshAuth.write(to: sharedHome.appendingPathComponent("auth.json"), options: .atomic)
        let freshRecovery = await service.recoverSharedAuthAfterUnauthorized(
            failedCredentials: CodexCredentials(accessToken: freshJWT, accountID: "acct-active"),
            previousFingerprint: CodexAuthReader(codexHome: sharedHome).authFileFingerprint()
        )
        XCTAssertEqual(freshRecovery, .reauthRequired)
        XCTAssertEqual(tokenCalls, 0)
    }

    @MainActor
    func testActiveAccountWithRunningCodexRetriesWhenDiskAuthUpdatedMidFlight() async throws {
        let (service, sharedHome, _, tokenEndpoint) = try makeService(isCodexRunning: true)
        let oldAuth = makeAuthData(
            email: "active@example.com",
            accountID: "acct-active",
            accessToken: "tok-old",
            refreshToken: "rt-old",
            lastRefresh: "2026-12-01T00:00:00Z"
        )
        let active = try service.importSession(oldAuth)
        try await service.switchTo(active.id)
        let oldFingerprint = CodexAuthReader(codexHome: sharedHome).authFileFingerprint()

        // Codex Desktop writes a freshly refreshed auth.json while `/wham/usage` was in flight.
        let updatedAuth = makeAuthData(
            email: "active@example.com",
            accountID: "acct-active",
            accessToken: "tok-codex-refreshed",
            refreshToken: "rt-codex-refreshed",
            lastRefresh: "2026-12-11T03:05:40Z"
        )
        try updatedAuth.write(to: sharedHome.appendingPathComponent("auth.json"), options: .atomic)

        var tokenCalls = 0
        OAuthRefreshMockURLProtocol.handler = { request in
            if request.url == tokenEndpoint { tokenCalls += 1 }
            return (.success(self.httpResponse(url: tokenEndpoint, status: 500)), Data())
        }

        let recovery = await service.recoverSharedAuthAfterUnauthorized(
            failedCredentials: CodexCredentials(accessToken: "tok-old", accountID: "acct-active"),
            previousFingerprint: oldFingerprint
        )

        XCTAssertEqual(tokenCalls, 0)
        guard case let .retryWithUpdatedCredentials(updatedCredentials, _) = recovery else {
            return XCTFail("Expected retryWithUpdatedCredentials, got \(recovery)")
        }
        XCTAssertEqual(updatedCredentials.accessToken, "tok-codex-refreshed")

        let vaultData = try service.vault.retrieve(active.id)
        XCTAssertEqual(try CodexAuthReader.credentials(from: vaultData).accessToken, "tok-codex-refreshed")
    }

    @MainActor
    func testActiveAccountWhenCodexNotRunningRefreshesVaultAndSharedAuth() async throws {
        let (service, sharedHome, usageEndpoint, tokenEndpoint) = try makeService(isCodexRunning: false)
        let active = try service.importSession(
            makeAuthData(email: "idle@example.com", accountID: "acct-idle", accessToken: "tok-expired", refreshToken: "rt-idle")
        )
        try await service.switchTo(active.id)

        let healthyJSON = makeUsageJSON(fiveHourUsed: 12, weeklyUsed: 24)
        var tokenCalls = 0

        OAuthRefreshMockURLProtocol.handler = { request in
            if request.url == tokenEndpoint {
                tokenCalls += 1
                let body = #"{"access_token":"tok-refreshed","refresh_token":"rt-refreshed"}"#
                return (.success(self.httpResponse(url: tokenEndpoint, status: 200)), Data(body.utf8))
            }
            let bearer = request.value(forHTTPHeaderField: "Authorization")?
                .replacingOccurrences(of: "Bearer ", with: "") ?? ""
            if bearer == "tok-refreshed" {
                return (.success(self.httpResponse(url: usageEndpoint, status: 200)), healthyJSON)
            }
            return (.success(self.httpResponse(url: usageEndpoint, status: 401)), Data())
        }

        try await service.refreshQuota(for: active.id)

        XCTAssertEqual(tokenCalls, 1)
        XCTAssertEqual(service.account(withID: active.id)?.resolvedAvailabilityStatus, .available)
        XCTAssertEqual(service.account(withID: active.id)?.quota?.secondaryRemainingPercent, 76)

        // Both Vault and `~/.codex/auth.json` must hold the rotated credentials.
        let sharedAfter = try Data(contentsOf: sharedHome.appendingPathComponent("auth.json"))
        let vaultAfter = try service.vault.retrieve(active.id)
        XCTAssertEqual(try CodexAuthReader.credentials(from: sharedAfter).accessToken, "tok-refreshed")
        XCTAssertEqual(try CodexAuthReader.credentials(from: vaultAfter).accessToken, "tok-refreshed")
    }

    // MARK: - Security Guards

    func testSecurityGuardsRejectUntrustedIssuerAndIdentityMismatch() throws {
        let untrustedAuth = makeAuthData(
            email: "sec@example.com",
            accountID: "acct-sec",
            accessToken: "tok-sec",
            refreshToken: "rt-sec",
            extraTokenFields: [
                "oauth_provenance": [
                    "issuer": "https://evil.example",
                    "client_id": "custom-client"
                ]
            ]
        )
        let contextFromUntrusted = try XCTUnwrap(
            CodexOAuthTokenRefresher.extractRefreshContext(from: untrustedAuth)
        )
        XCTAssertEqual(contextFromUntrusted.tokenEndpoint, CodexOAuthTokenRefresher.defaultTokenEndpoint)

        let httpAuth = makeAuthData(
            email: "sec@example.com",
            accountID: "acct-sec",
            accessToken: "tok-sec",
            refreshToken: "rt-sec",
            extraTokenFields: [
                "oauth_provenance": [
                    "issuer": "http://auth.openai.com"
                ]
            ]
        )
        let contextFromHTTP = try XCTUnwrap(
            CodexOAuthTokenRefresher.extractRefreshContext(from: httpAuth)
        )
        XCTAssertEqual(contextFromHTTP.tokenEndpoint, CodexOAuthTokenRefresher.defaultTokenEndpoint)

        let trustedAuth = makeAuthData(
            email: "sec@example.com",
            accountID: "acct-sec",
            accessToken: "tok-sec",
            refreshToken: "rt-sec",
            extraTokenFields: [
                "oauth_provenance": [
                    "issuer": "https://auth.openai.com/"
                ]
            ]
        )
        let contextFromTrusted = try XCTUnwrap(
            CodexOAuthTokenRefresher.extractRefreshContext(from: trustedAuth)
        )
        XCTAssertEqual(contextFromTrusted.tokenEndpoint.absoluteString, "https://auth.openai.com/oauth/token")

        // Mismatched identity in refreshed id_token must be rejected.
        let otherAccountIDToken = makeIDToken(email: "other@example.com", accountID: "acct-other", plan: "plus")
        XCTAssertThrowsError(
            try CodexOAuthTokenRefresher.merging(
                response: CodexOAuthRefreshResponse(
                    accessToken: "tok-other",
                    idToken: otherAccountIDToken,
                    refreshToken: "rt-other"
                ),
                into: trustedAuth
            )
        ) { error in
            XCTAssertEqual(error as? CodexTokenRefreshError, .identityMismatch)
        }
    }

    // MARK: - End-to-End Runtime Coordinator Integration

    @MainActor
    func testNotchRuntimeCoordinatorRecoversIdleActiveAccountOn401AndDefersWhenRunning() async throws {
        _ = NSApplication.shared
        let baseNow = Date(timeIntervalSince1970: 1_800_000_000)
        var codexRunning = false

        let (accountsService, codexHome, usageEndpoint, tokenEndpoint) = try makeService(
            isCodexRunning: false,
            isCodexRunningProvider: { codexRunning },
            nowProvider: { baseNow }
        )

        let expiredJWT = makeJWT(claims: [
            "iat": Int(baseNow.addingTimeInterval(-11 * 86_400).timeIntervalSince1970),
            "exp": Int(baseNow.addingTimeInterval(-3_600).timeIntervalSince1970)
        ])
        let activeAuth = makeAuthData(
            email: "feng@example.com",
            accountID: "acct-feng",
            accessToken: expiredJWT,
            refreshToken: "rt-feng",
            lastRefresh: iso8601(baseNow.addingTimeInterval(-11 * 86_400))
        )
        let active = try accountsService.importSession(activeAuth)
        try await accountsService.switchTo(active.id)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OAuthRefreshMockURLProtocol.self]
        config.urlCache = nil
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }

        let healthyJSON = makeUsageJSON(fiveHourUsed: 10, weeklyUsed: 25)
        var tokenCalls = 0
        OAuthRefreshMockURLProtocol.handler = { request in
            if request.url == tokenEndpoint {
                tokenCalls += 1
                let body = #"{"access_token":"tok-fresh-runtime","refresh_token":"rt-fresh-runtime"}"#
                return (.success(self.httpResponse(url: tokenEndpoint, status: 200)), Data(body.utf8))
            }
            let bearer = request.value(forHTTPHeaderField: "Authorization")?
                .replacingOccurrences(of: "Bearer ", with: "") ?? ""
            if bearer == "tok-fresh-runtime" {
                return (.success(self.httpResponse(url: usageEndpoint, status: 200)), healthyJSON)
            }
            return (.success(self.httpResponse(url: usageEndpoint, status: 401)), Data())
        }

        let suiteName = "CodexOAuthTokenRefreshTests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.set(AppLanguage.chinese.rawValue, forKey: AppLanguage.storageKey)
        defaults.set(false, forKey: AppAnimationPreference.storageKey)
        defaults.set(true, forKey: NotchDisplayPreference.storageKey)
        defer { defaults.removePersistentDomain(forName: suiteName) }

        let viewModel = NotchViewModel()
        let windowController = NotchWindowController()
        let coordinator = NotchRuntimeCoordinator(
            windowController: windowController,
            authReader: CodexAuthReader(codexHome: codexHome),
            sessionStore: ActiveSessionStore(),
            urlSession: session,
            usageEndpoint: usageEndpoint,
            nowProvider: { baseNow },
            userDefaults: defaults,
            viewModel: viewModel,
            accountsService: accountsService
        )
        defer {
            coordinator.stop()
            windowController.close()
        }

        coordinator.start()

        try await waitUntil {
            accountsService.account(withID: active.id)?.resolvedAvailabilityStatus == .available
                && accountsService.account(withID: active.id)?.quota?.secondaryRemainingPercent == 75
        }
        XCTAssertEqual(tokenCalls, 1)

        // Now simulate Codex running with an expired token on disk: coordinator must defer without marking signed out.
        codexRunning = true
        try activeAuth.write(to: codexHome.appendingPathComponent("auth.json"), options: .atomic)
        coordinator.reloadCodexHome()

        try await waitUntil {
            accountsService.failedQuotaAccountIDs.contains(active.id)
        }
        XCTAssertEqual(tokenCalls, 1, "Must not call /oauth/token while Codex is running")
        XCTAssertEqual(accountsService.account(withID: active.id)?.resolvedAvailabilityStatus, .available)
    }

    // MARK: - Helpers

    private func makeService(
        isCodexRunning: Bool,
        isCodexRunningProvider: (() -> Bool)? = nil,
        now: Date = Date(timeIntervalSince1970: 1_800_000_000),
        nowProvider: (() -> Date)? = nil
    ) throws -> (AccountsService, URL, URL, URL) {
        let subRoot = root.appendingPathComponent("svc-\(UUID().uuidString)", isDirectory: true)
        let sharedHome = subRoot.appendingPathComponent("codex-home", isDirectory: true)
        try FileManager.default.createDirectory(at: sharedHome, withIntermediateDirectories: true)

        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [OAuthRefreshMockURLProtocol.self]
        config.urlCache = nil
        let usageEndpoint = URL(string: "https://oauth-fixture.test/backend-api/wham/usage")!
        let tokenEndpoint = URL(string: "https://oauth-fixture.test/oauth/token")!

        let service = AccountsService(
            paths: AccountPaths(root: subRoot.appendingPathComponent("Accounts", isDirectory: true)),
            launcher: OAuthRefreshFakeLauncher(),
            defaultCodexHome: sharedHome,
            urlSession: URLSession(configuration: config),
            usageEndpoint: usageEndpoint,
            tokenRefreshEndpoint: tokenEndpoint,
            isCodexAppRunning: isCodexRunningProvider ?? { isCodexRunning },
            nowProvider: nowProvider ?? { now }
        )
        try service.load()
        return (service, sharedHome, usageEndpoint, tokenEndpoint)
    }

    private func makeUsageJSON(fiveHourUsed: Double, weeklyUsed: Double) -> Data {
        Data("""
        {
          "plan_type": "plus",
          "rate_limit": {
            "primary_window": { "used_percent": \(fiveHourUsed), "limit_window_seconds": 18000, "reset_at": 1893456000 },
            "secondary_window": { "used_percent": \(weeklyUsed), "limit_window_seconds": 604800, "reset_at": 1893456000 }
          }
        }
        """.utf8)
    }

    private func httpResponse(url: URL, status: Int) -> HTTPURLResponse {
        HTTPURLResponse(
            url: url,
            statusCode: status,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
    }

    private func readJSONBody(of request: URLRequest) -> [String: Any]? {
        if let body = request.httpBody {
            return try? JSONSerialization.jsonObject(with: body) as? [String: Any]
        }
        guard let stream = request.httpBodyStream else { return nil }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(buffer, count: count)
        }
        return try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }

    private func makeJWT(claims: [String: Any]) -> String {
        let header = base64URL(#"{"alg":"none","typ":"JWT"}"#)
        let payloadData = try! JSONSerialization.data(withJSONObject: claims, options: [.sortedKeys])
        let payload = base64URL(data: payloadData)
        return "\(header).\(payload).sig"
    }

    private func makeIDToken(
        email: String,
        accountID: String,
        plan: String = "plus",
        iat: Date? = nil
    ) -> String {
        var claims: [String: Any] = [
            "email": email,
            "https://api.openai.com/auth": [
                "chatgpt_account_id": accountID,
                "chatgpt_plan_type": plan
            ]
        ]
        if let iat {
            claims["iat"] = Int(iat.timeIntervalSince1970)
        }
        return makeJWT(claims: claims)
    }

    private func makeAuthData(
        email: String,
        accountID: String,
        accessToken: String,
        refreshToken: String?,
        plan: String = "plus",
        lastRefresh: String? = "2026-11-18T16:09:36Z",
        extraTokenFields: [String: Any] = [:]
    ) -> Data {
        var tokens: [String: Any] = [
            "id_token": makeIDToken(email: email, accountID: accountID, plan: plan),
            "access_token": accessToken,
            "account_id": accountID
        ]
        if let refreshToken {
            tokens["refresh_token"] = refreshToken
        }
        for (key, value) in extraTokenFields {
            tokens[key] = value
        }
        var rootObject: [String: Any] = [
            "OPENAI_API_KEY": NSNull(),
            "auth_mode": "chatgpt",
            "tokens": tokens
        ]
        if let lastRefresh {
            rootObject["last_refresh"] = lastRefresh
        }
        return try! JSONSerialization.data(withJSONObject: rootObject, options: [.sortedKeys])
    }

    private func iso8601(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.string(from: date)
    }

    private func base64URL(_ text: String) -> String {
        base64URL(data: Data(text.utf8))
    }

    private func base64URL(data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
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
        _ = try XCTUnwrap(condition() ? true : nil, "Timed out waiting for expected state", file: file, line: line)
    }
}

private final class OAuthRefreshFakeLauncher: CodexLaunching {
    func quit() async {}
    func launchShared() async throws {}
}

private final class OAuthRefreshMockURLProtocol: URLProtocol {
    static var handler: ((URLRequest) -> (Result<HTTPURLResponse, Error>, Data))?

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let handler = Self.handler else {
            client?.urlProtocol(self, didFailWithError: URLError(.notConnectedToInternet))
            return
        }
        let (result, data) = handler(request)
        switch result {
        case let .success(response):
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: data)
            client?.urlProtocolDidFinishLoading(self)
        case let .failure(error):
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
