<div align="center">

<img src=".github/assets/banner.svg" alt="pfxrun: warm Xcode builds in every git worktree" width="100%">

<p>
  <a href="https://github.com/pfriedrix/pfxrun/actions/workflows/ci.yml"><img src="https://github.com/pfriedrix/pfxrun/actions/workflows/ci.yml/badge.svg?branch=master" alt="CI"></a>
  <a href="https://github.com/pfriedrix/pfxrun/releases/latest"><img src="https://img.shields.io/github/v/release/pfriedrix/pfxrun?sort=semver&color=f05138" alt="Latest release"></a>
  <img src="https://img.shields.io/badge/macOS-15%2B%20%C2%B7%20Apple%20Silicon-555555?logo=apple" alt="macOS 15 or later, Apple Silicon">
  <a href="#build-from-source"><img src="https://img.shields.io/badge/zig-0.17.1-f7a41d?logo=zig&logoColor=white" alt="Zig 0.17.1"></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/license-MIT-blue" alt="MIT license"></a>
</p>

<a href="#install"><b>Install</b></a> ·
<a href="#quick-start"><b>Quick start</b></a> ·
<a href="#how-it-works"><b>How it works</b></a> ·
<a href="#commands"><b>Commands</b></a> ·
<a href="#faq"><b>FAQ</b></a>

</div>

<br>

**You keep several git worktrees of one iOS app open:** one per task, or one per coding agent working in parallel. Every new worktree builds from scratch. Xcode decides what to recompile by a file's *path* and its *modification time*, and a fresh worktree changes both. On a 4,000-file app that means every file, every time.

**pfxrun builds in folders that never move.** It copies into one only what differs from your worktree, builds there, and points the output back at you. Xcode sees the paths and timestamps it saw last time, so only what really changed compiles. pfxrun also gets each branch its own iOS simulator, cloned from a slim template and booted in seconds.

<img src=".github/assets/savings.svg" alt="A new branch's first run, from build to app launched: 252 s without pfxrun, 50 s with it. Run again: 71 s against 32 s. One Swift package in a fresh worktree: 60 s against 6 s." width="100%">

## What you get

