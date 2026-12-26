#!/bin/bash
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
. "${SCRIPT_DIR}/appimage-libraries.sh"

GNU_ARCH="$(uname -m)"

fail() {
  echo "FAIL: $*" >&2
  exit 1
}

assert_file() {
  [ -f "$1" ] || fail "expected file $1"
}

assert_absent() {
  [ ! -e "$1" ] || fail "unexpected file $1"
}

if command -v cc >/dev/null 2>&1; then
  CC_BIN=cc
elif command -v gcc >/dev/null 2>&1; then
  CC_BIN=gcc
else
  fail "cc or gcc is required to build ELF fixtures"
fi

WORK="$(mktemp -d)"
cleanup() {
  rm -rf -- "${WORK:?WORK is unset}"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM

SRC="$WORK/src"
TARGET="$WORK/target-root/usr/lib/${GNU_ARCH}-linux-gnu"
DEST="$WORK/appdir/usr/lib"
LOADER_DIR="$DEST/gdk-pixbuf-2.0/2.0.0/loaders"
mkdir -p "$SRC" "$TARGET" "$LOADER_DIR"

cat > "$SRC/nested.c" <<'EOF'
int gozik_test_nested(void) { return 42; }
EOF
cat > "$SRC/jpeg.c" <<'EOF'
extern int gozik_test_nested(void);
int gozik_test_jpeg(void) { return gozik_test_nested(); }
EOF
cat > "$SRC/loader.c" <<'EOF'
extern int gozik_test_jpeg(void);
int gozik_test_loader(void) { return gozik_test_jpeg(); }
EOF

"$CC_BIN" -shared -fPIC -Wl,-soname,libgoziknested.so.1 \
  -o "$TARGET/libgoziknested.so.1" "$SRC/nested.c"
"$CC_BIN" -shared -fPIC -Wl,-soname,libjpeg.so.8 \
  -o "$TARGET/libjpeg.so.8" "$SRC/jpeg.c" "$TARGET/libgoziknested.so.1"
"$CC_BIN" -shared -fPIC \
  -o "$LOADER_DIR/io-jpeg.so" "$SRC/loader.c" "$TARGET/libjpeg.so.8"

loader="$LOADER_DIR/io-jpeg.so"
assert_file "$loader"
assert_file "$TARGET/libjpeg.so.8"
assert_file "$TARGET/libgoziknested.so.1"
appimage_needed_libs "$loader" | grep -qx 'libjpeg.so.8' \
  || fail "loader fixture does not require libjpeg.so.8"
appimage_needed_libs "$TARGET/libjpeg.so.8" | grep -qx 'libgoziknested.so.1' \
  || fail "libjpeg fixture does not require libgoziknested.so.1"

printf 'not an ELF file\n' > "$WORK/not-elf.so"
if appimage_needed_libs "$WORK/not-elf.so" >"$WORK/not-elf.out" 2>"$WORK/not-elf.log"; then
  fail "readelf failure on a non-ELF file was ignored"
fi

appimage_collect_libs "$DEST" "$TARGET" -- "$loader" \
  || fail "collecting loader dependencies failed"
assert_file "$DEST/libjpeg.so.8"
assert_file "$DEST/libgoziknested.so.1"
assert_absent "$DEST/libc.so.6"
appimage_require_jpeg "$DEST" "$loader" \
  || fail "staged JPEG library was rejected"
appimage_verify_closed "$DEST" "$loader" \
  || fail "closed loader dependency set was rejected"

mkdir -p "$WORK/empty"
if appimage_require_jpeg "$WORK/empty" "$TARGET/libgoziknested.so.1" \
    2>"$WORK/no-jpeg.log"; then
  fail "a loader without a JPEG dependency passed the JPEG gate"
fi
grep -q 'JPEG' "$WORK/no-jpeg.log" \
  || fail "no-JPEG failure did not name the JPEG requirement: $(cat "$WORK/no-jpeg.log")"

cp "$loader" "$DEST/libgdk_pixbuf-2.0.so.0"
appimage_require_jpeg "$DEST" "$TARGET/libgoziknested.so.1" || fail "JPEG support linked into a staged GDK library was missed"

MISSING_ROOT="$WORK/missing-root"
MISSING_DEST="$WORK/missing-appdir/usr/lib"
mkdir -p "$MISSING_ROOT" "$MISSING_DEST"
cp "$TARGET/libgoziknested.so.1" "$MISSING_ROOT/"
cp "$loader" "$WORK/missing-loader.so"
if appimage_collect_libs "$MISSING_DEST" "$MISSING_ROOT" -- "$WORK/missing-loader.so" \
    2>"$WORK/missing.log"; then
  fail "collecting dependencies succeeded with libjpeg.so.8 missing"
fi
grep -q 'libjpeg.so.8' "$WORK/missing.log" \
  || fail "missing-libjpeg failure did not name libjpeg.so.8: $(cat "$WORK/missing.log")"
assert_absent "$MISSING_DEST/libjpeg.so.8"
if appimage_require_jpeg "$MISSING_DEST" "$WORK/missing-loader.so" \
    2>"$WORK/missing-require.log"; then
  fail "JPEG gate passed with libjpeg.so.8 missing"
fi
grep -q 'libjpeg.so.8' "$WORK/missing-require.log" \
  || fail "JPEG gate failure did not name libjpeg.so.8: $(cat "$WORK/missing-require.log")"
if appimage_verify_closed "$MISSING_DEST" "$WORK/missing-loader.so" \
    2>"$WORK/missing-verify.log"; then
  fail "publish gate passed with libjpeg.so.8 missing"
fi
grep -q 'libjpeg.so.8' "$WORK/missing-verify.log" \
  || fail "publish gate failure did not name libjpeg.so.8: $(cat "$WORK/missing-verify.log")"

case "$(uname -m)" in
  aarch64) MISMATCH_GNU_ARCH=x86_64 ;;
  *) MISMATCH_GNU_ARCH=aarch64 ;;
esac
MISMATCH_DEST="$WORK/mismatch-appdir/usr/lib"
mkdir -p "$MISMATCH_DEST"
if (
  GNU_ARCH="$MISMATCH_GNU_ARCH"
  appimage_collect_libs "$MISMATCH_DEST" "$TARGET" -- "$loader"
) 2>"$WORK/mismatch.log"; then
  fail "mismatched ABI libraries were staged for $MISMATCH_GNU_ARCH"
fi
assert_absent "$MISMATCH_DEST/libjpeg.so.8"
grep -Eq 'libjpeg|Machine|machine' "$WORK/mismatch.log" \
  || fail "ABI mismatch failure was unclear: $(cat "$WORK/mismatch.log")"

rm "$DEST/libjpeg.so.8"
if appimage_require_jpeg "$DEST" "$loader" 2>"$WORK/removed.log"; then
  fail "JPEG gate passed after removing libjpeg.so.8"
fi
grep -q 'libjpeg.so.8' "$WORK/removed.log" \
  || fail "removed-libjpeg failure did not name libjpeg.so.8: $(cat "$WORK/removed.log")"
if appimage_verify_closed "$DEST" "$loader" 2>"$WORK/removed-verify.log"; then
  fail "publish gate passed after removing libjpeg.so.8"
fi
grep -q 'libjpeg.so.8' "$WORK/removed-verify.log" \
  || fail "removed-libjpeg publish failure did not name libjpeg.so.8: $(cat "$WORK/removed-verify.log")"

echo "PASS: loader closure stages libjpeg.so.8 and libgoziknested.so.1; missing soname, removed soname, readelf failure, and mismatched ABI all fail"
