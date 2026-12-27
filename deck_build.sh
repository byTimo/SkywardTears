#!/bin/sh
# Puts this checkout's runtime changes into an extracted copy of the released AppImage on a Steam Deck or another
# x86-64 Linux PC, so a change in runtime/ can be tried without a new AppImage.
#
# The AppImage carries the compiler, sysroot, library headers, Ninja and llvm-ar the player's PC links the game with,
# but its sysroot has no C++ standard headers, so it cannot compile the whole runtime library (libtotkrt.a). This
# script therefore compiles only the runtime/*.c files that differ from the release the AppImage was built from, with
# the flags tools/build_game.py --make-runtime-lib gives them (the command of tools/build_skyward_linux.py
# build_runtime_lib), and replaces those objects in a copy of the AppImage's own library. The launcher hashes
# libtotkrt.a into its build stamp (crates/st-launcher/src/pipeline.rs compute_expected_build_stamp), so it relinks
# the game at the next Play once the library differs.
#
# It refuses changes it cannot carry: a changed header (the game's generated C is compiled against the headers
# inside the AppImage) or a changed C++ file. Those need a new AppImage.
#
#   ./deck_build.sh                      # finds *SkywardTears*.AppImage under the home folder or an SD card
#   ./deck_build.sh /path/to/the.AppImage
#   ./deck_build.sh --base=REV           # the commit the AppImage was built from (default: where this branch left origin/main)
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
BASE=
for arg in "$@"; do
    case "$arg" in
        --restore) RESTORE=1 ;;
        --base=*) BASE=${arg#--base=} ;;
        -h|--help) sed -n '2,21p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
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
        # Anywhere a few folders below the home folder, this checkout or a mounted SD card, whatever the file's exact
        # name and letter case; the last in name order, so the highest version.
        APPIMAGE=$(find "$HOME" "$ROOT" /run/media -maxdepth 5 -type f -iname '*SkywardTears*.AppImage' \
                        -not -path "$WORK/*" 2>/dev/null | sort | tail -n 1)
        [ -n "$APPIMAGE" ] || die "found no *SkywardTears*.AppImage under $HOME, $ROOT or /run/media.
  Pass the file itself, in quotes if its path has spaces:  $0 \"/path/to/SteelTemple-SkywardTears-0.3.1-x86_64.AppImage\""
        echo "deck_build: using $APPIMAGE"
    fi
    case "$APPIMAGE" in
        "~/"*) APPIMAGE="$HOME/${APPIMAGE#\~/}" ;;   # a quoted ~ the shell did not expand
    esac
    if [ -d "$APPIMAGE" ]; then
        die "$APPIMAGE is a folder: pass the .AppImage file inside it"
    fi
    [ -f "$APPIMAGE" ] || die "there is no file at $APPIMAGE (check the path; quote it if it has spaces)"
    APPIMAGE=$(cd "$(dirname "$APPIMAGE")" && pwd)/$(basename "$APPIMAGE")
    # An AppImage extracts itself, so it has to be runnable. One without the executable bit (a fresh download, or a
    # card whose file system has none) is copied into the work folder and run from there; the original stays as it is.
    COPY=
    if [ ! -x "$APPIMAGE" ]; then
        COPY="$WORK/appimage-copy.AppImage"
        echo "deck_build: $APPIMAGE is not executable; working on a copy"
        cp "$APPIMAGE" "$COPY"
        chmod +x "$COPY"
        APPIMAGE=$COPY
    fi
    echo "deck_build: extracting $APPIMAGE into $WORK"
    rm -rf "$BUNDLE"
    (cd "$WORK" && "$APPIMAGE" --appimage-extract >/dev/null) ||
        die "$APPIMAGE did not extract. If it sits on an SD card, copy it to $HOME and pass that copy;
  otherwise check that it is a complete download of the Linux AppImage."
    [ -z "$COPY" ] || rm -f "$COPY"
    [ -f "$LIB" ] || die "the extracted AppImage has no runtime/libtotkrt.a (looked in $BUNDLE)"
fi

for need in llvm/bin/clang llvm/bin/llvm-ar llvm/sysroot runtime/deps bin/ninja AppRun; do
    [ -e "$BUNDLE/$need" ] || die "the extracted AppImage has no $need (looked in $BUNDLE)"
done
AR="$BUNDLE/llvm/bin/llvm-ar"

