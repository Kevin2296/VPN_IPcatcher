#!/bin/sh
# vpn_ipcatcher WebUI helper for Asuswrt-Merlin Addons API
# Version: 2.10.11
PATH="/opt/bin:/opt/sbin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH

ADDON_NAME="vpn_ipcatcher"
ADDON_DIR="/jffs/addons/vpn_ipcatcher.d"
WEBUI="$ADDON_DIR/vpn_ipcatcher_webui.sh"
ASP_SRC="$ADDON_DIR/vpn_ipcatcher.asp"
ENGINE="/jffs/scripts/vpn_ipcatcher.sh"
CONF="/jffs/scripts/vpn_ipcatcher.conf"
LOGFILE="/tmp/vpn_ipcatcher.log"
LOCK="/tmp/vpn_ipcatcher.lock"
PIDDIR="/tmp/vpn_ipcatcher_pids"
STATUS_JSON="/www/user/vpn_ipcatcher_status.json"
MENU_TREE="/www/require/modules/menuTree.js"
TMP_MENU_TREE="/tmp/menuTree.js"
CRON_ID="vpn_ipcatcher_status"
PRESET_LIB="$ADDON_DIR/vpn_ipcatcher_presets.sh"
PRESET_JSON="/www/user/vpn_ipcatcher_presets.json"
CONFIG_WRITE_LOCK="/tmp/vpn_ipcatcher_config.lock"
PUBLISH_LOCK="/tmp/vpn_ipcatcher_webui_status.lock"
ACTION_STATUS="/tmp/vpn_ipcatcher_webui_action.status"
ACTION_RUN_LOCK="/tmp/vpn_ipcatcher_webui_action.lock"
MAINTENANCE_LOG="/tmp/vpn_ipcatcher_maintenance.log"
STREAM_ROOT="/tmp/vpn_ipcatcher_webui_stream"
STREAM_ACK="/www/user/vpn_ipcatcher_stream_ack.json"

find_bin(){ for p in "$@"; do [ -x "$p" ] && { echo "$p"; return 0; }; done; return 1; }
IPSET="$(find_bin /usr/sbin/ipset /sbin/ipset /opt/sbin/ipset /opt/bin/ipset)"
AWK="$(find_bin /bin/awk /usr/bin/awk /opt/bin/awk)"
SED="$(find_bin /bin/sed /usr/bin/sed /opt/bin/sed)"
TAIL="$(find_bin /usr/bin/tail /bin/tail /opt/bin/tail)"
CAT="$(find_bin /bin/cat /usr/bin/cat /opt/bin/cat)"
PSBIN="$(find_bin /bin/ps /usr/bin/ps)"
CT="$(find_bin /opt/sbin/conntrack /opt/bin/conntrack /usr/sbin/conntrack /usr/bin/conntrack /sbin/conntrack)"
CRU="$(find_bin /usr/sbin/cru /sbin/cru /usr/bin/cru /bin/cru)"
IPBIN="$(find_bin /sbin/ip /bin/ip /usr/sbin/ip /usr/bin/ip /opt/sbin/ip /opt/bin/ip)"
FIXED_SETS_FILE="/tmp/vpn_ipcatcher/fixed_sets"
NSLOOKUP="$(find_bin /usr/bin/nslookup /bin/nslookup /opt/bin/nslookup)"
TIMEOUT_BIN="$(find_bin /usr/bin/timeout /bin/timeout /opt/bin/timeout)"
DOM2IP_CACHE="/tmp/vpn_ipcatcher/dom2ip"
DNS_NAMES_FILE="/tmp/vpn_ipcatcher/dns_names"
PTR_CACHE="/tmp/vpn_ipcatcher/ptr_cache"
PTR_TTL=3600
PTR_LOOKUPS_PER_PUBLISH=6
FIXED_DOMAINS_FILE="/tmp/vpn_ipcatcher/fixed_domains"
LOGGER="$(find_bin /usr/bin/logger /bin/logger)"; [ -z "$LOGGER" ] && LOGGER="logger"
DATEBIN="$(find_bin /bin/date /usr/bin/date)"
BASE64="$(find_bin /usr/bin/base64 /bin/base64 /opt/bin/base64)"

[ -f "$PRESET_LIB" ] && . "$PRESET_LIB"

log(){ $LOGGER -t vpn_ipcatcher_webui "$*" 2>/dev/null; }

ensure_engine(){ [ -x "$ENGINE" ] || chmod +x "$ENGINE" 2>/dev/null; [ -x "$ENGINE" ]; }

json_escape(){
  # Robust JSON string escaping for BusyBox/Asus.
  # Handles quotes inside ipset comments, backslashes and multiline text.
  ${AWK:-awk} '
    BEGIN { first=1 }
    {
      if (!first) printf "\\n"
      for (i=1; i<=length($0); i++) {
        c=substr($0,i,1)
        if (c=="\\") printf "%s", "\\\\"
        else if (c=="\"") printf "%s", "\\\""
        else if (c=="\t") printf "%s", "\\t"
        else if (c=="\r") printf "%s", "\\r"
        else if (c=="\b") printf "%s", "\\b"
        else if (c=="\f") printf "%s", "\\f"
        else if (c ~ /[[:cntrl:]]/) printf "?"
        else printf "%s", c
      }
      first=0
    }
  '
}

cfg_get(){
  key="$1"
  if [ -n "${EFFECTIVE_CONFIG:-}" ]; then
    printf '%s\n' "$EFFECTIVE_CONFIG" | ${SED:-sed} -n "s#^${key}=\"\(.*\)\"#\1#p" | ${TAIL:-tail} -n 1
    return
  fi
  [ -f "$CONF" ] || { echo ""; return; }
  ${SED:-sed} -n "s#^${key}=\"\(.*\)\"#\1#p; s#^${key}=\([^\"].*\)#\1#p" "$CONF" | ${TAIL:-tail} -n 1
}

valid_key(){
  case "$1" in
    INTERFACES|IPSET_NAME|PORTS|PROMOTE_MODE|PROMOTE_EVERY|MIN_AGE|MIN_BYTES|CANDIDATE_TIMEOUT|FINAL_TIMEOUT|STREAM_FLOW_SCAN|SOURCE_IPS|STREAM_SCAN_EVERY|STREAM_MIN_BYTES|STREAM_MIN_DELTA|STREAM_REQUIRE_GROWTH|STREAM_FLOW_TARGET|EXCLUDE_DOMAINS|EXCLUDE_IPS|EXCLUDE_NETS|EXCLUDE_RESOLVE_CACHE|EXCLUDE_RESOLVE_EVERY|PROVIDER_RANGE_AUTO|REVERSE_DNS_CHECK|CAPTURE_GENERIC_HOSTNAMES|ALLOW_EXTERNAL_DNS|EXTERNAL_DNS_SERVER|RETRY_DELAY|MAX_RETRY_DELAY|LOG_SYSLOG) return 0 ;;
  esac
  return 1
}

sanitize_value(){
  # Avoid shell-breaking config content. Domains/IPs/settings do not need quotes/backticks/dollars.
  printf '%s' "$1" | tr -d '\r' | tr '\n' ' ' | sed 's/["`$\\]//g' | sed 's/[[:space:]][[:space:]]*/ /g; s/^ //; s/ $//'
}

config_write_lock(){
  tries=0
  while ! mkdir "$CONFIG_WRITE_LOCK" 2>/dev/null; do
    oldpid="$(cat "$CONFIG_WRITE_LOCK/pid" 2>/dev/null)"
    if [ -n "$oldpid" ] && ! kill -0 "$oldpid" 2>/dev/null; then
      rm -rf "$CONFIG_WRITE_LOCK" 2>/dev/null
      continue
    fi
    tries=$((tries+1)); [ "$tries" -ge 10 ] && return 1
    sleep 1
  done
  echo $$ > "$CONFIG_WRITE_LOCK/pid" 2>/dev/null
}
config_write_unlock(){ rm -rf "$CONFIG_WRITE_LOCK" 2>/dev/null; }

set_cfg(){
  key="$1"; value="$(sanitize_value "$2")"
  valid_key "$key" || return 1
  [ -f "$CONF" ] || "$ENGINE" show-config >/dev/null 2>&1
  config_write_lock || { log "Config lock timeout for $key"; return 1; }
  tmp="${CONF}.$$"
  ${AWK:-awk} -v key="$key" -v value="$value" '
    index($0,key "=")==1 {if(!seen++) print key "=\"" value "\""; next}
    {print}
    END {if(!seen) print key "=\"" value "\""}
  ' "$CONF" > "$tmp" || { rm -f "$tmp"; config_write_unlock; return 1; }
  mv "$tmp" "$CONF" || { rm -f "$tmp"; config_write_unlock; return 1; }
  chmod 600 "$CONF" 2>/dev/null
  config_write_unlock
}

is_pid_alive(){ p="$1"; [ -n "$p" ] && kill -0 "$p" 2>/dev/null; }
is_running(){ [ -f "$LOCK" ] || return 1; pid="$(cat "$LOCK" 2>/dev/null)"; is_pid_alive "$pid"; }

ipset_count(){
  setname="$1"
  [ -n "$IPSET" ] || { echo 0; return 1; }
  $IPSET list "$setname" 2>/dev/null | ${AWK:-awk} '
    /^Members:/ {m=1; next}
    m && $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/ {c++}
    END{print c+0; if(!m) exit 1}'
}

ipset_text(){
  setname="$1"; limit="${2:-80}"
  [ -n "$IPSET" ] || { echo "ipset not found"; return; }
  $IPSET list "$setname" 2>/dev/null | ${AWK:-awk} -v limit="$limit" '
    BEGIN{m=0; n=0}
    /^Name:|^Type:|^Header:|^Number of entries:/ {print; next}
    /^Members:/ {m=1; print "Members:"; next}
    m && $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/ {
      n++; if(n<=limit) print $0
    }
    END{if(n>limit) print "... truncated ..."}'
}

