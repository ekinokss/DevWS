# R2-A/B implementation evidence — external-session application groups

> **Historical round evidence.** This document records R2-A/B (configuration contract and
> pure classifier). Status and geometry capture were subsequently integrated in R2-C1; see
> `r2c1-implementation-evidence.md` for the current behavior.

**Status:** offline implementation only. No production host deployment, packaging, release or
`main` merge is authorized or was performed by this round.

| Fact | Value |
| --- | --- |
| Branch | `design/app-window-groups-r1` |
| Baseline commit | `9001e0207588afdb5147d3fc28ac7c41c4898eb9` |
| Baseline `main` | `7bed8d3f0f1e44c57f0f26406d18a7c2ada093c0` |
| Final commit | the branch head containing this file (see `git log -1 --format=%H`) |
| Environment | Windows 11 Pro, PowerShell 7.7.0, elevated suite shell |

## 1. Implemented scope

- Optional app property `windowHandling` with exactly `single` (default when absent) and
  `externalSession`.
- `externalSession` requires an explicit `instanceMode` of `shared`. `dedicated` and a missing
  mode are rejected, including through the installer's relaxed historical-v3 recognizer.
- `windowHandling` is rejected on terminals. The existing app `instanceMode` rules are
  unchanged.
- Same-id `shared` definitions must agree on `windowHandling` across sets. Explicit `single`
  and an absent property are equivalent.
- `Resolve-DevWSAppWindowGroup` (pure classifier) returns `Status`, `WindowCount`, `Hwnds`,
  `Conflicts`, `DisappearedHwnds` and a diagnostic. It never returns or selects a primary
  HWND and never writes ownership, geometry or process state.
- Legacy `Resolve-DevWSAppWindowSelection` for `dedicated`/`shared` is untouched at the
  observable contract level.

## 2. Exact validation behavior

| Input | Result |
| --- | --- |
| `windowHandling` absent | valid; effective policy is `single` |
| `windowHandling: "single"` | valid |
| `windowHandling: "externalSession"` + `instanceMode: "shared"` | valid |
| `windowHandling: "externalSession"` + `instanceMode: "dedicated"` | invalid before any write |
| `windowHandling: "externalSession"` + missing `instanceMode` | invalid, also on the relaxed installer path |
| `windowHandling: "ExternalSession"`, `"EXTERNALSESSION"`, `"external-session"`, padded value | invalid (exact lower-case spelling) |
| `windowHandling: null`, number, boolean, object | invalid (must be a string) |
| `windowHandling` on a terminal | invalid |
| Same app id `shared` in two sets, `externalSession` vs `single`/absent | invalid (cross-set difference on `windowHandling`) |
| Same app id `shared` in two sets, `single` vs absent | valid (equivalent) |

Invalid documents are refused by `Assert-DevWSConfig` and by the serialized-result gate inside
`Save-DevWSConfig`; the canonical file is unchanged and no temporary file remains.

## 3. Pure classifier behavior

| Input state | `Status` | Count / collections |
| --- | --- | --- |
| One or more eligible visible matches | `present` | exact `WindowCount`; `Hwnds` in probe order |
| Zero eligible visible matches | `missing` | 0 |
| Visible match carries any DevWS ownership property | `conflict` | 0; `Conflicts` names HWND and owner |
| Matching candidate reports unreadable ownership | `error` | 0; no fallback and no false `missing` |
| Identical duplicate HWND records | collapsed | counted once |
| Same HWND with conflicting facts | `error` | 0; never double-counted |
| Live re-check reports the window gone | excluded | reported in `DisappearedHwnds` |
| Live re-check throws | `error` | 0 |
| Policy is not `externalSession` | `error` | 0; primitive misuse is refused |

Hidden windows are never candidates. Unrelated non-matching windows never affect the group.

## 4. Test commands and results

All suite runs used an elevated PowerShell 7.7.0 shell (the suite creates protected-state
fixtures owned by `BUILTIN\Administrators` and fails closed without elevation). Hosted CI is
not an installed-product qualification.

