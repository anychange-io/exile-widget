# Exile Widget

macOS system monitor drawn straight onto the wallpaper, top-left: no cards, no borders, no glass.
Made for a black wallpaper.

CPU (per core, P/E) · GPU · memory (Activity Monitor's "Memory Used", pressure, swap) · disk (free space, R/W)
· network · battery and system power draw · processes: the ones currently using CPU (system daemons included,
tagged `root`/`sys`) and the apps holding the most memory, summed with their helpers.

Refreshes every 2 s by default (menu: 1 / 2 / 5 s). Costs about 2% of one core while visible and about 0.5%
while windows cover it, because then it keeps sampling but skips drawing.

## Metal stage (center of the desktop)

A Core Animation view of what the GPU is doing:

- **apps:** which apps are submitting GPU work and what share of GPU time each one gets
  (`AGXDeviceUserClient` → `AppUsage`, the source behind Activity Monitor's GPU column). Particles flow from
  each app to the GPU at a rate set by that share.
- **GPU:** the cores (count from `gpu-core-count`), the tiler and renderer stages, utilisation (averaged at 4 Hz),
  frequency (residency-weighted average across the P-states) and power (IOReport, no root needed).
- **unified memory:** GPU-resident and allocated memory, DRAM power, with particle flows to and from the GPU.
- **frequency strip:** how much time the GPU spent at each frequency step (338–1380 MHz on the M3 Pro).

macOS does not expose per-core GPU activity, not even to root, and the scheduler spreads work across every
core. So all cores glow together at the measured utilisation; each one flickers on its own clock only so
the view looks alive. Compute work (ML, compute shaders) shows up in utilisation but not in tiler or renderer,
which are graphics stages.

Particles and flicker run in the render server, so the app itself costs almost nothing between updates. While
ordinary windows cover the stage, it stops emitting and stops reading GPU data.
Turn it on or off from the menu: *Metal animacija (centar)*.

## Install on a new Mac

```sh
curl -fsSL https://raw.githubusercontent.com/anychange-io/exile-widget/main/install.sh | zsh
```

or by hand:

```sh
git clone https://github.com/anychange-io/exile-widget.git ~/exile-widget
~/exile-widget/install.sh
```

The script installs the Xcode Command Line Tools if they are missing (then run it again), builds the app,
copies it to `~/Applications`, turns on start at login and launches it.
Requires macOS 14 or newer.

Update: `git -C ~/exile-widget pull && ~/exile-widget/install.sh`
Remove: `~/exile-widget/install.sh --uninstall`

## Network flows (right side)

Top-right of the desktop: where the traffic goes. Processes on the left, the ports (services) they talk to on
the right, linked by curves along which particles move the way the data does: downloads towards the process,
uploads towards the port. More and faster particles mean more traffic. Under each port: the servers behind it.

Below: the active connections (process → server · port, ↓/↑ rate) and the ports this Mac listens on, marked
*ka mreži* when reachable from the network (TCP ones in orange) or *samo ovaj Mac* when bound to loopback.

Source: one `nettop -L 1` snapshot (all processes, no root, about 40 ms) per refresh, only while the panel is
visible; rates are differences between snapshots. Server names come from reverse DNS through the system
resolver, cached, never for private addresses (switch it off in the settings). The center stages move into the
space between the widget and this panel and scale down if needed.

## Use

The pulse icon in the menu bar: *Podešavanja…* (⌘,) has a checkbox for every section and its parts (CPU cores,
graphs, memory details, network apps, each part of the right panel, each kind of alert), brightness, refresh
interval and start at login. *Prikaz* in the menu switches whole sections.

**Hold ⌥ (Option)** and the widget takes clicks; let go and it is wallpaper again:

- a process: show in Finder, copy path or PID, quit (SIGTERM) or kill (SIGKILL), both after a confirmation
- an app (memory or network rows): bring it forward, show in Finder, quit it
- disk: largest folders in your home folder (`du -x -d 2`, two levels), storage settings
- header: history, Activity Monitor

The modifier is polled, not watched with an event tap, so no Accessibility permission is needed.

**History** (menu: *Istorija…*, ⌘H): one row every 30 s in
`~/Library/Application Support/Exile Widget/history.sqlite`, kept for 7 days. Charts for 1 h / 6 h / 24 h / 7 days
(CPU, GPU, memory and swap, CPU temperature, network, disk, power) and the processes that were on top the longest.

**Alerts** appear as red lines at the top of the widget and as notifications (allow them in System Settings →
Notifications → Exile Widget): a process above 100% CPU for 10 minutes, critical memory pressure, almost no
disk space, thermal throttling.

From the command line: `~/Applications/Exile\ Widget.app/Contents/MacOS/ExileWidget --login on|off|status`

## Development

```sh
scripts/build-app.sh            # → build/Exile Widget.app
scripts/build-app.sh --install  # → ~/Applications, restarts it
```

Why not WidgetKit: macOS refreshes real desktop widgets about every 15 minutes, which is useless for live metrics.
This app is a borderless, transparent window one level above the wallpaper
(`desktopWindow + 2`, under the Finder desktop icons). It is on every Space and ignores the mouse.

Processes: an unprivileged app can only read the CPU time of its own user's processes, so the list comes from
`/bin/ps` (setuid root) every 2 s and CPU is the delta of cumulative CPU time. Memory is `phys_footprint`
(Activity Monitor's "Memory") where readable, otherwise RSS.
