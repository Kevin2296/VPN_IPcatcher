#!/bin/sh
# vpn_ipcatcher.sh - ASUS Merlin / amtm menu edition
# Built from the previously working engine, with menu controls and safer process handling.
# Version: 2.10.10

CONF="/jffs/scripts/vpn_ipcatcher.conf"
CACHE_DIR="/tmp/vpn_ipcatcher"
CACHE_DOM2IP="$CACHE_DIR/dom2ip"
FLOW_STATE="$CACHE_DIR/flow_prev"
LIVE_FLOW_STATE="$CACHE_DIR/live_flow_prev"
CACHE_EXCLUDE_IPS="$CACHE_DIR/exclude_ips"
CACHE_EXCLUDE_TS="$CACHE_DIR/exclude_ips.ts"
PROVIDER_CACHE="/jffs/addons/vpn_ipcatcher.d/provider_ranges.cache"
PROVIDER_CACHE_TS="/jffs/addons/vpn_ipcatcher.d/provider_ranges.ts"
PROVIDER_ATTEMPT="/tmp/vpn_ipcatcher_provider_attempt"
PROVIDER_LOCK="/tmp/vpn_ipcatcher_provider_lock"
CACHE_PTR="$CACHE_DIR/ptr_cache"
# Forward DNS answers expire so rotating CDN addresses are learned again.
DNS_CACHE_TTL=300
PTR_CACHE_TTL=3600
CACHE_MAX_LINES=4000
# Fixed routes configured by the user on the router are never learned.
VPNDIRECTOR_RULES="/jffs/openvpn/vpndirector_rulelist"
DVR_POLICY_DIR="/jffs/configs/domain_vpn_routing"
CACHE_FIXED_DOMAINS="$CACHE_DIR/fixed_domains"
CACHE_FIXED_SETS="$CACHE_DIR/fixed_sets"
CACHE_FIXED_SIG="$CACHE_DIR/fixed.sig"
# "ip epoch name": names LAN devices actually received from the router's DNS
# (dnsmasq or AdGuardHome). Only used to show names in the WebUI.
DNS_NAMES="$CACHE_DIR/dns_names"
DNS_NAMES_TTL=7200
LOGFILE="/tmp/vpn_ipcatcher.log"
# /tmp is RAM: keep at most two parts of this size (log + log.1).
LOG_MAX_BYTES=262144
# The final list survives a reboot or USB incident via /jffs. Written only
# when its members change, and at most every FINAL_SAVE_EVERY seconds
# (plus once on a clean stop), to spare the flash.
FINAL_SAVE_FILE="/jffs/addons/vpn_ipcatcher.d/final_ipset.save"
FINAL_SAVE_EVERY=1800
# "epoch reason" while Entware (/opt on USB) or tcpdump is missing.
OPT_DIR="/opt"
PREREQ_STATUS="/tmp/vpn_ipcatcher.prereq"
PREREQ_REPEAT=3600
LOCK="/tmp/vpn_ipcatcher.lock"
PIDDIR="/tmp/vpn_ipcatcher_pids"
ENGINE_PIDFILE="$PIDDIR/engine.pid"
PROMOTE_PIDFILE="$PIDDIR/promote.pid"
CAP_PIDFILE="$PIDDIR/capture.pids"
STATUS_FILE="$CACHE_DIR/runtime.status"
WEB_STATUS_FILE="/www/user/vpn_ipcatcher_status.json"
WEBUI_HELPER="/jffs/addons/vpn_ipcatcher.d/vpn_ipcatcher_webui.sh"
PRESET_LIB="/jffs/addons/vpn_ipcatcher.d/vpn_ipcatcher_presets.sh"
ROUTING_HELPER="/jffs/addons/vpn_ipcatcher.d/vpn_ipcatcher_routing.sh"
ROUTING_STATUS="$CACHE_DIR/routing.ok"
CONFIG_WRITE_LOCK="/tmp/vpn_ipcatcher_config.lock"
EXCLUDE_CACHE_LOCK="/tmp/vpn_ipcatcher_exclude_cache.lock"
SELF="${0##*/}"

find_bin(){ for p in "$@"; do [ -x "$p" ] && { echo "$p"; return 0; }; done; return 1; }

LOGGER="$(find_bin /usr/bin/logger /bin/logger)"; [ -z "$LOGGER" ] && LOGGER="logger"
IPSET="$(find_bin /usr/sbin/ipset /sbin/ipset /opt/sbin/ipset /opt/bin/ipset)"
TCPDUMP="$(find_bin /opt/bin/tcpdump /opt/sbin/tcpdump /usr/sbin/tcpdump /usr/bin/tcpdump /sbin/tcpdump /bin/tcpdump)"
SED="$(find_bin /bin/sed /usr/bin/sed /opt/bin/sed)"
GREP="$(find_bin /bin/grep /usr/bin/grep /opt/bin/grep)"
AWK="$(find_bin /bin/awk /usr/bin/awk /opt/bin/awk)"
NSLOOKUP="$(find_bin /usr/bin/nslookup /bin/nslookup /opt/bin/nslookup)"
CURL="$(find_bin /opt/bin/curl /usr/sbin/curl /usr/bin/curl /bin/curl)"
JQ="$(find_bin /opt/bin/jq /usr/bin/jq /bin/jq)"
IPBIN="$(find_bin /sbin/ip /bin/ip /usr/sbin/ip /usr/bin/ip /opt/sbin/ip /opt/bin/ip)"
CT="$(find_bin /opt/sbin/conntrack /opt/bin/conntrack /usr/sbin/conntrack /usr/bin/conntrack /sbin/conntrack)"
TAIL="$(find_bin /usr/bin/tail /bin/tail /opt/bin/tail)"
HEAD="$(find_bin /usr/bin/head /bin/head /opt/bin/head)"
CAT="$(find_bin /bin/cat /usr/bin/cat /opt/bin/cat)"
VI="$(find_bin /opt/bin/nano /bin/vi /usr/bin/vi /opt/bin/vi)"
PSBIN="$(find_bin /bin/ps /usr/bin/ps)"
CLEAR="$(find_bin /usr/bin/clear /bin/clear)"
TR="$(find_bin /usr/bin/tr /bin/tr /opt/bin/tr)"
DATEBIN="$(find_bin /bin/date /usr/bin/date)"
SLEEPBIN="$(find_bin /bin/sleep /usr/bin/sleep)"
MKTEMP="$(find_bin /bin/mktemp /usr/bin/mktemp /opt/bin/mktemp)"

# Unique temporary paths. Background subshells share $$ with their parent,
# so $$ alone is not unique between capture/promote workers.
TEMP_SEQ=0
make_temp_path(){
  TEMP_SEQ=$((TEMP_SEQ+1))
  # The parent of this short-lived sh is the calling (sub)shell itself.
  temp_owner="$(exec sh -c 'echo $PPID' 2>/dev/null)"
  printf '%s.%s.%s.%s' "$1" "${temp_owner:-$$}" "$TEMP_SEQ" "$(date '+%s' 2>/dev/null || echo 0)"
}
make_temp_file(){
  if [ -n "$MKTEMP" ]; then "$MKTEMP" "$1.XXXXXX" 2>/dev/null && return 0; fi
  temp_candidate="$(make_temp_path "$1")"
  ( set -C; : > "$temp_candidate" ) 2>/dev/null || return 1
  printf '%s\n' "$temp_candidate"
}
make_temp_dir(){
  if [ -n "$MKTEMP" ]; then "$MKTEMP" -d "$1.XXXXXX" 2>/dev/null && return 0; fi
  temp_candidate="$(make_temp_path "$1")"
  mkdir "$temp_candidate" 2>/dev/null || return 1
  printf '%s\n' "$temp_candidate"
}
path_age_seconds(){
  path_mtime="$(date -r "$1" '+%s' 2>/dev/null)" || return 1
  case "$path_mtime" in ''|*[!0-9]*) return 1 ;; esac
  printf '%s\n' "$(( $(date '+%s' 2>/dev/null || echo 0) - path_mtime ))"
}

CAP_PIDS=""
PROMOTE_PID=""
ACCT_OK=0
STOPPING=0
CONFIG_CHANGED=0
case "${SUPPRESS_RESTART_PROMPT:-0}" in 1) SUPPRESS_RESTART_PROMPT=1 ;; *) SUPPRESS_RESTART_PROMPT=0 ;; esac

say(){ printf '%s\n' "$*"; }
soft_clear(){ [ -n "$CLEAR" ] && "$CLEAR" 2>/dev/null || printf '\033c'; }
press_enter(){ printf "\nDruk op Enter om verder te gaan... "; read -r _dummy; }

schedule_webui_publish(){
  [ -x "$WEBUI_HELPER" ] || return 0
  marker="/tmp/vpn_ipcatcher_webui_publish.pending"
  if mkdir "$marker" 2>/dev/null; then
    (
      sleep 1
      "$WEBUI_HELPER" publish >/dev/null 2>&1
      rmdir "$marker" 2>/dev/null
    ) >/dev/null 2>&1 &
  fi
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

# Syslog level per message, so scribe/Graylog can filter: problems are
# warning, state changes notice, everything else (per-IP detail) info.
log_priority(){
  case "$1" in
    *"LET OP"*|*FOUT*|*mislukt*|*Mislukt*|*failed*|*Failed*|*ERROR*|*Ongeldig*|*ongeldig*|*weggevallen*|*ontbreekt*|*Invalid*) LOG_PRIO=warning ;;
    *ersteld*|Lifecycle*|*gestart*|*gestopt*|*geroteerd*|"Finale lijst teruggezet"*|"Provider network prefixes"*|"SIGTERM"*|"cleanup"*) LOG_PRIO=notice ;;
    *) LOG_PRIO=info ;;
  esac
}
log(){
  log_priority "$*"; log_prio="$LOG_PRIO"
  if [ "${LOG_SYSLOG:-all}" = all ] || [ "$log_prio" != info ]; then
    $LOGGER -t vpn_ipcatcher -p "user.$log_prio" "$*" 2>/dev/null || $LOGGER -t vpn_ipcatcher "$*"
  fi
  echo "$(date '+%F %T') $*" >> "$LOGFILE"
}
process_label(){
  (
    trace_pid="$1"
    case "$trace_pid" in ''|*[!0-9]*) printf 'unknown'; exit 0 ;; esac
    trace_name="$(awk '/^Name:/ {gsub(/[^A-Za-z0-9_.:-]/,"",$2);print substr($2,1,32);exit}' "/proc/$trace_pid/status" 2>/dev/null)"
    trace_script=''
    if [ -r "/proc/$trace_pid/cmdline" ]; then
      trace_script="$(tr '\000' '\n' < "/proc/$trace_pid/cmdline" 2>/dev/null | awk 'NR<=3 && /^\/jffs\/(scripts|addons)\// && !/[^A-Za-z0-9_.\/-]/ {sub(/^.*\//,"");print substr($0,1,64);exit}')"
    fi
    printf '%s' "${trace_name:-gone}"
    [ -z "$trace_script" ] || printf '/%s' "$trace_script"
    exit 0
  )
}
lifecycle_context(){
  (
    trace_parent="${PPID:-0}"
    trace_disabled=no; [ ! -f /tmp/vpn_ipcatcher.disabled ] || trace_disabled=yes
    trace_updating=no; [ ! -f /jffs/addons/vpn_ipcatcher.d/updating ] || trace_updating=yes
    log "Lifecycle engine=$1 pid=$$ parent=$trace_parent($(process_label "$trace_parent")) disabled=$trace_disabled updating=$trace_updating"
  )
}
human_duration(){
  s="$1"
  case "$s" in ''|*[!0-9]*) echo "$s sec"; return 0 ;; esac
  d=$((s/86400)); r=$((s%86400)); h=$((r/3600)); r=$((r%3600)); m=$((r/60)); sec=$((r%60))
  out=""
  [ "$d" -gt 0 ] && out="${out}${d}d "
  [ "$h" -gt 0 ] && out="${out}${h}u "
  [ "$m" -gt 0 ] && out="${out}${m}m "
  [ -z "$out" ] && out="${sec}s"
  echo "$out" | $SED 's/[ ]*$//'
}

default_config(){
  cat <<'EOC'
# Interfaces waar tcpdump op luistert.
# Meestal br0 voor LAN clients. Gebruik liever niet eth5/WAN, anders vang je te veel ruis.
INTERFACES="br0"

# IPSet die VPN Director gebruikt.
IPSET_NAME="DVR-StreamsVPNSW-v4"

# Poorten die worden bekeken.
PORTS="80,443"

# auto = bytes indien conntrack bytes werkt, anders age.
# age = na MIN_AGE seconden promoveren.
# bytes = pas promoveren na MIN_BYTES verkeer.
# immediate = direct naar final set.
PROMOTE_MODE="auto"
PROMOTE_EVERY="15"
CANDIDATE_TIMEOUT="600"
FINAL_TIMEOUT="604800"
MIN_AGE="30"
MIN_BYTES="1000000"

# Domeinen die nooit mogen worden toegevoegd.
# De exclusion resolver zet deze hostnames periodiek om naar tijdelijke IP-exclusions.
# Hierdoor worden o.a. Meta/WhatsApp/Instagram/Snapchat/GitHub/camera-clouds niet per ongeluk in de VPN-set gezet.
EXCLUDE_DOMAINS="quad9.net one.one.one.one dns.google github.com api.github.com githubusercontent.com githubassets.com facebook.com www.facebook.com graph.facebook.com fbcdn.net fbsbx.com whatsapp.com web.whatsapp.com static.whatsapp.net mqtt-mini.facebook.com edge-mqtt.facebook.com instagram.com www.instagram.com cdninstagram.com i.instagram.com snapchat.com app.snapchat.com sc-analytics.appspot.com feelinsonice.appspot.com eufylife.com security-app.eufylife.com eufy.com anker.com anker-in.com imoulife.com easy4ip.com lechange.com dahuasecurity.com dahuatech.com dahuap2p.com"

# Eigen IP-exclusions die jij zelf beheert via het menu of configbestand.
# Voorbeeld: EXCLUDE_IPS="34.117.59.81 172.217.168.10"
# Let op: DNS resolvers zoals 1.1.1.1 en 9.9.9.9 zitten daarnaast in een vaste safety-blocklist.
EXCLUDE_IPS=""

# Netwerk/range-exclusions. Deze zijn belangrijk voor diensten met veel wisselende IP's,
# zoals Meta/WhatsApp/Instagram. Losse hostname-resolves zijn hiervoor niet genoeg.
EXCLUDE_NETS="57.144.0.0/14 157.240.0.0/16 31.13.64.0/18 185.60.216.0/22 129.134.0.0/16"

# DNS fallback is bewust UIT. Het script gebruikt alleen lokale resolver 127.0.0.1.
# Zet alleen op yes als je expliciet externe resolvers wilt gebruiken.
ALLOW_EXTERNAL_DNS="no"
EXTERNAL_DNS_SERVER=""

# Generic hostname scan leest losse domeinnamen uit 80/443 payloads.
# Dit kan veel ruis opleveren. Standaard UIT; zet op yes als je bewust breder wilt leren.
CAPTURE_GENERIC_HOSTNAMES="no"

# Stream-flow learning kijkt niet naar vaste URL's/IP's, maar naar gedrag:
# veel verkeer vanaf je TV/mediabox naar een externe 80/443 bestemming.
# Vul SOURCE_IPS met je TV/mediabox IP's om ruis van telefoons/laptops te voorkomen.
STREAM_FLOW_SCAN="yes"
SOURCE_IPS=""
STREAM_SCAN_EVERY="5"
STREAM_MIN_BYTES="15000000"
# Minimum groei tussen twee scans voordat een flow als actief telt.
# Dit voorkomt dat oude conntrack-counters steeds als above-threshold blijven staan.
STREAM_MIN_DELTA="750000"
STREAM_REQUIRE_GROWTH="yes"
STREAM_FLOW_TARGET="candidate"

# Exclusion resolver: zet geselecteerde exclude-domeinen periodiek om naar tijdelijke IP-exclusions.
# Dit is belangrijk voor conntrack-first detectie, omdat conntrack meestal alleen dst-IP ziet.
EXCLUDE_RESOLVE_CACHE="yes"
EXCLUDE_RESOLVE_EVERY="3600"
# Daily verified ASN prefix refresh for selected provider exclusions.
PROVIDER_RANGE_AUTO="yes"

# Reverse DNS check bij nieuwe stream-flow IPs. Minder betrouwbaar dan forward-resolve cache,
# maar kan helpen als een dst-IP een bruikbare PTR/naam teruggeeft. Standaard uit voor stabiliteit.
REVERSE_DNS_CHECK="no"

RETRY_DELAY="20"
MAX_RETRY_DELAY="60"

# Wat naar syslog (en dus naar scribe/Graylog) gaat. Het logbestand in /tmp
# krijgt altijd alles.
# all       = elke regel (info), meldingen als notice, problemen als warning
# important = alleen notice en warning (geen regels per IP)
LOG_SYSLOG="all"
EOC
}

ensure_config(){
  [ -f "$CONF" ] && return 0
  mkdir -p "$(dirname "$CONF")" 2>/dev/null
  default_config > "$CONF"
  chmod 600 "$CONF" 2>/dev/null
}

CONFIG_KEYS='INTERFACES IPSET_NAME PORTS PROMOTE_MODE PROMOTE_EVERY MIN_AGE MIN_BYTES CANDIDATE_TIMEOUT FINAL_TIMEOUT STREAM_FLOW_SCAN SOURCE_IPS STREAM_SCAN_EVERY STREAM_MIN_BYTES STREAM_MIN_DELTA STREAM_REQUIRE_GROWTH STREAM_FLOW_TARGET EXCLUDE_DOMAINS EXCLUDE_IPS EXCLUDE_NETS EXCLUDE_RESOLVE_CACHE EXCLUDE_RESOLVE_EVERY PROVIDER_RANGE_AUTO REVERSE_DNS_CHECK CAPTURE_GENERIC_HOSTNAMES ALLOW_EXTERNAL_DNS EXTERNAL_DNS_SERVER RETRY_DELAY MAX_RETRY_DELAY LOG_SYSLOG'

load_config(){
  ensure_config
  # A removed key must not retain a value from an earlier reload or environment.
  for config_key in $CONFIG_KEYS; do unset "$config_key"; done
  # Parse data without executing shell commands from a configuration file.
  while IFS= read -r config_line || [ -n "$config_line" ]; do
    case "$config_line" in ''|\#*) continue ;; esac
    config_key="${config_line%%=*}"
    case "$config_key" in
      INTERFACES|IPSET_NAME|PORTS|PROMOTE_MODE|PROMOTE_EVERY|MIN_AGE|MIN_BYTES|CANDIDATE_TIMEOUT|FINAL_TIMEOUT|STREAM_FLOW_SCAN|SOURCE_IPS|STREAM_SCAN_EVERY|STREAM_MIN_BYTES|STREAM_MIN_DELTA|STREAM_REQUIRE_GROWTH|STREAM_FLOW_TARGET|EXCLUDE_DOMAINS|EXCLUDE_IPS|EXCLUDE_NETS|EXCLUDE_RESOLVE_CACHE|EXCLUDE_RESOLVE_EVERY|PROVIDER_RANGE_AUTO|REVERSE_DNS_CHECK|CAPTURE_GENERIC_HOSTNAMES|ALLOW_EXTERNAL_DNS|EXTERNAL_DNS_SERVER|RETRY_DELAY|MAX_RETRY_DELAY|LOG_SYSLOG) ;;
      *) say "Ongeldige configuratieregel: $config_key" >&2; return 1 ;;
    esac
    config_value="${config_line#*=}"
    case "$config_value" in
      \"*\") config_value="${config_value#\"}"; config_value="${config_value%\"}" ;;
    esac
    case "$config_value" in *[!A-Za-z0-9.,:/_\ -]*) say "Ongeldige configuratiewaarde: $config_key" >&2; return 1 ;; esac
    export "$config_key=$config_value"
  done < "$CONF"

  INTERFACES="${INTERFACES:-br0}"
  IPSET_NAME="${IPSET_NAME:-DVR-StreamsVPNSW-v4}"
  CAND_SET="${IPSET_NAME}_cand"
  WAIT_SET="${IPSET_NAME}_wait"
  PORTS="${PORTS:-80,443}"

  PROMOTE_MODE="${PROMOTE_MODE:-auto}"
  PROMOTE_EVERY="${PROMOTE_EVERY:-15}"
  CANDIDATE_TIMEOUT="${CANDIDATE_TIMEOUT:-600}"
  FINAL_TIMEOUT="${FINAL_TIMEOUT:-604800}"
  MIN_AGE="${MIN_AGE:-30}"
  MIN_BYTES="${MIN_BYTES:-1000000}"

  DEFAULT_EXCLUDE_DOMAINS="quad9.net one.one.one.one dns.google xboxlive.com xboxservices.com xbox.com officecdn.microsoft.com office.com office365.com microsoft.com msedge.net azureedge.net apple.com icloud.com mzstatic.com aaplimg.com apple-dns.net appldnld.apple.com swcdn.apple.com github.com api.github.com github.io raw.githubusercontent.com githubusercontent.com githubassets.com objects.githubusercontent.com facebook.com www.facebook.com graph.facebook.com fbcdn.net fbsbx.com mqtt-mini.facebook.com edge-mqtt.facebook.com gateway.facebook.com whatsapp.com web.whatsapp.com static.whatsapp.net mmg.whatsapp.net media.whatsapp.net instagram.com www.instagram.com cdninstagram.com i.instagram.com snapchat.com app.snapchat.com sc-analytics.appspot.com feelinsonice.appspot.com eufylife.com security-app.eufylife.com eufy.com anker.com anker-in.com imoulife.com easy4ip.com lechange.com dahuasecurity.com dahuatech.com dahua2w.com dahuap2p.com"
  DEFAULT_EXCLUDE_NETS="31.13.24.0/21 31.13.64.0/18 45.64.40.0/22 57.144.0.0/14 66.220.144.0/20 69.63.176.0/20 69.171.224.0/19 74.119.76.0/22 102.132.96.0/20 103.4.96.0/22 129.134.0.0/16 157.240.0.0/16 163.70.128.0/17 173.252.64.0/18 179.60.192.0/22 185.60.216.0/22 204.15.20.0/22"
  EXCLUDE_DOMAINS="${EXCLUDE_DOMAINS-$DEFAULT_EXCLUDE_DOMAINS}"
  EXCLUDE_IPS="${EXCLUDE_IPS:-}"
  EXCLUDE_NETS="${EXCLUDE_NETS-$DEFAULT_EXCLUDE_NETS}"
  EXCLUDE_NET_SET="${IPSET_NAME}_exclude"
  FIXED_DST_SET="${IPSET_NAME}_fixed"
  FIXED_SRC_SET="${IPSET_NAME}_fixsrc"

  # Vaste safety-blocklist: deze mogen nooit in candidate/final ipset komen,
  # ook niet als EXCLUDE_IPS leeg is. Dit voorkomt dat DNS resolvers via VPN Director gaan.
  SYSTEM_EXCLUDE_IPS="1.1.1.1 1.0.0.1 9.9.9.9 149.112.112.112 8.8.8.8 8.8.4.4 208.67.222.222 208.67.220.220"
  # YouTube/Google AS36040 edge network (136.22.128.0/19), including
  # 136.22.151.14. Resolving youtube.com or googlevideo.com apex records
  # does NOT cover CDN IPs learned from individual playback/download sessions.
  # Provider-owned block, not a generic Google Cloud/AWS/Cloudflare ban.
  SYSTEM_EXCLUDE_NETS="136.22.128.0/19"
  # Known non-IPTV services, matched against the names LAN devices actually
  # looked up (DNS_NAMES), by suffix. Fixed list, independent of an older
  # EXCLUDE_DOMAINS in the config. An IP is skipped only when EVERY name seen
  # for it is on this list, so a shared CDN address that also serves an
  # unknown (IPTV) name stays eligible. Generic CDNs (Cloudflare, Akamai,
  # CloudFront, googleapis) are deliberately absent: IPTV uses them too.
  SYSTEM_EXCLUDE_DOMAINS="microsoft.com windows.com windows.net windowsupdate.com msftconnecttest.com msftncsi.com live.com live.net outlook.com office.com office.net office365.com skype.com bing.com msn.com xboxlive.com msedge.net tiktok.com tiktokv.com tiktokv.eu tiktokcdn.com tiktokcdn-eu.com tiktokcdn-us.com byteoversea.com ibyteimg.com ibytedtos.com schwarz lidl.com lidl.nl lidl.de lidl.be kaufland.com ikea.com ikea.net ikea.nl ingka.com smartadserver.com doubleclick.net googlesyndication.com googleadservices.com adnxs.com criteo.com criteo.net amazon-adsystem.com taboola.com outbrain.com scorecardresearch.com youtube.com googlevideo.com ytimg.com ggpht.com spotify.com spotifycdn.com scdn.co apple.com icloud.com mzstatic.com aaplimg.com facebook.com fbcdn.net instagram.com cdninstagram.com whatsapp.com whatsapp.net telegram.org snapchat.com sc-cdn.net netflix.com nflxvideo.net nflxso.net nflximg.net"
  ALLOW_EXTERNAL_DNS="${ALLOW_EXTERNAL_DNS:-no}"
  EXTERNAL_DNS_SERVER="${EXTERNAL_DNS_SERVER:-}"
  CAPTURE_GENERIC_HOSTNAMES="${CAPTURE_GENERIC_HOSTNAMES:-no}"
  STREAM_FLOW_SCAN="${STREAM_FLOW_SCAN:-yes}"
  SOURCE_IPS="${SOURCE_IPS:-}"
  STREAM_SCAN_EVERY="${STREAM_SCAN_EVERY:-5}"
  STREAM_MIN_BYTES="${STREAM_MIN_BYTES:-15000000}"
  STREAM_MIN_DELTA="${STREAM_MIN_DELTA:-750000}"
  STREAM_REQUIRE_GROWTH="${STREAM_REQUIRE_GROWTH:-yes}"
  STREAM_FLOW_TARGET="${STREAM_FLOW_TARGET:-candidate}"
  EXCLUDE_RESOLVE_CACHE="${EXCLUDE_RESOLVE_CACHE:-yes}"
  EXCLUDE_RESOLVE_EVERY="${EXCLUDE_RESOLVE_EVERY:-3600}"
  PROVIDER_RANGE_AUTO="${PROVIDER_RANGE_AUTO:-yes}"
  case "$PROVIDER_RANGE_AUTO" in yes|no) ;; *) say "Ongeldige PROVIDER_RANGE_AUTO waarde" >&2; return 1 ;; esac
  REVERSE_DNS_CHECK="${REVERSE_DNS_CHECK:-no}"
  LOG_SYSLOG="${LOG_SYSLOG:-all}"
  case "$LOG_SYSLOG" in all|important) ;; *) say "Ongeldige LOG_SYSLOG waarde (all of important)" >&2; return 1 ;; esac

  RETRY_DELAY="${RETRY_DELAY:-20}"
  MAX_RETRY_DELAY="${MAX_RETRY_DELAY:-60}"
  for numeric_pair in "PROMOTE_EVERY=$PROMOTE_EVERY" "CANDIDATE_TIMEOUT=$CANDIDATE_TIMEOUT" "FINAL_TIMEOUT=$FINAL_TIMEOUT" "MIN_AGE=$MIN_AGE" "MIN_BYTES=$MIN_BYTES" "STREAM_SCAN_EVERY=$STREAM_SCAN_EVERY" "STREAM_MIN_BYTES=$STREAM_MIN_BYTES" "STREAM_MIN_DELTA=$STREAM_MIN_DELTA" "EXCLUDE_RESOLVE_EVERY=$EXCLUDE_RESOLVE_EVERY" "RETRY_DELAY=$RETRY_DELAY" "MAX_RETRY_DELAY=$MAX_RETRY_DELAY"; do
    numeric_key="${numeric_pair%%=*}"
    numeric_value="${numeric_pair#*=}"
    case "$numeric_value" in *[!0-9]*|'') say "Ongeldig getal: $numeric_key" >&2; return 1 ;; esac
    [ "${#numeric_value}" -le 10 ] || return 1
    # POSIX shell arithmetic treats leading zeroes as octal on some routers.
    while :; do case "$numeric_value" in 0?*) numeric_value="${numeric_value#0}" ;; *) break ;; esac; done
    export "$numeric_key=$numeric_value"
  done
  [ "$PROMOTE_EVERY" -gt 0 ] && [ "$STREAM_SCAN_EVERY" -gt 0 ] && [ "$RETRY_DELAY" -gt 0 ] || return 1
  [ "${#IPSET_NAME}" -le 23 ] || { say "IPSet-naam te lang voor afgeleide sets" >&2; return 1; }
  case "$IPSET_NAME" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  case "$PROMOTE_MODE" in auto|bytes|age|immediate) ;; *) return 1 ;; esac
  case "$STREAM_FLOW_TARGET" in candidate|final) ;; *) return 1 ;; esac
  for boolean_value in "$ALLOW_EXTERNAL_DNS" "$CAPTURE_GENERIC_HOSTNAMES" "$STREAM_FLOW_SCAN" "$STREAM_REQUIRE_GROWTH" "$EXCLUDE_RESOLVE_CACHE" "$REVERSE_DNS_CHECK"; do
    case "$boolean_value" in yes|no) ;; *) return 1 ;; esac
  done
  for interface_value in $INTERFACES; do
    case "$interface_value" in *[!A-Za-z0-9_.:-]*) return 1 ;; esac
  done
  case "$PORTS" in ''|*[!0-9,]*|,*|*,|*,,*) return 1 ;; esac
  OLDIFS="$IFS"; IFS=','; set -- $PORTS; IFS="$OLDIFS"
  for port_value in "$@"; do
    [ "${#port_value}" -le 5 ] && [ "$port_value" -ge 1 ] && [ "$port_value" -le 65535 ] || return 1
  done
}

