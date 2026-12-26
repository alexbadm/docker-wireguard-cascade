#!/bin/sh
set -eu
cd /opt/wg-cascade
exec docker run -d --name wg-cascade --restart unless-stopped \
    --cap-add NET_ADMIN \
    --sysctl net.ipv4.ip_forward=1 \
    --sysctl net.ipv4.conf.all.rp_filter=0 \
    --sysctl net.ipv4.conf.default.rp_filter=0 \
    -p "0.0.0.0:@port@:@port@/udp" \
    -v /opt/wg-cascade/config:/config \
    "$(cat image)"