DIAGNOSTIC_TARGET="/tmp/vpn_ipcatcher_diagnostic_target"
DIAGNOSTIC_DNS="/tmp/vpn_ipcatcher_diagnostic_dns"
DIAGNOSTIC_DNS_STATE="/tmp/vpn_ipcatcher_diagnostic_dns.state"
DIAGNOSTIC_DNS_LOCK="/tmp/vpn_ipcatcher_diagnostic_dns.lock"
TCPDUMP="$(find_bin /opt/bin/tcpdump /usr/sbin/tcpdump /usr/bin/tcpdump)"
TIMEOUT="$(find_bin /usr/bin/timeout /bin/timeout /opt/bin/timeout)"
diagnostic_dns_stop(){
  capture_pid="$(cat "$DIAGNOSTIC_DNS_LOCK/capture-pid" 2>/dev/null || true)"
  case "$capture_pid" in ''|*[!0-9]*) ;; *)
    if [ -r "/proc/$capture_pid/cmdline" ]; then
      if [ -n "$TCPDUMP" ] && grep -F "$TCPDUMP" "/proc/$capture_pid/cmdline" >/dev/null 2>&1 && grep -F 'port 53' "/proc/$capture_pid/cmdline" >/dev/null 2>&1; then
        kill -TERM "$capture_pid" 2>/dev/null || true
      fi
    fi
    ;;
  esac
  dns_pid="$(cat "$DIAGNOSTIC_DNS_LOCK/pid" 2>/dev/null || true)"
  case "$dns_pid" in ''|*[!0-9]*) return ;; esac
  [ -r "/proc/$dns_pid/cmdline" ] || return
  if grep -F "$WEBUI" "/proc/$dns_pid/cmdline" >/dev/null 2>&1 && grep -F 'diagnostic-dns' "/proc/$dns_pid/cmdline" >/dev/null 2>&1; then
    kill -TERM "$dns_pid" 2>/dev/null || true
  fi
}
diagnostic_dns_parse(){
  ${AWK:-awk} -v device="$1" '
    function ipv4(s, a,n,i){n=split(s,a,".");if(n!=4)return 0;for(i=1;i<=4;i++)if(a[i]!~/^[0-9]+$/||a[i]+0>255)return 0;return 1}
    {
      if($1~/^[0-9]+[.][0-9]+$/)stamp=$1;
      if(stamp=="")next;
      domain="";
      for(i=1;i<NF;i++)if($i=="A?"||$i=="AAAA?"){domain=$(i+1);sub(/[.,]$/,"",domain);break}
      if(domain==""||length(domain)>253||domain!~/^[A-Za-z0-9_.-]+$/)next;
      found=0;
      for(i=1;i<NF;i++)if($i=="A"){address=$(i+1);sub(/,$/,"",address);if(ipv4(address)){if(++count>400)exit;print stamp,device,domain,address;found=1}}
      if(!found){if(++count>400)exit;print stamp,device,domain,"-"}
      fflush();
    }'
}
diagnostic_dns_worker(){
  dns_device="$1";dns_started="$2";dns_child=''
  trap '[ -z "$dns_child" ] || kill "$dns_child" 2>/dev/null || true; rm -f "$DIAGNOSTIC_DNS_LOCK/pipe" "$DIAGNOSTIC_DNS_LOCK/pid" "$DIAGNOSTIC_DNS_LOCK/capture-pid"; rmdir "$DIAGNOSTIC_DNS_LOCK" 2>/dev/null || true' EXIT
  trap 'exit 0' TERM INT HUP
  echo $$ > "$DIAGNOSTIC_DNS_LOCK/pid"
  valid_diagnostic_ip "$dns_device" || return 1
  case "$dns_started" in ''|*[!0-9]*) return 1 ;; esac
  read -r current_device current_started < "$DIAGNOSTIC_TARGET" || return 1
  [ "$current_device" = "$dns_device" ] && [ "$current_started" = "$dns_started" ] || return 1
  mkfifo "$DIAGNOSTIC_DNS_LOCK/pipe" || { printf 'capture-error\n' > "$DIAGNOSTIC_DNS_STATE"; return 1; }
  printf 'capturing\n' > "$DIAGNOSTIC_DNS_STATE"
  # Bound the packet producer itself, not a shell waiting on a pipeline.
  case "$("$TIMEOUT" --help 2>&1)" in
    *'[-t '*|*'-t SECS'*) "$TIMEOUT" -s TERM -t 120 "$TCPDUMP" -i any -nn -tt -l -vv -s 2048 -c 400 "host $dns_device and port 53" > "$DIAGNOSTIC_DNS_LOCK/pipe" 2>/dev/null & ;;
    *) "$TIMEOUT" -s TERM 120 "$TCPDUMP" -i any -nn -tt -l -vv -s 2048 -c 400 "host $dns_device and port 53" > "$DIAGNOSTIC_DNS_LOCK/pipe" 2>/dev/null & ;;
  esac
  dns_child=$!
  echo "$dns_child" > "$DIAGNOSTIC_DNS_LOCK/capture-pid"
  diagnostic_dns_parse "$dns_device" < "$DIAGNOSTIC_DNS_LOCK/pipe" | while IFS= read -r dns_line; do
    printf '%s\n' "$dns_line" >> "$DIAGNOSTIC_DNS"
  done
  dns_rc=0
  wait "$dns_child" 2>/dev/null || dns_rc=$?
  case "$dns_rc" in
    0|124|137|143) printf 'finished\n' > "$DIAGNOSTIC_DNS_STATE" ;;
    *) printf 'capture-error\n' > "$DIAGNOSTIC_DNS_STATE" ;;
  esac
}
diagnostic_dns_start(){
  [ ! -L "$DIAGNOSTIC_DNS_STATE" ] && [ ! -L "$DIAGNOSTIC_DNS_LOCK" ] || return 1
  diagnostic_dns_stop
  (umask 077; printf 'starting\n' > "$DIAGNOSTIC_DNS_STATE")
  [ -n "$TCPDUMP" ] && [ -n "$TIMEOUT" ] || { printf 'tools-missing\n' > "$DIAGNOSTIC_DNS_STATE"; return 0; }
  [ -r "$WEBUI" ] || { printf 'capture-error\n' > "$DIAGNOSTIC_DNS_STATE"; return 1; }
  [ ! -L "$DIAGNOSTIC_DNS" ] || return 0
  # Older launch failures left an empty lock; never remove a populated worker lock.
  if [ -d "$DIAGNOSTIC_DNS_LOCK" ]; then
    sleep 1
    rmdir "$DIAGNOSTIC_DNS_LOCK" 2>/dev/null || true
  fi
  (umask 077; mkdir "$DIAGNOSTIC_DNS_LOCK") 2>/dev/null || { printf 'capture-busy\n' > "$DIAGNOSTIC_DNS_STATE"; return 0; }
  (umask 077; : > "$DIAGNOSTIC_DNS")
  chmod 600 "$DIAGNOSTIC_DNS"
  sh "$WEBUI" diagnostic-dns "$1" "$2" >/dev/null 2>&1 &
}
diagnostic_dns_state(){
  [ -r "$DIAGNOSTIC_TARGET" ] || { echo idle; return; }
  state="$(cat "$DIAGNOSTIC_DNS_STATE" 2>/dev/null)"
  case "$state" in starting|capturing|finished|capture-error|tools-missing|capture-busy) echo "$state" ;; *) echo unavailable ;; esac
}
diagnostic_dns_text(){
  [ -r "$DIAGNOSTIC_TARGET" ] && [ -r "$DIAGNOSTIC_DNS" ] || return 0
  read -r dns_target dns_checked < "$DIAGNOSTIC_TARGET" || return 0
  case "$dns_checked" in ''|*[!0-9]*) return 0 ;; esac
  dns_age=$(( $(date +%s) - dns_checked ))
  [ "$dns_age" -ge 0 ] && [ "$dns_age" -le 120 ] || return 0
  ${AWK:-awk} -v target="$dns_target" -v started="$dns_checked" '$2==target && $1+0>=started {if(++n<=400)print}' "$DIAGNOSTIC_DNS"
}
valid_diagnostic_ip(){
  printf '%s\n' "$1" | ${AWK:-awk} -F. 'NF!=4 {exit 1} {for(i=1;i<=4;i++) if($i !~ /^[0-9]+$/ || length($i)>3 || $i+0>255) exit 1}'
}
diagnostic_text(){
  [ -r "$DIAGNOSTIC_TARGET" ] || return 0
  read -r target checked < "$DIAGNOSTIC_TARGET" || return 0
  valid_diagnostic_ip "$target" || return 0
  case "$checked" in ''|*[!0-9]*) return 0 ;; esac
  age=$(( $(date +%s) - checked ))
  [ "$age" -ge 0 ] && [ "$age" -le 120 ] || return 0
  [ -n "$CT" ] || { echo 'ERROR: conntrack unavailable'; return; }
  # Never publish raw conntrack output or packet payloads.
  ($CT -L -f ipv4 2>/dev/null || printf "DIAGNOSTIC_ERROR\n") | ${AWK:-awk} -v target="$target" '
    /^DIAGNOSTIC_ERROR$/ {failed=1;next}
    /^(tcp|udp|icmp)/ {
      src="";dst="";port="-";bytes=0;counted=0;state="-";
      for(i=1;i<=NF;i++) {
        if($i~/^src=/ && src==""){src=$i;sub(/^src=/,"",src)}
        if($i~/^dst=/ && dst==""){dst=$i;sub(/^dst=/,"",dst)}
        if($i~/^dport=/ && port=="-"){port=$i;sub(/^dport=/,"",port)}
        if($i~/^bytes=[0-9]+$/){b=$i;sub(/^bytes=/,"",b);bytes+=b;counted=1}
        if($i~/^(SYN_SENT|SYN_RECV|ESTABLISHED|FIN_WAIT|CLOSE_WAIT|TIME_WAIT|CLOSE|LAST_ACK|LISTEN)$/ || $i=="[UNREPLIED]")state=$i;
      }
      if(src!=target)next;
      if(dst !~ /^[0-9.]+$/ || port !~ /^([0-9]+|-)$/)next;
      count++;
      if(count<=2000)printf "%s %s %s %s %s %s\n",$1,src,dst,port,state,(counted?sprintf("%.0f",bytes):"-");
    }
    END{if(failed)print "ERROR: conntrack failed";if(count>2000)print "TRUNCATED " count;}'
}
# Live flows with a readable status per destination. Status priority:
#   router        traffic of the router itself (LAN/WAN/VPN tunnel address)
#   fixed-device  source routed completely by a VPN Director rule
#   fixed-route   destination in VPN Director or another VPN Routing policy
#   excluded-range destination in the exclusion IPSet
#   local         private destination (router WebUI, NAS, ...)
#   waiting       ready for VPN, waits until the running stream ends
#   final / candidate / watch
live_flows_text(){
  [ -n "$CT" ] || { echo "conntrack not found"; return; }
  ports="$(cfg_get PORTS)"; [ -z "$ports" ] && ports="80,443"
  ipset="$(cfg_get IPSET_NAME)"; [ -z "$ipset" ] && ipset="DVR-StreamsVPNSW-v4"
  cand="${ipset}_cand"; exnet="${ipset}_exclude"; waitset="${ipset}_wait"
  fixdst="${ipset}_fixed"; fixsrc="${ipset}_fixsrc"
  devices=""; uplinks=""
  if [ -n "$IPBIN" ]; then
    devices="$("$IPBIN" -4 -o addr show 2>/dev/null | "${AWK:-awk}" '
      {dev=$2; sub(/@.*/,"",dev); if(dev !~ /^[A-Za-z0-9_.-]+$/) next
       for(i=1;i<NF;i++) if($i=="inet"){split($(i+1),a,"/"); printf "%s=%s ", dev,a[1]}}')"
    uplinks="$("$IPBIN" -4 route show table main 2>/dev/null | "${AWK:-awk}" '
      $1=="default"{for(i=1;i<NF;i++) if($i=="dev" && $(i+1)~/^(eth|ppp|vlan|usb|wan|wwan)[0-9.]+$/) printf "%s ",$(i+1)}')"
  fi
  printf '%s\n' "Bytes Source Destination Port Cand Final Hint Route Proto Sport"
  # Compare the reply destination with local addresses. Marks and list membership
  # cannot establish the path of a connection created before a policy change.
  $CT -L 2>/dev/null | "${AWK:-awk}" -v ports="$ports" -v devices="$devices" -v uplinks="$uplinks" '
    BEGIN{
      m=split(ports,p,","); for(i=1;i<=m;i++) portok[p[i]]=1
      m=split(uplinks,p," "); for(i=1;i<=m;i++) wan[p[i]]=1
      m=split(devices,p," ")
      for(i=1;i<=m;i++){
        split(p[i],pair,"="); dev=pair[1]; addr=pair[2]
        label=dev~/^((tun|tap)1[1-5]|wgc[1-5])$/?"vpn:" dev:((dev in wan)?"wan:" dev:"unknown")
        if((addr in path) && path[addr]!=label)
          label=(label~/^vpn:/ && path[addr]~/^vpn:/)?"vpn:shared":"unknown"
        path[addr]=label
      }
    }
    /^(tcp|udp) / && /bytes=/ {
      src=dst=dport=reply=""; sport="-"; bytes=0
      for(i=1;i<=NF;i++){
        split($i,v,"=")
        if(v[1]=="src" && !length(src)) src=v[2]
        if(v[1]=="dst"){if(!length(dst)) dst=v[2]; else reply=v[2]}
        if(v[1]=="sport" && sport=="-") sport=v[2]
        if(v[1]=="dport" && !length(dport)) dport=v[2]
        if(v[1]=="bytes") bytes+=v[2]
      }
      if(src !~ /^[0-9.]+$/ || dst !~ /^[0-9.]+$/ || !(dport in portok)) next
      route="unknown"
      if(src in path) route="router"
      else if($0 !~ /UNREPLIED/ && (reply in path) && !(dst in path)) route=path[reply]
      printf "%012.0f %s %s %s %s %s %s\n",bytes,src,dst,dport,route,$1,sport
    }
  ' | sort -rn | head -30 | while read -r bytes src dst dport route proto sport; do
    candmark=no; finalmark=no; hint=watch
    if [ -n "$IPSET" ]; then
      $IPSET test "$cand" "$dst" >/dev/null 2>&1 && candmark=yes
      $IPSET test "$ipset" "$dst" >/dev/null 2>&1 && { finalmark=yes; hint=final; }
      [ "$candmark" = yes ] && [ "$finalmark" = no ] && hint=candidate
      $IPSET test "$waitset" "$dst" >/dev/null 2>&1 && [ "$finalmark" = no ] && hint=waiting
    fi
    case "$dst" in 10.*|192.168.*|127.*|169.254.*) hint=local ;;
      172.*) second="${dst#172.}"; second="${second%%.*}"; [ "$second" -ge 16 ] 2>/dev/null && [ "$second" -le 31 ] 2>/dev/null && hint=local ;;
    esac
    if [ -n "$IPSET" ]; then
      $IPSET test "$exnet" "$dst" >/dev/null 2>&1 && hint=excluded-range
      fixed=no
      $IPSET test "$fixdst" "$dst" >/dev/null 2>&1 && fixed=yes
      if [ "$fixed" = no ] && [ -s "$FIXED_SETS_FILE" ]; then
        while IFS= read -r fixed_set; do
          [ -n "$fixed_set" ] && $IPSET test "$fixed_set" "$dst" >/dev/null 2>&1 && { fixed=yes; break; }
        done < "$FIXED_SETS_FILE"
      fi
      [ "$fixed" = yes ] && hint=fixed-route
      $IPSET test "$fixsrc" "$src" >/dev/null 2>&1 && hint=fixed-device
    fi
    if [ "$route" = router ]; then hint=router; route=unknown; fi
    printf "%-12s %-15s %-15s %-5s %-5s %-5s %s %s %s %s\n" "$bytes" "$src" "$dst" "$dport" "$candmark" "$finalmark" "$hint" "$route" "$proto" "$sport"
  done
}

