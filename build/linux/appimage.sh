#!/usr/bin/env bash
# SPDX-FileCopyrightText: 2026 Euro-Office contributors
# SPDX-License-Identifier: AGPL-3.0-only

# Repackages a Linux release tarball (<package>-<version>-<arch>.tar.xz, as
# built by desktop-apps/package `make tar`) as an AppImage.
#
# Usage: appimage.sh TARBALL [OUT_DIR]
#
# Env: UPDATE_INFORMATION  embedded for AppImageUpdate; also writes a .zsync,
#                          e.g. "gh-releases-zsync|owner|repo|latest|*-x86_64.AppImage.zsync"
#      APPIMAGETOOL        path to appimagetool (downloaded if unset and not on PATH)
#      PLUGINS             space-separated .plugin files to bundle
#      PLUGIN_API_DIR      dir with the plugin API (plugins.js, plugins-ui.js, plugins.css)
#      STRIP               strip binary for the target architecture
set -euo pipefail

TARBALL="$(realpath "$1")"
OUT_DIR="${2:-.}"
mkdir -p "$OUT_DIR"
OUT_DIR="$(realpath "$OUT_DIR")"

name="$(basename "$TARBALL" .tar.xz)"          # euro-office-euro-office-9.3.8-0-x86_64
ARCH="${name##*-}"
case "$ARCH" in
    x86_64|aarch64) ;;
    *) echo "can't tell the architecture from $TARBALL" >&2; exit 1 ;;
esac

work="$(mktemp -d)"
trap 'rm -rf "$work"' EXIT
appdir="$work/AppDir"
mkdir -p "$appdir"

echo "Extracting $TARBALL"
tar -xJf "$TARBALL" -C "$appdir"

# The release binaries carry full debug info (libcef.so alone: 1.1 GB of
# which ~900 MB is DWARF). Strip it like distribution packages do (dh_strip:
# --strip-unneeded); that roughly halves the AppImage.
if [ -z "${STRIP:-}" ]; then
    if [ "$ARCH" = "$(uname -m)" ]; then STRIP=strip; else STRIP="$ARCH-linux-gnu-strip"; fi
fi
command -v "$STRIP" >/dev/null || { echo "$STRIP not found (set STRIP)" >&2; exit 1; }
echo "Stripping debug info with $STRIP"
find "$appdir" -type f -print0 | while IFS= read -r -d '' f; do
    [ "$(head -c4 "$f" | od -An -c | tr -d ' ')" = '177ELF' ] || continue
    chmod u+w "$f"
    "$STRIP" --strip-unneeded "$f"
done

bin="$(find "$appdir/opt" -mindepth 3 -maxdepth 3 -type f -name DesktopEditors | head -1)"
[ -n "$bin" ] || { echo "no opt/*/*/DesktopEditors in $TARBALL" >&2; exit 1; }
app_rel="${bin#"$appdir"/}"; app_rel="${app_rel%/DesktopEditors}"   # opt/euro-office/euro-office

# Bundled plugins: the release ships an empty editors/sdkjs-plugins. Each
# .plugin (a zip with config.json, as published by ONLYOFFICE/onlyoffice.github.io)
# goes into a folder named after its GUID; the plugin API its pages load as
# ../v1/plugins.js goes into v1/.
if [ -n "${PLUGINS:-}" ]; then
    [ -n "${PLUGIN_API_DIR:-}" ] || { echo "PLUGINS needs PLUGIN_API_DIR (plugins.js, plugins-ui.js, plugins.css)" >&2; exit 1; }
    plugdir="$appdir/$app_rel/editors/sdkjs-plugins"
    mkdir -p "$plugdir/v1"
    for f in plugins.js plugins-ui.js plugins.css; do
        install -m 644 "$PLUGIN_API_DIR/$f" "$plugdir/v1/$f"
    done
    for p in $PLUGINS; do
        tmp="$work/plugin"
        rm -rf "$tmp"; mkdir -p "$tmp"
        unzip -q "$p" -d "$tmp"
        guid="$(grep -o -m1 '"guid"[^,]*' "$tmp/config.json" | grep -o '{[0-9A-Fa-f-]*}')"
        [ -n "$guid" ] || { echo "no guid in $p" >&2; exit 1; }
        rm -rf "${plugdir:?}/$guid"
        mv "$tmp" "$plugdir/$guid"
        echo "Bundled plugin $(basename "$p") as sdkjs-plugins/$guid"
    done
