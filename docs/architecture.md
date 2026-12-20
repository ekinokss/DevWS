# DevWS Architecture

This document describes how DevWS is put together: the components, how windows and
applications are identified, where the integrity boundaries are, and which failures are
refused rather than guessed. It describes the **current** implementation; it is not a
development log.

Companion documents: [configuration.md](configuration.md) for the configuration schema and
validation rules, [cli.md](cli.md) for command semantics,
[workspace-sets-design.md](workspace-sets-design.md) for the workspace-set model.

---

## 1. Scope and design principles

DevWS is a Windows-only orchestrator for a configured desktop workspace. Its design
principles are:

- **Explicit operations.** Nothing happens in the background. There is no watcher, no
  polling loop over your desktop, and no automatic window rearrangement. Every side
  effect is the result of a command.
- **Configuration over convention.** Terminals, tabs, applications, geometry and hotkeys
  all come from configuration. The runtime does not assume a fixed number of terminals,
  a fixed set of applications, or any particular command.
- **Identity over titles.** A window is identified by a durable identity, never by the
  title text a running program happens to display.
- **Refuse rather than guess.** Ambiguity, unsafe topologies and untrusted executables
  produce an actionable refusal before any side effect.
- **Least standing privilege.** The command-line surface runs at the user's normal
  integrity. The small amount of work that genuinely needs elevation is pre-authorised
  once, at install time, instead of prompting per command.

## 2. Component model

```text
        you
         │  ws <command>
         ▼
 ┌───────────────────┐        ┌────────────────────────────┐
 │  CLI  (Medium)    │        │  Windows Terminal windows  │
 │  ws.ps1           │───────▶│  (managed, elevated)       │
 └───────────────────┘        └────────────────────────────┘
         │                                ▲
         │  named pipe                    │
         ▼                                │
 ┌───────────────────┐        ┌──────────┴─────────────────┐
 │  Coordinator      │        │  Elevated broker  (High)   │
 │  (Medium, warm)   │───────▶│  terminal planning/kickoff │
 └───────────────────┘        └────────────────────────────┘
                                          ▲
                                          │ authenticated one-shot pipes
                                          │
                              ┌───────────┴───────────────┐
                              │  4 short-lived workers    │
                              │  (High, task-launched)    │
                              └───────────────────────────┘
```

| Component | Integrity | Lifetime | Role |
| --- | --- | --- | --- |
| **CLI** (`ws.ps1`) | Medium (user) | one process per command | Parses the command, loads and validates configuration, performs config-only work, and drives lifecycle operations. |
| **Coordinator** | Medium (user) | persistent, per user session | Optional warm host for the hotkey launch path. It removes process-start latency, runs the same canonical launch transaction as the CLI, sends admission plus terminal outcome frames, caches bounded `requestId` results for idempotent retries, and exits on stale deployed code. |
| **Elevated broker** | High (administrator) | persistent, started at logon | Owns the terminal half of a launch behind a prepare/go barrier, and executes terminal focus and capture. |
| **Short-lived workers** | High (administrator) | one process per operation | Launch helper, capture, focus and reset. Each serves exactly one authenticated request and exits. |
| **AutoHotkey host** | Medium (user) | persistent | Global hotkeys, plus the two window operations that are not implemented natively (see §13). |
| **Native assembly** | loaded by the calling component | per process | In-process Win32 and Windows API interop (see §12). |

The CLI and the coordinator share one implementation of the launch transaction, so the
cold path and the warm path cannot drift apart. The generated hotkey client registers its
launch hotkeys with `RegisterHotKey`, waits for the coordinator's terminal outcome rather
than treating admission as success, and records bounded diagnostics in
`%LOCALAPPDATA%\DevWS\state\hotkey-diagnostics.log`. Installer upgrades stop the verified
same-user coordinator before replacing runtime files so a stale host cannot keep serving
outdated protocol or policy.

## 3. Integrity boundary

