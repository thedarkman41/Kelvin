# Kelvin

Menu-bar temperature monitor for Intel Macs. Reads the SMC directly (no helper,
no kext) and shows every temperature sensor, the fans, and a small diagnostics
readout.

* **Menu bar** — hottest CPU die next to a thermometer; click for the popover:
  fan mode, fan RPM against its min/max range, GPU name, and the full sensor
  list grouped the way iStat groups it.
* **Main window** (`Show Main Window`) — sidebar by category (All, CPU, GPU,
  LCD, Logic Board, Memory, Power Supply, Thunderbolt), one bar per sensor on a
  0–110 °C scale with a tick at the session peak, average computer/CPU in the
  header, the fan panel, and Diagnostics.
* **Units** — °C / °F next to the Temperatures header, applied everywhere: the
  sensor lists, the averages, the menu bar, and the fan control thresholds.
* **Diagnostics** — a card per subsystem plus three lists:
  * **CPU Load** — busy percent, user/system split, 1/5/15-minute load averages.
  * **Memory** — used vs total, app/wired/compressed split, cached files, swap,
    and a memory-pressure figure.
  * **GPU** — device utilisation, activity, core clock, VRAM, and package power,
    read from the accelerator's `PerformanceStatistics`.
  * **Power Draw** — system wattage with the CPU package and GPU rails, from the
    SMC's `P…` keys.
  * **Network** — live down/up rates and since-boot totals per interface.
  * **Storage** — capacity bar, S.M.A.R.T. verdict, and machine-wide bytes read
    and written since boot (from `IOBlockStorageDriver`).
  * **Top Disk Activity** — the five processes moving the most bytes right now,
    each with its lifetime read/write totals.
  * **Top Network Processes** — the same, per process, via `nettop`.
  * **Uptime & Startup** — time since last boot, when it booted, and how long
    startup took: kernel → login window, and kernel → desktop (which includes
    any time spent at the login screen).

  Everything here is readable without privileges: Mach host statistics,
  `getifaddrs`, the IORegistry, SMC rails, and two short-lived helpers
  (`nettop` every ~10 s, `diskutil` every ~5 min) run off the main thread.

## Build, run, ship

```
Scripts/build-app.sh                 # build + sign into build/Kelvin.app
open build/Kelvin.app
Scripts/shipit.sh -m "Subject"       # build, commit, relaunch, push
Scripts/shipit.sh --relaunch-only    # rebuild and restart, commit nothing
```

`build/Kelvin.app --window` opens straight to the main window;
`--fan-control` opens the fan control sheet for the first fan.

The marketing version is the `VERSION` file; bump it by hand. The build
stamps `CFBundleVersion` with the git commit count and `KelvinGitCommit` with
the short hash (`-dirty` when the tree had uncommitted changes), and the
diagnostics log's launch line reports all three. `shipit.sh` builds before it
commits, so a shipped binary names the parent commit `-dirty` — the commit
the script made right after. See `AGENTS.md` for the working notes.

## Caffeinator

A row between the Fans header and the fan itself, driven by `caffeinate(8)`:

* **Click the cup** — on holds the Mac awake (steaming cup), off lets it sleep
  again (empty cup). The subtitle shows the remaining time, or "Awake
  indefinitely".
* **Right-click → Settings…** — default duration (indefinite, 5m … 5h),
  *Activate when starting Kelvin*, *Deactivate when device goes to sleep
  manually*, and *Keep apps active*.

Kelvin always passes `-d -i` (display and system idle sleep), because bare
`caffeinate` only blocks idle sleep. *Keep apps active* adds `-u`, which the man
page says defaults to a five second assertion unless `-t` is given — so an
indefinite session with that option on carries an explicit week-long timeout,
renewed each launch. Every session also carries `-w <Kelvin's pid>`, so if Kelvin
quits or crashes the assertion dies with it instead of leaving the Mac awake.

Drop `caffeine-on.png` / `caffeine-off.png` in `Resources/` to replace the drawn
cups, the same way `fan.png` replaces the fan badge.

## Start at login

```
./Scripts/install-agent.sh
```

Writes `~/Library/LaunchAgents/com.darkstar.Kelvin.plist` and starts it now. The
agent runs Kelvin with `--caffeinate`, so a login session comes up with
Caffeinator already on regardless of the saved preference — clicking the cup
still turns it off for that session. No sudo: it is a `gui/$UID` agent in your
own LaunchAgents folder.

