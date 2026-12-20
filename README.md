# DevWS

[![CI](https://github.com/ekinokss/DevWS/actions/workflows/ci.yml/badge.svg?branch=main)](https://github.com/ekinokss/DevWS/actions/workflows/ci.yml)

**A configuration-driven workspace orchestrator for Windows.**

DevWS restores and manages a complete multi-window development environment — Windows
Terminal windows and tabs, desktop applications, window geometry and global hotkeys —
from a single declarative configuration file.

You describe the workspace once; DevWS brings it back on demand.

> **Status: pre-1.0, with an unsigned stable Windows binary release, published
> v0.3.0 and v0.4.0 pre-releases.**
>
> The current stable binary is **v0.2.0**, an unsigned Windows x64 setup:
> [GitHub stable release](https://github.com/ekinokss/DevWS/releases/tag/v0.2.0).
> The unsigned **v0.3.0** pre-release is published at
> [GitHub v0.3.0 pre-release](https://github.com/ekinokss/DevWS/releases/tag/v0.3.0);
> it does not replace `v0.2.0` as the latest stable release. The earlier
> `v0.2.0-rc.1` pre-release remains available:
> [GitHub pre-release](https://github.com/ekinokss/DevWS/releases/tag/v0.2.0-rc.1).
>
> **v0.4.0 is published as an unsigned pre-release** at
> [GitHub v0.4.0 pre-release](https://github.com/ekinokss/DevWS/releases/tag/v0.4.0). It adds
> the native visual layout editor. It does **not** replace `v0.2.0` as the latest stable
> release, and physical installed-product multi-monitor behavior is **not** comprehensively
> qualified — see [docs/v0.4.0-release-readiness.md](docs/v0.4.0-release-readiness.md).
> Earlier: **v0.4.0 was published from** source version `0.4.0`. v0.2.0 remains the stable
> binary and v0.3.0 remains an existing pre-release.
> Verify the published SHA-256 before running any installer. No WinGet catalog package
> exists; the prepared WinGet submission is blocked by the installer's same-account
> elevation requirement. The frozen v0.1.0 source release remains available, and source
> installation remains supported.
>
> [Code signing policy](CODE_SIGNING_POLICY.md) · [Privacy information](PRIVACY.md)

---

## The problem

A working development environment is usually a specific arrangement of windows: a few
terminals opened in specific project directories, each with the commands you always run
there, plus a browser and an editor placed exactly where you want them.

Recreating that arrangement by hand after a reboot, a crash or a monitor change is
tedious and error-prone. DevWS replaces the manual work with configuration:

- which windows and tabs should exist;
- what each one runs and where it starts;
- where each one belongs on screen;
- which applications should be opened alongside them.

## What DevWS does

- **Workspace sets** — several independent workspaces (for example a daily driver and a
  separate project), each a complete definition, each launchable on its own.
- **Managed terminals** — Windows Terminal windows and tabs created from configuration,
  with per-tab working directories and startup commands, and a stable named-window
  identity so live windows are recognised rather than duplicated. Presence observation
  distinguishes an inaccessible elevated window from a genuinely missing one, so an
  inconclusive read does not create a duplicate.
- **Managed applications** — desktop applications matched by executable or process path,
  launched when missing, and placed at their saved geometry.
- **Layout capture** — save the real on-screen rectangles after arranging windows by
  hand, then restore them later.
- **Topology layout profiles** — optional per-set layouts keyed to an exact monitor
  topology, with a universal fallback layout for everything else.
- **Monitor-relative layouts** — optional normalized geometry anchored to a durable monitor
  identity, with exact topology profiles and a mandatory absolute fallback.
- **Live-state saving** — persist window geometry plus the reliable tracked working
  directory and active tab of each managed terminal.
- **Global hotkeys** — a managed AutoHotkey host plus generated per-set launch hotkeys.
- **Read-only inspection** — `ws status`, `ws list`, `ws show-layout`, `ws monitors` and
  `ws detect-app` report what is configured and what is actually live, without changing
  anything.
- **Privileged operations without per-command UAC** — elevation is performed by a small
  number of pre-authorised scheduled tasks instead of prompting on every command.

DevWS is deliberately explicit: nothing happens in the background. There is no daemon
watching your desktop, no automatic window rearrangement, and no hidden "active
workspace" state. Every change is the result of a command you ran.

## Platform

**Windows only.** DevWS drives Windows Terminal, the Windows scheduled-task service,
Win32 window management, Windows integrity levels and the Windows registry. It does not
run on Linux or macOS, and it is not portable to them.

## Project status and CI

The permanent hosted gate is [`.github/workflows/ci.yml`](.github/workflows/ci.yml). It runs
the canonical suite on GitHub-hosted `windows-latest` with read-only repository permissions.
Hosted Windows cannot provide the genuine linked-Medium authority that one protected-state
check requires, so the hosted gate accepts exactly one runtime skip: that named Medium-token
integration case, and only when the runner reports the authority as unavailable. Any other
skip, any failure and any filter exclusion fails the gate.

The strict local release gate is stronger: it must pass with zero failures, zero runtime
skips and zero filter exclusions on a UAC-enabled, elevated Windows environment, where the
positive linked-Medium path executes.

For v0.2.0, the installer lifecycle was acceptance-tested on a disposable Windows 11 VM: clean
install, 25/25 installed health, genuine linked-Medium protected-state validation, the exact
five-task topology, idempotent update, real `-RepairTasks`, default uninstall, reinstall and
purge.

For v0.3.0, the guest cross-version upgrade, live Medium/High terminal-presence,
elevated-reset and installer-lifecycle acceptance completed, plus a runtime
relative-placement probe on a matching `path:` anchor. The release decision was
CONDITIONAL GO. Installed-lifecycle relative placement, multi-monitor selection and
negative monitor origins, mixed-DPI, physical EDID, primary-monitor changes, and monitor
disconnect/reconnect or other topology-change scenarios remain deferred backlog items; they
are not claimed as passed. See [docs/installer.md](docs/installer.md) §13 and the v0.3.0
release notes for the full record.

For v0.4.0, the native WPF layout editor was qualified through an installed lifecycle in a
disposable Windows guest, single-display installed acceptance passed, and a physical
negative-origin editor-layer pass was completed on real hardware. Installed multi-monitor
placement was qualified **only** within a remote-desktop guest scope using virtual display
adapters; that evidence does not establish independent physical-panel behavior. Mixed-DPI,
physical EDID identity, primary-monitor changes and physical display disconnect/reconnect
remain **NOT QUALIFIED**, and v0.4.0 is published as an **unsigned pre-release**. See
[docs/v0.4.0-release-readiness.md](docs/v0.4.0-release-readiness.md) for the per-scenario
matrix and the outstanding release gates.


## Prerequisites

| Requirement | Notes |
| --- | --- |
| **Windows** | DevWS is validated on Windows 11. No older Windows release is currently claimed as supported. |
| **PowerShell 7+** | Required to run the CLI and the installer. Windows PowerShell 5.1 is not sufficient. |
| **Windows Terminal** | A genuine packaged **stable** Windows Terminal installation. DevWS resolves it through the official package identity and refuses to launch an untrusted executable. No minimum Windows Terminal version is claimed. |
| **AutoHotkey v2** | Required for global hotkeys and for the window focus/close helpers. It must be installed **for all users** under an administrator-protected Program Files location; a current-user-only installation is not accepted for installed DevWS because elevated operations launch AutoHotkey from High-integrity workers. The packaged setup can acquire a machine-wide AutoHotkey v2 installation through WinGet when it is missing; a source installation does not. |
| **Administrator rights for installation** | The installer creates or updates DevWS-managed scheduled tasks and writes to a protected location. Installation and removal must be elevated under the same Windows account that starts setup; UAC elevation using a different administrator account is intentionally rejected. Normal `ws` commands do **not** require elevation. |
| **WinGet** | Required only when the packaged setup must acquire the machine-wide AutoHotkey v2 prerequisite. If AutoHotkey v2 is already installed for all users, WinGet is not used. DevWS itself is not currently distributed through WinGet. |

DevWS source installation never installs third-party software. The packaged setup can
acquire AutoHotkey v2 for all users through WinGet; it does not use or remove a
current-user-only AutoHotkey installation. PowerShell 7 and Windows Terminal remain
manual prerequisites. If a prerequisite is missing, the installer stops before making
any DevWS change and reports what is missing.

## Installing

### Packaged Windows release

The packaged Windows release is an unsigned Windows 11 x64 setup published on
[GitHub Releases](https://github.com/ekinokss/DevWS/releases). The current stable binary is
`v0.2.0`: [GitHub stable release](https://github.com/ekinokss/DevWS/releases/tag/v0.2.0).
The earlier `v0.2.0-rc.1` pre-release remains available. No WinGet catalog package is
available, and `winget install` is not a supported installation path.

Download `DevWS-Setup.exe` only from the official release and verify the published SHA-256
before approving an unfamiliar executable warning. The executable is unsigned and may trigger
Microsoft Defender SmartScreen. Installation requires administrator elevation under the same
Windows account that starts setup; UAC elevation using a different administrator account is
intentionally rejected. The packaged setup can acquire a trusted machine-wide AutoHotkey v2
installation through WinGet when it is missing, which requires network connectivity.

The unsigned `v0.3.0` pre-release is published at
[GitHub v0.3.0 pre-release](https://github.com/ekinokss/DevWS/releases/tag/v0.3.0). It does
not replace `v0.2.0` as the latest stable release. Download only from the official release
and verify the published SHA-256; do not obtain DevWS from an unofficial source.

The unsigned **`v0.4.0`** pre-release is published at
[GitHub v0.4.0 pre-release](https://github.com/ekinokss/DevWS/releases/tag/v0.4.0). Its packaged
setup includes the native visual layout editor; see
[Visual layout editor](#visual-layout-editor) below. It does not replace `v0.2.0` as the latest
stable release, and physical installed-product multi-monitor behavior is not comprehensively
qualified.

See the [code signing policy](CODE_SIGNING_POLICY.md) and [privacy information](PRIVACY.md).

### Scoop

DevWS is available from the first-party Scoop bucket. Run Scoop from an **elevated
PowerShell** session under the same Windows account that should own DevWS:

```powershell
scoop bucket add ekinokss https://github.com/ekinokss/scoop-bucket
scoop install ekinokss/devws
```

Update and uninstall:

```powershell
scoop update devws
scoop uninstall devws
```

`scoop bucket add` requires Git; run `scoop install git` first if needed. The bucket uses the
official `v0.2.0` GitHub Release asset and SHA-256. DevWS remains unsigned, and Microsoft
Defender SmartScreen may warn about the downloaded executable; verify the published SHA-256.
The official `ekinokss/scoop-bucket` is a first-party bucket and is distinct from the
`ScoopInstaller/Nonportable` community bucket. DevWS is not currently available in
Nonportable.

### From source

Start from a fresh clone or a source archive. From a clone:

```powershell
git clone https://github.com/ekinokss/DevWS.git
cd DevWS
```

Then, in an **Administrator** PowerShell 7 session in the repository root:

```powershell
pwsh
.\install.ps1
```

The source installer does not self-elevate; if it is not elevated it prints the exact command to
re-run.

The installer is idempotent and preserve-oriented. In particular it does **not** replace
an existing valid configuration:

- an existing valid configuration is preserved byte-for-byte;
- a supported older configuration is migrated with a backup taken first;
- an unrecognised or invalid configuration is left untouched and reported.

See [docs/installer.md](docs/installer.md) for the full contract.

## Updating and repairing

Re-run the installer from an elevated PowerShell 7 session to update idempotently:

```powershell
.\install.ps1
```

Current installs use a stable privileged launcher, so a PowerShell package update no longer
invalidates the five managed tasks. If an older install still has version-stamped
`pwsh.exe` task bindings, `ws doctor` or `install.ps1 -HealthCheck` names the missing
executable. Migrate those bindings without reinstalling the application:

```powershell
.\install.ps1 -RepairTasks
```

This does not reinstall the application, configuration, PATH entry or hotkeys.

## First run: a neutral, empty workspace

DevWS ships a deliberately minimal default configuration:

```json
{
  "version": 3,
  "defaultSet": "main",
  "bindings": [],
  "sets": [
    {
      "id": "main",
      "windows": []
    }
  ]
}
```

This is a **starter**, not an example workspace. It defines one empty set and no items,
so a fresh install never imposes somebody else's terminals, applications or screen
geometry. A workspace that is not configured yet simply has nothing to launch.

## First useful commands

```powershell
# See what is configured (a fresh install has no items yet)
ws list

# Add a terminal at a directory, then a second one
ws add-terminal work C:\Projects\Work
ws add-terminal notes C:\Notes

# Configure what the first tab of a terminal should run
ws set-command work npm run dev

# Arrange the windows by hand, then save the geometry
ws save-layout

# Bring the workspace up (creates only what is missing)
ws launch

# Bring the existing windows forward without creating or moving anything
ws focus

# What is configured, and what is actually live right now
ws status
```

Every configuration command is config-only: `ws add-terminal`, `ws set-command`,
`ws enable`, `ws rename` and friends never open, close, move or resize a window. Only
the lifecycle commands (`ws launch`, `ws focus`, `ws reset*`) touch live windows, and the
reset commands are destructive by design.

The complete command surface is documented in [docs/cli.md](docs/cli.md). Running `ws`
with no arguments shows a quick reference; `ws help all` lists every command.

## Workspace sets

A **set** is a complete, independent workspace definition with its own ordered items.
Exactly one set is the configured default, which is what a bare command targets:

```powershell
ws sets                       # list the configured sets
ws add-set secondary          # add an empty set
ws clone-set main secondary   # or start from a copy
ws set-default secondary      # change what bare commands target

ws launch secondary           # operate on one set explicitly
ws status secondary
ws enable secondary/notes     # set-qualified reference
```

Sets coexist. Launching one set never closes, minimises or hides another, and there is no
hidden "currently active set" — only the configured default. See
[docs/workspace-sets-design.md](docs/workspace-sets-design.md).

## Terminals and applications

**Terminals** are Windows Terminal windows identified by a durable named-window id, with
one or more configured tabs. Each tab can have its own working directory and startup
command, and DevWS tracks which tabs it manages so live windows are matched by identity
rather than by whatever title a running program happens to display.

**Applications** are desktop applications described by a match rule (executable name or
process-path substring) and a launch rule (executable plus arguments, or an AppsFolder
application id). Every application has an explicit instance mode:

- `dedicated` — the application belongs to one set and DevWS owns its window;
- `shared` — one eligible window is deliberately reused across sets.

Window handling is chosen separately:

- `single` (default) — DevWS restores one matched window;
- `externalSession` — the application keeps its own arrangement; DevWS only ensures it is running;
- `managedWindows` - DevWS defines named child windows for the same shared application. Each child has its own geometry, inclusion flag and optional persistent title marker supplied by the application or an existing browser extension. `managedWindowAssignment` chooses how live windows are matched:
  - `flexible` (default for newly captured/created groups) preserves positively identified windows and explicit title markers, then pairs remaining windows to unmarked saved slots by deterministic geometry proximity, creating missing windows through the configured new-window arguments and leaving excess windows untouched;
  - `strict` (the compatibility default when the property is absent) keeps the fail-closed exact marker/sole-remainder identity rules and refuses ambiguity.

  Unrelated windows are never closed or rearranged, browser tabs are never manipulated, and identity is never guessed from enumeration order or changing page titles.

Capturing multiple windows of one application defaults to `managedWindows` with `flexible` assignment; the editor exposes each child on the monitor canvas and in the inspector, and exposes the assignment policy in app settings, Add Application and capture. Existing Firefox definitions keep their current policy until changed explicitly (for example with `ws set-managed-window-assignment firefox flexible`).

DevWS fails closed whenever configured identity is genuinely ambiguous or conflicting; flexible geometry matching is an explicit, deterministic policy rather than an implicit heuristic.

## Capturing layout

Layout is captured from reality rather than typed in by hand:

1. run `ws launch` (or arrange the windows yourself);
2. drag and resize windows until they look right;
3. run `ws save-layout` to store the geometry, or `ws save` to store geometry **plus** the
   reliable tracked working directory and active tab of each managed terminal.

Geometry capture is all-or-nothing: if any enabled item cannot be captured, nothing is
written. `ws show-layout` reports exactly which rectangles the next launch or terminal
reset will apply.

Relative intent can also be authored explicitly with `ws set-geometry <id> --relative
--anchor <identity> --basis workArea|monitor --x ... --y ... --width ... --height ...`.
This stores normalized intent without reading topology or moving windows; use `--mode
absolute` to convert an item back deliberately. Relative geometry is deep-copied by clone
operations and cleared for matched items by `ws reset-layout`.

If your monitors change, optional **topology layout profiles** let a set carry a different
layout per monitor arrangement, while `item.layout` remains the universal fallback. A set
with no profiles and no relative items has no monitor dependency at all; a targeted relative
item resolves its anchor with one topology snapshot per launch or reset.

## Visual layout editor

The packaged v0.4.0 setup includes a native WPF layout editor at
`%LOCALAPPDATA%\DevWS\app\editor\DevWS.Editor.exe`. It is part of the **packaged**
installation only; an ordinary source-layout installation does not include it, and no Start
Menu shortcut is created. Run it at normal integrity — the editor refuses to start elevated.
For a `managedWindows` application, the editor shows the policy container plus each child
window as its own selectable item. Child names, persistent title markers, inclusion flags,
geometry, relative intent and profile entries are edited independently; the container itself
has no draggable rectangle.
`ws editor` resolves the installed executable, starts it at normal integrity from either a
normal or an elevated terminal, and focuses the existing window instead of opening a second
instance.

The editor reads the canonical configuration and draws the current monitor topology with
each item's rectangle on it. You can drag and resize rectangles directly, and edit absolute
geometry, monitor-relative intent and existing topology-profile entries. Edits are held in an
in-memory draft; nothing is written until you save.

Capture Current Desktop has two explicit modes: **Update existing workspace** and **Create new
workspace**. Opening it from the saved workspace or the Live Desktop snapshot defaults to the
currently selected workspace and only asks for a name when creating. An update keeps the set
id, default status, shortcut bindings and compatible layout profiles; managed child identities
are reused when their persistent markers match. The main editor reloads immediately after the
save.

**Delete...** sits beside the workspace selector. Deletion names the workspace, offers a
replacement default when deleting the default, reports and removes associated shortcut
assignments, and removes the set with its items and display profiles. Only saved configuration
is removed; running windows and terminal sessions are never closed.

Preview resolves the draft through the same resolver the runtime uses, so the reported
effective rectangle, anchor state and fallback reporting match what `ws` would apply. Saving
is deliberately guarded: it is bound to the configuration revision and topology you loaded,
refuses instead of overwriting an external change, and writes the canonical configuration
atomically in one operation. Unsaved drafts are never applied.

The editor is a geometry authoring tool, not a window manager. It does not launch, focus, move
or close live windows, and it does not contact the coordinator, broker or elevated workers.
There is no automatic reflow, tiling, snapping or background monitor watching, and the
configuration schema remains version 3.

## Hotkeys

DevWS manages one AutoHotkey v2 script in your Startup folder. One shortcut is built in
and permanently reserved:

| Hotkey | Behaviour |
| --- | --- |
| `Alt+Shift+T` | Launches or restores the default set. |

`Alt+T` has **no built-in DevWS behaviour**. It is ordinary binding space and can be
assigned to a workspace set like any other hotkey:

Additional per-set launch hotkeys are configured and generated:

```powershell
ws bind secondary alt+shift+y
ws bind main alt+t
ws bindings
ws sync-hotkeys
```

DevWS does not depend on, create, modify or remove any external scheduled task in order
to provide a hotkey. Managed launch hotkeys use native OS registration and the warm
coordinator waits for the terminal restoration result; failures are reported in a
lightweight notification and the bounded `%LOCALAPPDATA%\DevWS\state\hotkey-diagnostics.log`.

## Privileged operations

Some work must happen at high integrity: managed terminals are elevated, and closing,
recreating or focusing elevated windows requires elevation. DevWS performs that work
through a small set of **pre-authorised scheduled tasks** created at install time, so
ordinary commands stay UAC-free.

Privileged code and privileged state live in administrator-protected locations, separate
from the user-writable CLI, configuration and state. The trust boundaries are described in
[docs/architecture.md](docs/architecture.md).

## Where things live

| Path | Purpose |
| --- | --- |
| `%USERPROFILE%\.config\devws\workspace.json` | Canonical workspace configuration |
| `%LOCALAPPDATA%\DevWS` | User-owned installed runtime, helpers, `bin` and disposable state |
| `%ProgramFiles%\DevWS\privileged` | Administrator-protected privileged runtime |
| `%ProgramData%\DevWS\privileged-state\<SID>` | Administrator-protected privileged state |

## Uninstalling

Uninstall removes the five managed tasks, the installed runtime, the DevWS-owned PATH entry
and the DevWS-managed Startup hotkey, while preserving your canonical configuration, state,
backups, the legacy `%USERPROFILE%\.ws` directory and unrelated integrations:

```powershell
.\uninstall.ps1
```

Add `-Purge` to remove the canonical configuration and disposable state/backups as well.
Both forms require elevation, and `-Force` skips the confirmation prompt. See
[docs/installer.md](docs/installer.md) §10.

## Compatibility and acceptance limits

- Schema version 3 remains the only runtime schema. Relative layout fields are additive; an
  existing absolute configuration needs no migration.
- v0.2 binaries do not understand relative-layout semantics. They may preserve the fields as
  opaque data or drop them on clone/save, so relative intent is not downgrade-safe.
- v0.3.0 remains Windows 11 x64 only, unsigned, and dependent on same-account administrator
  elevation for installation. There is no WinGet catalog package, MSI/MSIX identity,
  self-update or attestation.
- The v0.3.0 pre-release was accepted for release under CONDITIONAL GO. The following
  qualifications remain deferred and are not claimed as passed: installed-lifecycle relative
  placement; multi-monitor selection and negative monitor origins; mixed-DPI configurations
  (including RH-03, mixed 150%/100% scaling); physical EDID-based monitor identity;
  primary-monitor changes (RH-05); and monitor disconnect/reconnect or other topology changes.
- Durable `path:` identities and a runtime relative-placement probe on a matching anchor are
  validated. Physical EDID behavior is not claimed from path-only evidence, and the deferred
  scenarios above still require real-host or guest qualification before any broader claim.
- **v0.4.0 is published as an unsigned pre-release**, not as the latest stable release. It
  remains Windows 11 x64 only, unsigned, and dependent on same-account administrator elevation
  for installation. There is no WinGet catalog package, MSI/MSIX identity, self-update or
  attestation, and no automatic live-window reflow or general-purpose tiling.
- The v0.4.0 editor lifecycle passed in a disposable guest, and single-display installed
  acceptance passed. Installed multi-monitor relative placement and negative origins were
  qualified **only** in a remote-desktop guest scope driven by virtual display adapters, so
  independent physical-panel behavior is not established by that evidence. Mixed-DPI,
  physical EDID identity, primary-monitor changes and physical display disconnect/reconnect
  remain **NOT QUALIFIED**. See
  [docs/v0.4.0-release-readiness.md](docs/v0.4.0-release-readiness.md).

## Documentation

| Document | Contents |
| --- | --- |
| [docs/architecture.md](docs/architecture.md) | Component model, identity, trust boundaries and security model |
| [docs/cli.md](docs/cli.md) | Complete command reference |
| [docs/configuration.md](docs/configuration.md) | Configuration schema and validation rules |
| [docs/installer.md](docs/installer.md) | Installer and uninstaller contract |
| [docs/v0.4.0-release-readiness.md](docs/v0.4.0-release-readiness.md) | v0.4.0 release-candidate qualification matrix, evidence scope and outstanding gates |
| [docs/workspace-sets-design.md](docs/workspace-sets-design.md) | The workspace-set product model |
| [docs/future-work.md](docs/future-work.md) | Known limitations and deliberately deferred work |
| [docs/roadmap.md](docs/roadmap.md) | Proposed long-term product direction, release sequence and acceptance gates |
| [docs/windows-integration-checklist.md](docs/windows-integration-checklist.md) | Manual validation checklist for behaviour that cannot be unit-tested |
| [CONTRIBUTING.md](CONTRIBUTING.md) | Development environment, tests and contribution guidance |
| [SECURITY.md](SECURITY.md) | Security model summary and how to report a problem |
| [PROVENANCE.md](PROVENANCE.md) | Where this source came from and how the repository is maintained |
| [CHANGELOG.md](CHANGELOG.md) | Versioned change history, prepared for the initial public source release |

## License

MIT. See [LICENSE](LICENSE).
