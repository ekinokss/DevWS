# R2-C2 implementation evidence — external-session launch and focus

> **Historical round evidence.** This document records R2-C2 (launch and focus). The visual
> editor was subsequently integrated in R2-C3; see `r2c3-implementation-evidence.md`.

**Status:** offline implementation and test evidence only. No production deployment,
packaging, release, tag or `main` merge was performed.

| Fact | Value |
| --- | --- |
| Branch | `design/app-window-groups-r1` |
| Accepted baseline | `842b15d29a4c14c9ff60b06a13b1ab66ae31a0fc` |
| Final commit | the branch head containing this file (see `git log -1 --format=%H`) |
| Environment | Windows 11 Pro, PowerShell 7.7.0, elevated suite shell |

## 1. Implemented scope

- The canonical app launch pipeline classifies every `windowHandling: "externalSession"`
  app through `Resolve-DevWSAppWindowGroup`, never through single-HWND selection.
- A present group is never launched, moved, resized, minimized, closed or tagged. Other
  workspace items continue through their normal launch/placement paths.
- A missing group is reclassified from one fresh probe immediately before the launch
  decision. It is launched at most once; finalization accepts one or more eligible visible
  windows without requiring a new PID or a distinct primary window.
- Conflict and ownership/observation errors refuse that app operation with the classifier
  diagnostic. They are never treated as missing and never trigger a launch.
- A bounded timeout is a failure and schedules no retry.
- `ws focus` is an explicit no-op for a group with a diagnostic. It never activates a group
  member arbitrarily. Other apps and terminals keep their normal focus behavior, and a group
  conflict is not suppressed.
- The frozen lifecycle placement plan records groups with `ApplyGeometry=false`; plan
  validation refuses a tampered plan that would apply geometry to a group. Terminal
  placement transport ignores groups.
- Legacy single-window launch/focus/ownership/ambiguity behavior is unchanged.

Not implemented in this round: WPF editor changes, current-desktop capture, hotkey/installer
changes and packaged-product deployment.

## 2. Launch behaviour

| Observation | Behaviour |
| --- | --- |
| Group present (one or many windows, same or different PID) | No launch, no move, no ownership write; exact group count retained |
| Group missing at prepare, still missing at kick | One configured launch command, then bounded polling |
| Launch yields one eligible window | Success, no movement |
| Launch yields two eligible windows | Success, no movement |
| Launch yields no eligible window by deadline | Bounded failure; no retry |
| Group appears between prepare and kick | Fresh recheck; no launch |
| Group disappears between prepare and kick | Fresh recheck; one launch, then bounded presence check |
| Group has an ownership conflict | Preflight failure; no launch |
| Group ownership is unreadable | Preflight failure; not missing; no launch |
| Group recheck enumeration fails | Failure for that group; single-window apps still position normally |
| Group has stored fallback/profile geometry | Never applied by launch; the application owns positions |

## 3. Focus behaviour

| Observation | Behaviour |
| --- | --- |
| Group present | `focus is a no-op` diagnostic; no HWND activated |
| Group missing | `nothing to focus` diagnostic; other items proceed |
| Group conflict/error | App operation refused with the classifier message; no member activated |
| Group beside a single-window app | Single app still focuses normally |
| Group beside managed terminals | Terminal focus path is unchanged |

## 4. Placement protection audit

- `New-DevWSLifecycleLayoutPlan` adds `ApplyGeometry=false` records for groups, skips group
  relative/profile resolution, and returns with zero topology access when every target is a
  group.
- `Assert-DevWSLifecycleLayoutPlan` refuses a plan whose group record has
  `ApplyGeometry=true`.
- `Get-DevWSLifecycleTerminalPlacementRecords` filters to terminals; groups never reach the
  elevated broker/worker transport.
- `Start-DevWSAppLaunchPlan` and `Complete-DevWSAppLaunchPlan` branch on `windowHandling`
  before any `Move-DevWSWindowHwnd` call.