# Reverse DNS (PTR) via the router's own resolver, at most 2 seconds.
# Understands both BusyBox output styles ("name = host." and
# "Address 1: <ip> <host>").
ptr_lookup(){
  [ -n "$NSLOOKUP" ] || return 0
  if [ -n "$TIMEOUT_BIN" ]; then
    case "$("$TIMEOUT_BIN" --help 2>&1)" in *'-t SECS'*|*'[-t '*) ptr_out="$("$TIMEOUT_BIN" -t 2 "$NSLOOKUP" "$1" 127.0.0.1 2>/dev/null)" || ptr_out="" ;;
      *) ptr_out="$("$TIMEOUT_BIN" 2 "$NSLOOKUP" "$1" 127.0.0.1 2>/dev/null)" || ptr_out="" ;; esac
  else
    ptr_out="$("$NSLOOKUP" "$1" 127.0.0.1 2>/dev/null)" || ptr_out=""
  fi
  printf '%s\n' "$ptr_out" | ${AWK:-awk} -v ip="$1" '
    /name = / {n=$NF; sub(/\.$/,"",n); print tolower(n); exit}
    $1=="Address" && $3==ip && NF>=4 {print tolower($4); exit}' | ${SED:-sed} 's/[^a-z0-9.-]//g'
}