effective_config(){
  load_config || return 1
  for config_key in $CONFIG_KEYS; do export "$config_key"; done
  printf '%s\n' "$CONFIG_KEYS" | $AWK '{for(i=1;i<=NF;i++)print $i "=\"" ENVIRON[$i] "\""}'
}

validate_prereqs(){
  [ -x "$IPSET" ] || { echo "ipset missing"; return 1; }
  [ -x "$TCPDUMP" ] || { echo "tcpdump missing"; return 1; }
  [ -x "$SED" ] || { echo "sed missing"; return 1; }
  [ -x "$GREP" ] || { echo "grep missing"; return 1; }
  [ -x "$AWK" ] || { echo "awk missing"; return 1; }
  [ -x "$NSLOOKUP" ] || { echo "nslookup missing"; return 1; }
  return 0
}

# Copy-truncate: writers that hold the file open (tcpdump stderr) keep
# appending to the same file, so nothing is lost or stranded.
rotate_log_if_needed(){
  [ -f "$LOGFILE" ] && [ ! -L "$LOGFILE" ] || return 0
  log_size="$(wc -c < "$LOGFILE" 2>/dev/null)"
  log_size="${log_size##* }"
  case "$log_size" in ''|*[!0-9]*) return 0 ;; esac
  [ "$log_size" -gt "$LOG_MAX_BYTES" ] || return 0
  [ ! -L "$LOGFILE.1" ] || return 1
  (umask 077; cp -f "$LOGFILE" "$LOGFILE.1") 2>/dev/null || return 1
  : > "$LOGFILE"
  echo "$(date '+%F %T') Logbestand geroteerd ($log_size bytes); vorige deel staat in $LOGFILE.1" >> "$LOGFILE"
}

# Prints why the engine cannot run, for example after a USB incident.
prereq_problem_text(){
  if [ -n "$TCPDUMP" ] && [ -x "$TCPDUMP" ]; then
    missing="$(validate_prereqs)" && return 1
    printf 'Benodigd programma ontbreekt (%s).\n' "${missing% missing}"
    return 0
  fi
  if [ ! -d "$OPT_DIR/bin" ]; then
    echo "Entware ($OPT_DIR) is niet beschikbaar, dus tcpdump ontbreekt. Is de USB-opslag gemount?"
  else
    echo "tcpdump ontbreekt in Entware. Installeer het met: opkg install tcpdump"
  fi
  return 0
}
# Log a problem once, then again only after PREREQ_REPEAT seconds, so the
# watchdog does not fill syslog every minute.
note_prereq_problem(){
  reason="$1"
  now="$(current_epoch)"
  if [ -r "$PREREQ_STATUS" ]; then
    read -r noted_at noted_reason < "$PREREQ_STATUS"
    case "$noted_at" in ''|*[!0-9]*) noted_at=0 ;; esac
    if [ "$noted_reason" = "$reason" ] && [ "$now" -ge "$noted_at" ] && [ $((now - noted_at)) -lt "$PREREQ_REPEAT" ]; then
      return 0
    fi
  fi
  printf '%s %s\n' "$now" "$reason" > "$PREREQ_STATUS"
  log "LET OP: $reason IP Catcher wacht en start vanzelf zodra dit is opgelost."
  schedule_webui_publish
}
prereq_gate(){
  if reason="$(prereq_problem_text)"; then
    note_prereq_problem "$reason"
    say "$reason"
    return 1
  fi
  if [ -f "$PREREQ_STATUS" ]; then
    rm -f "$PREREQ_STATUS"
    log "Hersteld: Entware en tcpdump zijn weer beschikbaar."
    schedule_webui_publish
  fi
  return 0
}
# After a late USB mount the Entware binaries exist again: look them up anew.
refind_bins(){
  TCPDUMP="$(find_bin /opt/bin/tcpdump /opt/sbin/tcpdump /usr/sbin/tcpdump /usr/bin/tcpdump /sbin/tcpdump /bin/tcpdump)" || TCPDUMP=""
  CT="$(find_bin /opt/sbin/conntrack /opt/bin/conntrack /usr/sbin/conntrack /usr/bin/conntrack /sbin/conntrack)" || CT=""
  CURL="$(find_bin /opt/bin/curl /usr/sbin/curl /usr/bin/curl /bin/curl)" || CURL=""
  JQ="$(find_bin /opt/bin/jq /usr/bin/jq /bin/jq)" || JQ=""
}

# ---------------------------------------------------------------------------
# Final list persistence (v2): "ip expires_epoch comment" per line.
# The expiry is the real ipset expiry, so a restore never hands out a fresh
# FINAL_TIMEOUT. A save happens when members change (at most every
# FINAL_CHANGE_EVERY s) or when the stored expiries lag the live ones by more
# than the refresh slack (at most every FINAL_SAVE_EVERY s). Unchanged
# content is therefore rewritten only as often as needed to keep it valid.
# ---------------------------------------------------------------------------
FINAL_CHANGE_EVERY=600
FINAL_SAVE_LAST=0
FINAL_RESTORE_PENDING=0
FINAL_RESTORE_NOTED=''
FINAL_RESTORE_FIRST=0
FINAL_RECONCILE_LAST=0
# A clock before this epoch (2024-01-01) is a router that has not synced yet.
CLOCK_SANE_EPOCH=1704067200

clock_is_sane(){
  clock_now="$(current_epoch)"
  case "$clock_now" in ''|*[!0-9]*) return 1 ;; esac
  [ "$clock_now" -ge "$CLOCK_SANE_EPOCH" ] || return 1
  # Merlin sets ntp_ready=1 after the first sync; absent nvram means a test host.
  if [ -x /bin/nvram ] || [ -x /usr/sbin/nvram ]; then
    [ "$(nvram get ntp_ready 2>/dev/null)" = 1 ] || return 1
  fi
  return 0
}
final_refresh_slack(){
  slack=$((FINAL_TIMEOUT / 4))
  [ "$slack" -ge "$FINAL_SAVE_EVERY" ] || slack="$FINAL_SAVE_EVERY"
  echo "$slack"
}
# Live members as "ip expires comment", from one ipset save.
final_live_members(){
  live_now="$1"
  $IPSET save "$IPSET_NAME" 2>/dev/null | $AWK -v set="$IPSET_NAME" -v now="$live_now" '
    $1=="add" && $2==set && $3 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {
      t=0; c="src=unknown"
      for (i=4; i<=NF; i++) if ($i=="timeout") t=$(i+1)+0
      if (match($0, /comment "[^"]*"/)) c=substr($0, RSTART+9, RLENGTH-10)
      if (c !~ /^[A-Za-z0-9._:;=-]+$/ || length(c) > 200) c="src=unknown"
      if (t > 0) print $3, now + t, c
    }' | sort
}
# Valid stored lines only; a damaged line or file is ignored, never fatal.
final_saved_members(){
  [ -r "$FINAL_SAVE_FILE" ] || return 1
  saved_header="$(${HEAD:-head} -n 1 "$FINAL_SAVE_FILE" 2>/dev/null)"
  saved_check="$(printf '%s\n' "$saved_header" | $AWK -v set="$IPSET_NAME" '
    $1=="#" && $2=="vpn_ipcatcher" && $3=="final" && $4=="v2" && $5 ~ /^[0-9]+$/ && NF==6 { print ($6==set) ? "ok" : "other"; exit }
    { print "bad"; exit }')"
  case "$saved_check" in ok) ;; other) return 2 ;; *) return 1 ;; esac
  $AWK 'NR>1 && NF==3 && $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ && $2 ~ /^[0-9]+$/ && $3 ~ /^[A-Za-z0-9._:;=-]+$/ {
    split($1, o, "."); if (o[1]>255 || o[2]>255 || o[3]>255 || o[4]>255) next; print }' "$FINAL_SAVE_FILE" | sort
}
save_final_set(){
  save_mode="${1:-auto}"
  [ "$FINAL_RESTORE_PENDING" = 1 ] && return 0
  [ -n "$IPSET" ] || return 1
  clock_is_sane || return 0
  save_now="$(current_epoch)"
  if [ "$save_mode" = auto ] && [ "$save_now" -ge "$FINAL_SAVE_LAST" ] &&
     [ $((save_now - FINAL_SAVE_LAST)) -lt "$FINAL_CHANGE_EVERY" ]; then
    return 0
  fi
  save_dir="$(dirname "$FINAL_SAVE_FILE")"
  mkdir -p "$save_dir" 2>/dev/null || return 1
  save_live="$(final_live_members "$save_now")"
  save_old="$(final_saved_members 2>/dev/null)" || save_old=""
  if [ "$(printf '%s\n' "$save_live" | $AWK 'NF{print $1}')" = "$(printf '%s\n' "$save_old" | $AWK 'NF{print $1}')" ]; then
    [ -n "$save_live" ] || return 0
    # Same members: only rewrite when stored expiries have fallen behind.
    lag="$(printf '%s\n%s\n' "$save_old" "--" "$save_live" | $AWK '
      $0=="--" {live=1; next}
      !live {old[$1]=$2; next}
      ($1 in old) { d=$2-old[$1]; if (d>max) max=d }
      END {print max+0}')"
    [ "$lag" -gt "$(final_refresh_slack)" ] || return 0
    if [ "$save_mode" = auto ] && [ "$save_now" -ge "$FINAL_SAVE_LAST" ] &&
       [ $((save_now - FINAL_SAVE_LAST)) -lt "$FINAL_SAVE_EVERY" ]; then
      return 0
    fi
    save_reason="vervaltijden ververst"
  else
    # An empty live set while stored IPs are still valid means the set was
    # recreated (DVR reload), not that the IPs expired: keep the save so the
    # reconcile can refill it. Deliberate clearing: "forget-final".
    if [ -z "$save_live" ] && printf '%s\n' "$save_old" | $AWK -v now="$save_now" 'NF==3 && $2-now>60 {f=1} END{exit f?0:1}'; then
      return 0
    fi
    save_reason="leden gewijzigd"
  fi
  save_tmp="$FINAL_SAVE_FILE.tmp.$$"
  save_count="$(printf '%s\n' "$save_live" | $AWK 'NF{c++} END{print c+0}')"
  if ! (umask 077
        printf '# vpn_ipcatcher final v2 %s %s\n' "$save_now" "$IPSET_NAME"
        [ -z "$save_live" ] || printf '%s\n' "$save_live"
       ) > "$save_tmp" 2>/dev/null; then
    rm -f "$save_tmp"; return 1
  fi
  # Verify the complete temporary file before it replaces the last good one.
  if [ "$($AWK 'END{print NR}' "$save_tmp")" != "$((save_count + 1))" ]; then
    rm -f "$save_tmp"; log "Finale lijst niet bewaard: tijdelijk bestand onvolledig."; return 1
  fi
  sync 2>/dev/null
  mv -f "$save_tmp" "$FINAL_SAVE_FILE" || { rm -f "$save_tmp"; return 1; }
  FINAL_SAVE_LAST="$save_now"
  log "Finale lijst bewaard op /jffs: $save_count IP's ($save_reason)."
}
# Source device from a comment like "...-192.168.1.20-80" (if present).
comment_source_ip(){
  printf '%s\n' "$1" | $SED -n 's/.*-\([0-9]\{1,3\}\.[0-9]\{1,3\}\.[0-9]\{1,3\}\.[0-9]\{1,3\}\)-[0-9]\{1,5\}\(;.*\)\{0,1\}$/\1/p'
}
# Only when the intended VPN route is usable now, not merely present.
restore_route_ready(){
  [ -x "$ROUTING_HELPER" ] || return 1
  "$ROUTING_HELPER" ready >/dev/null 2>&1
}
restore_exclusions_ready(){
  [ "$EXCLUDE_RESOLVE_CACHE" = yes ] || return 0
  [ -s "$CACHE_EXCLUDE_TS" ] || return 1
  read -r excl_ts < "$CACHE_EXCLUDE_TS"
  case "$excl_ts" in ''|*[!0-9]*) return 1 ;; esac
  excl_age=$(( $(current_epoch) - excl_ts ))
  [ "$excl_age" -ge 0 ] && [ "$excl_age" -le $((EXCLUDE_RESOLVE_EVERY * 2)) ]
}
restore_wait_note(){
  [ "$FINAL_RESTORE_NOTED" = "$1" ] && return 0
  FINAL_RESTORE_NOTED="$1"
  log "Finale lijst terugzetten wacht: $1"
}
# Returns 0 when done (restored, nothing to do or given up), 1 = try later.
restore_final_set(){
  FINAL_RESTORE_PENDING=1
  [ "$FINAL_RESTORE_FIRST" -gt 0 ] || FINAL_RESTORE_FIRST="$(current_epoch)"
  rm -f "$FINAL_SAVE_FILE".tmp.* 2>/dev/null
  saved_rc=0; saved="$(final_saved_members)" || saved_rc=$?
  if [ "$saved_rc" = 2 ]; then
    log "Bewaarde finale lijst hoort bij een andere IPSet; niet teruggezet."
    FINAL_RESTORE_PENDING=0; return 0
  fi
  if [ "$saved_rc" != 0 ]; then
    [ ! -e "$FINAL_SAVE_FILE" ] || log "Bewaarde finale lijst is onleesbaar of beschadigd; genegeerd."
    FINAL_RESTORE_PENDING=0; return 0
  fi
  if ! clock_is_sane; then
    if [ $(( $(current_epoch) - FINAL_RESTORE_FIRST )) -ge 1800 ]; then
      log "Klok na 30 minuten nog niet gesynchroniseerd; bewaarde lijst niet teruggezet."
      FINAL_RESTORE_PENDING=0; return 0
    fi
    restore_wait_note "systeemklok is nog niet gesynchroniseerd"; return 1
  fi
  restore_now="$(current_epoch)"
  FINAL_SAVED_AT="$(${HEAD:-head} -n 1 "$FINAL_SAVE_FILE" 2>/dev/null | $AWK '{print $5}')"
  case "$FINAL_SAVED_AT" in ""|*[!0-9]*) FINAL_SAVED_AT=0 ;; esac
  if [ "$restore_now" -lt "$FINAL_SAVED_AT" ]; then
    restore_wait_note "systeemklok staat voor het bewaarmoment"; return 1
  fi
  if ! restore_route_ready; then restore_wait_note "de gekozen VPN-route is nog niet bruikbaar"; return 1; fi
  if ! restore_exclusions_ready; then restore_wait_note "uitsluitingen worden nog ververst"; return 1; fi
  refresh_fixed_routes force >/dev/null 2>&1
  restore_snapshot="$CACHE_DIR/final-restore.connections"
  rm -f "$restore_snapshot"
  if [ -n "$CT" ] && $CT -L -f ipv4 > "$restore_snapshot" 2>/dev/null; then :; else rm -f "$restore_snapshot"; fi
  restored=0; waiting=0; skipped=0; expired=0; present=0
  printf '%s\n' "$saved" > "$CACHE_DIR/final-restore.list"
  while read -r r_ip r_expires r_comment; do
    [ -n "$r_ip" ] || continue
    r_left=$((r_expires - restore_now))
    if [ "$r_left" -le 60 ]; then expired=$((expired+1)); continue; fi
    [ "$r_left" -le "$FINAL_TIMEOUT" ] || r_left="$FINAL_TIMEOUT"
    if $IPSET test "$IPSET_NAME" "$r_ip" >/dev/null 2>&1; then present=$((present+1)); continue; fi
    r_src="$(comment_source_ip "$r_comment")"
    if [ -n "$r_src" ] && { source_is_fixed "$r_src" || director_pair_matches "$r_src" "$r_ip"; }; then skipped=$((skipped+1)); continue; fi
    if should_skip_service_ip restore "$r_ip" "$r_comment"; then skipped=$((skipped+1)); continue; fi
    if [ -r "$restore_snapshot" ] && destination_snapshot_is_idle "$r_ip" "$restore_snapshot"; then
      $IPSET add "$IPSET_NAME" "$r_ip" -exist timeout "$r_left" comment "$r_comment" >/dev/null 2>&1 && restored=$((restored+1))
    else
      # Active connection or no conntrack: wait, the stream must not break.
      [ "$r_left" -le 86400 ] || r_left=86400
      $IPSET test "$WAIT_SET" "$r_ip" >/dev/null 2>&1 ||
        $IPSET add "$WAIT_SET" "$r_ip" -exist timeout "$r_left" comment "$r_comment" >/dev/null 2>&1
      waiting=$((waiting+1))
    fi
  done < "$CACHE_DIR/final-restore.list"
  rm -f "$restore_snapshot" "$CACHE_DIR/final-restore.list"
  FINAL_RESTORE_PENDING=0; FINAL_RESTORE_NOTED=''; FINAL_RESTORE_FIRST=0
  FINAL_RECONCILE_LAST="$restore_now"
  log "Finale lijst teruggezet van /jffs: $restored direct, $waiting op de wachtlijst, $present stonden er al, $skipped overgeslagen, $expired verlopen."
  return 0
}
# A Domain VPN Routing reload can recreate the DVR set empty. Restore the
# still valid saved members then, at most every 10 minutes.
final_reconcile(){
  [ "$FINAL_RESTORE_PENDING" = 0 ] || return 0
  rec_now="$(current_epoch)"
  [ "$rec_now" -lt "$FINAL_RECONCILE_LAST" ] || [ $((rec_now - FINAL_RECONCILE_LAST)) -ge 600 ] || return 0
  $IPSET list "$IPSET_NAME" >/dev/null 2>&1 || return 0
  [ "$(ipset_member_count "$IPSET_NAME")" = 0 ] || return 0
  rec_saved="$(final_saved_members 2>/dev/null)" || return 0
  printf '%s\n' "$rec_saved" | $AWK -v now="$rec_now" 'NF==3 && $2-now>60 {f=1} END{exit f?0:1}' || return 0
  FINAL_RECONCILE_LAST="$rec_now"
  log "Finale lijst is leeg terwijl de bewaarde lijst nog geldig is (bijv. na herladen van VPN Routing); terugzetten."
  restore_final_set
}

is_pid_alive(){
  p="$1"
  [ -n "$p" ] && kill -0 "$p" 2>/dev/null
}

is_running(){
  [ -f "$ENGINE_PIDFILE" ] || return 1
  pid="$(cat "$ENGINE_PIDFILE" 2>/dev/null)"
  is_pid_alive "$pid" || return 1
  cmd="$($TR '\000' ' ' < "/proc/$pid/cmdline" 2>/dev/null)"
  case "$cmd" in *"/jffs/scripts/vpn_ipcatcher.real.sh run"*) return 0 ;; esac
  return 1
}


set_runtime_state(){
  mkdir -p "$CACHE_DIR" 2>/dev/null
  printf '%s\n' "$1" > "$STATUS_FILE"
}

json_safe(){
  v="$1"
  v=$(printf '%s' "$v" | ${TR:-tr} '\r\n' '  ')
  v=$(printf '%s' "$v" | ${SED:-sed} 's/\\/\\\\/g; s/"/\\"/g')
  printf '%s' "$v"
}

flow_snapshot_text(){
  load_config
  [ -n "$CT" ] || { echo "Conntrack niet gevonden."; return 0; }
  mkdir -p "$CACHE_DIR" 2>/dev/null
  curfile="${LIVE_FLOW_STATE}.webcur"
  tmpstate="${LIVE_FLOW_STATE}.webnew"
  : > "$curfile"
  : > "$tmpstate"

  printf "%-12s %-15s %-15s %-5s %-5s %-5s %s\n" "Bytes" "Source" "Destination" "Port" "Cand" "Final" "Hint"

  $CT -L 2>/dev/null | $AWK -v ports="$PORTS" '
    BEGIN { m=split(ports,pa,","); for(i=1;i<=m;i++) if(pa[i] != "") portok[pa[i]]=1 }
    /^(tcp|udp)/ && /bytes=/ {
      src=""; dst=""; dport=""; bytes=0
      for(i=1;i<=NF;i++){
        if($i ~ /^src=/ && src=="") { src=$i; sub(/^src=/,"",src) }
        if($i ~ /^dst=/ && dst=="") { dst=$i; sub(/^dst=/,"",dst) }
        if($i ~ /^dport=/ && dport=="") { dport=$i; sub(/^dport=/,"",dport) }
        if($i ~ /^bytes=/) { b=$i; sub(/^bytes=/,"",b); bytes+=b }
      }
      if(src=="" || dst=="" || dport=="") next
      if(!(dport in portok)) next
      key=src"|"dst"|"dport
      total[key]+=bytes
    }
    END { for(k in total){ split(k,a,"|"); print a[1], a[2], a[3], total[k] } }
  ' > "$curfile"

  while IFS=' ' read -r src dst dport bytes; do
    [ -z "$dst" ] && continue
    key="${src}|${dst}|${dport}"
    prev=""
    [ -f "$LIVE_FLOW_STATE" ] && prev="$($AWK -v k="$key" '$1==k {print $2; exit}' "$LIVE_FLOW_STATE" 2>/dev/null)"
    [ -z "$prev" ] && prev=0
    delta=$((bytes - prev)); [ "$delta" -lt 0 ] && delta="$bytes"
    printf '%s %s\n' "$key" "$bytes" >> "$tmpstate"
    printf '%012d %s %s %s\n' "$bytes" "$src" "$dst" "$dport"
  done < "$curfile" | sort -k1,1nr | head -25 | while IFS=' ' read -r bytes src dst dport; do
    cand="no"; final="no"; hint="watch"
    $IPSET test "$CAND_SET" "$dst" >/dev/null 2>&1 && cand="yes"
    $IPSET test "$IPSET_NAME" "$dst" >/dev/null 2>&1 && final="yes"
    ip_is_excluded "$dst" && hint="excluded-range"
    printf "%-12s %-15s %-15s %-5s %-5s %-5s %s\n" "$bytes" "$src" "$dst" "$dport" "$cand" "$final" "$hint"
  done

  mv "$tmpstate" "$LIVE_FLOW_STATE" 2>/dev/null
  rm -f "$curfile" 2>/dev/null
}

live_flow_snapshot_text(){
  flow_snapshot_text
}

write_web_status(){
  if [ -x "$WEBUI_HELPER" ]; then
    "$WEBUI_HELPER" publish >/dev/null 2>&1
    return 0
  fi
  load_config
  mkdir -p "$(dirname "$WEB_STATUS_FILE")" 2>/dev/null
  now="$(date '+%F %T')"
  engine_pid="-"
  promote_pid="-"
  runtime_state=""
  [ -f "$ENGINE_PIDFILE" ] && engine_pid="$(cat "$ENGINE_PIDFILE" 2>/dev/null)"
  [ -f "$PROMOTE_PIDFILE" ] && promote_pid="$(cat "$PROMOTE_PIDFILE" 2>/dev/null)"
  [ -f "$STATUS_FILE" ] && runtime_state="$(cat "$STATUS_FILE" 2>/dev/null)"
  if [ -n "$engine_pid" ] && [ "$engine_pid" != "-" ] && is_pid_alive "$engine_pid"; then
    engine_state="running"
  else
    engine_state="stopped"
    engine_pid="-"
  fi
  td_count="$(tcpdump_count)"
  cand_count="$(ipset_member_count "$CAND_SET")"
  final_count="$(ipset_member_count "$IPSET_NAME")"
  resolved_count="$([ -f "$CACHE_EXCLUDE_IPS" ] && wc -l < "$CACHE_EXCLUDE_IPS" 2>/dev/null || echo 0)"
  exclude_net_count="$($IPSET list "$EXCLUDE_NET_SET" 2>/dev/null | ${AWK:-awk} '/^Members:/ {m=1; next} m && NF {c++} END{print c+0}')"
  status_text="$(status_report 2>/dev/null | ${TR:-tr} '\r\n' '  ')"
  log_text="$(${TAIL:-tail} -n 20 "$LOGFILE" 2>/dev/null | ${TR:-tr} '\r\n' '  ')"
  candidate_text="$(show_ipset_compact "$CAND_SET" 2>/dev/null | ${TR:-tr} '\r\n' '  ')"
  final_text="$(show_ipset_compact "$IPSET_NAME" 2>/dev/null | ${TR:-tr} '\r\n' '  ')"
  flows_text="$(live_flow_snapshot_text 2>/dev/null | ${TR:-tr} '\r\n' '  ')"
  resolved_text="$([ -f "$CACHE_EXCLUDE_IPS" ] && ${CAT:-cat} "$CACHE_EXCLUDE_IPS" 2>/dev/null | ${TR:-tr} '\r\n' '  ')"
  exclude_net_text="$($IPSET list "$EXCLUDE_NET_SET" 2>/dev/null | ${TR:-tr} '\r\n' '  ')"
  tmp="${WEB_STATUS_FILE}.$$"
  {
    printf '{\n'
    printf '  "version":"%s",\n' "$(json_safe '2.8.2')"
    printf '  "last_update":"%s",\n' "$(json_safe "$now")"
    printf '  "engine":"%s",\n' "$(json_safe "$engine_state")"
    printf '  "engine_pid":"%s",\n' "$(json_safe "$engine_pid")"
    printf '  "runtime_state":"%s",\n' "$(json_safe "$runtime_state")"
    printf '  "promote_pid":"%s",\n' "$(json_safe "$promote_pid")"
    printf '  "tcpdump_count":"%s",\n' "$(json_safe "$td_count")"
    printf '  "candidate_count":"%s",\n' "$(json_safe "$cand_count")"
    printf '  "final_count":"%s",\n' "$(json_safe "$final_count")"
    printf '  "resolved_count":"%s",\n' "$(json_safe "$resolved_count")"
    printf '  "exclude_net_count":"%s",\n' "$(json_safe "$exclude_net_count")"
    printf '  "exclude_net_set":"%s",\n' "$(json_safe "$EXCLUDE_NET_SET")"
    printf '  "ipset_name":"%s",\n' "$(json_safe "$IPSET_NAME")"
    printf '  "candidate_set":"%s",\n' "$(json_safe "$CAND_SET")"
    printf '  "config":{\n'
    printf '    "INTERFACES":"%s",\n' "$(json_safe "$INTERFACES")"
    printf '    "IPSET_NAME":"%s",\n' "$(json_safe "$IPSET_NAME")"
    printf '    "PORTS":"%s",\n' "$(json_safe "$PORTS")"
    printf '    "PROMOTE_MODE":"%s",\n' "$(json_safe "$PROMOTE_MODE")"
    printf '    "MIN_AGE":"%s",\n' "$(json_safe "$MIN_AGE")"
    printf '    "MIN_BYTES":"%s",\n' "$(json_safe "$MIN_BYTES")"
    printf '    "CANDIDATE_TIMEOUT":"%s",\n' "$(json_safe "$CANDIDATE_TIMEOUT")"
    printf '    "FINAL_TIMEOUT":"%s",\n' "$(json_safe "$FINAL_TIMEOUT")"
    printf '    "STREAM_FLOW_SCAN":"%s",\n' "$(json_safe "$STREAM_FLOW_SCAN")"
    printf '    "SOURCE_IPS":"%s",\n' "$(json_safe "$SOURCE_IPS")"
    printf '    "STREAM_MIN_BYTES":"%s",\n' "$(json_safe "$STREAM_MIN_BYTES")"
    printf '    "STREAM_MIN_DELTA":"%s",\n' "$(json_safe "$STREAM_MIN_DELTA")"
    printf '    "STREAM_FLOW_TARGET":"%s",\n' "$(json_safe "$STREAM_FLOW_TARGET")"
    printf '    "EXCLUDE_DOMAINS":"%s",\n' "$(json_safe "$EXCLUDE_DOMAINS")"
    printf '    "EXCLUDE_IPS":"%s",\n' "$(json_safe "$EXCLUDE_IPS")"
    printf '    "EXCLUDE_NETS":"%s",\n' "$(json_safe "$EXCLUDE_NETS")"
    printf '    "EXCLUDE_RESOLVE_CACHE":"%s",\n' "$(json_safe "$EXCLUDE_RESOLVE_CACHE")"
    printf '    "EXCLUDE_RESOLVE_EVERY":"%s",\n' "$(json_safe "$EXCLUDE_RESOLVE_EVERY")"
    printf '    "REVERSE_DNS_CHECK":"%s",\n' "$(json_safe "$REVERSE_DNS_CHECK")"
    printf '    "CAPTURE_GENERIC_HOSTNAMES":"%s",\n' "$(json_safe "$CAPTURE_GENERIC_HOSTNAMES")"
    printf '    "ALLOW_EXTERNAL_DNS":"%s",\n' "$(json_safe "$ALLOW_EXTERNAL_DNS")"
    printf '    "EXTERNAL_DNS_SERVER":"%s"\n' "$(json_safe "$EXTERNAL_DNS_SERVER")"
    printf '  },\n'
    printf '  "status_text":"%s",\n' "$(json_safe "$status_text")"
    printf '  "log_text":"%s",\n' "$(json_safe "$log_text")"
    printf '  "candidate_text":"%s",\n' "$(json_safe "$candidate_text")"
    printf '  "final_text":"%s",\n' "$(json_safe "$final_text")"
    printf '  "flows_text":"%s",\n' "$(json_safe "$flows_text")"
    printf '  "resolved_text":"%s",\n' "$(json_safe "$resolved_text")"
    printf '  "exclude_net_text":"%s"\n' "$(json_safe "$exclude_net_text")"
    printf '}\n'
  } > "$tmp"
  mv "$tmp" "$WEB_STATUS_FILE"
}

