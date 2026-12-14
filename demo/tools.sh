#!/usr/bin/env bash
# Pinned tools for the demo video, installed for the current user (no root):
# VHS 2 (renders the terminal itself: no ttyd, no browser), a static ffmpeg
# (VHS needs it on PATH; make.sh uses it for music, mix, GIF) and the JetBrains
# Mono font (VHS finds it through XDG_DATA_DIRS). Every download is checked
# against a pinned sha256.
#
#   demo/tools.sh          install what is missing, print the tools dir
#
# Tools dir: $HG_DEMO_TOOLS, default ~/.cache/hostgraph-demo
#   bin/vhs bin/ffmpeg bin/ffprobe   share/fonts/JetBrainsMono-*.ttf
# make.sh puts bin/ first on PATH and share/ in XDG_DATA_DIRS.
#
# To upgrade a tool, change its version, URL and sha256 here (deliberately,
# like the Zig pin) and check a recording. BtbN deletes its daily ffmpeg
# builds after about two weeks but keeps the month-end ones for about two
# years: pin a month-end build.
set -euo pipefail

T=${HG_DEMO_TOOLS:-$HOME/.cache/hostgraph-demo}

VHS_VERSION=2.0.0
VHS_URL=https://github.com/charmbracelet/vhs/releases/download/v$VHS_VERSION/vhs_${VHS_VERSION}_Linux_x86_64.tar.gz
VHS_SHA256=d6c9a967824f4e324194c042f40bc692dc8441c0d60028d38ec8cb6f4924293b

FFMPEG_NAME=ffmpeg-n9.1-7-gb19b76de55-linux64-gpl-9.1
FFMPEG_URL=https://github.com/BtbN/FFmpeg-Builds/releases/download/autobuild-2026-11-30-12-45/$FFMPEG_NAME.tar.xz
FFMPEG_SHA256=1baa4ab43583a6c9882e7c7e61ed3bf16f8f09254c9a4265d616c30fe1fdf173

FONT_VERSION=2.304
FONT_URL=https://github.com/JetBrains/JetBrainsMono/releases/download/v$FONT_VERSION/JetBrainsMono-$FONT_VERSION.zip
FONT_SHA256=6f6376c6ed2960ea8a963cd7387ec9d76e3f629125bc33d1fdcd7eb7012f7bbf

log() { echo "tools: $*" >&2; }

# fetch URL SHA256 -> path of the verified download (in a fresh directory)
fetch() {
    local url=$1 sum=$2 d f
    d=$(mktemp -d "$T/dl.XXXXXX")
    f=$d/${url##*/}
    log "downloading ${url##*/}"
    curl -fsSL --retry 3 -o "$f" "$url"
    if ! echo "$sum  $f" | sha256sum -c --quiet; then
        log "checksum mismatch for $url"
        rm -rf "$d"
        return 1
    fi
    printf '%s\n' "$f"
}

mkdir -p "$T/bin" "$T/share/fonts"

if [ ! -x "$T/bin/vhs" ] || [ "$("$T/bin/vhs" --version 2>/dev/null | awk '{print $3}')" != "v$VHS_VERSION" ]; then
    f=$(fetch "$VHS_URL" "$VHS_SHA256")
    tar xzf "$f" -C "${f%/*}"
    install -m 755 "${f%/*}/vhs_${VHS_VERSION}_Linux_x86_64/vhs" "$T/bin/vhs"
    rm -rf "${f%/*}"
fi

if [ ! -x "$T/bin/ffmpeg" ] || [ "$(cat "$T/bin/.ffmpeg-name" 2>/dev/null)" != "$FFMPEG_NAME" ]; then
    f=$(fetch "$FFMPEG_URL" "$FFMPEG_SHA256")
    tar xJf "$f" -C "${f%/*}" "$FFMPEG_NAME/bin/ffmpeg" "$FFMPEG_NAME/bin/ffprobe"
    install -m 755 "${f%/*}/$FFMPEG_NAME/bin/ffmpeg" "${f%/*}/$FFMPEG_NAME/bin/ffprobe" "$T/bin/"
    echo "$FFMPEG_NAME" > "$T/bin/.ffmpeg-name"
    rm -rf "${f%/*}"
fi

if [ "$(cat "$T/share/fonts/.version" 2>/dev/null)" != "$FONT_VERSION" ]; then
    f=$(fetch "$FONT_URL" "$FONT_SHA256")
    # The four static faces only (python's zipfile: unzip may be missing).
    python3 -I - "$f" "$T/share/fonts" <<'EOF'
import sys, zipfile, os
z = zipfile.ZipFile(sys.argv[1])
for face in ("Regular", "Bold", "Italic", "BoldItalic"):
    name = "fonts/ttf/JetBrainsMono-%s.ttf" % face
    with open(os.path.join(sys.argv[2], os.path.basename(name)), "wb") as out:
        out.write(z.read(name))
EOF
    echo "$FONT_VERSION" > "$T/share/fonts/.version"
    rm -rf "${f%/*}"
fi

printf '%s\n' "$T"
