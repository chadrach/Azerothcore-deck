#!/bin/bash
# Azerothcore-deck — suspend-aware bootstrap for the DadsMmoLab Playerbots
# WoW server on Steam Deck.
#
# This is a focused replacement for the upstream install-wow.sh "Playerbots"
# path. It:
#   1. Clones mod-playerbots/azerothcore-wotlk (branch Playerbot) into
#      ~/wow-server-playerbots
#   2. Clones mod-playerbots/mod-playerbots (branch master) into
#      ~/wow-server-playerbots/modules/mod-playerbots
#   3. Applies the GameTime + diff-clamp patches from patches/
#   4. Writes docker-compose.override.yml with the suspend-friendly Playerbots
#      env vars
#   5. Builds the worldserver via docker compose (2-4 hours on a Deck)
#   6. Installs the suspend-aware launcher into ~/wow-playerbots-launcher.sh
#   7. Installs the systemd-sleep hook at /etc/systemd/system-sleep/10-wow-server
#   8. Ensures ydotool / ydotoold are installed for the reconnect helper
#
# This script assumes you've already run the upstream install-wow.sh once and
# Docker / git / SteamOS dev mode are configured, OR you're happy for this
# script to call out to install-wow.sh's helpers indirectly. For a fresh deck,
# run the upstream installer once first to get Docker + keyring set up, then
# remove ~/wow-server-playerbots and run this.
#
# Usage:
#   bash bootstrap.sh

set -eu -o pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
SERVER_DIR="$HOME/wow-server-playerbots"
LAUNCHER_PATH="$HOME/wow-playerbots-launcher.sh"
PATCH_DIR="$SCRIPT_DIR/patches"
SYSTEMD_HOOK_SRC="$SCRIPT_DIR/systemd/10-wow-server"
SYSTEMD_HOOK_DEST="/etc/systemd/system-sleep/10-wow-server"
LAUNCHER_SRC="$SCRIPT_DIR/launcher/wow-playerbots-launcher.sh"

RED='\033[0;31m'; GREEN='\033[0;32m'; YELLOW='\033[1;33m'
CYAN='\033[0;36m'; NC='\033[0m'

info()  { echo -e "${CYAN}ℹ${NC}  $*"; }
ok()    { echo -e "${GREEN}✅${NC} $*"; }
warn()  { echo -e "${YELLOW}⚠${NC}  $*"; }
fail()  { echo -e "${RED}❌${NC} $*"; exit 1; }

# ─────────────────────────────────────────
# Sanity checks
# ─────────────────────────────────────────
[ "$(id -u)" -eq 0 ] && fail "Don't run this as root. Run as the deck user; it will sudo where needed."
command -v git >/dev/null    || fail "git is not installed. Run upstream install-wow.sh once to set up SteamOS prerequisites."
command -v docker >/dev/null || fail "docker is not installed. Run upstream install-wow.sh once to set up SteamOS prerequisites."
[ -f "$PATCH_DIR/0001-gametime-suspend-aware.patch" ] || fail "Patch missing at $PATCH_DIR — is this repo intact?"
[ -f "$SYSTEMD_HOOK_SRC" ] || fail "systemd hook missing at $SYSTEMD_HOOK_SRC"
[ -f "$LAUNCHER_SRC" ]     || fail "launcher template missing at $LAUNCHER_SRC"

# ─────────────────────────────────────────
# Clone source (if not already present)
# ─────────────────────────────────────────
if [ -d "$SERVER_DIR" ]; then
    warn "$SERVER_DIR already exists."
    read -rp "Remove and reinstall from scratch? Type 'yes' to confirm: " confirm
    if [ "$confirm" = "yes" ]; then
        (cd "$SERVER_DIR" && docker compose down -v >/dev/null 2>&1) || true
        sudo rm -rf "$SERVER_DIR"
    else
        info "Keeping existing $SERVER_DIR. Skipping clone."
    fi
fi

if [ ! -d "$SERVER_DIR" ]; then
    info "Cloning mod-playerbots/azerothcore-wotlk (branch Playerbot) into $SERVER_DIR ..."
    git clone --depth 1 --branch Playerbot \
        https://github.com/mod-playerbots/azerothcore-wotlk.git "$SERVER_DIR" \
        || fail "Worldserver clone failed."
    ok "Worldserver source cloned."

    info "Cloning mod-playerbots/mod-playerbots (branch master) ..."
    git clone --depth 1 --branch master \
        https://github.com/mod-playerbots/mod-playerbots.git \
        "$SERVER_DIR/modules/mod-playerbots" \
        || fail "Playerbots module clone failed."
    ok "Playerbots module cloned."
fi

# ─────────────────────────────────────────
# Apply patches
# ─────────────────────────────────────────
info "Applying suspend-aware patches ..."
cd "$SERVER_DIR"
APPLIED_MARKER=".azdeck-patches-applied"
if [ -f "$APPLIED_MARKER" ]; then
    warn "Patches already applied (marker $APPLIED_MARKER exists). Skipping re-apply."