engine_run_pids(){
  # Match uitsluitend echte engine/worker-processen met het argument "run".
  # De oude ps-match op elk proces met "vpn_ipcatcher" doodde ook WebUI-
  # helpers en gelijktijdige restart-acties, waardoor restarts elkaar konden
  # onderbreken en de resolvercache soms verdween.
  for proc in /proc/[0-9]*; do
    [ -r "$proc/cmdline" ] || continue
    pid="${proc##*/}"
    [ "$pid" = "$$" ] && continue
    cmd="$($TR '\000' ' ' < "$proc/cmdline" 2>/dev/null)"
    case "$cmd" in
      *"/jffs/scripts/vpn_ipcatcher.real.sh run"*|*"/jffs/scripts/vpn_ipcatcher.sh run"*)
        echo "$pid"
        ;;
    esac
  done
}

hard_stop_all_instances(){
  vpids="$(engine_run_pids)"
  for p in $vpids; do
    [ -n "$p" ] && kill_process_tree "$p"
  done

  sleep 1

  for p in $vpids; do
    is_pid_alive "$p" && kill -9 "$p" 2>/dev/null
  done
}

kill_process_tree(){
  # Kill only descendants of our recorded workers, never a generic tcpdump match.
  (
    parent="$1"
    case "$parent" in ''|*[!0-9]*|0|1) exit 0 ;; esac
    [ "$parent" = "$$" ] && exit 0
    for child_proc in /proc/[0-9]*; do
      [ -r "$child_proc/status" ] || continue
      child_parent="$($AWK '/^PPid:/ {print $2}' "$child_proc/status" 2>/dev/null)"
      [ "$child_parent" = "$parent" ] || continue
      kill_process_tree "${child_proc##*/}"
    done
    kill "$parent" 2>/dev/null || true
  )
}


cleanup_stale_state(){
  stale=0

  if [ -f "$LOCK" ]; then
    pid="$(cat "$LOCK" 2>/dev/null)"
    is_pid_alive "$pid" || stale=1
  fi

  if [ -f "$ENGINE_PIDFILE" ]; then
    pid="$(cat "$ENGINE_PIDFILE" 2>/dev/null)"
    is_pid_alive "$pid" || stale=1
  fi

  if [ "$stale" = "1" ]; then
    log "Stale state gevonden; oude lock/pidfiles worden opgeschoond"
    kill_pid_list "$PROMOTE_PIDFILE"
    kill_pid_list "$CAP_PIDFILE"
    rm -f "$LOCK" "$ENGINE_PIDFILE" "$PROMOTE_PIDFILE" "$CAP_PIDFILE"
  fi
}

start_promote_worker(){
  (
    last_promote=0
    last_fixed=0
    while true; do
      check_learning_route
      fixed_now="$(current_epoch)"
      if [ "$((fixed_now - last_fixed))" -ge 60 ] || [ "$fixed_now" -lt "$last_fixed" ]; then
        # Router rules can change at any time (WebUI, DVR menu); re-read them
        # every minute, purge only when something actually changed.
        refresh_lan_networks
        if refresh_fixed_routes auto && [ "$FIXED_ROUTES_CHANGED" = 1 ]; then
          purge_fixed_from_sets
        fi
        prune_caches
        last_fixed="$fixed_now"
      fi
      flow_scan_candidates
      promote_deferred
      now="$(current_epoch)"
      if [ "$((now - last_promote))" -ge "$PROMOTE_EVERY" ]; then
        promote_candidates
        last_promote="$now"
      fi
      sleep "$STREAM_SCAN_EVERY"
    done
  ) &
  PROMOTE_PID=$!
  echo "$PROMOTE_PID" > "$PROMOTE_PIDFILE"
  log "Promote worker gestart pid=$PROMOTE_PID"
}

start_capture_workers(){
  : > "$CAP_PIDFILE"
  CAP_PIDS=""
  for i in $INTERFACES; do
    (
      capture_iface "$i"
    ) &
    pid="$!"
    CAP_PIDS="$CAP_PIDS $pid"
    record_cap_pid "$pid"
    log "Capture worker gestart iface=$i pid=$pid"
  done
  if [ -n "$TCPDUMP" ]; then
    ( dns_name_worker ) &
    pid="$!"
    CAP_PIDS="$CAP_PIDS $pid"
    record_cap_pid "$pid"
    log "DNS-namen worker gestart pid=$pid"
  fi
}

# Read the DNS answers the router sends to clients (udp source port 53) and
# remember which IPv4 address belongs to which name. tcpdump -vv shows the
# question ("A? name.") with the answers ("A 1.2.3.4"); a header line may
# carry the timestamp on its own, so it is remembered across lines. Each
# pair is written at most every 5 minutes; the file is reopened per write
# so pruning by the promote worker cannot strand the writer.
dns_name_worker(){
  while true; do
    "$TCPDUMP" -i any -nn -tt -l -vv -s 1500 'udp and src port 53' 2>/dev/null | $AWK -v out="$DNS_NAMES" '
      function public(s,   a, n, i) {
        n = split(s, a, "."); if (n != 4) return 0
        for (i = 1; i <= 4; i++) if (a[i] !~ /^[0-9]+$/ || a[i] + 0 > 255) return 0
        if (a[1] == 10 || a[1] == 127 || a[1] == 0 || (a[1] == 192 && a[2] == 168) || (a[1] == 172 && a[2] >= 16 && a[2] <= 31) || (a[1] == 169 && a[2] == 254)) return 0
        return 1
      }
      $1 ~ /^[0-9]+\.[0-9]+$/ { stamp = $1; sub(/\..*/, "", stamp) }
      {
        if (stamp == "") next
        q = ""
        for (i = 1; i < NF; i++) if ($i == "A?") { q = tolower($(i + 1)); sub(/[.,]$/, "", q); break }
        if (q == "" || length(q) > 253 || q !~ /^[a-z0-9_.-]+\.[a-z0-9-]+$/) next
        for (i = 1; i < NF; i++) if ($i == "A") {
          a = $(i + 1); sub(/,$/, "", a)
          if (!public(a)) continue
          key = a " " q
          if ((key in last) && stamp - last[key] < 300) continue
          last[key] = stamp
          if (++written > 20000) { delete last; written = 0 }
          print a, stamp, q >> out
          close(out)
        }
      }'
    sleep 30
  done
}

count_alive_pids_in_file(){
  file="$1"
  count=0
  [ -f "$file" ] || { echo 0; return; }
  for p in $(cat "$file" 2>/dev/null); do
    is_pid_alive "$p" && count=$((count+1))
  done
  echo "$count"
}

ensure_workers_alive(){
  alive_promote=0
  alive_capture=0

  if [ -f "$PROMOTE_PIDFILE" ]; then
    p="$(cat "$PROMOTE_PIDFILE" 2>/dev/null)"
    is_pid_alive "$p" && alive_promote=1
  fi

  alive_capture="$(count_alive_pids_in_file "$CAP_PIDFILE")"

  if [ "$alive_promote" -ne 1 ]; then
    log "Promote worker is weggevallen; opnieuw starten"
    kill_pid_list "$PROMOTE_PIDFILE"
    rm -f "$PROMOTE_PIDFILE"
    start_promote_worker
  fi

  expected_caps=0
  for _i in $INTERFACES; do
    expected_caps=$((expected_caps+1))
  done
  # The DNS-name worker is tracked with the capture workers.
  [ -n "$TCPDUMP" ] && expected_caps=$((expected_caps+1))

  if [ "$alive_capture" -lt "$expected_caps" ]; then
    # USB/Entware gone: wait quietly. Existing routes in the final set stay.
    if [ -z "$TCPDUMP" ] || [ ! -x "$TCPDUMP" ]; then refind_bins; fi
    if capture_reason="$(prereq_problem_text)"; then
      note_prereq_problem "$capture_reason"
      return 0
    fi
    if [ -f "$PREREQ_STATUS" ]; then
      rm -f "$PREREQ_STATUS"
      log "Hersteld: Entware en tcpdump zijn weer beschikbaar; capture wordt opnieuw gestart."
    fi
    log "Een of meer capture workers zijn weggevallen ($alive_capture/$expected_caps); opnieuw starten"
    kill_pid_list "$CAP_PIDFILE"
    rm -f "$CAP_PIDFILE"
    start_capture_workers
  fi
}

write_pidfiles(){
  mkdir -p "$PIDDIR" 2>/dev/null
  echo "$$" > "$ENGINE_PIDFILE"
  : > "$CAP_PIDFILE"
}

record_cap_pid(){
  mkdir -p "$PIDDIR" 2>/dev/null
  echo "$1" >> "$CAP_PIDFILE"
}

kill_pid_list(){
  file="$1"
  [ -f "$file" ] || return 0
  for p in $(cat "$file" 2>/dev/null); do
    [ -n "$p" ] && kill_process_tree "$p"
  done
}

cleanup(){
  [ "$STOPPING" = "1" ] && exit 0
  STOPPING=1

  log "cleanup aangeroepen STOPPING=$STOPPING pid=$$ parent=$PPID"

  # A retired engine must not remove PID files and workers of its replacement.
  current_owner="$(cat "$ENGINE_PIDFILE" 2>/dev/null)"
  if [ "$current_owner" != "$$" ]; then
    log "cleanup non-owner pid=$$ owner=${current_owner:-none}; only stopping local workers"
    [ -n "$PROMOTE_PID" ] && kill "$PROMOTE_PID" 2>/dev/null
    for p in $CAP_PIDS; do kill "$p" 2>/dev/null; done
    exit 0
  fi

  [ -n "$PROMOTE_PID" ] && kill "$PROMOTE_PID" 2>/dev/null
  for p in $CAP_PIDS; do
    kill "$p" 2>/dev/null
  done
  # Clean stop: keep the latest list. Power loss skips this, which is why
  # the engine also saves periodically.
  save_final_set force || :

  kill_pid_list "$PROMOTE_PIDFILE"
  kill_pid_list "$CAP_PIDFILE"
  sleep 1
  kill_pid_list "$PROMOTE_PIDFILE"
  kill_pid_list "$CAP_PIDFILE"

  for p in $CAP_PIDS; do
    is_pid_alive "$p" && kill -9 "$p" 2>/dev/null
  done
  [ -n "$PROMOTE_PID" ] && is_pid_alive "$PROMOTE_PID" && kill -9 "$PROMOTE_PID" 2>/dev/null

  rm -f "$LOCK" "$ENGINE_PIDFILE" "$PROMOTE_PIDFILE" "$CAP_PIDFILE" "$STATUS_FILE" "$WEB_STATUS_FILE"

  log "Script gestopt"
  exit 0
}

valid_ipv4(){
  ip="$1"
  echo "$ip" | $GREP -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}$' || return 1
  OLDIFS="$IFS"; IFS='.'; set -- $ip; IFS="$OLDIFS"
  for o in "$@"; do
    [ "$o" -ge 0 ] 2>/dev/null || return 1
    [ "$o" -le 255 ] 2>/dev/null || return 1
  done
  return 0
}

ip_is_base_excluded(){
  ip="$1"
  valid_ipv4 "$ip" || return 0

  # Nooit DNS-resolver/gateway-achtige ruis toevoegen.
  for ex in $SYSTEM_EXCLUDE_IPS $EXCLUDE_IPS; do
    [ "$ip" = "$ex" ] && return 0
  done

  # Lokale/private/reserved IPs horen niet in een VPN Director streaming-ipset.
  case "$ip" in
    0.*|10.*|127.*|169.254.*|192.168.*|192.0.2.*|198.18.*|198.19.*|198.51.100.*|203.0.113.*|224.*|225.*|226.*|227.*|228.*|229.*|230.*|231.*|232.*|233.*|234.*|235.*|236.*|237.*|238.*|239.*|255.255.255.255) return 0 ;;
  esac

  # 172.16.0.0/12 en 100.64.0.0/10 uitsluiten.
  OLDIFS="$IFS"; IFS='.'; set -- $ip; IFS="$OLDIFS"
  first="$1"; second="$2"; third="$3"
  # Match the protected Google/YouTube edge before any dynamic ipset is ready.
  # Invalid octets were already rejected by valid_ipv4 above.
  if [ "$first" = 136 ] && [ "$second" = 22 ] &&
     [ "$third" -ge 128 ] && [ "$third" -le 159 ]; then return 0; fi
  if [ "$first" = "172" ] && [ "$second" -ge 16 ] 2>/dev/null && [ "$second" -le 31 ] 2>/dev/null; then return 0; fi
  if [ "$first" = "100" ] && [ "$second" -ge 64 ] 2>/dev/null && [ "$second" -le 127 ] 2>/dev/null; then return 0; fi

  return 1
}

ip_in_resolved_exclude_cache(){
  ip="$1"
  [ "$EXCLUDE_RESOLVE_CACHE" = "yes" ] || return 1
  [ -f "$CACHE_EXCLUDE_IPS" ] || return 1
  $AWK -v ip="$ip" -v domains="$EXCLUDE_DOMAINS" '
    BEGIN {n=split(tolower(domains),items,/ +/);for(i=1;i<=n;i++)enabled[items[i]]=1}
    $1==ip && enabled[tolower($2)] {found=1}
    END{exit found?0:1}' "$CACHE_EXCLUDE_IPS" 2>/dev/null
}

valid_cidr(){
  net="$1"
  echo "$net" | $GREP -Eq '^[0-9]{1,3}(\.[0-9]{1,3}){3}/[0-9]{1,2}$' || return 1
  ip="${net%/*}"; mask="${net#*/}"
  valid_ipv4 "$ip" || return 1
  [ "$mask" -ge 0 ] 2>/dev/null || return 1
  [ "$mask" -le 32 ] 2>/dev/null || return 1
  return 0
}

ensure_exclude_net_set(){
  [ -n "$IPSET" ] || return 1
  [ -n "$EXCLUDE_NET_SET" ] || EXCLUDE_NET_SET="${IPSET_NAME}_exclude"
  $IPSET list "$EXCLUDE_NET_SET" >/dev/null 2>&1 && return 0
  $IPSET create "$EXCLUDE_NET_SET" hash:net family inet comment >/dev/null 2>&1 || \
    $IPSET create "$EXCLUDE_NET_SET" hash:net family inet >/dev/null 2>&1
}

rebuild_exclude_net_set(){
  load_config || return 1
  [ -n "$IPSET" ] || return 1
  ensure_exclude_net_set || return 1
  # Unique per worker: the promote worker and a background provider refresh
  # share $$ and could otherwise collide on the temporary set name.
  exclude_owner="$(exec sh -c 'echo $PPID' 2>/dev/null)"
  TEMP_SEQ=$((TEMP_SEQ+1))
  exclude_build="vpnipc_ex_${exclude_owner:-$$}_$TEMP_SEQ"
  exclude_comment=""
  $IPSET save "$EXCLUDE_NET_SET" 2>/dev/null | $GREP -q ' comment' && exclude_comment=comment
  $IPSET create "$exclude_build" hash:net family inet $exclude_comment >/dev/null 2>&1 || return 1
  for net in $SYSTEM_EXCLUDE_NETS $EXCLUDE_NETS; do
    valid_cidr "$net" || { log "Skip invalid EXCLUDE_NETS entry: $net"; continue; }
    if ! $IPSET add "$exclude_build" "$net" -exist >/dev/null 2>&1; then
      $IPSET destroy "$exclude_build" >/dev/null 2>&1
      return 1
    fi
  done
  # Merge provider-owned network prefixes into the private non-routing exclude IPSet.
  if [ "$PROVIDER_RANGE_AUTO" = yes ] && [ -r "$PROVIDER_CACHE" ]; then
    provider_restore="$(make_temp_file "$CACHE_DIR/provider-restore")" ||
      { $IPSET destroy "$exclude_build" >/dev/null 2>&1; return 1; }
    while read -r pname cidr extra; do
      case "$pname" in ''|'#'*) continue ;; esac
      [ -z "$extra" ] || { rm -f "$provider_restore"; $IPSET destroy "$exclude_build" >/dev/null 2>&1; return 1; }
      provider_is_selected "$pname" || continue
      printf 'add %s %s -exist\n' "$exclude_build" "$cidr" >> "$provider_restore"
    done < "$PROVIDER_CACHE"
    if [ -s "$provider_restore" ]; then
      $IPSET restore -exist < "$provider_restore" >/dev/null 2>&1 ||
        { rm -f "$provider_restore"; $IPSET destroy "$exclude_build" >/dev/null 2>&1; return 1; }
    fi
    rm -f "$provider_restore"
  fi
  # Keep the previous exclusions active until the entire replacement is ready.
  $IPSET swap "$EXCLUDE_NET_SET" "$exclude_build" >/dev/null 2>&1
  exclude_result=$?
  $IPSET destroy "$exclude_build" >/dev/null 2>&1
  return "$exclude_result"
}


# A selected service expands to its own BGP origin ASNs, NOT to shared hosting.
provider_is_selected(){
  pname="$1"
  case "$pname" in
    google)  pdomains="google.com youtube.com googlevideo.com googleapis.com android.com dl.google.com" ;;
    netflix) pdomains="netflix.com nflxvideo.net nflxso.net" ;;
    meta)    pdomains="facebook.com whatsapp.com instagram.com" ;;
    github)  pdomains="github.com githubusercontent.com githubassets.com" ;;
    apple)   pdomains="apple.com icloud.com mzstatic.com" ;;
    *) return 1 ;;
  esac
  for pdomain in $pdomains; do
    case " $EXCLUDE_DOMAINS " in *" $pdomain "*) return 0 ;; esac
  done
  return 1
}

# Source: owners' peering records; shared AWS/Azure/Fastly/Cloudflare ASNs excluded.
provider_asns(){
  case "$1" in
    google) echo "15169 36040 19527" ;;
    netflix) echo "2906 40027" ;;
    meta) echo "32934" ;;
    github) echo "36459" ;;
    apple) echo "714" ;;
    *) return 1 ;;
  esac
}

provider_cache_validate(){
  input="$1"
  [ -s "$input" ] || return 1
  # Efficient bounded single process even for 1000s of BGP prefixes.
  "$AWK" '
    NF != 2 {bad=1;exit}
    $1 !~ /^(google|netflix|meta|github|apple)$/ {bad=1;exit}
    {
      n=split($2,cidr,"/")
      if(n!=2 || cidr[2]!~/^[0-9]+$/ || cidr[2]+0<8 || cidr[2]+0>32) {bad=1;exit}
      n=split(cidr[1],octet,".")
      if(n!=4) {bad=1;exit}
      for(i=1;i<=4;i++) if(octet[i]!~/^[0-9]+$/ || octet[i]+0>255) {bad=1;exit}
      if(++count>30000) {bad=1;exit}
    }
    END {if(bad || count<1) exit 1}
  ' "$input"
}

# A refresh interrupted by an engine restart must not block all later
# refreshes. The lock records its owner; a dead owner or an age above
# 15 minutes makes the lock stale.
provider_lock_acquire(){
  provider_owner="$(exec sh -c 'echo $PPID' 2>/dev/null)"
  [ -n "$provider_owner" ] || provider_owner="$$"
  if mkdir "$PROVIDER_LOCK" 2>/dev/null; then
    echo "$provider_owner" > "$PROVIDER_LOCK/pid" 2>/dev/null
    return 0
  fi
  provider_lock_pid="$(cat "$PROVIDER_LOCK/pid" 2>/dev/null)"
  provider_lock_age="$(path_age_seconds "$PROVIDER_LOCK" 2>/dev/null || echo 0)"
  provider_lock_stale=0
  case "$provider_lock_pid" in
    ''|*[!0-9]*) [ "${provider_lock_age:-0}" -gt 120 ] 2>/dev/null && provider_lock_stale=1 ;;
    *) kill -0 "$provider_lock_pid" 2>/dev/null || provider_lock_stale=1 ;;
  esac
  [ "${provider_lock_age:-0}" -gt 900 ] 2>/dev/null && provider_lock_stale=1
  [ "$provider_lock_stale" = 1 ] || return 1
  log "Provider-lock was achtergebleven (pid=${provider_lock_pid:-onbekend}); opgeruimd"
  rm -rf "$PROVIDER_LOCK" 2>/dev/null
  mkdir "$PROVIDER_LOCK" 2>/dev/null || return 1
  echo "$provider_owner" > "$PROVIDER_LOCK/pid" 2>/dev/null
}
provider_lock_release(){ rm -rf "$PROVIDER_LOCK" 2>/dev/null; }

refresh_provider_ranges(){
  mode="$1"
  load_config || return 1
  [ "$PROVIDER_RANGE_AUTO" = yes ] || return 0
  now="$(current_epoch)"
  case "$now" in ''|*[!0-9]*) return 1 ;; esac
  old="$(cat "$PROVIDER_CACHE_TS" 2>/dev/null || true)"
  lasttry="$(cat "$PROVIDER_ATTEMPT" 2>/dev/null || true)"
  case "$old" in ''|*[!0-9]*) old=0 ;; esac
  case "$lasttry" in ''|*[!0-9]*) lasttry=0 ;; esac
  if [ "$mode" != force ] && [ -s "$PROVIDER_CACHE" ] &&
     [ $((now-old)) -ge 0 ] && [ $((now-old)) -lt 86400 ]; then return 0; fi
  if [ "$mode" != force ] && [ $((now-lasttry)) -ge 0 ] &&
     [ $((now-lasttry)) -lt 3600 ]; then return 0; fi
  provider_lock_acquire || return 0
  echo "$now" > "$PROVIDER_ATTEMPT"
  mkdir -p "$(dirname "$PROVIDER_CACHE")" "$CACHE_DIR" 2>/dev/null
  # Only the lock holder creates these work directories, so leftovers from
  # an interrupted refresh (engine restart, watchdog) are safe to remove.
  rm -rf "$CACHE_DIR"/providers.* 2>/dev/null
  work="$(make_temp_dir "$CACHE_DIR/providers")" || { provider_lock_release; return 1; }
  result=0
  : > "$work/combined"
  for service in google netflix meta github apple; do
    provider_is_selected "$service" || continue
    : > "$work/$service"
    failed=0
    if [ -z "$CURL" ] || [ -z "$JQ" ]; then
      failed=1
    else
      for asn in $(provider_asns "$service"); do
        url="https://stat.ripe.net/data/announced-prefixes/data.json?resource=AS$asn"
        if ! "$CURL" -fsSL --connect-timeout 5 --max-time 20 "$url" -o "$work/result"; then
          failed=1; break
        fi
        if ! "$JQ" -e '.status == "ok" and (.data.prefixes | type == "array")' "$work/result" >/dev/null 2>&1; then
          failed=1; break
        fi
        "$JQ" -r '.data.prefixes[]?.prefix // empty | select(contains("."))' "$work/result" |
          "$AWK" -v p="$service" '{print p, $0}' >> "$work/$service"
      done
    fi
    if [ "$failed" -ne 0 ] || [ ! -s "$work/$service" ]; then
      result=1
      "$AWK" -v p="$service" '$1==p && NF==2 {print}' "$PROVIDER_CACHE" 2>/dev/null > "$work/$service" || :
      log "Provider lookup failed for $service, existing prefixes retained"
    fi
    cat "$work/$service" >> "$work/combined"
  done
  LC_ALL=C sort -u "$work/combined" > "$work/validated"
  if ! provider_cache_validate "$work/validated"; then
    log "Invalid provider prefix feed, existing exclusions retained"
    result=1
  else
    chmod 600 "$work/validated"
    if mv "$work/validated" "$PROVIDER_CACHE"; then
      [ "$result" -ne 0 ] || echo "$now" > "$PROVIDER_CACHE_TS"
      rebuild_exclude_net_set ||
        { log "Provider IPSet update failed, previous set retained"; result=1; }
      log "Provider network prefixes: $(wc -l < "$PROVIDER_CACHE"), result=$result"
    else
      result=1
    fi
  fi
  rm -rf "$work"
  provider_lock_release
  return "$result"
}

show_provider_ranges(){
  load_config || return 1
  echo "Provider-owned range lookup: $PROVIDER_RANGE_AUTO"
  if [ ! -f "$PROVIDER_CACHE" ]; then
    echo "Nog geen prefix-cache: gebruik provider-ranges-refresh"
    return 0
  fi
  echo "Laatste volledige update (Unix): $(cat "$PROVIDER_CACHE_TS" 2>/dev/null)"
  "$AWK" 'NF==2 {n[$1]++} END {for(k in n) print k ": " n[k] " prefixes"}' "$PROVIDER_CACHE"
  for p in google netflix meta github apple; do
    if provider_is_selected "$p"; then echo "$p: aan"; else echo "$p: uit"; fi
  done
}

ip_in_exclude_net_set(){
  ip="$1"
  valid_ipv4 "$ip" || return 1
  [ -n "$IPSET" ] || return 1
  [ -n "$EXCLUDE_NET_SET" ] || EXCLUDE_NET_SET="${IPSET_NAME}_exclude"
  $IPSET test "$EXCLUDE_NET_SET" "$ip" >/dev/null 2>&1
}

# ---------------------------------------------------------------------------
# Fixed routes. Destinations and devices the user already routes explicitly
# (Merlin VPN Director, or a Domain VPN Routing policy) are never learned:
# those rules already decide VPN or WAN, so IP Catcher stays out of the way.
# ---------------------------------------------------------------------------
ipset_names(){
  $IPSET -n list 2>/dev/null && return 0
  $IPSET list -t 2>/dev/null | $AWK '$1=="Name:" {print $2}'
}

# Shared by capture, restore and the single conntrack pass for byte promotion.
# Use integer division, including on BusyBox awk without math extensions.
director_awk='
  function ipv4_number(ip, a) {
    if (split(ip, a, /[.]/) != 4) return -1
    return ((a[1]*256+a[2])*256+a[3])*256+a[4]
  }
  function in_network(ip, net, parts, block, i) {
    if (index(net,"/") == 0) return ip == net
    split(net, parts, "/")
    block=1
    for (i=parts[2]; i<32; i++) block*=2
    return ipv4_number(ip)>=0 && int(ipv4_number(ip)/block)==int(ipv4_number(parts[1])/block)
  }
  BEGIN {
    while ((getline rule < rules) > 0) {
      split(rule, fields, " ")
      if (fields[1]=="src") devices[++nd]=fields[2]
      if (fields[1]=="pair") { localnet[++np]=fields[2]; remotenet[np]=fields[3] }
    }
    close(rules)
  }
  function director_fixed(client, remote, i) {
    for (i=1; i<=nd; i++) if (in_network(client, devices[i])) return 1
    for (i=1; i<=np; i++)
      if (in_network(client, localnet[i]) && in_network(remote, remotenet[i])) return 1
    return 0
  }
'

director_pair_matches(){
  [ -s "$CACHE_DIR/fixed_director" ] || return 1
  $AWK -v rules="$CACHE_DIR/fixed_director" -v client="$1" -v remote="$2" \
    "$director_awk"' BEGIN { exit !director_fixed(client,remote) }'
}

vpndirector_rules_text(){
  if [ -r "$VPNDIRECTOR_RULES" ]; then
    cat "$VPNDIRECTOR_RULES" 2>/dev/null
  elif nvram_bin="$(find_bin /bin/nvram /usr/sbin/nvram /sbin/nvram)"; then
    "$nvram_bin" get vpndirector_rulelist 2>/dev/null
  fi
}

# Keep source + destination pairs together. Only unrestricted destinations
# become global exclusions. Print "src <ip|cidr>"
# for device-wide rules (local address, no remote). Disabled rules are
# ignored; WAN rules count too, they are an explicit routing decision.
# Format per rule: <enable>description>localIP>remoteIP>interface
vpndirector_fixed_entries(){
  vpndirector_rules_text | $AWK '
    function valid(v,   n, a, i, parts) {
      if (index(v, "/")) {
        split(v, parts, "/"); v = parts[1]
        if (parts[2] !~ /^[0-9]+$/ || parts[2] + 0 < 1 || parts[2] + 0 > 32) return 0
      }
      n = split(v, a, ".")
      if (n != 4) return 0
      for (i = 1; i <= 4; i++) if (a[i] !~ /^[0-9]+$/ || a[i] + 0 > 255) return 0
      return 1
    }
    BEGIN { RS = "<" }
    {
      gsub(/[\r\n]/, "")
      if ($0 == "") next
      n = split($0, f, ">")
      if (n < 4 || f[1] != "1") next
      local = f[3]; remote = f[4]
      if (remote == "0.0.0.0/0" || remote == "0.0.0.0") remote = ""
      if (local == "0.0.0.0/0" || local == "0.0.0.0") local = ""
      if (remote != "") {
        if (!valid(remote)) next
        if (local == "") print "dst", remote
        else if (valid(local)) print "pair", local, remote
        next
      }
      if (local != "" && valid(local)) print "src", local
    }'
}

# Domain VPN Routing policies, excluding IP Catcher's own target list and
# IP Catcher-managed lists.
dvr_fixed_policies(){
  dvr_conf="$DVR_POLICY_DIR/domain_vpn_routing.conf"
  [ -r "$dvr_conf" ] || return 0
  $AWK -F '|' -v own="$IPSET_NAME" '
    NF >= 4 && $1 !~ /^#/ && $1 ~ /^[A-Za-z0-9_-]+$/ && $1 !~ /^VIPC-/ && "DVR-" $1 "-v4" != own {print $1}' "$dvr_conf"
}