fi

desktop="$(find "$appdir/usr/share/applications" -maxdepth 1 -name '*.desktop' | head -1)"
[ -n "$desktop" ] || { echo "no desktop entry in $TARBALL" >&2; exit 1; }
exec_name="$(basename "$desktop" .desktop)"

# AppRun: what usr/bin/<exec> does, relative to the mount point.
cat > "$appdir/AppRun" <<EOF
#!/bin/sh
HERE="\$(dirname "\$(readlink -f "\$0")")"
APP_PATH="\$HERE/$app_rel"
export LD_LIBRARY_PATH="\$APP_PATH:\$APP_PATH/converter\${LD_LIBRARY_PATH:+:\$LD_LIBRARY_PATH}"
export LD_PRELOAD="\$APP_PATH/libcef.so\${LD_PRELOAD:+:\$LD_PRELOAD}"
exec "\$APP_PATH/DesktopEditors" "\$@"
EOF
chmod 755 "$appdir/AppRun"
# The wrapper points at /opt; AppRun replaces it.
rm -f "$appdir/usr/bin/$exec_name"

sed -i -E "s|^Exec=/usr/bin/$exec_name|Exec=$exec_name|" "$desktop"
cp "$desktop" "$appdir/$exec_name.desktop"

icon=""
for size in 256x256 128x128 64x64 48x48; do
    f="$appdir/usr/share/icons/hicolor/$size/apps/$exec_name.png"
    [ -f "$f" ] && { icon="$f"; break; }
done
[ -n "$icon" ] || { echo "no icon for $exec_name in $TARBALL" >&2; exit 1; }
cp "$icon" "$appdir/$exec_name.png"
ln -s "$exec_name.png" "$appdir/.DirIcon"
# Whoever runs the AppImage must be able to read all of it (the tarball has
# some 0600 files, e.g. provenance.json).
chmod -R a+rX "$appdir"

if [ -z "${APPIMAGETOOL:-}" ]; then
    if command -v appimagetool >/dev/null; then
        APPIMAGETOOL="$(command -v appimagetool)"
    else
        echo "Downloading appimagetool"
        mkdir -p "$work/tool"
        APPIMAGETOOL="$work/tool/appimagetool"
        curl -fsSL -o "$APPIMAGETOOL" \
            "https://github.com/AppImage/appimagetool/releases/download/continuous/appimagetool-$(uname -m).AppImage"
        chmod 755 "$APPIMAGETOOL"
    fi
fi

out="$OUT_DIR/$name.AppImage"
args=(--no-appstream)
[ -n "${UPDATE_INFORMATION:-}" ] && args+=(-u "$UPDATE_INFORMATION")
echo "Building $out"
# Extract-and-run: no FUSE needed. appimagetool writes the .zsync into the
# working directory.
(cd "$OUT_DIR" && ARCH="$ARCH" APPIMAGE_EXTRACT_AND_RUN=1 "$APPIMAGETOOL" "${args[@]}" "$appdir" "$out")
if [ -n "${UPDATE_INFORMATION:-}" ] && [ ! -f "$out.zsync" ]; then
    command -v zsyncmake >/dev/null || { echo "no .zsync written and zsyncmake not found" >&2; exit 1; }
    (cd "$OUT_DIR" && zsyncmake -u "$(basename "$out")" -o "$out.zsync" "$out")
fi
echo "AppImage ready: $out"
if [ -f "$out.zsync" ]; then echo "zsync ready:    $out.zsync"; fi
