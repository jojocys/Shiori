#!/bin/zsh
# Builds the Shiori Wine runtime overlay described by runtime-overlay/manifest.json:
#   - winegstreamer.dll rebuilt from Wine source with the patches in runtime-overlay/patches
#     (x86_64 required, i386 best effort), cross-compiled with llvm-mingw;
#   - DXMT winemetal.dll/.so and the DXMT/DXVK D3D10/11 PE DLLs.
# Output: dist/runtime-overlay/ (kept outside .build, which swift package clean wipes; override with RUNTIME_OVERLAY_OUT), with overlay-manifest.json
# listing every file and its SHA-256. Downloads and build trees live in RUNTIME_OVERLAY_CACHE.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
OVERLAY_SRC="$ROOT_DIR/runtime-overlay"
MANIFEST="$OVERLAY_SRC/manifest.json"
OUT_DIR="${RUNTIME_OVERLAY_OUT:-$ROOT_DIR/dist/runtime-overlay}"
CACHE_DIR="${RUNTIME_OVERLAY_CACHE:-$HOME/Library/Caches/Shiori/runtime-overlay}"
JOBS="${JOBS:-$(sysctl -n hw.ncpu)}"
FORCE="${RUNTIME_OVERLAY_FORCE:-0}"

die() { echo "build_runtime_overlay: $*" >&2; exit 1; }
sha256() { shasum -a 256 "$1" | awk '{print $1}'; }
field() { /usr/bin/python3 -I -c 'import json,sys; v=json.load(open(sys.argv[1]))["components"][sys.argv[2]]; print(v[sys.argv[3]])' "$MANIFEST" "$1" "$2"; }
file_map() { /usr/bin/python3 -I -c 'import json,sys; [print(k + "\t" + v) for k, v in json.load(open(sys.argv[1]))["components"][sys.argv[2]]["files"].items()]' "$MANIFEST" "$1"; }

[[ -f "$MANIFEST" ]] || die "missing $MANIFEST"

# Inputs that define the overlay; any change forces a rebuild.
STAMP="$(
  {
    sha256 "$MANIFEST"
    sha256 "$0"
    for p in "$OVERLAY_SRC"/patches/**/*.patch(N); do sha256 "$p"; done
  } | shasum -a 256 | awk '{print $1}'
)"

if [[ "$FORCE" != "1" && -f "$OUT_DIR/overlay-manifest.json" ]]; then
  if /usr/bin/python3 -I - "$OUT_DIR" "$STAMP" <<'PY'
import hashlib, json, sys
from pathlib import Path
out, stamp = Path(sys.argv[1]), sys.argv[2]
m = json.loads((out / "overlay-manifest.json").read_text())
ok = m.get("stamp") == stamp and all(
    (out / rel).is_file() and hashlib.sha256((out / rel).read_bytes()).hexdigest() == digest
    for rel, digest in m["files"].items())
sys.exit(0 if ok else 1)
PY
  then
    echo "Runtime overlay up to date: $OUT_DIR"
    exit 0
  fi
fi

mkdir -p "$CACHE_DIR/downloads"

# Download into a fresh directory, verify size and SHA-256, then move into the cache.
fetch() {
  local name="$1" url file expected size dest tmp
  url="$(field "$name" url)"; file="$(field "$name" file)"
  expected="$(field "$name" sha256)"; size="$(field "$name" size)"
  dest="$CACHE_DIR/downloads/$name/$file"
  if [[ -f "$dest" && "$(sha256 "$dest")" == "$expected" ]]; then
    REPLY="$dest"; return
  fi
  rm -f "$dest"
  mkdir -p "${dest:h}"
  tmp="$(mktemp -d "$CACHE_DIR/downloads/.fetch.XXXXXX")"
  echo "Downloading $url" >&2
  curl --fail --location --retry 5 --retry-all-errors --retry-delay 3 --silent --show-error --proto '=https' --proto-redir '=https' \
    --connect-timeout 20 --max-time 1800 --max-filesize $((size + 1)) --output "$tmp/$file" "$url"
  [[ "$(stat -f %z "$tmp/$file")" == "$size" ]] || { rm -rf "$tmp"; die "$name: size mismatch"; }
  [[ "$(sha256 "$tmp/$file")" == "$expected" ]] || { rm -rf "$tmp"; die "$name: SHA-256 mismatch"; }
  mv "$tmp/$file" "$dest"
  rm -rf "$tmp"
  REPLY="$dest"
}