DevWS uses the ordinary Windows integrity model rather than a custom privilege scheme.

**Medium integrity — user-writable:**

- the CLI and all normal libraries;
- the coordinator;
- the canonical configuration file;
- the user-owned installed runtime under `%LOCALAPPDATA%\DevWS`, including `bin` and the
  disposable state root;
- the generated hotkey include and the AutoHotkey host.

**High integrity — administrator-protected:**

- the privileged runtime under `%ProgramFiles%\DevWS\privileged`: the five worker scripts,
  the high-reachability library set, the two high-integrity AutoHotkey helpers and a copy
  of the native assembly;
- the privileged state root under `%ProgramData%\DevWS\privileged-state\<SID>`: the
  elevated runtime cache, capture publications and the terminal working-directory
  authority.

The rule that keeps these separate is simple and enforced at runtime: **a high-integrity
DevWS process loads code only from the administrator-protected privileged root.** Workers
resolve their libraries from the directory next to them and fail closed if the privileged
runtime is incomplete or misplaced. There is no fallback to a user-writable copy, and the
path overrides used for development are ignored by installed layouts.

The privileged state root is created and validated with an explicit security policy:
owned by the administrators group, full control for the system and administrators, read
and execute for the target user, a protected DACL with no inherited entries, and no
reparse points anywhere in the chain. Components that already exist are validated as
untrusted input — DevWS never silently repairs, re-owns or re-permissions them.

## 4. Terminal identity

A terminal's configuration `windowId` is its **durable identity**. It is not the visible
window title: long-running programs change titles freely, so titles are never used as
permanent identity.

A terminal's presence is decided in this order:

1. **Validated runtime state** — the last known window handle recorded for this terminal
   in this set.
2. **Non-creating UI Automation discovery** — searching existing Windows Terminal windows
   for a tab whose configured name matches the terminal's `windowId`.

A stored window handle is trusted only after revalidation: the window must still exist,
must belong to Windows Terminal, and must be associated with the configured `windowId`
through UI Automation. A foreign application that happens to expose a same-named tab is
never accepted.

Presence is `inaccessible` when a live state-associated or candidate Windows Terminal
window exists but its tab identity cannot be read reliably. UI Automation access failures,
partial tab-name reads, and bounded empty-tab reads retain uncertainty instead of becoming
`missing`; launch planning refuses creation for that terminal. Absence is established only
when the relevant observation completed and no matching identity exists. A cached handle
alone is never treated as `present`.

Runtime state is keyed by the scoped identity `<set-id>/<terminal-id>`, so the same item
id in two sets can never share a cached handle. Runtime state is disposable: losing it
costs a discovery pass, never correctness.

Configured tabs have a visible-title policy (`auto`, `custom`, `terminal` or `workspace`).
Runtime state binds each managed window to the UI Automation `TabView` runtime id and each
configured tab to its tab runtime id in configured order. Those ids belong to the live XAML
object graph: a reused HWND inside the same Windows Terminal process gets a new window
runtime id, while a title change or tab reorder does not. PID + process start time remains
useful corroboration but is never sufficient destructive-reset evidence. The historical
canonical title family (the window id for tab 0 and a suffixed form for later tabs) remains
a validated compatibility fallback for older state; its single generator/parser pair and
configuration-wide collision invariant are retained.

New windows are adopted only after a GUID-titled locator tab proves which `wt -w` window
received the launch, the window is new relative to the pre-launch population, and its
TabView lifetime id is stable across locator removal. An HWND-set difference alone is never
treated as launch identity. Where a live window has no verified lifetime id and no managed
title family, runtime state is preserved and destructive reset refuses instead of guessing
from position or PID reuse.

## 5. Application identity and ownership

Applications are matched by an explicit rule from configuration:

- `exe` — executable name;
- `processPathContains` — process-path substring.

Matching only decides which windows are *eligible*. Resolution is exact and
ownership-aware:

