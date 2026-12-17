import AppKit
import Foundation
import XCTest
@testable import CodexNotch

@MainActor
final class AccountQuickActionsTests: XCTestCase {
    private var tempRoot: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        _ = NSApplication.shared
        tempRoot = FileManager.default.temporaryDirectory
            .appendingPathComponent("CodexNotchAccountQuickActionsTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tempRoot, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        SettingsWindowPresenter.disposeOwnedSettingsWindowForTesting()
        if let tempRoot {
            try? FileManager.default.removeItem(at: tempRoot)
        }
        try super.tearDownWithError()
    }

    func testCardConfirmationAppliesRulesForActiveAndStandbyAccounts() {
        let active = AccountProfile(displayName: "active", fingerprint: "fp-active")
        let standby = AccountProfile(displayName: "standby", fingerprint: "fp-standby")
        let hidden = AccountProfile(displayName: "hidden", fingerprint: "fp-hidden")
        let displayed = [active, standby]

        XCTAssertFalse(
            AccountCardConfirmation(accountID: active.id, mode: .switchAccount)
                .applies(toDisplayedAccounts: displayed, activeAccountID: active.id)
        )
        XCTAssertTrue(
            AccountCardConfirmation(accountID: standby.id, mode: .switchAccount)
                .applies(toDisplayedAccounts: displayed, activeAccountID: active.id)
        )
        XCTAssertTrue(
            AccountCardConfirmation(accountID: active.id, mode: .relaunchActive)
                .applies(toDisplayedAccounts: displayed, activeAccountID: active.id)
        )
        XCTAssertFalse(
            AccountCardConfirmation(accountID: standby.id, mode: .relaunchActive)
                .applies(toDisplayedAccounts: displayed, activeAccountID: active.id)
        )
        XCTAssertTrue(
            AccountCardConfirmation(accountID: active.id, mode: .deleteAccount)
                .applies(toDisplayedAccounts: displayed, activeAccountID: active.id)
        )
        XCTAssertTrue(
            AccountCardConfirmation(accountID: standby.id, mode: .deleteAccount)
                .applies(toDisplayedAccounts: displayed, activeAccountID: active.id)
        )
        XCTAssertFalse(
            AccountCardConfirmation(accountID: hidden.id, mode: .deleteAccount)
                .applies(toDisplayedAccounts: displayed, activeAccountID: active.id)
        )
    }

    func testSanitizedQuickActionErrorsNeverLeakPathsOrTokens() {
        let sensitiveErrors: [Error] = [
            CodexAuthError.authFileUnavailable,
            CodexAuthError.invalidAuthFormat,
            AccountError.invalidAuthFile,
            AccountError.launchFailed("/Users/alice/.codex/auth.json sk-secret-token-123"),
            CodexUsageError.reauthenticationRequired,
            CodexUsageError.httpStatus(403),
            CodexTokenRefreshError.permanent(.revoked),
            NSError(
                domain: "TestDomain",
                code: 99,
                userInfo: [NSLocalizedDescriptionKey: "/Users/alice/.codex/auth.json Bearer secret_token_xyz"]
            )
        ]

        for language in [AppLanguage.chinese, .english] {
            for error in sensitiveErrors {
                let message = AccountsService.sanitizedQuickActionErrorMessage(
                    for: error,
                    language: language
                )
                XCTAssertFalse(message.isEmpty)
                XCTAssertFalse(message.contains("/Users"))
                XCTAssertFalse(message.contains("sk-secret"))
                XCTAssertFalse(message.contains("secret_token_xyz"))
                XCTAssertFalse(message.contains("Bearer"))
            }
        }
    }