# Extract an archive into a fresh directory named after its SHA-256 (reused if complete).
extract() {
  local archive="$1" dir="$CACHE_DIR/extract/$(sha256 "$1")"
  if [[ ! -f "$dir/.complete" ]]; then
    rm -rf "$dir"; mkdir -p "$dir"
    tar -xf "$archive" -C "$dir"
    touch "$dir/.complete"
  fi
  REPLY="$dir"
}

# --- Toolchain -------------------------------------------------------------
BISON="${BISON:-}"
if [[ -z "$BISON" ]] && command -v brew >/dev/null 2>&1; then
  candidate="$(brew --prefix bison 2>/dev/null)/bin/bison"
  [[ -x "$candidate" ]] && BISON="$candidate"
fi
[[ -n "$BISON" && -x "$BISON" ]] || die "GNU bison >= 3.0 is required (brew install bison, or set BISON=)"
bison_major="$("$BISON" --version | head -1 | sed -E 's/.* ([0-9]+)\..*/\1/')"
(( bison_major >= 3 )) || die "$BISON is too old; Wine needs bison >= 3.0"

fetch llvm-mingw; extract "$REPLY"
LLVM_MINGW_BIN="$(print -l "$REPLY"/llvm-mingw-*/bin(N/) | head -1)"
[[ -x "$LLVM_MINGW_BIN/x86_64-w64-mingw32-clang" ]] || die "llvm-mingw toolchain not found after extraction"

# --- Wine winegstreamer ----------------------------------------------------
fetch wine-source; WINE_ARCHIVE="$REPLY"
WINE_VERSION="$(field wine-source version)"
BUILD_DIR="$CACHE_DIR/wine-build/${STAMP[1,16]}"
WINE_TREE="$BUILD_DIR/wine-$WINE_VERSION"
if [[ ! -f "$BUILD_DIR/.configured" ]]; then
  rm -rf "$BUILD_DIR"; mkdir -p "$BUILD_DIR"
  tar -xf "$WINE_ARCHIVE" -C "$BUILD_DIR"
  [[ -d "$WINE_TREE" ]] || die "unexpected Wine source layout"
  for rel in ${(f)"$(/usr/bin/python3 -I -c 'import json,sys; [print(p) for p in json.load(open(sys.argv[1]))["components"]["wine-source"]["patches"]]' "$MANIFEST")"}; do
    echo "Applying $rel"
    patch -d "$WINE_TREE" -p1 --forward --fuzz=0 < "$OVERLAY_SRC/$rel"
  done
  echo "Configuring Wine $WINE_VERSION (PE side only is built)..."
  (
    cd "$WINE_TREE"
    PATH="$LLVM_MINGW_BIN:$PATH" BISON="$BISON" ./configure \
      --enable-archs=x86_64,i386 \
      --enable-winegstreamer \
      --disable-tests \
      --without-x --without-freetype --without-gstreamer --without-vulkan \
      --without-cups --without-sane --without-gphoto --without-krb5 \
      --without-gnutls --without-sdl --without-usb --without-pcap \
      --without-v4l2 --without-netapi --without-capi --without-opencl \
      --without-pulse --without-oss --without-alsa --without-dbus \
      --without-inotify --without-udev --without-unwind --without-ffmpeg \
      > "$BUILD_DIR/configure.log" 2>&1
  ) || die "Wine configure failed; see $BUILD_DIR/configure.log"
  touch "$BUILD_DIR/.configured"
fi

typeset -A WINE_STATUS
for target in ${(f)"$(/usr/bin/python3 -I -c 'import json,sys; [print(k) for k in json.load(open(sys.argv[1]))["wine_builds"]]' "$MANIFEST")"}; do
  required="$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["wine_builds"][sys.argv[2]]["required"])' "$MANIFEST" "$target")"
  log="$BUILD_DIR/make-${${target:h}:t}.log"
  echo "Building $target ..."
  if (cd "$WINE_TREE" && PATH="$LLVM_MINGW_BIN:$PATH" make -j"$JOBS" "$target" > "$log" 2>&1); then
    WINE_STATUS[$target]=built
  elif [[ "$required" == "True" ]]; then
    tail -30 "$log" >&2
    die "required target $target failed; see $log"
  else
    echo "warning: optional target $target failed (see $log); Wine's original DLL stays in place" >&2
    WINE_STATUS[$target]=failed
  fi
