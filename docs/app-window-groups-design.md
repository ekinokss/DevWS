# DevWS App Window Groups and Current-Desktop Capture â€” R1 Design Gate

**Status:** R1 CONTRACT (unchanged). The R2-A/B configuration contract and classifier, the
R2-C1 status/geometry-capture integration, the R2-C2 launch/focus integration and the R2-C3
visual-editor integration are implemented on this branch. Current-desktop capture and the
hybrid `managedWindows` policy are implemented on this branch as the R5 work described below;
the R2 external-session contract remains unchanged.
**No deployment is authorized by this branch.**
**Branch:** `design/app-window-groups-r1` (from main `7bed8d3f0f1e44c57f0f26406d18a7c2ada093c0`)
**User goal:** Make two Firefox windows and multiple OpenCode terminals on a three-monitor desktop easy to capture as a default workspace; retain the user's existing `Alt+Shift+T` owner-managed shortcut.

## 1. Confirmed baseline (2026-11-28)

- The **installed v0.4.0** uses schema version 3. Its `secondary` set is the default; `main` also exists. The owner has made custom changes to the existing AutoHotkey startup path.
- `src/lib/devws-app-window.ps1`: `Resolve-DevWSAppWindowSelection` deliberately requires exactly one eligible HWND for both `dedicated` and `shared` app definitions; two Firefox windows match `firefox.exe`, share a PID, are unowned, and produce `ambiguous`.
- `src/ws.ps1`: `Get-DevWSLiveLayoutCapture` resolves one HWND per enabled app and fails all-or-nothing if any is unresolved. `Save-DevWSWorkspace` and `Save-DevWSLayout` consume this capture. Reinterpreting `ambiguous` as arbitrary first match would move or save the wrong window.
- Live Windows Terminal instances show `inaccessible` terminal identities, not proven DevWS ownership. An unmanaged terminal's OpenCode process or present working directory is not automatically a DevWS terminal identity.
- Three monitors are visible to `ws monitors`, but installed physical three-monitor layout capture/restore has **not** undergone a complete acceptance campaign.
- The owner's `TerminalShortcut.ahk` scheduled task is the authoritative active `Alt+Shift+T` and `Alt+T` handler; the v0.4.0 managed Startup script is deliberately disabled. `ws bind` / `ws sync-hotkeys` **currently starts that disabled script** and may duplicate the default shortcut.
- `ws doctor` was 26/26 before this design pass.

## 2. Keep two distinct capabilities

### R2: Generic external-session app group (first implementation)

An app may explicitly delegate its **window arrangement and session** to the application itself. Firefox is the first user example, not a hardcoded special case. This does not assign stable per-window identities or store two independent rectangles.

Proposed optional app property: `windowHandling: "single" | "externalSession"`.

- Absent property is equivalent to `single`: all currently accepted behavior, validation, ownership and ambiguity refusals stay unchanged.
- `externalSession` is valid only with `instanceMode: "shared"`. Keep the existing match and launch objects, enabled flag and mandatory legacy fallback `layout` fields (to avoid schema-shape migration). Existing shared cross-set consistency applies **also** to `windowHandling`.
- A group is **not** a `dedicated` single-window ownership identity. It never tags/claims individual HWNDs, never moves/resizes/minimizes/closes any member, and never chooses one member as the group's primary HWND.
- Group status is observational: `present` with exact matching visible-window count when at least one eligible, otherwise `missing`; if ownership is corrupt/inaccessible, report an error/unknown, not a false `missing`.
- `ws launch` when a group is present: no app launch, no group move/focus. When definitely absent: launch the configured executable **at most once** and perform a bounded presence check that accepts one **or several** new eligible windows. If outcome remains unknown/absent, fail safely and do not auto-repeat. Do not kill or reset an externally managed session.
- `ws focus`: explicitly no-op for the group, with an intelligible diagnostic; arbitrary first-window activation is prohibited. Other managed items still focus normally.
- `ws save-layout` and `ws save`: group app is explicitly **excluded from required geometry capture and all layout writes**, whether windows are visible or absent. This is a declared policy exception, not a silent weakening for legacy apps. All other enabled managed items remain all-or-nothing. Existing stored fallback/profile geometry for the group stays byte-identical in semantics; do not create misleading group profile entries.
- When the selected set contains *only* external-session groups, geometry save must report `no managed geometry targets` and make no canonical write or empty topology profile. When mixed with terminals or single-window apps, ordinary capture/write gates remain unchanged for them.
- `ws show-layout` and the visual editor annotate `external session â€” positions controlled by application`, not a fabricated resolved rectangle. Editor must not expose draggable geometry for such a group.
- No URL/tab/history capture or guarantee of Firefox session recovery. Firefox's own startup setting controls that behavior.
- Avoid new schema migration unless independently justified: optional property may be additive within schema v3 only after strict validator, editor DTO, package manifests and downgrade behavior are audited.