fixed_routes_signature(){
  sig_input="$(make_temp_file "$CACHE_DIR/fixed-sig")" || return 1
  {
    vpndirector_rules_text || :
    echo "own=$IPSET_NAME"
    for fixed_policy in $(dvr_fixed_policies); do
      echo "policy=$fixed_policy"
      cat "$DVR_POLICY_DIR/policy_${fixed_policy}_domainlist" 2>/dev/null || :
    done
    ipset_names | $GREP '^DVR-.*-v4$' || :
  } 2>/dev/null > "$sig_input"
  # md5sum is always present on Asuswrt-Merlin; cksum as fallback.
  { md5sum < "$sig_input" || cksum < "$sig_input"; } 2>/dev/null | $AWK '{print $1}'
  rm -f "$sig_input"
}

replace_net_set(){
  target_set="$1"; entries_file="$2"
  $IPSET list "$target_set" >/dev/null 2>&1 ||
    $IPSET create "$target_set" hash:net family inet >/dev/null 2>&1 || return 1
  fixed_owner="$(exec sh -c 'echo $PPID' 2>/dev/null)"
  TEMP_SEQ=$((TEMP_SEQ+1))
  fixed_build="vpnipc_fx_${fixed_owner:-$$}_$TEMP_SEQ"
  $IPSET create "$fixed_build" hash:net family inet >/dev/null 2>&1 || return 1
  while IFS= read -r fixed_net; do
    [ -n "$fixed_net" ] || continue
    $IPSET add "$fixed_build" "$fixed_net" -exist >/dev/null 2>&1
  done < "$entries_file"
  $IPSET swap "$target_set" "$fixed_build" >/dev/null 2>&1
  fixed_swap_rc=$?
  $IPSET destroy "$fixed_build" >/dev/null 2>&1
  return "$fixed_swap_rc"
}

# Rebuild the fixed-route data only when the router configuration changed.
# Sets FIXED_ROUTES_CHANGED=1 after a rebuild.
refresh_fixed_routes(){
  FIXED_ROUTES_CHANGED=0
  [ -n "$IPSET" ] || return 1
  [ -n "$FIXED_DST_SET" ] || return 1
  mkdir -p "$CACHE_DIR" 2>/dev/null
  fixed_sig="$(fixed_routes_signature)" || fixed_sig=""
  if [ "${1:-auto}" != force ] && [ -n "$fixed_sig" ] &&
     [ "$fixed_sig" = "$(cat "$CACHE_FIXED_SIG" 2>/dev/null)" ] &&
     $IPSET list "$FIXED_DST_SET" >/dev/null 2>&1 &&
     [ -f "$CACHE_DIR/fixed_director" ] &&
     $IPSET list "$FIXED_SRC_SET" >/dev/null 2>&1; then
    return 0
  fi
  fixed_work="$(make_temp_dir "$CACHE_DIR/fixed")" || return 1
  vpndirector_fixed_entries > "$fixed_work/director"
  $AWK '$1=="dst" {print $2}' "$fixed_work/director" > "$fixed_work/dst"
  $AWK '$1=="src" {print $2}' "$fixed_work/director" > "$fixed_work/src"
  : > "$fixed_work/domains"
  : > "$fixed_work/sets"
  ipset_names > "$fixed_work/names"
  for fixed_policy in $(dvr_fixed_policies); do
    fixed_list="$DVR_POLICY_DIR/policy_${fixed_policy}_domainlist"
    if [ -f "$fixed_list" ] && [ ! -L "$fixed_list" ]; then
      $AWK '{
        d = tolower($1); sub(/^\*\./, "", d); sub(/^\./, "", d)
        if (d ~ /^[a-z0-9.-]+\.[a-z0-9-]+$/) print d
      }' "$fixed_list" >> "$fixed_work/domains"
    fi
    if $GREP -qx "DVR-${fixed_policy}-v4" "$fixed_work/names"; then
      echo "DVR-${fixed_policy}-v4" >> "$fixed_work/sets"
    fi
  done
  fixed_rc=0
  replace_net_set "$FIXED_DST_SET" "$fixed_work/dst" || fixed_rc=1
  replace_net_set "$FIXED_SRC_SET" "$fixed_work/src" || fixed_rc=1
  LC_ALL=C sort -u "$fixed_work/domains" > "$fixed_work/domains.sorted"
  mv -f "$fixed_work/domains.sorted" "$CACHE_FIXED_DOMAINS" || fixed_rc=1
  mv -f "$fixed_work/sets" "$CACHE_FIXED_SETS" || fixed_rc=1
  mv -f "$fixed_work/director" "$CACHE_DIR/fixed_director" || fixed_rc=1
  if [ "$fixed_rc" = 0 ]; then
    printf '%s\n' "$fixed_sig" > "$CACHE_FIXED_SIG"
    FIXED_ROUTES_CHANGED=1
    log "Vaste routes bijgewerkt: VPN Director bestemmingen=$(wc -l < "$fixed_work/dst" | $TR -d ' ') apparaten=$(wc -l < "$fixed_work/src" | $TR -d ' '), VPN Routing policies=$(wc -l < "$CACHE_FIXED_SETS" | $TR -d ' ') domeinen=$(wc -l < "$CACHE_FIXED_DOMAINS" | $TR -d ' ')"
  else
    rm -f "$CACHE_FIXED_SIG"
    log "Vaste routes konden niet volledig worden bijgewerkt; volgende scan opnieuw"
  fi
  rm -rf "$fixed_work"
  return "$fixed_rc"
}

# Destination already routed by VPN Director or another VPN Routing policy.
ip_is_fixed(){
  [ -n "$IPSET" ] && [ -n "$FIXED_DST_SET" ] || return 1
  $IPSET test "$FIXED_DST_SET" "$1" >/dev/null 2>&1 && return 0
  [ -s "$CACHE_FIXED_SETS" ] || return 1
  while IFS= read -r fixed_set; do
    [ -n "$fixed_set" ] || continue
    $IPSET test "$fixed_set" "$1" >/dev/null 2>&1 && return 0
  done < "$CACHE_FIXED_SETS"
  return 1
}

# Device that VPN Director already routes completely (local IP, no remote).
source_is_fixed(){
  [ -n "$1" ] && [ -n "$IPSET" ] && [ -n "$FIXED_SRC_SET" ] || return 1
  $IPSET test "$FIXED_SRC_SET" "$1" >/dev/null 2>&1
}

# Hostname listed (or a subdomain of one listed) in another VPN Routing policy.
domain_is_fixed(){
  [ -s "$CACHE_FIXED_DOMAINS" ] || return 1
  $AWK -v d="$1" '
    { l = length($1)
      if (d == $1 || (length(d) > l + 1 && substr(d, length(d) - l) == "." $1)) {found = 1; exit} }
    END {exit found ? 0 : 1}' "$CACHE_FIXED_DOMAINS"
}

# Remove fixed destinations that were learned before the rule existed. Only
# entries IP Catcher created itself (comment src=...) are touched, so a reused
# VPN Routing list keeps its own domain entries.
purge_fixed_from_sets(){
  for fixed_target in "$CAND_SET" "$WAIT_SET" "$IPSET_NAME"; do
    $IPSET save "$fixed_target" 2>/dev/null |
      $AWK '$1=="add" && $0 ~ /comment "src=/ {print $3}' |
      while IFS= read -r fixed_ip; do
        valid_ipv4 "$fixed_ip" || continue
        if ip_is_fixed "$fixed_ip"; then
          $IPSET del "$fixed_target" "$fixed_ip" >/dev/null 2>&1 &&
            log "Vaste route: $fixed_ip verwijderd uit $fixed_target"
        fi
      done
  done
}

show_fixed_routes(){
  load_config || return 1
  refresh_fixed_routes force >/dev/null 2>&1
  say "Vaste routes (worden nooit geleerd):"
  say "  VPN Director bestemmingen : $(ipset_member_count "$FIXED_DST_SET")"
  say "  VPN Director apparaten    : $(ipset_member_count "$FIXED_SRC_SET")"
  say "  VPN Routing policies      : $( [ -s "$CACHE_FIXED_SETS" ] && $TR '\n' ' ' < "$CACHE_FIXED_SETS" || echo geen)"
  say "  VPN Routing domeinen      : $( [ -f "$CACHE_FIXED_DOMAINS" ] && wc -l < "$CACHE_FIXED_DOMAINS" | $TR -d ' ' || echo 0)"
}

ip_is_excluded(){
  ip="$1"
  ip_is_base_excluded "$ip" && return 0
  ip_is_fixed "$ip" && return 0
  ip_in_exclude_net_set "$ip" && return 0
  ip_in_resolved_exclude_cache "$ip" && return 0
  return 1
}

domain_is_excluded(){
  dom="$1"
  for ex in $EXCLUDE_DOMAINS; do
    case "$dom" in "$ex"|*."$ex") return 0 ;; esac
  done
  return 1
}

current_epoch(){ date '+%s' 2>/dev/null || echo 0; }

cache_age_seconds(){
  [ -f "$CACHE_EXCLUDE_TS" ] || { echo 999999; return; }
  now="$(current_epoch)"
  old="$(cat "$CACHE_EXCLUDE_TS" 2>/dev/null)"
  case "$now:$old" in *[!0-9:]*) echo 999999; return ;; esac
  echo $((now - old))
}

resolve_exclude_domain(){
  dom="$(safe_domain "$1")"
  [ -z "$dom" ] && return 0
  # Let op: NIET domain_is_excluded toepassen, want dit zijn juist exclude-domeinen.
  $NSLOOKUP "$dom" 127.0.0.1 2>/dev/null | extract_nslookup_ips | $AWK '!seen[$0]++'
  if [ "$ALLOW_EXTERNAL_DNS" = "yes" ] && [ -n "$EXTERNAL_DNS_SERVER" ]; then
    $NSLOOKUP "$dom" "$EXTERNAL_DNS_SERVER" 2>/dev/null | extract_nslookup_ips | $AWK '!seen[$0]++'
  fi
}

exclude_cache_lock(){
  tries=0
  while ! mkdir "$EXCLUDE_CACHE_LOCK" 2>/dev/null; do
    oldpid="$(cat "$EXCLUDE_CACHE_LOCK/pid" 2>/dev/null)"
    if [ -n "$oldpid" ] && ! kill -0 "$oldpid" 2>/dev/null; then
      rm -rf "$EXCLUDE_CACHE_LOCK" 2>/dev/null
      continue
    fi
    tries=$((tries+1))
    [ "$tries" -ge 120 ] && { log "Resolverlock timeout; refresh overgeslagen"; return 1; }
    sleep 1
  done
  read lockpid _rest < /proc/self/stat
  echo "$lockpid" > "$EXCLUDE_CACHE_LOCK/pid" 2>/dev/null
  return 0
}

exclude_cache_unlock(){ rm -rf "$EXCLUDE_CACHE_LOCK" 2>/dev/null; }

refresh_exclusion_ip_cache(){
  force="$1"
  load_config
  [ "$EXCLUDE_RESOLVE_CACHE" = "yes" ] || { say "Exclusion resolver staat uit."; return 0; }
  age="$(cache_age_seconds)"
  if [ "$force" != "force" ] && [ "$age" -lt "$EXCLUDE_RESOLVE_EVERY" ] 2>/dev/null; then
    return 0
  fi

  exclude_cache_lock || return 1
  # Een tweede worker kan tijdens het wachten de cache al hebben vernieuwd.
  age="$(cache_age_seconds)"
  if [ "$force" != "force" ] && [ "$age" -lt "$EXCLUDE_RESOLVE_EVERY" ] 2>/dev/null; then
    exclude_cache_unlock
    return 0
  fi

  mkdir -p "$CACHE_DIR" 2>/dev/null
  tmp="$CACHE_EXCLUDE_IPS.$$"
  : > "$tmp"

  for dom in $EXCLUDE_DOMAINS; do
    d="$(safe_domain "$dom")"
    [ -z "$d" ] && continue
    case "$d" in
      *awwle*|*iclold*|*elfy*|*githlb*|*whatsaww*|*snawchat*|*dahla*) log "Skip corrupt exclude-domain token: $d"; continue ;;
    esac

    # Gebruik één gedeelde BusyBox-compatibele nslookup-parser. De vorige
    # inline AWK-regex bevatte dubbel ge-escapete punten (\\.) en verwierp
    # daardoor ieder geldig IPv4-adres.
    $NSLOOKUP "$d" 127.0.0.1 2>/dev/null | extract_nslookup_ips | while IFS= read -r ip; do
      valid_ipv4 "$ip" && ! ip_is_base_excluded "$ip" && echo "$ip $d" >> "$tmp"
    done

    if [ "$ALLOW_EXTERNAL_DNS" = "yes" ] && [ -n "$EXTERNAL_DNS_SERVER" ]; then
      $NSLOOKUP "$d" "$EXTERNAL_DNS_SERVER" 2>/dev/null | extract_nslookup_ips | while IFS= read -r ip; do
        valid_ipv4 "$ip" && ! ip_is_base_excluded "$ip" && echo "$ip $d" >> "$tmp"
      done
    fi
  done

  if [ -s "$tmp" ]; then
    $AWK '!seen[$1 FS $2]++ {print}' "$tmp" > "${tmp}.uniq"
    mv "${tmp}.uniq" "$CACHE_EXCLUDE_IPS"
  elif [ -n "$EXCLUDE_DOMAINS" ] && [ -s "$CACHE_EXCLUDE_IPS" ]; then
    # Do not discard previously valid exclusions when the local resolver
    # temporarily fails. Old names are still filtered against EXCLUDE_DOMAINS
    # at lookup time, so removed presets do not regain protection.
    rm -f "$tmp" "${tmp}.uniq" 2>/dev/null
    log "Exclusion DNS refresh returned zero IPs; last valid cache retained"
    exclude_cache_unlock
    return 1
  else
    : > "$CACHE_EXCLUDE_IPS"
  fi
  rm -f "$tmp" "${tmp}.uniq" 2>/dev/null
  current_epoch > "$CACHE_EXCLUDE_TS"
  rebuild_exclude_net_set
  log "Exclusion IP cache ververst ($(wc -l < "$CACHE_EXCLUDE_IPS" 2>/dev/null) IPs), exclude_nets=$(ipset_member_count "$EXCLUDE_NET_SET" 2>/dev/null)"
  exclude_cache_unlock
}

# ptr_cache format: "<ip> <epoch> <name|->". "-" caches a missing PTR so the
# same address is not looked up again on every scan.
reverse_lookup_ip(){
  ip="$1"
  valid_ipv4 "$ip" || return 0
  ptr_now="$(current_epoch)"
  if [ -s "$CACHE_PTR" ]; then
    cached="$($AWK -v ip="$ip" -v now="$ptr_now" -v ttl="$PTR_CACHE_TTL" '
      $1==ip && $2 ~ /^[0-9]+$/ && now-$2>=0 && now-$2<ttl && NF>=3 {name=$3; found=1}
      END{if(found) print name; else exit 1}' "$CACHE_PTR" 2>/dev/null)" && {
      [ "$cached" = "-" ] || echo "$cached"
      return 0
    }
  fi
  # Both BusyBox styles: "x.in-addr.arpa name = host." and
  # "Address 1: <ip> <host>". The "Name:" line only repeats the IP.
  name="$($NSLOOKUP "$ip" 127.0.0.1 2>/dev/null | $AWK -v ip="$ip" '
    /name = / {n=$NF; sub(/\.$/,"",n); print n; exit}
    $1=="Address" && $3==ip && NF>=4 {print $4; exit}
  ' | lower_clean 'a-z0-9.-')"
  mkdir -p "$CACHE_DIR" 2>/dev/null
  printf '%s %s %s\n' "$ip" "$ptr_now" "${name:--}" >> "$CACHE_PTR"
  [ -n "$name" ] && echo "$name"
  return 0
}

# Keep RAM-backed caches in /tmp bounded.
prune_caches(){
  if [ -f "$DNS_NAMES" ]; then
    dns_lines="$(wc -l < "$DNS_NAMES" 2>/dev/null | $TR -d ' ')"
    case "$dns_lines" in ''|*[!0-9]*) dns_lines=0 ;; esac
    if [ "$dns_lines" -gt "$CACHE_MAX_LINES" ]; then
      dns_tmp="$(make_temp_file "$DNS_NAMES")" && {
        # Keep the newest record per IP/name pair, not per IP: the
        # known-service guard needs every name a shared address served.
        $AWK -v now="$(current_epoch)" -v ttl="$DNS_NAMES_TTL" '
          NF>=3 && $2 ~ /^[0-9]+$/ && now-$2>=0 && now-$2<ttl {k=$1 " " $3; if(!(k in t) || $2>=t[k]) {t[k]=$2; last[k]=$0}}
          END{for(k in last) print last[k]}' "$DNS_NAMES" 2>/dev/null | sort -n -k2,2 | $TAIL -n "$CACHE_MAX_LINES" > "$dns_tmp"
        mv -f "$dns_tmp" "$DNS_NAMES" 2>/dev/null || rm -f "$dns_tmp"
      }
    fi
  fi
  [ -f "$CACHE_PTR" ] || return 0
  ptr_lines="$(wc -l < "$CACHE_PTR" 2>/dev/null | $TR -d ' ')"
  case "$ptr_lines" in ''|*[!0-9]*) return 0 ;; esac
  [ "$ptr_lines" -gt "$CACHE_MAX_LINES" ] || return 0
  ptr_tmp="$(make_temp_file "$CACHE_PTR")" || return 0
  $AWK -v now="$(current_epoch)" -v ttl="$PTR_CACHE_TTL" '
    $2 ~ /^[0-9]+$/ && now-$2>=0 && now-$2<ttl {last[$1]=$0}
    END{for(k in last) print last[k]}' "$CACHE_PTR" 2>/dev/null | $TAIL -n "$CACHE_MAX_LINES" > "$ptr_tmp"
  mv -f "$ptr_tmp" "$CACHE_PTR" 2>/dev/null || rm -f "$ptr_tmp"
}

ip_excluded_by_reverse_dns(){
  [ "$REVERSE_DNS_CHECK" = "yes" ] || return 1
  ip="$1"
  name="$(reverse_lookup_ip "$ip")"
  [ -z "$name" ] && return 1
  domain_is_excluded "$name" && return 0
  return 1
}

name_is_known_service(){
  domain_is_excluded "$1" && return 0
  for ks_suffix in $SYSTEM_EXCLUDE_DOMAINS; do
    case "$1" in "$ks_suffix"|*."$ks_suffix") return 0 ;; esac
  done
  return 1
}

# True when every name LAN devices looked up for this IP within
# DNS_NAMES_TTL is a known non-IPTV service. No fresh names, or one unknown
# fresh name, means "not excluded". Expired records never count.
ip_excluded_by_dns_name(){
  [ -s "$DNS_NAMES" ] || return 1
  ks_now="$(current_epoch)"
  case "$ks_now" in ''|*[!0-9]*) return 1 ;; esac
  ks_names="$($AWK -v ip="$1" -v now="$ks_now" -v ttl="$DNS_NAMES_TTL" '
    $1==ip && NF>=3 && $2 ~ /^[0-9]+$/ && now-$2>=0 && now-$2<ttl && !seen[$3]++ {print $3}' "$DNS_NAMES" 2>/dev/null)" || ks_names=""
  [ -n "$ks_names" ] || return 1
  for ks_name in $ks_names; do
    name_is_known_service "$ks_name" || return 1
  done
  KNOWN_SERVICE_NAME="$ks_name"
  return 0
}

should_skip_service_ip(){
  stage="$1"
  ip="$2"
  comment="$3"

  [ -z "$ip" ] && return 0

  if ip_is_fixed "$ip"; then
    log "Skip vaste route ${stage}: $ip ($comment)"
    return 0
  fi

  if ip_is_excluded "$ip"; then
    log "Skip excluded IP ${stage}: $ip ($comment)"
    return 0
  fi

  if ip_excluded_by_reverse_dns "$ip"; then
    rdns="$(reverse_lookup_ip "$ip")"
    log "Skip reverse-DNS excluded ${stage}: $ip rdns=${rdns:-unknown} ($comment)"
    return 0
  fi

  if ip_excluded_by_dns_name "$ip"; then
    log "Skip bekende dienst ${stage}: $ip naam=${KNOWN_SERVICE_NAME:-onbekend} ($comment)"
    return 0
  fi

  return 1
}

# Lowercase and keep only the given characters. BusyBox tr on Asuswrt-Merlin
# does not know POSIX classes: tr '[:upper:]' '[:lower:]' maps the literal
# letters (u->l, p->w), which turned "promoted" into "wromoted" and broke
# reverse-DNS names. awk/sed are safe.
lower_clean(){
  $AWK '{print tolower($0)}' | $SED "s/[^$1]//g"
}

safe_domain(){
  # Gebruik bewust geen tr -cd meer; awk+sed voorkomt corrupte domeinen zoals apple->awwle.
  printf '%s' "$1" | $AWK '{print tolower($0)}' | $SED 's/[^a-z0-9.-]//g'
}

# dom2ip format: "<domain> <epoch> <ip> [<ip>...]". Entries expire after
# DNS_CACHE_TTL so rotating CDN addresses are resolved and learned again.
# Lines in the pre-2.9.16 format have no epoch and count as expired.
cache_get(){
  dom="$1"
  [ -s "$CACHE_DOM2IP" ] || return 0
  $AWK -v d="$dom" -v now="$(current_epoch)" -v ttl="$DNS_CACHE_TTL" '
    $1==d && $2 ~ /^[0-9]+$/ && now-$2>=0 && now-$2<ttl {
      line=""; for(i=3;i<=NF;i++) line=line (i>3?" ":"") $i; found=line
    }
    END{if(found!="") print found}' "$CACHE_DOM2IP" 2>/dev/null
}

cache_lock(){
  cache_tries=0
  while ! mkdir "${CACHE_DOM2IP}.lock" 2>/dev/null; do
    cache_tries=$((cache_tries+1))
    if [ "$cache_tries" -ge 3 ]; then
      # A crashed writer can leave the lock behind; it is never held long.
      cache_lock_age="$(path_age_seconds "${CACHE_DOM2IP}.lock" 2>/dev/null || echo 0)"
      [ "${cache_lock_age:-0}" -gt 30 ] 2>/dev/null && rmdir "${CACHE_DOM2IP}.lock" 2>/dev/null
      return 1
    fi
    sleep 1
  done
}

cache_put(){
  dom="$1"; ips="$2"
  [ -n "$dom" ] && [ -n "$ips" ] || return 0
  mkdir -p "$CACHE_DIR" 2>/dev/null
  # Several capture workers write concurrently; skip caching rather than
  # lose other entries when the lock is busy.
  cache_lock || return 0
  tmpfile="$(make_temp_file "$CACHE_DOM2IP")" || { rmdir "${CACHE_DOM2IP}.lock" 2>/dev/null; return 0; }
  cache_now="$(current_epoch)"
  {
    $AWK -v d="$dom" -v now="$cache_now" -v ttl="$DNS_CACHE_TTL" '
      $1!=d && $2 ~ /^[0-9]+$/ && now-$2>=0 && now-$2<ttl {print}' "$CACHE_DOM2IP" 2>/dev/null | $TAIL -n "$CACHE_MAX_LINES"
    printf '%s %s %s\n' "$dom" "$cache_now" "$ips"
  } > "$tmpfile"
  mv -f "$tmpfile" "$CACHE_DOM2IP" 2>/dev/null || rm -f "$tmpfile"
  rmdir "${CACHE_DOM2IP}.lock" 2>/dev/null
  return 0
}

extract_nslookup_ips(){
  # BusyBox nslookup op Asus/Merlin toont eerst de DNS-server:
  #   Address 1: 127.0.0.1 localhost.localdomain
  # en daarna pas de echte antwoorden na "Name:".
  # De oude parser pakte alleen regels die direct eindigden op het IP,
  # waardoor regels zoals "Address 1: 157.240.0.13 edge-star..." werden gemist.
  $AWK '
    /^Name:/ { in_answer=1; next }
    in_answer && /^Address[[:space:]][0-9]+:/ {
      ip=$3
      if (ip ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print ip
      next
    }
    in_answer && /^Address:/ {
      ip=$2
      if (ip ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print ip
      next
    }
  ' | while IFS= read -r ip; do
    valid_ipv4 "$ip" && ! ip_is_base_excluded "$ip" && echo "$ip"
  done
}
resolve_once(){
  dom="$(safe_domain "$1")"
  [ -z "$dom" ] && return 0
  domain_is_excluded "$dom" && return 0
  domain_is_fixed "$dom" && return 0

  line="$(cache_get "$dom")"
  [ -n "$line" ] && { echo "$line"; return 0; }

  # Bewust alleen de router/lokale resolver gebruiken.
  ips="$($NSLOOKUP "$dom" 127.0.0.1 2>/dev/null | extract_nslookup_ips | $AWK '!seen[$0]++' | tr '\n' ' ' | $SED 's/[ ]*$//')"

  # Alleen optioneel externe DNS, nooit standaard.
  if [ -z "$ips" ] && [ "$ALLOW_EXTERNAL_DNS" = "yes" ] && [ -n "$EXTERNAL_DNS_SERVER" ]; then
    ips="$($NSLOOKUP "$dom" "$EXTERNAL_DNS_SERVER" 2>/dev/null | extract_nslookup_ips | $AWK '!seen[$0]++' | tr '\n' ' ' | $SED 's/[ ]*$//')"
  fi

  [ -n "$ips" ] && cache_put "$dom" "$ips"
  echo "$ips"
}

ensure_set(){
  setname="$1"; timeout="$2"

  if $IPSET list "$setname" >/dev/null 2>&1; then
    if $IPSET save "$setname" 2>/dev/null | $GREP -q "create $setname hash:ip .*timeout .*counters .*comment"; then
      return 0
    fi

    tmp="${setname}_tmp$$"
    $IPSET create "$tmp" hash:ip timeout "$timeout" counters comment || return 1
    $IPSET list "$setname" 2>/dev/null | $SED -n '/^Members:/,$p' | tail -n +2 | \
    while IFS= read -r line; do
      ip="$(echo "$line" | $SED -n 's/^[[:space:]]*\([0-9]\{1,3\}\(\.[0-9]\{1,3\}\)\{3\}\).*/\1/p')"
      [ -n "$ip" ] && ! ip_is_excluded "$ip" && ! ip_excluded_by_reverse_dns "$ip" && $IPSET add "$tmp" "$ip" >/dev/null 2>&1
    done
    if ! $IPSET swap "$setname" "$tmp"; then
      $IPSET destroy "$tmp" >/dev/null 2>&1
      return 1
    fi
    $IPSET destroy "$tmp"
  else
    $IPSET create "$setname" hash:ip timeout "$timeout" counters comment || return 1
  fi
}

make_ipset_comment(){
  src="$1"
  ts="$(date '+%Y%m%d-%H%M%S' 2>/dev/null)"
  [ -z "$ts" ] && ts="unknown"
  src="$(printf '%s' "$src" | lower_clean 'a-z0-9._:-')"
  [ -z "$src" ] && src="unknown"
  # Geen spaties gebruiken in ipset-comments; dat houdt parsing op BusyBox betrouwbaar.
  printf 'src=%s;seen=%s' "$src" "$ts"
}

add_candidate_once(){
  ip="$1"; comment="$2"
  [ -z "$ip" ] && return 0
  should_skip_service_ip "candidate" "$ip" "$comment" && return 0
  # Preserve first-seen age; repeated packets must not reset the timeout.
  $IPSET test "$CAND_SET" "$ip" >/dev/null 2>&1 && return 0
  comment="$(make_ipset_comment "$comment")"
  $IPSET add "$CAND_SET" "$ip" -exist timeout "$CANDIDATE_TIMEOUT" comment "$comment" >/dev/null 2>&1
}

route_log_summary(){
  $AWK 'NR<=6 {gsub(/[[:cntrl:]]/," ");if(NR>1)printf " | ";printf "%s",substr($0,1,200)} END{print ""}'
}
check_learning_route(){
  route_prepare_rc=127
  route_prepare_text='Routing-helper ontbreekt of is niet uitvoerbaar.'
  if [ -x "$ROUTING_HELPER" ]; then
    if route_prepare_text="$("$ROUTING_HELPER" prepare 2>&1)"; then route_prepare_rc=0; else route_prepare_rc=$?; fi
  fi
  if [ "$route_prepare_rc" = 0 ]; then
    printf '%s %s\n' "$(current_epoch)" "$IPSET_NAME" > "${ROUTING_STATUS}.new"
    mv "${ROUTING_STATUS}.new" "$ROUTING_STATUS"
    if [ -f "${ROUTING_STATUS}.failure" ]; then
      log 'Routingcontrole hersteld; nieuwe IPs mogen weer naar de finale lijst.'
      rm -f "${ROUTING_STATUS}.failure"
    fi
  else
    rm -f "$ROUTING_STATUS"
    route_check_rc=127; route_check_text='Niet uitgevoerd: routing-helper ontbreekt.'
    if [ -x "$ROUTING_HELPER" ]; then
      if route_check_text="$("$ROUTING_HELPER" check 2>&1)"; then route_check_rc=0; else route_check_rc=$?; fi
    fi
    route_prepare_text="$(printf '%s\n' "$route_prepare_text" | route_log_summary)"
    route_check_text="$(printf '%s\n' "$route_check_text" | route_log_summary)"
    route_reason="prepare=$route_prepare_rc: ${route_prepare_text:-geen fouttekst}; check=$route_check_rc: ${route_check_text:-geen fouttekst}"
    route_now="$(current_epoch)"; route_previous_time=0; route_previous_reason=''
    if [ -r "${ROUTING_STATUS}.failure" ]; then
      route_previous_time="$($SED -n '1p' "${ROUTING_STATUS}.failure")"
      route_previous_reason="$($SED -n '2p' "${ROUTING_STATUS}.failure")"
    fi
    case "$route_previous_time" in ''|*[!0-9]*) route_previous_time=0 ;; esac
    if [ "$route_reason" != "$route_previous_reason" ] || [ "$((route_now-route_previous_time))" -ge 300 ] || [ "$route_now" -lt "$route_previous_time" ]; then
      log "Routingcontrole faalt; geen nieuwe IPs naar de finale lijst. $route_reason"
      (umask 077; printf '%s\n%s\n' "$route_now" "$route_reason" > "${ROUTING_STATUS}.failure.new") &&
        mv "${ROUTING_STATUS}.failure.new" "${ROUTING_STATUS}.failure"
    fi
  fi
}
learning_route_ready(){
  [ -r "$ROUTING_STATUS" ] || return 1
  read -r checked_at checked_set < "$ROUTING_STATUS"
  case "$checked_at" in ''|*[!0-9]*) return 1 ;; esac
  [ "$checked_set" = "$IPSET_NAME" ] || return 1
  route_age=$(( $(current_epoch) - checked_at ))
  max_age=$(( STREAM_SCAN_EVERY * 2 ))
  [ "$max_age" -ge 15 ] || max_age=15
  [ "$route_age" -ge 0 ] && [ "$route_age" -le "$max_age" ]
}
destination_is_idle(){
  [ -n "$CT" ] || return 1
  if [ -n "${PROMOTION_SNAPSHOT:-}" ]; then
    [ -r "$PROMOTION_SNAPSHOT" ] || return 1
    destination_snapshot_is_idle "$1" "$PROMOTION_SNAPSHOT"
    return $?
  fi
  probe="$CACHE_DIR/promotion-probe"
  mkdir "$probe" 2>/dev/null || return 1
  (
    trap 'rm -f "$probe/connections"; rmdir "$probe" 2>/dev/null' EXIT
    trap 'exit 1' HUP INT TERM
    # Check all clients and ports: the DVR destination rule affects them all.
    $CT -L -f ipv4 > "$probe/connections" 2>/dev/null || exit 1
    destination_snapshot_is_idle "$1" "$probe/connections"
  )
}
destination_snapshot_is_idle(){
    $AWK -v target="$1" '
      {for(i=1;i<=NF;i++) if($i ~ /^dst=/) {
        destination=$i; sub(/^dst=/,"",destination);
        if(destination==target) active=1;
        break
      }}
      END{exit active?1:0}' "$2"
}
promote_deferred(){
  (
  [ -n "$CT" ] || exit 1
  probe="$CACHE_DIR/promotion-batch"
  mkdir "$probe" 2>/dev/null || exit 1
  trap 'rm -f "$probe/connections" "$probe/set" "$probe/waiting"; rmdir "$probe" 2>/dev/null' EXIT
  trap 'exit 1' HUP INT TERM
  $IPSET save "$WAIT_SET" > "$probe/set" 2>/dev/null || exit 1
  # "ip origin": keep how the IP was found (device, port, bytes) after idle.
  $AWK '$1=="add" {src=""; if (match($0, /comment "src=[^;"]*/)) src=substr($0, RSTART+13, RLENGTH-13); while (sub(/^after-idle:/, "", src)) {}; print $3, src}' "$probe/set" > "$probe/waiting"
  [ -s "$probe/waiting" ] || exit 0
  $CT -L -f ipv4 > "$probe/connections" 2>/dev/null || exit 1
  PROMOTION_SNAPSHOT="$probe/connections"
  while read -r deferred_ip deferred_origin; do
    valid_ipv4 "$deferred_ip" || continue
    if add_final_immediate "$deferred_ip" "after-idle:${deferred_origin:-unknown}"; then
      $IPSET del "$WAIT_SET" "$deferred_ip" >/dev/null 2>&1
      $IPSET del "$CAND_SET" "$deferred_ip" >/dev/null 2>&1
    fi
  done < "$probe/waiting"
  )
}
add_final_immediate(){
  (
  ip="$1"; comment="$2"
  [ -z "$ip" ] && return 0
  learning_route_ready || return 1
  should_skip_service_ip "final" "$ip" "$comment" && return 0
  comment="$(make_ipset_comment "$comment")"
  # Refreshing an existing member does not introduce a new destination route.
  if ! $IPSET test "$IPSET_NAME" "$ip" >/dev/null 2>&1 && ! destination_is_idle "$ip"; then
    # Already waiting: keep the original comment and waiting time. Re-adding
    # with -exist on every scan would rewrite both (2.10.1 nested the
    # comment each time).
    $IPSET test "$WAIT_SET" "$ip" >/dev/null 2>&1 ||
      $IPSET add "$WAIT_SET" "$ip" -exist timeout 86400 comment "$comment" >/dev/null 2>&1
    return 1
  fi
  $IPSET add "$IPSET_NAME" "$ip" -exist timeout "$FINAL_TIMEOUT" comment "$comment" >/dev/null 2>&1
  )
}

