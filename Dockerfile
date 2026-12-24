FROM alpine:3.20 AS build

ARG TARGETARCH
ARG ZIG_VERSION=0.17.1
ARG ZCACHED_VERSION=0.0.1

RUN apk add --no-cache openssl-dev curl xz

RUN addgroup -S zcached && adduser -S zcached -G zcached
ENV APP_DIR=/home/zcached/build
RUN mkdir "${APP_DIR}" && chown zcached:zcached "${APP_DIR}"

WORKDIR "${APP_DIR}"

RUN set -eux; \
    case "$TARGETARCH" in \
      amd64) zig_arch=x86_64-linux ;; \
      arm64) zig_arch=aarch64-linux ;; \
      *) echo "Unsupported architecture: $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    archive="zig-${zig_arch}-${ZIG_VERSION}.tar.xz"; \
    curl -fsSLO "https://ziglang.org/download/${ZIG_VERSION}/${archive}"; \
    tar -xJf "$archive"; \
    rm "$archive"; \
    mv "zig-${zig_arch}-${ZIG_VERSION}" /opt/zig

COPY --chown=zcached:zcached . /src
USER zcached
RUN cd /src && /opt/zig/zig build -Dtls-enabled=true -Doptimize=ReleaseFast

FROM alpine:3.20
RUN apk add --no-cache libssl3
RUN addgroup -S zcached && adduser -S zcached -G zcached
WORKDIR /home/zcached
COPY --from=build /src/zig-out/bin/zcached /usr/local/bin/zcached
COPY --from=build /src/zig-out/bin/zcached_tls /usr/local/bin/zcached_tls
COPY --from=build /src/zig-out/bin/zcached-cli /usr/local/bin/zcached-cli
COPY --from=build /src/zig-out/include/zcached.h /usr/local/include/zcached.h
COPY --from=build /src/zig-out/lib/libzcached*.so* /usr/local/lib/
COPY --from=build /src/zig-out/lib/libzcached-0.1.0.a /usr/local/lib/
COPY --from=build /src/examples/capi.c /usr/local/share/zcached/examples/capi.c
COPY --from=build /src/zcached.conf.zon /usr/local/share/zcached/zcached.conf.zon
USER zcached

ENTRYPOINT ["zcached"]