| | Command | What it does for you |
|:-:|---|---|
| 🔥 | [`pfxrun build`](#pfxrun-build) | Builds any worktree warm. Put it in front of the `xcodebuild` or `swift` command you already run. |
| 📱 | [`pfxrun sim`](#pfxrun-sim) | Gets the app onto an iOS simulator of its own and launches it: the released app, a fresh build, or an `.app` you have. |
| 🧩 | [`pfxrun needs`](#pfxrun-needs) | Turns a system service (push, location, Sign in with Apple, …) back on for one task's simulator only. |
| 📦 | [`pfxrun prepare`](#pfxrun-prepare) | Readies a new worktree for the Xcode window: its Swift packages arrive in a second, nothing to download. |
| 🧹 | [`pfxrun forget`](#pfxrun-forget) | Gives the gigabytes back when a worktree goes: its DerivedData and its branch's simulators. |
| 🔌 | [`pfxrun xcodebuild`](#pfxrun-xcodebuild-and-the-shim) | Lets tools that call plain `xcodebuild` (editor extensions, fastlane) build warm too. Off until you turn it on. |
| 🗂️ | [`pfxrun slots`](#pfxrun-slots) | Shows the build folders, who uses them and what they take on disk, and removes them. |

One small binary for macOS, with no runtime to install.

## Is it for you?

pfxrun is for you if you keep **several git worktrees of one Xcode project** at once, and want each of them to build and run like the main checkout does.

| You… | Reach for |
|---|---|
| build from a terminal, a script, a git hook or a coding agent | [`pfxrun build`](#pfxrun-build): a warm build from any worktree |
| use a tool that runs plain `xcodebuild` (an editor extension, fastlane) | [`pfxrun xcodebuild`](#pfxrun-xcodebuild-and-the-shim) through the shim, which you turn on yourself |
| build from the Xcode window | [`pfxrun prepare`](#pfxrun-prepare) and [`pfxrun forget`](#pfxrun-forget): packages in a second, gigabytes back at the end. The Xcode window itself never builds in a slot |
| run the app on a simulator from a script, a test runner or an agent | [`pfxrun sim`](#pfxrun-sim): a simulator per branch, with the app from a release, a file or a build |
| work in one checkout, without worktrees | nothing here: Xcode's own incremental build already serves one checkout |

You need a Mac with Apple Silicon, Xcode and git. Each build folder costs disk; see [What it costs](#what-it-costs).

## Install

```sh
brew install pfriedrix/tap/pfxrun
```

or, without Homebrew:

```sh
curl -fsSL https://raw.githubusercontent.com/pfriedrix/pfxrun/master/install.sh | bash
```

Run the same command again to update (`brew upgrade pfxrun` for Homebrew). Check it worked with `pfxrun --version`.

<details>
<summary><b>What the install script does, versions, Intel Macs</b></summary>

- It puts the binary into `~/.local/libexec/pfxrun`, links `~/bin/pfxrun` to it, and adds `~/bin` to `PATH` if it is not there yet. It checks the download against the release's SHA-256 first and installs nothing when they differ.
- `| bash -s -- v0.2.0` installs that version, and `| bash -s -- --edge` the latest build of `master`.
- When another `pfxrun` comes earlier on `PATH` (Homebrew's, or a checkout's `zig-out`), the script names it and leaves it alone, and that one keeps answering until it goes.
- Releases are built for Apple Silicon on macOS 15 and run on that macOS or later. macOS 26 is the last release for Intel Macs, so there is no Intel binary; on one, [build from source](#build-from-source).
- Download with `curl` or Homebrew, not a browser: a browser marks the file as quarantined, and macOS will not run an unsigned binary marked so.

</details>

## Quick start

Say your app lives in `/Users/me/src/app`, with an Xcode project and a scheme called `App`.

**1. Make a worktree and get it ready.**

```sh
cd /Users/me/src/app
git worktree add ../app.worktrees/fix-login -b fix-login
pfxrun prepare ../app.worktrees/fix-login     # Swift packages cloned from this checkout
```

**2. Build it, warm.** Put `pfxrun build --` in front of your usual command:

```sh
cd ../app.worktrees/fix-login
pfxrun build -- xcodebuild -scheme App -destination 'generic/platform=iOS Simulator' build
```

Edit a file and build again: only what changed compiles.

**3. Clean up when you are done.**

```sh
cd /Users/me/src/app
pfxrun forget ../app.worktrees/fix-login --yes   # its DerivedData and simulators
git worktree remove ../app.worktrees/fix-login
```

> [!NOTE]
> The very first `pfxrun build` in a repository fills its first slot the way any first build does. From then on, every worktree of that repository starts warm.

**Want to see the app too?** Write [a small config](#pfxrun-sim) and run `pfxrun sim --config acme.json --build`: the app is built from this worktree and launched on the branch's own simulator.

## How it works

pfxrun does two jobs: it builds in [slots](#warm-builds-in-slots), and it runs the app on [a simulator per branch](#a-simulator-per-branch).

### Warm builds in slots

<img src=".github/assets/how-it-works.svg" alt="Worktrees on the left, build slots in the middle, results on the right. 1: the worktree is mirrored into a slot, copying only files whose content differs. 2: the slot builds incrementally. 3: output paths point back at the worktree, and the app is cloned back." width="100%">

**Why a new worktree builds cold.** Xcode decides what to rebuild from where a file is and when it last changed. A new worktree changes both: a new path, and `git worktree add` stamps every file with the current time. So its first build compiles everything, however little differs from the worktree next to it. Copying DerivedData over does not help either: the build records name the old path.

**What pfxrun does instead.** Each repository gets a few **slots**: folders that never move, `~/Library/Developer/pfxrun/slots/<repo>-<hash>/<n>/`, each a checkout of the repository with its own build data. A build:

1. **takes a free slot**: the one your worktree used last, else the one whose last build is closest to your commit, else an empty one;
2. **mirrors your worktree into it**, rewriting only files whose content differs, so every other file keeps the timestamp the slot's last build knows;
3. **runs your command there**, and Xcode finds almost nothing to do;
4. **points the output back at you**: a compiler error names the file in your worktree, and the exit code is your command's.

A worked example: worktree `fix-login` has 3 files edited since slot 1's last build. pfxrun copies those 3 into slot 1 (148 ms). Xcode compiles them and what depends on them, and the whole build takes 22 s. The same build straight in the worktree would compile all 3,963 Swift files.

### A simulator per branch

<img src=".github/assets/sim-how-it-works.svg" alt="A template made once, booted once with the base of system services off. Simulators cloned from it: Acme live for the released app, Acme live fix-login with push turned back on, Acme live onboarding for another task. Every run: find or clone the simulator, get the app, boot, install, privacy and preferences, launch. A branch's first build run: clone 3 s, build 22 s, boot 2 s, install 13 s, preferences 1 s, 50 s until the app answered." width="100%">

**Why a new simulator is slow.** A simulator of its own per branch keeps tasks apart: one task's app data, privacy answers and preferences never leak into another's. But a simulator made with `simctl create` starts cold. Its first boot takes about 25 s with every system service running: 220 processes in its first minute, against 86 on a slim one. And the app it gets was built cold in the worktree. Before pfxrun, a branch's first run took 252 s from the command until the app answered.

**What pfxrun does instead.**

1. **Makes a template once.** For each runtime and device type, pfxrun creates one simulator, `Acme live: template`, boots it once to turn off the system services your config leaves out (`simulator.without`), and shuts it down. That takes about 2 minutes, once.
2. **Clones it per branch.** Every new simulator is a `simctl clone` of the template: about 3 s, and it boots in 2–4 s with those services already off. Its name comes from your config and the branch, `Acme live fix-login`, so the next run on that branch finds the same simulator, with the app and its data still on it.
3. **Turns back on only what the task needs.** When a worktree [needs](#pfxrun-needs) `push`, pfxrun writes that into its clone before the first boot, so nothing reboots. Every other branch keeps the slim simulator.
4. **Runs the same steps every time:** gets the app, boots, installs, answers privacy prompts, writes preferences, launches, and prints the simulator's UDID. You say what the app should hold (`--privacy`, `--defaults`), and pfxrun makes it so.

Only `--build` gives a branch its own simulator. Runs of the released app, or of an `.app` you pass, all share one: `Acme live`.

A worked example: an agent starts on branch `fix-login`. It runs `pfxrun needs add push`, then `pfxrun sim --config acme.json --build`.

- **3 s.** There is no `Acme live fix-login` yet, so pfxrun clones the template. The clone starts with the base off, less push.
- **22 s.** The app builds in a warm slot and lands in the worktree's `DerivedData`.
- **2 s.** The simulator boots. Its services already match, so nothing reboots.
- **13 s + 1 s.** The app is installed, and its preferences are written.
- Then the app launches: **50 s** from the command until it answered its first request.

The next `--build` run on `fix-login` finds that simulator as it was left and takes 32 s. Once the branch is deleted, a later `--build` run removes its simulator when it is shut down, and `pfxrun forget` removes it right away.

## What it saves

Measured in December 2026 on an Apple Silicon Mac, with an iOS app of about 4,000 Swift files in a few dozen Swift packages, built in a git worktree per task.

### Builds

| Build | Without pfxrun | With pfxrun |
|---|---|---|
| The app, first build in a fresh worktree | cold: all 3,963 Swift files compile | **warm slot: 0 files compile** |
| One package for macOS, first build in a fresh worktree (a commit hook) | 60 s (median) | **6 s** |
| The app with nothing changed | | 22–26 s, all of it plists, copies, signing and a script phase |

### Simulators

End to end, from the command until the app answered its first request:

| Run | Before | With `pfxrun sim` |
|---|---|---|
| A branch's first `--build` run | 252 s | **50 s**: clone 3, build 22, boot 2, install 13, preferences 1 |
| A later `--build` run | 71 s | **32 s** |
| The released app, on a new simulator | | 29–33 s: clone 4, download 7, install 16, preferences 2 |
| The released app, on the same simulator again | | 5–7 s |
| The template, once per Mac and runtime | | about 2 minutes |

Before, every branch got a simulator created from scratch. It booted cold in about 25 s with every system service running, and its app built in the worktree's own build data. A clone of the template boots in 2–4 s with 128 unneeded services already off, and the build runs in a warm slot whose products are cloned into the worktree.

### Worktrees

- `pfxrun prepare` readies a fresh worktree in **1.3–1.7 s**: the resolved Swift packages come over as an APFS clone, with nothing to download.
- `pfxrun forget` gave back **9.6 GB** for one finished worktree in about 10 s: 7.5 GB of DerivedData and a 2.1 GB simulator.

### What it costs

- **Disk.** A slot is a checkout plus its own build data, so it takes about what one worktree's DerivedData takes. On the app above a slot held about 30 GB, half of it Xcode's compilation cache, before the slots started sharing [one compilation cache](#pfxrun-build). The difference: without pfxrun, *every* worktree that builds grows its own DerivedData; with it, the number of slots stays the same however many worktrees you have.
  - A new slot is made only when builds overlap, so builds one at a time use one slot.
  - `slots` in [the settings](#settings) caps them (3 by default); `{"slots": 1}` suits a small disk.
  - `slotsSize` caps what they take, 60 GB per repository by default: past it, [`slots trim`](#pfxrun-slots) removes the free slots used longest ago, in the background after a build.
  - `pfxrun slots --size` says what they take; `pfxrun slots remove` and `pfxrun slots remove --orphans` give it back.
- **A slot is tied to its path.** Build records name absolute paths, so a slot moved to another folder rebuilds most of the project once.

## Use it from

<details open>
<summary><b>A Makefile or justfile</b>, so everyone runs the same command</summary>

```make
build:
	pfxrun build -- xcodebuild -scheme App -destination 'generic/platform=iOS Simulator' build
test:
	pfxrun build -- xcodebuild -scheme App -destination 'platform=iOS Simulator,name=iPhone 17 Pro' test
```

</details>

<details>
<summary><b>A git hook</b>, where a cold build would make every commit wait</summary>

In `.git/hooks/pre-commit`:

```sh
pfxrun build -- swift build --package-path Packages/Core
```

</details>

<details>
<summary><b>A coding agent</b>, with a line in its instructions</summary>

In `CLAUDE.md` or `AGENTS.md`:

> Build and test with `pfxrun build -- xcodebuild …`, never plain `xcodebuild`, and pass no `-derivedDataPath`: the slot keeps its own. To see the app, run `pfxrun sim --config acme.json --build`.

</details>

<details>
<summary><b>A VS Code task</b></summary>

In `.vscode/tasks.json`:

```json
{ "label": "Build (warm)", "type": "shell", "command": "pfxrun build -- xcodebuild -scheme App -destination 'generic/platform=iOS Simulator' build", "problemMatcher": [] }
```

</details>

<details>
<summary><b>A tool that runs <code>xcodebuild</code> itself</b> (an editor extension, fastlane)</summary>

Put [the shim](#pfxrun-xcodebuild-and-the-shim) first on that tool's `PATH`. Its plain `xcodebuild` calls then build in a slot.

</details>

## Commands

```
pfxrun build [--products <dir>] -- <command>...
pfxrun test [--package-path <dir>] [--all] [--dry-run] [-- <swift test argument>...]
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

A few rules hold for every command:

- **pfxrun never asks.** Nothing is removed without `--yes`; `--dry-run` shows what would go. When pfxrun cannot choose for you, it stops and lists the choices.
- **When pfxrun runs your command, it stays out of the way.** Its own lines start with `pfxrun:` and go to stderr, so stdout and the exit code are your command's.
- **`slots`, `sim`, `needs`, `prepare`, `forget` and `shim` have a `--json` form** for scripts and agents; see [JSON and refusals](#json-and-refusals).

---

### `pfxrun build`

**Use it when** you build from a terminal, a script, a git hook or an agent. Put `pfxrun build --` in front of the command you already run:

```
$ cd /Users/me/src/app.worktrees/fix-login
$ pfxrun build -- xcodebuild -project Acme.xcodeproj -scheme App -destination 'generic/platform=iOS Simulator' build
pfxrun: slot 1: synced 3 changed files in 148ms
** BUILD SUCCEEDED **
pfxrun: slot 1: xcodebuild exited 0 after 22.2s
```

It works for SwiftPM too: `pfxrun build -- swift test --package-path Packages/Core`.

**What happens**, step by step:

1. **Takes a free slot.** Your worktree's last one first, then the one whose last commit is closest to the worktree's, then one never built. When all are busy, it waits and names who holds them.
2. **Mirrors the worktree into it.** Tracked files, plus untracked files git does not ignore. A file is rewritten only when its content differs, so every other file keeps the timestamp the slot's build record knows. `HEAD` and the index move to the worktree's commit, so a build script that asks git sees it.
3. **Runs the command** in the slot's copy of your current folder. `xcodebuild` gets `-derivedDataPath` pointed at the slot's folder for that project, one per project, so an app and a package built in the same slot keep apart. Any argument that is a path inside the worktree is pointed into the slot.
4. **Passes the output through** with slot paths rewritten to the worktree, so a compiler error names the file you edit. Build products under `.build` or `DerivedData` are the exception: only the slot has them, unless `--products` brings them back. The exit code is the command's own.

**Good to know**

- Everything after `--` is your command, untouched. `pfxrun build swift test` without `--` works too, but a flag before the command (`pfxrun build -scheme App …`) is refused, because it would be read as pfxrun's.
- Don't pass your own `-derivedDataPath`: the slot keeps its own build data, and that is what keeps it warm.
- A fresh worktree of a commit a slot already built compiles nothing. A worktree far from every slot rebuilds what differs, as a checkout moved in place would; a one-file edit costs what it costs anywhere.
- The build folder is named after `-project` or `-workspace`, or, when neither is given, after the one `.xcodeproj` in the folder the command runs in. So `xcodebuild -scheme App build` and `xcodebuild -project Acme.xcodeproj -scheme App build` share one warm build instead of keeping two.
- What the build makes stays in the slot. To get the app back into your worktree, use `--products` (next).
- `swift build`, `swift test` and `swift run` get `--scratch-path` pointed at the slot's one `SwiftPM` folder, unless you pass `--scratch-path` or `--build-path` yourself. Every package the slot builds shares it, so a package another one depends on is compiled once per slot, not once inside each dependent's `.build`. Measured on three local packages that depend on one another: building them one after another into the shared folder recompiled nothing, and took half the disk. A package's own `.build` left in the slot by an earlier pfxrun is deleted on its first build; the one in your worktree is never touched.

#### Getting the app back: `--products`

Nothing in the worktree points at the app the slot just built. `--products <dir>` brings it back: once an `xcodebuild` exits 0, and while pfxrun still holds the slot (so no other build can rewrite the products mid-copy), it clones the slot's `Build/Products` into `<dir>/Build/Products`. It is an APFS clone: one call for the whole tree, sharing every block with the slot until one side writes.

A relative `<dir>` is the worktree root's, so `--products DerivedData` leaves the app where `xcodebuild -derivedDataPath DerivedData` would have built it:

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

<details>
<summary><b>Under the hood:</b> the environment, the shared compilation cache, builds inside builds, waiting, limits, disk</summary>

**The environment is part of the build plan.** Xcode hashes the environment into it, so a variable that differs per terminal or per agent session re-plans the build in each. The command runs without git's repository variables (a hook exports `GIT_DIR`), without terminal and session variables (`OLDPWD`, `TERM_SESSION_ID`, `TMUX`, `CLAUDE_*`, `CLAUDECODE`, `ZMX_*`, `GHOSTTY_*`, …), with `PWD` set to its folder in the slot and `PFXRUN_SLOT_DERIVED_DATA` to the slot's build data.

**One compilation cache per repository.** An `xcodebuild` in a slot also gets `COMPILATION_CACHE_CAS_PATH` pointed at `CompilationCache.noindex` beside the repository's slots, unless the command names its own. For a project that turns on Xcode's compilation caching (`COMPILATION_CACHE_ENABLE_CACHING`), every slot then reads and writes one cache instead of keeping its own: a slot's first build replays what another slot already compiled, and the cache is held once rather than once per slot. Measured on a public Swift package built at two paths with caching on: the second build took 14 s instead of 32 s, and the two builds took 12% less disk together. Two builds at once write into it safely. A project without caching ignores the setting.

**Builds inside a build.** A `pfxrun build` started by a command already running in a slot (it sees `PFXRUN_SLOT_DERIVED_DATA`), or started from a folder inside the slot root, runs in place, in that slot, instead of taking a second one, and an `xcodebuild` it runs gets that slot's `-derivedDataPath`. So does a plain `xcodebuild` when [the shim](#pfxrun-xcodebuild-and-the-shim) is on `PATH`; without it, an `xcodebuild` a build script runs is not pfxrun's to see. `xcodebuild -version` and the other calls that need no project run directly, without a slot.

**Waiting.** One command per slot, and `slotJobs` commands at once on the machine across every repository. A waiting build prints who holds each slot, then a line a minute, and once it gets its turn, how long it waited (`pfxrun: slot 2: taken after waiting 37s`, or `pfxrun: started after waiting 12s for another build on this Mac`); it gives up after `slotWait` seconds. A slot is taken with `flock`: the lock goes with the process that held it, so a crashed build never leaves one stuck.

**What it does not do.** Files the command writes into the slot's source (an updated `Package.resolved`) are named on stderr, not copied back; the next mirror puts the worktree's version back. Inputs outside the repository (`../Shared`) are not mirrored. The Xcode window does not build in a slot.

**Disk.** About one DerivedData per slot, plus the shared compilation cache, however many worktrees there are. A slot is made only when a build finds every existing one busy, so builds that never overlap use one; `slots` (3 by default) is the most there will be. The checkout in a slot is cheap: unchanged files are never rewritten, and a changed one is an APFS clone. `pfxrun slots --size` says what they take.

</details>

<details>
<summary><b>Exit codes</b></summary>

pfxrun's own failures exit at 100 or above, so they never read as a failed test or build:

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

</details>

---

### `pfxrun test`

**Use it when** an agent or a script runs a package's tests again and again while most of them cannot have changed. `pfxrun test` runs `swift test` in a build slot, like `pfxrun build -- swift test`, but only for the test targets that have not passed with their current sources:

```
$ cd /Users/me/src/app.worktrees/fix-login
$ pfxrun test --package-path Packages/Features
pfxrun: test: 2 of 9 test targets of Packages/Features have not passed with these sources: LoginTests, ProfileTests
pfxrun: test: skipped, passed before: CartTests, ...
pfxrun: slot 1: synced 1 changed files in 96ms
...
pfxrun: test: recorded 2 test targets as passed: LoginTests, ProfileTests
$ pfxrun test --package-path Packages/Features
pfxrun: test: all 9 test targets of Packages/Features passed before with these sources; nothing to run.
```

**What happens**, step by step:

1. **Reads the package graph.** `swift package dump-package` for the package and every local package it reaches through `.package(path:)`. It only reads `Package.swift`, resolves nothing and writes nothing into your worktree; the answer is kept until a manifest changes.
2. **Gives each test target a digest**: the files git sees (tracked and untracked, not ignored) in the folders of the target and of every local target it reaches, its plugins included; the `Package*.swift` of each package on the way; the package's `Package.resolved`; `swift --version`; and the arguments after `--`. Paths count relative to the worktree, so two worktrees with the same files give the same digest.
3. **Skips the targets whose digest passed before**, in any worktree of the repository, and runs the rest as `swift test --filter '^(LoginTests|ProfileTests)\.'` in a slot. When every target is due, no filter is added.
4. **Remembers the digests** of the targets it ran when `swift test` exits 0. A run that fails records nothing: `swift test` does not say which target failed, so all of them stay due.

**Good to know**

- The digests live beside the repository's slots, in `tests/passed/`; `pfxrun slots remove --all` forgets them along with the slots.
- A test that reads a file outside the folders of its targets (a fixture found through `#filePath` in another folder, a script, a JSON in the package root) is not covered: change that file and the test is still skipped. `--all` runs everything and records what passes.
- `--filter` and `--skip` are refused: `pfxrun test` picks the targets. For a filter of your own, run `pfxrun build -- swift test --filter …`.
- `swift test --filter` still builds every test target of the package; the filter saves running the others. So the run that gains most is the one where nothing is due: it ends before anything is built. When the tests themselves take seconds and the build takes the rest, a run with one target due takes about as long as a full one.
- A target stays due until it passes once with its current sources; there is no per-test granularity, as there is none in `swift test --filter` by target.

<details>
<summary><b>Exit codes</b></summary>

| Code | Meaning |
| --- | --- |
| `swift test`'s | the tests ran; this is `swift test`'s own exit code |
| `0` | every test target passed before with these sources, or `--dry-run` |
| `101`-`115` | as for `pfxrun build`: a wrong argument (`--filter` included), no `Package.swift`, no repository, every slot busy |
| `126` | `manifest_unreadable`: `swift package dump-package` failed for one of the packages |

</details>

---

### `pfxrun slots`

Shows the current repository's slots: busy or free, who holds a busy one (the command, its worktree, for how long), and what a free one built last.

```
$ pfxrun slots
slot 1  busy  xcodebuild -project Acme.xcodeproj -scheme App  /Users/me/src/app.worktrees/fix-login  2m
slot 2  free  last built /Users/me/src/app at 3f2c1a9e, 4h ago
slot 3  free  never built
```

Add `--size` to see what they take on disk: one `du` over every slot and the shared cache, plus a total. It is not the default, because measuring takes seconds per slot of a large app:

```
$ pfxrun slots --size
slot 1  14.2 GB  free  last built /Users/me/src/app.worktrees/fix-login at 3f2c1a9e, 2m ago
slot 2  13.8 GB  free  last built /Users/me/src/app at 9b1e7c20, 4h ago
shared compilation cache  11.6 GB
39.6 GB in 2 slots and their shared compilation cache.
```

**Keeping them under a size.** `slotsSize` in [the settings](#settings) caps a repository's slots and their shared compilation cache: 60 GB by default. After a build, at most once an hour, pfxrun runs `pfxrun slots trim --yes` in the background, so the build does not wait for the measuring (about 45 s on 80 GB). Past the limit, it removes the free slots used longest ago, one by one, until the rest fits. It never removes a slot a build holds, nor the one used last, so the next build in the repository still starts warm. A removed slot is built cold the next time it is needed.

```
$ pfxrun slots trim --dry-run
✓ Would remove slot { 2 } (25 GB): the slots took 81 GB of their 60 GB limit.
```

`pfxrun slots trim --yes` does it at once; `{"slotsSize": 0}` turns the limit off. With `--json` it answers `{"dry_run", "limit_bytes", "total_bytes", "removed": [n…], "busy": [n…], "freed_bytes"}`, with `limit_bytes` and `total_bytes` `null` when the limit is off.

**Removing slots.** `pfxrun slots remove <n>… --yes` removes the numbered slots; `--all` removes every slot of the repository and their shared compilation cache. Nothing goes without `--yes`; `--dry-run` says which would. A slot a build holds is left alone and named, and then the cache stays too. A slot's checkout is a git worktree of the repository, so `git worktree list` shows it while it exists; removing a slot prunes it.

<details>
<summary><b>JSON output</b></summary>

`pfxrun slots --json`:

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

- `cache` is the repository's [shared compilation cache](#pfxrun-build), or `null` while no build has made one.
- `bytes`, `cache_bytes` and `total_bytes` stay `null` without `--size`.
- `pfxrun slots remove … --json` answers `{"dry_run", "removed": [n…], "busy": [n…], "cache_removed"}`.

</details>

#### Orphaned slots

A repository whose checkout was deleted leaves its slots behind. These two commands work from any folder, across every repository:

```
$ pfxrun slots orphans
2.4 GB  old-app-5e6f7a8b  ~/src/old-app
2.4 GB in the slots of 1 repository that no longer exist.
`pfxrun slots remove --orphans --yes` removes them; name their folders to remove only those.
```

<details>
<summary><b>Details and JSON</b></summary>

- An orphan is a repository folder in the slot root whose `repo.json` names a checkout that is definitely gone. A checkout pfxrun cannot look at (a permission error, an unmounted volume) does not count.
- `pfxrun slots orphans --json` prints `{"root", "scanned", "orphans": [{"name", "path", "main", "bytes"}…], "total_bytes"}`, biggest first. `scanned` is how many repository folders were looked at, `main` the checkout they belonged to.
- `pfxrun slots remove --orphans` removes them all; naming folders by path (`pfxrun slots remove --orphans /Users/me/Library/Developer/pfxrun/slots/old-app-5e6f7a8b --yes`) removes only those, and a path the scan did not find as an orphan is refused with the real orphans as choices, rather than deleted. It takes `--yes` or `--dry-run` like any removal, and leaves a folder whose slot a build still holds.
- With `--json` the removal prints `{"dry_run", "scanned", "orphans": [{"name", "path", "main", "bytes", "outcome", "error"}…], "total_bytes", "reclaimed_bytes"}`, where `outcome` is `would_delete`, `deleted` or `failed`, and `error` names why (`SlotInUse`, `RefusingToDelete`) or is `null`.

</details>

---

### `pfxrun sim`

**Use it when** a script, a test runner or an agent needs the app running on a simulator. It does the same steps every time, and each branch gets a simulator of its own, cloned from a slim template so it boots in seconds.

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

**Three ways to get the app:**

| You want | Run |
|---|---|
| the released app, from a GitHub release | `pfxrun sim --config acme.json` |
| the app built from this worktree, in a warm slot | `pfxrun sim --config acme.json --build` |
| an `.app` you already have (or a `.zip`, `.tar.gz`, `.tgz` of one) | `pfxrun sim --config acme.json --app Acme.app` |

**The config** is a JSON file you keep next to your own settings. pfxrun reads only its own keys and ignores the rest, so the same file can carry yours too:

```json
{
  "bundle_id": "com.example.acme",
  "app": { "repository": "example/acme", "release": "latest", "asset": "Acme.app.tar.gz" },
  "build": { "project": "Acme.xcodeproj", "scheme": "App", "derived_data": "DerivedData", "destination": "generic/platform=iOS Simulator" },
  "simulator": { "name": "Acme live", "min_ios": 17, "without": "all", "disabled_services": ["com.example.indexer"] },
  "storekit": "Products.storekit"
}
```

**What a run does**, in short:

1. 🔎 **Finds the simulator** by name, or clones a new one from the app's template.
2. 📥 **Gets the app**: downloads the release (only when it changed), takes your `--app`, or builds it with `--build`.
3. ⚡ **Boots** the simulator with unneeded system services off, less what the task [needs](#pfxrun-needs).
4. 📲 **Installs** the app (uninstalls it first with `--fresh`).
5. 🔐 **Answers privacy prompts** (`--privacy location=grant`) and **writes preferences** (`--defaults defaults.json`).
6. 🚀 **Launches** it and prints the simulator's UDID on stdout.

**Which simulator.** Every name comes from `simulator.name`, so the same config always finds the same simulators:

| Run | Simulator |
|---|---|
| without `--build` (the release or `--app`) | `Acme live` |
| `--build` on branch `feature/acme-12` | `Acme live feature-acme-12` (every `/` becomes `-`) |
| `--instance B` without `--build` | `Acme live: B` |
| `--instance B` with `--build` | `Acme live feature-acme-12 B` |
| the template | `Acme live: template` |

**The template and the clones**, with a worked example and where the seconds go: [A simulator per branch](#a-simulator-per-branch).

**pfxrun only touches simulators it named.** A `--build` run also deletes the simulators of branches that are gone, but only shut-down ones whose name matches a branch git no longer lists. It never deletes a booted simulator, the app's own, an instance without a branch, or the template; when git lists no branch, it deletes nothing.

**What stays with you.** Which preferences the app needs and their values, which privacy answers (pass the `reset`s yourself for a clean slate), the launch environment, build settings, and anything that waits for the app to be ready: `pfxrun sim` returns once `simctl launch` does. It also does not pick ports or summarise the app's state.

<details>
<summary><b>All flags</b></summary>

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

`--udid` and `--instance` together are refused.

</details>

<details>
<summary><b>All config keys</b></summary>

| Key | Needed | Meaning |
|---|---|---|
| `bundle_id` | always | the app's bundle id |
| `app.repository`, `app.release`, `app.asset` | without `--build` or `--app` | the GitHub release asset the app is downloaded from, through `gh`: a `.tar.gz`, `.tgz` or `.zip` with the `.app` at its top level (macOS's `tar` reads all three) |
| `build.project` or `build.workspace` | with `--build`, exactly one | what `xcodebuild` builds, passed as `-project` or `-workspace`; relative to the checkout, or absolute |
| `build.scheme` | with `--build` | the scheme `xcodebuild` builds |
| `build.configuration` | no | the build configuration; default `Debug`. The app is taken from `Build/Products/<configuration>-iphonesimulator` |
| `build.derived_data` | with `--build` | the products folder the built app lands in, relative to the checkout or absolute; inside the checkout, git has to ignore it |
| `build.destination` | no | `xcodebuild`'s `-destination`; without it, the simulator the run picked |
| `simulator.name` | always | the base of every simulator name |
| `simulator.min_ios` | always | the oldest iOS the app runs on |
| `simulator.device` | no | a device type by its exact simctl name (`xcrun simctl list devicetypes`), such as `iPad Air 11-inch (M3)` or `iPhone 17`; without it, the newest iPhone Pro |
| `simulator.runtime` | no | an iOS version such as `26` or `26.2`, matched against the runtime's version up to a dot: `26` takes `26.0` and `26.2`, and `26.2` never takes `26.20`; without it, any from `min_ios` |
| `simulator.without` | no | the [capabilities](#pfxrun-needs) the app's simulators run without, as a list (`["siri", "health", "games"]`) or `"all"` for every one; a word that is not a capability is refused |
| `simulator.disabled_services` | no | launchd services by their own name, for one no capability covers; kept disabled beside `without`'s |
| `storekit` | no | a StoreKit configuration inside the `.app`, put where StoreKit's test session reads it, so the first launch already buys locally |

A config that does not fit is refused before any command runs, with every key that is missing or of the wrong type, a build that names both `project` and `workspace` or neither, and a `simulator.runtime` that is not an iOS version or is older than `min_ios`. With `--app`, neither `app` nor `build` is needed.

</details>

<details>
<summary><b>Every step of a run, in full</b></summary>

1. **Finds the simulator.** The newest available iOS runtime from `min_ios` with the newest iPhone Pro on it, or with `simulator.device` when the config names one; with `simulator.runtime`, only a runtime of that version counts. A simulator of the run's name on that runtime and of that device type is reused as it is. One of the run's name on that runtime but of another device type is shut down, deleted and made again, with a `device_changed` note. A new one is a clone of the app's template. If the clone fails, the simulator is created plain and a note says why.
2. **Gets the app.** Without `--build` or `--app`, from the release: `gh release view` names the asset's digest (or, for an asset without one, its upload time), the app is downloaded and unpacked only when that changed, and kept in the cache. With `--app`, from the path given, before any simulator is touched: a `.app` folder is installed where it is; an archive is unpacked into the cache, again only when its size or modification time changed, and the `.app` at its top level whose `CFBundleIdentifier` is `bundle_id` is installed. A `.app` folder with another bundle id is refused. With `--build`, it is built in one of the repository's build slots, in-process, exactly as `pfxrun build --products <derived_data> -- xcodebuild …` would; the build's output goes to `<derived_data>/xcodebuild.log`, and a failed build ends the run with the log's error lines. A build is skipped, with a `build_skipped` note, when nothing changed since the slot's last successful build of the same thing: the sync into the slot changed no file, the build was made from the same worktree, commit and file contents and with the same `xcodebuild` arguments (the destination included), and its products are still in the slot as they were left. Relaunching with another variant, language or account then costs no `xcodebuild` run, which spends about 14 s on a large app even when it compiles nothing. Any other change, a failed or interrupted build, another worktree's build in the slot, or a `pfxrun build` of any other command in that slot makes the next build run as usual. `pfxrun build -- xcodebuild …` itself never skips.
3. **Boots** the simulator and, unless it came from `--udid`, makes its disabled services match the base, the services of `without` and `disabled_services`, less what the worktree [needs](#pfxrun-needs) on a `--build` run: disables and enables what differs and reboots it once. A simulator that forgets them across the reboot gets a note, and the run goes on.
4. **Installs** the app: places the StoreKit configuration, uninstalls first with `--fresh` (waiting up to 10 s for StoreKit to drop the old configuration, then placing it again), stops a running copy, installs, and waits until simctl lists the app.
5. **Answers privacy prompts.** `tracking` is written into the simulator's TCC database while it is shut down, then the simulator boots and the answer is read back; nothing reboots when the database already holds the answer. Every other service goes through `simctl privacy`.
6. **Writes the preferences** with `--defaults`: one `defaults export`, one `defaults import` of only the keys whose value differs, a `defaults delete` for each `null` key the preferences hold, and an export to confirm. Keys the file does not name stay as the app left them. Preferences that do not read back are written again, with a note, for up to 30 s, and then the run fails without launching.
7. **Launches** the app, with the simulator platform's frameworks on its framework path and `--launch-env` added to its environment, retrying for up to 60 s while a just-booted simulator refuses.

**Branch records and cleanup.** A run with `--build` records `simulator.name` under the repository's main checkout (the same record from the checkout and from every worktree of it), which is how [`pfxrun forget`](#pfxrun-forget) later tells this repository's simulators from any other's. It also deletes the simulators of branches that are gone: a shut-down simulator named after a branch no longer in `git for-each-ref refs/heads`, or that branch's `--instance` one.

**The template, in full.** It is made on the runtime and device type a run picks. A new branch simulator is handed the base less what its worktree needs before its first boot, so it is not rebooted for them either. A template on another runtime or device type, or whose services no longer match the config, is deleted and made again. Runs that need it take `simulator-template.lock` in the cache, so two of them never make it twice.

</details>

<details>
<summary><b>Cache and locks</b></summary>

In `~/Library/Caches/pfxrun/`:

| Path | What |
|---|---|
| `<asset>/` and `<asset>.asset` | the unpacked release app and the digest or upload time it was downloaded at (`<asset>` without its `.tar.gz`, `.tgz` or `.zip` and its `.app`) |
| `local/<hash>/` and `local/<hash>.stamp` | an archive `--app` named, unpacked, and the `<size>:<modification time>` it was unpacked at (`<hash>` is the first 8 hex digits of the SHA-256 of the archive's absolute path); the archive itself is left where it is |
| `simulator-template.lock` | held while a run looks for, makes or clones the template |
| `products-<hash>.lock` | one per `derived_data` folder, held from the build until its app is installed, so no other run rebuilds it under the install |
| `<udid>.preferences.plist` | the preferences being imported; deleted right after |
| `simulators/<repo>-<hash>.json` | `{"main", "name"}`: a `simulator.name` a `--build` run used in the repository whose main checkout is `main`, one file per pair (`<repo>` is named like the repository's [slot folder](#where-the-slots-live), `<hash>` is the first 8 hex digits of the SHA-256 of the name); what `pfxrun forget` reads |

A run that waits for a lock, a build slot or a build permit says so: a `pfxrun:` line, or a `wait_*` step in `--events`.

</details>

<details>
<summary><b>JSON output and events</b></summary>

Without `--json`, stdout is the simulator's UDID and nothing else. With `--json`, it is one object; every key is always there, `null` when it does not apply:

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

- `source.kind` is `build` (with the checkout's `commit`), `release` (with `repository`, `release`, `asset` and the `version` it was downloaded at) or `local` (with `path`, the absolute path `--app` named; `app` is then that `.app` folder, or the `.app` unpacked from that archive).
- `fresh` is true when the app started with no data: a new simulator, `--fresh`, or an app that was not installed.
- `needs` is what the worktree's [needs file](#pfxrun-needs) listed on a `--build` run, `[]` when it lists nothing, and `null` on any other run.
- `pid` is what `simctl launch` printed, or `null`. `steps` are the steps that ran, in order, with their seconds.

**Events.** With `--events`, every stderr line is one JSON object:

- `{"event": "start", "step", "label", "values", "watch"}` as a step starts. `label` is the human line, `values` the step's facts (the simulator, the asset, the build folder), and `watch` is `null` or, for a download, `{"path", "total_bytes"}`, the file to watch for progress.
- `{"event": "done" | "failed", "step", "seconds"}` as it ends.
- `{"event": "note", "step", "note", "message", "values"}` for something that happened and did not stop the run; `step` is the step it happened in, or `null`.
- `{"event": "error", "code", "message"}` last, when the run fails.

Steps: `simulator`, `wait_template`, `template`, `template_shutdown`, `clone`, `release`, `download`, `unpack` (the release's asset, or an archive `--app` named, which comes before `simulator`), `wait_products`, `wait_slot`, `wait_permit`, `build`, `boot`, `services`, `services_reboot`, `install`, `privacy`, `tracking_reboot`, `defaults`, `launch`.

Notes: `leftover_deleted`, `leftover_kept` (a gone branch's simulator simctl would not delete), `clone_failed`, `device_changed` (a simulator of the run's name and runtime but another device type was deleted, to be made again; `values` are `simulator`, `udid`, `from` and `to`, the old and new device type identifiers), `services_differ`, `defaults_retry`, `storekit_kept`, `build_skipped` (no `xcodebuild` ran because nothing changed since the last successful build; `step` is `build`, `values` are `scheme` and `slot`), `build` (the build slot's own lines).

</details>

<details>
<summary><b>Exit codes</b></summary>

0 once the app is launched. A failure prints its reason on stderr (`✗ …`, or the `error` event), and with `--json` also `{"error": {"code", "message", "choices"}}` on stdout:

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

</details>

---

### `pfxrun needs`

**Use it when** one task needs a system service its slim simulator has turned off. The app's config turns a base of services off for every run (`simulator.without`). A task that works on push, location or Sign in with Apple turns back on only what it uses, in its own worktree, and every other task keeps the slim simulator.

```
$ pfxrun needs add push location
✓ /Users/me/src/app.worktrees/fix-login needs back: push, location. The next `pfxrun sim --build` from it turns them on.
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

**For an agent.** Before working on a task that uses a capability, add it, then run as usual:

```bash
pfxrun needs add push
pfxrun sim --config acme.json --build --json
```

**Only `--build` reads them.** A `--build` run has a simulator of its own, named after the branch, so its needs change no one else's. A run of the release, of `--app` or of `--udid` shares the app's simulator and keeps the base. A new branch simulator starts with the base less the needs, so its first run reboots nothing; changing the needs later costs that simulator one reboot on its next run.

**Where they live.** In `.pfxrun/needs` at the worktree's root, one word per line, `#` for a comment, beside a `.pfxrun/.gitignore` of `*`. Git never sees the folder, so no task's needs reach a commit, and `pfxrun build` does not mirror it into a slot. A word is a capability below, or a launchd service by its own name (it has a dot, `com.apple.apsd`). Any other word is refused, with every capability listed: by `pfxrun needs` with exit 1, and by `pfxrun sim --build` with 116 (`needs_invalid`) before it touches a simulator.

<details>
<summary><b>All capabilities</b></summary>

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

</details>

---

### `pfxrun prepare`

**Use it when** you have just made a worktree and want Xcode (or `xcodebuild`) to open it without resolving every Swift package again. Running it twice changes nothing.

```
$ pfxrun prepare /Users/me/src/app.worktrees/fix-login
✓ Copied Xcode's workspace settings from the main checkout
✓ Seeded Swift packages for Xcode and xcodebuild from the main checkout — an APFS clone, nothing to download
```

What it does:

1. **Settings.** When the main checkout keeps its DerivedData workspace-relative (Xcode → Settings → Locations → Relative), that setting (`xcuserdata/<user>.xcuserdatad/WorkspaceSettings.xcsettings`) is copied into the worktree, so the worktree builds inside itself too. A worktree that already has its own settings keeps them, and any other setting is not copied: the worktree then builds in Xcode's DerivedData root.
2. **Donor.** The resolved packages come from a checkout of the same repository that has them, the main checkout first; a slot's checkout is never one. With none, prepare says so and does nothing else.
3. **Seed.** The donor's `SourcePackages` is cloned (APFS `clonefile`) into the folder Xcode will use for the worktree, `<DerivedData root>/<name>-<hash>` named the way Xcode names it, or `<relative root>/<name>` for a workspace-relative one, and the paths in its `workspace-state.json` are rewritten to the worktree's. When the relative root lies inside the worktree, `xcodebuild`'s own `<root>/SourcePackages` is seeded too. A folder that already holds packages is left as it is (`exists`).

A worktree without an Xcode project or workspace, or with only a `Package.swift`, is left alone. A seed that fails is a warning, never a failure: Xcode then resolves the packages itself.

<details>
<summary><b>JSON output</b></summary>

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

</details>

---

### `pfxrun forget`

**Use it when** a worktree goes away. It removes the build state that belongs to that worktree only: its DerivedData and the simulators `pfxrun sim --build` made for its branch. Run it before or after the worktree's folder is gone.

```
$ pfxrun forget /Users/me/src/app.worktrees/fix-login --dry-run
3.1 GB  DerivedData  Acme-fpcqhebjbecxvegaxbcqemnobqph  ~/src/app.worktrees/fix-login/Acme.xcodeproj
1.2 GB  DerivedData  DerivedData  ~/src/app.worktrees/fix-login/Acme.xcodeproj
 96 MB  simulator    Acme live fix-login  (Shutdown)
4.4 GB in the worktree's build data and simulators would go.
Nothing removed — re-run with --yes to remove it.
```

What goes:

- **DerivedData.** Every folder in Xcode's DerivedData root whose `info.plist` names a workspace inside the worktree (`standard`), and the workspace-relative DerivedData the worktree's settings keep inside it (`workspace_relative`). A folder of another worktree nested inside this one stays.
- **Simulators.** Those named after the worktree's branch with a `simulator.name` recorded for its repository: the branch's own and its `--instance` ones. A booted one is shut down first.

What never goes:

- The app's own simulator, instances without a branch, the template, and every other branch's.
- Any simulator at all when there is no record for the repository. When two branches name the same simulator (`fix/login` and `fix-login`), neither's is touched.
- The main checkout's build data (`main_checkout`): it is what new worktrees are seeded from.

**Already deleted the folder?** Pass `--branch <name>` and run forget from inside the repository. Without `--branch`, only DerivedData goes.

<details>
<summary><b>JSON output</b></summary>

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

</details>

#### Orphaned build data

What a worktree left behind when it went without `pfxrun forget`. Like `pfxrun slots orphans`, this works from any folder, across every repository:

```
$ pfxrun forget --orphans --dry-run
6.2 GB  DerivedData  Acme-ekefurhpzfvpsvgfcufnacleajiu  ~/src/app.worktrees/old-thing/Acme.xcworkspace
 88 MB  simulator    Acme live old-thing  (Shutdown)
6.3 GB in build data and simulators nothing uses any more would go.
Nothing removed — re-run with --yes to remove it.
```

<details>
<summary><b>What counts as an orphan, and JSON</b></summary>

- A DerivedData folder in Xcode's root is an orphan when the workspace its `info.plist` names is definitely gone; one pfxrun cannot look at (a permission error, an unmounted volume) does not count.
- A simulator is an orphan when it is shut down, carries a recorded `simulator.name` with a branch after it, and no recording repository has that branch any more (or the repository itself is gone). When pfxrun cannot read a recording repository's branches, it takes none of that name's simulators.
- Naming DerivedData folders by path, or simulators by UDID or device folder, removes only those (`pfxrun forget --orphans A1B2C3D4-0000-1111-2222-333344445555 --yes`); a name the scan did not find as an orphan is refused (`target_not_found`) with the real orphans as choices.
- `--json` prints `{"dry_run", "derived_data_root", "scanned": {"derived_data", "simulators"}, "simulator_names", "derived_data": […], "simulators": […], "total_bytes", "reclaimed_bytes"}`, with the items shaped as above and biggest first. `scanned` counts the folders and simulators looked at (`simulators` is `null` when simctl could not list them, and `0` with no recorded name); a simulator's `repository` is `null` when several repositories recorded its name.

</details>

---

### `pfxrun xcodebuild` and the shim

**Use it when** a tool runs plain `xcodebuild` itself: an editor extension, fastlane, a script, an agent. Such a tool never types `pfxrun build`, so it still builds cold in the worktree's own DerivedData.

`pfxrun xcodebuild <arguments>` stands in for `xcodebuild <arguments>`: the same arguments, output and exit code, but the build runs in a warm slot wherever it can. The **shim** is a tiny script named `xcodebuild` that calls it. It is opt-in: nothing goes through pfxrun until you put the shim first on a tool's `PATH`, and pfxrun never does that for you.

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

<details>
<summary><b>When it runs <code>xcodebuild</code> directly, without a slot</b></summary>

Wherever a slot cannot do what xcodebuild would, pfxrun runs `/usr/bin/xcodebuild` with the original arguments, in the caller's folder and environment:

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

</details>

---

### JSON and refusals

Under `--json`, stdout carries only the JSON, and pfxrun's other lines go to stderr. Every key is always present, with `null` for what is absent.

A refusal prints `{"error": {"code", "message", "choices"}}` on stdout and exits 1. `choices` is `null` or `{"flag", "options": [{"value", "label"}…]}`: the values a caller can re-run with. Codes: `not_a_repository`, `confirmation_required`, `target_missing`, `slot_not_found`, `target_not_found`, `main_checkout`. `pfxrun sim` prints the same shape but exits with [its own codes](#pfxrun-sim).

## Configuration

### Settings

`~/.config/pfxrun/config.json`, when it exists. There is no command to write it; edit it by hand. Unknown keys are ignored; a file that does not parse makes `pfxrun build` exit `101`.

```json
{ "slots": 3, "slotJobs": 3, "slotWait": 1800, "slotsSize": 60 }
```

| Key | Default | Meaning |
|---|---|---|
| `slots` | `3` | Build slots per repository, 1–16; a number outside that is clamped |
| `slotJobs` | `3` | `pfxrun build` commands running at once on the machine, across repositories, 1–32 |
| `slotWait` | `1800` | Seconds `pfxrun build` waits for a slot, and then for a permit, before it exits 110 |
| `slotsSize` | `60` | Gigabytes a repository's slots and their shared compilation cache may take before [`slots trim`](#pfxrun-slots) removes the free ones used longest ago; a fraction is allowed, `0` turns it off |

### Environment

| Variable | Effect |
|---|---|
| `PFXRUN_SLOTS` | the slot root, instead of `~/Library/Developer/pfxrun/slots` |
| `PFXRUN_DERIVED_DATA` | Xcode's DerivedData root for `prepare`, `forget` and `pfxrun xcodebuild`, instead of Xcode's own setting (`defaults read com.apple.dt.Xcode IDECustomDerivedDataLocation`) or `~/Library/Developer/Xcode/DerivedData` |
| `PFXRUN_SLOT_DERIVED_DATA` | set by pfxrun for the command it runs in a slot; a `pfxrun build` or `pfxrun xcodebuild` that sees it runs in place |
| `NO_COLOR` | no colour in pfxrun's own lines |

### Where the slots live

`~/Library/Developer/pfxrun/slots`, or the folder `PFXRUN_SLOTS` names. Inside it there is one folder per repository, `<name>-<hash>`, named after the repository's main checkout (its folder name and the first 8 hex digits of the SHA-256 of its path). So every worktree of a repository finds the same slots, and two checkouts with the same folder name share none. `permits/` holds the machine-wide build permits.

## FAQ

<details>
<summary><b>My first build with pfxrun was just as slow. Is it working?</b></summary>

Yes. The first `pfxrun build` in a repository fills slot 1 the way any first build does. From then on every worktree of the repository starts warm. A second slot is made only when two builds overlap; its first build is cold too, unless the project turns on Xcode's compilation cache, which all slots of a repository share.

</details>

<details>
<summary><b>Does the Xcode window build in a slot?</b></summary>

No. Xcode builds in its own DerivedData, and pfxrun does not change that. For the Xcode window, [`pfxrun prepare`](#pfxrun-prepare) makes a new worktree's packages ready in a second, and [`pfxrun forget`](#pfxrun-forget) gives the space back when it goes.

</details>

<details>
<summary><b>How much disk will this take?</b></summary>

About one DerivedData and one SwiftPM build folder per slot, plus one compilation cache shared by the repository's slots: 3 slots at most by default, however many worktrees you have, and no more than 60 GB per repository, which `slotsSize` in the [settings](#settings) changes. `pfxrun slots --size` shows the numbers, and `{"slots": 1}` keeps it to one slot. See [What it costs](#what-it-costs).

</details>

<details>
<summary><b>A build is waiting, or exited with 110.</b></summary>

Every slot was busy, or `slotJobs` builds were already running on the Mac. A waiting build names who holds each slot and gives up after `slotWait` seconds (30 minutes by default). `pfxrun slots` shows the holders. A crashed build never leaves a slot stuck: the lock goes with the process that held it.

</details>

<details>
<summary><b>Will <code>pfxrun sim</code> or <code>forget</code> delete my own simulators?</b></summary>

No. Both go only by the names your config's `simulator.name` produces.

- `pfxrun sim --build` cleans up only shut-down simulators of branches git no longer lists.
- `pfxrun forget` deletes the simulators of the one worktree's branch you named, shutting a booted one down first.
- Neither ever touches the app's own simulator, an instance without a branch, or the template. With no record of the repository, `forget` deletes no simulator at all.

</details>

<details>
<summary><b>I get an error about <code>-derivedDataPath</code>.</b></summary>

`pfxrun build` refuses your own `-derivedDataPath` (exit 101): the slot keeps its own build data, and that is what keeps it warm. Drop the flag, and use `--products <dir>` if you need the app in a folder of the worktree. `pfxrun xcodebuild` takes the flag off for you and clones the products there instead.

</details>

<details>
<summary><b>The build wrote <code>Package.resolved</code>, but my worktree did not change.</b></summary>

Files a command writes into the slot's source are named on stderr, not copied back; the next mirror puts the worktree's version back. To change `Package.resolved`, resolve the packages in the worktree itself.

</details>

<details>
<summary><b>Does it run on an Intel Mac?</b></summary>

There is no Intel binary, because macOS 26 is the last release for Intel Macs. You can [build it from source](#build-from-source).

</details>

## Build from source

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

`pfxrun` shells out to `git` and `du`; `pfxrun sim` to `xcrun`, `tar`, `plutil` and `sqlite3` (and `gh` for an app from a GitHub release); `pfxrun prepare` and `forget` to `defaults`, `plutil` and `xcrun`. Everything else is the Zig standard library.

<details>
<summary><b>CI and releases</b></summary>

`.github/workflows/ci.yml` runs the tests and the build on every pull request into `master`. It pins the Zig version and the runner image on purpose, so the gate only goes red because of a change in this repository; both pins are one-line bumps, and the Zig pin has to match this section.

On a push to `master`, once both pass, it also makes the release build (`ReleaseFast`, for the M1 baseline CPU, with the commit in `--version`) and publishes it to the `latest` prerelease (`install.sh --edge`). When the version in `build.zig.zon` has no `v<version>` release yet, the same push publishes it as the stable release and updates the formula in [pfriedrix/homebrew-tap](https://github.com/pfriedrix/homebrew-tap): bumping the version in a merged pull request is what releases it.

</details>

### Project layout

```
src/
  main.zig          usage text, argument parsing, dispatch
  app.zig           the context every command takes: allocator, io, environment, ui
  commands/         one file per subcommand: build, forget, needs, prepare,
                    shim, sim, slots, test, xcodebuild
  slot/             the build slots: acquire, args, env, home, lock, orphans,
                    output, products, state, sync, trim
  sim/              the simulator run: capabilities, config, defaults, devices,
                    json, names, needs, plist, record, report, services
  swiftpm/          the test digests: manifest (dump-package's JSON), graph
                    (a test target's closure), digest, passed (what passed)
  xcode/            a worktree's Xcode state: derived (DerivedData folders),
                    packages (the seed), plist, settings (workspace settings),
                    workspace (finding the project)
  config.zig        ~/.config/pfxrun/config.json
  disk.zig exec.zig git.zig refusal.zig ui.zig
```

## License

MIT. See [LICENSE](LICENSE).