- a **dedicated** application uses its unique owned window, or adopts exactly one matching
  unowned window;
- a **shared** application uses the single eligible window not owned by any dedicated
  item;
- multiple plausible candidates are an **ambiguity**, and DevWS refuses instead of picking
  one.

Ownership is bound to the lifetime of the window itself, through a window property
carrying the scoped identity. There is no durable ownership database and no generated
instance id; lookup is bounded to the configured identities rather than scanning arbitrary
windows.

Applications are rediscovered from their match rules on every operation. There is no
persistent application-to-window map to go stale.

### External-session window groups

An app may declare `windowHandling: "externalSession"` (only with `instanceMode: "shared"`).
Such an app delegates window arrangement and session management to itself, so DevWS cannot
use a single-window ownership identity for it. `Resolve-DevWSAppWindowGroup` classifies its
eligible visible windows as a group:

- it returns the exact HWND collection and count, in probe order, and never designates a
  primary window;
- hidden windows are not candidates, and identical duplicate HWND records are collapsed;
- one HWND reported with conflicting facts is an error, never a double count;
- a visible candidate carrying any DevWS ownership property is a conflict (external groups
  never own windows), and unreadable ownership is an error;
- a conflict or ownership error is never downgraded to `missing`;
- an optional live re-check may exclude a window that disappeared, reporting the handle in
  `DisappearedHwnds`, so a stale handle is never counted.

The classifier is pure: it never tags ownership, moves, resizes, hides or closes a window, and
never launches anything. Single-window dedicated/shared resolution is a separate function and
is unchanged.

Read-only status uses the group classifier for these apps: a group is `present` with its exact
visible-window count, `missing` when genuinely absent, `conflict` when a member carries a DevWS
ownership property, and `error` when ownership or the snapshot cannot be trusted. Status never
fabricates a primary HWND, tags ownership or selects the first window.

Geometry capture treats an external-session group as a declared policy exception:
`ws save` / `ws save-layout` exclude it from required geometry, writes and topology-profile
entries, whether the group is visible or absent. No group window needs to be observed for a
save, so an absent or multi-window browser cannot block terminal geometry. Stored fallback and
profile rectangles for the group are preserved without reinterpretation. All other enabled
items retain the existing all-or-nothing capture, ownership, ambiguity and topology-stability
rules. A group-only set reports an explicit `no managed geometry targets` no-op and performs
no canonical write or profile creation.

`ws show-layout` annotates the group as `external session — positions controlled by the
application` and displays no effective rectangle for it; it never presents the stored fallback
as a live Firefox position.

Launch integrates the group classifier into the canonical app lifecycle. A present group is
never launched again, moved, resized, minimized or closed. A group pending at prepare is
reclassified from one fresh probe immediately before the launch decision: a group that
appeared is left untouched, one that disappeared may be launched once, and conflict/ownership
errors refuse that app without launching. Finalization accepts one or more eligible visible
windows; it never requires a new PID or a distinct primary window. A timeout returns a bounded
failure and schedules no retry. Focus treats a group as an explicit no-op with a diagnostic and
never activates one member arbitrarily.

Placement protection is enforced at every layer: the frozen lifecycle plan records groups with
`ApplyGeometry=false`, plan validation refuses a group record that would apply geometry,
terminal placement transport ignores groups, and the app kick/finalize paths guard on
`windowHandling` before any move. Ordinary managed apps retain their geometry, relative-layout,
topology and ownership protections. Empty/single-policy semantics are unchanged: two unowned
matching windows still cause ambiguity for a legacy single-window app.

The visual editor projects a group with `windowHandling: "externalSession"`,
`geometryControlledByApp: true`, `editableGeometry: false`, no operational rectangle and a
`compatibilityGeometry` object retaining the stored fallback, relative and profile data. It
remains visible and selectable in the item list, but is excluded from canvas drawing,
hit-testing, handles, numeric fields, relative/absolute conversion and profile-entry editing.
The editor backend independently refuses any draft geometry mutation addressing a canonical
group item (`external-session-geometry`), so a crafted or outdated client cannot overwrite
that compatibility geometry.

