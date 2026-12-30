#!/usr/bin/env bash
# RMN-Player Linux Ultra-Fast Delta Auto-Updater
# - Primary path: GitHub Git Tree SHA delta sync (downloads ONLY changed files for Linux in parallel)
# - Fallback path: full main.zip archive (if GitHub API is rate-limited/unavailable)
# - STRICT PROTECTION: NEVER downloads, touches, overwrites, or deletes archive-sources.json*
#   or any user settings/history/local hooks.

set -e

REPO="${RMN_REPO:-RMNO21/RMN_Player}"
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/RMN-Player"
LOCAL_VERSION_FILE="$CONFIG_DIR/version.json"
MANIFEST_FILE="$CONFIG_DIR/.update-manifest.json"
STATUS_FILE="$CONFIG_DIR/update-status.txt"
REMOTE_URL="https://raw.githubusercontent.com/$REPO/main/version.json"
TREE_URL="https://api.github.com/repos/$REPO/git/trees/main?recursive=1"
ZIP_URL="https://github.com/$REPO/archive/refs/heads/main.zip"

set_status() {
    mkdir -p "$CONFIG_DIR" 2>/dev/null || true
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

# Fetch remote version.json (fast, <1 KB)
REMOTE_JSON=$(curl -fsSL --connect-timeout 7 --max-time 12 -A "RMN-Player" "$REMOTE_URL" 2>/dev/null || true)
if [ -z "$REMOTE_JSON" ]; then
    echo "ERROR: Connection failed"
    exit 1
fi

REMOTE_VERSION=$(printf '%s' "$REMOTE_JSON" | grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' | head -n1 | cut -d'"' -f4)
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

mkdir -p "$CONFIG_DIR"

# ============================================================================
# Fast Path: Parallel Git Tree SHA Delta Sync (Linux-only, never touches sources!)
# ============================================================================
DELTA_OK=0
if command -v python3 >/dev/null 2>&1; then
    if python3 - "$REPO" "$CONFIG_DIR" "$MANIFEST_FILE" "$STATUS_FILE" "$REMOTE_VERSION" <<'PYEOF'
import concurrent.futures
import gzip
import hashlib
import json
import os
import sys
import urllib.parse
import urllib.request

repo, cfg_dir, manifest_path, status_path, remote_ver = sys.argv[1:6]
tree_url = f"https://api.github.com/repos/{repo}/git/trees/main?recursive=1"
raw_base = f"https://raw.githubusercontent.com/{repo}/main/"

def set_status(text):
    try:
        with open(status_path, "w", encoding="utf-8") as f:
            f.write(text + "\n")
    except Exception:
        pass

def should_include(path):
    # IRONCLAD: Never download, touch, overwrite, or delete stream sources or local hooks!
    low = path.lower()
    base = os.path.basename(low)
    if base.startswith("archive-sources.json") or base == "local-battery-hook.sh":
        return False
    # Skip opposite-OS binaries & scripts
    if low.endswith(".exe") or low.endswith(".ps1") or base == "ziggy-darwin" or base == "ziggy-windows.exe":
        return False
    if path == "update-rmn.sh":
        return True
    if path in ("config/input.conf", "config/mpv.conf", "config/rmn-icon.png", "config/version.json"):
        return True
    for prefix in ("config/scripts/", "config/script-modules/", "config/shaders/", "config/script-opts/", "config/fonts/"):
        if path.startswith(prefix):
            return True
    return False

def dest_for(path):
    if path == "update-rmn.sh":
        return os.path.join(cfg_dir, "update-rmn.sh")
    return os.path.join(cfg_dir, path[len("config/"):])

def fetch_json_gzip(url):
    req = urllib.request.Request(url, headers={
        "User-Agent": "RMN-Player-Updater",
        "Accept": "application/vnd.github+json",
        "Accept-Encoding": "gzip",
    })
    with urllib.request.urlopen(req, timeout=12) as resp:
        raw = resp.read()
        if resp.headers.get("Content-Encoding", "").lower() == "gzip":
            raw = gzip.decompress(raw)
        return json.loads(raw.decode("utf-8"))

set_status(f"Checking delta for v{remote_ver}...")
try:
    tree_data = fetch_json_gzip(tree_url)
except Exception:
    sys.exit(10)  # Trigger ZIP fallback cleanly

if not isinstance(tree_data, dict) or "tree" not in tree_data:
    sys.exit(10)

manifest = {}
if os.path.isfile(manifest_path):
    try:
        with open(manifest_path, "r", encoding="utf-8") as f:
            data = json.load(f)
            if isinstance(data, dict):
                manifest = data
    except Exception:
        manifest = {}

def git_blob_sha1(path):
    try:
        with open(path, "rb") as f:
            data = f.read()
        hdr = f"blob {len(data)}\0".encode("ascii")
        return hashlib.sha1(hdr + data).hexdigest()
    except Exception:
        return ""

new_manifest = {}
to_download = []
for entry in tree_data["tree"]:
    if entry.get("type") != "blob":
        continue
    path = entry.get("path", "")
    sha = entry.get("sha", "")
    if not should_include(path):
        continue
    new_manifest[path] = sha
    dst = dest_for(path)
    if manifest.get(path) != sha or not os.path.isfile(dst):
        if os.path.isfile(dst) and git_blob_sha1(dst) == sha:
            continue
        to_download.append((path, dst, sha, int(entry.get("size") or 0)))

if not to_download:
    # Only manifest/version changed
    with open(manifest_path, "w", encoding="utf-8") as f:
        json.dump(new_manifest, f, sort_keys=True)
    sys.exit(0)

total_bytes = sum(x[3] for x in to_download)
kb_str = f"{max(1, round(total_bytes / 1024))} KB" if total_bytes < 1048576 else f"{total_bytes / 1048576:.1f} MB"
set_status(f"Updating {len(to_download)} files ({kb_str})...")

def download_one(item):
    path, dst, sha, _ = item
    quoted = "/".join(urllib.parse.quote(seg) for seg in path.split("/"))
    url = raw_base + quoted
    req = urllib.request.Request(url, headers={"User-Agent": "RMN-Player-Updater"})
    with urllib.request.urlopen(req, timeout=20) as r:
        content = r.read()
    os.makedirs(os.path.dirname(dst), exist_ok=True)
    tmp = dst + ".rmntmp"
    with open(tmp, "wb") as f:
        f.write(content)
    os.replace(tmp, dst)
    return path

changed_fonts = False
changed_icon = False
done_count = 0
with concurrent.futures.ThreadPoolExecutor(max_workers=8) as ex:
    futs = [ex.submit(download_one, it) for it in to_download]
    for fut in concurrent.futures.as_completed(futs):
        p = fut.result()
        done_count += 1
        if p.startswith("config/fonts/"):
            changed_fonts = True
        if p == "config/rmn-icon.png":
            changed_icon = True
        if done_count % 4 == 0 or done_count == len(to_download):
            set_status(f"Updating {done_count}/{len(to_download)} files ({kb_str})...")

with open(manifest_path + ".tmp", "w", encoding="utf-8") as f:
    json.dump(new_manifest, f, sort_keys=True)
os.replace(manifest_path + ".tmp", manifest_path)

if changed_fonts:
    print("__RMN_CHANGED_FONTS__")
if changed_icon:
    print("__RMN_CHANGED_ICON__")
PYEOF
    then
        DELTA_OK=1
        # Check if fonts/icons changed? Handled simply below if present
        if [ -f "$CONFIG_DIR/scripts/uosc/bin/ziggy-linux" ]; then
            chmod +x "$CONFIG_DIR/scripts/uosc/bin/ziggy-linux" 2>/dev/null || true
        fi
        [ -f "$CONFIG_DIR/update-rmn.sh" ] && chmod +x "$CONFIG_DIR/update-rmn.sh" 2>/dev/null || true
        [ -f "$CONFIG_DIR/script-modules/wt_mqtt_bridge.py" ] && chmod +x "$CONFIG_DIR/script-modules/wt_mqtt_bridge.py" 2>/dev/null || true
    fi
fi

# ============================================================================
# Automatic ZIP Fallback (only if delta API failed/rate-limited)
# ============================================================================
if [ "$DELTA_OK" -eq 0 ]; then
    TEMP_DIR=$(mktemp -d -t rmn_update_XXXXXX)
    cleanup() {
        rm -rf "$TEMP_DIR"
    }
    trap cleanup EXIT

    TEMP_ZIP="$TEMP_DIR/rmn_update.zip"
    set_status "Downloading v$REMOTE_VERSION..."
    if ! curl -fsSL --connect-timeout 10 -A "RMN-Player" "$ZIP_URL" -o "$TEMP_ZIP" 2>/dev/null; then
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
        [ -d "$SRC_CONFIG/script-opts" ] && cp -rf "$SRC_CONFIG/script-opts" "$CONFIG_DIR/"
        if [ -d "$SRC_CONFIG/fonts" ]; then
            cp -rf "$SRC_CONFIG/fonts" "$CONFIG_DIR/"
            USER_FONTS="${XDG_DATA_HOME:-$HOME/.local/share}/fonts/RMN-Player"
            mkdir -p "$USER_FONTS"
            cp -rf "$SRC_CONFIG/fonts"/* "$USER_FONTS/" 2>/dev/null || true
            command -v fc-cache >/dev/null 2>&1 && fc-cache -f "$USER_FONTS" >/dev/null 2>&1 || true
        fi
        [ -f "$SRC_CONFIG/input.conf" ] && cp -f "$SRC_CONFIG/input.conf" "$CONFIG_DIR/"
        [ -f "$SRC_CONFIG/mpv.conf" ] && cp -f "$SRC_CONFIG/mpv.conf" "$CONFIG_DIR/"
        # IRONCLAD: NEVER overwrite or delete archive-sources.json!
        if [ -f "$SRC_CONFIG/rmn-icon.png" ]; then
            cp -f "$SRC_CONFIG/rmn-icon.png" "$CONFIG_DIR/rmn-icon.png"
            ICONS_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor/256x256/apps"
            PIXMAPS_DIR="${XDG_DATA_HOME:-$HOME/.local/share}/pixmaps"
            mkdir -p "$ICONS_DIR" "$PIXMAPS_DIR"
            cp -f "$SRC_CONFIG/rmn-icon.png" "$ICONS_DIR/rmn-player.png" 2>/dev/null || true
            cp -f "$SRC_CONFIG/rmn-icon.png" "$PIXMAPS_DIR/rmn-player.png" 2>/dev/null || true
            command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -f -t "${XDG_DATA_HOME:-$HOME/.local/share}/icons/hicolor" >/dev/null 2>&1 || true
        fi
        [ -f "$EXTRACTED_ROOT/update-rmn.sh" ] && cp -f "$EXTRACTED_ROOT/update-rmn.sh" "$CONFIG_DIR/"
        # Remove opposite-OS binaries copied by zip
        rm -f "$CONFIG_DIR/scripts/uosc/bin/ziggy-darwin" "$CONFIG_DIR/scripts/uosc/bin/ziggy-windows.exe" 2>/dev/null || true
        [ -f "$CONFIG_DIR/scripts/uosc/bin/ziggy-linux" ] && chmod +x "$CONFIG_DIR/scripts/uosc/bin/ziggy-linux" 2>/dev/null || true
        [ -f "$CONFIG_DIR/update-rmn.sh" ] && chmod +x "$CONFIG_DIR/update-rmn.sh" 2>/dev/null || true
        [ -f "$CONFIG_DIR/script-modules/wt_mqtt_bridge.py" ] && chmod +x "$CONFIG_DIR/script-modules/wt_mqtt_bridge.py" 2>/dev/null || true
    fi
fi

# Always write the verified remote version.json last
printf '%s\n' "$REMOTE_JSON" > "$LOCAL_VERSION_FILE"
echo "UPDATED:$REMOTE_VERSION"
