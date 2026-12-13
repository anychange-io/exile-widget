#!/bin/zsh
# Exile Widget: install on a Mac.
#
#   ./install.sh              build, install into ~/Applications, enable start at login, launch
#   ./install.sh --uninstall  stop it, remove the login item, the app and its settings
#
# Run from a clone of the repo, or standalone:
#   curl -fsSL https://raw.githubusercontent.com/anychange-io/exile-widget/main/install.sh | zsh
# Standalone, it clones (or updates) the repo in ~/exile-widget first (EXILE_DIR=… / EXILE_REPO=… to override).
set -euo pipefail

REPO="${EXILE_REPO:-https://github.com/anychange-io/exile-widget.git}"
APP="$HOME/Applications/Exile Widget.app"
BIN="$APP/Contents/MacOS/ExileWidget"

say() { printf '\033[90m›\033[0m %s\n' "$*"; }
ok()  { printf '\033[32m✓\033[0m %s\n' "$*"; }
die() { printf '\033[31m✗\033[0m %s\n' "$*" >&2; exit 1; }

# ---------- uninstall ----------
if [[ "${1:-}" == "--uninstall" ]]; then
  if [[ -x "$BIN" ]]; then
    "$BIN" --login off >/dev/null 2>&1 || true
    "$BIN" --dock-restore >/dev/null 2>&1 || true     # Apple's Dock back as it was
  fi
  pkill -x ExileWidget 2>/dev/null || true
  sleep 1
  rm -rf "$APP" "$HOME/Library/Screen Savers/Exile.saver"
  defaults delete local.exile.widget >/dev/null 2>&1 || true
  say "Exile Widget uklonjen."
  exit 0
fi

# ---------- requirements ----------
[[ "$(uname)" == "Darwin" ]] || die "Ovo radi samo na macOS-u."
major="$(sw_vers -productVersion | cut -d. -f1)"
(( major >= 14 )) || die "Potreban je macOS 14 (Sonoma) ili noviji, ovde je $(sw_vers -productVersion)."

if ! xcode-select -p >/dev/null 2>&1 || ! command -v swift >/dev/null 2>&1; then
  say "Nedostaju Xcode Command Line Tools: otvaram instalaciju."
  xcode-select --install 2>/dev/null || true
  die "Kad se instalacija završi, pokreni ./install.sh ponovo."
fi

# ---------- source ----------
SRC="${0:A:h}"
# Piped through curl, $0 is just "zsh": only trust a directory that really is this repo.
if ! grep -qs ExileWidget "$SRC/Package.swift"; then
  SRC="${EXILE_DIR:-$HOME/exile-widget}"
  if [[ -d "$SRC/.git" ]]; then
    say "Ažuriram $SRC"
    git -C "$SRC" pull --ff-only
  else
    say "Kloniram $REPO → $SRC"
    git clone "$REPO" "$SRC"
  fi
fi

# ---------- build + install ----------
say "Gradim (prvi put traje ~1 min)…"
LOG="$(mktemp -t exile-build)"
"$SRC/scripts/build-app.sh" --install >"$LOG" 2>&1 || { tail -20 "$LOG" >&2; die "Build nije uspeo (ceo log: $LOG)."; }
"$SRC/scripts/build-saver.sh" --install >>"$LOG" 2>&1 || say "Screen saver se nije izgradio (log: $LOG), widget radi i bez njega."
[[ -x "$BIN" ]] || die "Build nije napravio aplikaciju."

# Built locally = no quarantine flag, so Gatekeeper does not block it.
xattr -dr com.apple.quarantine "$APP" 2>/dev/null || true

say "Uključujem pokretanje pri prijavi…"
login_state="$("$BIN" --login on 2>&1 || true)"
say "$login_state"
if [[ "$login_state" == *requiresApproval* ]]; then
  say "macOS traži odobrenje: System Settings → General → Login Items → uključi Exile Widget."
  open "x-apple.systempreferences:com.apple.LoginItems-Settings.extension" 2>/dev/null || true
fi

say "Pokrećem…"
open "$APP"
sleep 2
pgrep -x ExileWidget >/dev/null && ok "Exile Widget radi (gore levo na desktopu, ikonica u menu baru)." \
  || die "Aplikacija se nije pokrenula, probaj: open \"$APP\""
