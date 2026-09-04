# Kelvin — project notes for agents

Menu-bar SMC temperature and fan monitor for the Intel iMac (iMac20,2), with
an iStat-style main window, a Diagnostics panel, and Caffeinator. Plain
`swiftc` build: no SwiftPM, no Xcode project. The shared conventions in
`../CLAUDE.md` apply everywhere; this file is the project-specific layer and
wins where they conflict.

## Layout

- `Sources/*.swift` — the app. Every file in that directory is globbed into
  the build, so a new file needs no registration. `Sources/Helper/main.swift`
  plus `SMC.swift` build the root-owned fan helper (`Contents/Helpers/`).
- `Scripts/build-app.sh` — build + ad-hoc sign into `build/Kelvin.app`. The
  signing identifier is the fixed string `Kelvin` (stable across builds, the
  way Beacon's broker expects). Needs the Faraday xattr dance with a retry
  loop; do not simplify it away.
- `Scripts/shipit.sh` — build → commit → relaunch → push. `-m`, `--only`,
  `--no-relaunch`, `--relaunch`, `--relaunch-only`, `--no-push`. Runs
  `Scripts/secret-scan.sh` on the worktree and again on the staged diff.
- `Scripts/install-agent.sh` — the `gui/$UID` launch agent
  `com.darkstar.Kelvin` (`build/Kelvin.app --caffeinate`; prefers
  `/Applications/Kelvin.app` when one exists). `Scripts/install-helper.sh`
  installs the fan helper from a terminal.
- `VERSION` — the marketing version (`CFBundleShortVersionString`). Edit it by
  hand to bump. `CFBundleVersion` is the git commit count and `KelvinGitCommit`
  the short hash (`-dirty` when the tree had uncommitted changes), both
  stamped by `build-app.sh`. A binary shipped by `shipit.sh` always reports
  the parent commit `-dirty`, because the build runs before the commit.

## Build, ship, relaunch

```
Scripts/build-app.sh                       # just build
Scripts/shipit.sh -m "Subject"             # build, commit, relaunch, push
Scripts/shipit.sh --relaunch-only          # rebuild + restart, no commit
launchctl kickstart -k gui/$UID/com.darkstar.Kelvin   # restart by hand
```

- Relaunch only Kelvin. It is not a Beacon daemon; nothing else needs to move.
- The running app is whatever the launch agent points at. After moving the
  bundle, re-run `Scripts/install-agent.sh`; `shipit.sh` warns when the agent's
  program is not the build it just made.
- Kelvin quits a second copy of itself at launch (keeps the older one), so a
  manual `open` while the agent's copy is running does nothing visible.
- Commit and push only when asked. Scope commits to what you changed
  (`--only PATH`), never `git add -A` by hand; `build/` is ignored and must
  stay so.

## Diagnostics and debugging

- `~/Library/Logs/Kelvin/kelvin.log` (2 MB rotate, one `.1`) and the unified
  log under subsystem `com.darkstar.Kelvin`. Launch line (version, build,
  commit, pid, previous run clean or not), 5-minute heartbeat, `SPIKE`
  reports when own CPU tops 30% over 2 s (with the previous minute of samples
  and every NSWindow + its view count), `slow refresh` phase timings over
  250 ms, clean-exit line. All in `Sources/Diagnostics.swift`.
- Query the unified log with `/usr/bin/log show --predicate 'subsystem ==
  "com.darkstar.Kelvin"' --last 2d`. Bare `log` is a zsh builtin and prints
  "too many arguments" or nothing.
- Crash reports land in `~/Library/Logs/DiagnosticReports/Kelvin-*.ips`;
  CPU-limit reports (`cpu_resource.diag`) in `/Library/Logs/DiagnosticReports/`.
  Read the log around the report's timestamp first.
- Symbolicating: confirm `dwarfdump --uuid build/Kelvin.app/Contents/MacOS/Kelvin`
  matches the report's `slice_uuid`, then
  `atos -o build/Kelvin.app/Contents/MacOS/Kelvin -arch x86_64 -l 0x100000000 0x1000XXXXX`.
  A Swift trap lands on a `ud2` pad; `objdump -d` the function and grep for the
  branch that targets that address to find which check fired.
- Two open items as of 2026-09-04: the AppKit layout CPU storms (two
  `cpu_resource.diag` reports, ~53% CPU for three minutes, heaviest stack 100%
  `NSWindow layoutIfNeeded`) are not explained yet — the diagnostics above
  exist to catch the next one. `GPUSampler` converts Doubles to `UInt64` with
  the plain initializer, which traps on a negative or oversized value.

## Gotchas (each cost real time)

- Never add two kernel counters with `+`. `proc_pid_rusage` handed back a
  disk counter near 2^64 and `read + written` trapped the app (SIGILL,
  2026-09-03). Test each side with `||`, and total with
  `addingReportingOverflow` saturating to `.max`. Same rule for anything from
  nettop, `if_data`, IOKit statistics.
- The `MenuBarExtra` label must observe only `MenuBarState` (three deduped
  fields), never `Monitor` or `Caffeinator`: macOS 26 leaks Observation
  registrations on every label re-render, and a 2 s tick grew to ~1M leaked
  registrations, 2 GB RSS, and 30 s menu opens after five days. Check with
  `heap <pid>` for `ObservationRegistrar` storage counts if it recurs.
- The AppleSMC parameter struct is 80 bytes with C padding; Swift packs it to
  76 unless the pad bytes are spelled out, and a short struct fails with
  `kIOReturnBadArgument`. See the `_pad` fields in `SMC.swift`.
- SMC writes (fan modes, RPM) are root-only. They go through the setuid
  helper at `/usr/local/libexec/kelvin-smc-helper`, which must live on the
  root volume (`/Volumes/Faraday` is nosuid). Nested bundle binaries are
  signed before the bundle that contains them.
- `caffeinate -u` without `-t` is a five-second assertion; every session
  carries `-w <Kelvin pid>` so a crash never leaves the Mac awake.
- `Timer.scheduledTimer` runs in the default mode only; the watchdog timer is
  added to `.common` deliberately so it samples through menu tracking and
  slider drags. Keep the two behaviours distinct.
