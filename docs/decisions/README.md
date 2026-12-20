# CodexNotch Architecture Decisions

Record decisions here only when they affect active behavior contracts, could be accidentally changed by a future agent, or capture a historical failure boundary.

| Decision | Status | Related contract | Description |
|---|---|---|---|
| [001-fixed-canvas-notch-motion](001-fixed-canvas-notch-motion.md) | superseded | `NOTCH-MOTION-002` | Fixed NSPanel canvas with an expanding inner SwiftUI island |
| [004-zip-and-dmg-local-release](004-zip-and-dmg-local-release.md) | active | `PACKAGE-VERIFY-006`, `PACKAGE-DMG-018` | Keep a verified ZIP fallback while adding a verified DMG installation path |
| [005-static-card-transitions-and-completion-cue](005-static-card-transitions-and-completion-cue.md) | active | `NOTCH-MOTION-003`, `NOTCH-LAYOUT-038` | Keep the fixed canvas while removing card transitions and completion fireworks |
| [006-hidden-notch-hover-recovery](006-hidden-notch-hover-recovery.md) | superseded | `NOTCH-VISIBILITY-040` | Keep a transparent notch hover sensor so the hidden display can be recovered from the physical notch |
| [007-suppress-notch-over-full-screen-content](007-suppress-notch-over-full-screen-content.md) | superseded | `NOTCH-VISIBILITY-040` | Suppress the complete notch panel over native and borderless full-screen content |
| [008-local-thread-summary-titles](008-local-thread-summary-titles.md) | active | `CONVERSATION-TITLE-041`, `PRIVACY-BOUNDARY-005` | Resolve row labels from Codex's read-only thread summaries rather than rollout messages |
| [009-keep-notch-visible-across-full-screen-apps](009-keep-notch-visible-across-full-screen-apps.md) | active | `NOTCH-VISIBILITY-042` | Keep the requested notch surface available in native and borderless full-screen applications |
| [010-layer-backed-quota-motion](010-layer-backed-quota-motion.md) | active | `QUOTA-SEMANTICS-046` | Keep 8 FPS quota motion while moving persistent ring and wave frames out of SwiftUI |
| [011-ignore-subagent-rollouts](011-ignore-subagent-rollouts.md) | active | `ACTIVITY-STATE-005`, `CONVERSATION-TITLE-041` | Ignore child-agent rollouts in notch activity and conversation history |
| [012-manual-release-update-check](012-manual-release-update-check.md) | superseded | `APP-UPDATE-001` | Check the latest public stable release manually from Settings |
| [013-no-notch-floating-bar](013-no-notch-floating-bar.md) | superseded | `NOTCH-VISIBILITY-044` | Show the same status surface as a top-center floating bar on displays without a physical notch |
| [014-top-attached-no-notch-activity-island](014-top-attached-no-notch-activity-island.md) | superseded | `NOTCH-VISIBILITY-045` | Attach a compact, state-driven activity island to the screen top on displays without a physical notch |
| [015-no-notch-task-status-island](015-no-notch-task-status-island.md) | superseded | `NOTCH-VISIBILITY-046` | Fit a task-title status island inside the measured menu-bar height on displays without a physical notch |
| [016-sword-wanderer-battle-island](016-sword-wanderer-battle-island.md) | active | `NOTCH-VISIBILITY-050` | Reuse the validated local Sword Wanderer pet for an overlapping endless slime battle loop |
| [017-mirrored-display-menu-bar-fallback](017-mirrored-display-menu-bar-fallback.md) | superseded | `NOTCH-VISIBILITY-047` | Keep no-notch islands out of mirrored ordinary app content while preserving live geometry recovery |
| [018-running-notch-marquee](018-running-notch-marquee.md) | superseded | `QUOTA-SEMANTICS-043` | Add a restrained layer-backed outline marquee to the running physical-notch compact surface |
| [019-low-cadence-notch-marquee](019-low-cadence-notch-marquee.md) | superseded | `QUOTA-SEMANTICS-044` | Bridge low-cadence outer-edge marquee steps with delayed fading copies |
| [020-running-notch-breathing-light](020-running-notch-breathing-light.md) | superseded | `QUOTA-SEMANTICS-045` | Use a centered breathing light for the running physical-notch state |
| [021-visible-quota-halo-running-cue](021-visible-quota-halo-running-cue.md) | active | `QUOTA-SEMANTICS-046` | Put the running cue behind the real visible compact quota indicators |
| [033-mirrored-display-floating-island](033-mirrored-display-floating-island.md) | active | `NOTCH-VISIBILITY-050` | Keep the enabled island visible in the mirror master's current coordinate space |
| [040-running-signature-shimmer](040-running-signature-shimmer.md) | superseded | `FLOATING-CENTER-053` | Restore a soft masked text highlight while retaining signature geometry and motion gates |
| [041-continuous-signature-shimmer](041-continuous-signature-shimmer.md) | superseded | `FLOATING-CENTER-054` | Keep personal signatures shimmering slowly through running, completion and idle |
| [042-seamless-signature-light](042-seamless-signature-light.md) | superseded | `FLOATING-CENTER-055` | Move a repeating light band at constant speed without pauses or dark intervals |
| [043-faster-signature-light](043-faster-signature-light.md) | superseded | `FLOATING-CENTER-056` | Shorten the seamless signature light period to five seconds |
| [044-signature-without-status-dot](044-signature-without-status-dot.md) | superseded | `FLOATING-CENTER-057` | Center personal signature text without its preceding status dot |
| [045-hover-response-and-shadow](045-hover-response-and-shadow.md) | active | `NOTCH-MOTION-008` | Add a small compact hover response and a faint exterior shadow while retaining main transitions |
| [046-settings-window-activation](046-settings-window-activation.md) | active | `SETTINGS-WINDOW-019` | Activate and reveal the existing Settings window on every request |