### Managed application windows

`windowHandling: "managedWindows"` is a third shared-app policy. The app item remains a policy
container; its `managedWindows` children are flattened to stable `appId/windowId` pseudo-items
for the existing effective-layout, relative and profile resolver. The container has no effective
rectangle and is never moved.

`Resolve-DevWSManagedWindowSelection` is a pure assignment selected by the app property
`managedWindowAssignment` (`strict` or `flexible`; absent means `strict` for compatibility, and
newly captured/created groups default to `flexible`):

- Under `strict`, the legacy fail-closed contract is preserved: an explicit `titleMatch`
  (`contains` or `regex`) claims exactly one eligible, unowned window; a definition without a
  marker may claim the sole unclaimed window only when it is the only unmarked definition;
  duplicate markers, multiple unclaimed windows, collisions, any ownership tag or unreadable
  ownership make the selection ambiguous/conflicting and resolve nothing.
- Under `flexible`, positively identified live windows keep their slots, explicit title markers
  claim their matching windows next, and remaining eligible unowned windows are paired with
  unmarked saved slots by deterministic global minimum geometric distance (Hungarian assignment).
  Missing slots remain missing so launch can create them; excess windows remain unclaimed and
  untouched. Enumeration order and changing page titles are never identity inputs, and equal-cost
  ties resolve deterministically by configured slot order and stable window key.
- In both policies, enumeration order and changing page titles are never identity inputs, and
  ownership conflicts or unreadable ownership still refuse the whole selection.

A resolved child receives a scoped Win32 property (`DevWS.AppWindow.<hash>` of set/item/window)
for the lifetime of that live window. Capture and launch attach it, and later observations use it
before any marker or assignment rule, so page-title changes and application-driven window
reordering cannot move an already-identified window to another definition. The property is
evidence only: it never owns the window and disappears with it.

Title markers remain the preferred cross-restart identity and are compatible with existing
window-title extensions (for example Window Titler). Under `strict`, geometry bootstrap is only
used by launch finalization and requires a clear one-to-one match where every pair is close and
the best assignment is clearly better than the next; overlapping or indistinct windows stay
unresolved and launch refuses instead of guessing. Under `flexible`, geometry is the normal
practical fallback for unmarked slots and always produces a deterministic full or partial
allocation. The editor warns only for strict unmarked multi-window groups and exposes the policy
in app settings, Add Application, capture and projected item details.

Launch reuses resolved children and moves each to its own placement. A missing child is created
at most once through `newWindowArgs`, after a bounded settle period when the application was
just launched, so Firefox session restore is not duplicated. Under `flexible`, excess matching
windows beyond the configured slots stay open and are never moved, claimed or closed; missing
slots are still created. Creation, reuse, focus and status never close or rearrange unrelated
windows. Capture and `ws save` store each enabled child independently in `managedWindows[n].layout` or the profile key `appId/windowId`; a missing or
ambiguous child refuses the all-or-nothing save. The editor projects the container plus each
child item, allowing child selection, naming, markers, inclusion and independent geometry while
the backend still refuses geometry writes to the container.

Freshness is operation-specific. `ws status` takes one fresh tolerant window enumeration per
invocation because presence and count are its output; a failed or corrupt observation is
reported as `error`/`conflict`, never as a false success. `ws focus` takes one shared probe for
the whole app pass. `ws launch` classifies from its prepare snapshot, refreshes pending apps
once, rechecks every group from one fresh probe immediately before the launch decision, and
polls groups with one shared probe per finalization tick. `ws save` and `ws save-layout` need
no group snapshot at all: the group is excluded by policy before app enumeration. `ws
show-layout` is configuration-only and reads no live windows. No stale status or layout model
is reused for a launch or focus decision.

