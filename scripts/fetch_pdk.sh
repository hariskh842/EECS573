#!/usr/bin/env bash
# -----------------------------------------------------------------------------
# fetch_pdk.sh <dest_dir> <repo_url> <rev> <platform>
#
# Sparse, shallow fetch of one platform directory from OpenROAD-flow-scripts
# (e.g. flow/platforms/sky130hd) at a pinned revision, so every teammate gets
# byte-identical liberty files. Only that directory (~tens of MB) is downloaded.
# -----------------------------------------------------------------------------
set -euo pipefail

dest="$1"
repo="$2"
rev="$3"
platform="$4"

if [ -d "$dest/.git" ] && [ "$(git -C "$dest" rev-parse HEAD 2>/dev/null)" = "$rev" ]; then
  echo "fetch_pdk: $dest already at $rev"
  exit 0
fi

rm -rf "$dest"
mkdir -p "$dest"
git -C "$dest" init -q
git -C "$dest" remote add origin "$repo"
git -C "$dest" sparse-checkout init --cone
git -C "$dest" sparse-checkout set "flow/platforms/$platform"
git -C "$dest" fetch -q --depth 1 --filter=blob:none origin "$rev"
git -C "$dest" checkout -q FETCH_HEAD
echo "fetch_pdk: $platform @ $rev -> $dest"
