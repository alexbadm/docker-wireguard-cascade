#!/bin/sh
set -eu
umask 077
cd /opt/wg-cascade
exec 9>.deploy.lock
flock -n 9
role=$1
image=wg-cascade:local
stage=$(mktemp -d "$PWD/.deploy.XXXXXX")
trap 'rm -rf "$stage"' EXIT
tar -xf - -C "$stage"
docker image inspect "$image" >/dev/null
mkdir -p "$stage/config/wg_confs"
for file in "$stage"/*.conf; do
    case "${file##*/}" in
        20-in.conf) key=entry ;;
        10-out.conf|10-exit.conf) key=link ;;
        *) exit 1 ;;
    esac
    awk -v keyfile="$key.key" '
        /^PrivateKey = @server@$/ {
            if ((getline key < keyfile) != 1 || length(key) != 44) exit 1
            print "PrivateKey = " key
            next
        }
        {print}
    ' "$file" > "$stage/config/wg_confs/${file##*/}"
done

# Check the complete configuration in a separate network namespace before downtime.
docker run --rm --cap-add NET_ADMIN --entrypoint /bin/sh \
    -v "$stage/config:/config" "$image" -ec '
        for file in /config/wg_confs/*.conf; do
            name=${file##*/}
            name=${name%.conf}
            ip link add "$name" type wireguard
            wg-quick strip "$file" > /run/stripped
            wg setconf "$name" /run/stripped
        done
        if [ -f /config/country ]; then
            refresh-ipset
            iptables -t mangle -A PREROUTING -m set --match-set wg_direct_v4 dst -j MARK --set-mark 1
        fi
    '

case "$role" in
    entry|exit) ;;
    *) exit 1 ;;
esac
backup=$(mktemp -d "$PWD/backup.XXXXXX")
old="wg-cascade-${backup##*.}"
printf '%s\n' "$image" > "$stage/image"
mv "$stage/start.sh" "$stage/launch"
chmod 700 "$stage/launch"
if [ "$role" = entry ]; then
    systemctl is-active --quiet cron
fi

rollback() {
    status=$?
    trap - EXIT
    set +e
    if [ "$status" -ne 0 ]; then
        echo 'Deployment failed, restoring previous configuration' >&2
        if [ -f "$backup/new-container" ]; then
            docker rm -f wg-cascade >/dev/null 2>&1
        fi
        for item in config image start.sh; do
            if [ -e "$backup/$item" ]; then
                mv "$item" "$stage/failed-$item" 2>/dev/null
                mv "$backup/$item" "$item"
            fi
        done
        if [ -f "$backup/renamed" ]; then
            docker rename "$old" wg-cascade
        fi
        docker start wg-cascade >/dev/null
    fi
    rm -rf "$stage"
    exit "$status"
}
trap rollback EXIT
docker stop wg-cascade
docker rename wg-cascade "$old"
touch "$backup/renamed"
for item in config image start.sh; do
    mv "$item" "$backup/$item"
done
mv "$stage/config" config
mv "$stage/image" image
mv "$stage/launch" start.sh
touch "$backup/new-container"
./start.sh
ready() {
    if [ "$role" = entry ]; then
        docker exec wg-cascade sh -ec '
            wg show 10-out listen-port >/dev/null
            wg show 20-in listen-port >/dev/null
            ipset list -n | grep -Fxq wg_direct_v4
            ip -4 rule show | grep -q "9980:.*lookup main"
            ip -4 rule show | grep -q "10000:.*lookup 51820"
        '
    else
        docker exec wg-cascade sh -ec '
            wg show 10-exit listen-port >/dev/null
            iptables -t nat -S POSTROUTING | grep -q MASQUERADE
        '
    fi
}
for attempt in $(seq 1 30); do
    if ready 2>/dev/null; then
        if [ "$role" = entry ]; then
            install -m 644 "$stage/cron" /etc/cron.d/wg-cascade
        fi
        echo "Running. Previous container: $old; backup: $backup"
        exit 0
    fi
    sleep 1
done
exit 1