# The AppImage's own library, kept once: every run starts from it, and --restore puts it back.
[ -f "$ORIG" ] || cp "$LIB" "$ORIG"

# What differs from the release, committed or not.
cd "$ROOT"
if [ -z "$BASE" ]; then
    BASE=$(git merge-base HEAD origin/main 2>/dev/null) ||
        die "cannot tell which commit the AppImage was built from (no origin/main here): pass --base=REV"
fi
git rev-parse -q --verify "$BASE^{commit}" >/dev/null || die "--base=$BASE is not a commit of this repository"
CHANGED=$(git diff --name-only "$BASE" -- runtime)
[ -n "$CHANGED" ] || die "runtime/ does not differ from $BASE: nothing to build"
SOURCES=
for f in $CHANGED; do
    case "$f" in
        *.c) [ -f "$f" ] || die "$f was deleted: the AppImage's library would keep its object. This needs a new AppImage."
             SOURCES="$SOURCES $f" ;;
        *.md|*.txt|*.example) ;;   # not compiled
        *) die "$f changed, and only runtime/*.c files can be swapped into the AppImage's library (its sysroot has no
  C++ standard headers, and the game's generated C uses the AppImage's own runtime headers). This needs a new AppImage." ;;
    esac
done
[ -n "$SOURCES" ] || die "no runtime/*.c file differs from $BASE: nothing to build"
echo "deck_build: changed since $(git rev-parse --short "$BASE"):$SOURCES"

# build_game.py writes build/deck/rtlib/build.ninja with every runtime file's compile command and then builds them
# all, which stops at the first C++ file. Only the Ninja file is wanted from it; its output goes to a log.
LOG="$WORK/build_game.log"
NINJA_FILE="$WORK/rtlib/build.ninja"
rm -f "$NINJA_FILE"
python3 "$ROOT/tools/build_game.py" --make-runtime-lib \
    --version totkns2 \
    --expected "$ROOT/tools/data/expected-totkns2.json" \
    --out "$WORK/rtlib" \
    --toolchain "$BUNDLE/llvm" \
    --sysroot "$BUNDLE/llvm/sysroot" \
    --deps "$BUNDLE/runtime/deps" \
    --ninja "$BUNDLE/bin/ninja" >"$LOG" 2>&1 || true
[ -f "$NINJA_FILE" ] || { tail -n 20 "$LOG" >&2; die "build_game.py wrote no $NINJA_FILE (its output is in $LOG)"; }

# The changed files' objects, by the names build.ninja gives them (paths from the checkout's root).
OBJECTS=
for f in $SOURCES; do
    OBJECTS="$OBJECTS build/deck/rtlib/obj/${f%.c}.o"
done
echo "deck_build: compiling$SOURCES"
# shellcheck disable=SC2086   # the lists are split on purpose: paths under runtime/ have no spaces
"$BUNDLE/bin/ninja" -f "$NINJA_FILE" $OBJECTS || die "the compile failed (see above)"

# A copy of the AppImage's library with those members replaced. ar names a member by its file name alone, so each
# must be in the library exactly once, or the swap would add a second copy or replace the wrong one.
NEW="$WORK/libtotkrt.a.new"
cp "$ORIG" "$NEW"
MEMBERS=$("$AR" t "$NEW")
SWAPPED=
for o in $OBJECTS; do
    [ -f "$o" ] || die "the compile left no $o"
    name=$(basename "$o")
    n=$(printf '%s\n' "$MEMBERS" | grep -c -x -F "$name" || true)
    [ "$n" = 1 ] || die "the AppImage's library holds $name $n times, not once: cannot swap it safely"
    case "$name" in
        # The release refuses a movie decoder compiled without FFmpeg's H.264 (cutscenes would not play).
        h264_sdl.o) grep -q -a avcodec_find_decoder "$o" || die "h264_sdl.o was compiled without FFmpeg H.264 support" ;;
    esac
    SWAPPED="$SWAPPED $name"
done
# shellcheck disable=SC2086
"$AR" rs "$NEW" $OBJECTS
mv "$NEW" "$LIB"

cat <<EOF
deck_build: swapped$SWAPPED into the extracted AppImage's library.

  Start the launcher:   $BUNDLE/AppRun
  Then press Play: it relinks the game first, because the library changed.

  If it does not relink, delete $DATA/.st-build-stamp and press Play again.
  To go back:           $0 --restore   (or start the original AppImage)
EOF