### R5: Managed application windows (hybrid policy, implemented)

`windowHandling: "managedWindows"` is an additive shared-app policy for applications whose
windows are independently useful but not independently launched by DevWS. It is deliberately
separate from both the single-window ownership model and the external-session no-op model.

- `managedWindows` is an array of child definitions. Each child has a stable `id`, user-facing
  `name`, `layout`, optional `layoutMode`/`layoutRelative`, optional `enabled`, and an optional
  `titleMatch` (`kind: contains|regex`) persistent marker.
- A shared app's `newWindowArgs` supplies the application-supported new-window invocation used
  only for a genuinely missing child. Firefox capture defaults this to
  `["-new-window", "about:blank"]`; other applications configure their own arguments.
- `managedWindowAssignment` (`strict` or `flexible`; absent means strict for compatibility, new
  captures/creations default to flexible) selects live-window assignment. `flexible` preserves
  positive live identities, then explicit markers, then deterministically pairs remaining
  unmarked windows to saved slots by minimum geometric distance (ties resolved consistently by
  configured slot order and stable window key); excess windows remain untouched. `strict` keeps
  the legacy fail-closed contract below. Under strict, a definition without a marker may claim
  the sole unclaimed live window only when it is the only such definition. Duplicate markers,
  multiple unclaimed windows, ownership tags or unreadable ownership fail closed in both policies;
  enumeration order and changing page titles are never identity inputs.
- Existing windows are reused. Missing windows are created at most once per child after a
  bounded session-restore settle period; unrelated windows are never closed, focused or moved.
- Geometry and profiles are flattened to stable `app/window` child identities so the existing
  profile/relative resolver, capture, save and editor code work per child. The app item remains
  a policy container and receives no effective rectangle.
- Capture defaults multi-window applications to this policy, keeps another policy when a
  compatible existing definition already uses it, and refuses to overwrite an incompatible
  existing definition. The editor exposes child selection, naming, markers, inclusion and
  independent geometry.
- Existing production Firefox definitions are unchanged unless the owner explicitly selects
  `managedWindows` in the editor or creates such a definition through the CLI/capture.

### R3: Current-desktop capture (separate future feature)

The desired UI is `Capture Current Desktop`, with **read-only discovery first**. Show visible top-level windows with stable facts (HWND at observation time, PID/path, geometry, window title for display only, monitor). Let the user explicitly choose a target set, group apps, and exclude windows. Do not use changing titles as durable identity. Preflight ownership and duplicate matches.

The assistant must not imply that discovering an arbitrary existing Windows Terminal means its live tabs/working directories can be adopted. When a terminal is not verifiably DevWS-managed, UI must label it `unmanaged / cannot adopt as-is` and offer an explicit create-managed-replacement plan, without closing or rearranging the existing terminal automatically.

Live working-directory discovery is opportunistic and source-labelled. Managed terminals use their tracked per-tab publications first; readable shell/OpenCode process directories are an additional per-tab live source where the mapping is unambiguous. A verified live directory is shown as live and highlighted when it differs from the saved definition. When live discovery is unavailable (for example, an elevated shell whose process memory is not readable), the configured directory remains an explicit saved fallback. Ambiguous candidates remain suggestions and are never auto-applied. Window titles are display-only and never produce a filesystem path.

Do **not** implement Current Desktop Capture as a side effect of the R2 group feature. R3 requires its own schema/identity, privilege, UI, and atomic-save design gate.

### R4: Default shortcut integration (separate gate)

Set the desired set as default through `ws set-default <set>`; preserve the owner's existing `Alt+Shift+T`. Do not invoke `ws bind` as a quick fix on this host: `Sync-DevWSBindings` currently starts the disabled managed AutoHotkey Startup copy. The user-customized scheduled-task script and `Alt+T` must remain unchanged. Any change to this interaction needs independent cold-logon and repair tests.

## 3. Non-negotiable safety/compatibility constraints

