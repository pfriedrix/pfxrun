# pfxrun

[![License: MIT](https://img.shields.io/badge/license-MIT-blue.svg)](LICENSE)
[![Zig](https://img.shields.io/badge/zig-0.17.1-orange.svg)](#build)

**A fresh git worktree builds a 4,000-file iOS app with nothing to compile, and has the app running on a simulator of its own in 50 s instead of 4 minutes.** The numbers are in [What it saves](#what-it-saves).

pfxrun runs Xcode and SwiftPM builds in warm build slots: folders that never move, a few per repository, so a build from a fresh git worktree is as incremental as one from the checkout it came from.

```
$ cd /Users/me/src/app.worktrees/fix-login
$ pfxrun build -- xcodebuild -project Acme.xcodeproj -scheme App -destination 'generic/platform=iOS Simulator' build
pfxrun: slot 1: synced 3 changed files in 148ms
** BUILD SUCCEEDED **
pfxrun: slot 1: xcodebuild exited 0 after 22.2s
```

`pfxrun sim` then gets the app onto its own iOS simulator and launches it: a simulator per branch, cloned from a slimmed template, with the released app, a build from a slot or an `.app` you already have, and the privacy answers and preferences a caller asks for.

`pfxrun prepare` and `pfxrun forget` look after a worktree's Xcode state at both ends of its life: a new worktree gets the main checkout's resolved Swift packages as an APFS clone, and a worktree on its way out takes its DerivedData and its branch's simulators with it.

A single small binary with no runtime, for macOS. It shells out to `git` and `du`, `pfxrun sim` to `xcrun`, `tar`, `plutil` and `sqlite3` (and `gh` for an app from a GitHub release), and `pfxrun prepare` and `forget` to `defaults`, `plutil` and `xcrun`; everything else is the Zig standard library.

## Is it for you?

pfxrun is for someone who keeps several git worktrees of one Xcode project at once, by hand or because coding agents work in parallel, and wants each of them to build and run like the main checkout does.

| You | What helps |
|---|---|
| build from the terminal, a script, a git hook or a coding agent | [`pfxrun build`](#pfxrun-build): a warm build from any worktree |
| use a tool that runs plain `xcodebuild` (an editor extension, fastlane) | [`pfxrun xcodebuild`](#pfxrun-xcodebuild-and-the-shim) through the shim, which you turn on yourself |
| build from the Xcode window | [`pfxrun prepare`](#pfxrun-prepare) and [`pfxrun forget`](#pfxrun-forget): a new worktree's packages in a second, the gigabytes back when it goes. The Xcode window itself never builds in a slot |
| run the app on a simulator from a script, a test runner or an agent | [`pfxrun sim`](#pfxrun-sim): a simulator per branch, with the app from a release, a file or a build |
| work in one checkout, without worktrees | nothing here: Xcode's own incremental build already serves one checkout |

It needs a Mac with Apple Silicon, Xcode and git. A slot costs disk: see [What it costs](#what-it-costs).

## Install

With Homebrew:

```sh
brew install pfriedrix/tap/pfxrun
```

Or without it:

```sh
curl -fsSL https://raw.githubusercontent.com/pfriedrix/pfxrun/master/install.sh | bash
```

- `install.sh` puts the binary into `~/.local/libexec/pfxrun`, links `~/bin/pfxrun` to it, and adds `~/bin` to `PATH` if it is not there yet. It checks the download against the release's SHA-256 first and installs nothing when they differ.
- Running it again updates; `brew upgrade pfxrun` does the same for Homebrew.
- `| bash -s -- v0.2.0` installs that version, and `| bash -s -- --edge` the latest build of `master`.
- When another `pfxrun` comes earlier on `PATH` (Homebrew's, or a checkout's `zig-out`), the script names it and leaves it alone, and that one keeps answering until it goes.
- Releases are built for Apple Silicon on macOS 15 and run on that macOS or later. macOS 26 is the last release for Intel Macs, so there is no Intel binary; on one, [build from source](#build).
- Download with `curl` or Homebrew, not a browser: a browser marks the file as quarantined, and macOS will not run an unsigned binary marked so.

## Quick start

From a repository with an Xcode project, scheme `App`:

```sh
cd /Users/me/src/app
git worktree add ../app.worktrees/fix-login -b fix-login
pfxrun prepare ../app.worktrees/fix-login       # Swift packages cloned from this checkout

cd ../app.worktrees/fix-login
pfxrun build -- xcodebuild -scheme App -destination 'generic/platform=iOS Simulator' build
# edit, build again: only what changed compiles

cd /Users/me/src/app
pfxrun forget ../app.worktrees/fix-login --yes  # its DerivedData and simulators
git worktree remove ../app.worktrees/fix-login
```

The first `pfxrun build` in a repository fills slot 1 the way any first build does; from then on every worktree of the repository starts warm. To see the app as well, write [a config](#pfxrun-sim) and run `pfxrun sim --config acme.json --build`.

## Use it from

- **A Makefile or justfile**, so everyone runs the same command:

  ```make
  build:
  	pfxrun build -- xcodebuild -scheme App -destination 'generic/platform=iOS Simulator' build
  test:
  	pfxrun build -- xcodebuild -scheme App -destination 'platform=iOS Simulator,name=iPhone 17 Pro' test
  ```

- **A git hook**, where a cold build would make every commit wait. In `.git/hooks/pre-commit`:

  ```sh
  pfxrun build -- swift build --package-path Packages/Core
  ```

- **A coding agent**, with a line in its instructions (`CLAUDE.md`, `AGENTS.md`):

  > Build and test with `pfxrun build -- xcodebuild …`, never plain `xcodebuild`, and pass no `-derivedDataPath`: the slot keeps its own. To see the app, run `pfxrun sim --config acme.json --build`.

- **A VS Code task** in `.vscode/tasks.json`:

  ```json
  { "label": "Build (warm)", "type": "shell", "command": "pfxrun build -- xcodebuild -scheme App -destination 'generic/platform=iOS Simulator' build", "problemMatcher": [] }
  ```

- **A tool that runs `xcodebuild` itself** (an editor extension, fastlane): put [the shim](#pfxrun-xcodebuild-and-the-shim) first on that tool's `PATH`.

## What it saves

Measured in December 2026 on an Apple Silicon Mac, with an iOS app of about 4,000 Swift files in a few dozen Swift packages, built in a git worktree per task.

### Builds

| Build | Without pfxrun | With pfxrun |
|---|---|---|
| The app, first build in a fresh worktree | cold: all 3,963 Swift files compile | warm slot: 0 files compile |
| One package for macOS, the first build in a fresh worktree (a commit hook) | 60 s (median) | 6 s |
| The app with nothing changed | | 22–26 s, all of it plists, copies, signing and a script phase |

A slot never moves, so its build records stay valid from one worktree to the next: pfxrun copies in only the files whose content differs and points the output back at the worktree.

### Simulators

End to end, from the command until the app answered its first request:

| Run | Before | With `pfxrun sim` |
|---|---|---|
| A branch's first `--build` run | 252 s | 50 s: clone 3, build 22, boot 2, install 13, preferences 1 |
| A later `--build` run | 71 s | 32 s |
| The released app, on a new simulator | | 29–33 s: clone 4, download 7, install 16, preferences 2 |
| The released app, on the same simulator again | | 5–7 s |
| The template, once per Mac and runtime | | about 2 minutes |

Before, every branch got a simulator created from scratch, which booted cold in about 25 s with every system service running, and its app built in the worktree's own build data. A clone of the template boots in 2–4 s with 128 unneeded services already off, and the build runs in a warm slot whose products are cloned into the worktree.

### Worktrees

- `pfxrun prepare` readies a fresh worktree in 1.3–1.7 s: the resolved Swift packages come over as an APFS clone, with nothing to download.
- `pfxrun forget` gave back 9.6 GB for one finished worktree in about 10 s: 7.5 GB of DerivedData and a 2.1 GB simulator.

### What it costs

- **Disk.** A slot is a checkout of the repository plus its own build data, so it takes about what a worktree's DerivedData takes, and more when the project turns on Xcode's compilation cache. On the app above a slot held about 30 GB, half of it that cache, before the slots shared one. The repository's slots now share [one compilation cache](#pfxrun-build). A slot is made only when builds overlap, so builds one at a time use one slot; `slots` in [the settings](#settings) caps them, `{"slots": 1}` on a small disk. `pfxrun slots --size` says what they take, and `pfxrun slots remove` and `pfxrun slots remove --orphans` give it back. Without pfxrun, every worktree that builds grows a DerivedData of its own; with it, the slots stay as many however many worktrees there are.
- **A slot is tied to its path.** Build records name absolute paths, so a slot moved to another folder rebuilds most of the project once.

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

`.github/workflows/ci.yml` runs the tests and the build on every pull request into `master`. It pins the Zig version and the runner image on purpose, so the gate only goes red because of a change in this repository; both pins are one-line bumps, and the Zig pin has to match this section. On a push to `master`, once both pass, it also makes the release build (`ReleaseFast`, for the M1 baseline CPU, with the commit in `--version`) and publishes it to the `latest` prerelease (`install.sh --edge`). When the version in `build.zig.zon` has no `v<version>` release yet, the same push publishes it as the stable release and updates the formula in [pfriedrix/homebrew-tap](https://github.com/pfriedrix/homebrew-tap): bumping the version in a merged pull request is what releases it.

## Usage

```
pfxrun build [--products <dir>] -- <command>...
pfxrun sim --config <file> [--build | --app <path>] [--fresh] [--instance <label> | --udid <udid>] [--defaults <file>] [--privacy <service>=<answer>]... [--json] [--events]
pfxrun slots [--size] [--json]
pfxrun slots remove <n>...|--all [--dry-run|-y] [--json]
pfxrun slots orphans [--json]
pfxrun slots remove --orphans [<path>...] [--dry-run|-y] [--json]
pfxrun prepare <worktree> [--json]
pfxrun needs [add|remove|set <capability>...|clear] [--checkout <dir>] [--json]
pfxrun forget <worktree> [--branch <name>] [--dry-run|-y] [--json]
pfxrun forget --orphans [<path>|<udid>...] [--dry-run|-y] [--json]
pfxrun xcodebuild <argument>...
pfxrun shim install|remove [--dir <dir>] [--json]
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

**One compilation cache per repository.** An `xcodebuild` in a slot also gets `COMPILATION_CACHE_CAS_PATH` pointed at `CompilationCache.noindex` beside the repository's slots, unless the command names its own. For a project that turns on Xcode's compilation caching (`COMPILATION_CACHE_ENABLE_CACHING`), every slot then reads and writes one cache instead of keeping its own: a slot's first build replays what another slot already compiled, and the cache is held once rather than once per slot. Measured on a public Swift package built at two paths with caching on: the second build took 14 s instead of 32 s, and the two builds took 12% less disk together. Two builds at once write into it safely. A project without caching ignores the setting.

**Builds inside a build.** A `pfxrun build` started by a command already running in a slot (it sees `PFXRUN_SLOT_DERIVED_DATA`), or started from a folder inside the slot root, runs in place, in that slot, instead of taking a second one, and an `xcodebuild` it runs gets that slot's `-derivedDataPath`. So does a plain `xcodebuild` when [the shim](#pfxrun-xcodebuild-and-the-shim) is on `PATH`; without it, an `xcodebuild` a build script runs is not pfxrun's to see. `xcodebuild -version` and the other calls that need no project run directly, without a slot.

**Waiting.** One command per slot, and `slotJobs` commands at once on the machine across every repository. A waiting build prints who holds each slot, then a line a minute, and gives up after `slotWait` seconds. A slot is taken with `flock`: the lock goes with the process that held it, so a crashed build never leaves one stuck.

**What it does not do.** Files the command writes into the slot's source — an updated `Package.resolved` — are named on stderr, not copied back; the next mirror puts the worktree's version back. Inputs outside the repository (`../Shared`) are not mirrored. The Xcode window does not build in a slot.

**Disk.** About one DerivedData per slot, plus the shared compilation cache, however many worktrees there are. A slot is made only when a build finds every existing one busy, so builds that never overlap use one; `slots` (3 by default) is the most there will be. The checkout in a slot is cheap: unchanged files are never rewritten, and a changed one is an APFS clone. `pfxrun slots --size` says what they take.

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

`pfxrun slots`, `pfxrun prepare` and `pfxrun forget` exit 0, or 1 with the reason on stderr.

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
      "used_at": 1767225000,
      "bytes": null
    }
  ],
  "cache": "/Users/me/Library/Developer/pfxrun/slots/app-1a2b3c4d/CompilationCache.noindex",
  "cache_bytes": null,
  "total_bytes": null
}
```

`cache` is the repository's [shared compilation cache](#pfxrun-build), or `null` while no build has made one.

`--size` measures each slot and the shared cache with one `du`, and adds a total. It is not the default because it takes seconds per slot of a large app. In the JSON it fills `bytes`, `cache_bytes` and `total_bytes`, which stay `null` without it:

```
$ pfxrun slots --size
slot 1  14.2 GB  free  last built /Users/me/src/app.worktrees/fix-login at 3f2c1a9e, 2m ago
slot 2  13.8 GB  free  last built /Users/me/src/app at 9b1e7c20, 4h ago
shared compilation cache  11.6 GB
39.6 GB in 2 slots and their shared compilation cache.
```

`pfxrun slots remove <n>…` removes the numbered slots, `--all` every slot of the repository and their shared compilation cache. Nothing goes without `--yes`; `--dry-run` says which would. A slot a build holds is left alone and named, and then the cache stays too. `--json` answers `{"dry_run", "removed": [n…], "busy": [n…], "cache_removed"}`.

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

Gets an app onto an iOS simulator and launches it, the same way every time: the app's own simulator, slimmed and reused, the released app, one built from the checkout or one the caller already has, the privacy answers and preferences the caller asks for. It is the mechanics only. What the app should hold (which preferences, which answers) is the caller's to decide; a caller that waits for the app itself (a test runner, an agent, a script polling a port) starts once `pfxrun sim` returns.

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
pfxrun sim --config <file> [--build [--checkout <dir>] [--build-setting <NAME=VALUE>]... | --app <path>] [--fresh]
           [--instance <label> | --udid <udid>] [--defaults <file>] [--privacy <service>=<grant|revoke|reset>]...
           [--launch-env <KEY=VALUE>]... [--json] [--events]
```

| Flag | Meaning |
|---|---|
| `--config <file>` | the app's config (below); required |
| `--build` | build the app from the checkout in a build slot instead of downloading its release, and run it on the branch's own simulator with what [`pfxrun needs`](#pfxrun-needs) lists turned on |
| `--app <path>` | install this app instead of downloading its release: a `.app` folder, or a `.zip`, `.tar.gz` or `.tgz` with the `.app` at its top level; relative to the current folder. Not with `--build` |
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
  "simulator": { "name": "Acme live", "min_ios": 17, "without": "all", "disabled_services": ["com.example.indexer"] },
  "storekit": "Products.storekit"
}
```

| Key | Needed | Meaning |
|---|---|---|
| `bundle_id` | always | the app's bundle id |
| `app.repository`, `app.release`, `app.asset` | without `--build` or `--app` | the GitHub release asset the app is downloaded from, through `gh`: a `.tar.gz`, `.tgz` or `.zip` with the `.app` at its top level (macOS's `tar` reads all three) |
| `build.project` or `build.workspace` | with `--build`, exactly one | what `xcodebuild` builds, passed as `-project` or `-workspace`; relative to the checkout, or absolute |
| `build.scheme` | with `--build` | the scheme `xcodebuild` builds |
| `build.configuration` | no | the build configuration; default `Debug`. The app is taken from `Build/Products/<configuration>-iphonesimulator` |
| `build.derived_data` | with `--build` | the products folder the built app lands in, relative to the checkout or absolute; inside the checkout, git has to ignore it |
| `build.destination` | no | `xcodebuild`'s `-destination`; without it, the simulator the run picked |
| `simulator.name` | always | the base of every simulator name (below) |
| `simulator.min_ios` | always | the oldest iOS the app runs on |
| `simulator.device` | no | a device type by its exact simctl name (`xcrun simctl list devicetypes`), such as `iPad Air 11-inch (M3)` or `iPhone 17`; without it, the newest iPhone Pro |
| `simulator.runtime` | no | an iOS version such as `26` or `26.2`, matched against the runtime's version up to a dot: `26` takes `26.0` and `26.2`, and `26.2` never takes `26.20`; without it, any from `min_ios` |
| `simulator.without` | no | the [capabilities](#pfxrun-needs) the app's simulators run without, as a list (`["siri", "health", "games"]`) or `"all"` for every one; a word that is not a capability is refused |
| `simulator.disabled_services` | no | launchd services by their own name, for one no capability covers; kept disabled beside `without`'s |
| `storekit` | no | a StoreKit configuration inside the `.app`, put where StoreKit's test session reads it, so the first launch already buys locally |

A config that does not fit is refused before any command runs, with every key that is missing or of the wrong type, a build that names both `project` and `workspace` or neither, and a `simulator.runtime` that is not an iOS version or is older than `min_ios`. With `--app`, neither `app` nor `build` is needed.

**What a run does**, in order:

1. **Finds the simulator.** The newest available iOS runtime from `min_ios` with the newest iPhone Pro on it, or with `simulator.device` when the config names one; with `simulator.runtime`, only a runtime of that version counts. A simulator of the run's name on that runtime and of that device type is reused as it is. One of the run's name on that runtime but of another device type is shut down, deleted and made again, with a `device_changed` note. A new one is a clone of the app's template (below). If the clone fails, the simulator is created plain and a note says why.
2. **Gets the app.** Without `--build` or `--app`, from the release: `gh release view` names the asset's digest (or, for an asset without one, its upload time), the app is downloaded and unpacked only when that changed, and kept in the cache. With `--app`, from the path given, before any simulator is touched: a `.app` folder is installed where it is; an archive is unpacked into the cache, again only when its size or modification time changed, and the `.app` at its top level whose `CFBundleIdentifier` is `bundle_id` is installed. A `.app` folder with another bundle id is refused. With `--build`, it is built in one of the repository's build slots, in-process, exactly as `pfxrun build --products <derived_data> -- xcodebuild …` would; the build's output goes to `<derived_data>/xcodebuild.log`, and a failed build ends the run with the log's error lines.
3. **Boots** the simulator and, unless it came from `--udid`, makes its disabled services match the base, the services of `without` and `disabled_services`, less what the worktree [needs](#pfxrun-needs) on a `--build` run: disables and enables what differs and reboots it once. A simulator that forgets them across the reboot gets a note, and the run goes on.
4. **Installs** the app: places the StoreKit configuration, uninstalls first with `--fresh` (waiting up to 10 s for StoreKit to drop the old configuration, then placing it again), stops a running copy, installs, and waits until simctl lists the app.
5. **Answers privacy prompts.** `tracking` is written into the simulator's TCC database while it is shut down, then the simulator boots and the answer is read back; nothing reboots when the database already holds the answer. Every other service goes through `simctl privacy`.
6. **Writes the preferences** with `--defaults`: one `defaults export`, one `defaults import` of only the keys whose value differs, a `defaults delete` for each `null` key the preferences hold, and an export to confirm. Keys the file does not name stay as the app left them. Preferences that do not read back are written again, with a note, for up to 30 s, and then the run fails without launching.
7. **Launches** the app, with the simulator platform's frameworks on its framework path and `--launch-env` added to its environment, retrying for up to 60 s while a just-booted simulator refuses.

**Names.** Every simulator name comes from `simulator.name`, so the same config always finds the same simulators:

| Run | Simulator |
|---|---|
| without `--build` (the release or `--app`) | `Acme live` |
| `--build` on branch `feature/acme-12` | `Acme live feature-acme-12` (every `/` becomes `-`) |
| `--instance B` without `--build` | `Acme live: B` |
| `--instance B` with `--build` | `Acme live feature-acme-12 B` |
| the template | `Acme live: template` |

A run with `--build` records `simulator.name` under the repository's main checkout (the same record from the checkout and from every worktree of it), which is how [`pfxrun forget`](#pfxrun-forget) later tells this repository's simulators from any other's. It also deletes the simulators of branches that are gone: a shut-down simulator named after a branch no longer in `git for-each-ref refs/heads`, or that branch's `--instance` one. It never deletes a booted simulator, the app's own, an instance without a branch or the template, and when git lists no branch it deletes nothing. `--udid` and `--instance` together are refused.

**The template.** A simulator made once, on the runtime and device type a run picks, booted once to disable the whole base and shut down; every new simulator is a clone of it, so it boots with the services already off. A new branch simulator is handed the base less what its worktree needs before its first boot, so it is not rebooted for them either. A template on another runtime or device type, or whose services no longer match the config, is deleted and made again. Runs that need it take `simulator-template.lock` in the cache, so two of them never make it twice.

**Cache and locks**, in `~/Library/Caches/pfxrun/`:

| Path | What |
|---|---|
| `<asset>/` and `<asset>.asset` | the unpacked release app and the digest or upload time it was downloaded at (`<asset>` without its `.tar.gz`, `.tgz` or `.zip` and its `.app`) |
| `local/<hash>/` and `local/<hash>.stamp` | an archive `--app` named, unpacked, and the `<size>:<modification time>` it was unpacked at (`<hash>` is the first 8 hex digits of the SHA-256 of the archive's absolute path); the archive itself is left where it is |
| `simulator-template.lock` | held while a run looks for, makes or clones the template |
| `products-<hash>.lock` | one per `derived_data` folder, held from the build until its app is installed, so no other run rebuilds it under the install |
| `<udid>.preferences.plist` | the preferences being imported; deleted right after |
| `simulators/<repo>-<hash>.json` | `{"main", "name"}`: a `simulator.name` a `--build` run used in the repository whose main checkout is `main`, one file per pair (`<repo>` is named like the repository's [slot folder](#where-the-slots-live), `<hash>` is the first 8 hex digits of the SHA-256 of the name); what `pfxrun forget` reads |

A run that waits for a lock, a build slot or a build permit says so: a `pfxrun:` line, or a `wait_*` step in `--events`.

**Output.** Without `--json`, stdout is the simulator's UDID and nothing else. With `--json`, it is one object; every key is always there, `null` when it does not apply:

```json
{
  "udid": "A1B2C3D4-0000-1111-2222-333344445555",
  "simulator": "Acme live feature-acme-12",
  "bundle_id": "com.example.acme",
  "app": "/Users/me/src/app/DerivedData/Build/Products/Debug-iphonesimulator/Acme.app",
  "source": { "kind": "build", "commit": "3f2c1a9e5d7b40c2a1f8e6d9c0b3a2f1e4d5c6b7", "repository": null, "release": null, "asset": null, "version": null, "path": null },
  "fresh": false,
  "needs": ["push"],
  "pid": 4242,
  "seconds": 63.2,
  "steps": [ { "step": "simulator", "seconds": 0.4 }, { "step": "build", "seconds": 48.9 }, { "step": "boot", "seconds": 3.1 } ]
}
```

`source.kind` is `build` (with the checkout's `commit`), `release` (with `repository`, `release`, `asset` and the `version` it was downloaded at) or `local` (with `path`, the absolute path `--app` named; `app` is then that `.app` folder, or the `.app` unpacked from that archive). `fresh` is true when the app started with no data: a new simulator, `--fresh`, or an app that was not installed. `needs` is what the worktree's [needs file](#pfxrun-needs) listed on a `--build` run, `[]` when it lists nothing, and `null` on any other run. `pid` is what `simctl launch` printed, or `null`. `steps` are the steps that ran, in order, with their seconds.

**Events.** With `--events`, every stderr line is one JSON object:

- `{"event": "start", "step", "label", "values", "watch"}` as a step starts. `label` is the human line, `values` the step's facts (the simulator, the asset, the build folder), and `watch` is `null` or, for a download, `{"path", "total_bytes"}`, the file to watch for progress.
- `{"event": "done" | "failed", "step", "seconds"}` as it ends.
- `{"event": "note", "step", "note", "message", "values"}` for something that happened and did not stop the run; `step` is the step it happened in, or `null`.
- `{"event": "error", "code", "message"}` last, when the run fails.

Steps: `simulator`, `wait_template`, `template`, `template_shutdown`, `clone`, `release`, `download`, `unpack` (the release's asset, or an archive `--app` named, which comes before `simulator`), `wait_products`, `wait_slot`, `wait_permit`, `build`, `boot`, `services`, `services_reboot`, `install`, `privacy`, `tracking_reboot`, `defaults`, `launch`. Notes: `leftover_deleted`, `leftover_kept` (a gone branch's simulator simctl would not delete), `clone_failed`, `device_changed` (a simulator of the run's name and runtime but another device type was deleted, to be made again; `values` are `simulator`, `udid`, `from` and `to`, the old and new device type identifiers), `services_differ`, `defaults_retry`, `storekit_kept`, `build` (the build slot's own lines).

**Exit codes.** 0 once the app is launched. A failure prints its reason on stderr (`✗ …`, or the `error` event), and with `--json` also `{"error": {"code", "message", "choices"}}` on stdout:

| Code | `error.code` | Meaning |
|---|---|---|
| `101` | `usage_error` | a flag pfxrun sim does not take, a missing `--config`, a wrong `--instance`, `--instance` with `--udid`, `--app` with `--build`, `--checkout` or `--build-setting` without `--build`, no `HOME` |
| `102` | `not_a_repository` | `--build` outside a git checkout |
| `103` | `tool_missing` | `xcrun`, `gh`, `git`, `tar`, `plutil`, `sqlite3` or `xcodebuild` could not be started |
| `110` | `slots_busy` | `--build`: every build slot, or every build permit, stayed busy |
| `114` | `sync_failed` | `--build`: the build slot could not be taken or mirrored |
| `115` | `products_failed` | `--build`: the build succeeded, but its products could not be cloned into `derived_data` |
| `116` | `config_invalid`, `defaults_invalid`, `app_invalid`, `needs_invalid` | the config or the defaults file does not fit, or the checkout has no `build.project` or `build.workspace`; or (`needs_invalid`) the worktree's needs file names a word that is not a capability or a service name; or (`app_invalid`) `--app` names nothing, something that is neither a `.app` folder nor a `.zip`, `.tar.gz` or `.tgz`, an app with another bundle id, or an archive that does not unpack or holds no app with the bundle id at its top level |
| `117` | `no_simulator` | no iOS runtime from `min_ios` (of the `simulator.runtime` version, when set) with an iPhone Pro (or with the `simulator.device`, when set), or no simulator with the `--udid` |
| `118` | `simulator_failed` | simctl could not list, create, boot, shut down or delete the simulator |
| `119` | `release_failed` | the release, its asset or its download (`gh` signed out, say) |
| `120` | `build_failed` | the build failed, or left no app with the bundle id |
| `121` | `install_failed` | the app did not install, or simctl never listed it |
| `122` | `storekit_failed` | the `.app` has no `storekit` file, or the simulator has no StoreKit app group |
| `123` | `privacy_failed` | `simctl privacy` failed, or the tracking answer did not survive the reboot |
| `124` | `defaults_failed` | the preferences did not hold what was written within 30 s |
| `125` | `launch_failed` | the app did not launch within 60 s |

**What stays with the caller.** Which preferences the app needs and their values, which privacy answers (a caller that wants a clean slate passes the `reset`s itself), the launch environment, build settings, and anything that waits for the app to be ready: `pfxrun sim` returns once `simctl launch` does. It also does not pick ports or summarise the app's state.

### `pfxrun needs`

Says what one task needs back on its simulator. The app's config turns a base of system services off once for every run (`simulator.without`); a task that works on push, location or Sign in with Apple turns back on only what it uses, in its own worktree, and every other task keeps the slim simulator.

```
$ pfxrun needs add push location
✓ /Users/me/src/app.worktrees/fix-login needs back: push, location. The next `pfxrun sim --build` from it turns them on.
```

```
pfxrun needs [add|remove|set <capability>...|clear] [--checkout <dir>] [--json]
```

| Form | What it does |
|---|---|
| `pfxrun needs` | lists the worktree's needs and every capability, with what it brings back |
| `add <word>...` | adds capabilities or service names to the needs, each once |
| `remove <word>...` | takes them away; a word that was not listed is a warning |
| `set <word>...` | replaces the needs with these |
| `clear` | empties them, and the simulator runs with the whole base again |
| `--checkout <dir>` | the worktree; default: the git checkout around the current folder |
| `--json` | print `{"worktree", "file", "needs", "capabilities": [{"name", "about", "services"}]}` |

The needs live in `.pfxrun/needs` at the worktree's root, one word per line, `#` for a comment, beside a `.pfxrun/.gitignore` of `*`: git never sees the folder, so no task's needs reach a commit, and `pfxrun build` does not mirror it into a slot. A word is a capability below or a launchd service by its own name (it has a dot, `com.apple.apsd`). Any other word is refused, with every capability listed, by `pfxrun needs` with exit 1 and by `pfxrun sim --build` with 116 (`needs_invalid`) before it touches a simulator.

**Only `--build` reads them.** A `--build` run has a simulator of its own, named after the branch, so its needs change no one else's. A run of the release, of `--app` or of `--udid` shares the app's simulator and keeps the base. A new branch simulator starts with the base less the needs, so its first run reboots nothing; changing the needs later costs that simulator one reboot on its next run.

**For an agent.** Before working on a task that uses a capability, add it, then run as usual:

```bash
pfxrun needs add push
pfxrun sim --config acme.json --build --json
```

| Capability | What it brings back |
|---|---|
| `push` | remote notifications from APNs |
| `location` | Core Location, `simctl location`, significant places |
| `icloud` | CloudKit, iCloud Drive, key-value store, iCloud Keychain, shared photo streams |
| `apple-id` | an Apple Account on the device, Sign in with Apple, setup and follow-up prompts |
| `siri` | Siri, dictation and spoken voices |
| `shortcuts` | App Intents, App Shortcuts and the Shortcuts actions |
| `intelligence` | Apple Intelligence, Foundation Models, Image Playground, on-device language and ML models |
| `spotlight` | Spotlight and Core Spotlight indexing, Siri Suggestions, people and usage signals |
| `health` | HealthKit and Fitness |
| `home` | HomeKit |
| `maps` | the Maps app's sync, push and destinations; MapKit itself keeps working |
| `calls` | CallKit, FaceTime, Messages and shared Focus status |
| `screen-time` | Screen Time, Family Controls, Managed Settings, Device Activity |
| `wallet` | Apple Pay, Wallet passes, FinanceKit, identity in Wallet |
| `games` | Game Center, game controllers and saved games |
| `ads` | SKAdNetwork, AdAttributionKit and promoted content |
| `device-check` | DeviceCheck and App Attest |
| `watch` | a paired Apple Watch and WatchConnectivity |
| `weather` | WeatherKit and the weather widgets |
| `photo-analysis` | the Photos app's scene and face analysis; picking and saving photos keep working |
| `music` | MusicKit and ShazamKit |
| `system-assets` | downloads of system assets: languages for Translation, voices, fonts, models |
| `system-apps` | the system's own apps and reporting: News, Tips, Mail, Find My, CarPlay, feedback, diagnostics |

`pfxrun needs --json` names every service of each. Every name was checked against the launchd services of the iOS 27.2 runtime. No capability holds a service every app relies on (SpringBoard, backboardd, runningboardd, assetsd, tccd, lsd, cfprefsd, nsurlsessiond, usernotificationsd, containermanagerd, installd, chronod, splashboard), nor two that look optional and are not: with `nanoregistryd` off the simulator never finishes booting, and with `sleepd` off SpringBoard keeps a core busy.

**What `"without": "all"` saves.** Measured on iOS 27.2 over the first minute after boot: 86 processes, against 117 with a hand-picked list of 128 services and 220 with none; about 25% less CPU than the former and 57% less than the latter; and a boot of about 2 s. A capability's group is a judgement from the services' names and what they do, and not every group was tried against its feature: when a feature behaves oddly on the slim simulator, add its capability, or the service by name, and run again.

### `pfxrun prepare`

Gets a new worktree ready for Xcode and `xcodebuild`, so neither resolves its Swift packages again. Run it once the worktree exists; running it again changes nothing.

```
$ pfxrun prepare /Users/me/src/app.worktrees/fix-login
✓ Copied Xcode's workspace settings from the main checkout
✓ Seeded Swift packages for Xcode and xcodebuild from the main checkout — an APFS clone, nothing to download
```

1. **Settings.** When the main checkout keeps its DerivedData workspace-relative (Xcode → Settings → Locations → Relative), that setting (`xcuserdata/<user>.xcuserdatad/WorkspaceSettings.xcsettings`) is copied into the worktree, so the worktree builds inside itself too. A worktree that already has its own settings keeps them, and any other setting is not copied: the worktree then builds in Xcode's DerivedData root.
2. **Donor.** The resolved packages come from a checkout of the same repository that has them, the main checkout first; a slot's checkout is never one. With none, prepare says so and does nothing else.
3. **Seed.** The donor's `SourcePackages` is cloned (APFS `clonefile`) into the folder Xcode will use for the worktree, `<DerivedData root>/<name>-<hash>` named the way Xcode names it, or `<relative root>/<name>` for a workspace-relative one, and the paths in its `workspace-state.json` are rewritten to the worktree's. When the relative root lies inside the worktree, `xcodebuild`'s own `<root>/SourcePackages` is seeded too. A folder that already holds packages is left as it is (`exists`).

A worktree without an Xcode project or workspace, or with only a `Package.swift`, is left alone. A seed that fails is a warning, never a failure: Xcode then resolves the packages itself.

`--json` prints:

```json
{
  "worktree": "/Users/me/src/app.worktrees/fix-login",
  "workspace": "/Users/me/src/app.worktrees/fix-login/Acme.xcodeproj",
  "settings": { "outcome": "copied", "error": null },
  "donor": { "checkout": "/Users/me/src/app", "main": true, "path": "/Users/me/src/app/DerivedData/Acme" },
  "xcode": { "path": "/Users/me/src/app.worktrees/fix-login/DerivedData/Acme/SourcePackages", "from": "/Users/me/src/app/DerivedData/Acme/SourcePackages", "outcome": "seeded", "error": null },
  "xcodebuild": { "path": "/Users/me/src/app.worktrees/fix-login/DerivedData/SourcePackages", "from": "/Users/me/src/app/DerivedData/SourcePackages", "outcome": "seeded", "error": null }
}
```

- `workspace` is the project or workspace found (up to 4 folders deep, a workspace before a project beside it), or `null` when there is none and nothing else was done.
- `settings.outcome` is `copied`, `present` (the worktree has its own), `absent` (the main checkout has none), `not_relative` (they do not keep DerivedData workspace-relative) or `failed`; `settings` is `null` for the main checkout or without a user name.
- `donor` is `null` when no checkout has resolved packages; `main` says whether it is the main checkout.
- `xcode` and `xcodebuild` are `null` when not attempted; `outcome` is `seeded`, `exists` or `failed`, with `error` naming why.

Refusals: `target_missing` (no worktree named), `target_not_found` (not a folder), `not_a_repository`.

### `pfxrun forget`

Removes the build state that belongs to one worktree: its DerivedData and the simulators `pfxrun sim --build` made for its branch. Run it when the worktree goes, before or after its folder does.

```
$ pfxrun forget /Users/me/src/app.worktrees/fix-login --dry-run
3.1 GB  DerivedData  Acme-fpcqhebjbecxvegaxbcqemnobqph  ~/src/app.worktrees/fix-login/Acme.xcodeproj
1.2 GB  DerivedData  DerivedData  ~/src/app.worktrees/fix-login/Acme.xcodeproj
 96 MB  simulator    Acme live fix-login  (Shutdown)
4.4 GB in the worktree's build data and simulators would go.
Nothing removed — re-run with --yes to remove it.
```

- **DerivedData.** Every folder in Xcode's DerivedData root whose `info.plist` names a workspace inside the worktree (`standard`), and the workspace-relative DerivedData the worktree's settings keep inside it (`workspace_relative`). A folder of another worktree nested inside this one stays.
- **Simulators.** Those named after the worktree's branch with a `simulator.name` recorded for its repository: the branch's own and its `--instance` ones. A booted one is shut down first. The app's own simulator, instances without a branch, the template and every other branch's are never touched. With no record for the repository, forget touches no simulator; when two branches name the same simulator (`fix/login` and `fix-login`), neither's is touched.
- **The branch** is the worktree's own. Once its folder is gone, pass `--branch <name>` and run forget from inside the repository; without `--branch`, only DerivedData goes.
- The main checkout is refused (`main_checkout`): its build data is what new worktrees are seeded from.

Nothing goes without `--yes`; `--dry-run` says what would. `--json` prints:

```json
{
  "dry_run": false,
  "worktree": "/Users/me/src/app.worktrees/fix-login",
  "repository": "/Users/me/src/app",
  "branch": "fix/login",
  "simulator_names": ["Acme live"],
  "derived_data": [
    { "kind": "standard", "name": "Acme-fpcqhebjbecxvegaxbcqemnobqph", "path": "/Users/me/Library/Developer/Xcode/DerivedData/Acme-fpcqhebjbecxvegaxbcqemnobqph", "workspace": "/Users/me/src/app.worktrees/fix-login/Acme.xcodeproj", "bytes": 3328599654, "outcome": "deleted", "error": null }
  ],
  "simulators": [
    { "name": "Acme live fix-login", "udid": "A1B2C3D4-0000-1111-2222-333344445555", "state": "Shutdown", "path": "/Users/me/Library/Developer/CoreSimulator/Devices/A1B2C3D4-0000-1111-2222-333344445555", "repository": "/Users/me/src/app", "branch": "fix-login", "instance": null, "bytes": 100663296, "outcome": "deleted", "error": null }
  ],
  "total_bytes": 3429262950,
  "reclaimed_bytes": 3429262950
}
```

- `repository` is the main checkout, or `null` outside one; `branch` is `null` when there is none (a detached HEAD, a gone folder without `--branch`); `simulator_names` the names recorded for the repository, `null` without one.
- `simulators` is `null` when simctl could not list them (and none was touched). A simulator's `branch` is the branch as its name spells it (`/` as `-`), `instance` its `--instance` label or `null`, `path` its device folder.
- `outcome` is `would_delete`, `deleted` or `failed`, with `error` naming why (simctl's last line, `RefusingToDelete`); `reclaimed_bytes` counts only what went.

### Orphaned build data

What a worktree left behind when it went without `pfxrun forget`. Like `pfxrun slots orphans`, this works from any folder, across every repository:

```
$ pfxrun forget --orphans --dry-run
6.2 GB  DerivedData  Acme-ekefurhpzfvpsvgfcufnacleajiu  ~/src/app.worktrees/old-thing/Acme.xcworkspace
 88 MB  simulator    Acme live old-thing  (Shutdown)
6.3 GB in build data and simulators nothing uses any more would go.
Nothing removed — re-run with --yes to remove it.
```

- A DerivedData folder in Xcode's root is an orphan when the workspace its `info.plist` names is definitely gone; one pfxrun cannot look at (a permission error, an unmounted volume) does not count.
- A simulator is an orphan when it is shut down, carries a recorded `simulator.name` with a branch after it, and no recording repository has that branch any more (or the repository itself is gone). When pfxrun cannot read a recording repository's branches, it takes none of that name's simulators.
- Naming DerivedData folders by path, or simulators by UDID or device folder, removes only those (`pfxrun forget --orphans A1B2C3D4-0000-1111-2222-333344445555 --yes`); a name the scan did not find as an orphan is refused (`target_not_found`) with the real orphans as choices.
- `--json` prints `{"dry_run", "derived_data_root", "scanned": {"derived_data", "simulators"}, "simulator_names", "derived_data": […], "simulators": […], "total_bytes", "reclaimed_bytes"}`, with the items shaped as above and biggest first. `scanned` counts the folders and simulators looked at (`simulators` is `null` when simctl could not list them, and `0` with no recorded name); a simulator's `repository` is `null` when several repositories recorded its name.

### `pfxrun xcodebuild` and the shim

`pfxrun build` makes a build warm only for a caller that types it. A tool that runs plain `xcodebuild` (an editor extension, fastlane, a script, an agent) still builds cold in the worktree's own DerivedData. `pfxrun xcodebuild <arguments>` stands in for `xcodebuild <arguments>`: the same arguments, output and exit code, but the build runs in a warm slot wherever it can. It is opt-in: nothing goes through it until you put the shim on a tool's `PATH`, and pfxrun never does that for you.

```
$ pfxrun shim install
✓ Wrote the xcodebuild shim to /Users/me/.local/share/pfxrun/shim/xcodebuild
A tool builds through pfxrun only where this folder comes first on its PATH. In a shell:
  export PATH="/Users/me/.local/share/pfxrun/shim:$PATH"
Or set it in one tool's own environment only. pfxrun changes no PATH and no shell file.
```

- The shim is a two-line script, `exec pfxrun xcodebuild "$@"`, so `pfxrun` has to be on that `PATH` as well. Put the folder first in a shell's `PATH` to send every build through it, or only in one tool's environment: an editor's build settings, a fastlane lane's `ENV`, a CI step.
- `--dir <dir>` writes it somewhere else. Running install again changes nothing and answers `present`.
- `pfxrun shim remove` deletes the script only when the file is exactly the one pfxrun writes. Another `xcodebuild` in that folder is never deleted (`target_not_found`), and install never overwrites one (`target_exists`). A missing script is not an error.
- `--json` prints `{"dir", "path", "outcome"}`, with `outcome` one of `installed`, `present`, `removed` or `absent`.
- The real xcodebuild is always `/usr/bin/xcodebuild`, never looked up on `PATH`, where the shim would find itself. A tool that runs `xcrun xcodebuild` or the full path skips the shim.

**Where the products go.** A tool looks for what it built where xcodebuild would have put it. So once a build in the slot exits 0, pfxrun clones the slot's `Build/Products` there, with the same APFS clone as `--products`:

- With the caller's own `-derivedDataPath <dir>`, relative to the folder the call runs in, the products go into `<dir>/Build/Products`. pfxrun takes the flag off the call, because the slot keeps its own build data, instead of refusing it as `pfxrun build` does.
- Without it, they go into the folder Xcode itself keeps for the project: `~/Library/Developer/Xcode/DerivedData/Acme-<hash>/Build/Products`, or the folder a workspace-relative DerivedData setting names, such as `DerivedData/Acme` beside the project. A later `xcodebuild -showBuildSettings` then sends a tool to a `BUILT_PRODUCTS_DIR` that holds the app. The project is the one `-workspace` or `-project` names, or else the one `.xcodeproj` in the folder. `PFXRUN_DERIVED_DATA` overrides Xcode's root here as it does for `prepare` and `forget`.
- Only `Build/Products` comes back. Logs, default result bundles, the index and intermediates stay in the slot, so a tool that reads the build log from DerivedData finds nothing new there; pass `-resultBundlePath` to keep a test's results where you want them.
- A failed build clones nothing. An `archive`, `analyze` or `test-without-building` runs in the slot and brings nothing back; the archive lands at `-archivePath` as usual.
- A products folder inside the worktree has to be ignored by git, as with `--products`. When it is not, the build runs directly.

**What runs directly.** Wherever a slot cannot do what xcodebuild would, pfxrun runs `/usr/bin/xcodebuild` with the original arguments, in the caller's folder and environment:

- calls that only ask, or need no project: `-showBuildSettings`, `-showBuildSettingsForIndex`, `-list`, `-showdestinations`, `-showTestPlans`, `-resolvePackageDependencies`, `-version`, `-showsdks` and the like. They answer about the worktree's own folders, which are the ones the products were cloned into;
- `clean`, which in a slot would throw away the warm build every worktree shares;
- a folder outside any git repository;
- a build without `-scheme` (with `-target`, or with nothing): xcodebuild builds it into the project's own `build` folder and refuses a `-derivedDataPath` for it;
- a call whose project pfxrun cannot tell: no `-project` or `-workspace`, and not exactly one `.xcodeproj` in the folder (a Swift package, say);
- anything `pfxrun build` would refuse before the command starts, the cases where it exits 101, 102, 103, 110 or 114: every slot still busy after `slotWait`, a mirror that failed, a products folder git does not ignore.

The last three say why, on one `pfxrun:` line on stderr:

```
pfxrun: running xcodebuild directly, without a slot: git does not ignore /Users/me/src/app.worktrees/fix-login/DerivedData/Acme: the products would be mirrored into the slot on every build. Add it to .gitignore.
```

**Exit codes and output.** As with `pfxrun build`, stdout is xcodebuild's own, its paths point at the worktree, and pfxrun's lines go to stderr. The exit code is xcodebuild's, whether it ran in a slot or directly. Two of pfxrun's own codes remain: `115` when the build succeeded but its products could not be cloned (a folder on another volume, where APFS cannot clone), and `103` when `/usr/bin/xcodebuild` could not be started at all.

**Inside a slot.** A command already running in a slot (a build script, a test helper) that calls `xcodebuild` reaches the shim too. It sees `PFXRUN_SLOT_DERIVED_DATA` and builds in place, into that slot's build data, as `pfxrun build` does, instead of waiting for a second slot.

### JSON and refusals

Under `--json` stdout carries only the JSON, and pfxrun's other lines go to stderr. Every key is always present, with `null` for what is absent. A refusal prints `{"error": {"code", "message", "choices"}}` on stdout and exits 1; `choices` is `null` or `{"flag", "options": [{"value", "label"}…]}`, the values a caller can re-run with. Codes: `not_a_repository`, `confirmation_required`, `target_missing`, `slot_not_found`, `target_not_found`, `main_checkout`. `pfxrun sim` prints the same shape but exits with its own codes ([above](#pfxrun-sim)).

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
| `PFXRUN_DERIVED_DATA` | Xcode's DerivedData root for `prepare`, `forget` and `pfxrun xcodebuild`, instead of Xcode's own setting (`defaults read com.apple.dt.Xcode IDECustomDerivedDataLocation`) or `~/Library/Developer/Xcode/DerivedData` |
| `PFXRUN_SLOT_DERIVED_DATA` | set by pfxrun for the command it runs in a slot; a `pfxrun build` or `pfxrun xcodebuild` that sees it runs in place |
| `NO_COLOR` | no colour in pfxrun's own lines |

## Layout

```
src/
  main.zig          usage text, argument parsing, dispatch
  app.zig           the context every command takes: allocator, io, environment, ui
  commands/         one file per subcommand: build.zig, forget.zig, prepare.zig,
                    shim.zig, sim.zig, slots.zig, xcodebuild.zig
  slot/             the build slots: acquire, args, env, home, lock, orphans,
                    output, products, state, sync
  sim/              the simulator run: config, defaults, devices, json, names,
                    plist, record, report, services
  xcode/            a worktree's Xcode state: derived (DerivedData folders),
                    packages (the seed), plist, settings (workspace settings),
                    workspace (finding the project)
  config.zig        ~/.config/pfxrun/config.json
  disk.zig exec.zig git.zig refusal.zig ui.zig
```

## License

MIT — see [LICENSE](LICENSE).
