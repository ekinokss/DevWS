# R2-C1 implementation evidence — external-session status and geometry capture

> **Historical round evidence.** This document records R2-C1 (status and geometry capture).
> Launch and focus were subsequently integrated in R2-C2; see
> `r2c2-implementation-evidence.md` for the current lifecycle behavior.

**Status:** offline implementation and test evidence only. No production deployment,
packaging, release, tag or `main` merge was performed.

| Fact | Value |
| --- | --- |
| Branch | `design/app-window-groups-r1` |
| Accepted baseline | `f0883246da27c9d42182d5c7136ab9edc18819b3` |
| Final commit | the branch head containing this file (see `git log -1 --format=%H`) |
| Environment | Windows 11 Pro, PowerShell 7.7.0, elevated suite shell |

## 1. Implemented scope

- `ws status` uses `Resolve-DevWSAppWindowGroup` exclusively for every enabled
  `windowHandling: "externalSession"` app.
- `ws save` and `ws save-layout` share one capture path (`Get-DevWSLiveLayoutCapture`) that
  splits enabled items into DevWS-managed geometry targets and external-session groups.
- A group is excluded from geometry requirements, rectangle writes and profile entries
  whether it is visible or absent. No group window is enumerated or resolved to one HWND
  during a save.
- A group-only set reports `No managed geometry targets ... Nothing was saved.` before the
  save plan, topology sample, capture or canonical write.
- `ws show-layout` and the layout listing annotate a group as
  `external session — positions controlled by the application` and display no effective
  rectangle for it.
- Single-window dedicated/shared status, ownership, ambiguity and capture behavior is
  unchanged.

Not implemented in this round: group-aware launch, group-aware focus, WPF editor changes,
current-desktop capture, hotkey/installer/package changes.

## 2. Status behavior

| Observation | Group status | Model fields |
| --- | --- | --- |
| One or more eligible visible windows | `present` | exact `WindowCount`; `Hwnd = 0`; all eligible HWNDs in `CandidateHwnds` |
| Zero eligible visible windows | `missing` | count 0 |
| A member carries any DevWS ownership property | `conflict` | reason `ownership-conflict`; conflicting HWNDs listed |
| Ownership unreadable | `error` | reason `ownership-corrupt`; never reported as `missing` |
| Malformed snapshot / observation failure | `error` | reason `group-observation-error` |
| Enumeration throws | command failure | not converted into any state |
| Hidden matching window | not a candidate | excluded from the count |

The status summary preserves its legacy text when no group conflict exists and appends
`· N conflict` only when `N > 0`. A group config also renders a note that the application,
not DevWS, controls its window positions. Status never tags ownership, selects a primary
window, moves or focuses anything.

## 3. Capture behavior

| Set content | `ws save` / `ws save-layout` |
| --- | --- |
| Terminal(s) + external-session group | Terminal geometry captured; group not observed; no group rectangle or profile entry |
| External-session group absent, terminal present | Same success; no group observation required |
| Only external-session apps | `No managed geometry targets ... Nothing was saved.`; no plan, topology, capture or write |
| Managed terminal inaccessible/missing | Refused; canonical file unchanged |
| Single-window app ambiguous | Refused; canonical file unchanged |
| Topology changes during capture | Refused; canonical file unchanged |
| Existing group fallback/profile geometry | Preserved byte-for-byte in semantics; never reinterpreted |

Freshness is operation-specific:

- `ws status` takes one fresh tolerant enumeration per invocation because presence/count is
  its output. A failed enumeration propagates; it is never a false state.
- `ws save` / `ws save-layout` need no group snapshot. The group is excluded before app
  enumeration, so an absent, duplicated, disappearing or corrupt browser observation cannot
  block terminal geometry or create a false success.
- `ws show-layout` is configuration-only and reads no live windows.
- A future launch/focus transaction must take a fresh snapshot; no status/layout model may
  be reused for it.

## 4. Test commands and results

All suite runs used elevated PowerShell 7.7.0.

| Purpose | Command | Selected | Passed | Failed | Skipped |
| --- | --- | --- | --- | --- | --- |
| New integration group | `pwsh -NoLogo -NoProfile -File tests\run-tests.ps1 -Group window-group-integration` | 12 | 12 | 0 | 0 |
| Targeted regression set | `pwsh -NoLogo -NoProfile -File tests\run-tests.ps1 -Group validation,window-groups,window-group-integration,display,cli-smoke,cli-mutations,ownership,focus-capture-probe,save-snapshot,startup-retirement,status,layout-profiles,relative-lifecycle,relative-save,editor-backend` | 270 | 270 | 0 | 0 |
| Strict canonical gate | `pwsh -NoLogo -NoProfile -File tests\run-tests.ps1 -RequireFullCoverage` | 937 | 937 | 0 | 0 |