done

# --- Translation layers ----------------------------------------------------
fetch dxmt; extract "$REPLY"; DXMT_DIR="$REPLY"
fetch dxvk; extract "$REPLY"; DXVK_DIR="$REPLY"

# --- Assemble --------------------------------------------------------------
STAGE="$(mktemp -d "${OUT_DIR:h}/.runtime-overlay.XXXXXX" 2>/dev/null || { mkdir -p "${OUT_DIR:h}"; mktemp -d "${OUT_DIR:h}/.runtime-overlay.XXXXXX"; })"
place() {
  local src="$1" rel="$2"
  [[ -f "$src" ]] || die "missing overlay input $src"
  mkdir -p "$STAGE/${rel:h}"
  cp "$src" "$STAGE/$rel"
  chmod 644 "$STAGE/$rel"
}
for target in ${(k)WINE_STATUS}; do
  [[ "${WINE_STATUS[$target]}" == built ]] || continue
  dest="$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["wine_builds"][sys.argv[2]]["dest"])' "$MANIFEST" "$target")"
  place "$WINE_TREE/$target" "$dest"
done
# Clear Wine's "builtin DLL" PE marker (16 bytes at offset 0x40) so a builtin-only
# release loads as a native DLL from system32 or a game directory. Fails if the
# marker is absent, so a changed upstream layout is noticed instead of shipped.
clear_builtin_marker() {
  /usr/bin/python3 -I - "$1" <<'PY'
import sys
path = sys.argv[1]
data = bytearray(open(path, "rb").read())
marker = b"Wine builtin DLL"
if data[:2] != b"MZ" or data[0x40:0x40 + len(marker)] != marker:
    sys.exit(f"{path}: expected a Wine builtin PE DLL")
data[0x40:0x40 + len(marker)] = bytes(len(marker))
open(path, "wb").write(data)
PY
}
for component dir in dxmt "$DXMT_DIR" dxvk "$DXVK_DIR"; do
  marker_prefix="$(/usr/bin/python3 -I -c 'import json,sys; print(json.load(open(sys.argv[1]))["components"][sys.argv[2]].get("clear_builtin_marker_under", ""))' "$MANIFEST" "$component")"
  while IFS=$'\t' read -r src rel; do
    place "$dir/$src" "$rel"
    if [[ -n "$marker_prefix" && "$rel" == "$marker_prefix"* ]]; then
      clear_builtin_marker "$STAGE/$rel" || die "cannot clear builtin marker of $rel"
    fi
  done < <(file_map "$component")
done
chmod 755 "$STAGE"/wine/lib/wine/x86_64-unix/*.so(N)

/usr/bin/python3 -I - "$STAGE" "$STAMP" "$WINE_VERSION" "${(@kv)WINE_STATUS}" <<'PY'
import hashlib, json, sys
from pathlib import Path
stage, stamp, wine_version, *status = sys.argv[1:]
stage = Path(stage)
files = {str(p.relative_to(stage)): hashlib.sha256(p.read_bytes()).hexdigest()
         for p in sorted(stage.rglob("*")) if p.is_file()}
manifest = {"schema": 1, "stamp": stamp, "wine_version": wine_version,
            "wine_builds": dict(zip(status[::2], status[1::2])), "files": files}
(stage / "overlay-manifest.json").write_text(json.dumps(manifest, indent=2, sort_keys=True) + "\n")
PY

rm -rf "$OUT_DIR"
mv "$STAGE" "$OUT_DIR"
chmod 755 "$OUT_DIR"
echo "Runtime overlay ready: $OUT_DIR"
/usr/bin/python3 -I -c 'import json,sys; m=json.load(open(sys.argv[1])); [print(f"  {v}  {k}") for k, v in m["files"].items()]; print("  wine builds:", m["wine_builds"])' "$OUT_DIR/overlay-manifest.json"