else
    for p in "$PATCH_DIR"/*.patch; do
        info "  applying $(basename "$p")"
        git apply --check "$p" || fail "Patch $(basename "$p") does not apply cleanly — upstream may have drifted."
        git apply "$p"          || fail "Patch $(basename "$p") apply failed unexpectedly."
    done
    date -u +'%Y-%m-%dT%H:%M:%SZ patches applied' > "$APPLIED_MARKER"
    ok "All patches applied."
fi
cd "$HOME"

# ─────────────────────────────────────────
# docker-compose.override.yml
# ─────────────────────────────────────────
info "Writing docker-compose.override.yml with suspend-friendly Playerbots env vars ..."
cat > "$SERVER_DIR/docker-compose.override.yml" << 'OVERRIDE'
services:
  ac-worldserver:
    build:
      context: .
      target: worldserver
    volumes:
      - ./modules:/azerothcore/modules
    environment:
      AC_PLAYERBOTS_UPDATES_ENABLE_DATABASES: "1"
      AC_AI_PLAYERBOT_RANDOM_BOT_AUTOLOGIN: "1"
      AC_AI_PLAYERBOT_MIN_RANDOM_BOTS: "50"
      AC_AI_PLAYERBOT_MAX_RANDOM_BOTS: "200"
      # Suspend-aware: don't autologout bots during a freeze window.
      AC_AI_PLAYERBOT_RANDOM_BOT_AUTOLOGOUT: "0"
      AC_AI_PLAYERBOT_DISABLED_WITHOUT_REAL_PLAYER: "0"
  ac-authserver:
    build:
      context: .
      target: authserver
  ac-db-import:
    build:
      context: .
      target: db-import
  ac-client-data-init:
    build:
      context: .
      target: client-data
OVERRIDE
ok "docker-compose.override.yml written."

# ─────────────────────────────────────────
# Build & start
# ─────────────────────────────────────────
BUILD_LOG="$HOME/playerbots-build.log"
info "Compiling worldserver — this takes 2-4 hours on a Steam Deck."
info "Progress: tail -f $BUILD_LOG"
cd "$SERVER_DIR"
docker compose up -d --build 2>&1 | tee "$BUILD_LOG"
if [ "${PIPESTATUS[0]}" -ne 0 ]; then
    fail "Build failed. See $BUILD_LOG"
fi
ok "Worldserver compiled and containers running."
cd "$HOME"

# ─────────────────────────────────────────
# Launcher
# ─────────────────────────────────────────
info "Installing suspend-aware launcher to $LAUNCHER_PATH ..."
install -m 0755 "$LAUNCHER_SRC" "$LAUNCHER_PATH"
ok "Launcher installed."

# ─────────────────────────────────────────
# systemd-sleep hook
# ─────────────────────────────────────────
info "Installing systemd-sleep hook to $SYSTEMD_HOOK_DEST (sudo) ..."
if mountpoint -q /etc 2>/dev/null || [ -w /etc/systemd ]; then
    sudo install -m 0755 -o root -g root "$SYSTEMD_HOOK_SRC" "$SYSTEMD_HOOK_DEST" \
        && ok "Hook installed."
else
    warn "/etc is not writable on this SteamOS install (read-only root)."
    warn "Run 'sudo steamos-readonly disable' first, then re-run this script."
    warn "Without the hook, suspend behavior is unguarded — long sleeps may"
    warn "cause respawn storms / scripted-event pile-ups on resume."
fi

# ─────────────────────────────────────────
# ydotool (for client reconnect automation)
# ─────────────────────────────────────────
if ! command -v ydotool >/dev/null; then
    info "Installing ydotool for client auto-reconnect ..."
    if sudo pacman -Sy --noconfirm ydotool >/dev/null 2>&1; then
        ok "ydotool installed."
    else
        warn "Failed to install ydotool — reconnect will require manual key press on resume."
    fi
fi
if command -v ydotool >/dev/null; then
    sudo systemctl enable --now ydotoold.service 2>/dev/null || \
        warn "Couldn't enable ydotoold.service — reconnect may not work in Gaming Mode."
fi

# ─────────────────────────────────────────
# Done
# ─────────────────────────────────────────
echo ""
ok "Bootstrap complete."
echo ""
echo "Next steps:"
echo "  1. In Desktop Mode: add a non-Steam game pointing to:"
echo "       /usr/bin/konsole --hold -e bash $LAUNCHER_PATH"
echo "     Compatibility: Proton OFF."
echo "  2. Switch to Gaming Mode, launch it, wait for 'AZEROTH IS READY'."
echo "  3. Suspend semantics:"
echo "       • Sleep before next 03:00 server time → seamless resume"
echo "       • Sleep past it → server cleanly shuts down, relaunch on next play"
echo ""
echo "See README.md in this repo for verification tests and troubleshooting."
