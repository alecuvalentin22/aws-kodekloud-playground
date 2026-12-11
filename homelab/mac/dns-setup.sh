#!/usr/bin/env bash
# Teach this Mac the lab's own DNS: http://argocd.lab.internal, grafana.lab.internal, ...
#
#   sudo homelab/mac/dns-setup.sh            write /etc/resolver/internal (re-runs itself under sudo)
#   homelab/mac/dns-setup.sh --status        show what is configured and whether it answers (no sudo)
#   sudo homelab/mac/dns-setup.sh --remove   delete the file again
#
# What it does: macOS sends every name ending in `.internal` to the server named in
# /etc/resolver/internal and leaves all other names to the Wi-Fi's own DNS. The router's DNS
# is NOT changed: the lab sleeps at night, and a router-wide resolver that sleeps would take the
# house's internet with it. While the lab sleeps only *.lab.internal stops resolving.
#
# The server is CoreDNS in WSL (roles/homelab --tags dns, homelab/mac/lan-dns.sh). It listens on
# <HOMELAB_LAN_IP>:<HOMELAB_DNS_PORT> (5300, not 53: WSL mirrored mode does not deliver inbound
# port 53; macOS resolver files take a `port`). Both come from homelab/lan.env, so after an IP
# change run this again (homelab/mac/readdress.sh does, on the Mac that runs it).
#
# Idempotent. Only touches /etc/resolver/internal, and only a file that carries our marker
# (a hand-made one is left alone unless FORCE=1). RESOLVER_DIR overrides /etc/resolver (tests).
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
# shellcheck source=/dev/null
source "$HERE/lan.env"
: "${HOMELAB_DNS_PORT:=5300}"
DIR="${RESOLVER_DIR:-/etc/resolver}"
FILE="$DIR/internal"
MARK="# managed by homelab/mac/dns-setup.sh"
MODE="${1:-install}"
case $MODE in install|--status|--remove) ;; *) sed -n '2,6p' "${BASH_SOURCE[0]}" >&2; exit 2 ;; esac

want() { printf '%s\nnameserver %s\nport %s\n' "$MARK" "$HOMELAB_LAN_IP" "$HOMELAB_DNS_PORT"; }

verify() {
  echo
  echo "--- dscacheutil -q host -a name argocd.lab.internal"
  dscacheutil -q host -a name argocd.lab.internal || true
  echo "--- scutil --dns | grep -A3 internal"
  scutil --dns | grep -A3 internal || echo "(no 'internal' resolver listed)"
  echo "--- direct query: dig -p $HOMELAB_DNS_PORT @$HOMELAB_LAN_IP argocd.lab.internal +short"
  dig -p "$HOMELAB_DNS_PORT" "@$HOMELAB_LAN_IP" argocd.lab.internal +short +time=2 +tries=1 \
    || echo "(no answer: is the lab awake? homelab/mac/lan-dns.sh sets the server up)"
}

if [[ $MODE == --status ]]; then
  if [[ -f $FILE ]]; then echo "$FILE:"; sed 's/^/  /' "$FILE"; else echo "$FILE does not exist."; fi
  verify; exit 0
fi

if [[ $EUID -ne 0 && -z ${RESOLVER_DIR:-} ]]; then
  echo "Writing $FILE needs root: running again under sudo."
  exec sudo -E "$0" "$@"
fi

if [[ $MODE == --remove ]]; then
  if [[ ! -e $FILE ]]; then echo "$FILE is not there: nothing to remove."
  elif ! grep -qF "$MARK" "$FILE" && [[ ${FORCE:-0} != 1 ]]; then
    echo "$FILE was not written by this script; leaving it (FORCE=1 to remove anyway)." >&2; exit 1
  else rm -f "$FILE"; echo "Removed $FILE."; fi
else
  if [[ -e $FILE ]] && ! grep -qF "$MARK" "$FILE" && [[ ${FORCE:-0} != 1 ]]; then
    echo "$FILE exists and was not written by this script; leaving it (FORCE=1 to replace). It says:" >&2
    sed 's/^/  /' "$FILE" >&2; exit 1
  fi
  if [[ -f $FILE ]] && [[ "$(cat "$FILE")" == "$(want)" ]]; then
    echo "$FILE is already right (nameserver $HOMELAB_LAN_IP, port $HOMELAB_DNS_PORT)."
  else
    mkdir -p "$DIR"; want > "$FILE"; chmod 644 "$FILE"
    echo "Wrote $FILE: nameserver $HOMELAB_LAN_IP, port $HOMELAB_DNS_PORT."
  fi
fi

# Make running programs forget old answers (harmless if there is nothing to flush).
if [[ -z ${RESOLVER_DIR:-} ]]; then
  dscacheutil -flushcache 2>/dev/null || true
  killall -HUP mDNSResponder 2>/dev/null || true
fi
# Verify as the user who asked, not as root (same resolver; keeps dig/dscacheutil output normal).
verify