# JSON object {"ip":{"n":"name","k":"dns|host|ptr"}} for the given IPs.
# Sources, best first: a DNS answer a LAN device actually received
# (diagnostic capture), IP Catcher's own domain cache, the hostname the IP
# was learned with (ipset comment) and finally cached or new PTR lookups
# (a few per publish, so the WebUI stays fast).
destination_names_json(){
  names_ips="$1"; names_comments="$2"
  mkdir -p /tmp/vpn_ipcatcher 2>/dev/null
  # Asuswrt-Merlin's BusyBox has no mktemp; every WebUI call is its own
  # process, so $$ plus a sequence number is unique here.
  names_seq=0
  while :; do
    names_seq=$((names_seq+1))
    names_work="/tmp/vpn_ipcatcher/names.$$.$names_seq"
    mkdir "$names_work" 2>/dev/null && break
    [ "$names_seq" -lt 20 ] || { printf '{}'; return 0; }
  done
  printf '%s\n' $names_ips | ${AWK:-awk} '/^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && !seen[$0]++' > "$names_work/ips"
  : > "$names_work/known"
  [ -r "$DIAGNOSTIC_DNS" ] && ${AWK:-awk} 'NF>=4 && $4 ~ /^[0-9.]+$/ {print $4, "dns", tolower($3)}' "$DIAGNOSTIC_DNS" >> "$names_work/known" 2>/dev/null
  [ -r "$DNS_NAMES_FILE" ] && ${AWK:-awk} -v now="$(date +%s)" '$2 ~ /^[0-9]+$/ && now-$2>=0 && now-$2<7200 && NF>=3 {print $1, "dns", $3}' "$DNS_NAMES_FILE" >> "$names_work/known" 2>/dev/null
  [ -r "$DOM2IP_CACHE" ] && ${AWK:-awk} '$2 ~ /^[0-9]+$/ {for(i=3;i<=NF;i++) print $i, "dns", $1}' "$DOM2IP_CACHE" >> "$names_work/known" 2>/dev/null
  printf '%s\n' "$names_comments" | ${AWK:-awk} '
    match($0, /^[0-9.]+ /) && match($0, /src=[a-z0-9.-]+\.[a-z][a-z0-9-]+[;"]/) {
      split($0, f, " "); v=substr($0, RSTART+4, RLENGTH-5)
      if (v !~ /^flow-/ && v !~ /^(after-idle|promoted|wromoted)/) print f[1], "host", v
    }' >> "$names_work/known"
  now="$(date +%s)"
  [ -r "$PTR_CACHE" ] && ${AWK:-awk} -v now="$now" -v ttl="$PTR_TTL" '$2 ~ /^[0-9]+$/ && now-$2>=0 && now-$2<ttl && NF>=3 {print $1, "ptr", $3}' "$PTR_CACHE" >> "$names_work/known" 2>/dev/null
  lookups=0
  while read -r name_ip; do
    ${AWK:-awk} -v ip="$name_ip" '$1==ip {f=1; exit} END{exit f?0:1}' "$names_work/known" && continue
    [ "$lookups" -lt "$PTR_LOOKUPS_PER_PUBLISH" ] || continue
    lookups=$((lookups+1))
    ptr_name="$(ptr_lookup "$name_ip")" || ptr_name=""
    mkdir -p /tmp/vpn_ipcatcher 2>/dev/null
    printf '%s %s %s\n' "$name_ip" "$now" "${ptr_name:--}" >> "$PTR_CACHE"
    printf '%s ptr %s\n' "$name_ip" "${ptr_name:--}" >> "$names_work/known"
  done < "$names_work/ips"
  ${AWK:-awk} -v want="$names_work/ips" '
    BEGIN { while ((getline line < want) > 0) wanted[line] = 1; rank["dns"]=1; rank["host"]=2; rank["ptr"]=3 }
    ($1 in wanted) && $3 != "-" && $3 ~ /^[A-Za-z0-9.-]+$/ {
      if (!($1 in best) || rank[$2] <= rank[kind[$1]]) { best[$1] = $3; kind[$1] = $2 }
    }
    END {
      printf "{"; n = 0
      for (ip in best) { printf "%s\"%s\":{\"n\":\"%s\",\"k\":\"%s\"}", (n++ ? "," : ""), ip, best[ip], kind[ip] }
      printf "}"
    }' "$names_work/known"
  rm -rf "$names_work"
}

# Summary of fixed routes as maintained by the engine (VPN Director and
# other VPN Routing policies), for the WebUI overview.
fixed_routes_json(){
  ipset="$(cfg_get IPSET_NAME)"; [ -z "$ipset" ] && ipset="DVR-StreamsVPNSW-v4"
  dst_count="$(ipset_count "${ipset}_fixed")" || dst_count=0
  src_count="$(ipset_count "${ipset}_fixsrc")" || src_count=0
  dst_list=""; src_list=""; policies=""; domain_count=0
  if [ -n "$IPSET" ]; then
    dst_list="$($IPSET list "${ipset}_fixed" 2>/dev/null | ${AWK:-awk} '/^Members:/{m=1;next} m && $1 ~ /^[0-9]/ {printf "%s%s", (n++?" ":""), $1}')" || dst_list=""
    src_list="$($IPSET list "${ipset}_fixsrc" 2>/dev/null | ${AWK:-awk} '/^Members:/{m=1;next} m && $1 ~ /^[0-9]/ {printf "%s%s", (n++?" ":""), $1}')" || src_list=""
  fi
  if [ -s "$FIXED_SETS_FILE" ]; then
    policies="$(${AWK:-awk} '{sub(/^DVR-/,""); sub(/-v4$/,""); printf "%s%s", (n++?" ":""), $0}' "$FIXED_SETS_FILE")" || policies=""
  fi
  if [ -f "$FIXED_DOMAINS_FILE" ]; then
    domain_count="$(wc -l < "$FIXED_DOMAINS_FILE" | tr -d ' ')" || domain_count=0
  fi
  printf '{"destinations":"%s","devices":"%s","destination_list":"%s","device_list":"%s","policies":"%s","domains":"%s"}' \
    "${dst_count:-0}" "${src_count:-0}" "$(printf '%s' "$dst_list" | json_escape)" "$(printf '%s' "$src_list" | json_escape)" \
    "$(printf '%s' "$policies" | json_escape)" "${domain_count:-0}"
}

json_array_words(){
  words="$1"; first=1; printf '['
  for word in $words; do
    [ "$first" = "1" ] || printf ','
    printf '"%s"' "$(printf '%s' "$word" | json_escape)"
    first=0
  done
  printf ']'
}
config_revision(){
  [ -f "$CONF" ] || { echo "none"; return; }
  checksum_bin="$(find_bin /opt/bin/cksum /usr/bin/cksum /bin/cksum)"
  if [ -n "$checksum_bin" ]; then
    "$checksum_bin" "$CONF" 2>/dev/null | ${AWK:-awk} '{print $1 ":" $2}'
  else
    wc -c < "$CONF" 2>/dev/null | tr -d ' '
  fi
}
publish_lock_acquire(){
  # The lock directory is created atomically; the PID file follows immediately.
  # A crashed process can leave an empty directory. Never rm -rf an active lock.
  if ! mkdir "$PUBLISH_LOCK" 2>/dev/null; then
    [ -d "$PUBLISH_LOCK" ] && [ ! -L "$PUBLISH_LOCK" ] || {
      log "Statuspublicatie: lockpad is geen gewone directory: $PUBLISH_LOCK"
      return 1
    }
    lockpid="$(cat "$PUBLISH_LOCK/pid" 2>/dev/null)" || lockpid=''
    case "$lockpid" in
      ''|*[!0-9]*)
        # A newly-created lock may not contain its PID yet. Check directory age.
        lockmtime="$(stat -c %Y "$PUBLISH_LOCK" 2>/dev/null)" || lockmtime=''
        locknow="$(date +%s 2>/dev/null)" || locknow=''
        case "$lockmtime:$locknow" in
          *[!0-9:]*|:*) sleep 2 ;;
          *)
            lockage=$((locknow - lockmtime))
            if [ "$lockage" -lt 3 ]; then return 75; fi
            ;;
        esac
        # Verify again after the grace period, without removing an active owner.
        lockpid="$(cat "$PUBLISH_LOCK/pid" 2>/dev/null)" || lockpid=''
        ;;
    esac
    if [ -n "$lockpid" ]; then
      case "$lockpid" in *[!0-9]*) : ;; *)
        kill -0 "$lockpid" 2>/dev/null && return 75
        ;;
      esac
    fi
    # If another process repaired/replaced the lock, leave it alone.
    [ "$(cat "$PUBLISH_LOCK/pid" 2>/dev/null)" = "$lockpid" ] || return 75
    if [ -e "$PUBLISH_LOCK/pid" ]; then
      [ -f "$PUBLISH_LOCK/pid" ] && [ ! -L "$PUBLISH_LOCK/pid" ] || return 1
      rm -f "$PUBLISH_LOCK/pid" 2>/dev/null || return 1
    fi
    if ! rmdir "$PUBLISH_LOCK" 2>/dev/null; then
      log "Statuspublicatie: lock niet leeg; niet verwijderd."
      return 75
    fi
    log "Statuspublicatie: achtergebleven lock veilig opgeruimd."
    mkdir "$PUBLISH_LOCK" 2>/dev/null || return 75
  fi
  if ! (umask 077; printf '%s\n' "$$" > "$PUBLISH_LOCK/pid") 2>/dev/null; then
    rmdir "$PUBLISH_LOCK" 2>/dev/null || true
    log "Statuspublicatie: kon eigen lock PID niet schrijven."
    return 1
  fi
  return 0
}
publish_lock_release(){
  [ "$(cat "$PUBLISH_LOCK/pid" 2>/dev/null)" = "$$" ] || return 1
  rm -f "$PUBLISH_LOCK/pid" 2>/dev/null || return 1
  rmdir "$PUBLISH_LOCK" 2>/dev/null
}
publish_presets(){
  [ -f "$PRESET_LIB" ] || return 1
  [ -f "$PRESET_JSON" ] && [ "$PRESET_JSON" -nt "$PRESET_LIB" ] && return 0
  type preset_write_json >/dev/null 2>&1 || . "$PRESET_LIB"
  preset_write_json "$PRESET_JSON"
}

# A busy publisher (previous run still building) is normal under load: log it
# at most every PUBLISH_SKIP_REPEAT seconds, with how often it happened.
PUBLISH_SKIP_STATE="/tmp/vpn_ipcatcher_webui_publish.skipped"
PUBLISH_SKIP_REPEAT=1800
note_publish_skipped(){
  skip_now="$(date +%s 2>/dev/null || echo 0)"
  skip_since=0; skip_count=0
  [ -r "$PUBLISH_SKIP_STATE" ] && read -r skip_since skip_count < "$PUBLISH_SKIP_STATE"
  case "$skip_since:$skip_count" in *[!0-9:]*|:*|*:) skip_since=0; skip_count=0 ;; esac
  skip_count=$((skip_count+1))
  if [ "$skip_since" = 0 ] || [ "$skip_now" -lt "$skip_since" ] || [ $((skip_now - skip_since)) -ge "$PUBLISH_SKIP_REPEAT" ]; then
    log "Statuspublicatie overgeslagen: lock bezet of herstel mislukt (${skip_count}x sinds vorige melding)."
    skip_since="$skip_now"; skip_count=0
  fi
  printf '%s %s\n' "$skip_since" "$skip_count" > "$PUBLISH_SKIP_STATE" 2>/dev/null
}
health_text(){
  health_state_file=/tmp/vpn_ipcatcher_health.state
  [ -r "$health_state_file" ] || return 0
  read -r _h_last h_state h_streak _h_since _h_rep < "$health_state_file"
  case "$h_state:$h_streak" in ok:*|*:0|*:1|:*) return 0 ;; esac
  case "$h_state" in
    wan) echo 'Internet (WAN) lijkt onbereikbaar.' ;;
    dns) echo 'DNS op de router geeft geen antwoord.' ;;
    vpn) echo 'De gekozen VPN-route is niet bruikbaar.' ;;
    opt) echo 'Entware/USB (/opt) of tcpdump ontbreekt.' ;;
  esac
}