Kelvin's own agent has no `KeepAlive` — quitting from the popover should mean
quit, not "relaunch instantly". Instead the installer adds a second, tiny agent
for **Kelvin Launcher**: a stub that keeps a faded coffee cup in the menu bar
whenever Kelvin is not running. Click it and its one menu item, **Launch
Kelvin**, starts Kelvin through the launch agent, with the same `--caffeinate`
it gets at login. The two icons cross-fade: the stub's cup fades out over 0.45 s while Kelvin's
own status item comes up wearing the same cup and dissolves into the
thermometer, so the hand-off reads as one icon changing rather than one
vanishing and another appearing. They are separate processes in separate menu
bar slots, so it is a hand-off rather than a true dissolve in place — the two
fades are simply timed together. That stub *does* have `KeepAlive`, because it is meant to always be
there; it has no timers beyond a five second safety poll and no windows. `./Scripts/install-agent.sh --uninstall` removes both agents. Re-run the
installer after moving the app; the plist holds an absolute path, preferring
`/Applications/Kelvin.app` over `build/`.

If you also ticked **Start Kelvin at Login** in the `⋯` menu, untick it — the
agent does the same job. Kelvin now quits a second copy of itself at launch
(keeping whichever started first), so the two can't fight over the fans, but
one launcher is tidier than two.

## Fan control

Right-click a fan row — in the popover or the main window — and pick **Change
Fan Control…**:

* **Automatic** — the SMC owns the fan, which is how it ships.
* **Constant RPM value** — hold a speed, slider or typed, clamped to the fan's
  own min/max.
* **Sensor-based value** — pick any sensor Kelvin reads and give it two
  temperatures; the fan ramps linearly from its minimum RPM at the lower one to
  its maximum at the upper one, re-evaluated every two seconds.

Custom control is saved per fan and restored on the next launch. The Fans
header's System / Max / Auto Max still overrides everything while it is set to
Max or while Auto Max is engaged. A fan under custom control is labelled in both
the popover and the main window, and the right-click menu grows a **Back to
Automatic** item.

## Diagnostics log

Kelvin keeps its own breadcrumb trail so a crash or a CPU spike can be read
back after the fact:

```
tail -f ~/Library/Logs/Kelvin/kelvin.log
log show --predicate 'subsystem == "com.darkstar.Kelvin"' --last 2d
```

The file rotates at 2 MB (one `.1` kept). It carries a launch line (version,
pid, arguments, and whether the previous run exited cleanly), a heartbeat
every five minutes, a `SPIKE` report whenever Kelvin's own CPU tops 30% over
a two-second window (then every ten seconds while it lasts) with the previous
minute of samples and an inventory of every window, a `slow refresh` line for
any sensor refresh over 250 ms, and a clean-exit line. Each sample shows
whole-process and main-thread CPU, physical footprint, thread count, main
run-loop turns per second, stalls of the main thread over half a second, and
how many times each top-level SwiftUI view's body was evaluated. See
`Sources/Diagnostics.swift`.

## Notes

* Sensor keys are Intel SMC keys (`TC0c`…`TCXc`, `TG0D`, `Tm*`, `TM*`, …).
  Keys the machine doesn't publish are dropped at launch, so the list
  self-trims on other Macs. The `⋯` menu in the main window header has
  **Show unmapped sensors**, which appends every other `sp78` temperature key
  by raw key name — useful for identifying sensors on a model that isn't
  mapped yet.
* **Fan control needs root, once.** `System` / `Max` / `Auto Max` and the custom
  per-fan controls write the SMC keys `F<n>Md` and `F<n>Tg`, and the kernel
  rejects SMC writes from a normal user. Kelvin ships a small helper inside the
  bundle (`Contents/Helpers/kelvin-smc-helper`) and sets it up from the app:
  click **Set Up…** on the yellow banner, or the `⋯` menu's **Set Up Fan
  Control…**, or just pick a custom control and press OK. macOS asks for an
  administrator password once; the helper is copied to `/usr/local/libexec`
  owned by `root:wheel` mode `4755`, and from then on every launch of Kelvin
  drives the fans with no prompt at all. Kelvin itself keeps running as you.

  The helper accepts five commands and touches nothing but fan keys, and it
  clamps any requested RPM to the fan's own min/max inside the privileged
  process. Remove it from the `⋯` menu (**Remove Fan Control Helper…**) or with
  `sudo rm /usr/local/libexec/kelvin-smc-helper`. `Scripts/install-helper.sh`
  does the same install from a terminal if you prefer.

  **Start Kelvin at Login** in the `⋯` menu registers the app as a login item,
  so a saved fan curve is back in force after a reboot without opening anything.

  Auto Max pins the fans at maximum when a CPU or GPU sensor hits 90 °C and
  hands them back at 82 °C.
* The kernel struct passed to `AppleSMC` is 80 bytes with C padding; Swift packs
  it to 76 unless the pad bytes are spelled out, and a short struct makes the
  call fail with `kIOReturnBadArgument`. See the `_pad` fields in `SMC.swift`.
