# syntax=docker/dockerfile:1
#
# Single, parameterized build for Grok JPEG 2000 binaries.
# Both build.sh (local) and the GitHub Actions workflow invoke this exact file,
# so local test builds and CI builds run identical steps.
#
# Produces a relocatable tarball containing only the grk_* CLI tools and the
# bundled shared libraries (Grok's thirdparty is statically pulled in at build
# time via submodules). amd64 only.

ARG BASE_IMAGE=debian:trixie
FROM ${BASE_IMAGE} AS build

# Re-declare ARGs needed in this stage (ARGs before FROM are out of scope after it).
ARG GROK_REF=v20.3.5
ARG CC=gcc
ARG CXX=g++
ARG EXTRA_PKGS=g++
ARG DIST_LABEL=unknown

ENV DEBIAN_FRONTEND=noninteractive

# Toolchain + minimal build deps. Grok bundles libtiff/libpng/lcms2, so the only
# external -dev deps are zlib and libjpeg. (Grok's bundled libjpeg-turbo cannot be
# built in-tree in v20.x — it rejects add_subdirectory — so we build with
# GRK_BUILD_JPEG=OFF and link the system libjpeg-turbo instead.)
# Grok v21+ also has an optional Rust "mercury" decode fast path that needs
# cargo/rustc >= 1.87 (edition 2024), newer than any target distro ships, so we
# build with GRK_BUILD_MERCURY=OFF; Grok falls back to its C++ decoder.
RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates \
        git \
        cmake \
        ninja-build \
        make \
        pkg-config \
        zlib1g-dev \
        libjpeg-dev \
        file \
        xz-utils \
        ${EXTRA_PKGS} \
    && rm -rf /var/lib/apt/lists/*

WORKDIR /work

RUN git clone --recursive --branch "${GROK_REF}" --depth 1 \
        https://github.com/GrokImageCompression/grok.git src

# Configure. RPATH '$ORIGIN/../lib' makes the result relocatable: binaries in
# bin/ find the bundled .so files in the sibling lib/ with no LD_LIBRARY_PATH.
RUN cmake -S src -B build -G Ninja \
        -DCMAKE_C_COMPILER="${CC}" \
        -DCMAKE_CXX_COMPILER="${CXX}" \
        -DCMAKE_BUILD_TYPE=Release \
        -DBUILD_SHARED_LIBS=ON \
        -DGRK_BUILD_CODEC=ON \
        -DGRK_BUILD_JPEG=OFF \
        -DGRK_ENABLE_LIBCURL=OFF \
        -DGRK_BUILD_MERCURY=OFF \
        -DBUILD_TESTING=OFF \
        -DCMAKE_INSTALL_PREFIX=/usr \
        -DCMAKE_INSTALL_RPATH='$ORIGIN/../lib' \
        -DCMAKE_BUILD_WITH_INSTALL_RPATH=ON

RUN cmake --build build --parallel "$(nproc)"

RUN DESTDIR=/work/staging cmake --install build

# Assemble a minimal, relocatable tree: grk_* CLI binaries + every shared lib they
# need (Grok's own libs, any bundled thirdparty built shared, and non-core system
# libs such as libjpeg/libz), so the tarball runs without installing anything.
RUN set -eux; \
    mkdir -p /work/pkg/bin /work/pkg/lib; \
    for b in /work/staging/usr/bin/grk_*; do \
        [ -e "$b" ] || continue; \
        cp -a "$b" /work/pkg/bin/; \
    done; \
    # everything Grok installed into its lib dir (its libs + any shared thirdparty)
    find /work/staging/usr -maxdepth 3 \( -name '*.so' -o -name '*.so.*' \) \
        -exec cp -a {} /work/pkg/lib/ \; ; \
    # bundle remaining non-core deps (system libjpeg/libz, ...) resolved via ldd
    export LD_LIBRARY_PATH=/work/pkg/lib; \
    core='/ld-linux|/ld-musl|/libc\.so|/libm\.so|/libdl\.so|/librt\.so|/libpthread\.so|/libresolv\.so|/libstdc\+\+\.so|/libgcc_s\.so|/libgomp\.so|/libomp\.so'; \
    for b in /work/pkg/bin/grk_*; do ldd "$b" 2>/dev/null; done \
        | awk '/=> \//{print $3}' | sort -u \
        | grep -Ev "$core" \
        | grep -Ev '/work/pkg/lib/' \
        | while read -r lib; do [ -e "$lib" ] && cp -aL "$lib" /work/pkg/lib/ || true; done; \
    find /work/pkg/bin -type f -exec strip --strip-unneeded {} + || true; \
    find /work/pkg/lib -type f -name '*.so*' ! -type l -exec strip --strip-unneeded {} + || true; \
    test -e /work/pkg/bin/grk_compress; \
    test -n "$(find /work/pkg/lib -name 'libgrokj2k*.so*' -print -quit)"; \
    echo '--- packaged tree ---'; ls -lR /work/pkg; \
    echo '--- ldd grk_compress ---'; ldd /work/pkg/bin/grk_compress || true

RUN { \
      echo "Grok JPEG 2000 - ${GROK_REF} - ${DIST_LABEL} (amd64)"; \
      echo; \
      echo "Contents:"; \
      echo "  bin/  grk_* command-line tools (grk_compress, grk_decompress, ...)"; \
      echo "  lib/  libgrokj2k* shared libraries (bundled)"; \
      echo; \
      echo "Run directly - binaries locate the bundled libs via RPATH (\$ORIGIN/../lib):"; \
      echo "  ./bin/grk_compress -h"; \
      echo; \
      echo "Built against this distro's glibc/libstdc++; run on a matching base or newer."; \
    } > /work/pkg/README.txt

RUN mkdir -p /out && \
    tar -C /work/pkg -czf "/out/grok-${GROK_REF}-${DIST_LABEL}-amd64.tar.gz" .

# Export stage: buildx --output type=local,dest=dist drops only the tarball.
FROM scratch AS export
COPY --from=build /out/ /