publish_status(){
  publish_lock_acquire || { note_publish_skipped; return 75; }
  ensure_engine >/dev/null 2>&1
  [ -f "$CONF" ] || "$ENGINE" show-config >/dev/null 2>&1

  # Use the validated engine defaults too, even for a minimal first-install config.
  EFFECTIVE_CONFIG="$("$ENGINE" effective-config 2>/dev/null)" || EFFECTIVE_CONFIG=''
  IPSET_NAME="$(cfg_get IPSET_NAME)"; [ -z "$IPSET_NAME" ] && IPSET_NAME="DVR-StreamsVPNSW-v4"
  CAND_SET="${IPSET_NAME}_cand"
  WAIT_SET="${IPSET_NAME}_wait"
  EXCLUDE_NET_SET="${IPSET_NAME}_exclude"
  if is_running; then engine="running"; engine_pid="$(cat "$LOCK" 2>/dev/null)"; else engine="stopped"; engine_pid="-"; fi
  td_count="0"
  if [ -n "$PSBIN" ]; then td_count="$($PSBIN 2>/dev/null | ${AWK:-awk} '/tcpdump/ && / -A / && / -l / && $0 !~ /awk/ {c++} END{print c+0}')"; fi
  cand_count="$(ipset_count "$CAND_SET")" || cand_count="?"
  wait_count="$(ipset_count "$WAIT_SET")" || wait_count="?"
  final_state=ok
  if [ -f /tmp/vpn_ipcatcher/routing.ok.failure ]; then final_state=route; fi
  if ! final_count="$(ipset_count "$IPSET_NAME")"; then
    final_state=unavailable
    final_count="?"
  fi
  last_update="$(${DATEBIN:-date} '+%F %T' 2>/dev/null)"

  # Build the Status tab from the same snapshot, without a potentially blocking engine call.
  status_text="$(
    printf 'Service\n  %-20s %s\n  %-20s %s\n  %-20s %s\n' \
      Engine "$engine" 'Engine PID' "$engine_pid" Capture "$td_count"
    printf 'Config\n  %-20s %s\n  %-20s %s\n' IPSet "$IPSET_NAME" Interfaces "$(cfg_get INTERFACES)"
    printf 'Activity\n  %-20s %s\n  %-20s %s\n  %-20s %s\n' \
      'Candidate IPs' "$cand_count" 'Deferred IPs' "$wait_count" 'Final IPs' "$final_count"
  )"
  status_text="$(printf '%s' "$status_text" | json_escape)"
  if [ -f "$LOGFILE" ]; then
    log_text="$(${TAIL:-tail} -n 120 "$LOGFILE" 2>/dev/null | json_escape)"
  else
    log_text="$(echo 'Nog geen logbestand.' | json_escape)"
  fi
  cand_raw="$(ipset_text "$CAND_SET" 120)"
  wait_raw="$(ipset_text "$WAIT_SET" 120)"
  final_raw="$(ipset_text "$IPSET_NAME" 120)"
  flows_raw="$(live_flows_text)"
  cand_text="$(printf '%s\n' "$cand_raw" | json_escape)"
  wait_text="$(printf '%s\n' "$wait_raw" | json_escape)"
  final_text="$(printf '%s\n' "$final_raw" | json_escape)"
  flows_text="$(printf '%s\n' "$flows_raw" | json_escape)"
  names_members="$(printf '%s\n%s\n%s\n' "$cand_raw" "$wait_raw" "$final_raw" | ${AWK:-awk} '$1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/')"
  names_ips="$(printf '%s\n' "$flows_raw" | ${AWK:-awk} 'NR>1 {print $3}') $(printf '%s\n' "$names_members" | ${AWK:-awk} '{print $1}')"
  destination_names="$(destination_names_json "$names_ips" "$names_members")" || destination_names='{}'
  [ -n "$destination_names" ] || destination_names='{}'
  diagnostic_output="$(diagnostic_text | json_escape)"
  diagnostic_device=''; diagnostic_phase=idle
  if [ -r "$DIAGNOSTIC_TARGET" ]; then
    read -r diagnostic_device diagnostic_started < "$DIAGNOSTIC_TARGET" || true
    if valid_diagnostic_ip "$diagnostic_device"; then
      case "$diagnostic_started" in ''|*[!0-9]*) diagnostic_phase=error ;; *)
        diagnostic_age=$(( $(date +%s) - diagnostic_started ))
        if [ "$diagnostic_age" -ge 0 ] && [ "$diagnostic_age" -le 120 ]; then diagnostic_phase=active; else diagnostic_phase=expired; fi ;;
      esac
    else diagnostic_device=''; diagnostic_phase=error; fi
  fi
  case "$diagnostic_output" in *ERROR:*) diagnostic_phase=error ;; esac
  exclude_net_count="$(ipset_count "$EXCLUDE_NET_SET")" || exclude_net_count="?"
  exclude_net_text="$(ipset_text "$EXCLUDE_NET_SET" 160 | json_escape)"

  resolved_file="/tmp/vpn_ipcatcher/exclude_ips"
  if [ -s "$resolved_file" ]; then
    resolved_text="$(${TAIL:-tail} -n 120 "$resolved_file" 2>/dev/null | json_escape)"
    resolved_count="$(wc -l < "$resolved_file" 2>/dev/null | tr -d ' ')"
  else
    resolved_text="$(echo 'Geen resolved exclude-cache.' | json_escape)"
    resolved_count="0"
  fi

  publish_presets >/dev/null 2>&1
  protected_ips="${VPNIPC_SYSTEM_EXCLUDE_IPS:-1.1.1.1 1.0.0.1 9.9.9.9 149.112.112.112 8.8.8.8 8.8.4.4 208.67.222.222 208.67.220.220}"
  revision="$(config_revision)"
  last_action_nonce=""; last_action_name=""; last_action_status=""; last_action_message=""
  if [ -f "$ACTION_STATUS" ]; then
    last_action_nonce="$(sed -n '1p' "$ACTION_STATUS" 2>/dev/null)"
    last_action_name="$(sed -n '2p' "$ACTION_STATUS" 2>/dev/null)"
    last_action_status="$(sed -n '3p' "$ACTION_STATUS" 2>/dev/null)"
    last_action_message="$(sed -n '4p' "$ACTION_STATUS" 2>/dev/null)"
  fi
  tmp_json="${STATUS_JSON}.$$"
  vpn_connection="$(sed -n '2p' "$ADDON_DIR/routing-selection" 2>/dev/null || true)"
  case "$vpn_connection" in ovpnc[1-5]|wgc[1-5]) ;; *) vpn_connection='' ;; esac
  if ! cat > "$tmp_json" <<JSON
{
  "version":"2.10.9",
  "vpn_connection":"$vpn_connection",
  "amtmupdate_enabled":"$([ -f "$ADDON_DIR/amtmupdate.enabled" ] && echo yes || echo no)",
  "dvr_policies":"$("$ADDON_DIR/vpn_ipcatcher_routing.sh" policies 2>/dev/null | json_escape)",
  "last_update":"$last_update",
  "engine":"$engine",
  "engine_pid":"$engine_pid",
  "prereq_problem":"$(cut -d' ' -f2- /tmp/vpn_ipcatcher.prereq 2>/dev/null | json_escape)",
  "health_problem":"$(health_text | json_escape)",
  "final_saved_count":"$(awk 'NR>1 && NF==3 {c++} END{print c+0}' "$ADDON_DIR/final_ipset.save" 2>/dev/null || echo 0)",
  "tcpdump_count":"$td_count",
  "candidate_count":"$cand_count",
  "waiting_count":"$wait_count",
  "waiting_text":"$wait_text",
  "final_count":"$final_count",
  "final_state":"$final_state",
  "resolved_count":"$resolved_count",
  "exclude_net_count":"$exclude_net_count",
  "exclude_net_set":"$(printf '%s' "$EXCLUDE_NET_SET" | json_escape)",
  "ipset_name":"$(printf '%s' "$IPSET_NAME" | json_escape)",
  "candidate_set":"$(printf '%s' "$CAND_SET" | json_escape)",
  "config_revision":"$revision",
  "last_action_nonce":"$(printf '%s' "$last_action_nonce" | json_escape)",
  "last_action_name":"$(printf '%s' "$last_action_name" | json_escape)",
  "last_action_status":"$(printf '%s' "$last_action_status" | json_escape)",
  "last_action_message":"$(printf '%s' "$last_action_message" | json_escape)",
  "protected_ips":$(json_array_words "$protected_ips"),
  "fixed_routes":$(fixed_routes_json),
  "destination_names":$destination_names,
  "config":{
    "INTERFACES":"$(cfg_get INTERFACES | json_escape)",
    "IPSET_NAME":"$(cfg_get IPSET_NAME | json_escape)",
    "PORTS":"$(cfg_get PORTS | json_escape)",
    "PROMOTE_MODE":"$(cfg_get PROMOTE_MODE | json_escape)",
    "PROMOTE_EVERY":"$(cfg_get PROMOTE_EVERY | json_escape)",
    "MIN_AGE":"$(cfg_get MIN_AGE | json_escape)",
    "MIN_BYTES":"$(cfg_get MIN_BYTES | json_escape)",
    "CANDIDATE_TIMEOUT":"$(cfg_get CANDIDATE_TIMEOUT | json_escape)",
    "FINAL_TIMEOUT":"$(cfg_get FINAL_TIMEOUT | json_escape)",
    "STREAM_FLOW_SCAN":"$(cfg_get STREAM_FLOW_SCAN | json_escape)",
    "SOURCE_IPS":"$(cfg_get SOURCE_IPS | json_escape)",
    "STREAM_SCAN_EVERY":"$(cfg_get STREAM_SCAN_EVERY | json_escape)",
    "STREAM_MIN_BYTES":"$(cfg_get STREAM_MIN_BYTES | json_escape)",
    "STREAM_MIN_DELTA":"$(cfg_get STREAM_MIN_DELTA | json_escape)",
    "STREAM_REQUIRE_GROWTH":"$(cfg_get STREAM_REQUIRE_GROWTH | json_escape)",
    "STREAM_FLOW_TARGET":"$(cfg_get STREAM_FLOW_TARGET | json_escape)",
    "EXCLUDE_DOMAINS":"$(cfg_get EXCLUDE_DOMAINS | json_escape)",
    "EXCLUDE_IPS":"$(cfg_get EXCLUDE_IPS | json_escape)",
    "EXCLUDE_NETS":"$(cfg_get EXCLUDE_NETS | json_escape)",
    "EXCLUDE_RESOLVE_CACHE":"$(cfg_get EXCLUDE_RESOLVE_CACHE | json_escape)",
    "EXCLUDE_RESOLVE_EVERY":"$(cfg_get EXCLUDE_RESOLVE_EVERY | json_escape)",
    "REVERSE_DNS_CHECK":"$(cfg_get REVERSE_DNS_CHECK | json_escape)",
    "CAPTURE_GENERIC_HOSTNAMES":"$(cfg_get CAPTURE_GENERIC_HOSTNAMES | json_escape)",
    "ALLOW_EXTERNAL_DNS":"$(cfg_get ALLOW_EXTERNAL_DNS | json_escape)",
    "EXTERNAL_DNS_SERVER":"$(cfg_get EXTERNAL_DNS_SERVER | json_escape)",
    "RETRY_DELAY":"$(cfg_get RETRY_DELAY | json_escape)",
    "MAX_RETRY_DELAY":"$(cfg_get MAX_RETRY_DELAY | json_escape)"
  },
  "status_text":"$status_text",
  "log_text":"$log_text",
  "candidate_text":"$cand_text",
  "final_text":"$final_text",
  "flows_text":"$flows_text",
  "diagnostic_text":"$diagnostic_output",
  "diagnostic_dns_text":"$(diagnostic_dns_text | json_escape)",
  "diagnostic_dns_state":"$(diagnostic_dns_state)",
  "diagnostic_target":"$diagnostic_device",
  "diagnostic_status":"$diagnostic_phase",
  "resolved_text":"$resolved_text",
  "exclude_net_text":"$exclude_net_text"
}
JSON
  then
    log "Statuspublicatie mislukt: JSON kon niet worden geschreven."
    rm -f "$tmp_json" 2>/dev/null
    unset EFFECTIVE_CONFIG
    publish_lock_release
    return 1
  fi
  if [ ! -s "$tmp_json" ]; then
    log "Statuspublicatie mislukt: leeg statusbestand."
    rm -f "$tmp_json" 2>/dev/null
    unset EFFECTIVE_CONFIG
    publish_lock_release
    return 1
  fi
  # jq is part of the validated installer dependencies; avoid publishing broken JSON.
  jq_bin="$(find_bin /opt/bin/jq /usr/bin/jq /bin/jq)"
  if [ -n "$jq_bin" ] && ! "$jq_bin" -e . "$tmp_json" >/dev/null 2>&1; then
    log "Statuspublicatie mislukt: ongeldige JSON, oud bestand behouden."
    rm -f "$tmp_json" 2>/dev/null
    unset EFFECTIVE_CONFIG
    publish_lock_release
    return 1
  fi
  if ! mv -f "$tmp_json" "$STATUS_JSON"; then
    log "Statuspublicatie mislukt: statusbestand kon niet atomair worden geplaatst."
    rm -f "$tmp_json" 2>/dev/null
    unset EFFECTIVE_CONFIG
    publish_lock_release
    return 1
  fi
  chmod 644 "$STATUS_JSON" 2>/dev/null
  unset EFFECTIVE_CONFIG
  publish_lock_release || { log "Statuspublicatie geslaagd maar eigen lock kon niet worden vrijgegeven."; return 1; }
  return 0
}

