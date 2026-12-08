#!/usr/bin/env bash
# Fills the OpenKache Nix binary cache, which is the `cache` release of this
# repository, and prunes the paths its newest snapshots no longer need.
#
#   fill.sh build    builds every attribute in targets.txt for this machine's
#                    system at each nixpkgs revision, then writes the store paths
#                    that neither cache.nixos.org nor this cache has to
#                    $RUNNER_TEMP/missing.txt
#   fill.sh sign     signs those paths with $NIX_SIGNING_KEY and writes each
#                    NAR and narinfo to $RUNNER_TEMP/upload
#   fill.sh upload   uploads those files as release assets
#   fill.sh stale    prints the release assets that no path of the newest
#                    keep_count weekly snapshots needs, narinfos first (read-only)
#   fill.sh prune    deletes the assets that `stale` prints
#
# Revisions: $REVISION when set (one nixpkgs commit), otherwise the newest
# FlakeHub weekly nixos-unstable snapshots, the candidates OpenKache's
# dependency updater considers.
set -euo pipefail

readonly upstream=https://cache.nixos.org
readonly release=cache
readonly cache_url="https://github.com/${GITHUB_REPOSITORY:?}/releases/download/${release}"
readonly weekly_releases=https://api.flakehub.com/f/DeterminateSystems/nixpkgs-weekly/releases
# The newest snapshots this run fills; the API returns newest first and
# ignores a limit parameter.
readonly weekly_count=2
# The newest snapshots prune keeps, about 8 weeks. It must be at least
# weekly_count and exceed Nix's narinfo-cache-positive-ttl (30 days), so a
# client that cached a narinfo still finds its NAR.
readonly keep_count=8
# A release holds at most 1000 assets; upload stops before that limit.
readonly max_assets=950
readonly missing="${RUNNER_TEMP:?}/missing.txt"
readonly upload="$RUNNER_TEMP/upload"
readonly stale_dir="$RUNNER_TEMP/stale"
here=$(cd "$(dirname "$0")" && pwd)
readonly here

fail() {
  echo "$*" >&2
  exit 1
}

# The newest $1 weekly snapshot revisions, newest first.
weekly_revisions() {
  curl -sSf --retry 3 "$weekly_releases" | jq -r --argjson n "$1" '.[:$n][].revision'
}