    func testIsolatedLoginWindowPresenterIsNonModalNormalLevelAndCleansUpOnClose() throws {
        let service = makeAccountsService(name: "LoginPresenter")
        let presenter = IsolatedLoginWindowPresenter()
        defer { presenter.dismiss() }

        presenter.present(service: service, language: .chinese, autoStart: false)

        let window = try XCTUnwrap(presenter.window)
        XCTAssertTrue(presenter.isPresenting)
        XCTAssertTrue(window.isVisible)
        XCTAssertTrue(window.canBecomeKey)
        XCTAssertEqual(window.level, .normal, "Login window must not permanently float above the browser")
        XCTAssertNil(NSApp.modalWindow, "Notch quick actions must never enter an app-modal loop")
        XCTAssertEqual(window.identifier?.rawValue, IsolatedLoginWindowPresenter.windowIdentifier)

        // Repeated calls reuse the existing lightweight window.
        presenter.present(service: service, language: .chinese, autoStart: false)
        XCTAssertTrue(presenter.window === window)

        window.performClose(nil)
        XCTAssertFalse(presenter.isPresenting)
        XCTAssertNil(presenter.window)
    }

    func testSettingsWindowPresenterRoutesToAccountsTabAndPendingEditAccountID() throws {
        SettingsWindowPresenter.disposeOwnedSettingsWindowForTesting()
        let firstID = UUID()
        let secondID = UUID()

        SettingsWindowPresenter.showNativeSettings(tab: .accounts, editingAccountID: firstID)
        let firstWindow = SettingsWindowPresenter.createNativeSettingsWindow()

        XCTAssertTrue(firstWindow.isVisible)
        XCTAssertEqual(SettingsNavigationModel.shared.selectedTab, .accounts)
        XCTAssertEqual(SettingsNavigationModel.shared.pendingEditAccountID, firstID)

        // Subsequent routing updates navigation state while reusing the same Settings window.
        SettingsWindowPresenter.showNativeSettings(tab: .accounts, editingAccountID: secondID)
        let secondWindow = SettingsWindowPresenter.createNativeSettingsWindow()

        XCTAssertTrue(firstWindow === secondWindow)
        XCTAssertEqual(SettingsNavigationModel.shared.selectedTab, .accounts)
        XCTAssertEqual(SettingsNavigationModel.shared.pendingEditAccountID, secondID)
    }