enable_conntrack_acct(){
  ACCT_OK=0
  if [ -n "$CT" ] && [ -f /proc/sys/net/netfilter/nf_conntrack_acct ]; then
    [ "$(cat /proc/sys/net/netfilter/nf_conntrack_acct 2>/dev/null)" != "1" ] && echo 1 > /proc/sys/net/netfilter/nf_conntrack_acct 2>/dev/null
    [ "$(cat /proc/sys/net/netfilter/nf_conntrack_acct 2>/dev/null)" = "1" ] && ACCT_OK=1
  fi
}


source_ip_allowed(){
  ip="$1"
  [ -z "$SOURCE_IPS" ] && return 0
  for s in $SOURCE_IPS; do
    [ "$ip" = "$s" ] && return 0
  done
  return 1
}

port_allowed(){
  port="$1"
  OLDIFS="$IFS"; IFS=','; set -- $PORTS; IFS="$OLDIFS"
  for p in "$@"; do
    [ "$port" = "$p" ] && return 0
  done
  return 1
}

# Private client networks ("net/len") and the router's own addresses. The
# flow scan only looks at private clients (main LAN, guest networks, IoT
# VLANs) and never at the router itself, so downloads by the router (amtm
# updates, Skynet lists, AdGuardHome filters, spdMerlin speed tests,
# Entware) are not learned as IPTV streams. All router addresses are
# collected, including WAN and VPN tunnel addresses, which also covers a
# double-NAT WAN in a private range.
refresh_lan_networks(){
  LAN_NETS="10.0.0.0/8 172.16.0.0/12 192.168.0.0/16 100.64.0.0/10"
  ROUTER_IPS=""
  [ -n "$IPBIN" ] || return 0
  ROUTER_IPS="$($IPBIN -4 -o addr show 2>/dev/null | $AWK '{for(i=1;i<=NF;i++) if($i=="inet") {split($(i+1),a,"/"); printf " %s", a[1]}}')"
}

flow_scan_candidates(){
  [ "$STREAM_FLOW_SCAN" = "yes" ] || return 0
  [ -n "$CT" ] || return 0
  [ "$ACCT_OK" = "1" ] || return 0
  refresh_exclusion_ip_cache auto

  mkdir -p "$CACHE_DIR" 2>/dev/null
  [ -f "$FLOW_STATE" ] || : > "$FLOW_STATE"
  flow_work="$(make_temp_dir "$CACHE_DIR/flowscan")" || return 0

  # Conntrack bytes are cumulative per connection, so growth is measured as
  # the DELTA against the previous scan. One awk pass aggregates per
  # source+destination+port, joins the previous state and applies the byte
  # thresholds; only qualifying flows reach the shell.
  $CT -L > "$flow_work/snapshot" 2>/dev/null
  $AWK -v statefile="$FLOW_STATE" -v newstate="$flow_work/state" \
      -v sources="$SOURCE_IPS" -v ports="$PORTS" -v lans="$LAN_NETS" -v routers="$ROUTER_IPS" \
      -v minbytes="$STREAM_MIN_BYTES" -v mindelta="$STREAM_MIN_DELTA" -v growth="$STREAM_REQUIRE_GROWTH" '
    function ip2n(ip,   a) { split(ip, a, "."); return ((a[1] * 256 + a[2]) * 256 + a[3]) * 256 + a[4] }
    function in_lan(ip,   i, n, size) {
      n = ip2n(ip)
      for (i = 1; i <= lan_count; i++) {
        size = 2 ^ (32 - lan_len[i])
        if (int(n / size) == int(lan_net[i] / size)) return 1
      }
      return 0
    }
    BEGIN {
      n = split(sources, sa, " "); for (i = 1; i <= n; i++) if (sa[i] != "") srcok[sa[i]] = 1
      use_src_filter = (n > 0 && sources != "")
      m = split(ports, pa, ","); for (i = 1; i <= m; i++) if (pa[i] != "") portok[pa[i]] = 1
      k = split(lans, la, " ")
      for (i = 1; i <= k; i++) if (la[i] != "") { split(la[i], c, "/"); lan_count++; lan_net[lan_count] = ip2n(c[1]); lan_len[lan_count] = c[2] + 0 }
      r = split(routers, ra, " "); for (i = 1; i <= r; i++) if (ra[i] != "") router[ra[i]] = 1
    }
    FILENAME == statefile { prev[$1] = $2; next }
    /^(tcp|udp)/ {
      src = ""; dst = ""; dport = ""; bytes = 0
      for (i = 1; i <= NF; i++) {
        if ($i ~ /^src=/ && src == "") { src = $i; sub(/^src=/, "", src) }
        if ($i ~ /^dst=/ && dst == "") { dst = $i; sub(/^dst=/, "", dst) }
        if ($i ~ /^dport=/ && dport == "") { dport = $i; sub(/^dport=/, "", dport) }
        if ($i ~ /^bytes=/) { b = $i; sub(/^bytes=/, "", b); bytes += b }
      }
      if (src == "" || dst == "" || dport == "") next
      if (use_src_filter) { if (!(src in srcok)) next }
      else if (lan_count > 0 && (!in_lan(src) || (src in router))) next
      if (!(dport in portok)) next
      total[src "|" dst "|" dport] += bytes
    }
    END {
      for (key in total) {
        bytes = total[key]
        printf "%s %.0f\n", key, bytes > newstate
        p = (key in prev) ? prev[key] + 0 : 0
        delta = bytes - p
        if (delta < 0) delta = bytes
        if (growth == "yes" && (p == 0 || delta < mindelta + 0)) continue
        if (bytes < minbytes + 0) continue
        split(key, f, "|")
        printf "%s %s %s %.0f %.0f\n", f[1], f[2], f[3], bytes, delta
      }
    }' "$FLOW_STATE" "$flow_work/snapshot" > "$flow_work/hits"

  while IFS=' ' read -r src ip dport bytes delta; do
    [ -n "$ip" ] || continue
    valid_ipv4 "$ip" || continue
    source_is_fixed "$src" && continue
    director_pair_matches "$src" "$ip" && continue
    ip_is_excluded "$ip" && continue
    if ip_excluded_by_reverse_dns "$ip"; then
      log "Skip reverse-DNS excluded flow IP: $ip"
      continue
    fi
    if [ "$STREAM_FLOW_TARGET" = "final" ]; then
      add_final_immediate "$ip" "flow-delta${delta}b-total${bytes}b-${src}-${dport}"
    else
      add_candidate_once "$ip" "flow-delta${delta}b-total${bytes}b-${src}-${dport}"
    fi
  done < "$flow_work/hits"

  [ -f "$flow_work/state" ] || : > "$flow_work/state"
  mv -f "$flow_work/state" "$FLOW_STATE" 2>/dev/null
  rm -rf "$flow_work" 2>/dev/null
}

promote_candidates(){
  mode="$PROMOTE_MODE"
  [ "$mode" = "auto" ] && mode="$( [ "$ACCT_OK" = "1" ] && [ -n "$CT" ] && echo bytes || echo age )"

  # Bytes mode: one conntrack dump per promotion cycle (not one per
  # candidate), summed per destination for the configured sources/ports.
  promote_totals=""
  if [ "$mode" = bytes ]; then
    mkdir -p "$CACHE_DIR" 2>/dev/null
    promote_totals="$(make_temp_file "$CACHE_DIR/promote-totals")" || return 0
    $CT -L 2>/dev/null | $AWK -v sources="$SOURCE_IPS" -v ports="$PORTS" \
      -v rules="$CACHE_DIR/fixed_director" "$director_awk"'
      BEGIN { n = split(sources, s, " "); for (i = 1; i <= n; i++) if (s[i] != "") allowed[s[i]] = 1
              n = split(ports, p, ","); for (i = 1; i <= n; i++) portok[p[i]] = 1 }
      /^(tcp|udp)/ {
        src = ""; dst = ""; port = ""; bytes = 0
        for (i = 1; i <= NF; i++) {
          if ($i ~ /^src=/ && src == "") { src = $i; sub(/^src=/, "", src) }
          if ($i ~ /^dst=/ && dst == "") { dst = $i; sub(/^dst=/, "", dst) }
          if ($i ~ /^dport=/ && port == "") { port = $i; sub(/^dport=/, "", port) }
          if ($i ~ /^bytes=/) { b = $i; sub(/^bytes=/, "", b); bytes += b }
        }
        if (dst != "" && (sources == "" || src in allowed) && port in portok && !director_fixed(src,dst)) sum[dst] += bytes
      }
      END { for (d in sum) printf "%s %.0f\n", d, sum[d] }' > "$promote_totals"
  fi

  $IPSET list "$CAND_SET" 2>/dev/null | $SED -n '/^Members:/,$p' | tail -n +2 | \
  while IFS= read -r line; do
    ip="$(echo "$line" | $SED -n 's/^[[:space:]]*\([0-9]\{1,3\}\(\.[0-9]\{1,3\}\)\{3\}\).*/\1/p')"
    [ -z "$ip" ] && continue
    if should_skip_service_ip "promote" "$ip" "candidate-promote"; then
      $IPSET del "$CAND_SET" "$ip" >/dev/null 2>&1
      continue
    fi

    rem_tmo="$(echo "$line" | $SED -n 's/.*timeout \([0-9]\+\).*/\1/p')"
    [ -z "$rem_tmo" ] && rem_tmo=0
    age=$(( CANDIDATE_TIMEOUT - rem_tmo ))

    case "$mode" in
      immediate)
        add_final_immediate "$ip" "promoted-immediate" && $IPSET del "$CAND_SET" "$ip" >/dev/null 2>&1
        ;;
      age)
        [ "$age" -lt "$MIN_AGE" ] && continue
        add_final_immediate "$ip" "promoted-age" && $IPSET del "$CAND_SET" "$ip" >/dev/null 2>&1
        ;;
      bytes)
        [ "$age" -lt "$MIN_AGE" ] && continue
        total_bytes="$($AWK -v target="$ip" '$1==target {print $2; exit}' "$promote_totals" 2>/dev/null)"
        case "$total_bytes" in ''|*[!0-9]*) total_bytes=0 ;; esac
        if [ "$total_bytes" -ge "$MIN_BYTES" ]; then
          add_final_immediate "$ip" "promoted-bytes" && $IPSET del "$CAND_SET" "$ip" >/dev/null 2>&1
        fi
        ;;
    esac
  done
  [ -z "$promote_totals" ] || rm -f "$promote_totals"
  return 0
}

build_bpf(){
  pexp=""
  OLDIFS="$IFS"; IFS=','; set -- $PORTS; IFS="$OLDIFS"
  for p in "$@"; do
    [ -z "$p" ] && continue
    [ -n "$pexp" ] && pexp="$pexp or "
    pexp="${pexp}port ${p}"
  done
  [ -z "$pexp" ] && pexp="port 80 or port 443"
  # Only the first payload bytes that can carry a destination name: a TLS
  # handshake (ClientHello with SNI) or an HTTP request/response header.
  # Bulk stream data no longer reaches the shell, which keeps the router CPU
  # free while video plays.
  payload='tcp[((tcp[12:1] & 0xf0) >> 2)'
  start="(${payload}:1] = 0x16 or ${payload}:4] = 0x47455420 or ${payload}:4] = 0x504f5354 or ${payload}:4] = 0x48454144 or ${payload}:4] = 0x48545450)"
  BPF="tcp and ($pexp) and $start"
  if [ -n "$SOURCE_IPS" ]; then
    sexp=""
    for src in $SOURCE_IPS; do
      valid_ipv4 "$src" || return 1
      [ -n "$sexp" ] && sexp="$sexp or "
      sexp="${sexp}src host $src"
    done
    BPF="$BPF and ($sexp)"
  fi
}

# Parse tcpdump -A output in one awk process. Prints one line per finding:
#   ip  <client-ip> <ipv4>      HTTP Location with a literal address
#   dom <client-ip> <hostname>  HTTP Host header (or SNI-like name if enabled)
# The client is the source of the request packet, or the destination of a
# response packet (server port in PORTS).
capture_parse(){
  $AWK -v generic="$CAPTURE_GENERIC_HOSTNAMES" -v ports="$PORTS" '
    BEGIN { n = split(ports, pa, ","); for (i = 1; i <= n; i++) if (pa[i] != "") portok[pa[i]] = 1 }
    function addr(hp,   k) { k = match(hp, /\.[0-9]+:?$/); return k ? substr(hp, 1, k - 1) : hp }
    function port(hp,   k) { k = match(hp, /\.[0-9]+:?$/); if (!k) return ""; hp = substr(hp, k + 1); sub(/:$/, "", hp); return hp }
    function emit(kind, value,   key) {
      key = kind " " client " " value
      if (key in seen) return
      seen[key] = 1
      if (++seen_count > 4000) { delete seen; seen_count = 0 }
      print key; fflush()
    }
    / IP [0-9.]+ > [0-9.]+:/ {
      # Forget duplicates regularly so rotating DNS answers are re-resolved.
      if (++packets > 2000) { delete seen; seen_count = 0; packets = 0 }
      for (i = 1; i <= NF; i++) if ($i == ">") { src = $(i - 1); dst = $(i + 1); break }
      client = (port(src) in portok) ? addr(dst) : addr(src)
      next
    }
    client == "" { next }
    {
      line = $0
      if (match(line, /[Ll]ocation: https?:\/\/[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+/)) {
        v = substr(line, RSTART, RLENGTH); sub(/.*\/\//, "", v); emit("ip", v)
      }
      if (match(line, /[Hh]ost:[ \t]*[A-Za-z0-9.-]+/)) {
        v = substr(line, RSTART, RLENGTH); sub(/^[Hh]ost:[ \t]*/, "", v); emit("dom", tolower(v))
      }
      if (generic == "yes") {
        rest = line
        while (match(rest, /([A-Za-z0-9-]+\.)+[A-Za-z][A-Za-z]+/)) {
          v = tolower(substr(rest, RSTART, RLENGTH)); rest = substr(rest, RSTART + RLENGTH)
          if (v !~ /\.\./ && v !~ /\.local$/ && v !~ /^localhost/) emit("dom", v)
        }
      }
    }'
}

learn_ip(){
  if [ "$PROMOTE_MODE" = "immediate" ]; then
    add_final_immediate "$1" "$2"
  else
    add_candidate_once "$1" "$2"
  fi
}

handle_capture_finding(){
  kind="$1"; client="$2"; value="$3"
  [ -n "$value" ] || return 0
  # Devices fully routed by VPN Director are left alone.
  source_is_fixed "$client" && return 0
  case "$kind" in
    ip)
      valid_ipv4 "$value" || return 0
      director_pair_matches "$client" "$value" && return 0
      learn_ip "$value" "http-location"
      ;;
    dom)
      dom_lc="$(safe_domain "$value")"
      [ -n "$dom_lc" ] || return 0
      domain_is_excluded "$dom_lc" && return 0
      if domain_is_fixed "$dom_lc"; then
        log "Skip vaste route domein: $dom_lc (VPN Routing policy)"
        return 0
      fi
      ips="$(resolve_once "$dom_lc")"
      [ -n "$ips" ] || return 0
      for ip in $ips; do
        director_pair_matches "$client" "$ip" && continue
        learn_ip "$ip" "$dom_lc"
      done
      ;;
  esac
}

capture_iface(){
  iface="$1"
  backoff="$RETRY_DELAY"

  while true; do
    if [ -n "$IPBIN" ] && ! $IPBIN link show "$iface" >/dev/null 2>&1; then
      log "[$iface] interface niet beschikbaar; retry ${backoff}s"
      sleep "$backoff"
      continue
    fi

    log "[$iface] Start tcpdump filter '($BPF)'"
    "$TCPDUMP" -i "$iface" -A -n -s 2048 -l "$BPF" 2>>"$LOGFILE" | capture_parse | \
    while read -r kind client value; do
      handle_capture_finding "$kind" "$client" "$value"
    done

    log "[$iface] tcpdump stream ended; retry ${backoff}s"
    sleep "$backoff"
    backoff=$((backoff * 2))
    [ "$backoff" -gt "$MAX_RETRY_DELAY" ] && backoff="$MAX_RETRY_DELAY"
  done
}

run_engine(){
  load_config || exit 1
  prereq_gate >/dev/null || exit 1
  [ -x "$ROUTING_HELPER" ] || { log "Routing-helper ontbreekt."; exit 1; }
  if ! "$ROUTING_HELPER" prepare; then
    # Keep monitoring only if the existing policy, mark, firewall and set agree.
    # The worker retries prepare. Final writes still require a fresh routing.ok.
    rm -f "$ROUTING_STATUS"
    "$ROUTING_HELPER" monitor-check || { log "VPN-policy of IPSet ongeldig. Controleer routing-check."; exit 1; }
    log "VPN-uitgang niet klaar. Monitoring actief, definitieve IPs wachten op herstel."
  fi

  mkdir -p "$CACHE_DIR" "$PIDDIR"
  [ -f "$CACHE_DOM2IP" ] || : > "$CACHE_DOM2IP"

  cleanup_stale_state

  if is_running; then
    log "Reeds actief (pid $(cat "$ENGINE_PIDFILE" 2>/dev/null)) - start afgebroken."
    exit 0
  fi

  echo $$ > "$LOCK"
  write_pidfiles
  set_runtime_state "STARTING"

  trap 'lifecycle_context signal-INT; log "SIGINT ontvangen; afzender onbekend, zie eerdere Lifecycle-regels"; cleanup' INT
  trap 'lifecycle_context signal-TERM; log "SIGTERM ontvangen; afzender onbekend, zie eerdere Lifecycle-regels"; cleanup' TERM

  ensure_set "$CAND_SET" "$CANDIDATE_TIMEOUT" || { log "FOUT: '$CAND_SET'"; cleanup; }
  ensure_set "$IPSET_NAME" "$FINAL_TIMEOUT"   || { log "FOUT: '$IPSET_NAME'"; cleanup; }
  ensure_set "$WAIT_SET" 86400 || { log "FOUT: '$WAIT_SET'"; cleanup; }
  rm -f "$CACHE_DIR/promotion-probe/connections"
  rmdir "$CACHE_DIR/promotion-probe" 2>/dev/null || true
  rebuild_exclude_net_set || { log "FOUT: exclusion IPSet kon niet worden opgebouwd"; cleanup; }
  refresh_fixed_routes force && purge_fixed_from_sets
  refresh_lan_networks
  check_learning_route

  enable_conntrack_acct
  build_bpf || { log "Ongeldig SOURCE_IPS filter"; cleanup; }

  log "Gebruik tcpdump: $TCPDUMP"
  log "Interfaces: $INTERFACES"
  log "Filter: ($BPF) acct=$ACCT_OK promote=$PROMOTE_MODE every=${PROMOTE_EVERY}s"
  log "External DNS fallback: $ALLOW_EXTERNAL_DNS ${EXTERNAL_DNS_SERVER:+server=$EXTERNAL_DNS_SERVER}"
  log "Generic hostname scan: $CAPTURE_GENERIC_HOSTNAMES"
  log "Stream flow scan: $STREAM_FLOW_SCAN source_ips=${SOURCE_IPS:-all-devices} min_bytes=$STREAM_MIN_BYTES min_delta=$STREAM_MIN_DELTA require_growth=$STREAM_REQUIRE_GROWTH scan_every=$STREAM_SCAN_EVERY target=$STREAM_FLOW_TARGET"
  log "Exclusion resolver: $EXCLUDE_RESOLVE_CACHE every=${EXCLUDE_RESOLVE_EVERY}s reverse_dns=$REVERSE_DNS_CHECK"
  log "Exclude net set: $EXCLUDE_NET_SET nets=$(echo "$EXCLUDE_NETS" | $AWK '{print NF+0}')"
  log "Vaste routes: $FIXED_DST_SET (VPN Director bestemmingen), $FIXED_SRC_SET (VPN Director apparaten), VPN Routing policies: $( [ -s "$CACHE_FIXED_SETS" ] && $TR '\n' ' ' < "$CACHE_FIXED_SETS" || echo geen)"
  log "Flow scan: alleen apparaten in privé-netwerken (LAN, gast, IoT); router zelf uitgesloten:${ROUTER_IPS:- n.v.t.}"

  # Start workers first; exclusion refresh mag startup niet blokkeren.
  start_promote_worker
  start_capture_workers
  set_runtime_state "RUNNING"
  write_web_status

  # Exclusion cache verversen op de achtergrond.
  (
    refresh_exclusion_ip_cache auto
    refresh_provider_ranges auto || :
  ) &

  provider_last_check="$(current_epoch)"
  restore_last_try=0
  restore_final_set || :
  # The PID is written once during initialization. Do not rewrite it.
  while true; do
    ensure_workers_alive
    write_web_status
    check_time="$(current_epoch)"
    if [ $((check_time-provider_last_check)) -ge 3600 ]; then
      provider_last_check="$check_time"
      (refresh_provider_ranges auto || :) &
    fi
    engine_persistence_tick "$check_time"
    sleep 10
  done
}
# Restore retries every 30 s until the route is usable; afterwards the
# list is saved periodically and re-applied if DVR recreated the set empty.
engine_persistence_tick(){
  tick_now="$1"
  if [ "$FINAL_RESTORE_PENDING" = 1 ]; then
    if [ "$tick_now" -lt "$restore_last_try" ] || [ $((tick_now - restore_last_try)) -ge 30 ]; then
      restore_last_try="$tick_now"
      restore_final_set || :
    fi
    return 0
  fi
  final_reconcile || :
  save_final_set auto || :
}

ipset_member_count(){
  setname="$1"
  $IPSET list "$setname" 2>/dev/null | $AWK '
    /^Members:/ {members=1; next}
    members && $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+(\/[0-9]+)?$/ {count++}
    END{print count+0}'
}

ipset_remove_excluded(){
  load_config
  rebuild_exclude_net_set
  refresh_fixed_routes auto
  for setname in "$CAND_SET" "$WAIT_SET" "$IPSET_NAME"; do
    $IPSET list "$setname" >/dev/null 2>&1 || continue
    $IPSET list "$setname" 2>/dev/null | $SED -n '/^Members:/,$p' | tail -n +2 | \
    while IFS= read -r line; do
      ip="$(echo "$line" | $SED -n 's/^[[:space:]]*\([0-9]\{1,3\}\(\.[0-9]\{1,3\}\)\{3\}\).*/\1/p')"
      [ -z "$ip" ] && continue
      if ip_is_excluded "$ip"; then
        $IPSET del "$setname" "$ip" >/dev/null 2>&1
        echo "Removed excluded IP from $setname: $ip"
      fi
    done
  done
}

tcpdump_count(){
  [ -n "$PSBIN" ] || { echo 0; return; }
  $PSBIN 2>/dev/null | $AWK '/tcpdump/ && / -A / && / -l / && $0 !~ /awk/ {c++} END{print c+0}'
}

