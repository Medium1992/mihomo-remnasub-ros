# Версия базового образа зафиксирована: с alpine:latest одна и та же ревизия
# репозитория в разные дни собиралась в разные образы.
ARG ALPINE_VERSION=3.23
FROM --platform=$BUILDPLATFORM alpine:${ALPINE_VERSION} AS package
ARG TARGETARCH
ARG TARGETVARIANT
ARG MIHOMO_VERSION=latest
ARG MIHOMO_CUSTOM_CORE=0
ARG MIHOMO_REPO=MetaCubeX/mihomo
ARG MIHOMO_CUSTOM_REPO=Medium1992/mihomo-proxy-ros
ARG AMD64VERSION=v3
# gvisor — ядро, собранное с gVisor (нужно для tun stack: gvisor/mixed и
# Tailscale). В релизе mihomo-proxy-ros такие ассеты лежат под отдельным
# префиксом mihomo-gvisor-linux-*. У upstream MetaCubeX варианта без gVisor
# нет: его mihomo-linux-* уже с gVisor, поэтому префикс там не меняется.
ARG MIHOMO_FLAVOR=
# Прямые ссылки, а не api.github.com: там без токена 60 запросов в час на IP, а
# у раннеров CI он общий.
RUN apk add --no-cache curl gzip

RUN set -eu; \
    if [ "$MIHOMO_CUSTOM_CORE" = "1" ]; then \
      RELEASE_REPO="$MIHOMO_CUSTOM_REPO"; \
    else \
      RELEASE_REPO="$MIHOMO_REPO"; \
    fi; \
    REL="https://github.com/${RELEASE_REPO}/releases"; \
    TAG="$MIHOMO_VERSION"; \
    if [ "$TAG" = "latest" ]; then \
      TAG="$(curl -fsS --retry 5 --retry-all-errors --retry-delay 3 -o /dev/null -w '%{redirect_url}' "$REL/latest" | sed -n 's|.*/releases/tag/||p')"; \
    fi; \
    [ -n "$TAG" ] || { echo "could not resolve release tag"; exit 1; }; \
    echo "Using mihomo release: ${RELEASE_REPO} ${TAG}"; \
    P="mihomo-linux"; \
    if [ "$MIHOMO_CUSTOM_CORE" = "1" ] && [ -n "$MIHOMO_FLAVOR" ]; then P="mihomo-${MIHOMO_FLAVOR}-linux"; fi; \
    case "$TARGETARCH/$TARGETVARIANT" in \
      amd64/*)  asset="${P}-amd64-${AMD64VERSION}-${TAG}.gz" ;; \
      arm64/*)  asset="${P}-arm64-${TAG}.gz" ;; \
      arm/v7)   asset="${P}-armv7-${TAG}.gz" ;; \
      arm/v5)   asset="${P}-armv5-${TAG}.gz" ;; \
      *)        echo "unsupported target arch: ${TARGETARCH}/${TARGETVARIANT}"; exit 1 ;; \
    esac; \
    URL="$REL/download/${TAG}/${asset}"; \
    echo "Downloading: $URL"; \
    mkdir -p /final/usr/local/bin; \
    curl -fsSL --retry 5 --retry-all-errors --retry-delay 3 "$URL" -o /tmp/mihomo.gz; \
    gunzip -c /tmp/mihomo.gz > /final/usr/local/bin/mihomo; \
    rm -f /tmp/mihomo.gz

# MIHOMO_UPX=1 — образы с суффиксом -upx: ядро сжато UPX и занимает на диске
# роутера ~12 МиБ вместо ~50. Взамен оно распаковывается в память при каждом
# запуске: старт дольше, а распакованный код ядро ОС уже не может вытеснить.
# Аргумент объявлен здесь, а не наверху, чтобы слои выше брались из кеша.
ARG MIHOMO_UPX=0
RUN if [ "$MIHOMO_UPX" = "1" ]; then \
      apk add --no-cache upx && \
      chmod +x /final/usr/local/bin/mihomo && \
      upx --lzma --best -q /final/usr/local/bin/mihomo && \
      upx -t -q /final/usr/local/bin/mihomo; \
    fi

RUN mkdir -p /final/etc/mihomo/scripts \
             /final/etc/mihomo/scripts-post \
             /final/etc/mihomo/proxy-providers \
             /final/etc/mihomo/provider-rules
COPY www/                /final/www/
COPY config/scripts/      /final/etc/mihomo/scripts/
COPY config/scripts-post/ /final/etc/mihomo/scripts-post/
COPY entrypoint.sh       /final/entrypoint.sh
# +x получают только CGI-эндпоинты; _remna.sh — общий хелпер, его сорсят
# изнутри, и httpd не должен уметь запускать его как CGI.
RUN chmod +x /final/entrypoint.sh /final/usr/local/bin/mihomo && \
    chmod 0755 /final/www/cgi-bin/* && \
    chmod 0644 /final/www/cgi-bin/_*.sh

# armv7/armv5 ходят только через iptables (nft там нет) — убираем nft-скрипты.
# 05-fw-modules остаётся на всех архитектурах: без apk он только проверяет
# готовый backend из Buildroot, а на Alpine при необходимости ставит пакет.
RUN if [ "$TARGETARCH" = "arm" ] && { [ "$TARGETVARIANT" = "v7" ] || [ "$TARGETVARIANT" = "v5" ]; }; then \
      rm -f /final/etc/mihomo/scripts/*nft*.sh* \
            /final/etc/mihomo/scripts-post/*nft*.sh*; \
    fi


# Базовые образы по платформам. У Alpine нет armv5 — для него берём scratch
# и распаковываем готовый Buildroot-rootfs (busybox httpd + iptables + openssl).
FROM --platform=linux/amd64  alpine:${ALPINE_VERSION} AS linux-amd64
FROM --platform=linux/arm64  alpine:${ALPINE_VERSION} AS linux-arm64
FROM --platform=linux/arm/v7 alpine:${ALPINE_VERSION} AS linux-armv7
FROM --platform=linux/arm/v5 scratch       AS linux-armv5
ADD rootfs.tar /

FROM ${TARGETOS}-${TARGETARCH}${TARGETVARIANT}
ARG TARGETARCH
ARG TARGETVARIANT

COPY --from=package /final /

# armv5 (Buildroot-rootfs) уже содержит нужные пакеты — apk там нет, пропускаем.
RUN if [ "$TARGETARCH" = "arm64" ] || [ "$TARGETARCH" = "amd64" ]; then \
        apk add --no-cache ca-certificates busybox-extras openssl tzdata iproute2 nftables; \
    elif [ "$TARGETARCH" = "arm" ] && [ "$TARGETVARIANT" = "v7" ]; then \
        apk add --no-cache ca-certificates busybox-extras openssl tzdata iproute2 iptables iptables-legacy; \
    fi && \
    if ( [ "$TARGETARCH" = "arm64" ] || [ "$TARGETARCH" = "amd64" ] || \
         ( [ "$TARGETARCH" = "arm" ] && [ "$TARGETVARIANT" = "v7" ] ) ); then \
    rm -f /usr/sbin/iptables /usr/sbin/iptables-save /usr/sbin/iptables-restore && \
    ln -s /usr/sbin/iptables-legacy /usr/sbin/iptables && \
    ln -s /usr/sbin/iptables-legacy-save /usr/sbin/iptables-save && \
    ln -s /usr/sbin/iptables-legacy-restore /usr/sbin/iptables-restore; \
    fi

ENTRYPOINT ["/entrypoint.sh"]