    func testNotchRuntimeQuickActionsDeleteAdoptImportAndExternalRouting() async throws {
        let fixture = try RuntimeFixture(root: tempRoot)
        defer { fixture.close() }

        let activeAuth = makeAuthData(email: "active@example.com", accountID: "acct-active")
        let standbyAuth = makeAuthData(email: "standby@example.com", accountID: "acct-standby")
        let importedAuth = makeAuthData(email: "extra@example.com", accountID: "acct-extra")
        try activeAuth.write(to: fixture.codexHome.appendingPathComponent("auth.json"), options: .atomic)

        let activeProfile = try fixture.accountsService.importSession(activeAuth)
        let standbyProfile = try fixture.accountsService.importSession(standbyAuth)
        try fixture.accountsService.load()
        XCTAssertEqual(fixture.accountsService.activeAccountID, activeProfile.id)

        fixture.runtime.start()
        try await fixture.expandDrawer()

        let baseHeight = fixture.viewModel.surfaceSize.height
        let deleteActive = AccountCardConfirmation(accountID: activeProfile.id, mode: .deleteAccount)
        fixture.viewModel.onRequestMenuAccountCardConfirmation(deleteActive)

        XCTAssertEqual(fixture.viewModel.accountCardConfirmation, deleteActive)
        XCTAssertEqual(
            fixture.viewModel.surfaceSize.height - baseHeight,
            NotchExpandedLayout.accountConfirmFooterHeight,
            accuracy: 0.5,
            "Inline delete confirmation on the active account must reserve confirmation footer height"
        )

        // Confirm delete: removes vault credentials without touching ~/.codex/auth.json.
        fixture.viewModel.onConfirmAccountDelete(activeProfile.id)
        XCTAssertNil(fixture.viewModel.accountCardConfirmation)
        XCTAssertNil(fixture.accountsService.activeAccountID)
        XCTAssertEqual(fixture.accountsService.accounts.map(\.id), [standbyProfile.id])
        XCTAssertFalse(fixture.accountsService.vault.contains(activeProfile.id))
        XCTAssertTrue(
            FileManager.default.fileExists(atPath: fixture.codexHome.appendingPathComponent("auth.json").path),
            "Deleting from CodexNotch must never remove ~/.codex/auth.json"
        )
        XCTAssertEqual(fixture.viewModel.accountDrawerNotice?.isError, false)

        // Adopt current local login restores the active account and sets activeAccountID.
        fixture.viewModel.onAdoptLocalAccountLogin()
        try await waitUntil {
            fixture.accountsService.accounts.count == 2
                && fixture.accountsService.activeAccountID != nil
        }
        XCTAssertEqual(fixture.viewModel.accountDrawerNotice?.isError, false)

        // Browser login collapses the notch and invokes the standalone presenter handler.
        fixture.viewModel.onAddAccountByBrowserLogin()
        XCTAssertFalse(isExpanded(fixture.viewModel.state))
        XCTAssertEqual(fixture.browserLoginCalls.count, 1)

        // Edit name/note collapses the notch and routes Settings directly to .accounts + accountID.
        try await fixture.expandDrawer()
        fixture.viewModel.onOpenAccountSettings(standbyProfile.id)
        XCTAssertFalse(isExpanded(fixture.viewModel.state))
        XCTAssertEqual(fixture.settingsRouteCalls.count, 1)
        XCTAssertEqual(fixture.settingsRouteCalls.first?.tab, .accounts)
        XCTAssertEqual(fixture.settingsRouteCalls.first?.accountID, standbyProfile.id)

        // Non-blocking auth.json import adds the new account.
        let extraFile = tempRoot.appendingPathComponent("extra-auth.json")
        try importedAuth.write(to: extraFile, options: .atomic)
        fixture.nextImportFileURL = extraFile
        try await fixture.expandDrawer()
        fixture.viewModel.onImportAccountAuthFile()
        XCTAssertFalse(isExpanded(fixture.viewModel.state))
        try await waitUntil { fixture.accountsService.accounts.count == 3 }
        XCTAssertEqual(fixture.viewModel.accountDrawerNotice?.isError, false)

        // Invalid auth.json produces a sanitized error notice without crashing.
        let invalidFile = tempRoot.appendingPathComponent("bad-auth.json")
        try Data("{\"not_valid\": true}".utf8).write(to: invalidFile, options: .atomic)
        fixture.nextImportFileURL = invalidFile
        try await fixture.expandDrawer()
        fixture.viewModel.onImportAccountAuthFile()
        try await waitUntil { fixture.viewModel.accountDrawerNotice?.isError == true }
        let errorMessage = try XCTUnwrap(fixture.viewModel.accountDrawerNotice?.message)
        XCTAssertFalse(errorMessage.contains(tempRoot.path))
    }

