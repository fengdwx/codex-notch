---
status: active
contract_ids: [ACCOUNTS-AUTH-REFRESH-070]
supersedes: []
superseded_by: null
owner: project-maintainer
created_at: 2026-12-11
last_verified_commit: null
---

# Refresh OAuth Tokens on 401 Before Marking an Account Signed Out

## Context

In `ACCOUNTS-SWITCHER-UI-066`, any HTTP `401` response from `GET https://chatgpt.com/backend-api/wham/usage` immediately marked an account `.reauthRequired` (`已退出` / `Signed out`), excluded it from the `K/N` available pool, and warned the user that switching would require re-login inside Codex.

Real-machine forensics on a standby account (`fengdwccx`, last imported/refreshed 10.5 days earlier) revealed that ChatGPT/Codex OAuth `access_token` JWTs expire after 10 days (and Codex proactively refreshes after `TOKEN_REFRESH_INTERVAL = 8` days), whereas the accompanying `refresh_token` remains valid much longer. Because Codex Desktop only refreshes the active `~/.codex/auth.json`, any standby account idle for more than 8–10 days returned HTTP `401` on `/wham/usage` and was falsely labeled `已退出`, yet worked immediately after switching because Codex Desktop refreshed its tokens via `POST https://auth.openai.com/oauth/token` within seconds of launch.

## Decision

1. **Reactive OAuth token refresh on HTTP `401`**:
   - Add `CodexOAuthTokenRefresher` matching `openai/codex`'s JSON `refresh_token` grant (`POST <trusted-issuer>/oauth/token` with `grant_type`, `client_id`, `refresh_token`, and `refresh_reason = unauthorized_recovery`).
   - Only trigger refresh reactively after `/wham/usage` returns HTTP `401`; never rotate single-use refresh tokens proactively while `access_token` still succeeds.
   - Validate `oauth_provenance.issuer` strictly against `https://openai.com` / `https://*.openai.com` before sending a `refresh_token`, and verify identity compatibility before overwriting stored credentials.
2. **Single-flight rotation safety and atomic persistence**:
   - Deduplicate concurrent refreshes per account ID inside `@MainActor` `inFlightTokenRefreshes` so a single-use `refresh_token` is never submitted twice concurrently.
   - Shield the refresh task from caller cancellation and persist rotated credentials atomically (`0600`) to `Vault/<id>.authdata` immediately upon HTTP `200` before retrying `/wham/usage` once.
   - `AccountsService.switchTo(_:)` awaits any in-flight refresh for the target or outgoing account before reading Vault credentials so a switch can never write a pre-rotation `refresh_token`.
3. **Never race a running Codex process on `~/.codex/auth.json`**:
   - For standby accounts not currently backing `~/.codex/auth.json`, refresh safely in Vault.
   - For the active account backing `~/.codex/auth.json`:
     - If `~/.codex/auth.json` already changed on disk while `/wham/usage` was in flight, retry with the updated on-disk token.
     - If **no** Codex Desktop or external `codex` CLI process is running, refresh safely and atomically update both Vault and `~/.codex/auth.json` (compare-and-swap against the pre-rotation file contents).
     - If Codex Desktop or an external CLI session **is** running, never call `/oauth/token` concurrently. When a `refresh_token` is present and the access token is expired (`exp <= now + 5m`), `last_refresh >= 8d`, or within 20 seconds of a switch completion, defer to Codex's own refresh (stale/`旧`) instead of falsely marking `.reauthRequired`.
4. **Accurate permanent vs transient failure classification**:
   - Mark `.reauthRequired` (`已退出`) only on missing/invalid `auth.json`, missing `refresh_token`, permanent OAuth rejection (`401`, `400 + invalid_grant`, `refresh_token_expired`, `refresh_token_reused`, `refresh_token_invalidated`, `refresh_token_revoked`), a fresh non-expired active token rejected while Codex is running, or a second `401` immediately after a fresh token was minted.
   - Preserve transient refresh errors (network errors, timeouts, `429`/`5xx`, malformed payloads) as stale (`旧`) rather than `已退出`.

## Rejected Alternatives

- **Proactively refreshing standby accounts on a background timer**: introduces unnecessary single-use `refresh_token` rotation even when the user never opens the account drawer, increasing the chance of cross-device token conflicts if a user copied `auth.json`.
- **Displaying a "needs switch to refresh" label without calling `/oauth/token`**: cannot display live quota for standby accounts and cannot distinguish a genuinely revoked session (which still has a `refresh_token` string in `auth.json`) from a simply expired `access_token`.
- **Refreshing `~/.codex/auth.json` even while Codex Desktop is running**: risks concurrent refresh-token rotation with Codex's in-memory `AuthManager`, triggering `refresh_token_reused` and genuinely signing the user out.

## Consequences

- Standby accounts whose `access_token` expired after 8–10 days seamlessly refresh their credentials and report live quota instead of falsely showing `已退出`.
- Genuine sign-outs (deleted `auth.json`, revoked/reused/expired `refresh_token`) remain accurately flagged as `.reauthRequired`.
- No persistent schema changes are introduced; rolling back requires only reverting the code commit.