show_ipset_compact(){
  setname="$1"
  if ! $IPSET list "$setname" >/dev/null 2>&1; then
    say "IPSet '$setname' bestaat nog niet."
    return 0
  fi
  $IPSET list "$setname" 2>/dev/null | $AWK '
    BEGIN { members=0 }
    /^Name:/ {print; next}
    /^Type:/ {print; next}
    /^Header:/ {print; next}
    /^Size in memory:/ {next}
    /^References:/ {next}
    /^Number of entries:/ {print; next}
    /^Members:/ { members=1; print; printf "%-16s  %-15s %-10s %-12s %-16s %s\n", "IP", "timeout", "packets", "bytes", "seen", "source"; next }
    members && $1 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {
      ip=$1; timeout="-"; packets="-"; bytes="-"; comment=""; seen="-"; src="-"
      for(i=2;i<=NF;i++){
        if($i=="timeout" && (i+1)<=NF) timeout=$(i+1)
        if($i=="packets" && (i+1)<=NF) packets=$(i+1)
        if($i=="bytes" && (i+1)<=NF) bytes=$(i+1)
        if($i=="comment" && (i+1)<=NF) { comment=$(i+1); gsub(/"/, "", comment) }
      }
      if(comment != "") {
        n=split(comment, parts, ";")
        for(j=1;j<=n;j++){
          if(parts[j] ~ /^seen=/) { seen=parts[j]; sub(/^seen=/, "", seen) }
          if(parts[j] ~ /^src=/) { src=parts[j]; sub(/^src=/, "", src) }
        }
        if(seen == "-" && src == "-") src=comment
      }
      printf "%-16s  timeout=%-7s packets=%-8s bytes=%-10s seen=%-15s %s\n", ip, timeout, packets, bytes, seen, src
    }'
}
status_report(){
  load_config
  cand_count="$(ipset_member_count "$CAND_SET")"
  final_count="$(ipset_member_count "$IPSET_NAME")"
  td_count="$(tcpdump_count)"
  now="$(date '+%F %T')"

  engine_pid="-"
  promote_pid="-"
  capture_alive="$(count_alive_pids_in_file "$CAP_PIDFILE")"

  if [ -f "$ENGINE_PIDFILE" ]; then
    engine_pid="$(cat "$ENGINE_PIDFILE" 2>/dev/null)"
  fi

  if [ -f "$PROMOTE_PIDFILE" ]; then
    promote_pid="$(cat "$PROMOTE_PIDFILE" 2>/dev/null)"
  fi

  runtime_state=""
  [ -f "$STATUS_FILE" ] && runtime_state="$(cat "$STATUS_FILE" 2>/dev/null)"

  if [ -n "$engine_pid" ] && [ "$engine_pid" != "-" ] && is_pid_alive "$engine_pid"; then
    case "$runtime_state" in
      STARTING) engine_state="STARTING initializing" ;;
      *) engine_state="OK running" ;;
    esac
  else
    engine_state="STOP stopped"
    engine_pid="-"
  fi

  if [ "$runtime_state" = "STARTING" ] && [ "$capture_alive" -eq 0 ]; then
    capture_state="STARTING waiting for workers"
  elif [ "$capture_alive" -gt 0 ] && [ "$td_count" -gt 0 ]; then
    capture_state="OK active ($td_count tcpdump / $capture_alive workers)"
  elif [ "$capture_alive" -gt 0 ]; then
    capture_state="WARN workers alive, tcpdump inactive"
  else
    capture_state="OFF inactive"
  fi

  if [ -n "$promote_pid" ] && [ "$promote_pid" != "-" ] && is_pid_alive "$promote_pid"; then
    promote_state="OK running"
  else
    promote_state="OFF inactive"
    promote_pid="-"
  fi

  if [ "$final_count" -gt 0 ]; then
    ipset_state="PRESENT populated"
  else
    ipset_state="EMPTY no final IPs"
  fi

  if [ "${1:-}" = compact ]; then
    [ -n "${C_RESET+x}" ] || menu_colors
    case "$engine_state" in OK*) engine_txt="$(state_text ok "actief") (pid $engine_pid)" ;; STARTING*) engine_txt="$(state_text warn "start op")" ;; *) engine_txt="$(state_text bad "gestopt")" ;; esac
    case "$capture_state" in OK*) capture_txt="$(state_text ok "actief") ($td_count tcpdump)" ;; WARN*|STARTING*) capture_txt="$(state_text warn "controleren")" ;; *) capture_txt="$(state_text bad "uit")" ;; esac
    case "$promote_state" in OK*) promote_txt="$(state_text ok "actief")" ;; *) promote_txt="$(state_text bad "uit")" ;; esac
    if learning_route_ready 2>/dev/null; then vpn_txt="$(state_text ok "klaar")"; else vpn_txt="$(state_text warn "niet klaar")"; fi
    wait_count="$(ipset_member_count "$WAIT_SET")"
    fixed_dst="$(ipset_member_count "$FIXED_DST_SET")"; fixed_src="$(ipset_member_count "$FIXED_SRC_SET")"
    fixed_pol="$( [ -s "$CACHE_FIXED_SETS" ] && wc -l < "$CACHE_FIXED_SETS" | $TR -d ' ' || echo 0)"
    printf '  %-10s %-34s %-9s %s\n' "Service" "$engine_txt" "Leren" "$promote_txt"
    printf '  %-10s %-34s %-9s %s\n' "Capture" "$capture_txt" "VPN" "$vpn_txt"
    printf '  %-10s %s%s%s via VPN | %s in beoordeling | %s op wachtlijst\n' "Lijsten" "$C_BOLD" "$final_count" "$C_RESET" "$cand_count" "$wait_count"
    printf '  %-10s %s bestemmingen | %s apparaten | %s VPN Routing-policies\n' "Vast" "$fixed_dst" "$fixed_src" "$fixed_pol"
    if [ -n "$SOURCE_IPS" ]; then
      printf '  %-10s %s\n' "IPTV" "$(source_devices_label)"
    else
      printf '  %-10s %s\n' "IPTV" "$(state_text warn "alle apparaten") - tip: 5 > 7 om je IPTV-box te kiezen"
    fi
    printf '  %s%-10s %s | controle elke %ss | %s%s\n' "$C_DIM" "LAN" "$INTERFACES" "$STREAM_SCAN_EVERY" "$now" "$C_RESET"
    return
  fi
  say "Service"
  printf '  %-20s %s\n' 'Deferred IPs' "$(ipset_member_count "$WAIT_SET")"
  printf "  %-20s %s
" "Last refresh" "$now"
  printf "  %-20s %s
" "Engine" "$engine_state"
  printf "  %-20s %s
" "Engine PID" "$engine_pid"
  printf "  %-20s %s
" "Promote loop" "$promote_state"
  printf "  %-20s %s
" "Promote PID" "$promote_pid"
  printf "  %-20s %s
" "Capture" "$capture_state"
  printf "  %-20s %s
" "Final IPSet" "$ipset_state"

  say
  say "Config"
  printf "  %-20s %s
" "Interfaces" "$INTERFACES"
  printf "  %-20s %s
" "Ports" "$PORTS"
  printf "  %-20s %s
" "Promote mode" "$PROMOTE_MODE"
  printf "  %-20s %s
" "IPSet" "$IPSET_NAME"
  printf "  %-20s %s
" "External DNS" "$ALLOW_EXTERNAL_DNS"
  printf "  %-20s %s
" "Generic scan" "$CAPTURE_GENERIC_HOSTNAMES"
  printf "  %-20s %s
" "Stream flow scan" "$STREAM_FLOW_SCAN"
  printf "  %-20s %s
" "Source IPs" "${SOURCE_IPS:-alle apparaten (LAN + Wi-Fi) - meer ruis}"
  printf "  %-20s %s bytes
" "Stream min bytes" "$STREAM_MIN_BYTES"
  printf "  %-20s %s
" "User exclude IPs" "${EXCLUDE_IPS:-none}"
  printf "  %-20s %s
" "Exclude nets" "${EXCLUDE_NETS:-none}"
  printf "  %-20s %s
" "Exclude net set" "${EXCLUDE_NET_SET:-none}"
  printf "  %-20s %s
" "Exclude resolver" "$EXCLUDE_RESOLVE_CACHE ($( [ -f "$CACHE_EXCLUDE_IPS" ] && wc -l < "$CACHE_EXCLUDE_IPS" 2>/dev/null || echo 0 ) cached IPs)"

  say
  say "Timers"
  printf "  %-20s %s (%s)
" "Promote check" "${PROMOTE_EVERY}s" "$(human_duration "$PROMOTE_EVERY")"
  printf "  %-20s %s (%s)
" "Flow scan" "${STREAM_SCAN_EVERY}s" "$(human_duration "$STREAM_SCAN_EVERY")"
  printf "  %-20s %s (%s)
" "Min age" "${MIN_AGE}s" "$(human_duration "$MIN_AGE")"
  printf "  %-20s %s (%s)
" "Candidate TTL" "${CANDIDATE_TIMEOUT}s" "$(human_duration "$CANDIDATE_TIMEOUT")"
  printf "  %-20s %s (%s)
" "Final TTL" "${FINAL_TIMEOUT}s" "$(human_duration "$FINAL_TIMEOUT")"

  say
  say "Activity"
  printf "  %-20s %s
" "Candidate IPs" "$cand_count"
  printf "  %-20s %s
" "Final IPs" "$final_count"
  printf "  %-20s %s
" "Log file" "$LOGFILE"
}

start_service(){
  if [ "${VPNIPC_INTERNAL:-0}" != 1 ]; then
    /jffs/scripts/vpn_ipcatcher.sh start
    return $?
  fi
  load_config || return 1
  rotate_log_if_needed
  cleanup_stale_state

  if is_running; then
    say "vpn_ipcatcher draait al (pid $(cat "$ENGINE_PIDFILE" 2>/dev/null))."
    return 0
  fi
  # Without Entware/tcpdump: wait quietly, no start attempt and no restart loop.
  prereq_gate || return 1

  mkdir -p "$PIDDIR" "$CACHE_DIR"
  lifecycle_context start
  hard_stop_all_instances
  rm -f "$LOCK" "$ENGINE_PIDFILE" "$PROMOTE_PIDFILE" "$CAP_PIDFILE" "$STATUS_FILE" "$WEB_STATUS_FILE"

  nohup "$0" run >/dev/null 2>&1 &
  sleep 2

  if is_running; then
    say "vpn_ipcatcher gestart (pid $(cat "$ENGINE_PIDFILE" 2>/dev/null))."
  else
    say "Start mislukt. Bekijk $LOGFILE"
    return 1
  fi
}

stop_service(){
  if [ "${VPNIPC_INTERNAL:-0}" != 1 ]; then
    /jffs/scripts/vpn_ipcatcher.sh stop
    return $?
  fi
  lifecycle_context stop
  hard_stop_all_instances
  sleep 1

  pid=""
  [ -f "$ENGINE_PIDFILE" ] && pid="$(cat "$ENGINE_PIDFILE" 2>/dev/null)"
  [ -z "$pid" ] && [ -f "$LOCK" ] && pid="$(cat "$LOCK" 2>/dev/null)"

  if [ -n "$pid" ] && is_pid_alive "$pid"; then
    kill "$pid" 2>/dev/null
    sleep 2
    if is_pid_alive "$pid"; then
      say "Proces leeft nog, stuur SIGKILL naar $pid"
      kill -9 "$pid" 2>/dev/null
      sleep 1
    fi
  fi

  kill_pid_list "$PROMOTE_PIDFILE"
  kill_pid_list "$CAP_PIDFILE"
  sleep 1
  kill_pid_list "$PROMOTE_PIDFILE"
  kill_pid_list "$CAP_PIDFILE"
  hard_stop_all_instances

  rm -f "$LOCK" "$ENGINE_PIDFILE" "$PROMOTE_PIDFILE" "$CAP_PIDFILE" "$STATUS_FILE" "$WEB_STATUS_FILE"
  say "vpn_ipcatcher gestopt."
}

restart_service(){
  if [ "${VPNIPC_INTERNAL:-0}" != 1 ]; then
    /jffs/scripts/vpn_ipcatcher.sh restart
    return $?
  fi
  stop_service
  start_service
}

show_log(){
  [ -f "$LOGFILE" ] || { say "Nog geen logbestand: $LOGFILE"; return 0; }
  ${TAIL:-tail} -n 80 "$LOGFILE"
}

live_log(){
  [ -f "$LOGFILE" ] || : > "$LOGFILE"

  # Geen Ctrl+C nodig: binnen amtm kan Ctrl+C soms de hele parent-shell raken.
  while true; do
    soft_clear
    say "============================================================"
    say " vpn_ipcatcher live log"
    say "============================================================"
    say "Laatste refresh : $(date '+%F %T')"
    say "Logbestand      : $LOGFILE"
    say "Gebruik         : druk op q + Enter om terug te gaan naar het menu"
    say "------------------------------------------------------------"
    ${TAIL:-tail} -n 25 "$LOGFILE" 2>/dev/null
    say "------------------------------------------------------------"
    printf "q + Enter = terug | Enter = verversen: "
    read -t 2 -r key 2>/dev/null || key=""
    case "$key" in q|Q|e|E) return 0 ;; esac
  done
}

show_config(){
  ensure_config
  ${CAT:-cat} "$CONF"
}

edit_config(){
  ensure_config
  if [ -n "$VI" ]; then
    "$VI" "$CONF"
    schedule_webui_publish
  else
    say "Geen editor gevonden. Bewerk handmatig: $CONF"
  fi
}

config_get_value_raw(){
  key="$1"
  ensure_config
  # Read simple KEY="value" lines without executing user input.
  $SED -n "s#^${key}=\"\(.*\)\"#\1#p; s#^${key}=\([^\"].*\)#\1#p" "$CONF" | $TAIL -n 1
}

set_config_value(){
  key="$1"; value="$2"
  case "$key" in ''|*[!A-Z_0-9]*) return 1 ;; esac
  case "$value" in *[!A-Za-z0-9.,:/_\ -]*) say "Ongeldige configuratiewaarde"; return 1 ;; esac
  ensure_config
  config_write_lock || { say "Config is tijdelijk vergrendeld; probeer opnieuw."; return 1; }
  oldval="$(config_get_value_raw "$key")"
  tmp="${CONF}.$$"
  $AWK -v key="$key" -v value="$value" '
    index($0,key "=")==1 {if(!seen++) print key "=\"" value "\""; next}
    {print}
    END {if(!seen) print key "=\"" value "\""}
  ' "$CONF" > "$tmp" || { rm -f "$tmp"; config_write_unlock; return 1; }
  mv "$tmp" "$CONF" || { rm -f "$tmp"; config_write_unlock; return 1; }
  chmod 600 "$CONF" 2>/dev/null
  config_write_unlock
  if [ "$oldval" != "$value" ]; then
    CONFIG_CHANGED=1
    schedule_webui_publish
  fi
}

normalize_words(){
  echo "$*" | $TR ',;' '  ' | $AWK '{for(i=1;i<=NF;i++) if($i!="") print $i}'
}

config_get_value(){
  key="$1"
  load_config
  eval "printf '%s' \"\${$key}\""
}

maybe_restart_after_config_change(){
  [ "${SUPPRESS_RESTART_PROMPT:-0}" = "1" ] && return 0
  if is_running; then
    say
    say "Let op: config-wijzigingen worden actief na een herstart van de catcher-engine."
    say "Dit is dus géén router-reboot, alleen deze vpn_ipcatcher service/tool."
    printf "Catcher nu herstarten? (j/N): "
    read -r ans
    case "$ans" in
      j|J|y|Y|yes|YES) restart_service; CONFIG_CHANGED=0 ;;
      *) say "Niet herstart. Gebruik later: Restart service." ;;
    esac
  fi
}

maybe_restart_once_after_batch(){
  [ "${CONFIG_CHANGED:-0}" = "1" ] || return 0
  maybe_restart_after_config_change
}

add_items_to_config_list(){
  key="$1"; item_type="$2"; items_raw="$3"
  current="$(config_get_value "$key")"
  new="$current"
  added=0
  skipped=0

  for item in $(normalize_words "$items_raw"); do
    case "$item_type" in
      ip) valid_ipv4 "$item" || { say "Ongeldig IP overgeslagen: $item"; skipped=$((skipped+1)); continue; } ;;
      net) valid_cidr "$item" || { say "Ongeldige range overgeslagen: $item"; skipped=$((skipped+1)); continue; } ;;
      *) item="$(safe_domain "$item")"; [ -n "$item" ] || { skipped=$((skipped+1)); continue; } ;;
    esac

    found=0
    for existing in $new; do [ "$existing" = "$item" ] && found=1; done
    if [ "$found" = "1" ]; then
      say "Bestaat al: $item"
      skipped=$((skipped+1))
    else
      new="$(echo "$new $item" | $AWK '{for(i=1;i<=NF;i++) if(!seen[$i]++) printf (out++?" ":"") $i; print ""}')"
      say "Toegevoegd: $item"
      added=$((added+1))
    fi
  done

  [ "$added" -gt 0 ] && set_config_value "$key" "$new"
  say "Klaar. Toegevoegd: $added, overgeslagen: $skipped"
  [ "$added" -gt 0 ] && maybe_restart_after_config_change
}

remove_items_from_config_list(){
  key="$1"; item_type="$2"; items_raw="$3"
  current="$(config_get_value "$key")"
  remove_list=""
  for item in $(normalize_words "$items_raw"); do
    case "$item_type" in
      domain) item="$(safe_domain "$item")" ;;
      ip) valid_ipv4 "$item" || item="" ;;
      net) valid_cidr "$item" || item="" ;;
    esac
    [ -n "$item" ] && remove_list="$remove_list $item"
  done

  new=""
  removed=0
  for existing in $current; do
    drop=0
    for r in $remove_list; do [ "$existing" = "$r" ] && drop=1; done
    if [ "$drop" = "1" ]; then
      say "Verwijderd: $existing"
      removed=$((removed+1))
    else
      new="$new $existing"
    fi
  done
  new="$(echo "$new" | $AWK '{for(i=1;i<=NF;i++) if(!seen[$i]++) printf (out++?" ":"") $i; print ""}')"
  [ "$removed" -gt 0 ] && set_config_value "$key" "$new"
  say "Klaar. Verwijderd: $removed"
  [ "$removed" -gt 0 ] && maybe_restart_after_config_change
}

manage_domain_exclusions(){
  while true; do
    soft_clear
    load_config
    say "============================================================"
    say " Exclude domains beheren"
    say "============================================================"
    say "Huidige domeinen: ${EXCLUDE_DOMAINS:-none}"
    say
    say " 1) Domein(en) toevoegen"
    say " 2) Domein(en) verwijderen"
    say " 3) Domeinlijst volledig vervangen"
    say " 4) Domeinlijst leegmaken"
    say " 5) Terug"
    printf "Keuze: "
    read -r choice
    case "$choice" in
      1)
        say "Voer domeinen in, gescheiden met spaties of komma's."
        printf "Toevoegen: "; read -r v
        [ -n "$v" ] && add_items_to_config_list "EXCLUDE_DOMAINS" "domain" "$v"
        press_enter ;;
      2)
        say "Voer exacte domeinen in die je wilt verwijderen."
        printf "Verwijderen: "; read -r v
        [ -n "$v" ] && remove_items_from_config_list "EXCLUDE_DOMAINS" "domain" "$v"
        press_enter ;;
      3)
        say "Nieuwe volledige domeinlijst, gescheiden met spaties."
        printf "EXCLUDE_DOMAINS= "; read -r v
        cleaned=""
        for d in $(normalize_words "$v"); do d="$(safe_domain "$d")"; [ -n "$d" ] && cleaned="$cleaned $d"; done
        cleaned="$(echo "$cleaned" | $AWK '{for(i=1;i<=NF;i++) if(!seen[$i]++) printf (out++?" ":"") $i; print ""}')"
        set_config_value "EXCLUDE_DOMAINS" "$cleaned"
        say "Domeinlijst vervangen."
        maybe_restart_after_config_change
        press_enter ;;
      4)
        printf "Weet je zeker dat je EXCLUDE_DOMAINS leeg wilt maken? (j/N): "; read -r ans
        case "$ans" in j|J|y|Y) set_config_value "EXCLUDE_DOMAINS" ""; say "Domeinlijst leeggemaakt."; maybe_restart_after_config_change ;; esac
        press_enter ;;
      5|e|E|q|Q) return 0 ;;
      *) say "Ongeldige keuze."; press_enter ;;
    esac
  done
}

manage_ip_exclusions(){
  while true; do
    soft_clear
    load_config
    say "============================================================"
    say " Exclude IPs beheren"
    say "============================================================"
    say "Eigen EXCLUDE_IPS : ${EXCLUDE_IPS:-none}"
    say "Protected IPs    : $SYSTEM_EXCLUDE_IPS"
    say
    say " 1) IP(s) toevoegen"
    say " 2) IP(s) verwijderen"
    say " 3) Eigen IP-lijst volledig vervangen"
    say " 4) Eigen IP-lijst leegmaken"
    say " 5) Verwijder uitgesloten IPs uit ipsets"
    say " 6) Terug"
    printf "Keuze: "
    read -r choice
    case "$choice" in
      1)
        say "Voer IP's in, gescheiden met spaties of komma's."
        printf "Toevoegen: "; read -r v
        [ -n "$v" ] && add_items_to_config_list "EXCLUDE_IPS" "ip" "$v"
        press_enter ;;
      2)
        say "Voer exacte IP's in die je wilt verwijderen."
        printf "Verwijderen: "; read -r v
        [ -n "$v" ] && remove_items_from_config_list "EXCLUDE_IPS" "ip" "$v"
        press_enter ;;
      3)
        say "Nieuwe volledige IP-lijst, gescheiden met spaties. Ongeldige IP's worden overgeslagen."
        printf "EXCLUDE_IPS= "; read -r v
        cleaned=""
        for ip in $(normalize_words "$v"); do valid_ipv4 "$ip" && cleaned="$cleaned $ip" || say "Ongeldig IP overgeslagen: $ip"; done
        cleaned="$(echo "$cleaned" | $AWK '{for(i=1;i<=NF;i++) if(!seen[$i]++) printf (out++?" ":"") $i; print ""}')"
        set_config_value "EXCLUDE_IPS" "$cleaned"
        say "Eigen IP-lijst vervangen."
        maybe_restart_after_config_change
        press_enter ;;
      4)
        printf "Weet je zeker dat je EXCLUDE_IPS leeg wilt maken? (j/N): "; read -r ans
        case "$ans" in j|J|y|Y) set_config_value "EXCLUDE_IPS" ""; say "Eigen IP-lijst leeggemaakt."; maybe_restart_after_config_change ;; esac
        press_enter ;;
      5) ipset_remove_excluded; press_enter ;;
      6|e|E|q|Q) return 0 ;;
      *) say "Ongeldige keuze."; press_enter ;;
    esac
  done
}

# Preset-database. Alles gaat via EXCLUDE_DOMAINS / EXCLUDE_IPS in de config.
# Dus: toevoegen = in config erbij, verwijderen = uit config eruit.
preset_domains(){
  case "$1" in
    dns_cloudflare) echo "one.one.one.one cloudflare-dns.com" ;;
    dns_quad9) echo "quad9.net" ;;
    dns_google) echo "dns.google" ;;
    dns_opendns) echo "opendns.com" ;;

    dev_github) echo "github.com api.github.com githubusercontent.com githubassets.com github.io raw.githubusercontent.com objects.githubusercontent.com" ;;

    social_meta) echo "facebook.com www.facebook.com graph.facebook.com fbcdn.net fbsbx.com mqtt-mini.facebook.com edge-mqtt.facebook.com gateway.facebook.com" ;;
    social_whatsapp) echo "whatsapp.com web.whatsapp.com static.whatsapp.net mmg.whatsapp.net media.whatsapp.net" ;;
    social_instagram) echo "instagram.com www.instagram.com cdninstagram.com i.instagram.com" ;;
    social_snapchat) echo "snapchat.com app.snapchat.com sc-analytics.appspot.com feelinsonice.appspot.com" ;;
    social_reddit) echo "reddit.com www.reddit.com redd.it redditstatic.com redditmedia.com v.redd.it" ;;
    ai_claude) echo "claude.ai anthropic.com api.anthropic.com" ;;
    ai_openai) echo "chatgpt.com chat.openai.com openai.com api.openai.com oaistatic.com oaiusercontent.com" ;;

    cam_eufy) echo "eufylife.com security-app.eufylife.com eufy.com anker.com anker-in.com" ;;
    cam_dahua_imou) echo "imoulife.com easy4ip.com lechange.com dahuasecurity.com dahuatech.com dahuap2p.com" ;;

    game_steam) echo "steamcontent.com steampowered.com steamstatic.com steamserver.net" ;;
    game_epic) echo "epicgames.com epicgamescdn.com unrealengine.com" ;;
    game_xbox) echo "xboxlive.com xboxservices.com xbox.com xsts.auth.xboxlive.com" ;;
    game_playstation) echo "playstation.net playstation.com sonyentertainmentnetwork.com" ;;
    game_nintendo) echo "nintendo.net nintendo.com nintendo-europe.com" ;;
    game_battlenet) echo "battle.net blizzard.com blzstatic.com blizzardgearstore.com" ;;

    upd_windows) echo "windowsupdate.com update.microsoft.com delivery.mp.microsoft.com download.windowsupdate.com wustat.windows.com" ;;
    upd_msstore) echo "storeedgefd.dsx.mp.microsoft.com dl.delivery.mp.microsoft.com displaycatalog.mp.microsoft.com" ;;
    upd_office) echo "officecdn.microsoft.com office.com office365.com microsoft.com msedge.net azureedge.net" ;;
    upd_apple) echo "apple.com icloud.com mzstatic.com aaplimg.com apple-dns.net appldnld.apple.com swcdn.apple.com" ;;
    upd_google) echo "googleapis.com gvt1.com gvt2.com android.clients.google.com play.googleapis.com" ;;
    upd_google_play) echo "dl.google.com play.googleapis.com android.clients.google.com redirector.gvt1.com" ;;

    tv_samsung) echo "samsungcloudsolution.net samsungcloudsolution.com samsungacr.com samsung.com" ;;
    tv_philips) echo "philips.com tpv-tech.com philips-tvconsumercare.com" ;;
    tv_android) echo "androidtv.com android.com gstatic.com googleapis.com" ;;
    tv_lg) echo "lge.com lgsmartad.com lgtvcommon.com" ;;

    stream_netflix) echo "netflix.com nflxvideo.net nflxso.net nflxext.com nflximg.net" ;;
    stream_youtube) echo "youtube.com googlevideo.com ytimg.com youtubei.googleapis.com" ;;
    stream_disney) echo "disneyplus.com disney-plus.net dssott.com bamgrid.com" ;;
    stream_prime) echo "primevideo.com amazonvideo.com aiv-cdn.net media-amazon.com" ;;
    stream_videoland) echo "videoland.com rtl.nl" ;;
    stream_viaplay) echo "viaplay.com viaplaycontent.com" ;;
  esac
}

preset_ips(){
  case "$1" in
    dns_cloudflare) echo "1.1.1.1 1.0.0.1" ;;
    dns_quad9) echo "9.9.9.9 149.112.112.112" ;;
    dns_google) echo "8.8.8.8 8.8.4.4" ;;
    dns_opendns) echo "208.67.222.222 208.67.220.220" ;;
    *) echo "" ;;
  esac
}

preset_label(){
  case "$1" in
    dns_cloudflare) echo "Cloudflare DNS" ;;
    dns_quad9) echo "Quad9 DNS" ;;
    dns_google) echo "Google DNS" ;;
    dns_opendns) echo "OpenDNS" ;;
    dev_github) echo "GitHub" ;;
    social_meta) echo "Meta / Facebook" ;;
    social_whatsapp) echo "WhatsApp" ;;
    social_instagram) echo "Instagram" ;;
    social_snapchat) echo "Snapchat" ;;
    social_reddit) echo "Reddit" ;;
    ai_claude) echo "Claude / Anthropic" ;;
    ai_openai) echo "ChatGPT / OpenAI" ;;
    cam_eufy) echo "Eufy / Anker Security" ;;
    cam_dahua_imou) echo "Dahua / Imou / Easy4IP" ;;
    game_steam) echo "Steam" ;;
    game_epic) echo "Epic Games" ;;
    game_xbox) echo "Xbox / Game Pass" ;;
    game_playstation) echo "PlayStation" ;;
    game_nintendo) echo "Nintendo" ;;
    game_battlenet) echo "Battle.net / Blizzard" ;;
    upd_windows) echo "Windows Update" ;;
    upd_msstore) echo "Microsoft Store" ;;
    upd_office) echo "Office / Microsoft CDN" ;;
    upd_apple) echo "Apple / iCloud updates" ;;
    upd_google) echo "Google / Android updates" ;;
    upd_google_play) echo "Google Play Store / app downloads" ;;
    tv_samsung) echo "Samsung Smart TV telemetry" ;;
    tv_philips) echo "Philips Smart TV telemetry" ;;
    tv_android) echo "Android TV telemetry" ;;
    tv_lg) echo "LG Smart TV telemetry" ;;
    stream_netflix) echo "Netflix" ;;
    stream_youtube) echo "YouTube" ;;
    stream_disney) echo "Disney+" ;;
    stream_prime) echo "Prime Video" ;;
    stream_videoland) echo "Videoland" ;;
    stream_viaplay) echo "Viaplay" ;;
    *) echo "$1" ;;
  esac

}

# Shared registry overrides the embedded fallback database above.
[ -f "$PRESET_LIB" ] && . "$PRESET_LIB"
type preset_nets >/dev/null 2>&1 || preset_nets(){ echo ""; }
type preset_keys_for_category >/dev/null 2>&1 || preset_keys_for_category(){ echo ""; }
type preset_category_note >/dev/null 2>&1 || preset_category_note(){ echo ""; }

preset_is_active(){
  key="$1"
  doms="$(preset_domains "$key")"
  ips="$(preset_ips "$key")"
  nets="$(preset_nets "$key")"
  any=0
  all=1
  domain_haystack=" $EXCLUDE_DOMAINS "
  ip_haystack=" $EXCLUDE_IPS $SYSTEM_EXCLUDE_IPS "
  net_haystack=" $EXCLUDE_NETS "
  for d in $doms; do
    case "$domain_haystack" in *" $d "*) any=1 ;; *) all=0 ;; esac
  done
  for ip in $ips; do
    case "$ip_haystack" in *" $ip "*) any=1 ;; *) all=0 ;; esac
  done
  for net in $nets; do
    case "$net_haystack" in *" $net "*) any=1 ;; *) all=0 ;; esac
  done
  [ -z "$doms$ips$nets" ] && { echo "-"; return; }
  [ "$all" = "1" ] && { echo "ON"; return; }
  [ "$any" = "1" ] && { echo "PART"; return; }
  echo "off"
}