    func testMenuTrackingSuspendsHoverCollapseAndGraceWindowProtectsMenuConfirmations() async throws {
        let fixture = try RuntimeFixture(root: tempRoot)
        defer { fixture.close() }

        let a = try fixture.accountsService.importSession(makeAuthData(email: "a@example.com", accountID: "acct-a"))
        let b = try fixture.accountsService.importSession(makeAuthData(email: "b@example.com", accountID: "acct-b"))
        fixture.runtime.start()
        try await fixture.expandDrawer()

        let insidePoint = try fixture.pointInsidePanel()
        let outsidePoint = NSPoint(x: -50_000, y: -50_000)

        // 1. Opening a menu suspends hover-collapse even when pointer leaves.
        fixture.mouseLocation = outsidePoint
        fixture.notificationCenter.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        fixture.viewModel.onHoverChanged(false)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertTrue(isExpanded(fixture.viewModel.state), "Notch must stay expanded while a menu is open")

        // 2. Closing a menu with pointer inside panel keeps notch expanded.
        fixture.mouseLocation = insidePoint
        fixture.notificationCenter.post(name: NSMenu.didEndTrackingNotification, object: nil)
        try await Task.sleep(for: .milliseconds(220))
        XCTAssertTrue(isExpanded(fixture.viewModel.state))

        // 3. Menu confirmation triggered before didEndTracking while pointer is outside gets grace period.
        fixture.mouseLocation = outsidePoint
        fixture.notificationCenter.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        fixture.viewModel.onHoverChanged(false)
        let confirmationA = AccountCardConfirmation(accountID: a.id, mode: .deleteAccount)
        fixture.viewModel.onRequestMenuAccountCardConfirmation(confirmationA)
        fixture.notificationCenter.post(name: NSMenu.didEndTrackingNotification, object: nil)

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(
            isExpanded(fixture.viewModel.state),
            "Menu-triggered inline confirmation must not collapse after 0.12s when pointer ended outside panel"
        )
        XCTAssertEqual(fixture.viewModel.accountCardConfirmation, confirmationA)

        // 4. Same grace protection when didEndTracking fires before the menu action closure.
        fixture.mouseLocation = insidePoint
        fixture.viewModel.onHoverChanged(true)
        fixture.mouseLocation = outsidePoint
        fixture.notificationCenter.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        fixture.viewModel.onHoverChanged(false)
        fixture.notificationCenter.post(name: NSMenu.didEndTrackingNotification, object: nil)
        let confirmationB = AccountCardConfirmation(accountID: b.id, mode: .deleteAccount)
        fixture.viewModel.onRequestMenuAccountCardConfirmation(confirmationB)

        try await Task.sleep(for: .milliseconds(300))
        XCTAssertTrue(isExpanded(fixture.viewModel.state))
        XCTAssertEqual(fixture.viewModel.accountCardConfirmation, confirmationB)

        // 5. Dismissing a menu without picking an action collapses promptly when pointer is outside.
        fixture.mouseLocation = insidePoint
        fixture.viewModel.onHoverChanged(true)
        fixture.mouseLocation = outsidePoint
        fixture.notificationCenter.post(name: NSMenu.didBeginTrackingNotification, object: nil)
        fixture.viewModel.onHoverChanged(false)
        fixture.notificationCenter.post(name: NSMenu.didEndTrackingNotification, object: nil)

        try await waitUntil { !self.isExpanded(fixture.viewModel.state) }
        XCTAssertNil(fixture.viewModel.accountCardConfirmation)
    }

    // MARK: - Helpers

    private func makeAccountsService(name: String) -> AccountsService {
        let dir = tempRoot.appendingPathComponent(name, isDirectory: true)
        return AccountsService(
            paths: AccountPaths(root: dir.appendingPathComponent("Accounts", isDirectory: true)),
            launcher: NoopQuickActionLauncher(),
            defaultCodexHome: dir.appendingPathComponent("CodexHome", isDirectory: true),
            urlSession: QuickActionURLProtocol.makeSession()
        )
    }

