FROM alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf AS build

ARG TARGETARCH

RUN apk add --no-cache openssl-dev curl xz
RUN addgroup -S zcached && adduser -S zcached -G zcached

# The Zig version comes from build.zig.zon, the archive checksums from tools/zig.sha256.
COPY build.zig.zon tools/zig.sha256 /tmp/zig/
RUN set -eux; \
    cd /tmp/zig; \
    case "$TARGETARCH" in \
      amd64) zig_arch=x86_64-linux ;; \
      arm64) zig_arch=aarch64-linux ;; \
      *) echo "Unsupported architecture: $TARGETARCH" >&2; exit 1 ;; \
    esac; \
    version="$(sed -n 's/.*\.minimum_zig_version = "\([^"]*\)".*/\1/p' build.zig.zon)"; \
    name="zig-${zig_arch}-${version}"; \
    grep " ${name}.tar.xz\$" zig.sha256 > expected.sha256; \
    curl -fsSLO "https://ziglang.org/download/${version}/${name}.tar.xz"; \
    sha256sum -c expected.sha256; \
    tar -xJf "${name}.tar.xz"; \
    mv "$name" /opt/zig; \
    rm -r /tmp/zig

COPY --chown=zcached:zcached . /src
RUN chown zcached:zcached /src
USER zcached
WORKDIR /src
RUN /opt/zig/zig build -Dtls-enabled=true -Dcpu=baseline -Doptimize=fast

FROM alpine:3.24@sha256:f59abe656b692d901e184be3445e084786602108599d2a51d229c0f5a48c71bf
RUN apk add --no-cache libssl3
RUN addgroup -S zcached && adduser -S zcached -G zcached
RUN install -d -m 750 -o zcached -g zcached /var/lib/zcached
COPY --from=build /src/zig-out/bin/zcached /usr/local/bin/zcached
COPY --from=build /src/zig-out/bin/zcached_tls /usr/local/bin/zcached_tls
COPY --from=build /src/zig-out/bin/zcached-cli /usr/local/bin/zcached-cli
COPY --from=build /src/zig-out/include/zcached.h /usr/local/include/zcached.h
COPY --from=build /src/zig-out/lib/libzcached*.so* /usr/local/lib/
COPY --from=build /src/zig-out/lib/libzcached-*.a /usr/local/lib/
COPY --from=build /src/examples/capi.c /usr/local/share/zcached/examples/capi.c
COPY --from=build /src/zcached.conf.zon /usr/local/share/zcached/zcached.conf.zon
COPY docker/zcached.conf.zon /etc/zcached/zcached.conf.zon
USER zcached
# Relative paths in a configuration file resolve inside the data directory.
WORKDIR /var/lib/zcached
EXPOSE 7556

ENTRYPOINT ["zcached"]
CMD ["--config-path", "/etc/zcached/zcached.conf.zon"]
