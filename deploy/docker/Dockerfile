# Static lobby binary in an empty image, running as nobody. Build from the
# repository root:
#   docker build -f deploy/docker/Dockerfile -t ssx3-lobby .
# or only the binary, for deploy/scripts/deploy-lobby.sh:
#   docker build -f deploy/docker/Dockerfile --platform linux/arm64 \
#     --target binary --output target/deploy .
FROM --platform=$BUILDPLATFORM rust:1-alpine AS build
ARG TARGETARCH
WORKDIR /src
COPY . .
# rust-lld links for either architecture without a cross toolchain.
RUN case "$TARGETARCH" in \
      arm64) target=aarch64-unknown-linux-musl ;; \
      amd64) target=x86_64-unknown-linux-musl ;; \
      *) echo "unsupported architecture: $TARGETARCH"; exit 1 ;; \
    esac && \
    rustup target add "$target" && \
    RUSTFLAGS="-C linker=rust-lld" cargo build --release --locked -p ssx3-lobby --target "$target" && \
    cp "target/$target/release/ssx3-lobby" /ssx3-lobby

FROM scratch AS binary
COPY --from=build /ssx3-lobby /ssx3-lobby

FROM binary
USER 65534:65534
# No config inside: mount one at /lobby.toml, as compose.yaml does.
ENTRYPOINT ["/ssx3-lobby", "/lobby.toml"]