The strict run reported `All 937 selected cases passed.` and exited zero.

New cases in `window-group-integration`:

1. `status reports external-session presence with an exact count and no primary hwnd`
2. `status distinguishes external-session missing, hidden, conflict and error states`
3. `status preserves single-window app behavior beside an external-session group`
4. `status fails closed when external-session app enumeration fails`
5. `show-layout annotates external-session items without advertising a rectangle`
6. `C17/C18 group-aware capture never observes the browser and still captures terminals`
7. `C17 mixed save updates terminal geometry only and preserves the group fallback`
8. `C19 external-session-only save is an explicit no-op with no observation or write`
9. `C20 inaccessible managed terminal still refuses when a group is present`
10. `C21 topology change during a group-aware save aborts without a write`
11. `mixed profile save preserves external-session fallback and profile geometry`
12. `single-window app ambiguity still refuses a group-aware capture`

Environmental note: one earlier strict run failed `worker-pipe` case
`a lost ACCEPTED is UncertainNoAck and never replays` with `NotTransmitted`. The case passed
when the `worker-pipe` group was rerun in isolation (34/34), and the subsequent strict run was
fully green. The failure is a disposable pipe-fixture timing issue unrelated to R2-C1; it is
recorded here rather than hidden.

The R1 artifacts still pass:

- `qualification\app-window-groups\validate-contract.ps1` — 30 scenarios, 10 areas.
- `qualification\app-window-groups\legacy-ambiguity-smoke.ps1` — legacy ambiguity unchanged.

## 5. R1 contract matrix disposition for this round

| ID | Scenario | Disposition | Evidence |
| --- | --- | --- | --- |
| C17 | Group present with two windows and a managed terminal | **PASS (hermetic)** | terminal-only capture/save; group never enumerated; group fallback and profile entries preserved |
| C18 | Group absent and managed terminal present | **PASS (hermetic)** | capture succeeds without any group observation |
| C19 | Only external-session groups | **PASS** | explicit no-op; plan/topology/capture/write stubs never called; canonical hash unchanged |
| C20 | Managed terminal inaccessible plus group | **PASS (hermetic)** | refusal; canonical hash unchanged; group policy did not mask it |
| C21 | Topology changes during managed capture | **PASS (hermetic)** | refusal; canonical hash unchanged |
| C14 | Present group: no launch/move/focus | **NOT TESTED** | R2-C2 |
| C15 | Absent group, one launch yields two windows | **NOT TESTED** | R2-C2 |
| C16 | Bounded absent launch failure | **NOT TESTED** | R2-C2 |
| C22 | Focus two-window group | **NOT TESTED** | R2-C2 |
| C23 | Editor paints external-session item | **NOT TESTED** | editor intentionally untouched |

`PASS (hermetic)` means the behavior is covered with deterministic synthetic probe/topology
records against the real implementation. It does not mean a live Firefox window was observed.
Live two-window Firefox, session restoration, current-desktop capture and three-monitor
installed-product acceptance remain **NOT TESTED**.

## 6. Compatibility limitations

- Schema v3 is unchanged. `windowHandling` remains an optional additive item property.
- Older binaries still preserve but do not honor the policy: they treat the app as ordinary
  `shared` and may refuse two-window ambiguity or apply single-window geometry.
- The packaged WPF editor preserves the property but does not annotate the item as
  non-draggable. Its mutation allowlist already forbids changing `windowHandling`.
- `ws launch` and `ws focus` still use the legacy single-window path for these apps.
- No CLI authoring command for `windowHandling` exists yet.
- No Firefox session/tab recovery guarantee is made; Firefox controls that behavior.
- The existing stored fallback and profile rectangles are compatibility state, not a claim
  about the live positions of Firefox windows.

## 7. Explicitly not qualified

- Live group-aware launch or focus.
- Real Firefox two-window presence/absence or session restoration.
- `Capture Current Desktop`, desktop discovery or terminal adoption.
- WPF editor rendering, dragging or annotation.
- Installer upgrade/repair/downgrade or packaged-product behavior.
- Any three-monitor installed-product acceptance.
- Production deployment of any kind.
