---
status: active
contract_ids: [ACCOUNTS-QUICK-ACTIONS-071]
supersedes: []
superseded_by: null
owner: project-maintainer
created_at: 2026-12-16
last_verified_commit: null
---

# Quick Account Actions in the Notch Account Drawer

## Context

Users managing multiple ChatGPT/Codex accounts in `AccountSwitchList` previously had to leave the notch and open Settings whenever they wanted to add a new account, import local credentials, re-authenticate a signed-out account, refresh a single account's quota, or delete an obsolete account. Right-clicking an account card fell through to the outer notch menu (`隐藏刘海` / `设置…`).

## Decision

1. **Zero-height-overhead toolbar `+` menu**:
   - Place a `21pt` capsule trigger (`+ 添加` when `< 5` accounts; compact `+` icon capsule when `≥ 5` accounts with filter pills) beside the refresh button inside `AccountDrawerToolbar`.
   - Use an AppKit `NSMenu` anchored directly beneath the capsule with four actions: `网页登录添加…`, `导入当前本地登录`, `导入 auth.json 文件…`, and `管理全部账号…`.
2. **State-aware per-card right-click context menu & inline confirmations**:
   - Attach a per-card `.contextMenu` on `AccountDrawerCard` overriding the outer notch menu, tailoring the top action to account state (`重新登录…` for signed-out/unavailable, `切换到此账号` for standby, `重启 Codex` for active), followed by `刷新此账号额度`, `编辑名称与备注…` (deep-linking to Settings → Accounts with that card's inline editor opened because `NotchPanel.canBecomeKey == false`), and destructive `删除账号…`.
   - Reuse the `+36pt` inline card confirmation footer (`AccountCardConfirmation` with `.switchAccount` / `.relaunchActive` / `.deleteAccount`) for delete and active-relaunch confirmations as well as signed-out cards (adding a direct prominent `重新登录` button alongside `仍要切换`).
   - Reuse `AccountStatusBannerView` (`30pt`) for brief transient feedback notices (`✓ 已删除…`, `✓ 已导入…`, or privacy-sanitized errors).
3. **Standalone lightweight browser login window (`IsolatedLoginWindowPresenter`)**:
   - Present `IsolatedLoginSheet` directly in a non-modal `.normal`-level `NSWindow` when triggered from the notch (`网页登录添加…` / `重新登录…`) so it never pulls the full Settings window to the front and never floats above the user's browser during OAuth authorization.
   - Use non-blocking `NSOpenPanel.begin` for `auth.json` file import (preserving ADR 059's non-modal guarantee).
4. **Menu-safe hover-collapse locking**:
   - Observe `NSMenu.didBeginTrackingNotification` and `NSMenu.didEndTrackingNotification` synchronously (`queue: nil`, active during `NSEventTrackingRunLoopMode`) in `NotchRuntimeCoordinator` to suspend hover collapse while any notch menu is open, reconcile pointer position against `NotchWindowController.containsScreenPoint(_:)` on menu close, and grant a short grace period (`1.8s`) when a menu triggers an inline card confirmation while the pointer ended outside the panel bounds.

## Rejected Alternatives

- **Always opening the full Settings window for `+ 网页登录` / `重新登录`**: visually heavy when the user only wants to sign in quickly and return to work.
- **Native modal alert or `NSOpenPanel.runModal()` from the notch**: violates ADR 059 by blocking main-thread hover timers and countdown updates.
- **Inline text fields inside the notch panel for renaming/notes**: breaks the `NotchPanel.canBecomeKey == false` non-activating contract and steals focus from the user's foreground application.

## Consequences

- Common multi-account lifecycle tasks (add, adopt, import, re-auth, single refresh, delete) complete directly from the notch drawer without adding permanent height or compromising privacy/non-activating panel guarantees.
- Real-notch hardware verification is required after rebuilding `.app` to inspect toolbar capsule alignment (`< 5` and `≥ 5` accounts), right-click menu placement, inline delete confirmation feel, and standalone login window focus handoff.
