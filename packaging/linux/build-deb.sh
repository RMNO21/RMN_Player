#!/usr/bin/env bash
# Official Debian/Ubuntu (.deb) package builder for RMN-Player
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/../.." && pwd)"
VERSION="${1:-$(python3 -c "import json; print(json.load(open('$REPO_ROOT/version.json'))['version'])")}"
PKG_NAME="rmn-player"
ARCH="amd64"
BUILD_ROOT="$(mktemp -d -t rmn_deb_XXXXXX)"
PKG_DIR="$BUILD_ROOT/${PKG_NAME}_${VERSION}_${ARCH}"
OUT_DIR="$REPO_ROOT/dist"

cleanup() {
    rm -rf "$BUILD_ROOT"
}
trap cleanup EXIT

mkdir -p "$OUT_DIR"
mkdir -p "$PKG_DIR/DEBIAN"
mkdir -p "$PKG_DIR/usr/bin"
mkdir -p "$PKG_DIR/usr/share/rmn-player/config"
mkdir -p "$PKG_DIR/usr/share/applications"
mkdir -p "$PKG_DIR/usr/share/icons/hicolor/256x256/apps"
mkdir -p "$PKG_DIR/usr/share/pixmaps"

# Copy config bundle
cp -rf "$REPO_ROOT/config/"* "$PKG_DIR/usr/share/rmn-player/config/"
cp -f "$REPO_ROOT/update-rmn.sh" "$PKG_DIR/usr/share/rmn-player/config/update-rmn.sh"
chmod 755 "$PKG_DIR/usr/share/rmn-player/config/update-rmn.sh"
if [ -f "$PKG_DIR/usr/share/rmn-player/config/scripts/uosc/bin/ziggy-linux" ]; then
    chmod 755 "$PKG_DIR/usr/share/rmn-player/config/scripts/uosc/bin/ziggy-linux"
fi

# Icons
if [ -f "$REPO_ROOT/config/rmn-icon.png" ]; then
    cp -f "$REPO_ROOT/config/rmn-icon.png" "$PKG_DIR/usr/share/icons/hicolor/256x256/apps/rmn-player.png"
    cp -f "$REPO_ROOT/config/rmn-icon.png" "$PKG_DIR/usr/share/pixmaps/rmn-player.png"
fi

# Desktop entry
sed 's|^Exec=.*|Exec=/usr/bin/rmn-player %U|' "$REPO_ROOT/rmn-player.desktop" > "$PKG_DIR/usr/share/applications/rmn-player.desktop"
chmod 644 "$PKG_DIR/usr/share/applications/rmn-player.desktop"

# Smart launcher: seeds/upgrades user config while preserving watch history & settings
cat << 'EOF' > "$PKG_DIR/usr/bin/rmn-player"
#!/usr/bin/env bash
CONFIG_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/RMN-Player"
SYS_CONFIG="/usr/share/rmn-player/config"

sync_needed=false
if [ ! -f "$CONFIG_DIR/mpv.conf" ]; then
    sync_needed=true