1. Preserve legacy `single` matching and refusal semantics byte-for-byte at the observable contract level.
2. No silent `dedicated`â†’`shared` transition. Invalid `externalSession + dedicated` config is rejected before mutation.
3. No name/title or PID-only assignment of separate Firefox windows to different saved rectangles.
4. No behavior that closes or changes current Firefox tabs/windows, OpenCode sessions or other development applications during qualification on the physical production host.
5. Unknown metadata, ownership corruption, window disappearance, conflicting owner, or unstable topology must fail closed for affected operations. An external group must not hide an unrelated ownership error.
6. All non-group geometry capture remains all-or-nothing. Existing atomic config write, profile matching, relative anchor validation and concurrent revision protections continue.
7. Do not add a resident monitor watcher, implicit tiling, or unrequested window reflow.
8. Do not change installer startup entry, owner tasks, hotkey processes, privileged worker authentication, PATH or current configuration as part of R1/R2.
9. Any new UI data contract stays Normal/Medium integrity; privileged operations remain behind existing trusted workers.
10. Check both offline tests and installed-product guest scenarios. Label untested physical three-monitor cases **NOT TESTED**, not PASS.

## 4. Work breakdown / acceptance gates

**R1 â€” Design and test vectors (this branch):** Produce this contract and machine-readable test matrix; check fixture completeness and reproduce the current two-unowned-window ambiguity. No runtime feature claim.

**R2-A â€” Configuration contract:** Optional validated `windowHandling`, explicit shared-only constraint, cross-set consistency, config round trip, CLI and diagnostics. Legacy fixtures unchanged; malformed property rejected. No live launch yet.

**R2-B â€” Pure group classification:** A separate pure selection primitive returning a collection/count and status, not a forged HWND. Test same-PID windows, separate PIDs with same exe, invisible windows, owned/conflicting windows, corrupted ownership, ambiguity and disappearance. Existing single selection remains independent and unchanged.

**R2-C â€” Lifecycle/capture integration:** Implement no-op focus/move and no-geometry save for external-session groups; bounded launch-only-when-absent. Add status/CLI/editor annotations, no invalid profile writes, and tests for concurrent geometry/save/launch guards. A group-only save is explicit no-op. Never launch the app twice.

**R2-D â€” Isolated qualification:** Strict tests; disposable Windows guest with two restored Firefox windows, including same PID; group visible/absent; old single mode still refuses ambiguity; app launch once; geometry of both Firefox windows unchanged; one managed terminal capture; missing/corrupt/hidden candidate cases; normal/editor/UAC boundary; portable setup repair/reinstall and config preservation where touched. Physical host only after explicit authorization.

**R3-A â€” Capture UI read-only preview:** enumerate and select windows; build a non-mutating proposal with exact per-window eligibility, path/geometry and current monitors. Show unadoptable Windows Terminal sessions plainly.

**R3-B â€” Guided workspace creation:** only after a preview/confirm gate, atomically create a set or target set geometry, avoid mismatched ownership, preserve other sets, and support explicit opt-in managed terminal recreation. No automatic closure of arbitrary existing windows.

**R4 â€” Owner shortcut:** allow set-default without creating duplicate AHK process; gate the separately known `ws bind` auto-reload hazard before considering additional binding.

## 5. Contract vectors and how to interpret them

`qualification/app-window-groups/contract-v1.json` is a **design-time acceptance matrix**, not executable product test evidence. The accompanying validator only checks that required dimensions and unique IDs are present. A passing validator does **not** mean multi-window support exists.

Each R2 implementation round must turn relevant vectors into runnable hermetic tests against the real implementation, plus report legacy-regression coverage. No test is allowed to replace production behavior with a mock that hides ownership, ambiguity, stale window or conflict behavior.

## 6. Explicit stop / review decisions before implementation

- Confirm whether enabling the external-session group automatically launches Firefox when definitely missing (proposal: yes, once), or whether an observe-only mode is also required.
- Decide whether status should expose `present` plus `windowCount` or a new `group-present` enum (proposal: preserve state vocabulary, add count and policy).
- Confirm v3 optional property compatibility with older DevWS binaries and the packaged WPF editor DTO. Old installs must not silently erase the field.
- Determine how to handle user-desired two Firefox *positions*: this R2 proposal explicitly **does not** restore those positions. A future managed-multiwindow identity design is separate, more complex work.

R1 branch changes must not be merged, packaged, deployed or marked feature-PASS solely on a design signoff.