# Put our tab into the Addons menu and make sure the WebUI serves it.
menu_apply(){
  page="$1"; bak="$2"
  # Remove only our old lines and insert the current one in a single pass.
  # Write the result back INTO the existing file (cat >), never mv/sed -i:
  # those create a new file, and the bind mount on $MENU_TREE would keep
  # serving the old one, so the tab disappears after an update.
  tmpout="${TMP_MENU_TREE}.vpnnew.$$"
  awk -v page="$page" '
    BEGIN { inaddons=0; inserted=0 }
    /tabName: "vpn_ipcatcher"/ { next }
    /menuName:/ { inaddons=0 }
    /menuName: "Addons"/ { inaddons=1 }
    inaddons && inserted==0 && /tabName: "__INHERIT__"/ {
      print "{url: \"" page "\", tabName: \"vpn_ipcatcher\"},"
      inserted=1
    }
    { print }
    END { if (inserted==0) exit 2 }
  ' "$TMP_MENU_TREE" > "$tmpout"
  rc="$?"

  if [ "$rc" -ne 0 ]; then
    rm -f "$tmpout" 2>/dev/null
    say "[ERROR] Kon vpn_ipcatcher niet veilig invoegen in Addons-menu. Niets gewijzigd."
    log "Safe Addons insert failed; menu unchanged"
    return 5
  fi

  if ! cmp -s "$tmpout" "$TMP_MENU_TREE"; then
    cat "$tmpout" > "$TMP_MENU_TREE" || { cat "$bak" > "$TMP_MENU_TREE" 2>/dev/null; rm -f "$tmpout"; say "[ERROR] Menu schrijven mislukt; backup teruggezet."; return 5; }
  fi
  rm -f "$tmpout" 2>/dev/null
  chmod 664 "$TMP_MENU_TREE" 2>/dev/null

  # Bind-mount when absent. When present but serving other content (an older
  # file left behind by any addon that replaced /tmp/menuTree.js), remount it
  # onto the current file, as the Merlin Addons API advises.
  if ! mount | grep -q "on $MENU_TREE "; then
    mount -o bind "$TMP_MENU_TREE" "$MENU_TREE" 2>/dev/null || {
      say "[ERROR] Bind-mount naar $MENU_TREE mislukt."
      log "Bind mount failed"
      return 5
    }
  elif ! cmp -s "$TMP_MENU_TREE" "$MENU_TREE"; then
    umount "$MENU_TREE" 2>/dev/null
    mount -o bind "$TMP_MENU_TREE" "$MENU_TREE" 2>/dev/null || {
      say "[ERROR] Opnieuw bind-mounten naar $MENU_TREE mislukt."
      log "Bind remount failed"
      return 5
    }
    log "WebUI menu opnieuw gekoppeld (verouderde bind-mount)"
  fi
}

webui_menu_page(){
  sed -n 's/.*{url: "\(user[0-9][0-9]*\.asp\)", tabName: "vpn_ipcatcher"}.*/\1/p' "$1" 2>/dev/null | head -n 1
}

ensure_webui(){
  [ -s "$ASP_SRC" ] || return 0
  grep -q 'menuName: "Addons"' "$TMP_MENU_TREE" 2>/dev/null || return 0
  active_page="$(webui_menu_page "$MENU_TREE")"
  if [ -n "$active_page" ] && [ "$active_page" = "$(webui_menu_page "$TMP_MENU_TREE")" ] &&
      [ -s "/www/user/$active_page" ] &&
      grep -Fxq "$ADDON_NAME" "/www/user/${active_page%.asp}.title" 2>/dev/null; then
    return 0
  fi
  mount_webui
}

mount_webui() (
  PUBLISH_LOCK="/tmp/vpn_ipcatcher_webui_mount.lock"
  publish_lock_acquire || exit $?
  trap 'publish_lock_release' EXIT
  register_webui
)

register_webui(){
  # Also repair an old event block when upgrading through a pre-2.9 updater.
  if [ -f "$ADDON_DIR/install_vpn_ipcatcher.sh" ] && ! grep -q 'vipcD\*|vipcE' /jffs/scripts/service-event 2>/dev/null; then
    sh "$ADDON_DIR/install_vpn_ipcatcher.sh" hooks || return 1
  fi
  say(){ printf '%s\n' "$*"; }
  say "[vpn_ipcatcher] Veilige WebUI-mount starten..."

  [ -f /usr/sbin/helper.sh ] || { say "[ERROR] /usr/sbin/helper.sh niet gevonden. Stop."; log "helper.sh not found"; return 5; }
  # shellcheck disable=SC1091
  . /usr/sbin/helper.sh 2>/dev/null

  [ -f "$ASP_SRC" ] || { say "[ERROR] ASP-bron ontbreekt: $ASP_SRC"; log "ASP source missing: $ASP_SRC"; return 5; }

  # Veiligheidsregel: bestaande Addons-menuTree moet al bestaan.
  # We bouwen het Addons-menu NIET zelf opnieuw, want dat kan bestaande addons slopen.
  if [ ! -f "$TMP_MENU_TREE" ]; then
    say "[ERROR] $TMP_MENU_TREE bestaat niet."
    say "[INFO] Herstel eerst je bestaande Addons via services-start / addon startup force."
    log "Refusing mount: $TMP_MENU_TREE missing"
    return 5
  fi

  if ! grep -q 'menuName: "Addons"' "$TMP_MENU_TREE" 2>/dev/null; then
    say "[ERROR] Bestaand Addons-menu niet gevonden in $TMP_MENU_TREE."
    say "[INFO] Ik maak expres geen nieuw Addons-blok aan. Eerst bestaande addons herstellen."
    log "Refusing mount: Addons menu missing"
    return 5
  fi

  mkdir -p /www/user 2>/dev/null

  # Hergebruik bestaande pagina als vpn_ipcatcher al in menuTree staat.
  page="$(webui_menu_page "$TMP_MENU_TREE")"

  if [ -z "$page" ]; then
    if type am_get_webui_page >/dev/null 2>&1; then
      am_get_webui_page "$ASP_SRC" >/dev/null 2>&1
      page="$am_webui_page"
    elif type get_webui_page >/dev/null 2>&1; then
      page="$(get_webui_page 2>/dev/null)"
    fi
  fi

  [ -z "$page" ] && page="none"

  # Fallback wanneer de Merlin Addons API geen vrije userXX.asp teruggeeft.
  # Dit kan gebeuren wanneer de helper alleen de standaard user-slots controleert,
  # terwijl er nog wel ongebruikte hogere userXX.asp-slots bruikbaar zijn.
  if [ "$page" = "none" ]; then
    say "[WARN] Addons API gaf geen vrije pagina terug; veilige fallback zoekt bestaand/ongebruikt userXX.asp-slot."

    # 1) Hergebruik een oude/stale vpn_ipcatcher pagina als die bestaat.
    for i in 1 2 3 4 5 6 7 8 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32; do
      cand="user${i}.asp"
      if [ -f "/www/user/$cand" ] && grep -qi "vpn_ipcatcher" "/www/user/$cand" 2>/dev/null; then
        page="$cand"
        say "[INFO] Oude vpn_ipcatcher WebUI-pagina hergebruikt: $page"
        break
      fi
    done

    # 2) Kies een ongebruikt slot dat niet in de bestaande menuTree voorkomt.
    #    Voorkeur vanaf user9/user11 zodat we bestaande Merlin-addons niet raken.
    if [ "$page" = "none" ]; then
      for i in 9 10 11 12 13 14 15 16 17 18 19 20 21 22 23 24 25 26 27 28 29 30 31 32; do
        cand="user${i}.asp"
        [ -e "/www/user/$cand" ] && continue
        grep -q "{url: \"$cand\"" "$TMP_MENU_TREE" 2>/dev/null && continue
        page="$cand"
        say "[INFO] Ongebruikt WebUI-slot gekozen: $page"
        break
      done
    fi
  fi

  [ -z "$page" ] && page="none"
  [ "$page" = "none" ] && { say "[ERROR] Geen bruikbaar userXX.asp WebUI-slot gevonden."; log "No usable WebUI page slot"; return 5; }

  case "$page" in
    user*.asp) ;;
    *) say "[ERROR] Ongeldige WebUI-pagina ontvangen: $page"; log "Invalid WebUI page: $page"; return 5 ;;
  esac

  if [ -s "/www/user/$page" ] && ! grep -qi 'vpn_ipcatcher' "/www/user/$page"; then
    log "WebUI slot $page belongs to another addon"
    return 5
  fi
  cp -f "$ASP_SRC" "/www/user/$page" || { say "[ERROR] Kopiëren naar /www/user/$page mislukt."; return 5; }
  sed -i "s#__VPNIPC_PAGE__#$page#g" "/www/user/$page" 2>/dev/null
  echo "$ADDON_NAME" > "/www/user/$(echo "$page" | cut -f1 -d'.').title" 2>/dev/null
  chmod 644 "/www/user/$page" "/www/user/$(echo "$page" | cut -f1 -d'.').title" 2>/dev/null

  bak="/tmp/menuTree.js.bak_vpn_$(date +%Y%m%d_%H%M%S 2>/dev/null || echo now)"
  cp -f "$TMP_MENU_TREE" "$bak" 2>/dev/null
  say "[INFO] Backup gemaakt: $bak"
  # /tmp is RAM: keep only the three newest menu backups.
  ls -1 /tmp/menuTree.js.bak_vpn_* 2>/dev/null | sort -r | tail -n +4 | while IFS= read -r old_bak; do rm -f "$old_bak"; done

  menu_apply "$page" "$bak" || return 5

  [ "$(webui_menu_page "$MENU_TREE")" = "$page" ] || return 5
  say "[OK] vpn_ipcatcher veilig toegevoegd onder bestaande Addons via /user/$page"
  say "[OK] Controle: grep -n 'menuName: \"Addons\"\|vpn_ipcatcher' /tmp/menuTree.js"
  log "Mounted vpn_ipcatcher safely under Addons as /user/$page"
}

install_cron(){
  [ -n "$CRU" ] || return 0
  $CRU d "$CRON_ID" >/dev/null 2>&1
  $CRU a "$CRON_ID" "*/1 * * * * $ADDON_DIR/vpn_ipcatcher_webui.sh refresh" >/dev/null 2>&1
}

read_setting(){
  key="$1"
  if [ -f /usr/sbin/helper.sh ]; then
    . /usr/sbin/helper.sh 2>/dev/null
    if type am_settings_get >/dev/null 2>&1; then
      am_settings_get "$key" 2>/dev/null
      return
    fi
  fi
  ${AWK:-awk} -v k="$key" '$1==k {$1=""; sub(/^ /,""); print; exit}' /jffs/addons/custom_settings.txt 2>/dev/null
}
read_setting_combined(){
  key="$1"
  count="$(read_setting "${key}_chunks")"
  case "$count" in
    ''|*[!0-9]*) ;;
    0) read_setting "$key"; return ;;
    *)
      out=""; i=1
      while [ "$i" -le "$count" ]; do
        part="$(read_setting "${key}_${i}")"
        out="${out}${part}"
        i=$((i+1))
      done
      printf '%s' "$out"
      return
      ;;
  esac
  out=""; i=1; found_chunks=0
  while :; do
    part="$(read_setting "${key}_${i}")"
    [ -n "$part" ] || break
    out="${out}${part}"; found_chunks=1; i=$((i+1))
  done
  [ "$found_chunks" = "1" ] && { printf '%s' "$out"; return; }
  read_setting "$key"
}


