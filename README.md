# grok-debian-builds

Unofficial binary builds of [Grok](https://github.com/GrokImageCompression/grok)
(JPEG 2000 / HTJ2K codec) for current Debian/Ubuntu releases, because the
official Debian packages lag behind.

Each build produces a **relocatable tarball** containing the `grk_*` command-line
tools (`grk_compress`, `grk_decompress`, …) and the bundled shared libraries —
no `.deb`, no system install required. Architecture: **amd64**.

## Targets

| Label             | Base image        | Compiler   |
|-------------------|-------------------|------------|
| `debian-bookworm` | `debian:bookworm` | clang-16 ¹ |
| `debian-trixie`   | `debian:trixie`   | g++        |
| `ubuntu-24.04`    | `ubuntu:24.04`    | g++        |
| `ubuntu-26.04`    | `ubuntu:26.04`    | g++        |

The target list lives in [`distros.json`](distros.json) — the **single source of
truth** used by both the local script and the CI workflow.

¹ Grok requires **C++23**. Bookworm's default `g++` is 12 (only partial C++23),
so bookworm builds with **clang-16** (Grok's documented minimum, available in
bookworm's own archive — verified building v20.3.5). See
[Bookworm notes](#bookworm-notes) if a future version stops building.

## How it works

All build logic lives in one parameterized [`Dockerfile`](Dockerfile). Both the
local `build.sh` and the GitHub Actions workflow invoke that same Dockerfile via
`docker buildx build`, so **a local test build and a CI build run identical
steps**.

The tarballs are **self-contained**: Grok's libtiff/libpng/lcms2 are built into
the libraries, and `libjpeg`/`libz` are bundled alongside `libgrokj2k*` in `lib/`.
Binaries find everything via RPATH (`$ORIGIN/../lib`), so the only runtime
requirements are the base system libraries every Debian/Ubuntu install already has
(glibc, libstdc++). No `LD_LIBRARY_PATH`, no `apt install`.

> JPEG note: Grok's bundled `libjpeg-turbo` can't be built in-tree in v20.x (it
> rejects `add_subdirectory`), so the build uses `-DGRK_BUILD_JPEG=OFF` and links
> the system `libjpeg-turbo`, which is then bundled into the tarball.

## Local builds (for testing)

Requirements: Docker (with buildx), `jq`, `curl`.

```bash
./build.sh                          # latest Grok release, all distros
./build.sh v20.3.5                  # specific tag, all distros
./build.sh v20.3.5 debian-bookworm  # specific tag, single distro
```

Tarballs land in `./dist/`, e.g. `dist/grok-v20.3.5-ubuntu-24.04-amd64.tar.gz`.

### Use a tarball

```bash
tar xzf grok-v20.3.5-ubuntu-24.04-amd64.tar.gz
./bin/grk_compress -h
# Convert a TIFF to JPEG 2000:
./bin/grk_compress -i input.tif -o output.jp2
```

No `LD_LIBRARY_PATH` needed — run the binary in place from the extracted folder.

## Install (`install.sh`)

`install.sh` detects the current distro, fetches the matching release tarball, unpacks
it, and puts the `grk_*` tools on `PATH` via symlinks.

```bash
./install.sh                 # per-user: ~/.local/bin  (unpacks into ./dist)
./install.sh --global        # system-wide: /usr/local/bin (unpacks into /opt/grok, uses sudo)
./install.sh --from-dist     # install an already-built ./dist tarball (offline; no download)
./install.sh --version v20.3.5
./install.sh --uninstall     # remove the symlinks and the unpacked tree
```

- Downloads from `GhentCDH/Grok-Debian-Builds` by default; override with the
  `GROK_RELEASE_REPO` env var. Only `curl` + `tar` are required (and `curl` only when
  actually downloading).
- Distro detection covers the four supported targets; use `--label <distro>` to override
  (e.g. on a derivative distribution).
- **The shared libraries are not installed separately.** The binaries carry RPATH
  `$ORIGIN/../lib`, and on real execution Linux resolves `$ORIGIN` from the binary's true
  path (symlinks followed), so the symlinked tool finds the bundled `lib/` in its unpacked
  tree. Only the binaries are symlinked. (Note: `ldd <symlink>` is misleading here — it
  computes `$ORIGIN` from the symlink's own directory; `ldd $(readlink -f <symlink>)` or
  simply running the tool shows the true resolution.)

## Automated builds (GitHub Actions)

The workflow [`.github/workflows/build.yml`](.github/workflows/build.yml):

- **`workflow_dispatch`** — run manually; optionally pass a `grok_ref` (blank =
  latest release).
- **`schedule`** (daily) — a **watcher**: it looks up Grok's latest release tag
  and, if this repo has **not** already published a `grok-<tag>` release, builds
  all distros and publishes them.

Each version becomes a GitHub Release (`grok-<tag>`) in this repo with the four
distro tarballs attached. The `test` job (below) gates the release: a version is
only published if every distro validates.

> Publishing requires the default `GITHUB_TOKEN` (already granted
> `contents: write` in the workflow). No extra secrets needed.

## Acceptance test (real images + jpylyzer)

A synthetic round-trip only proves the binaries *run*. The acceptance test feeds
each built tarball **real images** through the IIIF conversion profiles and
validates every output with [**jpylyzer**](https://jpylyzer.openpreservation.org/)
(the Open Preservation Foundation's JP2/JPH conformance validator), then round-trips
it back through `grk_decompress`.

```bash
./test/fetch-samples.sh        # download + SHA256-verify the testset (once)
./test.sh                      # validate all built tarballs (per distro, in-container)
./test.sh debian-bookworm      # validate just one distro
```

- **Inputs** come from [samplefile.com](https://samplefile.com)'s per-format
  `manifest.json` (TIFF/PNG/JPEG/BMP — the formats grok can decode; **not** WebP).
  Only samples ≥ 512 px are used, since the profiles encode 7 resolution levels.
- **Profiles** mirror `image_conversion/grok_j2k_lossy.sh`,
  `grok_j2k_lossless.sh`, `grok_htj2k_lossless.sh` (lossy JP2, lossless JP2,
  HTJ2K JPH). Keep them in sync with [`test/validate.sh`](test/validate.sh).
- **Results** per (image, profile):
  - `PASS` — compressed, jpylyzer-valid, decoded back.
  - `SKIP` — grok can't decode the input format (e.g. a YCbCr+PACKBITS TIFF).
    Not a build defect, so it doesn't fail the run.
  - `FAIL` — bad compress, invalid output, or failed roundtrip.

### Known HTJ2K quirk

grok v20.x writes `.jph` files whose `ftyp` **compatibility list omits the `jph `
brand** (it lists only `jp2 `), so jpylyzer flags `compatibilityListIsValid=False`.
The file is otherwise conformant and decodes fine. The test therefore treats a
`.jph` as valid when that is the **only** jpylyzer failure (any other failure is a
real `FAIL`). This is an upstream grok issue worth reporting — a one-line fix in its
JPH `ftyp` writer.

## Bookworm notes

If the bookworm build fails because `clang-16` isn't available or libstdc++-12's
C++23 library support is insufficient, the fallbacks (in order of preference) are:

1. Install a newer GCC from `bookworm-backports` (e.g. `g++-13`) and set
   `cc`/`cxx`/`extra_pkgs` for `debian-bookworm` accordingly in `distros.json`.
2. Pin clang from [apt.llvm.org](https://apt.llvm.org/) inside the Dockerfile.
3. Use clang's own C++ library: add `libc++-16-dev libc++abi-16-dev` and compile
   with `-stdlib=libc++` (note: this changes the runtime dep to libc++).