| Purpose | Command | Selected | Passed | Failed | Skipped |
| --- | --- | --- | --- | --- | --- |
| New group | `pwsh -NoLogo -NoProfile -File tests\run-tests.ps1 -Group window-groups` | 14 | 14 | 0 | 0 |
| Legacy regression | `pwsh -NoLogo -NoProfile -File tests\run-tests.ps1 -Group validation,selection,app-dispatch,ownership,config-persistence,cli-mutations,status,editor-backend` | 152 | 152 | 0 | 0 |
| Source hygiene | `pwsh -NoLogo -NoProfile -File tests\run-tests.ps1 -Group source-hygiene` | 17 | 17 | 0 | 0 |
| Strict canonical gate | `pwsh -NoLogo -NoProfile -File tests\run-tests.ps1 -RequireFullCoverage` | 925 | 925 | 0 | 0 |

The strict run reported `All 925 selected cases passed.` and exited zero. The canonical suite
is the source of truth for these counts; the group runs are the deterministic targeted
checks.

New cases in the `window-groups` group:

1. `windowHandling defaults to single, accepts explicit modes and round-trips`
2. `externalSession requires shared and malformed values are rejected before any write`
3. `windowHandling is app-only and cross-set consistency covers it`
4. `legacy schema v3 documents without windowHandling parse and round-trip unchanged`
5. `legacy single-window dedicated and shared selection is unchanged`
6. `group classifier reports present with an exact count and no primary window`
7. `group classifier accepts distinct PIDs with the same executable`
8. `group classifier excludes hidden helper windows`
9. `group classifier refuses ownership conflicts instead of ignoring them`
10. `group classifier reports corrupted ownership as an error, never missing`
11. `group classifier deduplicates identical records and refuses incoherent duplicates`
12. `group classifier excludes disappearing candidates and reports them`
13. `group classifier refuses malformed snapshots and non-group policies`
14. `group classification is pure and never mutates ownership or geometry`

The separate R1 artifacts also still pass:

- `qualification\app-window-groups\validate-contract.ps1` — 30 unique scenarios, 10 areas.
- `qualification\app-window-groups\legacy-ambiguity-smoke.ps1` — legacy dedicated/shared
  ambiguity and single-match behavior unchanged.

One initial full-suite run failed a pre-existing source-hygiene case because the R1
qualification artifacts were bare-LF in this worktree. Normalizing their working-tree line
endings (no blob content change) resolved it; the strict run above is the final result.

## 5. R1 contract matrix disposition

`PASS` means the stated behavior is implemented and covered by a deterministic hermetic test
on this branch. It does not mean a live Firefox or installed-product scenario was exercised.
`NOT TESTED` is used for scenarios owned by later rounds or requiring the physical host.

