#!/bin/sh
set -eu
umask 077

export LC_ALL=C
countries=$(awk '
    !/^[a-z][a-z]$/ { exit 1 }
    { print }
    END { if (!NR) exit 1 }
' /config/country) || { echo "Invalid country list" >&2; exit 1; }
name=$(printf '%s\n' "$countries" | paste -sd- -)
cache="/config/direct-$name.txt"

exec 9>/run/wg-direct.lock
flock -w 120 9
active=wg_direct_v4
staging=wg_direct_next
work=$(mktemp -d /config/.refresh.XXXXXX)
cleanup() {
    ipset destroy "$staging" 2>/dev/null || true
    rm -rf "$work"
}
trap cleanup EXIT
ipset destroy "$staging" 2>/dev/null || true

if [ "${1:-update}" = startup ] && [ -s "$cache" ]; then
    cp "$cache" "$work/prefixes"
else
    for country in $countries; do
        curl --fail --silent --show-error --retry 2 --connect-timeout 10 --max-time 60 \
            "https://stat.ripe.net/data/country-resource-list/data.json?resource=$country&v4_format=prefix" \
            -o "$work/response.json"
        jq -er '
            select(.status == "ok" and .data_call_name == "country-resource-list")
            | .data.resources.ipv4
            | select(type == "array" and length > 0)
            | .[]
            | if type == "string" and test("^[0-9]{1,3}([.][0-9]{1,3}){3}/([1-9]|[12][0-9]|3[012])$") then .
              else error("Invalid IPv4 prefix") end
        ' "$work/response.json" >> "$work/all"
    done
    sort -u "$work/all" > "$work/prefixes"
fi

test -s "$work/prefixes"
ipset create "$staging" hash:net family inet maxelem 262144
awk -v set="$staging" '{print "add", set, $0}' "$work/prefixes" | ipset -exist restore
ipset -exist create "$active" hash:net family inet maxelem 262144
ipset swap "$staging" "$active"
mv "$work/prefixes" "$cache"
printf '%s: %s IPv4 prefixes\n' "$name" "$(wc -l < "$cache")"
