#!/bin/sh
set -eu
work="${TMPDIR:-/tmp}/vpnipc-webui-test-$$"
mkdir -p "$work"
trap 'rm -rf "$work"' EXIT HUP INT TERM
sed '/^case "\$1" in/,$d' addons/vpn_ipcatcher.d/vpn_ipcatcher_webui.sh > "$work/library"
set +e
TEST_PATH="$PATH"
. "$work/library"
PATH="$TEST_PATH"
set -e
AWK=awk
cfg_get(){ echo ""; }
IPSET=''
IPBIN=mock_ip
CT=mock_ct
mock_ip(){
  case "$2" in
    -o) printf '%s\n' '1: eth5 inet 192.168.179.3/24' '2: tun11 inet 10.1.1.2/24' '3: tun12 inet 10.2.2.2/24' '4: tun13 inet 10.2.2.2/24' '5: tun21 inet 10.8.0.1/24' ;;
    route) echo 'default via 192.168.179.1 dev eth5' ;;
  esac
}
mock_ct(){
  n=4000
  for ip in 192.168.179.3 10.1.1.2 10.2.2.2 10.8.0.1 192.168.178.20; do
    echo "tcp 6 41 ESTABLISHED src=192.168.178.20 dst=203.0.113.1 sport=$n dport=80 bytes=10 src=203.0.113.1 dst=$ip sport=80 dport=$n bytes=7000078454 [HW_OFFLOAD] mark=91416 use=1"
    n=$((n+1))
  done
  echo 'udp 17 20 src=192.168.178.20 dst=203.0.113.2 sport=4005 dport=443 bytes=12 [UNREPLIED] src=203.0.113.2 dst=10.1.1.2 bytes=0'
}
live_flows_text > "$work/rows"
cat "$work/rows"
grep -q '^007000078464 .* watch wan:eth5 tcp 4000$' "$work/rows"
grep -q 'vpn:tun11 tcp 4001$' "$work/rows"
grep -q 'vpn:shared tcp 4002$' "$work/rows"
grep -q 'unknown tcp 4003$' "$work/rows"
grep -q 'unknown tcp 4004$' "$work/rows"
grep -q 'unknown udp 4005$' "$work/rows"