## 6. Lifecycle semantics

The lifecycle commands are deliberately asymmetric:

| Command | Creates missing items | Moves existing windows | Destructive |
| --- | --- | --- | --- |
| `ws launch` | yes | yes (applies the effective layout) | no |
| `ws focus` | **no** | **no** | no |
| `ws save` / `ws save-layout` | no | no | no |
| `ws reset*` | recreates | yes | **yes** |

`launch` preserves existing terminal sessions: only genuinely missing items are created.
`focus` brings existing items forward and never launches, moves or resizes anything.
Reset commands close and recreate the targeted terminals from current configuration.

External-session applications are excluded from geometry capture: `ws save` and `ws
save-layout` save their managed terminals and single-window apps but never write a rectangle
for the group, never add a group profile entry and never reinterpret its stored fallback.
This is a declared policy exception; every other enabled item remains all-or-nothing.

Configuration-only commands (`enable`, `disable`, `remove`, the `set-*` family, `rename`,
the `clone-*` family, `add-*`, `set-geometry`, `reset-layout`, `edit`) never launch, close,
focus, move or resize a window and never restart a running application.

Live side effects of a launch are serialised by a bounded, launch-only named mutex, so two
simultaneous launches cannot interleave their terminal work. It is not a queue and not a
lock file, and it does not provide ordering guarantees.

## 7. Configuration and state separation

Canonical configuration and runtime state are different things in different places:

- **Canonical configuration** — `%USERPROFILE%\.config\devws\workspace.json`. This is the
  only file that describes intent. It contains no window handles and no live observations.
- **User runtime state** — under `%LOCALAPPDATA%\DevWS\state`. Disposable. The terminal
  handle cache, generated hotkeys, installer metadata and backups live here.
- **Privileged state** — under `%ProgramData%\DevWS\privileged-state\<SID>`. The elevated
  runtime cache, capture publications and the working-directory authority.

Configuration is saved atomically: the serialised result is validated and then replaced in
one step. A failed capture, a failed validation or an interrupted operation leaves the
previous configuration intact. Configuration mutations never silently reset live
terminals, and no command migrates the schema except the installer.

## 8. Privileged transport

Two named-pipe planes connect the user-integrity side to the high-integrity side. Both
pipes are created with an explicit security descriptor granting access only to the current
user and the system account, with a mandatory label that prevents low-integrity write-up.

**Broker pipe** — a fixed name. The broker holds at most one pending transactional plan,
has no active-workspace state, never polls, and exits cleanly when the deployed code
changes underneath it so that a stale host cannot serve outdated behaviour.

**Worker pipes** — one pipe per operation, named with the operation and the current user's
identifier. The name is an identifier, never a secret.

Worker requests are authenticated in the direction that matters most. Before it transmits
a single byte, the **caller authenticates the worker** from the connected pipe handle
itself: the kernel-reported server process, a retained minimal-rights handle to that
process, exact high integrity, the current user's identity, the caller's session, the
canonical trusted PowerShell image, and the exact fixed task action with the protected
worker script — all revalidated immediately before the first request byte. Because the
handle pins the process object, a recycled process id cannot satisfy the check.

A worker accepts exactly one request, validates it strictly against a versioned schema with
a hard encoded-size ceiling, acknowledges acceptance **before** its first side effect, then
returns a correlated final frame and exits.

Caller-visible outcomes distinguish what actually happened: not transmitted, rejected,
accepted-then-uncertain, and completed. Only failures that occurred before transmission may
be retried. After uncertainty DevWS never repeats work automatically, because a duplicate
terminal or application launch is worse than a reported uncertainty.

**Boundary note.** The broker pipe admits any same-user medium-integrity process, and the
broker does not authenticate its clients beyond that operating-system admission. This is a
deliberate, documented boundary: it means a same-user process could interfere with the
user's own launch path. It is not a privilege boundary crossing — the interfering process
remains at the user's own integrity — and it is recorded in
[future-work.md](future-work.md).

