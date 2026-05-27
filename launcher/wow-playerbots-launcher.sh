#!/bin/bash
# Azerothcore-deck — suspend-aware Playerbots Gaming Mode Launcher.
#
# Based on the upstream Dad's MMO Lab playerbots launcher, with two additions:
#   1. A background watcher that polls /run/wow-killed and /run/wow-resumed,
#      written by /etc/systemd/system-sleep/10-wow-server.
#   2. On a "long suspend" kill, exits cleanly with a clear message instead of
#      sitting in the pgrep loop forever.
#   3. On a short-suspend resume, gives the world server a moment to settle and
#      drives ydotool to dismiss the disconnect dialog and re-enter the world.

LAUNCHER_VERSION="2.0.0-suspend-aware"

export PATH="/usr/bin:/usr/local/bin:/bin:$PATH"
unset LD_PRELOAD
unset LD_LIBRARY_PATH

LOGFILE="/tmp/wow-playerbots-launch.log"
exec 2>"$LOGFILE"

SERVER_DIR="$HOME/wow-server-playerbots"
KILLED=/run/wow-killed
RESUMED=/run/wow-resumed

# Clear any stale sleep-hook flags from a previous session.
rm -f "$KILLED" "$RESUMED" 2>/dev/null || true

clear
echo ""
echo "  ⚔️  DAD'S MMO LAB — Playerbots (suspend-aware ${LAUNCHER_VERSION})"
echo "  ══════════════════════════════════════"
echo ""

if [ ! -d "$SERVER_DIR" ]; then
    echo "  ERR: Server not found at $SERVER_DIR"
    echo "  Run bootstrap.sh first."
    sleep 5
    exit 1
fi

if ! command -v docker &>/dev/null; then
    echo "  ERR: Docker not found. Reboot and try again."
    sleep 5
    exit 1
fi

# ─────────────────────────────────────────
# START SERVER
# ─────────────────────────────────────────
echo "  Starting server..."

# Stop any other running AzerothCore containers first.
WOW_CONTAINERS=$(docker ps --format '{{.Names}}' 2>/dev/null | \
    grep -iE "worldserver|authserver|ac-database|ac-eluna|ac-client|ac-db-import" || true)
if [ -n "$WOW_CONTAINERS" ]; then
    echo "  Stopping any running servers first..."
    echo "$WOW_CONTAINERS" | xargs docker stop >> "$LOGFILE" 2>&1 || true
    sleep 5
fi

cd "$SERVER_DIR" || exit 1

if docker compose up -d --scale phpmyadmin=0 >> "$LOGFILE" 2>&1; then
    echo "  Containers started!"
elif docker compose up -d >> "$LOGFILE" 2>&1; then
    echo "  Containers started (phpmyadmin fallback)"
else
    echo "  ERR: Failed to start server. Check $LOGFILE"
    sleep 10
    exit 1
fi

echo ""
echo "  Waiting for world to initialize..."
echo "  First launch: 5-15 minutes. After first launch: ~30 seconds."

TIMEOUT=900
ELAPSED=0
READY=0
WORLD_CONTAINER=""
while [ $ELAPSED -lt $TIMEOUT ]; do
    WORLD_CONTAINER=$(docker ps --format '{{.Names}}' 2>/dev/null | grep -i worldserver | head -1)
    if [ -n "$WORLD_CONTAINER" ] && docker logs "$WORLD_CONTAINER" 2>/dev/null | grep -q "ready\.\.\."; then
        READY=1
        break
    fi
    printf "  ."
    sleep 5
    ELAPSED=$((ELAPSED + 5))
done
echo ""

if [ $READY -eq 1 ]; then
    echo "  ✅ AZEROTH IS READY!"
else
    echo "  ⏳ Still initializing — launch WoW soon."
fi
echo ""
echo "  Suspend behavior:"
echo "    • Short naps (before next 03:00 server time): seamless resume,"
echo "      client auto-reconnects via ydotool."
echo "    • Long sleeps (past next reset + 15min grace): server cleanly"
echo "      shuts down. Relaunch this script to start the next session."
echo ""

# ─────────────────────────────────────────
# WAIT FOR WOW
# ─────────────────────────────────────────
echo "  Waiting for WoW to launch..."
WOW_STARTED=0
for _ in $(seq 1 60); do
    if pgrep -f "Wow\.exe" > /dev/null 2>&1; then
        WOW_STARTED=1
        break
    fi
    sleep 5
done

if [ $WOW_STARTED -ne 1 ]; then
    echo "  WoW not detected — shutting server down."
    cd "$SERVER_DIR" && docker compose down >> "$LOGFILE" 2>&1
    exit 0
fi

echo "  WoW detected! Have fun. ⚔️"

# ─────────────────────────────────────────
# RECONNECT HELPER
# ─────────────────────────────────────────
# After a short suspend, the Wine TCP socket to localhost:8085 is almost
# always dead even though the worldserver is fine. We give it a few seconds
# to declare itself dead, then drive ydotool to press Enter twice — once to
# dismiss the disconnect dialog, once to re-enter world from char select.
# Best effort; if WoW shows a different prompt the user can finish it.
try_reconnect() {
    if ! command -v ydotool &>/dev/null; then
        echo "  (reconnect: ydotool not installed, skipping)"
        return
    fi
    sleep 5
    local wow_pid
    wow_pid=$(pgrep -f "Wow\.exe" | head -1)
    if [ -z "$wow_pid" ]; then
        return
    fi
    # If WoW still has an established connection to 8085, no reconnect needed.
    if ss -tn 2>/dev/null | grep -q ':8085 .* ESTAB'; then
        echo "  (reconnect: connection still up, no action needed)"
        return
    fi
    echo "  (reconnect: socket dead, driving ydotool)"
    for attempt in 1 2 3; do
        ydotool key 28:1 28:0 >/dev/null 2>&1   # Enter down/up — dismiss dialog
        sleep 6
        ydotool key 28:1 28:0 >/dev/null 2>&1   # Enter — enter world
        sleep 8
        if ss -tn 2>/dev/null | grep -q ':8085 .* ESTAB'; then
            echo "  (reconnect: succeeded on attempt $attempt)"
            return
        fi
    done
    echo "  (reconnect: best-effort exhausted, manual reconnect may be needed)"
}

# ─────────────────────────────────────────
# MAIN WATCH LOOP — close, kill flag, or resume flag
# ─────────────────────────────────────────
while pgrep -f "Wow\.exe" > /dev/null 2>&1; do
    if [ -f "$KILLED" ]; then
        echo ""
        echo "  ══════════════════════════════════════"
        echo "  ⚠️  LONG SUSPEND DETECTED"
        echo "  ══════════════════════════════════════"
        echo "  The deck was suspended past the next daily reset window."
        echo "  The server was cleanly shut down to avoid scripted-event"
        echo "  pile-up. Your character is safe; relaunch when ready."
        echo ""
        # Force-quit the orphaned WoW client so the user isn't stuck staring
        # at a disconnected screen.
        pkill -f "Wow\.exe" 2>/dev/null || true
        rm -f "$KILLED" "$RESUMED" 2>/dev/null || true
        sleep 8
        exit 0
    fi
    if [ -f "$RESUMED" ]; then
        rm -f "$RESUMED"
        try_reconnect
    fi
    sleep 2
done

# WoW closed normally.
sleep 5
echo ""
echo "  WoW closed — shutting down server..."
cd "$SERVER_DIR" && docker compose down >> "$LOGFILE" 2>&1
echo "  ✅ Server stopped! Safe to close."
sleep 5
