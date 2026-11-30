# R2-C3 implementation evidence — external-session visual editor

**Status:** offline implementation and test evidence only. No deployment, packaging, release,
tag or `main` merge was performed.

| Fact | Value |
| --- | --- |
| Branch | `design/app-window-groups-r1` |
| Accepted baseline | `330e0cce79207ca616c24f08e32499912a9ad724` |
| Final commit | the branch head containing this file (see `git log -1 --format=%H`) |
| Environment | Windows 11 Pro, PowerShell 7.7.0, .NET SDK 9.0.320, elevated shell for the canonical suite |

## 1. Backend projection

`Get-EditorProjection` now carries, per item:

- `windowHandling` (`single` or `externalSession`);
- `geometryControlledByApp` and `editableGeometry`;
- `geometryNote`;
- `rect` / `operationalRect` (`null` for an external-session group);
- `profileEntries` (every stored profile rectangle for the item);
- `compatibilityGeometry` containing stored fallback, relative and profile data plus an
  explicit `kind: "stored-compatibility"` marker and note.

Ordinary terminals and single-window apps keep their existing effective rectangles and remain
editable. The backend uses `Get-DevWSEffectiveLayout`; it does not define a second geometry
policy. A group’s stored fallback, relative layout and profile entries are preserved as
compatibility data and never reported as an operational rectangle.

## 2. WPF editor behaviour

- External-session items remain in the configured item list, labelled
  `external session (application-controlled)`.
- Selecting one displays
  `External session — window positions are controlled by the application. Geometry editing is unavailable; stored fallback/profile rectangles are compatibility data only.`
- `CanEditGeometry`, `CanEditSelectedScope`, `CanConvertToRelative` and
  `CanConvertToAbsolute` are false; no editable geometry scopes are created.
- X/Y/W/H fields and Apply are disabled; conversion buttons are disabled; the relative/profile
  scopes are empty.
- Canvas drawing skips group items; hit-testing skips them; `GetSelectedDisplayRect` returns
  null; no handles or cursor resize affordances are offered. A canvas legend explains why the
  group is not drawn.
- `WorkspaceCanvas.SelectionAutomationText` and the XAML `GeometryPolicyText` block expose the
  non-editable state through UI Automation/accessibility properties.
- Terminal and ordinary single-window app geometry remains editable.

## 3. Server-side protection

`Get-EditorDraftAudit` resolves each allowed geometry path against the **canonical** item and
its authoritative `windowHandling`; a client-provided `editableGeometry` flag is never trusted.
Paths covering `layout`, `layoutMode`, `layoutRelative` and
`layoutProfiles/*/layouts/<itemId>/*` for a group are refused with:

- code `external-session-geometry`;
- the offending JSON path and canonical item id;
- no preview result and no canonical write;
- no temporary file.

The existing revision, topology, warning acknowledgement, validation and atomic-save gates are
unchanged. Ordinary geometry in the same mixed set still passes the allowlist and saves.

## 4. Test evidence

| Purpose | Command | Result |
| --- | --- | --- |
| Editor GUI functional suite | `dotnet run --project tests\editor-gui\DevWS.Editor.Tests.csproj -c Release` | **53 passed, 0 failed** |
| Editor backend focused suite | `pwsh -NoLogo -NoProfile -File tests\editor-backend.tests.ps1` | **390 assertions passed, 0 failed, 1 skipped** (pre-existing bundled-default environment skip) |
| Canonical editor/R2 targeted groups | `pwsh -NoLogo -NoProfile -File tests\run-tests.ps1 -Group editor-backend,display,layout-profiles,window-groups,window-group-integration,window-group-lifecycle` | **72 selected, 72 passed, 0 failed, 0 skipped** |
| Strict canonical gate | `pwsh -NoLogo -NoProfile -File tests\run-tests.ps1 -RequireFullCoverage` | **949 selected, 949 passed, 0 failed, 0 skipped** |

New editor GUI cases:

