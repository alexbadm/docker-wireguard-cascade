FROM lscr.io/linuxserver/wireguard:1.0.20260223-r0-ls134

RUN apk add --no-cache ipset jq curl ca-certificates flock
COPY scripts/refresh.sh /usr/local/sbin/refresh-ipset
RUN chmod 755 /usr/local/sbin/refresh-ipset && command -v flock
