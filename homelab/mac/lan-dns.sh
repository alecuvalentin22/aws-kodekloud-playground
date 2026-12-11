#!/usr/bin/env bash
# The lab's own DNS for http://<tool>.lab.internal -- from the Mac: CoreDNS in WSL
# (authoritative for lab.internal only, never a resolver for anything else) plus the
# Windows firewall rules that let the home LAN reach it on UDP+TCP 5300 (HOMELAB_DNS_PORT; why not 53:
# WSL mirrored mode does not deliver inbound port 53, README "Local DNS").
#
#   homelab/mac/lan-dns.sh               Windows firewall rules, then CoreDNS in WSL
#   homelab/mac/lan-dns.sh --windows     only the Windows side (windows/lan-dns.ps1)
#   homelab/mac/lan-dns.sh --ansible     only CoreDNS (roles/homelab, --tags dns); also what
#                                        readdress.sh calls after an IP change
#   homelab/mac/lan-dns.sh --uninstall   remove the rules, stop and disable CoreDNS
#
# Each Mac then needs homelab/mac/dns-setup.sh (sudo, once). The router's DNS is NOT
# touched on purpose: the lab sleeps at night and the house's internet must not depend on it.
# Address and subnet come from homelab/lan.env. Details: homelab/README.md "Local DNS".
set -euo pipefail
HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LAB="$(cd "$HERE/.." && pwd)"
HOST="${HOMELAB_SSH:-homelab-1}"
INV="$HERE/inventory.ini"
MODE="${1:-all}"
case $MODE in all|--windows|--ansible|--uninstall) ;; *) sed -n '2,10p' "${BASH_SOURCE[0]}" >&2; exit 2 ;; esac
# shellcheck source=/dev/null
source "$HERE/lan.env"
: "${HOMELAB_DNS_PORT:=5300}"

windows() {   # $1 = extra lan-dns.ps1 arguments
  ssh -o BatchMode=yes "$HOST" 'exit 0' || { echo "ssh $HOST does not work: see homelab/README.md step 0" >&2; exit 1; }
  scp -q "$HERE/windows/lan-dns.ps1" "$HOST:lan-dns.ps1"
  ssh "$HOST" "powershell -NoProfile -ExecutionPolicy Bypass -File lan-dns.ps1 -AllowFrom '$HOMELAB_LAN_CIDR' -Port $HOMELAB_DNS_PORT $1"
}
[[ -f $INV ]] || { echo "No $INV: run homelab/mac/wsl-up.sh --ansible first" >&2; exit 1; }
cd "$LAB"

case $MODE in
  --uninstall)
    windows -Uninstall
    ansible -i "$INV" homelab -b -m ansible.builtin.systemd_service -a 'name=coredns state=stopped enabled=false' || true
    echo "Removed: the firewall rules; coredns stopped and disabled (binary and zone left in place)." ;;
  *)
    [[ $MODE == --ansible ]] || windows ""
    [[ $MODE == --windows ]] || ansible-playbook -i "$INV" playbooks/homelab.yml --tags dns \
      -e homelab_dns=true -e "homelab_dns_lan_ip=$HOMELAB_LAN_IP" -e "homelab_dns_lan_cidr=$HOMELAB_LAN_CIDR" -e "homelab_dns_port=$HOMELAB_DNS_PORT" ;;
esac