apply_preset(){
  key="$1"; action="$2"
  label="$(preset_label "$key")"
  doms="$(preset_domains "$key")"
  ips="$(preset_ips "$key")"
  nets="$(preset_nets "$key")"
  say "Preset: $label"
  [ -n "$doms" ] && say "Domeinen: $doms"
  [ -n "$ips" ] && say "IPs     : $ips"
  [ -n "$nets" ] && say "Ranges  : $nets"
  case "$action" in
    add)
      [ -n "$doms" ] && add_items_to_config_list "EXCLUDE_DOMAINS" "domain" "$doms"
      [ -n "$ips" ] && add_items_to_config_list "EXCLUDE_IPS" "ip" "$ips"
      [ -n "$nets" ] && add_items_to_config_list "EXCLUDE_NETS" "net" "$nets"
      ;;
    remove)
      [ -n "$doms" ] && remove_items_from_config_list "EXCLUDE_DOMAINS" "domain" "$doms"
      [ -n "$ips" ] && remove_items_from_config_list "EXCLUDE_IPS" "ip" "$ips"
      [ -n "$nets" ] && remove_items_from_config_list "EXCLUDE_NETS" "net" "$nets"
      ;;
  esac
}

apply_preset_silent(){
  key="$1"; action="$2"
  old_suppress="$SUPPRESS_RESTART_PROMPT"
  SUPPRESS_RESTART_PROMPT=1
  apply_preset "$key" "$action"
  SUPPRESS_RESTART_PROMPT="$old_suppress"
}

repair_safe_excludes(){
  load_config
  say "Repair: EXCLUDE_DOMAINS en EXCLUDE_NETS worden vervangen door een schone veilige basislijst."
  set_config_value "EXCLUDE_DOMAINS" "$DEFAULT_EXCLUDE_DOMAINS"
  set_config_value "EXCLUDE_NETS" "$DEFAULT_EXCLUDE_NETS"
  rm -f "$CACHE_EXCLUDE_IPS" "$CACHE_EXCLUDE_TS" 2>/dev/null
  refresh_exclusion_ip_cache force
  ipset_remove_excluded
  maybe_restart_after_config_change
}

apply_recommended_safe_excludes(){
  load_config
  CONFIG_CHANGED=0
  old_suppress="$SUPPRESS_RESTART_PROMPT"
  SUPPRESS_RESTART_PROMPT=1

  # Basis die je meestal NIET via de streaming-VPN-ipset wilt laten leren.
  set_config_value "EXCLUDE_NETS" "$DEFAULT_EXCLUDE_NETS"
  for key in dns_cloudflare dns_quad9 dns_google dns_opendns dev_github social_meta social_whatsapp social_instagram social_snapchat cam_eufy cam_dahua_imou upd_connectivity; do
    apply_preset "$key" add
  done

  SUPPRESS_RESTART_PROMPT="$old_suppress"
  refresh_exclusion_ip_cache force
  ipset_remove_excluded
  maybe_restart_once_after_batch
}

category_state(){
  keys="$1"
  any=0
  all=1
  for key in $keys; do
    st="$(preset_is_active "$key")"
    case "$st" in
      ON) any=1 ;;
      PART) any=1; all=0 ;;
      off) all=0 ;;
      *) all=0 ;;
    esac
  done
  [ "$all" = "1" ] && { echo "ON"; return; }
  [ "$any" = "1" ] && { echo "PART"; return; }
  echo "off"
}

preset_category_menu(){
  title="$1"; keys="$2"; note="$3"
  while true; do
    soft_clear
    load_config
    say "============================================================"
    say " Exclusion presets - $title"
    say "============================================================"
    [ -n "$note" ] && say "$note" && say "------------------------------------------------------------"
    say "Status: ON = volledig uitgesloten, PART = deels, off = niet actief"
    say "Tip: voer meerdere nummers in, bijv. 1 2 5. Daarna krijg je maar één restart-vraag."
    say "------------------------------------------------------------"
    i=1
    for key in $keys; do
      eval "k$i='$key'"
      printf " %2s) [%-4s] %-34s\n" "$i" "$(preset_is_active "$key")" "$(preset_label "$key")"
      i=$((i+1))
    done
    preset_menu_count=$((i-1))
    say "------------------------------------------------------------"
    say "  a) Alles toevoegen      r) Alles verwijderen"
    say "  v) Toon details         E) Terug"
    printf "Keuze(s): "
    read -r choice
    case "$choice" in
      e|E|q|Q) return 0 ;;
      v|V)
        say
        for key in $keys; do
          say "$(preset_label "$key") [$(preset_is_active "$key")]"
          d="$(preset_domains "$key")"; [ -n "$d" ] && say "  Domeinen: $d"
          ip="$(preset_ips "$key")"; [ -n "$ip" ] && say "  IPs     : $ip"
          net="$(preset_nets "$key")"; [ -n "$net" ] && say "  Ranges  : $net"
        done
        press_enter ;;
      a|A)
        CONFIG_CHANGED=0
        old_suppress="$SUPPRESS_RESTART_PROMPT"; SUPPRESS_RESTART_PROMPT=1
        for key in $keys; do apply_preset "$key" add; done
        SUPPRESS_RESTART_PROMPT="$old_suppress"
        maybe_restart_once_after_batch
        press_enter ;;
      r|R)
        CONFIG_CHANGED=0
        old_suppress="$SUPPRESS_RESTART_PROMPT"; SUPPRESS_RESTART_PROMPT=1
        for key in $keys; do apply_preset "$key" remove; done
        SUPPRESS_RESTART_PROMPT="$old_suppress"
        maybe_restart_once_after_batch
        press_enter ;;
      *)
        CONFIG_CHANGED=0
        old_suppress="$SUPPRESS_RESTART_PROMPT"; SUPPRESS_RESTART_PROMPT=1
        did=0
        for n in $(normalize_words "$choice"); do
          case "$n" in
            ''|*[!0-9]*) say "Ongeldige keuze overgeslagen: $n"; continue ;;
          esac
          # Only numbers from this menu; k-variables of an earlier, longer
          # menu must never toggle a preset from another category.
          sel=""
          [ "${#n}" -le 3 ] && [ "$n" -ge 1 ] && [ "$n" -le "$preset_menu_count" ] && eval "sel=\${k$n}"
          if [ -n "$sel" ]; then
            st="$(preset_is_active "$sel")"
            # Toggle: ON/PART = verwijderen, off = toevoegen.
            case "$st" in
              ON|PART) say "Toggle uit: $(preset_label "$sel")"; apply_preset "$sel" remove ;;
              *)       say "Toggle aan:  $(preset_label "$sel")"; apply_preset "$sel" add ;;
            esac
            did=1
          else
            say "Ongeldige keuze overgeslagen: $n"
          fi
        done
        SUPPRESS_RESTART_PROMPT="$old_suppress"
        [ "$did" = "1" ] && maybe_restart_once_after_batch
        press_enter ;;
    esac
  done
}

show_all_exclusions(){
  load_config
  say "============================================================"
  say " Alle exclusions"
  say "============================================================"
  say "Vaste protected IPs  : $SYSTEM_EXCLUDE_IPS"
  say "Vaste provider-ranges: $SYSTEM_EXCLUDE_NETS"
  say "Eigen exclude IPs    : ${EXCLUDE_IPS:-none}"
  say "Exclude domains      : ${EXCLUDE_DOMAINS:-none}"
  say "Exclude nets         : ${EXCLUDE_NETS:-none}"
  say "Exclude net ipset    : ${EXCLUDE_NET_SET:-none}"
  say "Resolved cache       : ${CACHE_EXCLUDE_IPS}"
  if [ -f "$CACHE_EXCLUDE_IPS" ]; then
    say "Resolved cache IPs   : $(wc -l < "$CACHE_EXCLUDE_IPS" 2>/dev/null)"
    say "Cache age            : $(human_duration "$(cache_age_seconds)")"
  else
    say "Resolved cache IPs   : none"
  fi
  say
  say "Let op: protected IPs zijn hard geblokkeerd in de tool en mogen nooit naar ipset."
}

show_resolved_exclusion_cache(){
  load_config
  say "============================================================"
  say " Resolved exclude-cache"
  say "============================================================"
  say "Bestand : $CACHE_EXCLUDE_IPS"
  say "Status  : $EXCLUDE_RESOLVE_CACHE | refresh elke $(human_duration "$EXCLUDE_RESOLVE_EVERY")"
  [ -f "$CACHE_EXCLUDE_IPS" ] && say "Leeftijd: $(human_duration "$(cache_age_seconds)")"
  say "------------------------------------------------------------"
  if [ -s "$CACHE_EXCLUDE_IPS" ]; then
    $AWK '{printf "%-16s %s\n", $1, $2}' "$CACHE_EXCLUDE_IPS" | ${HEAD:-head} -n 200
  else
    say "Cache is leeg. Kies 'cache verversen' of voeg domein-exclusions toe."
  fi
}

exclusion_resolver_settings(){
  while true; do
    soft_clear
    load_config
    say "============================================================"
    say " Exclusion resolver instellingen"
    say "============================================================"
    say "Deze resolver zet EXCLUDE_DOMAINS tijdelijk om naar IP-exclusions."
    say "Belangrijk voor conntrack-first, omdat conntrack meestal alleen dst-IP ziet."
    say "------------------------------------------------------------"
    say " 1) Exclusion resolver aan/uit      [$EXCLUDE_RESOLVE_CACHE]"
    say " 2) Cache refresh interval          [$EXCLUDE_RESOLVE_EVERY sec = $(human_duration "$EXCLUDE_RESOLVE_EVERY")]"
    say " 3) Reverse DNS check aan/uit       [$REVERSE_DNS_CHECK]"
    say " 4) Cache nu verversen"
    say " 5) Cache bekijken"
    say " 6) Terug"
    printf "Keuze: "
    read -r c
    case "$c" in
      1) printf "Waarde (yes/no) [$EXCLUDE_RESOLVE_CACHE]: "; read -r v; [ -n "$v" ] && case "$v" in yes|no) set_config_value "EXCLUDE_RESOLVE_CACHE" "$v"; maybe_restart_after_config_change ;; *) say "Ongeldig"; press_enter ;; esac ;;
      2) printf "Seconden [$EXCLUDE_RESOLVE_EVERY]: "; read -r v; [ -n "$v" ] && case "$v" in *[!0-9]*|'') say "Ongeldig"; press_enter ;; *) set_config_value "EXCLUDE_RESOLVE_EVERY" "$v"; maybe_restart_after_config_change ;; esac ;;
      3) say "Reverse DNS is handig als een IP een bruikbare PTR-naam heeft, maar is niet waterdicht en kan iets trager zijn."; printf "Waarde (yes/no) [$REVERSE_DNS_CHECK]: "; read -r v; [ -n "$v" ] && case "$v" in yes|no) set_config_value "REVERSE_DNS_CHECK" "$v"; maybe_restart_after_config_change ;; *) say "Ongeldig"; press_enter ;; esac ;;
      4) refresh_exclusion_ip_cache force; show_resolved_exclusion_cache; press_enter ;;
      5) show_resolved_exclusion_cache; press_enter ;;
      6|e|E|q|Q) return 0 ;;
      *) say "Ongeldige keuze."; press_enter ;;
    esac
  done
}

# Dutch names for the shared preset categories (registry keys stay English).
category_label_nl(){
  case "$1" in
    "DNS providers") echo "DNS-providers" ;;
    "Social / messaging") echo "Sociaal / berichten" ;;
    "AI assistants") echo "AI-assistenten" ;;
    "Security cameras / IoT cloud") echo "Camera's / IoT-cloud" ;;
    "GitHub / dev CDN") echo "GitHub / ontwikkel-CDN" ;;
    "Games / downloads") echo "Games / downloads" ;;
    "OS / app updates") echo "Systeem- en app-updates" ;;
    "Smart TV telemetry") echo "Smart-tv-telemetrie" ;;
    "Streamingdiensten") echo "Streamingdiensten" ;;
    *) echo "$1" ;;
  esac
}

preset_exclusion_menu(){
  while true; do
    soft_clear
    load_config
    say "============================================================"
    say " Uitsluitingen en presets"
    say "============================================================"
    say " Wat hier aan staat wordt NOOIT als IPTV geleerd en blijft via WAN."
    say " Streamingdiensten: zet alles aan behalve de dienst die je IPTV is."
    say "------------------------------------------------------------"
    menu_categories="DNS providers|Social / messaging|AI assistants|Security cameras / IoT cloud|GitHub / dev CDN|Games / downloads|OS / app updates|Smart TV telemetry|Streamingdiensten"
    n=0
    OLDIFS="$IFS"; IFS='|'
    set -- $menu_categories
    IFS="$OLDIFS"
    for category in "$@"; do
      n=$((n+1))
      keys="$(preset_keys_for_category "$category")"
      eval "cat_name_$n=\"\$category\"; cat_keys_$n=\"\$keys\""
      printf " %s) %-30s [%-4s]\n" "$n" "$(category_label_nl "$category")" "$(category_state "$keys")"
    done
    menu_cat_count="$n"
    say
    say " S) Veilige basis toevoegen (DNS, GitHub, sociaal, camera's)"
    say " D) Eigen domeinen beheren      I) Eigen IP's beheren"
    say " B) Alles bekijken              C) Opgeloste uitsluit-IP's"
    say " R) Uitgesloten IP's uit de leerlijsten verwijderen"
    say " E) Terug"
    printf "Keuze: "
    read -r choice
    case "$choice" in
      [1-9])
        if [ "$choice" -le "$menu_cat_count" ]; then
          eval "sel_name=\"\$cat_name_$choice\"; sel_keys=\"\$cat_keys_$choice\""
          preset_category_menu "$(category_label_nl "$sel_name")" "$sel_keys" "$(preset_category_note "$sel_name")"
        else
          say "Ongeldige keuze."; press_enter
        fi ;;
      s|S) apply_recommended_safe_excludes; press_enter ;;
      d|D) manage_domain_exclusions ;;
      i|I) manage_ip_exclusions ;;
      b|B) show_all_exclusions; press_enter ;;
      c|C) exclusion_resolver_settings ;;
      r|R) ipset_remove_excluded; press_enter ;;
      e|E|q|Q) return 0 ;;
      *) say "Ongeldige keuze."; press_enter ;;
    esac
  done
}

# Known LAN devices: "ip name" from DHCP leases, with ASUS custom client
# names (nvram custom_clientlist) taking priority over DHCP host names.
lan_device_list(){
  custom_names="$(nvram get custom_clientlist 2>/dev/null)"
  for leases in /var/lib/misc/dnsmasq.leases /tmp/var/lib/misc/dnsmasq.leases; do
    [ -r "$leases" ] || continue
    $AWK -v custom="$custom_names" '
      BEGIN {
        n = split(custom, entries, "<")
        for (i = 1; i <= n; i++) { split(entries[i], f, ">"); if (f[1] != "" && f[2] != "") name[toupper(f[2])] = f[1] }
      }
      $3 ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/ {
        label = name[toupper($2)]
        if (label == "") label = ($4 != "*" ? $4 : $3)
        gsub(/[^A-Za-z0-9 ._()-]/, "", label)
        if (!seen[$3]++) print $3, label
      }' "$leases"
    return 0
  done
}

# Choose the IPTV devices (SOURCE_IPS) from the router's device list.
choose_source_devices(){
  while true; do
    soft_clear
    load_config
    say "============================================================"
    say " IPTV-apparaten kiezen (bron-IP's)"
    say "============================================================"
    say " Kies je IPTV-box(en) of tv. Dan leert IP Catcher alleen van die"
    say " apparaten en kan ander verkeer nooit per ongeluk via de VPN gaan."
    say " Huidig: ${SOURCE_IPS:-alle apparaten}"
    say "------------------------------------------------------------"
    devices_file="$(make_temp_file "$CACHE_DIR/devices")" || { mkdir -p "$CACHE_DIR"; devices_file="$(make_temp_file "$CACHE_DIR/devices")"; }
    lan_device_list > "$devices_file" 2>/dev/null
    for ip in $SOURCE_IPS; do
      $GREP -q "^$ip " "$devices_file" 2>/dev/null || echo "$ip (niet online)" >> "$devices_file"
    done
    n=0
    while read -r dev_ip dev_name; do
      [ -n "$dev_ip" ] || continue
      n=$((n+1))
      mark=" "
      case " $SOURCE_IPS " in *" $dev_ip "*) mark="x" ;; esac
      printf " %2s) [%s] %-28s %s\n" "$n" "$mark" "$(printf '%s' "$dev_name" | cut -c1-28)" "$dev_ip"
    done < "$devices_file"
    [ "$n" -gt 0 ] || say " Geen apparaten gevonden in de DHCP-lijst; gebruik M om een IP in te voeren."
    say
    say " Nummer(s) = aan/uit zetten (bijv. 1 3)"
    say " M) IP handmatig invoeren    A) Alle apparaten (geen filter)"
    say " E) Terug"
    printf "Keuze: "
    read -r choice
    case "$choice" in
      e|E|q|Q) rm -f "$devices_file"; return 0 ;;
      a|A) set_config_value SOURCE_IPS ""; say "Alle apparaten worden weer bekeken."; maybe_restart_after_config_change ;;
      m|M)
        printf "IP-adres: "; read -r manual_ip
        if valid_ipv4 "$manual_ip"; then
          set_config_value SOURCE_IPS "$(normalize_words "$SOURCE_IPS $manual_ip" | $AWK '!seen[$0]++' | $TR '\n' ' ' | $SED 's/ *$//')"
          maybe_restart_after_config_change
        else
          say "Ongeldig IPv4-adres."; press_enter
        fi ;;
      *)
        new_sources="$SOURCE_IPS"; changed=0
        for pick in $(normalize_words "$choice"); do
          case "$pick" in ''|*[!0-9]*) say "Ongeldige keuze overgeslagen: $pick"; continue ;; esac
          [ "$pick" -ge 1 ] && [ "$pick" -le "$n" ] || { say "Ongeldige keuze overgeslagen: $pick"; continue; }
          pick_ip="$($SED -n "${pick}p" "$devices_file" | $AWK '{print $1}')"
          valid_ipv4 "$pick_ip" || continue
          case " $new_sources " in
            *" $pick_ip "*) new_sources="$(printf '%s\n' $new_sources | $GREP -vx "$pick_ip" | $TR '\n' ' ')" ;;
            *) new_sources="$new_sources $pick_ip" ;;
          esac
          changed=1
        done
        if [ "$changed" = 1 ]; then
          new_sources="$(normalize_words "$new_sources" | $TR '\n' ' ' | $SED 's/ *$//')"
          set_config_value SOURCE_IPS "$new_sources"
          say "Bron-apparaten: ${new_sources:-alle apparaten}"
          maybe_restart_after_config_change
        else
          press_enter
        fi ;;
    esac
    rm -f "$devices_file"
  done
}

apply_profile(){
  profile="$1"
  case "$profile" in
    stable_tv)
      set_config_value "STREAM_FLOW_SCAN" "yes"
      set_config_value "STREAM_FLOW_TARGET" "final"
      set_config_value "STREAM_MIN_BYTES" "3000000"
      set_config_value "STREAM_SCAN_EVERY" "5"
      set_config_value "PROMOTE_MODE" "bytes"
      set_config_value "MIN_AGE" "30"
      set_config_value "MIN_BYTES" "3000000"
      set_config_value "CANDIDATE_TIMEOUT" "600"
      set_config_value "FINAL_TIMEOUT" "1800"
      set_config_value "CAPTURE_GENERIC_HOSTNAMES" "no"
      say "Profiel ingesteld: Stabiel TV-profiel"
      say "Direct naar final vanaf ca. 3 MB; final blijft 30 minuten."
      ;;
    cautious)
      set_config_value "STREAM_FLOW_SCAN" "yes"
      set_config_value "STREAM_FLOW_TARGET" "candidate"
      set_config_value "STREAM_MIN_BYTES" "25000000"
      set_config_value "STREAM_SCAN_EVERY" "10"
      set_config_value "PROMOTE_MODE" "bytes"
      set_config_value "MIN_AGE" "60"
      set_config_value "MIN_BYTES" "25000000"
      set_config_value "CANDIDATE_TIMEOUT" "600"
      set_config_value "FINAL_TIMEOUT" "86400"
      set_config_value "CAPTURE_GENERIC_HOSTNAMES" "no"
      say "Profiel ingesteld: Voorzichtig leren"
      say "Eerst candidate; final pas bij ca. 25 MB; final blijft 1 dag."
      ;;
    fast_zap)
      set_config_value "STREAM_FLOW_SCAN" "yes"
      set_config_value "STREAM_FLOW_TARGET" "final"
      set_config_value "STREAM_MIN_BYTES" "1000000"
      set_config_value "STREAM_SCAN_EVERY" "3"
      set_config_value "PROMOTE_MODE" "bytes"
      set_config_value "MIN_AGE" "15"
      set_config_value "MIN_BYTES" "1000000"
      set_config_value "CANDIDATE_TIMEOUT" "300"
      set_config_value "FINAL_TIMEOUT" "900"
      set_config_value "CAPTURE_GENERIC_HOSTNAMES" "no"
      say "Profiel ingesteld: Snel zappen"
      say "Direct naar final vanaf ca. 1 MB; final blijft 15 minuten. Meer kans op bijvangst."
      ;;
    analysis)
      set_config_value "STREAM_FLOW_SCAN" "yes"
      set_config_value "STREAM_FLOW_TARGET" "candidate"
      set_config_value "STREAM_MIN_BYTES" "1000000"
      set_config_value "STREAM_SCAN_EVERY" "5"
      set_config_value "PROMOTE_MODE" "bytes"
      set_config_value "MIN_AGE" "300"
      set_config_value "MIN_BYTES" "50000000"
      set_config_value "CANDIDATE_TIMEOUT" "1800"
      set_config_value "FINAL_TIMEOUT" "86400"
      set_config_value "CAPTURE_GENERIC_HOSTNAMES" "no"
      say "Profiel ingesteld: Analyse / review"
      say "Veel zichtbaar in candidate; promotie naar final is bewust streng."
      ;;
    freeze)
      set_config_value "STREAM_FLOW_SCAN" "no"
      set_config_value "CAPTURE_GENERIC_HOSTNAMES" "no"
      set_config_value "PROMOTE_MODE" "bytes"
      say "Profiel ingesteld: Alleen bestaande final-lijst gebruiken"
      say "Nieuw leren staat uit. Bestaande final ipset blijft werken tot timeout."
      ;;
  esac
  maybe_restart_after_config_change
}

profile_menu(){
  while true; do
    soft_clear
    load_config
    say "============================================================"
    say " Profielen"
    say "============================================================"
    say "Kies een startprofiel. Dit past meerdere configwaarden tegelijk aan."
    say "Huidig: scan=$STREAM_FLOW_SCAN target=$STREAM_FLOW_TARGET threshold=$STREAM_MIN_BYTES final=$(human_duration "$FINAL_TIMEOUT") generic=$CAPTURE_GENERIC_HOSTNAMES"
    say "------------------------------------------------------------"
    say " 1) Stabiel TV-profiel"
    say "    Direct naar final vanaf ca. 3 MB, final 30 min. Aanrader voor TV-stabiliteit."
    say " 2) Voorzichtig leren"
    say "    Eerst candidate, pas final bij ca. 25 MB, final 1 dag. Minder rommel, trager."
    say " 3) Snel zappen"
    say "    Direct naar final vanaf ca. 1 MB, final 15 min. Snel, maar meer risico op bijvangst."
    say " 4) Analyse / review"
    say "    Eerst candidate, streng promoveren. Handig om te kijken wat hij ziet."
    say " 5) Alleen bestaande lijst gebruiken"
    say "    Nieuw leren uit. Handig als TV nu werkt en je geen risico wilt."
    say " 6) Terug"
    printf "Keuze: "
    read -r choice
    case "$choice" in
      1) apply_profile stable_tv; press_enter ;;
      2) apply_profile cautious; press_enter ;;
      3) apply_profile fast_zap; press_enter ;;
      4) apply_profile analysis; press_enter ;;
      5) apply_profile freeze; press_enter ;;
      6|e|E|q|Q) return 0 ;;
      *) say "Ongeldige keuze."; press_enter ;;
    esac
  done
}

timeout_settings_menu(){
  while true; do
    soft_clear
    load_config
    say "============================================================"
    say " Timers / cleanup instellingen"
    say "============================================================"
    printf "  1) Promote check    : %s sec (%s)\n" "$PROMOTE_EVERY" "$(human_duration "$PROMOTE_EVERY")"
    printf "  2) Min age          : %s sec (%s)\n" "$MIN_AGE" "$(human_duration "$MIN_AGE")"
    printf "  3) Candidate timeout: %s sec (%s)\n" "$CANDIDATE_TIMEOUT" "$(human_duration "$CANDIDATE_TIMEOUT")"
    printf "  4) Final timeout    : %s sec (%s)\n" "$FINAL_TIMEOUT" "$(human_duration "$FINAL_TIMEOUT")"
    say "  5) Veilige testwaarden zetten: age, min_age 120, final 1 dag"
    say "  6) Terug"
    say "------------------------------------------------------------"
    say "Candidate timeout = hoe lang tijdelijke IPs blijven staan."
    say "Final timeout     = hoe lang VPN Director IPs blijven staan."
    printf "Keuze: "
    read -r choice
    case "$choice" in
      1) printf "PROMOTE_EVERY seconden [$PROMOTE_EVERY]: "; read -r v; [ -n "$v" ] && set_config_value "PROMOTE_EVERY" "$v" && maybe_restart_after_config_change ;;
      2) printf "MIN_AGE seconden [$MIN_AGE]: "; read -r v; [ -n "$v" ] && set_config_value "MIN_AGE" "$v" && maybe_restart_after_config_change ;;
      3) printf "CANDIDATE_TIMEOUT seconden [$CANDIDATE_TIMEOUT]: "; read -r v; [ -n "$v" ] && set_config_value "CANDIDATE_TIMEOUT" "$v" && maybe_restart_after_config_change ;;
      4) printf "FINAL_TIMEOUT seconden [$FINAL_TIMEOUT]: "; read -r v; [ -n "$v" ] && set_config_value "FINAL_TIMEOUT" "$v" && maybe_restart_after_config_change ;;
      5)
        set_config_value "PROMOTE_MODE" "age"
        set_config_value "MIN_AGE" "120"
        set_config_value "CANDIDATE_TIMEOUT" "600"
        set_config_value "FINAL_TIMEOUT" "86400"
        say "Veilige testwaarden ingesteld."
        maybe_restart_after_config_change
        press_enter ;;
      6|e|E|q|Q) return 0 ;;
      *) say "Ongeldige keuze."; press_enter ;;
    esac
  done
}