| [047-sparkle-in-app-updates](047-sparkle-in-app-updates.md) | active | `APP-UPDATE-002` | Download, verify, install and relaunch signed updates inside the app |

| [053-count-based-recent-history](053-count-based-recent-history.md) | active | `ACTIVITY-STATE-007` | Keep five recent conversation candidates without an age cutoff |
| [057-native-glint-mask](057-native-glint-mask.md) | active | `QUOTA-ALIGNMENT-056`, `SETTINGS-MOTION-021` | Keep the rotating inner glint and circular clipping in one native layer coordinate space |
| [058-settings-and-quota-readability](058-settings-and-quota-readability.md) | active | `UI-READABILITY-058` | Fit Settings to its content, quiet explanations and decoration, and show a labelled sample quota |
| [060-transient-completion-and-distinct-states](060-transient-completion-and-distinct-states.md) | active | `ACTIVITY-FEEDBACK-060` | Keep running and idle steady, show completion briefly, and share legible floating states with Settings |
| [061-single-row-running-flow](061-single-row-running-flow.md) | active | `FLOATING-FLOW-061` | Make the minimal flow a single centered light, with a static fallback and brief check |
| [062-refined-single-row-styles](062-refined-single-row-styles.md) | active | `FLOATING-STYLES-062` | Refine signature, orbit and timer with single-row marks and quiet resting states |
| [071-account-drawer-quick-actions](071-account-drawer-quick-actions.md) | active | `ACCOUNTS-QUICK-ACTIONS-071` | Add toolbar `+` menu, per-card right-click quick actions, inline delete confirmation, standalone login window, and menu-safe hover lock |
| [072-deterministic-desktop-auth-drift](072-deterministic-desktop-auth-drift.md) | active | `ACCOUNTS-SESSION-DRIFT-072` | Replace `reset_at` drift heuristics with deterministic `.codex-global-state` `ownerHash` identity verification, time-ordered quota merging, and one-click banner restart |

New decisions must include `status`, `contract_ids`, rejected alternatives, and consequences. When a decision changes, retain the old document and point to the new one with `superseded_by`.
