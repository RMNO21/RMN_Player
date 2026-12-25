#!/usr/bin/env bash
# RMN-Player Linux Auto-Updater
# Non-blocking updater for scripts, shaders, and configs

set -e

REPO="${RMN_REPO:-RMNO21/RMN_Player}"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/RMN-Player"
LOCAL_VERSION_FILE="$CONFIG_DIR/version.json"
STATUS_FILE="$CONFIG_DIR/update-status.txt"
REMOTE_URL="https://raw.githubusercontent.com/$REPO/main/version.json"
ZIP_URL="https://github.com/$REPO/archive/refs/heads/main.zip"

set_status() {
    printf '%s\n' "$1" > "$STATUS_FILE" 2>/dev/null || true
}

set_status "Checking..."

# Read local version
LOCAL_VERSION="1.0.0"
if [ -f "$LOCAL_VERSION_FILE" ]; then
    V_EXTRACT=$(grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' "$LOCAL_VERSION_FILE" | head -n1 | cut -d'"' -f4)
    if [ -n "$V_EXTRACT" ]; then
        LOCAL_VERSION="$V_EXTRACT"
    fi
fi

# Fetch remote version
REMOTE_JSON=$(curl -fsSL --connect-timeout 7 -A "RMN-Player" "$REMOTE_URL" 2>/dev/null || true)
if [ -z "$REMOTE_JSON" ]; then
    echo "ERROR: Connection failed"
    exit 1
fi

REMOTE_VERSION=$(echo "$REMOTE_JSON" | grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n1 | cut -d'"' -f4)
if [ -z "$REMOTE_VERSION" ]; then
    echo "ERROR: Remote version not found"
    exit 1
fi

# Compare versions
version_gt() {
    test "$(printf '%s\n' "$@" | sort -V | head -n 1)" != "$1"
}

if ! version_gt "$REMOTE_VERSION" "$LOCAL_VERSION"; then
    echo "UP_TO_DATE:$LOCAL_VERSION"
    exit 0
fi

# Fast Delta Update: when only config/ files changed, fetch just those files (~1s, minimal data)
delta_update() {
    local cmp_url="https://api.github.com/repos/$REPO/compare/v$LOCAL_VERSION...v$REMOTE_VERSION"
    local cmp_json
    cmp_json=$(curl -fsSL --connect-timeout 6 --max-time 10 -H "Accept: application/vnd.github+json" -A "RMN-Player" "$cmp_url" 2>/dev/null || true)
    [ -z "$cmp_json" ] && return 1
    command -v python3 >/dev/null 2>&1 || return 1
    local changed
    changed=$(printf '%s' "$cmp_json" | python3 -c '
import sys, json
try:
    d = json.load(sys.stdin)
    files = d.get("files", [])
    if not files or len(files) > 25:
        sys.exit(1)
    out = []
    for f in files:
        fn = f.get("filename", "")
        st = f.get("status", "")
        if st in ("added", "modified") and fn.startswith("config/") and ".." not in fn:
            out.append(fn)
    if not out:
        sys.exit(1)
    print("\n".join(out))
except Exception:
    sys.exit(1)
' 2>/dev/null || true)
    [ -z "$changed" ] && return 1

    set_status "Delta update v$REMOTE_VERSION..."
    local ok_all=1
    while IFS= read -r rel; do
        [ -z "$rel" ] && continue
        local dest="$CONFIG_DIR/${rel#config/}"
        mkdir -p "$(dirname "$dest")"
        if ! curl -fsSL --connect-timeout 6 --max-time 15 -A "RMN-Player" \
            "https://raw.githubusercontent.com/$REPO/v$REMOTE_VERSION/$rel" -o "$dest.tmp" 2>/dev/null; then
            rm -f "$dest.tmp"
            ok_all=0
            break
        fi
        mv -f "$dest.tmp" "$dest"
    done <<< "$changed"
    if [ "$ok_all" = "1" ]; then
        curl -fsSL --connect-timeout 6 -A "RMN-Player" \
            "https://raw.githubusercontent.com/$REPO/v$REMOTE_VERSION/config/version.json" -o "$LOCAL_VERSION_FILE" 2>/dev/null || true
        [ -f "$CONFIG_DIR/scripts/uosc/bin/ziggy-linux" ] && chmod +x "$CONFIG_DIR/scripts/uosc/bin/ziggy-linux" 2>/dev/null || true
        return 0
    fi
    return 1
}

if delta_update; then
    echo "UPDATED:$REMOTE_VERSION"
    exit 0
fi

# Fallback: Full ZIP update
TEMP_DIR=$(mktemp -d -t rmn_update_XXXXXX)
cleanup() {
    rm -rf "$TEMP_DIR"
}
trap cleanup EXIT

TEMP_ZIP="$TEMP_DIR/rmn_update.zip"
set_status "Downloading v$REMOTE_VERSION..."
if ! curl -fsSL -A "RMN-Player" "$ZIP_URL" -o "$TEMP_ZIP" 2>/dev/null; then
    echo "ERROR: Download failed"
    exit 1
fi

set_status "Extracting..."
if ! unzip -q -o "$TEMP_ZIP" -d "$TEMP_DIR"; then
    echo "ERROR: Extraction failed"
    exit 1
fi

set_status "Installing..."

EXTRACTED_ROOT=$(find "$TEMP_DIR" -mindepth 1 -maxdepth 1 -type d | head -n1)
SRC_CONFIG="$EXTRACTED_ROOT/config"

if [ -d "$SRC_CONFIG" ]; then
    mkdir -p "$CONFIG_DIR"
    [ -d "$SRC_CONFIG/scripts" ] && cp -rf "$SRC_CONFIG/scripts" "$CONFIG_DIR/"
    [ -d "$SRC_CONFIG/script-modules" ] && cp -rf "$SRC_CONFIG/script-modules" "$CONFIG_DIR/"
    [ -d "$SRC_CONFIG/shaders" ] && cp -rf "$SRC_CONFIG/shaders" "$CONFIG_DIR/"
    if [ -d "$SRC_CONFIG/fonts" ]; then
        cp -rf "$SRC_CONFIG/fonts" "$CONFIG_DIR/"
        USER_FONTS="${XDG_DATA_HOME:-$HOME/.local/share}/fonts/RMN-Player"
        mkdir -p "$USER_FONTS"
        cp -rf "$SRC_CONFIG/fonts"/* "$USER_FONTS/" 2>/dev/null || true
        command -v fc-cache >/dev/null 2>&1 && fc-cache -f "$USER_FONTS" >/dev/null 2>&1 || true
    fi
    [ -d "$SRC_CONFIG/script-opts" ] && cp -rf "$SRC_CONFIG/script-opts" "$CONFIG_DIR/"
    [ -f "$SRC_CONFIG/input.conf" ] && cp -f "$SRC_CONFIG/input.conf" "$CONFIG_DIR/"
    [ -f "$SRC_CONFIG/mpv.conf" ] && cp -f "$SRC_CONFIG/mpv.conf" "$CONFIG_DIR/"
    [ -f "$SRC_CONFIG/archive-sources.json" ] && cp -f "$SRC_CONFIG/archive-sources.json" "$CONFIG_DIR/"
    if [ -f "$SRC_CONFIG/rmn-icon.png" ]; then
        cp -f "$SRC_CONFIG/rmn-icon.png" "$CONFIG_DIR/rmn-icon.png"
        ICONS_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor/256x256/apps"
        PIXMAPS_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/pixmaps"
        mkdir -p "$ICONS_DIR" "$PIXMAPS_DIR"
        cp -f "$SRC_CONFIG/rmn-icon.png" "$ICONS_DIR/rmn-player.png" 2>/dev/null || true
        cp -f "$SRC_CONFIG/rmn-icon.png" "$PIXMAPS_DIR/rmn-player.png" 2>/dev/null || true
        command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -f -t "${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor" >/dev/null 2>&1 || true
    fi
    [ -f "$SRC_CONFIG/version.json" ] && cp -f "$SRC_CONFIG/version.json" "$CONFIG_DIR/"
    [ -f "$EXTRACTED_ROOT/update-rmn.sh" ] && cp -f "$EXTRACTED_ROOT/update-rmn.sh" "$CONFIG_DIR/"
    [ -f "$CONFIG_DIR/scripts/uosc/bin/ziggy-linux" ] && chmod +x "$CONFIG_DIR/scripts/uosc/bin/ziggy-linux" 2>/dev/null || true
fi

echo "UPDATED:$REMOTE_VERSION"
