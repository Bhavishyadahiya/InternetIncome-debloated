FROM debian:bookworm-slim

ENV DEBIAN_FRONTEND=noninteractive \
    XDG_DATA_HOME=/data \
    BANDWIDTH_SHARING_INSTALLED=1

RUN apt-get update && apt-get install -y --no-install-recommends \
        ca-certificates \
        curl \
        dbus \
        dbus-x11 \
        libdbus-1-3 \
        libx11-6 \
        libx11-xcb1 \
        libxcursor1 \
        libxi6 \
        libxkbcommon0 \
        libxkbcommon-x11-0 \
        python3 \
        xvfb \
    && rm -rf /var/lib/apt/lists/*

RUN mkdir -p /opt/bandwidth-sharing \
    && curl -fsSL https://bandwidth-sharing.com/download/linux/bandwidth-sharing-linux-x86_64.tar.gz -o /tmp/bs.tar.gz \
    && tar -xzf /tmp/bs.tar.gz -C /opt/bandwidth-sharing --strip-components=1 \
    && chmod 755 /opt/bandwidth-sharing/bandwidth-sharing \
    && rm -f /tmp/bs.tar.gz

COPY auth.py /auth.py
COPY entrypoint.sh /entrypoint.sh
RUN chmod 755 /entrypoint.sh

ENTRYPOINT ["/entrypoint.sh"]
