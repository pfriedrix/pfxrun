# CLAUDE.md

Working notes for an agent editing this repo. `README.md` is the user-facing manual — what
each command does and why it behaves that way lives there, and is not repeated here.

`pfxrun` is a single Zig binary, macOS only, pinned to **Zig 0.17.1**. It shells out to `git`
and `du`, `sim` to `xcrun`, `tar`, `plutil`, `sqlite3` and (for a release app) `gh`, `xcodebuild`
to `/usr/bin/xcodebuild`, and `prepare` and `forget` to
`defaults`, `plutil` and `xcrun`; everything else is the Zig standard library and libc
(`clonefile`, `flock`).

**This repository is public.** Test fixtures, README examples, commit messages and PR bodies use
invented data only — `/Users/me/src/app`, `Acme.xcodeproj`, scheme `App`, generic English names.
Never paste what a run on a real machine printed: repository names, paths, user names, hashes.
A live check informs the code; its values stay out of the repo.

## Commands

Run from the repo root:

```bash
zig build test --summary all       # unit tests
zig build                          # debug binary → zig-out/bin/pfxrun
zig build -Doptimize=ReleaseFast   # what PATH should be serving
zig build run -- slots             # run without installing
```

`zig build test` runs the tests through `src/test_runner.zig`, which times every test and ends with the ten slowest, locally and in CI; it fails the step on a failed test, a leak or a logged error, as Zig's default runner does.

