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

A single small binary with no runtime, for macOS. It shells out to `git` and `du`; everything else is the Zig standard library. Running the built app on per-branch simulators is planned; this release is the build half.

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

### JSON and refusals

Under `--json` stdout carries only the JSON, and pfxrun's other lines go to stderr. Every key is always present, with `null` for what is absent. A refusal prints `{"error": {"code", "message", "choices"}}` on stdout and exits 1; `choices` is `null` or `{"flag", "options": [{"value", "label"}…]}`, the values a caller can re-run with. Codes: `not_a_repository`, `confirmation_required`, `target_missing`, `slot_not_found`, `target_not_found`.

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
  commands/         one file per subcommand: build.zig, slots.zig
  slot/             the build slots: acquire, args, env, home, lock, orphans,
                    output, products, state, sync
  config.zig        ~/.config/pfxrun/config.json
  disk.zig exec.zig git.zig refusal.zig ui.zig
```

## License

MIT — see [LICENSE](LICENSE).
