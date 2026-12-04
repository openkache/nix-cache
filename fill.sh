#!/usr/bin/env bash
# Fills the OpenKache Nix binary cache, which is the `cache` release of this
# repository.
#
#   fill.sh build    builds every attribute in targets.txt for this machine's
#                    system at each nixpkgs revision, then writes the store paths
#                    that neither cache.nixos.org nor this cache has to
#                    $RUNNER_TEMP/missing.txt
#   fill.sh upload   signs those paths with $NIX_SIGNING_KEY and uploads them as
#                    release assets
#
# Revisions: $REVISION when set (one nixpkgs commit), otherwise the newest
# FlakeHub weekly nixos-unstable snapshots, the candidates OpenKache's
# dependency updater considers.
set -euo pipefail

readonly upstream=https://cache.nixos.org
readonly release=cache
readonly cache_url="https://github.com/${GITHUB_REPOSITORY:?}/releases/download/${release}"
readonly weekly_releases="https://api.flakehub.com/f/DeterminateSystems/nixpkgs-weekly/releases?offset=0&limit=2"
# A release holds at most 1000 assets; stop before that so pruning is a
# deliberate step.
readonly max_assets=950
readonly missing="${RUNNER_TEMP:?}/missing.txt"
here=$(cd "$(dirname "$0")" && pwd)
readonly here

revisions() {
  if [ -n "${REVISION:-}" ]; then
    if ! [[ "$REVISION" =~ ^[0-9a-f]{40}$ ]]; then
      echo "REVISION must be a full nixpkgs commit hash, got: $REVISION" >&2
      exit 1
    fi
    echo "$REVISION"
  else
    curl -sSf --retry 3 "$weekly_releases" | jq -r '.[].revision'
  fi
}

# True when the store path's narinfo is served at the given cache URL.
cached_at() {
  local hash
  hash=$(basename "$2" | cut -d- -f1)
  curl -sSfIL --retry 3 -o /dev/null "$1/$hash.narinfo" 2>/dev/null
}

build() {
  local system
  system=$(nix eval --raw --impure --expr builtins.currentSystem)
  : > "$missing"
  local outputs=()
  local revision attribute
  for revision in $(revisions); do
    while read -r attribute; do
      [ -z "$attribute" ] && continue
      echo "building $attribute at $revision for $system"
      mapfile -t -O "${#outputs[@]}" outputs < <(nix build --no-link --print-out-paths \
        "github:NixOS/nixpkgs/$revision#legacyPackages.$system.$attribute")
    done < <(grep -v '^#' "$here/targets.txt")
  done
  local path
  for path in $(nix path-info --recursive "${outputs[@]}" | sort -u); do
    if ! cached_at "$upstream" "$path" && ! cached_at "$cache_url" "$path"; then
      echo "$path" >> "$missing"
    fi
  done
  echo "$(wc -l < "$missing") store paths to upload"
  cat "$missing"
}

upload() {
  if [ ! -s "$missing" ]; then
    echo "nothing to upload"
    return
  fi
  local out key
  out=$(mktemp -d)
  key="$RUNNER_TEMP/signing-key"
  (umask 077 && printf '%s' "${NIX_SIGNING_KEY:?}" > "$key")
  # The binary cache store signs each path as it writes its narinfo.
  xargs nix copy --no-recursive --to "file://$out?compression=zstd&secret-key=$key" < "$missing"
  rm -f "$key"
  # Release assets are flat, so the NARs move beside their narinfo files. The
  # signature covers the path, NAR hash, size, and references, not the URL.
  sed -i 's|^URL: nar/|URL: |' "$out"/*.narinfo
  mv "$out"/nar/* "$out"/
  rmdir "$out/nar"
  rm -f "$out/nix-cache-info"
  local count new
  count=$(gh release view "$release" --json assets --jq '.assets | length')
  new=$(find "$out" -type f | wc -l)
  if [ $((count + new)) -gt "$max_assets" ]; then
    echo "The $release release would hold $((count + new)) assets (limit $max_assets); prune old paths first." >&2
    exit 1
  fi
  # NAR files first, so a narinfo is never served before its NAR.
  gh release upload "$release" --clobber "$out"/*.nar.*
  gh release upload "$release" --clobber "$out"/*.narinfo
}

case "${1:-}" in
  build) build ;;
  upload) upload ;;
  *) echo "usage: fill.sh build|upload" >&2; exit 2 ;;
esac