quick_settings_menu(){
  while true; do
    soft_clear
    load_config
    say "============================================================"
    say " vpn_ipcatcher instellingen"
    say "============================================================"
    say "Kies een onderdeel. Elke optie toont eerst uitleg, de huidige waarde en een voorbeeld."
    say "Wijzigingen worden in $CONF opgeslagen."
    say "------------------------------------------------------------"
    say " 1) Interfaces        : $INTERFACES"
    say "    Waar luistert tcpdump? Meestal br0 voor LAN-clients."
    say " 2) IPSet name        : $IPSET_NAME"
    say "    De ipset die VPN Director gebruikt."
    say " 3) Ports             : $PORTS"
    say "    Welke TCP-poorten worden bekeken, meestal 80,443."
    say " 4) Promote mode      : $PROMOTE_MODE"
    say "    Wanneer gaat candidate naar final: auto/age/bytes/immediate."
    say " 5) Min age           : $MIN_AGE ($(human_duration "$MIN_AGE"))"
    say "    Minimum leeftijd voordat een candidate mag promoveren."
    say " 6) Min bytes         : $MIN_BYTES"
    say "    Minimum verkeer bij promote mode bytes/auto."
    say " 7) Beheer exclude domains"
    say "    Domeinen die nooit vertaald/toegevoegd mogen worden."
    say " 8) Beheer exclude IPs"
    say "    Eigen IP's die nooit naar candidate/final mogen."
    say " 8b) Exclude nets/ranges : ${EXCLUDE_NETS:-none}"
    say "    CIDR-ranges zoals Meta/WhatsApp/Instagram, bv. 57.144.0.0/14."
    say " 9) Profielen"
    say "    Stabiel TV, voorzichtig leren, snel zappen, analyse of freeze."
    say "10) Uitsluitingen en presets"
    say "    Per categorie: DNS, games, updates, smart-tv, streamingdiensten."
    say "11) Timers / cleanup"
    say "    Bekijk/wijzig promote-tijd, candidate TTL en final TTL."
    say "12) Generic host scan : $CAPTURE_GENERIC_HOSTNAMES"
    say "    Brede domeinscan op 80/443. Kan veel ruis geven; standaard no."
    say "13) External DNS      : $ALLOW_EXTERNAL_DNS / ${EXTERNAL_DNS_SERVER:-none}"
    say "    Standaard UIT. Niet aanzetten tenzij je dit bewust wilt."
    say "14) Stream flow scan  : $STREAM_FLOW_SCAN"
    say "    Gedragsdetectie: veel verkeer vanaf apparaten = waarschijnlijk stream."
    say "15) IPTV-apparaten    : ${SOURCE_IPS:-alle apparaten}"
    say "    Kies je IPTV-box/tv uit de apparatenlijst; leeg = alle apparaten."
    say "16) Stream threshold  : $STREAM_MIN_BYTES bytes"
    say "    Totaal verkeer voordat een flow interessant is."
    say "17) Stream delta      : $STREAM_MIN_DELTA bytes/scan"
    say "    Actuele groei tussen scans. Voorkomt oude/stale conntrack-hits."
    say "18) Stream target     : $STREAM_FLOW_TARGET"
    say "    candidate = buffer, final = direct via VPN Director."
    say "19) Terug"
    printf "Keuze: "
    read -r choice
    case "$choice" in
      1)
        say
        say "Interfaces bepalen waar de catcher meekijkt."
        say "Advies: br0. Gebruik liever geen WAN-interface, anders vang je te veel ruis."
        say "Voorbeeld: br0"
        printf "Nieuwe interfaces [$INTERFACES]: "; read -r v
        [ -n "$v" ] && set_config_value "INTERFACES" "$v" && maybe_restart_after_config_change
        ;;
      2)
        say
        say "Dit is de naam van de ipset die VPN Director moet gebruiken."
        say "Laat dit gelijk aan je VPN Director-regel."
        printf "Nieuwe IPSet naam [$IPSET_NAME]: "; read -r v
        [ -n "$v" ] && set_config_value "IPSET_NAME" "$v" && maybe_restart_after_config_change
        ;;
      3)
        say
        say "Poorten die tcpdump bekijkt. Voor streaming is 80,443 meestal genoeg."
        say "Let op: dit is niet hetzelfde als alleen videostreaming; alle TCP 80/443 verkeer op br0 kan zichtbaar zijn."
        printf "Nieuwe ports [$PORTS]: "; read -r v
        [ -n "$v" ] && set_config_value "PORTS" "$v" && maybe_restart_after_config_change
        ;;
      4)
        say
        say "Promote mode bepaalt hoe voorzichtig IPs naar de final ipset gaan."
        say "auto      = gebruikt bytes als conntrack werkt, anders age"
        say "age       = promoveert na MIN_AGE seconden"
        say "bytes     = promoveert pas na MIN_BYTES verkeer"
        say "immediate = direct toevoegen; snel maar minder veilig"
        printf "Promote mode [$PROMOTE_MODE]: "; read -r v
        case "$v" in auto|age|bytes|immediate) set_config_value "PROMOTE_MODE" "$v"; maybe_restart_after_config_change ;; "") ;; *) say "Ongeldige waarde."; press_enter ;; esac
        ;;
      5)
        say
        say "MIN_AGE voorkomt dat korte/irrelevante verbindingen meteen final worden."
        say "Voor jouw situatie is 60-180 sec veiliger dan 30 sec."
        printf "MIN_AGE seconden [$MIN_AGE]: "; read -r v
        [ -n "$v" ] && set_config_value "MIN_AGE" "$v" && maybe_restart_after_config_change
        ;;
      6)
        say
        say "MIN_BYTES voorkomt dat mini-verkeer meteen final wordt."
        say "Voorbeeld: 1000000 (= ongeveer 1 MB)"
        printf "MIN_BYTES [$MIN_BYTES]: "; read -r v
        [ -n "$v" ] && set_config_value "MIN_BYTES" "$v" && maybe_restart_after_config_change
        ;;
      7) manage_domain_exclusions ;;
      8) manage_ip_exclusions ;;
      8b|8B)
        say "CIDR-ranges die nooit naar candidate/final mogen. Voorbeeld: 57.144.0.0/14 157.240.0.0/16"
        printf "EXCLUDE_NETS [$EXCLUDE_NETS]: "; read -r v
        [ -n "$v" ] && set_config_value "EXCLUDE_NETS" "$v" && rebuild_exclude_net_set && ipset_remove_excluded && maybe_restart_after_config_change
        ;;
      9) profile_menu ;;
      10) preset_exclusion_menu ;;
      11) timeout_settings_menu ;;
      12)
        say
        say "Generic host scan zoekt losse domeinnamen in alle 80/443 payloads."
        say "Dit is handig voor brede detectie, maar veroorzaakt vaak heel veel extra IPs."
        say "Advies voor jouw situatie: no. Zet alleen op yes bij gericht testen."
        printf "Generic host scan aanzetten? (yes/no) [$CAPTURE_GENERIC_HOSTNAMES]: "; read -r v
        [ -z "$v" ] && v="$CAPTURE_GENERIC_HOSTNAMES"
        case "$v" in yes|no) set_config_value "CAPTURE_GENERIC_HOSTNAMES" "$v"; maybe_restart_after_config_change ;; *) say "Ongeldige waarde."; press_enter ;; esac
        ;;
      13)
        say
        say "External DNS fallback staat bewust standaard UIT."
        say "Als je dit aanzet, kan het script domeinen resolven via een externe DNS-server."
        say "Advies voor jouw setup: no."
        printf "External DNS toestaan? (yes/no) [$ALLOW_EXTERNAL_DNS]: "; read -r v
        [ -z "$v" ] && v="$ALLOW_EXTERNAL_DNS"
        case "$v" in yes|no) set_config_value "ALLOW_EXTERNAL_DNS" "$v" ;; *) say "Ongeldige waarde."; press_enter; continue ;; esac
        if [ "$v" = "yes" ]; then
          printf "External DNS server IP [$EXTERNAL_DNS_SERVER]: "; read -r dns
          [ -n "$dns" ] && set_config_value "EXTERNAL_DNS_SERVER" "$dns"
        else
          set_config_value "EXTERNAL_DNS_SERVER" ""
        fi
        maybe_restart_after_config_change
        ;;
      14)
        say
        say "Stream flow scan kijkt naar gedrag in conntrack: veel bytes vanaf je apparaten naar een externe 80/443 bestemming."
        say "Dit is juist bedoeld voor providers zonder vaste URL/IP-lijst."
        printf "Stream flow scan aanzetten? (yes/no) [$STREAM_FLOW_SCAN]: "; read -r v
        [ -z "$v" ] && v="$STREAM_FLOW_SCAN"
        case "$v" in yes|no) set_config_value "STREAM_FLOW_SCAN" "$v"; maybe_restart_after_config_change ;; *) say "Ongeldige waarde."; press_enter ;; esac
        ;;
      15)
        say
        choose_source_devices
        ;;
      16)
        say
        say "STREAM_MIN_BYTES bepaalt hoeveel verkeer een verbinding moet hebben voordat deze kandidaat/final wordt."
        say "Advies startwaarde: 15000000 (ongeveer 15 MB). Lager = meer IPs, hoger = minder maar mogelijk trager."
        printf "Stream min bytes [$STREAM_MIN_BYTES]: "; read -r v
        [ -n "$v" ] && set_config_value "STREAM_MIN_BYTES" "$v" && maybe_restart_after_config_change
        ;;
      17)
        say "STREAM_MIN_DELTA bepaalt hoeveel de conntrack-bytes moeten groeien tussen twee scans."
        say "Hiermee zie je beter wat NU actief is, in plaats van oude conntrack-totalen."
        say "Advies: 500000 tot 2000000. Lager = sneller, hoger = schoner."
        printf "Stream min delta [$STREAM_MIN_DELTA]: "; read -r v
        [ -n "$v" ] && set_config_value "STREAM_MIN_DELTA" "$v" && maybe_restart_after_config_change
        ;;
      18)
        say "Stream flow target: candidate = eerst tijdelijk, final = direct in VPN Director ipset."
        printf "Stream flow target (candidate/final) [$STREAM_FLOW_TARGET]: "; read -r v
        [ -z "$v" ] && v="$STREAM_FLOW_TARGET"
        case "$v" in candidate|final) set_config_value "STREAM_FLOW_TARGET" "$v"; maybe_restart_after_config_change ;; *) say "Ongeldige waarde."; press_enter ;; esac
        ;;
      19|e|E|q|Q) return 0 ;;
      *) say "Ongeldige keuze."; press_enter ;;
    esac
  done
}

show_candidate(){ load_config; show_ipset_compact "$CAND_SET"; }
show_final(){ load_config; show_ipset_compact "$IPSET_NAME"; }

live_sets(){
  load_config

  # Geen Ctrl+C nodig: q + Enter is betrouwbaarder wanneer dit vanuit amtm draait.
  while true; do
    soft_clear
    now="$(date '+%F %T')"
    td_count="$(tcpdump_count)"
    say "============================================================"
    say " vpn_ipcatcher live activity"
    say "============================================================"
    say "Laatste refresh : $now"
    say "Gebruik         : druk op q + Enter om terug te gaan naar het menu"
    say "------------------------------------------------------------"
    if is_running; then say "Engine          : running (pid $(cat "$LOCK" 2>/dev/null))"; else say "Engine          : stopped"; fi
    if [ "$td_count" -gt 0 ]; then say "Capture         : active ($td_count tcpdump)"; else say "Capture         : inactive"; fi
    say "IPs             : candidate $(ipset_member_count "$CAND_SET") | final $(ipset_member_count "$IPSET_NAME")"
    say
    say "Candidate = tijdelijke IPs die nog beoordeeld/gepromoveerd worden."
    say "Final     = IPs die echt in de VPN Director ipset staan."
    say
    say "--- Candidate (laatste 12 regels) ---"
    $IPSET list "$CAND_SET" 2>/dev/null | $TAIL -n 12
    say
    say "--- Final (laatste 12 regels) ---"
    $IPSET list "$IPSET_NAME" 2>/dev/null | $TAIL -n 12
    say "------------------------------------------------------------"
    printf "q + Enter = terug | Enter = verversen: "
    read -t 2 -r key 2>/dev/null || key=""
    case "$key" in q|Q|e|E) return 0 ;; esac
  done
}

live_stream_flows(){
  load_config
  [ -n "$CT" ] || { say "conntrack is niet gevonden."; press_enter; return 1; }
  mkdir -p "$CACHE_DIR" 2>/dev/null
  while true; do
    curfile="${LIVE_FLOW_STATE}.cur"
    tmpstate="${LIVE_FLOW_STATE}.new"
    : > "$curfile"; : > "$tmpstate"

    soft_clear
    say "============================================================"
    say " Live stream flows - actuele groei per refresh"
    say "============================================================"
    say "Laatste refresh : $(date '+%F %T')"
    say "q + Enter = terug | Enter = verversen"
    say "Totaal-drempel: $STREAM_MIN_BYTES bytes | Groei-drempel: $STREAM_MIN_DELTA bytes/refresh | Target: $STREAM_FLOW_TARGET"
    say "Let op: total is conntrack-cumulatief; delta/groei is wat nu echt oploopt."
    say "------------------------------------------------------------"
    printf "%-12s %-10s %-15s %-15s %-5s %-5s %-5s %s\n" "Total" "Delta" "Source" "Destination" "Port" "Cand" "Final" "Hint"
    say "------------------------------------------------------------"

    $CT -L 2>/dev/null | $AWK -v ports="$PORTS" '
      BEGIN { m=split(ports,pa,","); for(i=1;i<=m;i++) if(pa[i] != "") portok[pa[i]]=1 }
      /^(tcp|udp)/ && /bytes=/ {
        src=""; dst=""; dport=""; bytes=0
        for(i=1;i<=NF;i++){
          if($i ~ /^src=/ && src=="") { src=$i; sub(/^src=/,"",src) }
          if($i ~ /^dst=/ && dst=="") { dst=$i; sub(/^dst=/,"",dst) }
          if($i ~ /^dport=/ && dport=="") { dport=$i; sub(/^dport=/,"",dport) }
          if($i ~ /^bytes=/) { b=$i; sub(/^bytes=/,"",b); bytes+=b }
        }
        if(src=="" || dst=="" || dport=="") next
        if(!(dport in portok)) next
        key=src"|"dst"|"dport
        total[key]+=bytes
      }
      END { for(k in total){ split(k,a,"|"); print a[1], a[2], a[3], total[k] } }
    ' > "$curfile"

    while IFS=' ' read -r src dst dport bytes; do
      [ -z "$dst" ] && continue
      key="${src}|${dst}|${dport}"
      prev=""
      [ -f "$LIVE_FLOW_STATE" ] && prev="$($AWK -v k="$key" '$1==k {print $2; exit}' "$LIVE_FLOW_STATE" 2>/dev/null)"
      [ -z "$prev" ] && prev=0
      delta=$((bytes - prev)); [ "$delta" -lt 0 ] && delta="$bytes"
      printf '%s %s\n' "$key" "$bytes" >> "$tmpstate"
      printf '%012d %010d %s %s %s\n' "$bytes" "$delta" "$src" "$dst" "$dport"
    done < "$curfile" | sort -k2,2nr -k1,1nr | head -25 | while IFS=' ' read -r bytes delta src dst dport; do
      cand="no"; final="no"; hint="watching"
      $IPSET test "$CAND_SET" "$dst" >/dev/null 2>&1 && cand="yes"
      $IPSET test "$IPSET_NAME" "$dst" >/dev/null 2>&1 && final="yes"
      ip_is_excluded "$dst" && hint="excluded"
      [ "$hint" != "excluded" ] && ip_excluded_by_reverse_dns "$dst" && hint="ptr-excluded"
      if [ "$hint" != "excluded" ] && [ "$hint" != "ptr-excluded" ]; then
        if [ "$bytes" -ge "$STREAM_MIN_BYTES" ] && [ "$delta" -ge "$STREAM_MIN_DELTA" ]; then
          hint="active-threshold"
        elif [ "$bytes" -ge "$STREAM_MIN_BYTES" ]; then
          hint="total-high/stale?"
        fi
      fi
      printf "%-12s %-10s %-15s %-15s %-5s %-5s %-5s %s\n" "$bytes" "$delta" "$src" "$dst" "$dport" "$cand" "$final" "$hint"
    done

    mv "$tmpstate" "$LIVE_FLOW_STATE" 2>/dev/null
    rm -f "$curfile" 2>/dev/null
    say "------------------------------------------------------------"
    say "Hint: active-threshold = total boven drempel EN bytes groeien nu actief."
    printf "q + Enter = terug | Enter = verversen: "
    read -t 2 -r key 2>/dev/null || key=""
    case "$key" in q|Q|e|E) return 0 ;; esac
  done
}

# --- Menu look (amtm style). Colours only on a real terminal; plain text
# when piped, so logs and tests stay readable. NO_COLOR disables colours.
menu_colors(){
  if [ -t 1 ] && [ -z "${NO_COLOR:-}" ] && [ "${TERM:-dumb}" != dumb ]; then
    C_RESET="$(printf '\033[0m')"; C_BOLD="$(printf '\033[1m')"; C_DIM="$(printf '\033[2m')"
    C_GREEN="$(printf '\033[32m')"; C_RED="$(printf '\033[31m')"; C_YELLOW="$(printf '\033[33m')"; C_CYAN="$(printf '\033[36m')"
    C_KEY="$(printf '\033[30;42m')"; C_TITLE="$(printf '\033[30;47m')"
  else
    C_RESET=''; C_BOLD=''; C_DIM=''; C_GREEN=''; C_RED=''; C_YELLOW=''; C_CYAN=''; C_KEY=''; C_TITLE=''
  fi
}
menu_line(){ say "${C_DIM}------------------------------------------------------------${C_RESET}"; }
menu_section(){ say; say " ${C_TITLE:-} $1 ${C_RESET:-}"; }
# menu_item KEY LABEL [KEY LABEL]: one or two items on a line.
menu_item(){
  if [ -n "${C_KEY:-}" ]; then
    first="$(printf ' %s %-2s %s %-26s' "$C_KEY" "$1" "$C_RESET" "$2")"
    [ -n "${3:-}" ] && first="$first$(printf '%s %-2s %s %s' "$C_KEY" "$3" "$C_RESET" "$4")"
  else
    first="$(printf ' %3s) %-26s' "$1" "$2")"
    [ -n "${3:-}" ] && first="$first$(printf ' %3s) %s' "$3" "$4")"
  fi
  printf '%s\n' "$first" | $SED 's/[[:space:]]*$//'
}
menu_prompt(){ printf "\n ${C_BOLD:-}Keuze:${C_RESET:-} "; }
state_text(){
  case "$1" in
    ok) printf '%s%s%s' "$C_GREEN" "$2" "$C_RESET" ;;
    warn) printf '%s%s%s' "$C_YELLOW" "$2" "$C_RESET" ;;
    *) printf '%s%s%s' "$C_RED" "$2" "$C_RESET" ;;
  esac
}
# "Name (ip), ..." for the configured IPTV devices.
source_devices_label(){
  [ -n "$SOURCE_IPS" ] || return 0
  device_names="$(lan_device_list 2>/dev/null)"
  for ip in $SOURCE_IPS; do
    name="$(printf '%s\n' "$device_names" | $AWK -v ip="$ip" '$1==ip {$1=""; sub(/^ /,""); print; exit}')"
    if [ -n "$name" ] && [ "$name" != "$ip" ]; then printf '%s (%s)\n' "$name" "$ip"; else printf '%s\n' "$ip"; fi
  done | $AWK 'NR>1{printf ", "} {printf "%s", $0} END{print ""}'
}

print_header(){
  load_config
  menu_colors
  version="$($SED -n 's/^# Version: //p' "$0" | head -n 1)"
  connection="$($SED -n '2p' /jffs/addons/vpn_ipcatcher.d/routing-selection 2>/dev/null)"
  case "$connection" in
    ovpnc[1-5]) vpn_label="OpenVPN ${connection#ovpnc}" ;;
    wgc[1-5]) vpn_label="WireGuard ${connection#wgc}" ;;
    *) vpn_label="geen VPN gekozen" ;;
  esac
  menu_line
  say " ${C_BOLD}${C_CYAN}VPN IP Catcher${C_RESET} ${C_BOLD}${version:-onbekend}${C_RESET}   IPTV via VPN, de rest via WAN"
  say " ${C_DIM}VPN:${C_RESET} $vpn_label  ${C_DIM}lijst:${C_RESET} $IPSET_NAME"
  menu_line
  status_report compact
  menu_line
}

reset_config(){
  load_config || return 1
  /jffs/scripts/vpn_ipcatcher.sh backup small || return 1
  config_write_lock || return 1
  tmp="${CONF}.$$"
  # Reset learning settings without losing the installer's VPN/list binding.
  if ! default_config | $AWK -v list="$IPSET_NAME" -v interfaces="$INTERFACES" '
    /^IPSET_NAME=/ {print "IPSET_NAME=\"" list "\""; next}
    /^INTERFACES=/ {print "INTERFACES=\"" interfaces "\""; next}
    {print}
  ' > "$tmp"; then
    rm -f "$tmp"; config_write_unlock; return 1
  fi
  chmod 600 "$tmp" && mv "$tmp" "$CONF" || { rm -f "$tmp"; config_write_unlock; return 1; }
  config_write_unlock
  : > "$CACHE_DOM2IP"
  say "Leerinstellingen teruggezet. VPN/lijstkeuze behouden; back-up gemaakt."
  maybe_restart_after_config_change
}

menu_action_key(){
  case "$1:$2" in
    main:1|main:2|main:3) printf '%s\n' "$2" ;;
    main:4) echo view ;; main:5) echo settings ;; main:6) echo vpn ;; main:7) echo maintenance ;;
    view:1) echo 4 ;; view:2) echo 5 ;; view:3) echo 6 ;; view:4) echo 7 ;; view:5) echo 8 ;; view:6) echo 9 ;; view:7) echo 10 ;;
    settings:1) echo 11 ;; settings:2) echo 12 ;; settings:3) echo 13 ;; settings:4) echo 14 ;; settings:5) echo 15 ;; settings:6) echo 16 ;; settings:7) echo 28 ;;
    vpn:1) echo 22 ;; vpn:2) echo 23 ;; vpn:3) echo 27 ;;
    maintenance:UC|maintenance:uc) echo UC ;; maintenance:U|maintenance:u) echo U ;; maintenance:FU|maintenance:fu) echo FU ;;
    maintenance:1) echo 20 ;; maintenance:2) echo 24 ;; maintenance:3) echo 26 ;; maintenance:4) echo 21 ;; maintenance:5) echo 25 ;;
    *:E|*:e|*:q|*:Q|*:exit) echo back ;;
    *) echo invalid ;;
  esac
}
menu_loop(){
  # Belangrijk: Ctrl+C in live schermen mag het hoofdmenu niet doden.
  trap ':' INT
  main_menu_section=main
  menu_colors

  while true; do
    soft_clear
    print_header
    case "$main_menu_section" in
      main)
        menu_section "Service"
        menu_item 1 "Starten" 2 "Stoppen"
        menu_item 3 "Herstarten"
        menu_section "Bekijken"
        menu_item 4 "Status en live (flows, log, lijsten)"
        menu_section "Instellen"
        menu_item 5 "Instellingen, presets, IPTV-apparaten"
        menu_item 6 "VPN en routing"
        menu_section "Beheer"
        menu_item 7 "Onderhoud en updates"
        say
        menu_item E "Terug naar amtm"
        ;;
      view)
        menu_section "Status en live"
        menu_item 1 "Volledige status" 2 "Live activiteit"
        menu_item 3 "Live log" 4 "Live verbindingen"
        menu_item 5 "Kandidaten" 6 "VPN-bestemmingen"
        menu_item 7 "Configuratie tonen"
        say
        menu_item E "Terug"
        ;;
      settings)
        menu_section "Instellingen en presets"
        menu_item 7 "IPTV-apparaten kiezen"
        menu_item 3 "Uitsluitingen en presets"
        menu_item 1 "Begeleide instellingen" 2 "Profielen"
        menu_item 4 "Configuratie bewerken" 5 "Standaardwaarden"
        menu_item 6 "Uitgesloten IP's uit de leerlijsten halen"
        say
        menu_item E "Terug"
        ;;
      vpn)
        menu_section "VPN en routing"
        menu_item 1 "VPN kiezen" 2 "VPN / lijst controleren"
        menu_item 3 "Vaste routes tonen (nooit geleerd)"
        say
        menu_item E "Terug"
        ;;
      maintenance)
        menu_section "Updates"
        menu_item UC "Update controleren (alleen kijken)"
        menu_item U "Update installeren (met lokale back-up)"
        menu_item FU "Dezelfde versie opnieuw installeren / repareren"
        menu_section "Onderhoud"
        menu_item 1 "Systeemcontrole" 2 "Back-up maken"
        menu_item 3 "Back-ups beheren" 4 "Vorige versie herstellen"
        menu_item 5 "Toevoegen aan amtm"
        say
        menu_item E "Terug"
        ;;
    esac
    menu_prompt
    read -r choice || { trap - INT; return 0; }
    choice="$(menu_action_key "$main_menu_section" "$choice")"
    echo
    case "$choice" in
      view|settings|vpn|maintenance) main_menu_section="$choice"; continue ;;
      back) [ "$main_menu_section" = main ] && { trap - INT; return 0; }; main_menu_section=main; continue ;;
      1) start_service; press_enter ;;
      2) stop_service; press_enter ;;
      3) restart_service; press_enter ;;
      4) status_report; press_enter ;;
      5) live_sets ;;
      6) live_log ;;
      7) live_stream_flows ;;
      8) show_candidate; press_enter ;;
      9) show_final; press_enter ;;
      10) show_config; say; say "Opslaan na handmatig bewerken hoeft hier niet; dit is alleen bekijken."; press_enter ;;
      11) quick_settings_menu ;;
      12) profile_menu ;;
      13) preset_exclusion_menu ;;
      14) edit_config; say; say "Opslaan in nano: Ctrl+O, Enter, Ctrl+X. Opslaan in vi: Esc, :wq, Enter."; press_enter ;;
      15)
        printf "Leerinstellingen terugzetten met lokale back-up? [j/N]: "; read -r reset_answer
        case "$reset_answer" in j|J|y|Y) reset_config; press_enter ;; esac
        ;;
      16) ipset_remove_excluded; press_enter ;;
      UC) /jffs/scripts/vpn_ipcatcher.sh check-update; press_enter ;;
      U|FU)
        update_action=update
        case "$choice" in FU|fu) update_action=force-update ;; esac
        printf "Bijwerken / repareren met verplichte lokale back-up? [j/N]: "; read -r update_answer
        case "$update_answer" in j|J|y|Y)
          /jffs/scripts/vpn_ipcatcher.sh "$update_action"; press_enter; exec /jffs/scripts/vpn_ipcatcher.sh menu
        esac
        ;;
      20) /jffs/scripts/vpn_ipcatcher.sh doctor; press_enter ;;
      21) /jffs/scripts/vpn_ipcatcher.sh rollback; exec /jffs/scripts/vpn_ipcatcher.sh menu ;;
      22) /jffs/scripts/vpn_ipcatcher.sh routing-setup; press_enter ;;
      23) /jffs/scripts/vpn_ipcatcher.sh routing-check; press_enter ;;
      27) show_fixed_routes; press_enter ;;
      28) choose_source_devices ;;
      24)
        say "1) Kleine back-up: code, instellingen en hooks"
        say "2) Uitgebreid: ook DVR-configuratie en addonhistorie"
        printf "Keuze [1/2, Enter=terug]: "; read -r backup_choice
        case "$backup_choice" in
          1) /jffs/scripts/vpn_ipcatcher.sh backup small; press_enter ;;
          2) /jffs/scripts/vpn_ipcatcher.sh backup full; press_enter ;;
        esac
        ;;
      25) /jffs/scripts/vpn_ipcatcher.sh amtm-add; press_enter ;;
      26)
        /jffs/scripts/vpn_ipcatcher.sh backup list
        say "1) Een archief verwijderen  2) Laatste vijf kleine archieven behouden"
        say "3) Oude programmakopieen opruimen (actief herstelpunt blijft)"
        say "Het actieve programmaherstelpunt wordt niet verwijderd."
        printf "Keuze [1/2/3, Enter=terug]: "; read -r backup_choice
        case "$backup_choice" in
          1)
            printf "Exacte bestandsnaam: "; read -r backup_name
            printf "Deze back-up definitief verwijderen? [j/N]: "; read -r backup_answer
            case "$backup_answer" in j|J|y|Y) /jffs/scripts/vpn_ipcatcher.sh backup delete "$backup_name" --confirmed ;; esac
            ;;
          2)
            printf "Oudere kleine archieven verwijderen (uitgebreide blijven)? [j/N]: "; read -r backup_answer
            case "$backup_answer" in j|J|y|Y) /jffs/scripts/vpn_ipcatcher.sh backup prune-small --confirmed ;; esac
            ;;
          3)
            printf "Oude programmakopieen opruimen (laatste twee en herstelpunt blijven)? [j/N]: "; read -r backup_answer
            case "$backup_answer" in j|J|y|Y) /jffs/scripts/vpn_ipcatcher.sh backup prune-code --confirmed ;; esac
            ;;
        esac
        press_enter
        ;;
      *) say "Ongeldige keuze."; press_enter ;;
    esac
  done
}

usage(){
  cat <<EOF2
Gebruik: $SELF [menu|start|stop|restart|status|show-config|edit-config|log|live-log|show-cand|show-final|live-sets|safe-excludes|repair-excludes|resolve-excludes|show-excludes|clean-excluded|fixed-routes|choose-devices|webstatus|run]

menu           Interactief menu (standaard)
start          Start engine op achtergrond
stop           Stop engine + bekende child-processen
restart        Restart engine
status         Toon status
show-config    Toon configbestand
edit-config    Open configbestand in editor
log            Toon laatste logregels
live-log       Volg log live
show-cand      Toon candidate IPSet
show-final     Toon final IPSet
live-sets      Live monitor van candidate + final
safe-excludes   Voeg DNS/GitHub/Social/Camera basis-exclusions toe en schoon ipsets op
resolve-excludes Ververs resolved exclude-cache nu
show-excludes   Toon domein/IP/range exclusions
clean-excluded Verwijder uitgesloten IPs uit candidate/final
fixed-routes   Toon vaste routes (VPN Director / VPN Routing) die nooit worden geleerd
choose-devices Kies je IPTV-apparaten (bron-IP's) uit de apparatenlijst
webstatus      Schrijf actuele WebGUI status JSON
final-saved    Toon de op /jffs bewaarde finale lijst (ip, vervaltijd, herkomst)
forget-final   Verwijder de bewaarde finale lijst (de live lijst blijft)
run           Start capture-engine direct
EOF2
}


case "$1" in
  ""|menu) menu_loop ;;
  start) start_service ;;
  stop) stop_service ;;
  restart) restart_service ;;
  status) status_report ;;
  show-config) show_config ;;
  validate-config) load_config ;;
  effective-config) effective_config ;;
  edit-config) edit_config ;;
  log) show_log ;;
  live-log) live_log ;;
  live-flows) live_stream_flows ;;
  show-cand) show_candidate ;;
  show-final) show_final ;;
  live-sets) live_sets ;;
  safe-excludes) apply_recommended_safe_excludes ;;
  repair-excludes) repair_safe_excludes ;;
  resolve-excludes) refresh_exclusion_ip_cache force || exit $?; show_resolved_exclusion_cache ;;
  provider-ranges-refresh) refresh_provider_ranges force; show_provider_ranges ;;
  provider-ranges-status) show_provider_ranges ;;
  fixed-routes) show_fixed_routes ;;
  choose-devices) choose_source_devices ;;
  show-excludes) show_all_exclusions ;;
  clean-excluded) ipset_remove_excluded ;;
  webstatus) write_web_status ;;
  final-saved) load_config && { final_saved_members || say "Geen geldige bewaarde finale lijst."; } ;;
  forget-final) rm -f "$FINAL_SAVE_FILE" "$FINAL_SAVE_FILE".tmp.* && say "Bewaarde finale lijst verwijderd; de live lijst blijft ongewijzigd." ;;
  run) run_engine ;;
  -h|--help|help) usage ;;
  *) usage; exit 1 ;;
esac
