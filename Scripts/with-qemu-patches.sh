#!/bin/sh
# Apply pending board fixes only for the duration of the build. Never reset
# the submodule or reverse a change that was already in the checkout.
set -eu
patch_dir=$(cd "$(dirname "$0")/Patches" && pwd)
src=$1
shift
lock=$src/.mirage-build-lock
mkdir "$lock" || { echo "Cannot lock QEMU sources at $lock" >&2; exit 1; }
applied=
restore_sources() {
    for name in $applied; do
        git -C "$src" apply --ignore-whitespace --reverse "$patch_dir/$name"
    done
    rmdir "$lock"
}
trap restore_sources EXIT
trap 'exit 1' HUP INT TERM
for name in qemu-n67-panel.patch qemu-hynitron-wake.patch; do
    if git -C "$src" apply --ignore-whitespace --reverse --check "$patch_dir/$name" 2>/dev/null; then
        continue
    fi
    git -C "$src" apply --ignore-whitespace "$patch_dir/$name"
    applied="$name $applied"
done
"$@"
