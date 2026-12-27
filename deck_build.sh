#!/bin/sh
# Builds the runtime library (libtotkrt.a) from this checkout on a Steam Deck or another x86-64 Linux PC and puts it
# into an extracted copy of the released AppImage, so a change in runtime/ can be tried without a new AppImage.
#
# The compiler, sysroot, library headers and Ninja come from the AppImage itself: the build command is the one
# tools/build_skyward_linux.py (build_runtime_lib) uses for the release. The launcher hashes libtotkrt.a into its
# build stamp (crates/st-launcher/src/pipeline.rs compute_expected_build_stamp), so it relinks the game at the next
# Play once the library differs.
#
# Only for changes that leave runtime/*.h alone: the game's generated C is compiled against the headers inside the
# AppImage, which this script does not replace.
#
#   ./deck_build.sh                      # finds SteelTemple-SkywardTears-*.AppImage in the usual folders
#   ./deck_build.sh /path/to/the.AppImage
#   ./deck_build.sh --restore            # puts the AppImage's own library back into the extracted copy
#
# Everything it writes goes under build/deck/ (ignored by git). Game data and saves are not touched.
set -eu

ROOT=$(cd "$(dirname "$0")" && pwd)
WORK="$ROOT/build/deck"
BUNDLE="$WORK/squashfs-root"
LIB="$BUNDLE/runtime/libtotkrt.a"
ORIG="$WORK/libtotkrt.a.orig"
DATA="$HOME/.local/share/SteelTemple-SkywardTears"

die() { echo "deck_build: $*" >&2; exit 1; }

RESTORE=0
APPIMAGE=
for arg in "$@"; do
    case "$arg" in
        --restore) RESTORE=1 ;;
        -h|--help) sed -n '2,17p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
        -*) die "unknown option $arg (see --help)" ;;
        *) APPIMAGE=$arg ;;
    esac
done

if [ "$RESTORE" = 1 ]; then
    [ -f "$ORIG" ] || die "no saved library at $ORIG: nothing to restore"
    cp "$ORIG" "$LIB"
    echo "deck_build: restored the AppImage's own library. Start $BUNDLE/AppRun and press Play to relink."
    exit 0
fi

[ "$(uname -s)" = Linux ] || die "this builds the Linux runtime: run it on the Deck (found $(uname -s))"
[ "$(uname -m)" = x86_64 ] || die "this builds for x86-64 (found $(uname -m))"
command -v python3 >/dev/null || die "python3 is not on PATH"
python3 -c 'import sys; sys.exit(sys.version_info < (3, 10))' || die "python3 is older than 3.10"

mkdir -p "$WORK"

# The extracted AppImage, once. A second run reuses it.
if [ ! -f "$LIB" ]; then
    if [ -z "$APPIMAGE" ]; then
        for dir in "$HOME" "$HOME/Downloads" "$HOME/Applications" "$HOME/Desktop" "$ROOT"; do
            for f in "$dir"/SteelTemple-SkywardTears-*.AppImage; do
                [ -f "$f" ] && APPIMAGE=$f   # the last match in name order: the highest version in the last folder
            done
            [ -n "$APPIMAGE" ] && break
        done
    fi
    [ -n "$APPIMAGE" ] || die "no SteelTemple-SkywardTears-*.AppImage found: pass its path"
    [ -f "$APPIMAGE" ] || die "$APPIMAGE is not a file"
    [ -x "$APPIMAGE" ] || die "$APPIMAGE is not executable: chmod +x it first"
    APPIMAGE=$(cd "$(dirname "$APPIMAGE")" && pwd)/$(basename "$APPIMAGE")
    echo "deck_build: extracting $APPIMAGE into $WORK"
    (cd "$WORK" && "$APPIMAGE" --appimage-extract >/dev/null)
    [ -f "$LIB" ] || die "the extracted AppImage has no runtime/libtotkrt.a (looked in $BUNDLE)"
fi

for need in llvm/bin/clang llvm/sysroot runtime/deps bin/ninja AppRun; do
    [ -e "$BUNDLE/$need" ] || die "the extracted AppImage has no $need (looked in $BUNDLE)"
done

# The AppImage's own library, kept once for --restore.
[ -f "$ORIG" ] || cp "$LIB" "$ORIG"

echo "deck_build: building libtotkrt.a from $ROOT/runtime"
python3 "$ROOT/tools/build_game.py" --make-runtime-lib \
    --version totkns2 \
    --expected "$ROOT/tools/data/expected-totkns2.json" \
    --out "$WORK/rtlib" \
    --toolchain "$BUNDLE/llvm" \
    --sysroot "$BUNDLE/llvm/sysroot" \
    --deps "$BUNDLE/runtime/deps" \
    --ninja "$BUNDLE/bin/ninja"

BUILT="$WORK/rtlib/libtotkrt.a"
[ -f "$BUILT" ] || die "the build left no $BUILT"
# The release refuses a library whose movie decoder was compiled without FFmpeg's H.264 (cutscenes would not play).
grep -q -a avcodec_find_decoder "$WORK/rtlib/obj/runtime/h264_sdl.o" 2>/dev/null ||
    die "h264_sdl.o was compiled without FFmpeg H.264 support: the library was not installed"

cp "$BUILT" "$LIB"

cat <<EOF
deck_build: installed the new library into the extracted AppImage.

  Start the launcher:   $BUNDLE/AppRun
  Then press Play: it relinks the game first, because the library changed.

  If it does not relink, delete $DATA/.st-build-stamp and press Play again.
  To go back:           $0 --restore   (or start the original AppImage)
EOF
