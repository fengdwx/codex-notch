---
status: active
contract_ids: [ACCOUNTS-SESSION-DRIFT-072]
supersedes: []
superseded_by: null
owner: project-maintainer
created_at: 2026-12-20
last_verified_commit: null
---

# Deterministic Desktop Session Identity Drift Detection and Time-Ordered Quota Merging

## Context

`SessionAuthDriftResolver` previously attempted to detect split-brain states (where `~/.codex/auth.json` changed externally while Codex Desktop continued running under an older in-memory account) by comparing rollout `token_count.rate_limits` `reset_at` timestamps (`±120s`) whenever `rollout.observedAt > auth.json mtime`.

Real-machine forensics on a single-account Plus session (`ioueva527`) exposed three structural flaws in that heuristic:

1. **`auth.json mtime` is not an account switch signal**: routine OAuth token auto-refreshes (`last_refresh`) rewrite `auth.json` without changing the account, advancing `mtime` past `ChatGPT.app`'s `launchDate`.
2. **`reset_at` is mutable server state, not account identity**: OpenAI's server can reset or re-anchor a single account's weekly window before its previous `reset_at` expires (e.g. `+51h` shift from `23%` to `8%`), and cross-device/web usage advances `/wham/usage` while no new local rollout is written. Because `ActiveSessionStore.latestRateLimit` had no recency bound, an 11-hour-old finished rollout triggered a permanent false mismatch banner (`运行中账号与凭据 ioueva527 不一致`) and overwrote live API quota with 11-hour-old stale percentages.
3. **Reactive lag, 0% blind spots, and CLI pollution**: real external `auth.json` switches went undetected until the user actually sent a turn and burned tokens on the wrong account, missed `0%`-vs-`0%` fresh accounts, and were falsely cleared if a terminal `codex` CLI turn wrote a rollout under the new account while Codex Desktop remained un-restarted.

## Decision

1. **Decouple deterministic identity verification from quota telemetry**:
   - Introduce `CodexDesktopStateReader` to read Codex Desktop's own persisted active-account identity (`electron-renderer-content-owner` = `SHA256(JSON.stringify([userId, accountId]))` and `electron-owner-atoms:<ownerHash>` `account-section-import-owner:<accountId>`) read-only from `.codex-global-state.sqlite` (falling back to `.codex-global-state.json`), alongside post-switch newly created `"Codex Desktop"` thread metadata (`threads.creator_account_id`) in `state_5.sqlite`, cached by file `(size, mtime, inode)` stamps.
   - Gate drift detection on an active `com.openai.codex` process (`RunningCodexProcess(pid, launchDate)`): when Codex Desktop is closed, stale global-state never triggers drift; when Codex Desktop launched after `auth.json` changed, a `15s` startup flush grace prevents transient boot flicker before Electron updates `electron-renderer-content-owner`.
   - Compare cryptographic `ownerHash` / `accountIdentifier` directly against `auth.json`'s `AccountIdentity` (falling back to PID-bound `AccountIdentity` when `.codex-global-state` is absent). Never compare `reset_at` timestamps to infer identity, and never use `creator_account_id` from pre-switch resumed threads.
2. **Time-ordered quota resolution (`EffectiveUsageResolver`) & rollout originator tagging**:
   - Tag `RolloutRateLimitObservation` with `threadID` and `session_meta.originator` (`"Codex Desktop"` vs `"codex_cli_rs"`), ignoring subagents.
   - When aligned (`drift == nil`), `/wham/usage` is authoritative; rollout windows overlay `apiUsage` only when `rollout.observedAt > apiUsage.fetchedAt` (and after the last identity change) to give intra-poll turn-by-turn feedback while preserving `resetCredits`, immediately yielding back on the next HTTP poll.
   - When genuinely drifted (`drift != nil`), block reset credits and display the running desktop account's freshest quota (comparing `"Codex Desktop"` rollouts from the running process lifetime against Vault `AccountQuota.checkedAt`), isolating terminal CLI rollouts and disk account API usage.
3. **One-click `立即重启` / `Restart` action on the drift status banner**:
   - Add an inline `立即重启` (`Restart`) capsule button in `AccountStatusBannerView` (`AccountSwitchPhase.relaunching`) wired to `AccountsService.beginRelaunchForSharedAuth`, which captures fresh tokens, quits Codex Desktop, protects the desired `auth.json` if the outgoing process flushes an older account's rotated token during shutdown (saving that outgoing token to its own Vault), synchronizes project continuation state, and relaunches Codex Desktop.

## Rejected Alternatives

- **Patching `SessionAuthDriftResolver.compareWindow` to ignore `apiReset > rolloutReset` or adding an arbitrary rollout staleness timeout**: hides one symptom while keeping `reset_at` guesswork, leaving pre-turn blindness, `0%` false negatives, and CLI rollout pollution intact.
- **Treating `state_5.sqlite` `threads.creator_account_id` on `ORDER BY updated_at DESC` as current running identity**: resuming an older thread after a valid account switch retains the original creator's `creator_account_id` and would cause false positives; only threads with `created_at` strictly after both `launchDate` and `auth.json` change prove in-memory `app-server` identity.

## Consequences

- Same-account OAuth token refreshes, early server-side weekly window resets, and idle local rollout histories produce zero false mismatch warnings and never mask live `/wham/usage` updates.
- Real external `auth.json` switches while Codex Desktop is running are detected within seconds before any message is sent, identify the running account accurately, and can be resolved in one click from the banner.
