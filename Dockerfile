# CapsuleBin container image.
#
#   docker build -t capsulebin .
#   docker run --rm capsulebin token            # a creation token and its hash
#   docker run -d -p 8080:8080 -v capsulebin-data:/data \
#     -e CAPSULEBIN__SERVER__PUBLIC_URL=https://paste.example \
#     -e CAPSULEBIN__CREATION__TOKEN_HASHES='["sha256:..."]' \
#     capsulebin
#
# Configuration comes from CAPSULEBIN__ environment variables (or a file mounted
# and passed with --config). The database lives on the /data volume. The runtime
# image is distroless: no shell, no package manager, a non-root user.
#
# Base images are pinned by digest; the tags next to them say what the digest
# was taken from.

# --- web client --------------------------------------------------------------
# Built first: the server embeds src/server/web/dist at compile time.
FROM docker.io/library/node:24-trixie-slim@sha256:dba4ec110a0d6a2f5c030319586a231e634325e344b80577e25f9cbf303aa6f7 AS web

WORKDIR /build
# The manifests alone first, so the dependency layer is reused while only
# source changes. npm ci needs every workspace's manifest.
COPY package.json package-lock.json ./
COPY src/core/package.json src/core/
COPY src/cli/package.json src/cli/
COPY src/server/web/package.json src/server/web/
RUN npm ci --no-audit --no-fund

COPY src/core src/core
COPY src/server/web src/server/web
# The build writes the bundled packages' licence notices into dist
# (third-party-licenses.txt), checked against deny.toml's licence list.
COPY deny.toml ./
COPY scripts/third-party-licenses.mjs scripts/
RUN npm run build -w @capsulebin/web

# --- server ------------------------------------------------------------------
FROM docker.io/library/rust:1.99.1-trixie@sha256:8a4e90c7946b74626488b1446f712c0fe0ed1a596cbd3d871684bc9c5433ae07 AS server

WORKDIR /build
COPY rust-toolchain.toml Cargo.toml Cargo.lock ./
COPY migrations migrations
COPY src/server src/server
COPY --from=web /build/src/server/web/dist src/server/web/dist
RUN cargo build --release --locked -p capsulebin-server \
    && install -D -m 0755 target/release/capsulebin /out/capsulebin \
    && install -d -m 0700 /out/data
# The release binaries promise glibc 2.36 (Debian 12, Ubuntu 24.04, RHEL 10).
# This stage's Debian has a newer glibc, so a dependency that starts using a
# newer glibc symbol would raise that silently: the build fails instead.
ARG GLIBC_CEILING=2.36
RUN needed="$(objdump -T /out/capsulebin | grep -o 'GLIBC_[0-9][0-9.]*' | sed 's/^GLIBC_//' | sort -uV | tail -n 1)" \
    && test -n "${needed}" \
    && echo "capsulebin needs glibc ${needed} (ceiling ${GLIBC_CEILING})" \
    && if [ "$(printf '%s\n' "${needed}" "${GLIBC_CEILING}" | sort -V | tail -n 1)" != "${GLIBC_CEILING}" ]; then \
        echo "capsulebin needs glibc ${needed}, above the ${GLIBC_CEILING} the release binaries promise" >&2; \
        exit 1; \
    fi
# The one library the binary needs beyond glibc: libgcc_s (stack unwinding).
# The runtime base has glibc but no libgcc_s, so it is taken from this stage -
# the same Debian release - together with its copyright file and its dpkg
# record, so that the SBOM and the image scan still see the package.
RUN multiarch="$(dpkg-architecture -qDEB_HOST_MULTIARCH)" \
    && install -D -m 0644 "/usr/lib/${multiarch}/libgcc_s.so.1" "/out/rootfs/usr/lib/${multiarch}/libgcc_s.so.1" \
    && install -D -m 0644 /usr/share/doc/libgcc-s1/copyright /out/rootfs/usr/share/doc/libgcc-s1/copyright \
    && install -d /out/rootfs/var/lib/dpkg/status.d \
    && dpkg-query --status libgcc-s1 > /out/rootfs/var/lib/dpkg/status.d/libgcc-s1
# The licence notices of everything the binary contains: the crates linked into
# it (from cargo metadata and the crate sources this build downloaded) and the
# embedded web client's packages. Node.js comes from the web stage (same Debian
# release) only to run the generator; it is not part of any output.
COPY --from=web /usr/local/bin/node /usr/local/bin/node
COPY deny.toml LICENSE ./
COPY scripts/third-party-licenses.mjs scripts/
RUN node scripts/third-party-licenses.mjs server --web src/server/web/dist/third-party-licenses.txt \
        > /out/THIRD_PARTY_LICENSES \
    && install -D -m 0644 /out/THIRD_PARTY_LICENSES /out/rootfs/usr/share/doc/capsulebin/THIRD_PARTY_LICENSES \
    && install -D -m 0644 LICENSE /out/rootfs/usr/share/doc/capsulebin/LICENSE

# --- binary only -------------------------------------------------------------
# The release binary and its licence notices, for the release tarballs:
#   docker buildx build --target binary --output type=local,dest=out .
# It is the same build the image ships. It needs at most glibc 2.36 (checked in
# the server stage), so it runs on Debian 12, Ubuntu 24.04, RHEL 10 and newer.
FROM scratch AS binary
COPY --from=server /out/capsulebin /capsulebin
COPY --from=server /out/THIRD_PARTY_LICENSES /THIRD_PARTY_LICENSES

# --- runtime -----------------------------------------------------------------
# distroless "base-nossl": glibc, CA certificates and tzdata, but no OpenSSL.
# CapsuleBin never loads OpenSSL (TLS ends at the reverse proxy), and an unused
# library in the image is still something to patch and to explain in every
# scan. The "cc" variant would add OpenSSL and libstdc++, neither of which the
# binary links; its one real need, libgcc_s, is copied in below.
FROM gcr.io/distroless/base-nossl-debian13:nonroot@sha256:a6d287ece9070d33e24682f426e24c95f3ee30ca5a5ffc0826d6be87aba0441b

LABEL org.opencontainers.image.title="CapsuleBin" \
      org.opencontainers.image.description="Accountless, end-to-end encrypted paste service" \
      org.opencontainers.image.source="https://github.com/capsulebin/capsulebin" \
      org.opencontainers.image.licenses="AGPL-3.0-only"

COPY --from=server /out/rootfs/ /
COPY --from=server /out/capsulebin /usr/local/bin/capsulebin
# Owned by the image's non-root user, so a fresh named volume inherits it.
COPY --from=server --chown=65532:65532 /out/data /data

ENV CAPSULEBIN__SERVER__BIND=0.0.0.0:8080 \
    CAPSULEBIN__DATABASE__PATH=/data/capsulebin.db

USER 65532:65532
VOLUME ["/data"]
EXPOSE 8080

# /health/ready: assets, database and schema are usable. An orchestrator that
# restarts unhealthy containers should probe with `healthcheck --live` instead.
HEALTHCHECK --interval=30s --timeout=10s --start-period=15s --retries=3 \
    CMD ["/usr/local/bin/capsulebin", "healthcheck"]

ENTRYPOINT ["/usr/local/bin/capsulebin"]
CMD ["serve"]
