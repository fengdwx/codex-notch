import AppKit
import SwiftUI

/// Presents `IsolatedLoginSheet` in its own lightweight non-modal window when
/// triggered from the notch drawer, so adding or re-authenticating an account
/// never pulls the full Settings window to the front or blocks notch timers.
@MainActor
final class IsolatedLoginWindowPresenter: NSObject, NSWindowDelegate {
    static let shared = IsolatedLoginWindowPresenter()
    static let windowIdentifier = "com.david.codexnotch.isolated-login.window"

    private(set) var window: NSWindow?
    private weak var activeService: AccountsService?
    private var activeLanguage: AppLanguage = .defaultLanguage

    var isPresenting: Bool {
        window != nil
    }

    func present(
        service: AccountsService,
        language: AppLanguage,
        autoStart: Bool = true
    ) {
        if let existing = window {
            activeService = service
            activeLanguage = language
            if autoStart, !service.isolatedLoginState.phase.isInProgress {
                service.startWebLogin(language: language)
            }
            activateAndFocus(existing)
            return
        }

        activeService = service
        activeLanguage = language

        if autoStart, !service.isolatedLoginState.phase.isInProgress {
            service.startWebLogin(language: language)
        }

        let contentView = IsolatedLoginSheet(
            service: service,
            appLanguage: language
        ) { [weak self] in
            self?.dismiss()
        }
        let hostingController = NSHostingController(rootView: contentView)
        hostingController.sizingOptions = [.preferredContentSize]

        let fittingSize = hostingController.view.fittingSize
        let initialSize = NSSize(
            width: max(460, fittingSize.width),
            height: max(300, fittingSize.height)
        )
        let window = NSWindow(
            contentRect: NSRect(origin: .zero, size: initialSize),
            styleMask: [.titled, .closable],
            backing: .buffered,
            defer: false
        )
        window.identifier = NSUserInterfaceItemIdentifier(Self.windowIdentifier)
        window.title = language.localized(
            chinese: "通过浏览器登录 ChatGPT 账号",
            english: "Sign in with Browser"
        )
        window.titleVisibility = .hidden
        window.titlebarAppearsTransparent = true
        window.isMovable = true
        window.isMovableByWindowBackground = true
        window.isReleasedWhenClosed = false
        window.isRestorable = false
        // Keep standard window level so the browser can freely rise above it
        // while the user completes OAuth sign-in.
        window.level = .normal
        window.collectionBehavior = [.moveToActiveSpace, .fullScreenAuxiliary]
        window.delegate = self
        window.contentViewController = hostingController
        window.center()

        self.window = window
        activateAndFocus(window)
        for delay in [0.05, 0.16] {
            DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self, weak window] in
                guard let self, let window, self.window === window,
                      window.isVisible, !window.isKeyWindow || !NSApp.isActive else {
                    return
                }
                self.activateAndFocus(window)
            }
        }
    }

    func dismiss() {
        guard let window else { return }
        let service = activeService
        let language = activeLanguage
        self.window = nil
        activeService = nil
        window.delegate = nil
        if let service {
            if service.isolatedLoginState.phase.isInProgress {
                service.cancelWebLogin(language: language)
            }
            service.resetWebLoginState()
        }
        window.orderOut(nil)
        window.close()
    }

    func windowWillClose(_ notification: Notification) {
        guard let closing = notification.object as? NSWindow, closing === window else { return }
        let service = activeService
        let language = activeLanguage
        window?.delegate = nil
        window = nil
        activeService = nil
        if let service {
            if service.isolatedLoginState.phase.isInProgress {
                service.cancelWebLogin(language: language)
            }
            service.resetWebLoginState()
        }
    }

    private func activateAndFocus(_ window: NSWindow) {
        window.collectionBehavior.subtract([
            .canJoinAllSpaces, .fullScreenPrimary, .fullScreenNone
        ])
        window.collectionBehavior.formUnion([.moveToActiveSpace, .fullScreenAuxiliary])
        if window.isMiniaturized {
            window.deminiaturize(nil)
        }
        NSApp.activate()
        NSRunningApplication.current.activate(options: .activateAllWindows)
        window.makeKeyAndOrderFront(nil)
        window.orderFrontRegardless()
    }
}
