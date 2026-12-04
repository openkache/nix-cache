# OpenKache Nix cache

A Nix binary cache for the few store paths OpenKache's development toolchain
needs that cache.nixos.org does not build: today, the musl Clang wrapper for
the build machine's own architecture (`pkgsCross.musl64.clangStdenv.cc` on
x86_64-linux and `pkgsCross.aarch64-multiplatform-musl.clangStdenv.cc` on
aarch64-linux) and the compiler-rt it links.

## Use

```
extra-substituters = https://github.com/openkache/nix-cache/releases/download/cache
extra-trusted-public-keys = openkache-nix-cache-1:Z7gLdc3s79kHBUvKtLpmlm5xBcJ2jAYJJtNlnKssMxE=
```

The cache holds only paths cache.nixos.org lacks, so list it in addition to
cache.nixos.org, never instead of it.

## How it is filled

`.github/workflows/fill.yml` runs daily and on demand on x86_64 and aarch64
GitHub-hosted runners. `fill.sh build` builds every attribute in
`targets.txt` at the newest weekly nixos-unstable snapshots (or the commit
given to a manual run) and lists the closure paths that neither
cache.nixos.org nor this cache serves. `fill.sh upload` signs those paths and
uploads each NAR and narinfo as an asset of the `cache` release, whose
download URL is the cache. A run whose paths are all cached uploads nothing.

Every path is built from an unmodified nixpkgs commit, so anyone can rebuild
it and compare.

## Verify

Nix checks each narinfo's signature against the key above. Each uploaded NAR
and narinfo also has a GitHub build provenance attestation, signed through
Sigstore, that names the workflow run and commit that produced it:

```
gh attestation verify <downloaded file> -R openkache/nix-cache
```

## Limits

A release holds at most 1000 assets; the upload stops at 950, and old paths
are then pruned by hand. Add a target to `targets.txt` when a toolchain
change needs another path that cache.nixos.org does not build.