- Reset paths target terminals only; no app reset path can place a group.
- Ordinary managed apps retain all existing geometry, relative-layout, topology and ownership
  protections.

## 5. Test commands and results

All suite runs used elevated PowerShell 7.7.0.

| Purpose | Command | Selected | Passed | Failed | Skipped |
| --- | --- | --- | --- | --- | --- |
| New lifecycle group | `pwsh -NoLogo -NoProfile -File tests\run-tests.ps1 -Group window-group-lifecycle` | 12 | 12 | 0 | 0 |
| Targeted lifecycle/regression set | `pwsh -NoLogo -NoProfile -File tests\run-tests.ps1 -Group validation,selection,app-dispatch,ownership,window-groups,window-group-integration,window-group-lifecycle,p10-pass1,p10-pass2,p10-pass3,focus-capture-probe,lifecycle-lock,lifecycle-layouts,relative-lifecycle,stage1-coordinator,stage2-broker,status,layout-profiles,relative-save,cli-smoke,cli-mutations` | 390 | 390 | 0 | 0 |
| Strict canonical gate | `pwsh -NoLogo -NoProfile -File tests\run-tests.ps1 -RequireFullCoverage` | 949 | 949 | 0 | 0 |

The strict run reported `All 949 selected cases passed.` and exited zero. No worker-pipe or
other environmental failure occurred in this run.

New cases in `window-group-lifecycle`:

1. `C14 present group never launches or moves and accepts same-PID windows`
2. `C15 absent group launches once and accepts one or two windows`
3. `canonical transaction launches a missing group once without moving it`
4. `C16 no verifiable group window fails boundedly without retry`
5. `group conflict or ownership error refuses without launching`
6. `window disappears during preflight reclassifies and launches at most once`
7. `group recheck enumeration failure refuses without masking single apps`
8. `group and terminal placement plans keep the group geometry-free`
9. `group-only launch plan needs no topology and places nothing`
10. `group and single-window app: only the single app is positioned`
11. `C22 group focus is a no-op with a diagnostic; single apps still focus`
12. `legacy single-window launch ambiguity remains unchanged`

The R2-C1 status/capture group (`window-group-integration`, 12 cases) and the R2-A/B
configuration/classifier group (`window-groups`, 14 cases) remain green in the strict suite.

## 6. Contract disposition

| ID | Scenario | Disposition |
| --- | --- | --- |
| C14 | Present group: no launch/move/focus | **PASS (hermetic)** |
| C15 | Absent group, one launch yields one or two windows | **PASS (hermetic)** |
| C16 | Bounded absent-launch failure | **PASS (hermetic)** |
| C22 | Focus two-window group | **PASS (hermetic)** |
| C17–C21 | R2-C1 capture/status scenarios | **PASS (unchanged, strict suite)** |
| C23 | Editor paints external-session item | **NOT TESTED** |
| C24–C30 | Desktop preview, hotkeys, installed three-monitor product | **NOT TESTED** |

`PASS (hermetic)` means deterministic synthetic window probes and injected launch/focus
surfaces against the real production orchestration. No live Firefox window was observed.

## 7. Compatibility and remaining limitations

- Schema v3 and the R2-A/B configuration contract are unchanged.
- Older binaries preserve but do not honor `windowHandling`; they still use single-window
  semantics.
- The packaged WPF editor preserves the property but does not annotate or disable group
  geometry editing.
- Firefox controls its own tabs, profiles and session restoration. DevWS does not capture or
  restore URLs, tabs or history and does not guarantee that Firefox restores a previous
  two-window session.
- No CLI authoring command for `windowHandling` exists.
- Real Firefox qualification, WPF editor integration, Capture Current Desktop and physical
  three-monitor installed-product acceptance remain separate gates.

## 8. Explicitly not qualified

- Live Firefox two-window launch/focus, session restoration or tab preservation.
- Editor behavior for external-session items.
- Current-desktop capture or terminal adoption.
- Installer upgrade/repair/downgrade or packaged-product behavior.
- Physical three-monitor acceptance.
- Production deployment of any kind.