## 9. Layout capture and all-or-nothing persistence

Capture is the operation that reads the real on-screen rectangles of the managed windows.

Capture workers publish one line per item:

```text
<id>|MISSING
<id>|INVALID|<x>|<y>|<w>|<h>
<id>|<x>|<y>|<w>|<h>
```

Persistence is **all-or-nothing**. `ws save-layout` and the geometry half of `ws save`
update the canonical configuration only after **every** enabled item has been captured
successfully. If any enabled item cannot be captured, or if the monitor topology changes
between the start and the end of the capture, nothing is written and the previous
configuration survives untouched.

Elevated capture writes its results into the administrator-protected state root rather than
into a user-writable location. Each capture is an exclusive, per-operation publication with
a high-integrity identity stamped by the writer; the user-integrity reader consumes only
its own completed operation, verifies the identity under a held handle, and never deletes
or repairs privileged artefacts.

Terminal identity is observed by the High broker for both the capture preview and the save
decision. The reviewed HWND/PID must agree with the durable runtime state and the live UI
Automation identity; a duplicate or mismatched terminal is reported as ambiguous and the save
refuses without writing. The Medium editor never needs to traverse an elevated Windows Terminal
UI Automation tree itself.

`ws save` additionally persists the reliable tracked working directory and active tab of
each managed terminal, each resolved independently per configured tab. Unavailable
information is never invented: a tab whose working directory cannot be established keeps
its existing effective path. The whole save is one atomic canonical write preceded by a
final revalidation.

Relative layouts add an explicit per-item intent layer without changing that persistence
model. `ws save-layout` / `ws save` in fallback scope re-anchor relative items and dual-write
`layoutRelative` and the universal `item.layout`; profile-targeted saves write only profile
entries. `ws set-geometry --relative` authors the fallback relative layer from validated
syntax without reading topology or live windows. `--mode absolute` and `ws reset-layout` are
the only intentional clearers. Clone operations deep-copy the mode and relative object, and
the installer's historical-v3 instance-mode enrichment preserves both fields. Relative
placement still resolves to absolute rectangles before any privileged worker or lifecycle
side effect.

## 10. Trusted executable and package resolution

A high-integrity process must not launch an executable chosen by a user-writable value or
by a search path.

- **PowerShell** — resolved to an absolute `pwsh.exe` under the program-files roots or the
  system directory, with a minimum major version, optionally executed once to verify that
  it actually runs. Scheduled-task actions use that absolute path. There is no `PATH`
  lookup.
- **System tools** — resolved from the system directory, never from `PATH`.
- **Windows Terminal** — resolved through the operating system's package APIs by the
  official Microsoft package identity and publisher, then correlated with the protected
  package location and a non-reparse executable candidate immediately before every launch.
  A foreign or repackaged build is refused.

Resolution fails closed: if a trusted candidate cannot be established, the operation stops
before starting any process.

## 11. Fail-closed behaviour

The following are refused rather than approximated:

- an invalid or unrecognised configuration — never overwritten, never silently migrated by
  a normal command;
- a privileged runtime that is incomplete or in the wrong place;
- a protected state component with the wrong owner, a drifted access control list, an
  unexpected reparse point, or an unexpected object type;
- a profile-aware launch or reset on an unsafe or ambiguous monitor topology;
- an ambiguous application match;
- a trusted-executable or trusted-package candidate that cannot be validated;
- a working directory that does not exist, checked before the first creative or
  destructive step of a launch or reset.

In each case the operation stops before its first side effect and reports what is wrong and
what to do about it.

## 12. Native interop

A single generated .NET assembly carries the project's Win32 and Windows API interop. It is
compiled from the tracked C# sources in `src/native` at install time and loaded by the
calling component; repository execution compiles the same sources in-process.

