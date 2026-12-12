# Exile Widget

macOS system monitor drawn straight onto the wallpaper, top-left: no cards, no borders, no glass.
Made for a black wallpaper.

CPU (per core, P/E) · GPU · memory (Activity Monitor's "Memory Used", pressure, swap) · disk (free space, R/W)
· network · battery and system power draw. Refreshes every second at about 1% CPU.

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

## Use

The pulse icon in the menu bar shows and hides sections, sets the brightness (100–40%) and turns start at login on or off.

From the command line: `~/Applications/Exile\ Widget.app/Contents/MacOS/ExileWidget --login on|off|status`

## Development

```sh
scripts/build-app.sh            # → build/Exile Widget.app
scripts/build-app.sh --install  # → ~/Applications, restarts it
```

Why not WidgetKit: macOS refreshes real desktop widgets about every 15 minutes, which is useless for live metrics.
This app is a borderless, transparent window one level above the wallpaper
(`desktopWindow + 2`, under the Finder desktop icons). It is on every Space and ignores the mouse.