`zig build test` compiles every module but never links the executable, so it cannot tell
you that `pfxrun` still builds — run `zig build` too. That is exactly what
`.github/workflows/ci.yml` does on every PR into `master`, on a pinned `macos-15` runner
with Zig pinned to `0.17.1`. Bumping the Zig version means editing the pin in that workflow (`ZIG_VERSION` and its `ZIG_SHA256` from ziglang.org's download index)
**and** README's Build section — both are commented as having to match.

The version lives once, in `build.zig.zon`: `build.zig` imports it and hands it to the binary
through build options, with an optional `-Dcommit` that `--version` prints as `0.2.0+abc123def`.
A push to `master` makes the release build; its `publish` job replaces `pfxrun.tar.gz` and
`pfxrun.tar.gz.sha256` on the `latest` prerelease (`install.sh --edge`), and when the zon version
has no `v<version>` release yet, publishes that stable release too. So a version bump in a merged
PR is the release, and a PR that should not release leaves the version alone. The `homebrew` job
then rewrites `Formula/pfxrun.rb` in `pfriedrix/homebrew-tap` and commits only a change, through
the `TAP_DEPLOY_KEY` secret (a write deploy key of that repository); rotating the key means a new
deploy key there and the secret here.

Things there that look tidier the wrong way. The build takes `-Dcpu=apple_m1`, not
`-Dtarget=aarch64-macos` as a Zig cross build usually would: a non-native target finds no SDK
to link libc against. `install.sh` runs as `curl … | bash`, so bash reads the script from the
same stdin its commands inherit: every command in it that could read stdin takes `< /dev/null`,
or the first one that does swallows the rest of the script. It downloads with `curl`, never a
browser's way: `curl` sets no quarantine attribute, so the unsigned binary runs. The binary lands
by `mv` from a staging folder in the same directory, never by extracting over it: a signed Mach-O
rewritten in place is killed at its next launch. `PFXRUN_RELEASES` points `install.sh` at another
base URL, `file://` included, which is how to try it without a release.

Never try a change against the real slot root: every manual run sets `PFXRUN_SLOTS` to a
scratch folder.

## Layout

`src/` holds the units — one concern per file (`git.zig`, `disk.zig`, `exec.zig`,
`refusal.zig`, `ui.zig`, `config.zig`), and `src/slot/` the units of the build slots
(`acquire`, `args`, `env`, `home`, `lock`, `orphans`, `output`, `products`, `state`,
`sync`, `trim`), `src/sim/` the units of the simulator run (`capabilities`, `config`, `defaults`, `devices`,
`json`, `names`, `needs`, `plist`, `record`, `report`, `services`), `src/swiftpm/` those of `pfxrun test`
(`digest`, `graph`, `manifest`, `passed`), and `src/xcode/` those of a worktree's Xcode
state (`derived`, `packages`, `plist`, `settings`, `workspace`). `src/commands/` holds one file
per subcommand, composing those units.
Shared behavior belongs in a `src/` module with its own tests, not inside a command file.

A subcommand is wired in three places, and a change to its flags usually touches all three:

1. the `usage` string literal in `src/main.zig` (the help text is hand-written, not derived),
2. a `<name>Command` / `<name>Opts` function in `src/main.zig` that parses argv into the
   command's `Opts`,
3. `Opts` plus `pub fn run(app, opts)` in `src/commands/<name>.zig`.

`dispatch` in `src/main.zig` maps the first argument to those functions. Every action is
named explicitly — there is no default command and no magic dispatch. `build`, `sim` and
`xcodebuild` are taken before `dispatch`, because they exit with their own codes rather than 0
or 1. The shim reaches pfxrun as `pfxrun xcodebuild …`, never by the name it was invoked under.

`app.App` (`src/app.zig`) is the context every command takes by value: `gpa`, `io`,
`environ`, `ui`. There are no globals and nothing reads the environment directly — go
through `app.environ`.

`app.gpa` is the **process arena** from `std.process.Init`, so command-path allocations
live until exit and are generally not freed. Tests are the leak-checked side of that.

## Tests

Tests are in-source: a `test "…"` block at the bottom of the module it covers. There is no
`tests/` directory and no separate test target — `build.zig` defines the single `test` step
over a test module rooted at `src/main.zig`.

**The trap that matters here:** Zig collects tests only from files the test root reaches, and
`src/main.zig`'s bottom `test { … }` block names every module by hand. A file missing from
that list contributes **zero** tests and `zig build test` still reports success. If you add
a source file, add its `_ = @import("…")` line there in the same change, and sanity-check
the pass count moved.

Conventions inside a test:

- `std.testing.allocator` for the allocator (leak-checked; free everything, or wrap it in an
  `ArenaAllocator` for the test's duration).
- `std.testing.io` for the `Io` parameter, `std.testing.tmpDir(.{})` for anything on disk.
- No test runs the real `git`. Every git call in pfxrun goes through `git.Git`, whose runner
  comes from `App.git` (null in the CLI, which spawns `git`). Tests pass `Fake` from
  `src/fake_git.zig`: a model of repositories (main checkout, linked worktrees, branches, a
  HEAD per worktree, commits as snapshots of files) that answers exactly the commands pfxrun
  issues, logs each as `git -C <folder> <args>` (`called`, `log`), checks a worktree out on
  disk on `worktree add` and moves a slot's HEAD on `reset --mixed`. It reads only a plain name
  or `name/` from `.gitignore`. A command it has no model of is logged as an error, which fails
  the run: extend the model rather than guessing an answer. Tests assert the commands sent and
  what pfxrun does with the answers, never git's own behaviour.
- Never let a test touch real state under `$HOME`. Build a `std.process.Environ.Map` and set
  `HOME` to a temp folder and `PFXRUN_SLOTS` to one inside it, and for `prepare` and `forget`
  `PFXRUN_DERIVED_DATA` too: without it they read Xcode's real DerivedData root.
- No test launches the command or tool pfxrun runs. `exec.launch` starts every one of them (the
  command in a slot, a direct `xcodebuild`, `forget`'s `xcrun`, the `du` behind `disk.usage`), and
  its launcher comes from `App.launcher` (null in the CLI, which spawns the process). Tests pass
  `Fake` from `src/fake_exec.zig`: it records each launch with its argv, folder and environment
  (`of`, `last`, `log`), and answers by the tool's name: `xcodebuild` writes
  `App.app/Info.plist` under its `-derivedDataPath` (`build`, `no_products`), `xcrun simctl`
  answers `list` from `devices` and `delete` by removing `<sims>/<udid>` or refusing, `du -sk`
  sums the files under each path, and anything else exits with `status` after writing `out` and
  `err`, with `{cwd}` replaced by the folder it ran in. Output goes through the sink pfxrun gave
  the launch, so a slot's paths are still mapped back to the worktree's. The process mechanics
  (exit codes, signals, the folder, the two streams) are tested once, in `exec.zig`, on `/bin/sh`.
  An `xcrun` or `du` call it has no model of is logged as an error, which fails the run.
- A command is tested through its `run` with an `App` whose `ui` writes into fixed buffers
  (`Bench` in `commands/build.zig` and `commands/slots.zig`). `sim` is tested through `Fake` in `commands/sim.zig` without a process:
  `Opts.runner` answers every tool call in Zig, logs it as `xcrun simctl …`, `git -C …` and so
  on, and keeps the simulator's state in files in the test's folder; `Opts.builder` stands in
  for `build`, logs `xcodebuild <args>` as sim hands them over and writes the products. Its git
  is a table of fake checkouts, not a repository. macOS charges ~60 ms for the first exec of a
  freshly written script, so a script fake per test made these tests a minute long. Its `tar`
  writes the entries a test declared for that archive (`archive`, `holds`, symlinks included)
  into the `-C` folder, so the tests assert the call and what sim does with the result, not
  tar's own reading of a zip. `Opts.clock` gives sim the fake's manual clock: every pause moves
  it by `pause_ms` and nothing sleeps, so a limit is reached after a known number of pauses
  (`pauses`), and StoreKit drops an uninstalled app's configuration after
  `storekit_drop_pauses` of them. A wait that never ends trips a cap on pauses, which fails the
  test instead of hanging the run. A slot's own mechanics are tested in `commands/build.zig`,
  not through `sim`.
- Failure messages carry what a wrong answer costs, not just the mismatch.

Do not "simplify" `build.zig`'s separate `test_mod`: reusing the executable's module makes
`zig build test` reuse the executable compilation and silently run nothing.

## Traps

- **Zig 0.17 API, not 0.14–0.16.** `main` takes `std.process.Init`; `Io` is threaded through
  every I/O call; it is `std.Io.File` and `Io.Dir.cwd()`, not `std.fs.File`. There is no
  `@cImport` (declare a libc function `extern "c"`, as `clonefile` is) and no `**` — repeat with
  `@as([n]u8, @splat('x'))`. Pre-0.17 snippets from memory or the web will not compile.
- **All output goes through `app.ui`** — `info`, `success`, `warn`, `hint`, `fail`,
  `payload`. Never `std.debug.print` outside tests and never a raw stdout write. In machine
  mode the command sets `app.ui.divert = opts.json`, which moves the whole log vocabulary to
  stderr so stdout carries nothing but `ui.payload`. `build` always diverts: its stdout is the
  command's.
- **Every writer is a streaming writer.** `Io.File.Writer.init` writes at an offset it tracks
  from 0, so with stdout redirected to a file that already has lines in it, the first write
  lands over them, and with `> log 2>&1` stdout and stderr overwrite each other. `main` makes
  both writers with `initStreaming`. Going back to `init` compiles and passes every test,
  which capture into fixed buffers.
- **JSON contracts are stable surface.** Every key is always present, absent values are
  `null` rather than dropped, failures come back as `{"error":{"code","message","choices"}}`
  on stdout with exit 1. `slots orphans --json`, `slots remove --orphans --json`, `prepare
  --json` and `forget --json` (both forms) are read by another tool's worktree commands; adding
  a key is cheap, renaming or dropping one breaks it.
- **A refusal returns `error.Failed`; only `main` exits.** `refusal.refuse` prints the reason
  (and, under `--json`, the payload) and hands back `error.Failed`, which `main` turns into
  exit 1 without a second message. `build` is the exception: its refusals return the exit
  code (`build.zig` `code`), because a caller tells pfxrun's failure from the command's by it.
- **Nothing asks.** No picker and no confirm prompt: a removal refuses with
  `confirmation_required` unless `--dry-run` or `--yes` says which was meant, and a choice
  pfxrun cannot make is a refusal with `choices`.
- **`sim` never touches a simulator it did not pick by name.** Its cleanup deletes only shut-down
  simulators named after the config's base name and a branch git no longer lists, and nothing
  when git lists no branch. A change to `sim/names.zig` changes which simulators a caller's
  existing runs find, and which ones the cleanup deletes: the names are a contract with the
  simulators already on a machine.
- **The simulator records are a contract too.** `forget` finds a worktree's simulators only
  through the names `sim --build` wrote to `~/Library/Caches/pfxrun/simulators/`, keyed by the
  repository's main checkout (`git rev-parse --git-common-dir`, so a worktree and its checkout
  write the same record). Changing the file name, its keys or what `main` means leaves every
  existing simulator unfindable, and `forget` then deletes none of them rather than guessing.
  No record means no simulator is touched, on purpose.
- **`names.owner` decides what `forget` may delete.** A name exactly equal to a recorded base,
  or with `": "` after it (the app's own, an instance without a branch, the template), belongs
  to no branch, and the longest matching base wins: with `Acme` and `Acme live` both recorded,
  `Acme live fix-login` is `Acme live`'s, not branch `live` of `Acme`. Loosening it puts the template or another app's simulators within reach.
- **A seeded `workspace-state.json` is rewritten through a JSON parse, never by string
  replacement.** A layout that nests worktrees inside the main checkout (`<main>/.worktrees/…`)
  makes the donor root a prefix of the target root, so a replace of `"/x/App/` by
  `"/x/App/.worktrees/fix-login/` leaves output that still contains the donor prefix, and a
  second pass rewrites it twice. `packages.rewriteValue` touches each string once, by prefix with
  a `/` boundary (`/x/AppOther` is not `/x/App`), and by the *longest* matching prefix rather
  than the first move listed: a workspace-relative donor's `SourcePackages` lies inside the donor
  checkout, so trying the checkout first sends a package path from Xcode's folder to the
  worktree's Xcode folder instead of the root's `SourcePackages`. Measured against a real Xcode:
  the re-serialised file (other whitespace, same values) resolves with no package file changed.
  The DerivedData folder name is `stem-` plus Xcode's MD5-based hash of the workspace path;
  `packages.folderName` was checked against folders Xcode made itself before its fixtures were
  computed. A wrong hash fails silently: the seed lands in a folder Xcode never opens.
- **A workspace-relative DerivedData setting names the root, not the folder.** With
  `DerivedDataLocationStyle` `WorkspaceRelativePath` in
  `xcuserdata/<user>.xcuserdatad/WorkspaceSettings.xcsettings`, Xcode builds into
  `<directory holding the project>/<DerivedDataCustomLocation>/<workspace name>`, with no hash,
  and keeps its module and compilation caches in the root beside that folder;
  `xcodebuild -derivedDataPath <root>` builds into the root itself. `packages.place` therefore
  seeds the subfolder: seeding the root compiles, passes a test written against the root, and
  Xcode resolves every package again. The root's own `SourcePackages` is xcodebuild's, and
  `packages.seedRoot` seeds it as a second copy only when the root lies strictly inside the
  worktree, from the donor's root when it holds packages (`rootDonor`) and its Xcode folder
  otherwise. Xcode's folder's `info.plist` holds a *relative* `WorkspacePath`
  (`../../Acme.xcodeproj`), which `derived.list` would read against the process's cwd; it scans
  only Xcode's shared root, where every path is absolute, so do not point it at a
  workspace-relative root without resolving the path against the folder. `settings.inherit`
  copies the main checkout's file only when it reads as `.relative`: an `AbsolutePath` reads as
  `.standard` like no file at all, yet in the worktree it sends Xcode to a folder under that path
  that neither the seed nor `forget` ever finds. The settings file is found through `USER` from
  `app.environ`; a test that leaves `USER` unset reads none, which keeps the person's own Xcode
  settings out of every other test.
- **The capability vocabulary is checked against a runtime, not derived from one.** Every service
  in `sim/capabilities.zig` was matched against the launchd `Label`s of the iOS 27.2 runtime; a name
  that is not there disables nothing and nothing says so, so a new name is checked the same way.
  Changing a group changes the base of every config whose `simulator.without` names it, so each of
  those templates is made again (about 2 minutes) on its next run. `capabilities.essential` is what
  no group may hold, and a test enforces it: `nanoregistryd` off hangs the boot and `sleepd` off
  makes SpringBoard spin, both measured, though neither name looks essential.
- **The template holds the whole base; a branch clone holds the base less the worktree's needs.**
  `sim` seeds a fresh clone's `disabled.plist` from the list it wants (`services.document`), not
  from the template's file, so the clone's first boot already matches and is not rebooted. Only a
  `--build` run reads `.pfxrun/needs`: the app's own simulator is shared by every other run, and
  needs there would reboot it from task to task.
- **DerivedData orphans need a definitely gone workspace.** `disk.gone` is true only for
  `FileNotFound`/`NotDir`; a permission error or an unmounted volume keeps the folder.
- **`sim` runs `build` in-process.** It passes `build.Opts.log` (the command's output goes to
  `<derived_data>/xcodebuild.log`), `watch` (the waits for a slot or a permit become `wait_*`
  steps) and a `ui.failure` sink (a refusal's reason comes back as text), so none of `build`'s
  own lines land in `sim`'s JSON or events. `build`'s exit code comes back as `sim`'s when the
  build refused; a failed `xcodebuild` is `120`.
- **`pfxrun xcodebuild` runs `/usr/bin/xcodebuild` by its absolute path, never through `PATH`.**
  The shim `pfxrun shim install` writes is an `xcodebuild` on `PATH`, so a lookup finds the shim and
  pfxrun calls itself without end. Tests pass a fake through `Opts.xcodebuild`.
- **xcodebuild takes `-derivedDataPath` only beside `-scheme`, `-testProductsPath` or `-xctestrun`.**
  Without them it builds targets into the project's own `build` folder and fails when given one, so
  `args.takesDerivedDataPath` sends such a call around the slot. Checked against a real Xcode, as was
  where a direct `xcodebuild -showBuildSettings` looks for products: `<root>/<packages.folderName>`,
  or `<setting>/<stem>` with a workspace-relative setting, both from `packages.place`. That is where
  `pfxrun xcodebuild` clones them; a folder computed any other way leaves the app where no tool looks.
- **A slot's xcodebuild compiles into the repository's shared cache.** `args.withSharedCache`
  adds `COMPILATION_CACHE_CAS_PATH=<repo folder>/CompilationCache.noindex` before the trailing
  `-derivedDataPath`, unless the caller names its own. The path is part of every compile command
  of a project with caching on, so moving or renaming it recompiles every slot once; and
  `slots remove --all` takes it only when no slot is busy, because a build writes into it.
- **Exit codes 101–126 are a contract.** Callers that forward to pfxrun tell its own failure
  from the command's by them, so a number keeps its meaning. A new failure gets a new number,
  never a reused one.
- **A slot's environment is a denylist, and it is the build's cache key.** Xcode hashes the
  environment into its build plan, so one variable that differs per terminal or session
  re-plans the build in every worktree and the slot is no warmer than a fresh checkout.
  `slot/env.forCommand` drops git's repository variables and terminal and session ones; a new
  terminal or agent that exports its own per-session variable belongs on that list. The test
  compares `env | sort` from two worktrees and two sessions byte for byte.
- **A slot's SwiftPM folder is a contract with the builds already in it.** `args.withScratchPath` sends
  every `swift build|test|run` in a slot to `<slot>/SwiftPM`, shared by all the slot's packages, so a
  package another depends on is compiled once rather than inside each dependent's `.build`. Renaming
  the folder or giving each package its own recompiles every package once on every machine. Measured
  on Swift 6.4: packages built one after another into one scratch path recompile nothing, as long as
  their `Package.resolved` pins agree; pins that differ re-check-out that dependency on each switch.
  A package's own `.build` in the slot is deleted on its first build, and only when the package lies
  inside the slot's checkout: a `--package-path` outside it points at the caller's folder.
- **`slots trim` is started detached, after the build, at most once an hour.** Measuring 80 GB of slots
  takes about 45 s, so `build` launches `pfxrun slots trim --yes` with `exec.Stdio.detached` (a
  `/bin/sh` that backgrounds it, in a process group of its own so a Ctrl-C on the build does not stop a
  removal halfway) and returns. The hour is the mtime of `<repo>/trim.lock`, which the trim's own lock
  rewrites; a `--dry-run` takes no lock and so does not postpone the next trim. `trim.pick` never
  returns a busy slot or the one used last: removing that one makes the next build cold, and a lone
  slot above the limit would be removed after every build. Tests see the launch in `fake_exec`, with
  `stdio` `.detached`; nothing in a test spawns it.
- **A slot's checkout is a git worktree of the repository.** It is made with
  `git worktree add`, so `git worktree list` in the repository shows it, and git keeps a record
  of its path. Anything that moves a slot must run `git worktree repair` in the moved checkout,
  because a prune drops a record whose path is gone and every later mirror into that slot then
  fails with 114. The mirror resets the slot's index only when the `HEAD` file in the slot's git
  folder (found through `<src>/.git`) names another commit: a reset to the same commit rewrites
  the whole index for nothing, on every build. The git fake keeps those `HEAD` files as git does.
- **A test target's digest is a contract with the passed markers.** `swiftpm/digest.zig` decides what
  `pfxrun test` sees: the files under the folders of the target's closure, the manifests, the root's
  `Package.resolved`, `swift --version` and the arguments. A file a test reads from anywhere else is
  invisible, and the test is skipped after it changes. Adding an input to the digest reruns every
  test target once on every machine; leaving one out skips tests that should run. The digest uses
  paths relative to the worktree, which is what lets one worktree's pass count in another.
- **`dump-package` runs with `--scratch-path` in the repository's `tests/swiftpm`.** Without it SwiftPM
  writes a `.build` folder into each package of the worktree, measured.
- **A slot's record of its last build is only ever written by a build that skipped or succeeded.** `State.built` (what `sim`'s `Skip` option reads) is cleared by every save that does not carry it, on purpose: the save before a command runs, and the one after a `swift`/`xcodebuild` that is not `sim`'s, drop it, so a failed, interrupted or foreign build can never leave a record to skip on. Carrying it into one of those saves turns a skip into serving products of code that is no longer there. The fingerprint of the products is order-independent because directory walks are not ordered.
- **Lock holder JSON is read from a stack buffer** and must be copied before parsing: the
  parsed strings point into it.

## Style

**The Zig sources carry no comments.** No `//!` module headers, no `///` on declarations,
no inline notes. Do not add one to explain a change you are making.

That leaves three places for a "why": the commit message, this file's **Traps** section (for
anything that would bite the next person editing the file), or README (for anything a *user*
of `pfxrun` would want). Reach for `git log -p` and `git blame` when a line looks arbitrary.

Test names carry the rest. A `test "…"` string is a sentence about the behaviour, not a label
for the function: `test "a fresh worktree of a commit the slot already holds mirrors
nothing"` survives the loss of its comment; `test "mirror"` would not.

Default branch is `master`. Branch prefixes: `feature/`, `fix/`, `docs/`, `chore/`. Commits are
Conventional Commits in English, `<type>(<scope>): <subject>`, with no co-author or generated-by
trailer.