The assembly provides: window existence and geometry, process-name lookup, restore and move,
exact-title lookup, application-window candidate enumeration, window ownership properties,
fast managed-terminal window enumeration, monitor topology observation, the secure
named-pipe primitives, privilege and package identity queries, and the pipe peer-identity
queries used by worker authentication.

Two design rules apply:

- **The assembly never contains policy.** It returns facts; matching, ownership and all
  lifecycle decisions stay in the PowerShell layer.
- **Loaded bytes are validated structurally.** The installer checks the compiled assembly
  for the complete required type and method surface before promoting it, and a failed
  generation leaves the previous installed runtime intact.

## 13. AutoHotkey's role

AutoHotkey v2 is a required runtime dependency, and its role is deliberately small:

- **Global hotkeys** — the persistent hotkey host, including generated per-set launch
  shortcuts. This is the main reason the dependency remains.
- **Exact-window focus** — activating an already-identified window.
- **Exact-window close** — the close/reset path, which must preserve Windows Terminal's
  multi-tab close-confirmation behaviour.

Everything else that used to involve an external helper — window existence, process name,
rectangle capture, restore, move and exact-title lookup — is now in-process in the native
assembly. The helper scripts are strictly descendant-free, and their output is captured in
memory rather than through temporary files.

Because High-integrity workers invoke it, the installed interpreter is selected by a
trusted machine-wide resolver: the all-users installer record under
`HKLM\Software\AutoHotkey` (or the Program Files default when no record exists), validated
as an existing `AutoHotkey64.exe` beneath an administrator-protected Program Files root with
major version 2. Current-user installations, `PATH`, aliases and user-writable locations are
never used. Repository development and hosted CI may point `DEVWS_AHK_PATH` at a disposable
portable copy; installed layouts ignore that override.

Replacing AutoHotkey entirely is a recognised future option, not a committed plan; see
[future-work.md](future-work.md).

## 14. Scheduled tasks and privilege grants

Exactly five DevWS-managed scheduled tasks are created at install time:

| Task | Purpose |
| --- | --- |
| `DevWorkspace-ElevatedHelper` | Launch helper (the pre-barrier fallback path). |
| `DevWorkspace-ElevatedCapture` | Reads window geometry and tab state. |
| `DevWorkspace-ElevatedFocus` | Brings managed windows forward. |
| `DevWorkspace-ElevatedReset` | Closes and recreates managed terminals. |
| `DevWorkspace-ElevatedBroker` | Persistent broker; owns the terminal half of a launch. |

Each runs as the installing user, interactively, at the highest available run level, with a
single-instance policy, and with an action built from the stable administrator-protected
launcher and a protected worker script. The launcher resolves the current trusted PowerShell
7+ installation at execution time and keeps the worker in a kill-on-close job object. No task
contains a versioned PowerShell package path and there is no `PATH` lookup. The broker
additionally starts at logon, has no execution time limit, is battery-safe and restarts on
failure.

DevWS never reads, modifies or removes scheduled tasks it does not own, and it has no
dependency on any external scheduled task.

## 15. Security boundaries at a glance

| Boundary | Rule |
| --- | --- |
| User-writable configuration | **Input, not code.** DevWS executes what the configuration names, under the defined trust model described in [SECURITY.md](../SECURITY.md). Configuration is deliberately user-controlled. |
| User runtime | Disposable, user-writable, never authoritative for privileged decisions. |
| Privileged code | Only from the administrator-protected root; never from a user-writable copy. |
| Privileged state | Administrator-protected, validated on every authoritative read, never silently repaired. |
| Privileged transport | Authenticated in the direction that matters; strictly framed; acceptance precedes side effects. |
| Executables | Absolute and validated; never resolved through `PATH`. |
| Failures | Refused before the first side effect. |

This document describes behaviour, not a guarantee of fitness for any particular purpose.
Known limitations are listed in [future-work.md](future-work.md).