revisions() {
  if [ -n "${REVISION:-}" ]; then
    if ! [[ "$REVISION" =~ ^[0-9a-f]{40}$ ]]; then
      echo "REVISION must be a full nixpkgs commit hash, got: $REVISION" >&2
      exit 1
    fi
    echo "$REVISION"
  else
    weekly_revisions "$weekly_count"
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

sign() {
  mkdir -p "$upload"
  if [ ! -s "$missing" ]; then
    echo "nothing to sign"
    return
  fi
  local out key
  out=$(mktemp -d)
  key="$RUNNER_TEMP/signing-key"
  (umask 077 && printf '%s' "${NIX_SIGNING_KEY:?}" > "$key")
  # A binary cache store accepts a path only when it already serves the
  # path's references. Seeding the scratch cache with the narinfos of
  # references that cache.nixos.org serves satisfies that check without
  # copying their NARs; the copy then signs each missing path.
  local path hash nar
  while read -r path; do
    hash=$(basename "$path" | cut -d- -f1)
    curl -sSfL --retry 3 -o "$out/$hash.narinfo" "$upstream/$hash.narinfo"
  done < <(xargs nix-store --query --references < "$missing" | sort -u | grep -vxF -f "$missing" || true)
  xargs nix copy --no-recursive --to "file://$out?compression=zstd&secret-key=$key" < "$missing"
  rm -f "$key"
  # Release assets are flat, so each NAR sits beside its narinfo. The
  # signature covers the path, NAR hash, size, and references, not the URL.
  while read -r path; do
    hash=$(basename "$path" | cut -d- -f1)
    nar=$(sed -n 's|^URL: nar/||p' "$out/$hash.narinfo")
    mv "$out/nar/$nar" "$upload/$nar"
    sed 's|^URL: nar/|URL: |' "$out/$hash.narinfo" > "$upload/$hash.narinfo"
  done < "$missing"
  rm -rf "$out"
}

upload() {
  local count new
  new=$(find "$upload" -type f | wc -l)
  if [ "$new" -eq 0 ]; then
    echo "nothing to upload"
    return
  fi
  count=$(gh release view "$release" --json assets --jq '.assets | length')
  if [ $((count + new)) -gt "$max_assets" ]; then
    echo "The $release release would hold $((count + new)) assets (limit $max_assets). The daily prune keeps only paths of the $keep_count newest snapshots, so the targets or the window have outgrown the limit." >&2
    exit 1
  fi
  # NAR files first, so a narinfo is never served before its NAR.
  gh release upload "$release" --clobber "$upload"/*.nar.*
  gh release upload "$release" --clobber "$upload"/*.narinfo
}

# Prints the release assets that no kept path needs: stale narinfos, then
# stale NARs. Output happens only after every check passes, so a caller never
# deletes from a failed computation.
#
# Roots: the attributes at the newest keep_count weekly revisions, for both
# systems, evaluated (not built) to their store path hashes. Evaluation does not
# need the target system, so one runner can name the other system's paths.
#
# Keep set: the roots plus every path they reference through narinfos the
# release holds. That walk is complete. cache.nixos.org serves each path with
# its whole closure, so a path that references a release path is absent
# upstream, and this release holds its narinfo. A root absent from the release
# is served upstream with its closure, so it needs nothing here.
#
# Bash clears set -e inside command substitutions, so each step checks its own
# status and calls fail.
stale() {
  local revs revision system attribute path hash ref
  local dir="$stale_dir"
  rm -rf "$dir"
  mkdir -p "$dir/narinfo"

  revs=$(weekly_revisions "$keep_count") || fail "could not list the weekly nixpkgs snapshots"
  if [ "$(wc -w <<< "$revs")" -lt "$keep_count" ]; then
    fail "the weekly listing has fewer than $keep_count revisions; refusing to prune"
  fi
  : > "$dir/roots.txt"
  for revision in $revs; do
    for system in x86_64-linux aarch64-linux; do
      while read -r attribute; do
        [ -z "$attribute" ] && continue
        path=$(nix eval --raw "github:NixOS/nixpkgs/$revision#legacyPackages.$system.$attribute.outPath") ||
          fail "could not evaluate $attribute for $system at $revision"
        hash=$(basename "$path" | cut -d- -f1)
        [[ "$hash" =~ ^[0-9a-z]{32}$ ]] || fail "unexpected store path for $attribute: $path"
        echo "$hash" >> "$dir/roots.txt"
      done < <(grep -v '^#' "$here/targets.txt")
    done
  done

  gh release view "$release" --json assets --jq '.assets[].name' > "$dir/assets.txt" ||
    fail "could not list the assets of the $release release"
  sed -n 's/\.narinfo$//p' "$dir/assets.txt" > "$dir/release-hashes.txt"
  sed -n '/\.nar\./p' "$dir/assets.txt" > "$dir/release-nars.txt"
  if [ -s "$dir/release-hashes.txt" ]; then
    gh release download "$release" --pattern '*.narinfo' --dir "$dir/narinfo" ||
      fail "could not download the narinfos of the $release release"
    while read -r hash; do
      [ -f "$dir/narinfo/$hash.narinfo" ] || fail "missing download of $hash.narinfo"
    done < "$dir/release-hashes.txt"
  fi

  local -A kept=()
  local todo=()
  mapfile -t todo < "$dir/roots.txt"
  while [ "${#todo[@]}" -gt 0 ]; do
    hash=${todo[-1]}
    unset 'todo[-1]'
    [ -n "${kept[$hash]:-}" ] && continue
    kept[$hash]=1
    [ -f "$dir/narinfo/$hash.narinfo" ] || continue
    while read -r ref; do
      todo+=("$ref")
    done < <(sed -n 's/^References: *//p' "$dir/narinfo/$hash.narinfo" | tr ' ' '\n' |
      sed -n 's/^\([0-9a-z]\{32\}\)-.*/\1/p')
  done

  printf '%s\n' "${!kept[@]}" | sort > "$dir/keep.txt"
  for hash in "${!kept[@]}"; do
    if [ -f "$dir/narinfo/$hash.narinfo" ]; then
      sed -n 's/^URL: //p' "$dir/narinfo/$hash.narinfo"
    fi
  done | sort > "$dir/keep-nars.txt"

  sort "$dir/release-hashes.txt" | comm -23 - "$dir/keep.txt" | sed 's/$/.narinfo/' > "$dir/stale-narinfos.txt"
  sort "$dir/release-nars.txt" | comm -23 - "$dir/keep-nars.txt" > "$dir/stale-nars.txt"
  echo "keep set: ${#kept[@]} paths from $(wc -l < "$dir/roots.txt") roots" >&2
  cat "$dir/stale-narinfos.txt" "$dir/stale-nars.txt"
}

# Deletes the assets that `stale` prints, narinfos first, so the release never
# serves a narinfo whose NAR is gone. A client may have cached a narinfo for 30
# days; keep_count covers that.
prune() {
  local names name
  names=$(stale) || exit 1
  if [ -z "$names" ]; then
    echo "nothing to prune"
    return
  fi
  while read -r name; do
    echo "deleting $name"
    gh release delete-asset "$release" "$name" --yes
  done <<< "$names"
}

case "${1:-}" in
  build) build ;;
  sign) sign ;;
  upload) upload ;;
  stale) stale ;;
  prune) prune ;;
  *) echo "usage: fill.sh build|sign|upload|stale|prune" >&2; exit 2 ;;
esac