    private func makeAuthData(email: String, accountID: String, planType: String = "plus") -> Data {
        let header = Data("{\"alg\":\"RS256\",\"typ\":\"JWT\"}".utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let payloadJSON = """
        {
            "email": "\(email)",
            "https://api.openai.com/auth": {
                "chatgpt_plan_type": "\(planType)",
                "chatgpt_account_id": "\(accountID)"
            }
        }
        """
        let payload = Data(payloadJSON.utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let token = "\(header).\(payload).sig"
        let authJSON = """
        {
            "tokens": {
                "access_token": "\(token)",
                "id_token": "\(token)",
                "refresh_token": "rt-\(accountID)",
                "account_id": "\(accountID)"
            }
        }
        """
        return Data(authJSON.utf8)
    }

    private func isExpanded(_ state: NotchPresentationState) -> Bool {
        if case .expanded = state { return true }
        return false
    }

    private func waitUntil(
        timeout: Duration = .seconds(2),
        condition: @escaping () -> Bool
    ) async throws {
        let deadline = ContinuousClock.now + timeout
        while !condition() {
            if ContinuousClock.now >= deadline {
                XCTFail("Timed out waiting for condition")
                return
            }
            try await Task.sleep(for: .milliseconds(15))
        }
    }

    @MainActor
    private final class RuntimeFixture {
        let suite = "AccountQuickActionsRuntimeTests.\(UUID().uuidString)"
        let defaults: UserDefaults
        let codexHome: URL
        let accountsService: AccountsService
        let windowController: NotchWindowController
        let viewModel: NotchViewModel
        let notificationCenter = NotificationCenter()
        var runtime: NotchRuntimeCoordinator!

        var mouseLocation = NSPoint(x: -50_000, y: -50_000)
        var nextImportFileURL: URL?
        var browserLoginCalls: [AppLanguage] = []
        var settingsRouteCalls: [(tab: NotchSettingsView.SettingsTab, accountID: UUID?)] = []

        init(root: URL) throws {
            let dir = root.appendingPathComponent(suite, isDirectory: true)
            codexHome = dir.appendingPathComponent("CodexHome", isDirectory: true)
            try FileManager.default.createDirectory(at: codexHome, withIntermediateDirectories: true)
            defaults = UserDefaults(suiteName: suite)!
            defaults.set(false, forKey: AppAnimationPreference.storageKey)
            defaults.set(AppLanguage.chinese.rawValue, forKey: AppLanguage.storageKey)

            let session = QuickActionURLProtocol.makeSession()
            accountsService = AccountsService(
                paths: AccountPaths(root: dir.appendingPathComponent("Accounts", isDirectory: true)),
                launcher: NoopQuickActionLauncher(),
                defaultCodexHome: codexHome,
                urlSession: session
            )
            windowController = NotchWindowController()
            viewModel = NotchViewModel()

            runtime = NotchRuntimeCoordinator(
                windowController: windowController,
                authReader: CodexAuthReader(codexHome: codexHome),
                urlSession: session,
                userDefaults: defaults,
                viewModel: viewModel,
                accountsService: accountsService,
                notificationCenter: notificationCenter,
                screenMouseLocationProvider: { [weak self] in self?.mouseLocation ?? .zero },
                presentBrowserLoginHandler: { [weak self] _, language in
                    self?.browserLoginCalls.append(language)
                },
                openSettingsHandler: { [weak self] tab, accountID in
                    self?.settingsRouteCalls.append((tab, accountID))
                },
                openAuthFilePanelHandler: { [weak self] completion in
                    completion(self?.nextImportFileURL)
                }
            )
        }

        func expandDrawer() async throws {
            viewModel.onHoverChanged(true)
            let deadline = ContinuousClock.now + .seconds(2)
            while true {
                if case .expanded = viewModel.state { break }
                if ContinuousClock.now >= deadline {
                    XCTFail("Timed out waiting for expanded notch")
                    return
                }
                try await Task.sleep(for: .milliseconds(15))
            }
            viewModel.onAccountDrawerExpandedChanged(true)
            XCTAssertTrue(viewModel.isAccountDrawerExpanded)
        }

        func pointInsidePanel() throws -> NSPoint {
            let frame = try XCTUnwrap(windowController.window?.frame)
            return NSPoint(x: frame.midX, y: frame.midY)
        }

        func close() {
            runtime.stop()
            windowController.close()
            defaults.removePersistentDomain(forName: suite)
        }
    }
}

private final class NoopQuickActionLauncher: CodexLaunching {
    func quit() async {}
    func launchShared() async throws {}
}

private final class QuickActionURLProtocol: URLProtocol {
    static func makeSession() -> URLSession {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [QuickActionURLProtocol.self]
        return URLSession(configuration: config)
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let response = HTTPURLResponse(
            url: request.url ?? URL(string: "https://chatgpt.com/backend-api/wham/usage")!,
            statusCode: 200,
            httpVersion: nil,
            headerFields: ["Content-Type": "application/json"]
        )!
        let body = Data("""
        {
            "rate_limit": {
                "primary_window": { "used_percent": 10, "limit_window_seconds": 18000 },
                "secondary_window": { "used_percent": 20, "limit_window_seconds": 604800 }
            }
        }
        """.utf8)
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: body)
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