1. `view model projects external session without geometry control`
2. `external session item disables all editor geometry paths`
3. `canvas excludes external-session items from hit-testing`
4. `external session accessibility text is explicit`

The backend suite additionally asserts:

- projection exposes `windowHandling`, application ownership, null effective rectangle,
  fallback/relative/profile compatibility data and `stored-compatibility`;
- crafted preview mutations of `layout`, `layoutRelative`, `layoutMode` and an existing group
  profile entry return `external-session-geometry`;
- a crafted **save** of group geometry is refused;
- rejected requests leave the canonical hash unchanged and leave no `.tmp`;
- an ordinary terminal geometry save succeeds in the same mixed set while group fallback,
  relative and profile geometry plus `windowHandling`/`instanceMode` remain unchanged.

Environmental notes:

- `dotnet build` produced untracked `bin/`/`obj/` trees. The repository source-hygiene tests
  scan the working tree and initially flagged generated NuGet files; removing those build
  outputs restored the canonical suite. No source or test behavior was changed to satisfy the
  hygiene scan.
- One full-suite run hit a transient `cwd` child-process timing failure. The `cwd` group passed
  31/31 in isolation and the subsequent strict run was fully green.

## 5. Test matrix disposition

| # | Requirement | Result |
| --- | --- | --- |
| 1 | Projection of a two-window Firefox external-session item | **PASS** (backend projection + GUI view-model) |
| 2 | No primary HWND or fake effective rectangle | **PASS** (`rect`/`operationalRect` null; no HWND field) |
| 3 | Item remains visible and selectable | **PASS** (item list label + `SelectItem`) |
| 4 | Canvas drag/resize unavailable | **PASS** (no display rect, handles or hit-test) |
| 5 | Numeric geometry editing unavailable | **PASS** (fields/apply disabled; VM refusal) |
| 6 | Relative and profile geometry editing unavailable | **PASS** (empty scopes, conversion disabled, DraftDocument guards) |
| 7 | Keyboard/alternative UI paths cannot bypass | **PASS** (all VM/DraftDocument mutation paths guarded; server audit) |
| 8 | Crafted backend save modifying group geometry rejected | **PASS** (`external-session-geometry`) |
| 9 | Rejected requests leave bytes unchanged and no temp file | **PASS** |
| 10 | Ordinary terminal geometry remains editable/saveable | **PASS** (GUI + backend mixed save) |
| 11 | Ordinary single-window app geometry remains editable | **PASS** (GUI view-model edit) |
| 12 | Mixed group/terminal preview/save preserves group compatibility geometry | **PASS** |
| 13 | Existing revision/warning rules remain effective | **PASS** (existing editor suite; strict suite) |
| 14 | Configurations without `windowHandling` behave as before | **PASS** (existing suite; projection defaults to `single`) |
| 15 | UI automation/accessibility describes non-editable state | **PASS** (policy text, item label, canvas automation text, XAML automation properties) |
| — | Interactive visual WPF desktop acceptance | **NOT TESTED** (no interactive desktop session was used) |

## 6. Compatibility

- Schema v3 is unchanged. Protocol version `devws-editor/1` is unchanged; all new projection
  fields are additive.
- Older configurations without `windowHandling` project and edit exactly as before.
- `windowHandling` is preserved on ordinary round trips; the backend rejects attempts to
  change it as an out-of-scope field.
- An older editor that sends group geometry changes receives `external-session-geometry`; the
  canonical bytes and all compatibility geometry remain unchanged.
- The editor remains Normal/Medium integrity and keeps the existing geometry-only allowlist
  for managed items.

## 7. Explicitly not qualified

- Interactive visual appearance, dragging and accessibility tree inspection in a live WPF
  desktop session.
- Real Firefox window qualification.
- WPF editor packaging/installer integration and packaged-product upgrade behaviour.
- Capture Current Desktop.
- Physical three-monitor installed-product acceptance.
- Production deployment of any kind.
