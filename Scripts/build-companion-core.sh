#!/bin/bash
set -euo pipefail

if [ -n "${SRCROOT:-}" ]; then
    ROOT_INPUT="$SRCROOT"
else
    ROOT_INPUT="$(cd "$(dirname "$0")/.." && pwd)"
fi
ROOT="$(/usr/bin/python3 - "$ROOT_INPUT" <<'PY'
import os, sys
print(os.path.realpath(sys.argv[1]))
PY
)"
BRIDGE_DIR="$ROOT/AstroBoxBridge"

# The Q64GL validation harness requests a fully isolated DerivedData tree.
# Normal Xcode developer builds keep the standard cargo workflow below.
if [ -n "${Q64GL_DERIVED_DATA_DIR:-}" ]; then
    DERIVED_ROOT_RAW="$Q64GL_DERIVED_DATA_DIR"
    DERIVED_FILES_RAW="${DERIVED_FILE_DIR:-}"
    if [ -z "$DERIVED_ROOT_RAW" ] || [ -z "$DERIVED_FILES_RAW" ]; then
        printf 'error: isolated DerivedData paths are required to build the companion core\n' >&2
        exit 1
    fi

    DERIVED_ROOT="$(/usr/bin/python3 - "$DERIVED_ROOT_RAW" <<'PY'
import pathlib, sys
print(pathlib.Path(sys.argv[1]).resolve(strict=True))
PY
)"
    DERIVED_FILES="$(/usr/bin/python3 - "$DERIVED_FILES_RAW" "$DERIVED_ROOT" <<'PY'
import os, pathlib, sys
path = pathlib.Path(sys.argv[1]).resolve(strict=True)
root = pathlib.Path(sys.argv[2]).resolve(strict=True)
if os.path.commonpath((str(path), str(root))) != str(root) or path == root:
    raise SystemExit('DERIVED_FILE_DIR is not inside this DerivedData directory')
print(path)
PY
)"

    HOME_RAW="${HOME:-}"
    CARGO_HOME_RAW="${CARGO_HOME:-${HOME_RAW:+$HOME_RAW/.cargo}}"
    RUSTUP_HOME_RAW="${RUSTUP_HOME:-${HOME_RAW:+$HOME_RAW/.rustup}}"
    if [ -z "$HOME_RAW" ] || [ -z "$CARGO_HOME_RAW" ] || [ -z "$RUSTUP_HOME_RAW" ]; then
        printf 'error: HOME, CARGO_HOME, and RUSTUP_HOME must be explicitly available\n' >&2
        exit 1
    fi
    HOME_DIR="$(/usr/bin/python3 - "$HOME_RAW" <<'PY'
import pathlib, sys
print(pathlib.Path(sys.argv[1]).resolve(strict=True))
PY
)"
    CARGO_HOME_DIR="$(/usr/bin/python3 - "$CARGO_HOME_RAW" <<'PY'
import pathlib, sys
print(pathlib.Path(sys.argv[1]).resolve(strict=True))
PY
)"
    RUSTUP_HOME_DIR="$(/usr/bin/python3 - "$RUSTUP_HOME_RAW" <<'PY'
import pathlib, sys
print(pathlib.Path(sys.argv[1]).resolve(strict=True))
PY
)"
    if [ ! -d "$HOME_DIR" ] || [ ! -d "$CARGO_HOME_DIR" ] || [ ! -d "$RUSTUP_HOME_DIR" ]; then
        printf 'error: HOME, CARGO_HOME, and RUSTUP_HOME must be existing directories\n' >&2
        exit 1
    fi
    CARGO_RAW="${MIRAGE_CARGO_EXECUTABLE:-$CARGO_HOME_DIR/bin/cargo}"
    case "$CARGO_RAW" in /*) ;; *) printf 'error: Cargo path must be absolute\n' >&2; exit 1 ;; esac
    CARGO="$(/usr/bin/python3 - "$CARGO_RAW" <<'PY'
import pathlib, sys
print(pathlib.Path(sys.argv[1]).resolve(strict=True))
PY
)"
    if [ "$CARGO" != "$CARGO_RAW" ] || [ ! -f "$CARGO" ] || [ ! -x "$CARGO" ]; then
        printf 'error: MIRAGE_CARGO_EXECUTABLE must be a canonical executable path\n' >&2
        exit 1
    fi
    RUSTC_RAW="${CARGO%/*}/rustc"
    RUSTC="$(/usr/bin/python3 - "$RUSTC_RAW" <<'PY'
import pathlib, sys
print(pathlib.Path(sys.argv[1]).resolve(strict=True))
PY
)"
    if [ "$RUSTC" != "$RUSTC_RAW" ] || [ ! -f "$RUSTC" ] || [ ! -x "$RUSTC" ]; then
        printf 'error: Cargo sibling rustc must be a canonical executable path\n' >&2
        exit 1
    fi

    TARGET_DIR="$DERIVED_FILES/companion-core-target"
    if [ -e "$TARGET_DIR" ] || [ -L "$TARGET_DIR" ]; then
        printf 'error: refusing to reuse companion-core target directory: %s\n' "$TARGET_DIR" >&2
        exit 1
    fi
    "/usr/bin/env" -i \
        "HOME=$HOME_DIR" \
        "CARGO_HOME=$CARGO_HOME_DIR" \
        "RUSTUP_HOME=$RUSTUP_HOME_DIR" \
        "CARGO_TARGET_DIR=$TARGET_DIR" \
        "RUSTC=$RUSTC" \
        "TMPDIR=$DERIVED_FILES" \
        "PATH=${CARGO%/*}:/usr/bin:/bin:/usr/sbin:/sbin:$CARGO_HOME_DIR/bin" \
        "$CARGO" build --release --locked --offline --manifest-path "$BRIDGE_DIR/Cargo.toml"
else
    if [ -f "${CARGO_HOME:-$HOME/.cargo}/env" ]; then
        . "${CARGO_HOME:-$HOME/.cargo}/env"
    fi
    if [ -n "${MIRAGE_CARGO_EXECUTABLE:-}" ]; then
        CARGO="$MIRAGE_CARGO_EXECUTABLE"
    elif command -v cargo >/dev/null 2>&1; then
        CARGO="$(command -v cargo)"
    else
        printf 'error: cargo not found; install Rust (https://rustup.rs) to build the companion core\n' >&2
        exit 1
    fi
    case "$CARGO" in /*) ;; *) printf 'error: cargo must resolve to an absolute path\n' >&2; exit 1 ;; esac
    if [ ! -x "$CARGO" ]; then
        printf 'error: cargo is not executable: %s\n' "$CARGO" >&2
        exit 1
    fi
    TARGET_DIR="${DERIVED_FILE_DIR:-$BRIDGE_DIR/target}/companion-core-target"
    CARGO_TARGET_DIR="$TARGET_DIR" "$CARGO" build --release --manifest-path "$BRIDGE_DIR/Cargo.toml"
fi

ARCHIVE="$TARGET_DIR/release/libmirage_astrobox.a"
if [ ! -f "$ARCHIVE" ] || [ -L "$ARCHIVE" ]; then
    printf 'error: companion core archive was not created at %s\n' "$ARCHIVE" >&2
    exit 1
fi