write_setting(){
  key="$1"; val="$2"
  if [ -f /usr/sbin/helper.sh ]; then
    . /usr/sbin/helper.sh 2>/dev/null
    if type am_settings_set >/dev/null 2>&1; then
      am_settings_set "$key" "$val" 2>/dev/null
      return
    fi
  fi
}

save_config_from_settings(){
  rc=0
  for k in INTERFACES IPSET_NAME PORTS PROMOTE_MODE PROMOTE_EVERY MIN_AGE MIN_BYTES CANDIDATE_TIMEOUT FINAL_TIMEOUT STREAM_FLOW_SCAN SOURCE_IPS STREAM_SCAN_EVERY STREAM_MIN_BYTES STREAM_MIN_DELTA STREAM_REQUIRE_GROWTH STREAM_FLOW_TARGET EXCLUDE_DOMAINS EXCLUDE_IPS EXCLUDE_NETS EXCLUDE_RESOLVE_CACHE EXCLUDE_RESOLVE_EVERY REVERSE_DNS_CHECK CAPTURE_GENERIC_HOSTNAMES ALLOW_EXTERNAL_DNS EXTERNAL_DNS_SERVER RETRY_DELAY MAX_RETRY_DELAY; do
    v="$(read_setting_combined "vpnipc_cfg_$k")"
    set_cfg "$k" "$v" || rc=1
  done
  return "$rc"
}

record_action_status(){
  nonce="$1"; action="$2"; status="$3"; message="$4"
  tmp="${ACTION_STATUS}.$$"
  {
    printf '%s\n' "$nonce"
    printf '%s\n' "$action"
    printf '%s\n' "$status"
    printf '%s\n' "$message"
  } > "$tmp"
  mv -f "$tmp" "$ACTION_STATUS"
  chmod 600 "$ACTION_STATUS" 2>/dev/null
}

run_action(){
  ensure_engine || { log "Engine missing at $ENGINE"; return 1; }
  action="$1"; rc=0
  case "$action" in
    start) "$ENGINE" start || rc=$? ;;
    stop) "$ENGINE" stop || rc=$? ;;
    restart) "$ENGINE" restart || rc=$? ;;
    clean_excluded) "$ENGINE" clean-excluded || rc=$? ;;
    safe_excludes) "$ENGINE" safe-excludes || rc=$? ;;
    repair_excludes) "$ENGINE" repair-excludes || rc=$? ;;
    resolve_excludes) "$ENGINE" resolve-excludes || rc=$? ;;
    clear_log) : > "$LOGFILE" || rc=$? ;;
    auto_update_enable) "$ENGINE" auto-update enable || rc=$? ;;
    auto_update_disable) "$ENGINE" auto-update disable || rc=$? ;;
    check_update|install_update|force_update)
      case "$action" in check_update) update_mode=check-update ;; install_update) update_mode=update ;; force_update) update_mode=force-update ;; esac
      (umask 077; "$ADDON_DIR/vpn_ipcatcher_update.sh" "$update_mode" > "$MAINTENANCE_LOG" 2>&1) || rc=$?
      ;;
    save_config)
      if save_config_from_settings; then
        # Een gewijzigde domeinlijst moet meteen opnieuw worden opgelost.
        # De resolvercache mag niet wachten op EXCLUDE_RESOLVE_EVERY, anders
        # lijken nieuwe presets opgeslagen maar zijn hun IPs nog niet actief.
        "$ENGINE" resolve-excludes >/dev/null 2>&1 || rc=$?
        if [ "$rc" -eq 0 ]; then
          "$ENGINE" clean-excluded >/dev/null 2>&1 || log "Clean excluded returned non-zero after config save"
        fi
      else
        rc=1
        log "Config save failed; exclusion refresh skipped"
      fi
      ;;
    save_config_restart)
      if save_config_from_settings; then
        # Forceer direct een nieuwe forward-DNS cache voor alle exclude-domeinen.
        # De gevonden adressen blijven losse tijdelijke IP-exclusions; alleen
        # expliciete CIDRs uit EXCLUDE_NETS komen in de exclude-range ipset.
        "$ENGINE" resolve-excludes >/dev/null 2>&1 || rc=$?
        if [ "$rc" -eq 0 ]; then
          "$ENGINE" clean-excluded >/dev/null 2>&1 || log "Clean excluded returned non-zero before restart"
          "$ENGINE" restart || rc=$?
        fi
      else
        rc=1
        log "Config save failed; resolver refresh and restart skipped"
      fi
      ;;
    publish|refresh|"") : ;;
    *) log "Unknown action: $action"; rc=2 ;;
  esac
  return "$rc"
}

valid_nonce(){
  case "$1" in ''|*[!A-Za-z0-9-]*) return 1 ;; esac
  return 0
}

base64url_decode_file(){
  src="$1"; dst="$2"
  [ -f "$src" ] || return 1
  data="$(cat "$src" 2>/dev/null)"
  case "$data" in *[!A-Za-z0-9_-]*) return 1 ;; esac
  mod=$((${#data} % 4))
  case "$mod" in
    0) pad="" ;;
    2) pad="==" ;;
    3) pad="=" ;;
    *) return 1 ;;
  esac
  if [ -n "$BASE64" ]; then
    printf '%s' "${data}${pad}" | tr '_-' '/+' | "$BASE64" -d > "$dst" 2>/dev/null
  else
    printf '%s' "${data}${pad}" | tr '_-' '/+' | busybox base64 -d > "$dst" 2>/dev/null
  fi
}

apply_stream_config(){
  payload="$1"
  [ -s "$payload" ] || return 1
  updates="${payload}.updates"
  : > "$updates" || return 1
  count=0
  while IFS= read -r line || [ -n "$line" ]; do
    case "$line" in
      *=*) key="${line%%=*}"; value="${line#*=}" ;;
      *) rm -f "$updates"; return 1 ;;
    esac
    valid_key "$key" || { rm -f "$updates"; log "Rejected streamed config key: $key"; return 1; }
    value="$(sanitize_value "$value")"
    printf '%s\t%s\n' "$key" "$value" >> "$updates" || { rm -f "$updates"; return 1; }
    count=$((count+1))
  done < "$payload"
  [ "$count" -gt 0 ] || { rm -f "$updates"; return 1; }

  [ -f "$CONF" ] || "$ENGINE" show-config >/dev/null 2>&1
  config_write_lock || { rm -f "$updates"; return 1; }
  tmp="${CONF}.$$"
  ${AWK:-awk} '
    NR==FNR {
      p=index($0,"\t")
      if(p<2) next
      k=substr($0,1,p-1)
      v=substr($0,p+1)
      upd[k]=v
      order[++n]=k
      next
    }
    {
      eq=index($0,"=")
      if(eq>1){
        k=substr($0,1,eq-1)
        if(k in upd){
          print k "=\"" upd[k] "\""
          seen[k]=1
          next
        }
      }
      print
    }
    END {
      for(i=1;i<=n;i++){
        k=order[i]
        if(!(k in seen)) print k "=\"" upd[k] "\""
      }
    }
  ' "$updates" "$CONF" > "$tmp"
  rc=$?
  if [ "$rc" -eq 0 ]; then
    mv -f "$tmp" "$CONF" || rc=1
    chmod 600 "$CONF" 2>/dev/null
  else
    rm -f "$tmp"
  fi
  config_write_unlock
  rm -f "$updates"
  return "$rc"
}

action_run_lock(){
  tries=0
  while ! mkdir "$ACTION_RUN_LOCK" 2>/dev/null; do
    oldpid="$(cat "$ACTION_RUN_LOCK/pid" 2>/dev/null)"
    if [ -n "$oldpid" ] && ! kill -0 "$oldpid" 2>/dev/null; then
      rm -rf "$ACTION_RUN_LOCK" 2>/dev/null
      continue
    fi
    tries=$((tries+1))
    [ "$tries" -ge 120 ] && return 1
    sleep 1
  done
  read lockpid _rest < /proc/self/stat
  echo "$lockpid" > "$ACTION_RUN_LOCK/pid" 2>/dev/null
  return 0
}

action_run_unlock(){ rm -rf "$ACTION_RUN_LOCK" 2>/dev/null; }

stream_ack(){
  ack_nonce="$1"; ack_next="$2"; ack_state="$3"
  valid_nonce "$ack_nonce" || return 1
  case "$ack_next" in ''|*[!0-9]*) return 1 ;; esac
  case "$ack_state" in ready|received|error) ;; *) return 1 ;; esac
  ack_tmp="${STREAM_ACK}.$$"
  (umask 022; printf '{"nonce":"%s","next":%s,"state":"%s"}\n' "$ack_nonce" "$ack_next" "$ack_state" > "$ack_tmp") || return 1
  mv -f "$ack_tmp" "$STREAM_ACK" || { rm -f "$ack_tmp"; return 1; }
  chmod 644 "$STREAM_ACK" 2>/dev/null || true
}

stream_reset(){
  nonce="$1"; valid_nonce "$nonce" || return 1
  dir="${STREAM_ROOT}_${nonce}"
  rm -rf "$dir" 2>/dev/null
  mkdir "$dir" 2>/dev/null || return 1
  : > "$dir/data"
  echo 0 > "$dir/next"
  log "Stream reset: nonce=$nonce"
  stream_ack "$nonce" 0 ready || { log "Stream ACK failed: reset $nonce"; return 1; }
  return 0
}

stream_append(){
  nonce="$1"; seq="$2"; chunk="$3"
  valid_nonce "$nonce" || return 1
  case "$seq" in ''|*[!0-9]*) return 1 ;; esac
  case "$chunk" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  dir="${STREAM_ROOT}_${nonce}"
  [ -d "$dir" ] || return 1
  expected="$(cat "$dir/next" 2>/dev/null)"
  [ "$seq" = "$expected" ] || {
    log "Stream sequence mismatch nonce=$nonce expected=$expected got=$seq"
    stream_ack "$nonce" "${expected:-0}" error || true
    return 1
  }
  if ! printf '%s' "$chunk" >> "$dir/data"; then
    stream_ack "$nonce" "$expected" error || true
    return 1
  fi
  echo $((expected+1)) > "$dir/next" || return 1
  stream_ack "$nonce" "$((expected+1))" received || { log "Stream ACK failed: append $nonce/$seq"; return 1; }
  return 0
}