elif [ -f "$SYS_CONFIG/version.json" ] && [ -f "$CONFIG_DIR/version.json" ]; then
    SYS_VER=$(grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' "$SYS_CONFIG/version.json" | head -n1 | cut -d'"' -f4)
    USR_VER=$(grep -o '"version"[[:space:]]*:[[:space:]]*"[^"]*"' "$CONFIG_DIR/version.json" | head -n1 | cut -d'"' -f4)
    if [ -n "$SYS_VER" ] && [ "$SYS_VER" != "$USR_VER" ]; then
        if [ "$(printf '%s\n%s\n' "$USR_VER" "$SYS_VER" | sort -V | tail -n1)" = "$SYS_VER" ]; then
            sync_needed=true
        fi
    fi
fi

if [ "$sync_needed" = true ] && [ -d "$SYS_CONFIG" ]; then
    mkdir -p "$CONFIG_DIR" "$CONFIG_DIR/watch_later" "$CONFIG_DIR/temp_stream_cache" "$CONFIG_DIR/subtitles" "$CONFIG_DIR/archive_cache"
    cp -rf "$SYS_CONFIG/scripts" "$CONFIG_DIR/"
    [ -d "$SYS_CONFIG/script-modules" ] && cp -rf "$SYS_CONFIG/script-modules" "$CONFIG_DIR/"
    [ -d "$SYS_CONFIG/shaders" ] && cp -rf "$SYS_CONFIG/shaders" "$CONFIG_DIR/"
    [ -d "$SYS_CONFIG/fonts" ] && cp -rf "$SYS_CONFIG/fonts" "$CONFIG_DIR/"
    [ -d "$SYS_CONFIG/script-opts" ] && cp -rf "$SYS_CONFIG/script-opts" "$CONFIG_DIR/"
    [ -f "$SYS_CONFIG/mpv.conf" ] && cp -f "$SYS_CONFIG/mpv.conf" "$CONFIG_DIR/"
    [ -f "$SYS_CONFIG/input.conf" ] && cp -f "$SYS_CONFIG/input.conf" "$CONFIG_DIR/"
    [ -f "$SYS_CONFIG/archive-sources.json" ] && cp -f "$SYS_CONFIG/archive-sources.json" "$CONFIG_DIR/"
    [ -f "$SYS_CONFIG/rmn-icon.png" ] && cp -f "$SYS_CONFIG/rmn-icon.png" "$CONFIG_DIR/"
    [ -f "$SYS_CONFIG/update-rmn.sh" ] && cp -f "$SYS_CONFIG/update-rmn.sh" "$CONFIG_DIR/" && chmod +x "$CONFIG_DIR/update-rmn.sh"
    [ -f "$SYS_CONFIG/version.json" ] && cp -f "$SYS_CONFIG/version.json" "$CONFIG_DIR/"
fi

MPV_EXEC="$(command -v mpv || true)"
if [ -z "$MPV_EXEC" ]; then
    echo "Error: mpv binary not found. Install mpv via your package manager." >&2
    exit 1
fi

export MPV_HOME="$CONFIG_DIR"
unset LC_ALL
export LC_NUMERIC=C

if [ $# -eq 0 ]; then
    exec "$MPV_EXEC" --config-dir="$CONFIG_DIR" --wayland-app-id=rmn-player --x11-name=rmn-player --idle=yes
else
    exec "$MPV_EXEC" --config-dir="$CONFIG_DIR" --wayland-app-id=rmn-player --x11-name=rmn-player "$@"
fi
EOF
chmod 755 "$PKG_DIR/usr/bin/rmn-player"

# DEBIAN/control
INSTALLED_SIZE=$(du -sk "$PKG_DIR/usr" | awk '{print $1}')
cat << EOF > "$PKG_DIR/DEBIAN/control"
Package: ${PKG_NAME}
Version: ${VERSION}
Section: video
Priority: optional
Architecture: ${ARCH}
Installed-Size: ${INSTALLED_SIZE}
Depends: mpv, curl, ffmpeg, unzip
Maintainer: RMNO21 <https://github.com/RMNO21/RMN_Player>
Homepage: https://github.com/RMNO21/RMN_Player
Description: OLED-tuned media player with Home Dashboard & Online Archive
 High-performance custom mpv-based media player featuring an Industrial
 Minimal Home Dashboard, multi-source online archive with silent failover,
 built-in Persian subtitle downloader, smart progressive stream caching,
 Low Battery Mode, Sleep Timer, and Mini-Player/PiP.
EOF

# DEBIAN/postinst
cat << 'EOF' > "$PKG_DIR/DEBIAN/postinst"
#!/bin/sh
set -e
command -v update-desktop-database >/dev/null 2>&1 && update-desktop-database /usr/share/applications >/dev/null 2>&1 || true
command -v gtk-update-icon-cache >/dev/null 2>&1 && gtk-update-icon-cache -f -t /usr/share/icons/hicolor >/dev/null 2>&1 || true
exit 0
EOF
chmod 755 "$PKG_DIR/DEBIAN/postinst"

OUT_DEB="$OUT_DIR/${PKG_NAME}_${VERSION}_${ARCH}.deb"
dpkg-deb --build --root-owner-group "$PKG_DIR" "$OUT_DEB"
echo "Built: $OUT_DEB"