| ID | Scenario | Disposition | Evidence / reason |
| --- | --- | --- | --- |
| C01 | Absent `windowHandling` | **PASS** | default helper + legacy selection regression case |
| C02 | Dedicated with two unowned matches | **PASS** | unchanged ambiguity refusal, dedicated and shared cases |
| C03 | Shared with two eligible matches | **PASS** | unchanged ambiguity refusal |
| C04 | `externalSession` + `dedicated` | **PASS** | validation rejection and no-write hash assertion |
| C05 | Unknown `windowHandling` value | **PASS** | exact-value, casing, padding and non-string rejections |
| C06 | Cross-set shared mismatch on `windowHandling` | **PASS** | rejection; explicit `single` equals absent |
| C07 | Two visible same-PID windows | **PASS (pure)** | count 2, both HWNDs, no primary HWND; purity test forbids ownership writes |
| C08 | Two visible different-PID same-exe windows | **PASS (pure)** | count 2; both handles |
| C09 | Two visible plus invisible helper | **PASS (pure)** | hidden helper excluded; count 2 |
| C10 | No visible eligible window | **PASS (pure)** | `missing`, count 0 |
| C11 | Match owned by another dedicated app | **PASS (pure)** | `conflict`, no count; stale self-ownership also refuses |
| C12 | Corrupted ownership on a candidate | **PASS (pure)** | `error`, no fallback, never `missing` |
| C13 | Duplicate HWND / disappearing candidate | **PASS (pure)** | identical duplicates collapse; conflicting duplicates error; verifier excludes and reports disappearance |
| C14 | Present group: no launch/move/focus | **NOT TESTED** | lifecycle integration is R2-C and deliberately not implemented |
| C15 | Absent group, one launch yields two windows | **NOT TESTED** | R2-C |
| C16 | Bounded absent launch failure | **NOT TESTED** | R2-C |
| C17 | Capture terminal, preserve group layout | **NOT TESTED** | R2-C |
| C18 | Group absent, capture terminal only | **NOT TESTED** | R2-C |
| C19 | Only external groups: explicit no-op | **NOT TESTED** | R2-C |
| C20 | Inaccessible terminal plus group | **NOT TESTED** | R2-C |
| C21 | Topology changes during capture | **NOT TESTED** | R2-C |
| C22 | Focus two-window group | **NOT TESTED** | R2-C |
| C23 | Editor paints external-session item | **NOT TESTED** | R2-C; editor contract updated only to forbid property changes |
| C24 | Desktop preview of arbitrary terminals | **NOT TESTED** | R3, not implemented |
| C25 | Stale preview before save | **NOT TESTED** | R3, not implemented |
| C26 | Owner shortcut remains sole handler | **NOT TESTED** | R4; no hotkey/startup change was made |
| C27 | `ws bind` disabled-AHK hazard | **NOT TESTED** | R4; no binding change was made |
| C28 | Old schema v3 configurations | **PASS** | neutral v3 fixture has no property; semantic round trip is unchanged |
| C29 | Package update/repair preserves the field | **NOT TESTED** | installer/packaging and installed product were not touched |
| C30 | Three physical monitors | **NOT TESTED** | no installed-product or physical display campaign |

Additional row outside the numbered matrix:

| Scenario | Disposition | Reason |
| --- | --- | --- |
| Live two-window Firefox on a disposable guest | **NOT TESTED** | R2-D; this round has no live window fixture |

## 6. Compatibility limitations

- **Schema v3 is unchanged.** `windowHandling` is an optional additive item property; no
  schema version bump or migration is introduced.
- **Older binaries** validate a document containing `windowHandling` (they have no item
  allowlist) and preserve the property on round trip, but they do not honor the policy. They
  treat the app as ordinary `shared`: one window works, two visible windows still produce
  `ambiguous`. They may therefore save or move a rectangle for one member window. Do not use
  an `externalSession` configuration with an older DevWS binary when multi-window behavior
  matters.
- **Packaged WPF editor (v0.4.0)** preserves unknown properties, including `windowHandling`,
  and its server-side mutation allowlist cannot change `match`, `launch`, `instanceMode`,
  `windowHandling` or `enabled`. It does not yet annotate an external-session item as
  non-draggable and it still treats the stored `layout` as ordinary geometry. The editor
  cannot erase the field, but it is not yet an external-session-aware authoring surface.
- **Lifecycle/capture/CLI status are not integrated.** `ws launch`, `ws focus`,
  `ws save-layout`, `ws save`, `ws show-layout`, `ws status` and the editor still use the
  legacy single-window path for an `externalSession` app. With two windows the legacy path
  refuses ambiguity; with one window it may apply single-window geometry. This round makes no
  Firefox-restoration, current-desktop-capture or geometry-exclusion claim.
- **No CLI authoring command** for `windowHandling` exists yet. The property is authored by
  editing the configuration JSON.

## 7. Explicitly not qualified

- Real Firefox two-window presence/absence, launch-once, or session restoration.
- `Capture Current Desktop`, read-only desktop preview or terminal adoption.
- Editor annotation or non-draggable rendering for external-session items.
- Any three-monitor installed-product acceptance.
- Installer upgrade/repair/downgrade behavior with the new property in a packaged release.
- Physical production host deployment of any kind.