stream_finalize(){
  nonce="$1"; action="$2"
  valid_nonce "$nonce" || return 1
  dir="${STREAM_ROOT}_${nonce}"
  [ -s "$dir/data" ] || { record_action_status "$nonce" "$action" "error" "Geen configuratiegegevens ontvangen."; publish_status; return 1; }
  decoded="$dir/config.txt"
  if ! base64url_decode_file "$dir/data" "$decoded"; then
    record_action_status "$nonce" "$action" "error" "Configuratie kon niet worden gedecodeerd."
    rm -rf "$dir" 2>/dev/null
    publish_status
    return 1
  fi
  if [ "$action" = dvr ]; then
    domain="$(awk 'index($0,"DOMAIN=")==1 {print substr($0,8)}' "$decoded")"
    policy="$(awk 'index($0,"POLICY=")==1 {print substr($0,8)}' "$decoded")"
    rm -rf "$dir" 2>/dev/null
    record_action_status "$nonce" dvr running 'DVR-domein wordt toegevoegd; vooraf wordt een lokale back-up gemaakt.'
    publish_status
    (
      rc=0
      if ! action_run_lock; then rc=75
      else
        "$ADDON_DIR/vpn_ipcatcher_routing.sh" domain-add "$policy" "$domain" >/dev/null 2>&1 || rc=$?
        action_run_unlock
      fi
      if [ "$rc" = 0 ]; then record_action_status "$nonce" dvr ok 'Domein opgeslagen en DVR-policy vernieuwd.'
      else record_action_status "$nonce" dvr error 'DVR-toevoeging niet voltooid. Controleer DVR-versie (v3.2.5), policy en DNS. De policy kan al opgeslagen zijn.'; fi
      publish_status
    ) >/dev/null 2>&1 &
    return 0
  fi
  if ! apply_stream_config "$decoded"; then
    record_action_status "$nonce" "$action" "error" "Configuratie kon niet atomair worden opgeslagen."
    rm -rf "$dir" 2>/dev/null
    publish_status
    return 1
  fi
  rm -rf "$dir" 2>/dev/null

  case "$action" in
    save)
      log "Streamed config saved; async resolver refresh queued: nonce=$nonce"
      (
        rc=0
        if ! action_run_lock; then
          rc=75
        else
          "$ENGINE" resolve-excludes >/dev/null 2>&1 || rc=$?
          [ "$rc" -eq 0 ] && "$ENGINE" clean-excluded >/dev/null 2>&1 || true
          action_run_unlock
        fi
        if [ "$rc" -eq 0 ]; then
          record_action_status "$nonce" "$action" "ok" "Configuratie opgeslagen en exclusions vernieuwd."
        else
          record_action_status "$nonce" "$action" "error" "Configuratie opgeslagen, maar exclusion-refresh faalde met exitcode $rc."
        fi
        publish_status
      ) >/dev/null 2>&1 &
      return 0
      ;;
    saverestart)
      # Cache blijft tijdens de refresh bestaan; de engine vervangt hem atomair.
      # Een actielock voorkomt overlappende resolve/restart-races.
      log "Streamed config saved; async resolve/restart queued: nonce=$nonce"
      (
        rc=0
        if ! action_run_lock; then
          rc=75
        else
          "$ENGINE" resolve-excludes >/dev/null 2>&1 || rc=$?
          [ "$rc" -eq 0 ] && "$ENGINE" clean-excluded >/dev/null 2>&1 || true
          [ "$rc" -eq 0 ] && "$ENGINE" restart >/dev/null 2>&1 || rc=$?
          action_run_unlock
        fi
        if [ "$rc" -eq 0 ]; then
          record_action_status "$nonce" "$action" "ok" "Configuratie opgeslagen, exclusions vernieuwd en engine herstart."
          log "Async resolve/restart completed: nonce=$nonce"
        else
          record_action_status "$nonce" "$action" "error" "Configuratie opgeslagen, maar resolve/herstart faalde met exitcode $rc."
          log "Async resolve/restart failed: nonce=$nonce rc=$rc"
        fi
        publish_status
      ) >/dev/null 2>&1 &
      return 0
      ;;
    *)
      record_action_status "$nonce" "$action" "error" "Onbekende opslagactie."
      publish_status
      return 2
      ;;
  esac
}

simple_event_action(){
  nonce="$1"; action="$2"
  valid_nonce "$nonce" || return 1
  log "Direct event action start: action=$action nonce=$nonce"
  if ! action_run_lock; then
    rc=75
    record_action_status "$nonce" "$action" "error" "Een andere vpn_ipcatcher-actie is nog bezig."
  elif run_action "$action"; then
    rc=0
    action_run_unlock
    message='Actie succesvol uitgevoerd.'
    if [ "$action" = check_update ]; then
      message="$(awk '/^(Geinstalleerd:|GitHub:)/ {print}' "$MAINTENANCE_LOG")"
    elif [ "$action" = install_update ] || [ "$action" = force_update ]; then
      message='Update voltooid. Lokale back-up gemaakt indien bestanden zijn bijgewerkt. Vernieuw de browserpagina.'
    fi
    record_action_status "$nonce" "$action" "ok" "$message"
  else
    rc=$?
    action_run_unlock
    record_action_status "$nonce" "$action" "error" "Actie mislukt met exitcode $rc."
  fi
  publish_status
  return "$rc"
}

service_event(){
  type="$1"; event="$2"
  [ "$type" = "restart" ] || return 0

  case "$event" in
    vipcE)
      publish_status
      return $?
      ;;
    vipcD*)
      target="${event#vipcD}"
      diagnostic_nonce=''
      case "$target" in *_*) diagnostic_nonce="${target%%_*}"; target="${target#*_}"; valid_nonce "$diagnostic_nonce" || return 1 ;; esac
      if [ "$target" = stop ]; then
        rm -f "$DIAGNOSTIC_TARGET"
        diagnostic_dns_stop
      else
        valid_diagnostic_ip "$target" || return 1
        (umask 077; printf '%s %s\n' "$target" "$(date +%s)" > "$DIAGNOSTIC_TARGET.new") || return 1
        mv "$DIAGNOSTIC_TARGET.new" "$DIAGNOSTIC_TARGET" || return 1
        read -r dns_target dns_epoch < "$DIAGNOSTIC_TARGET"
        diagnostic_dns_start "$dns_target" "$dns_epoch"
      fi
      [ -z "$diagnostic_nonce" ] || record_action_status "$diagnostic_nonce" diagnostic ok 'Diagnose ingesteld.'
      publish_status
      return $?
      ;;
    vipcR*)
      nonce="${event#vipcR}"
      stream_reset "$nonce"
      return $?
      ;;
    vipcA*)
      rest="${event#vipcA}"
      nonce="${rest%%_*}"
      rest="${rest#*_}"
      seq="${rest%%_*}"
      chunk="${rest#*_}"
      stream_append "$nonce" "$seq" "$chunk"
      return $?
      ;;
    vipcZ*)
      rest="${event#vipcZ}"
      nonce="${rest%%_*}"
      action="${rest#*_}"
      stream_finalize "$nonce" "$action"
      return $?
      ;;
    vipcX*)
      rest="${event#vipcX}"
      nonce="${rest%%_*}"
      action="${rest#*_}"
      case "$action" in check_update|install_update|force_update)
        valid_nonce "$nonce" || return 1
        record_action_status "$nonce" "$action" running 'Updateactie wordt uitgevoerd.'
        publish_status
        ;;
      esac
      # Start/stop/restart/refresh kunnen enkele seconden duren. De browser
      # pollt op action.status, dus service-event hoeft hier niet op te wachten.
      simple_event_action "$nonce" "$action" >/dev/null 2>&1 &
      return 0
      ;;
  esac

  # Legacy custom_settings channel retained for older cached pages.
  [ "$event" = "vpnipcatcher" ] || [ "$event" = "vpn_ipcatcher" ] || [ "$event" = "vpnipcatcher_webui" ] || return 0
  action="$(read_setting vpnipc_action)"
  nonce="$(read_setting vpnipc_nonce)"
  [ -n "$action" ] || { log "Legacy service event received without vpnipc_action"; return 0; }
  [ -n "$nonce" ] || nonce="legacy-$(date +%s 2>/dev/null || echo 0)"
  if run_action "$action"; then
    rc=0
    record_action_status "$nonce" "$action" "ok" "Actie succesvol uitgevoerd."
  else
    rc=$?
    record_action_status "$nonce" "$action" "error" "Actie mislukt met exitcode $rc."
  fi
  write_setting vpnipc_action ""
  publish_status
  return "$rc"
}

case "$1" in
  diagnostic-dns) shift; diagnostic_dns_worker "$@" ;;
  names-debug)
    # Show every step of the destination-name lookup for one IP.
    shift; dbg_ip="${1:-8.8.8.8}"
    echo "nslookup: ${NSLOOKUP:-ontbreekt} | timeout: ${TIMEOUT_BIN:-ontbreekt} | awk: ${AWK:-awk} | mktemp: $(find_bin /bin/mktemp /usr/bin/mktemp /opt/bin/mktemp || echo ontbreekt)"
    echo "--- ruwe nslookup $dbg_ip 127.0.0.1:"; [ -n "$NSLOOKUP" ] && "$NSLOOKUP" "$dbg_ip" 127.0.0.1 2>&1 | head -8
    echo "--- ptr_lookup: '$(ptr_lookup "$dbg_ip")'"
    for f in "$DNS_NAMES_FILE" "$PTR_CACHE" "$DOM2IP_CACHE"; do
      if [ -f "$f" ]; then echo "--- $f: $(wc -l < "$f" | tr -d ' ') regels; $(grep -m1 "^$dbg_ip " "$f" 2>/dev/null || echo 'IP niet gevonden')"; else echo "--- $f: ontbreekt"; fi
    done
    echo "--- destination_names_json: $(destination_names_json "$dbg_ip" "")"
    echo "--- in statusbestand: $(grep -o '"destination_names":{[^}]*}\{0,1\}' "$STATUS_JSON" 2>/dev/null | head -c 300 || echo 'geen destination_names')"
    ;;
  mount) mount_webui || exit $?; publish_status || : ;;
  cron) install_cron ;;
  # A pre-2.10.10 updater leaves the existing publish cron job in place.
  refresh|publish)
    ensure_webui >/dev/null 2>&1 || log "Automatic WebUI repair failed ($?)"
    publish_status
    ;;
  status) publish_status ;;
  action)
    shift
    action="$1"; nonce="cli-$(date +%s 2>/dev/null || echo 0)"
    if run_action "$action"; then rc=0; record_action_status "$nonce" "$action" "ok" "Actie succesvol uitgevoerd."; else rc=$?; record_action_status "$nonce" "$action" "error" "Actie mislukt met exitcode $rc."; fi
    publish_status
    exit "$rc"
    ;;
  service_event) shift; service_event "$@" ;;
  *) echo "Usage: $0 {mount|cron|refresh|publish|action <name>|service_event <type> <event>}" ;;
esac
