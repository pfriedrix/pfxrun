# pfxrun

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Zig](https://img.shields.io/badge/zig-0.17.1-orange.svg)](#build)

pfxrun runs Xcode and SwiftPM builds in warm build slots: folders that never move, a few per repository, so a build from a fresh git worktree is as incremental as one from the checkout it came from.

```
$ cd /Users/me/src/app.worktrees/fix-login
$ pfxrun build -- xcodebuild -project Acme.xcodeproj -scheme App -destination 'generic/platform=iOS Simulator' build
pfxrun: slot 1: synced 3 changed files in 148ms
** BUILD SUCCEEDED **
pfxrun: slot 1: xcodebuild exited 0 after 22.2s
```

`pfxrun sim` then gets the app onto its own iOS simulator and launches it: a simulator per branch, cloned from a slimmed template, with the released app or one built in a slot, and the privacy answers and preferences a caller asks for.

A single small binary with no runtime, for macOS. It shells out to `git` and `du`, and `pfxrun sim` to `xcrun`, `gh`, `tar`, `plutil` and `sqlite3`; everything else is the Zig standard library.

## Install

Every green push to `master` publishes `pfxrun` to this repository's `latest` prerelease, built for a Mac with Apple Silicon on the CI's macOS 15 runner, so it runs on that macOS or later. The first time: `brew install gh` and `gh auth login`. After that it is one command, which also updates to the latest build:

```sh
gh api -H 'Accept: application/vnd.github.raw' repos/pfriedrix/pfxrun/contents/install.sh | bash
```

It puts the binary into `~/.local/libexec/pfxrun`, links `~/bin/pfxrun` to it, and adds `~/bin` to `PATH` if it is not there yet. When another `pfxrun` comes earlier on `PATH` (a symlink to a checkout's `zig-out`, say), the script names it and leaves it alone, and that one keeps answering until it goes. The release's asset label names the commit it was built from, and the script prints it. Download through `gh`, not a browser: a browser marks the file as quarantined, and macOS will not run an unsigned binary marked so.

## Build

Requires [Zig 0.17.1](https://ziglang.org/download/) and macOS.

```bash
git clone https://github.com/pfriedrix/pfxrun
cd pfxrun
zig build -Doptimize=ReleaseFast    # → zig-out/bin/pfxrun
```

```bash
zig build test --summary all        # unit tests
zig build run -- slots              # run without installing
```

`.github/workflows/ci.yml` runs the tests and the build on every pull request into `master`. It pins the Zig version and the runner image on purpose, so the gate only goes red because of a change in this repository; both pins are one-line bumps, and the Zig pin has to match this section. On a push to `master`, once both pass, it also makes the release build (`ReleaseFast`, for the M1 baseline CPU) and publishes it to `latest` for [`install.sh`](#install).

## Usage

```
pfxrun build [--products <dir>] -- <command>...
pfxrun sim --config <file> [--build] [--fresh] [--instance <label> | --udid <udid>] [--defaults <file>] [--privacy <service>=<answer>]... [--json] [--events]
pfxrun slots [--json]
pfxrun slots remove <n>...|--all [--dry-run|-y] [--json]
pfxrun slots orphans [--json]
pfxrun slots remove --orphans [<path>...] [--dry-run|-y] [--json]
pfxrun --help | --version
```

### `pfxrun build`

Xcode decides what to rebuild from where a file is and when it last changed. A new worktree changes both — a new path, and `git worktree add` stamps every file with the current time — so its first build compiles everything, however little differs from the worktree beside it. Cloning DerivedData in does not help: the build records name the old path.

`pfxrun build -- <command>` builds somewhere that never moves. Each repository gets a few slots, `~/Library/Developer/pfxrun/slots/<repo>-<hash>/<n>/`, each a checkout of the repository with its own build data. A build:

1. takes a free slot — its own worktree's last one first, then the one whose last commit is closest to the worktree's, then one never built — and waits, naming the holders, when all are busy;
2. mirrors the worktree into it: tracked files and untracked files git does not ignore, rewriting only a file whose content differs, so every other file keeps the mtime the slot's build record knows. `HEAD` and the index move to the worktree's commit, so a build script that asks git sees it;
3. runs the command in the slot's copy of the current folder. `xcodebuild` gets `-derivedDataPath` pointed at the slot's folder for that project (one per project, so an app and a package built in the same slot keep apart). The folder is named after `-project` or `-workspace`, or, when neither is given, after the one `.xcodeproj` in the folder the command runs in, so `xcodebuild -scheme App build` and `xcodebuild -project Acme.xcodeproj -scheme App build` share one warm build instead of keeping two; any argument that is a path inside the worktree is pointed into the slot;
4. passes the output through with paths under the slot rewritten to the worktree — a compiler error names the file to edit — except build products under `.build` or `DerivedData`, which only the slot has unless `--products` brings them back (below). The exit code is the command's own.

Everything after `--` is the command, untouched; `pfxrun build swift test` without `--` works too, but a flag before the command (`pfxrun build -scheme App …`) is refused, because it would be read as pfxrun's. A fresh worktree of a commit a slot already built compiles nothing. A worktree far from every slot rebuilds what differs, as a checkout moved in place would; a one-file edit costs what it costs anywhere.

**Bringing the products back.** What a build makes stays in the slot, so nothing in the worktree points at the app it just built. `--products <dir>` brings them back: once an `xcodebuild` exits 0, and while pfxrun still holds the slot, so no other build can rewrite them mid-copy, pfxrun clones the slot's `Build/Products` into `<dir>/Build/Products`. It is an APFS clone, one call for the whole tree, sharing every block with the slot until one side writes. A relative `<dir>` is the worktree root's, so `--products DerivedData` leaves the app where `xcodebuild -derivedDataPath DerivedData` would have built it:

```
$ pfxrun build --products DerivedData -- xcodebuild -scheme App -destination 'generic/platform=iOS Simulator' build
pfxrun: slot 1: synced 0 changed files in 151ms
** BUILD SUCCEEDED **
pfxrun: slot 1: xcodebuild exited 0 after 21.4s
pfxrun: slot 1: build products cloned into /Users/me/src/app.worktrees/fix-login/DerivedData/Build/Products in 40ms
```

- The old `<dir>/Build/Products` is replaced whole, so an app the slot did not build cannot linger beside the one it did. The rest of `<dir>` (`SourcePackages`, a log, Xcode's own folder) is left alone.
- A build that fails clones nothing: the old products stay where they were, and the exit code is the build's.
- A clone that fails (a `<dir>` on another volume, where APFS cannot clone) is named on a `pfxrun:` line and exits `115`. The build itself succeeded, and the slot keeps its products.
- `<dir>` inside the worktree has to be ignored by git, or every later build would mirror the products into the slot; pfxrun refuses one that is not. It refuses `--products` on a command other than an `xcodebuild` that builds, and ignores it, saying so, in a build that runs in place inside a slot.

**The environment is part of the build plan.** Xcode hashes the environment into it, so a variable that differs per terminal or per agent session re-plans the build in each. The command runs without git's repository variables (a hook exports `GIT_DIR`), without terminal and session variables (`OLDPWD`, `TERM_SESSION_ID`, `TMUX`, `CLAUDE_*`, `CLAUDECODE`, `ZMX_*`, `GHOSTTY_*`, …), with `PWD` set to its folder in the slot and `PFXRUN_SLOT_DERIVED_DATA` to the slot's build data.

**Builds inside a build.** A `pfxrun build` started by a command already running in a slot (it sees `PFXRUN_SLOT_DERIVED_DATA`), or started from a folder inside the slot root, runs in place, in that slot, instead of taking a second one; an `xcodebuild` started by a command in a slot gets that slot's `-derivedDataPath`. `xcodebuild -version` and the other calls that need no project run directly, without a slot.

**Waiting.** One command per slot, and `slotJobs` commands at once on the machine across every repository. A waiting build prints who holds each slot, then a line a minute, and gives up after `slotWait` seconds. A slot is taken with `flock`: the lock goes with the process that held it, so a crashed build never leaves one stuck.

**What it does not do.** Files the command writes into the slot's source — an updated `Package.resolved` — are named on stderr, not copied back; the next mirror puts the worktree's version back. Inputs outside the repository (`../Shared`) are not mirrored. The Xcode window does not build in a slot.

**Disk.** About one DerivedData per slot, three slots by default, however many worktrees there are. The checkout in a slot is cheap: unchanged files are never rewritten, and a changed one is an APFS clone.

### Exit codes and output

pfxrun's own lines start with `pfxrun:` and go to stderr; stdout is the command's. Its own failures exit at 100 or above, so they never read as a failed test or build:

| Code | Meaning |
|---|---|
| the command's | the command ran; this is its own exit code |
| `101` | a call pfxrun cannot run: no command, a flag before `--`, a `-derivedDataPath` of the caller's own (the slot keeps its own build data, which is what keeps it warm), `--products` on a command that leaves no products or into a folder git does not ignore, two paths that differ only in case, a config file that does not parse |
| `102` | not inside a git repository |
| `103` | the command could not be started |
| `110` | every slot stayed busy for `slotWait` seconds, or `slotJobs` builds kept running on the Mac that long |
| `114` | the slot could not be created or taken, or the mirror failed |
| `115` | the build succeeded but `--products` could not clone its products into the worktree |

`pfxrun slots` and its subcommands exit 0, or 1 with the reason on stderr.

### `pfxrun slots`

Lists the current repository's slots: busy or free, who holds a busy one (the command, its worktree, for how long), and what a free one built last.

```
$ pfxrun slots
slot 1  busy  xcodebuild -project Acme.xcodeproj -scheme App  /Users/me/src/app.worktrees/fix-login  2m
slot 2  free  last built /Users/me/src/app at 3f2c1a9e, 4h ago
slot 3  free  never built
```

`--json` prints them as data instead:

```json
{
  "repository": "/Users/me/src/app",
  "root": "/Users/me/Library/Developer/pfxrun/slots/app-1a2b3c4d",
  "slots": [
    {
      "n": 1,
      "path": "/Users/me/Library/Developer/pfxrun/slots/app-1a2b3c4d/1",
      "busy": true,
      "holder": { "pid": 4242, "worktree": "/Users/me/src/app.worktrees/fix-login", "label": "xcodebuild -project Acme.xcodeproj -scheme App", "since": 1767225600 },
      "last_worktree": "/Users/me/src/app",
      "head": "3f2c1a9e5d7b40c2a1f8e6d9c0b3a2f1e4d5c6b7",
      "used_at": 1767225000
    }
  ]
}
```

`pfxrun slots remove <n>…` removes the numbered slots, `--all` every slot of the repository. Nothing goes without `--yes`; `--dry-run` says which would. A slot a build holds is left alone and named. `--json` answers `{"dry_run", "removed": [n…], "busy": [n…]}`.

A slot's checkout is a git worktree of the repository, so `git worktree list` shows it while it exists; removing a slot prunes it.

### Orphaned slots

A repository whose checkout was deleted leaves its slots behind. These two work from any folder, across every repository in the slot root:

```
$ pfxrun slots orphans
2.4 GB  old-app-5e6f7a8b  ~/src/old-app
2.4 GB in the slots of 1 repository that no longer exist.
`pfxrun slots remove --orphans --yes` removes them; name their folders to remove only those.
```

- An orphan is a repository folder in the slot root whose `repo.json` names a checkout that is definitely gone. A checkout pfxrun cannot look at (a permission error, an unmounted volume) does not count.
- `pfxrun slots orphans --json` prints `{"root", "scanned", "orphans": [{"name", "path", "main", "bytes"}…], "total_bytes"}`, biggest first. `scanned` is how many repository folders were looked at, `main` the checkout they belonged to.
- `pfxrun slots remove --orphans` removes them all; naming folders by path (`pfxrun slots remove --orphans /Users/me/Library/Developer/pfxrun/slots/old-app-5e6f7a8b --yes`) removes only those, and a path the scan did not find as an orphan is refused with the real orphans as choices, rather than deleted. It takes `--yes` or `--dry-run` like any removal, and leaves a folder whose slot a build still holds.
- With `--json` the removal prints `{"dry_run", "scanned", "orphans": [{"name", "path", "main", "bytes", "outcome", "error"}…], "total_bytes", "reclaimed_bytes"}`, where `outcome` is `would_delete`, `deleted` or `failed`, and `error` names why (`SlotInUse`, `RefusingToDelete`) or is `null`.

### `pfxrun sim`

Gets an app onto an iOS simulator and launches it, the same way every time: the app's own simulator, slimmed and reused, the released app or one built from the checkout, the privacy answers and preferences the caller asks for. It is the mechanics only. What the app should hold (which preferences, which answers) is the caller's to decide; a caller that waits for the app itself (a test runner, an agent, a script polling a port) starts once `pfxrun sim` returns.

```
$ pfxrun sim --config acme.json --defaults defaults.json --privacy location=grant
pfxrun: looking for simulator Acme live…
pfxrun: cloning simulator Acme live from template Acme live: template…
pfxrun: checking release latest of example/acme…
pfxrun: downloading Acme.app.tar.gz from release latest of example/acme…
pfxrun: unpacking Acme.app.tar.gz…
pfxrun: waiting for the simulator to boot…
pfxrun: installing the app…
pfxrun: answering privacy prompts…
pfxrun: writing the app's preferences…
pfxrun: launching the app…
pfxrun: launched com.example.acme (pid 4242) on Acme live (A1B2C3D4-0000-1111-2222-333344445555) in 41.3s
A1B2C3D4-0000-1111-2222-333344445555
```

```
pfxrun sim --config <file> [--build [--checkout <dir>] [--build-setting <NAME=VALUE>]...] [--fresh]
           [--instance <label> | --udid <udid>] [--defaults <file>] [--privacy <service>=<grant|revoke|reset>]...
           [--launch-env <KEY=VALUE>]... [--json] [--events]
```

| Flag | Meaning |
|---|---|
| `--config <file>` | the app's config (below); required |
| `--build` | build the app from the checkout in a build slot instead of downloading its release |
| `--checkout <dir>` | the checkout `--build` builds; default: the git checkout around the current folder |
| `--build-setting <NAME=VALUE>` | appended to the build's `xcodebuild` as `NAME=VALUE`; repeatable. A caller that stamps its build (a commit, a flag) does it here |
| `--fresh` | uninstall the app first, so it starts with no data |
| `--instance <label>` | run on a simulator of its own beside the usual one, named after the label: 1 to 16 ASCII letters and digits, not `template` |
| `--udid <udid>` | run on this simulator, as it is: no clone, no services touched |
| `--defaults <file>` | a JSON object of preference keys: the app's preferences end up holding each value, and no key whose value is `null` |
| `--privacy <service>=<answer>` | `grant`, `revoke` or `reset` a privacy service for the app; repeatable, applied in order. The services are `simctl privacy`'s (`location`, `location-always`, `photos`, `contacts`, `motion`, …), plus `tracking` for App Tracking Transparency |
| `--launch-env <KEY=VALUE>` | set `KEY=VALUE` in the app's environment; repeatable |
| `--json` | print the result as JSON on stdout instead of the UDID |
| `--events` | print progress as NDJSON events on stderr instead of lines |

**The config.** A JSON file the caller keeps beside its own settings; `pfxrun sim` reads these keys and ignores every other one, so the same file can carry the caller's own:

```json
{
  "bundle_id": "com.example.acme",
  "app": { "repository": "example/acme", "release": "latest", "asset": "Acme.app.tar.gz" },
  "build": { "project": "Acme.xcodeproj", "scheme": "App", "derived_data": "DerivedData", "destination": "generic/platform=iOS Simulator" },
  "simulator": { "name": "Acme live", "min_ios": 17, "disabled_services": ["com.example.indexer"] },
  "storekit": "Products.storekit"
}
```

| Key | Needed | Meaning |
|---|---|---|
| `bundle_id` | always | the app's bundle id |
| `app.repository`, `app.release`, `app.asset` | without `--build` | the GitHub release asset (a `.tar.gz` of the `.app`) the app is downloaded from, through `gh` |
| `build.project`, `build.scheme` | with `--build` | what `xcodebuild` builds, in the Debug configuration; `project` is relative to the checkout |
| `build.derived_data` | with `--build` | the products folder in the checkout the built app lands in; git has to ignore it |
| `build.destination` | no | `xcodebuild`'s `-destination`; without it, the simulator the run picked |
| `simulator.name` | always | the base of every simulator name (below) |
| `simulator.min_ios` | always | the oldest iOS the app runs on |
| `simulator.disabled_services` | no | launchd services the app does not need, kept disabled on its simulators |
| `storekit` | no | a StoreKit configuration inside the `.app`, put where StoreKit's test session reads it, so the first launch already buys locally |

A config that does not fit is refused before any command runs, with every key that is missing or of the wrong type.

**What a run does**, in order:

1. **Finds the simulator.** The newest available iOS runtime from `min_ios` with the newest iPhone Pro on it. A simulator of the run's name on that runtime is reused as it is; a new one is a clone of the app's template (below). If the clone fails, the simulator is created plain and a note says why.
2. **Gets the app.** Without `--build`, from the release: `gh release view` names the asset's digest (or, for an asset without one, its upload time), the app is downloaded and unpacked only when that changed, and kept in the cache. With `--build`, it is built in one of the repository's build slots, in-process, exactly as `pfxrun build --products <derived_data> -- xcodebuild …` would; the build's output goes to `<derived_data>/xcodebuild.log`, and a failed build ends the run with the log's error lines.
3. **Boots** the simulator and, unless it came from `--udid`, makes its disabled services match `disabled_services`: disables and enables what differs and reboots it once. A simulator that forgets them across the reboot gets a note, and the run goes on.
4. **Installs** the app: places the StoreKit configuration, uninstalls first with `--fresh` (waiting up to 10 s for StoreKit to drop the old configuration, then placing it again), stops a running copy, installs, and waits until simctl lists the app.
5. **Answers privacy prompts.** `tracking` is written into the simulator's TCC database while it is shut down, then the simulator boots and the answer is read back; nothing reboots when the database already holds the answer. Every other service goes through `simctl privacy`.
6. **Writes the preferences** with `--defaults`: one `defaults export`, one `defaults import` of only the keys whose value differs, a `defaults delete` for each `null` key the preferences hold, and an export to confirm. Keys the file does not name stay as the app left them. Preferences that do not read back are written again, with a note, for up to 30 s, and then the run fails without launching.
7. **Launches** the app, with the simulator platform's frameworks on its framework path and `--launch-env` added to its environment, retrying for up to 60 s while a just-booted simulator refuses.

**Names.** Every simulator name comes from `simulator.name`, so the same config always finds the same simulators:

| Run | Simulator |
|---|---|
| without `--build` | `Acme live` |
| `--build` on branch `feature/acme-12` | `Acme live feature-acme-12` (every `/` becomes `-`) |
| `--instance B` without `--build` | `Acme live: B` |
| `--instance B` with `--build` | `Acme live feature-acme-12 B` |
| the template | `Acme live: template` |

A run with `--build` also deletes the simulators of branches that are gone: a shut-down simulator named after a branch no longer in `git for-each-ref refs/heads`, or that branch's `--instance` one. It never deletes a booted simulator, the app's own, an instance without a branch or the template, and when git lists no branch it deletes nothing. `--udid` and `--instance` together are refused.

**The template.** A simulator made once, on the runtime and device type a run picks, booted once to disable `disabled_services` and shut down; every new simulator is a clone of it, so it boots with the services already off. A template on another runtime or device type, or whose services no longer match the config, is deleted and made again. Runs that need it take `simulator-template.lock` in the cache, so two of them never make it twice.

**Cache and locks**, in `~/Library/Caches/pfxrun/`:

| Path | What |
|---|---|
| `<asset>/` and `<asset>.asset` | the unpacked release app and the digest or upload time it was downloaded at (`<asset>` without `.app.tar.gz`) |
| `simulator-template.lock` | held while a run looks for, makes or clones the template |
| `products-<hash>.lock` | one per `derived_data` folder, held from the build until its app is installed, so no other run rebuilds it under the install |
| `<udid>.preferences.plist` | the preferences being imported; deleted right after |

A run that waits for a lock, a build slot or a build permit says so: a `pfxrun:` line, or a `wait_*` step in `--events`.

**Output.** Without `--json`, stdout is the simulator's UDID and nothing else. With `--json`, it is one object; every key is always there, `null` when it does not apply:

```json
{
  "udid": "A1B2C3D4-0000-1111-2222-333344445555",
  "simulator": "Acme live feature-acme-12",
  "bundle_id": "com.example.acme",
  "app": "/Users/me/src/app/DerivedData/Build/Products/Debug-iphonesimulator/Acme.app",
  "source": { "kind": "build", "commit": "3f2c1a9e5d7b40c2a1f8e6d9c0b3a2f1e4d5c6b7", "repository": null, "release": null, "asset": null, "version": null },
  "fresh": false,
  "pid": 4242,
  "seconds": 63.2,
  "steps": [ { "step": "simulator", "seconds": 0.4 }, { "step": "build", "seconds": 48.9 }, { "step": "boot", "seconds": 3.1 } ]
}
```

`source.kind` is `build` (with the checkout's `commit`) or `release` (with `repository`, `release`, `asset` and the `version` it was downloaded at). `fresh` is true when the app started with no data: a new simulator, `--fresh`, or an app that was not installed. `pid` is what `simctl launch` printed, or `null`. `steps` are the steps that ran, in order, with their seconds.

**Events.** With `--events`, every stderr line is one JSON object:

- `{"event": "start", "step", "label", "values", "watch"}` as a step starts. `label` is the human line, `values` the step's facts (the simulator, the asset, the build folder), and `watch` is `null` or, for a download, `{"path", "total_bytes"}`, the file to watch for progress.
- `{"event": "done" | "failed", "step", "seconds"}` as it ends.
- `{"event": "note", "step", "note", "message", "values"}` for something that happened and did not stop the run; `step` is the step it happened in, or `null`.
- `{"event": "error", "code", "message"}` last, when the run fails.

Steps: `simulator`, `wait_template`, `template`, `template_shutdown`, `clone`, `release`, `download`, `unpack`, `wait_products`, `wait_slot`, `wait_permit`, `build`, `boot`, `services`, `services_reboot`, `install`, `privacy`, `tracking_reboot`, `defaults`, `launch`. Notes: `leftover_deleted`, `leftover_kept` (a gone branch's simulator simctl would not delete), `clone_failed`, `services_differ`, `defaults_retry`, `storekit_kept`, `build` (the build slot's own lines).

**Exit codes.** 0 once the app is launched. A failure prints its reason on stderr (`✗ …`, or the `error` event), and with `--json` also `{"error": {"code", "message", "choices"}}` on stdout:

| Code | `error.code` | Meaning |
|---|---|---|
| `101` | `usage_error` | a flag pfxrun sim does not take, a missing `--config`, a wrong `--instance`, `--instance` with `--udid`, `--checkout` or `--build-setting` without `--build`, no `HOME` |
| `102` | `not_a_repository` | `--build` outside a git checkout |
| `103` | `tool_missing` | `xcrun`, `gh`, `git`, `tar`, `plutil` or `sqlite3` could not be started |
| `110` | `slots_busy` | `--build`: every build slot, or every build permit, stayed busy |
| `114` | `sync_failed` | `--build`: the build slot could not be taken or mirrored |
| `115` | `products_failed` | `--build`: the build succeeded, but its products could not be cloned into `derived_data` |
| `116` | `config_invalid`, `defaults_invalid` | the config or the defaults file does not fit, or the checkout has no `build.project` |
| `117` | `no_simulator` | no iOS runtime from `min_ios` with an iPhone Pro, or no simulator with the `--udid` |
| `118` | `simulator_failed` | simctl could not list, create, boot or shut down the simulator |
| `119` | `release_failed` | the release, its asset or its download (`gh` signed out, say) |
| `120` | `build_failed` | the build failed, or left no app with the bundle id |
| `121` | `install_failed` | the app did not install, or simctl never listed it |
| `122` | `storekit_failed` | the `.app` has no `storekit` file, or the simulator has no StoreKit app group |
| `123` | `privacy_failed` | `simctl privacy` failed, or the tracking answer did not survive the reboot |
| `124` | `defaults_failed` | the preferences did not hold what was written within 30 s |
| `125` | `launch_failed` | the app did not launch within 60 s |

**What stays with the caller.** Which preferences the app needs and their values, which privacy answers (a caller that wants a clean slate passes the `reset`s itself), the launch environment, build settings, and anything that waits for the app to be ready: `pfxrun sim` returns once `simctl launch` does. It also does not pick ports or summarise the app's state.

### JSON and refusals

Under `--json` stdout carries only the JSON, and pfxrun's other lines go to stderr. Every key is always present, with `null` for what is absent. A refusal prints `{"error": {"code", "message", "choices"}}` on stdout and exits 1; `choices` is `null` or `{"flag", "options": [{"value", "label"}…]}`, the values a caller can re-run with. Codes: `not_a_repository`, `confirmation_required`, `target_missing`, `slot_not_found`, `target_not_found`. `pfxrun sim` prints the same shape but exits with its own codes ([above](#pfxrun-sim)).

## Where the slots live

`~/Library/Developer/pfxrun/slots`, or the folder `PFXRUN_SLOTS` names. Inside it, one folder per repository, `<name>-<hash>`, named after the repository's main checkout (its folder name and the first 8 hex digits of the SHA-256 of its path), so every worktree of a repository finds the same slots and two checkouts with the same folder name share none. `permits/` holds the machine-wide build permits.

## Settings

`~/.config/pfxrun/config.json`, when it exists. There is no command to write it; edit it by hand. Unknown keys are ignored; a file that does not parse makes `pfxrun build` exit `101`.

```json
{ "slots": 3, "slotJobs": 3, "slotWait": 1800 }
```

| Key | Default | Meaning |
|---|---|---|
| `slots` | `3` | Build slots per repository, 1–16; a number outside that is clamped |
| `slotJobs` | `3` | `pfxrun build` commands running at once on the machine, across repositories, 1–32 |
| `slotWait` | `1800` | Seconds `pfxrun build` waits for a slot, and then for a permit, before it exits 110 |

Environment:

| Variable | Effect |
|---|---|
| `PFXRUN_SLOTS` | the slot root, instead of `~/Library/Developer/pfxrun/slots` |
| `PFXRUN_SLOT_DERIVED_DATA` | set by pfxrun for the command it runs in a slot; a `pfxrun build` that sees it runs in place |
| `NO_COLOR` | no colour in pfxrun's own lines |

## Layout

```
src/
  main.zig          usage text, argument parsing, dispatch
  app.zig           the context every command takes: allocator, io, environment, ui
  commands/         one file per subcommand: build.zig, sim.zig, slots.zig
  slot/             the build slots: acquire, args, env, home, lock, orphans,
                    output, products, state, sync
  sim/              the simulator run: config, defaults, devices, json, names,
                    plist, report, services
  config.zig        ~/.config/pfxrun/config.json
  disk.zig exec.zig git.zig refusal.zig ui.zig
```

## License

MIT — see [LICENSE](LICENSE).
