#!/bin/sh
# Version: 2.10.10
PATH="/opt/bin:/opt/sbin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH
ADDON="/jffs/addons/vpn_ipcatcher.d"
SELECTION="$ADDON/routing-selection"
CONF="/jffs/scripts/vpn_ipcatcher.conf"
DVR="/jffs/scripts/domain_vpn_routing.sh"
POLICIES="/jffs/configs/domain_vpn_routing/domain_vpn_routing.conf"
GLOBAL="/jffs/configs/domain_vpn_routing/global.conf"
TABLES="/etc/iproute2/rt_tables"
CONFIG_LOCK="/tmp/vpn_ipcatcher_config.lock"
find_bin(){ for file in "$@"; do [ -f "$file" ] && [ -x "$file" ] && { printf '%s\n' "$file"; return 0; }; done; return 1; }
IP="$(find_bin /usr/sbin/ip /sbin/ip /bin/ip /opt/sbin/ip /opt/bin/ip)"
IPTABLES="$(find_bin /usr/sbin/iptables /sbin/iptables /opt/sbin/iptables)"
IPSET="$(find_bin /usr/sbin/ipset /sbin/ipset /opt/sbin/ipset /opt/bin/ipset)"
error(){ printf 'Routing: %s\n' "$*" >&2; return 1; }
setting(){
  awk -v key="$2" 'index($0,key "=")==1 {v=substr($0,length(key)+2); gsub(/^["\047]|["\047]$/, "",v); result=v} END{print result}' "$1"
}
dependencies(){
  failures=0
  for tool in "$IP" "$IPTABLES" "$IPSET"; do
    [ -n "$tool" ] && [ -x "$tool" ] || failures=1
  done
  [ "$failures" = 0 ] || { error 'ip, iptables of ipset ontbreekt.'; return 1; }
  [ -s "$DVR" ] && [ -r "$POLICIES" ] && [ -r "$GLOBAL" ] || {
    error 'Domain-based VPN Routing is niet volledig geinstalleerd. Installeer/configureer dit via amtm.'; return 1;
  }
  [ "$(setting "$GLOBAL" ENABLE)" = 1 ] || { error 'Domain-based VPN Routing staat uit.'; return 1; }
  for name in tcpdump awk sed grep nslookup tr conntrack curl jq sha256sum cru; do
    located=0
    for directory in /opt/bin /opt/sbin /usr/sbin /usr/bin /sbin /bin; do
      [ -f "$directory/$name" ] && [ -x "$directory/$name" ] && { located=1; break; }
    done
    [ "$located" = 1 ] || { error "Benodigd programma ontbreekt: $name. Installeer via Entware/amtm."; failures=1; }
  done
  [ "$failures" = 0 ]
}
install_dependencies(){
  packages=''
  for name in tcpdump conntrack jq; do
    if ! find_bin "/opt/bin/$name" "/opt/sbin/$name" "/usr/sbin/$name" "/usr/bin/$name" "/sbin/$name" "/bin/$name" >/dev/null; then packages="$packages $name"; fi
  done
  [ -n "$packages" ] || return 0
  [ -x /opt/bin/opkg ] || { error 'Entware ontbreekt. Installeer dit eerst via amtm op je USB-opslag; daarna regel ik de pakketten.'; return 1; }
  echo 'Ontbrekende pakketten worden via je bestaande Entware-installatie opgehaald.'
  /opt/bin/opkg update && /opt/bin/opkg install $packages
}
set_check(){
  header="$($IPSET save "$SET" 2>/dev/null | awk '$1=="create" {print; exit}')"
  printf '%s\n' "$header" | awk '$3=="hash:ip" {for(i=4;i<=NF;i++){if($i=="timeout") t=1; if($i=="counters") c=1; if($i=="comment") m=1; if($i=="inet6") v6=1}} END{exit (!t || !c || !m || v6)?1:0}' || {
    error 'Deze DVR-IPSet mist hash:ip/IPv4, timeout, counters of comment. De installer verandert geen bestaande set met een onverenigbaar schema.'; return 1;
  }
}
valid_policy(){
  case "$1" in ''|*[!A-Za-z0-9_-]*) return 1 ;; esac
  [ "${#1}" -le 24 ]
}
valid_connection(){
  case "$1" in ovpnc[1-5]|wgc[1-5]) return 0 ;; esac
  return 1
}
policy_rows(){
  awk -F '|' 'NF>=4 && $1 !~ /^#/ && $4 ~ /^(ovpnc|wgc)[1-5]$/ {print $1 "|" $4}' "$POLICIES"
}
# Convert HTTP(S) XMLTV/EPG URLs to just their hostname. Never store
# username, password, token, query, path or port as a DVR domain rule.
normalize_force_vpn_host(){
  input="$1"
  [ -n "$input" ] && [ "$(printf '%s' "$input" | wc -c)" -le 2048 ] || return 1
  printf '%s\n' "$input" | awk '
    BEGIN {valid=1}
    {
      host=tolower($0)
      if(host ~ /^https?:\/\//){
        sub(/^https?:\/\//,"",host)
        sub(/[\/?#].*$/,"",host)
        if(host ~ /@/){valid=0;exit}
        if(host ~ /:/){
          n=split(host,parts,":")
          if(n!=2 || parts[2]!~/^[0-9]+$/){valid=0;exit}
          host=parts[1]
        }
      } else {
        if(host ~ /[\/?#@:]/){valid=0;exit}
      }
      if(host ~ /^[0-9.]+$/){valid=0;exit}
      n=split(host,labels,".")
      if(n<2 || length(host)>253){valid=0;exit}
      for(i=1;i<=n;i++){
        if(length(labels[i])>63 || labels[i]!~/^[a-z0-9]([a-z0-9-]*[a-z0-9])?$/){valid=0;exit}
      }
      if(valid) print host
    }
    END {if(!valid)exit 1}
  '
}

# Never leave the same force-VPN host simultaneously in multiple policies.
force_domain_conflict(){
  chosen="$1"; host="$2"
  policy_rows | while IFS="|" read -r other_policy other_connection; do
    [ "$other_policy" = "$chosen" ] && continue
    valid_policy "$other_policy" || continue
    other_file="$(dirname "$POLICIES")/policy_$other_policy""_domainlist"
    [ -f "$other_file" ] && [ ! -L "$other_file" ] || continue
    if grep -Fxi "$host" "$other_file" >/dev/null 2>&1; then
      printf '%s (%s)\n' "$other_policy" "$other_connection"
    fi
  done
  return 0
}

# Querying does not imply routing. Check DVR produced an active IPv4 route.
verify_force_domain_route(){
  chosen="$1"; host="$2"; vpn="$3"
  ipfile="$(dirname "$POLICIES")/policy_$chosen""_domaintoIP"
  setname="DVR-$chosen-v4"
  [ -r "$ipfile" ] && $IPSET list "$setname" >/dev/null 2>&1 ||
    { error "Geen DVR-IPSet/DNS-resultaat voor $host"; return 1; }
  found=0
  ips="$(awk -F '>>' -v host="$host" '$1==host && $2 ~ /^[0-9.]+$/ {print $2}' "$ipfile")"
  for ip in $ips; do
    if $IPSET test "$setname" "$ip" >/dev/null 2>&1; then
      found=$((found+1))
    fi
  done
  [ "$found" -gt 0 ] ||
    { error "Domein opgeslagen, maar $host heeft geen actief IPv4-adres in de DVR-IPSet. Controleer DNS en querypolicy."; return 1; }
  printf 'Altijd-VPN: %s -> policy %s -> %s (%s actieve IPv4-adressen)\n' "$host" "$chosen" "$vpn" "$found"
}

domain_add(){
  requested_policy="$1"; requested_url="$2"
  case "$requested_policy" in ''|*[!A-Za-z0-9_-]*) error 'Ongeldige DVR-policy.'; return 1 ;; esac
  [ "$(printf '%s' "$requested_policy" | wc -c)" -le 24 ] || return 1
  requested_domain="$(normalize_force_vpn_host "$requested_url")" ||
    { error 'Gebruik een hostnaam of volledige http(s) EPG-URL zonder gebruikersnaam/wachtwoord.'; return 1; }
  # Explicit DVR rules are independent of excludes and of IPTV learning.
  grep -q '^# Version: v3.2.5' "$DVR" ||
    { error 'DVR-koppeling vereist Domain VPN Routing v3.2.5; gebruik anders DVR-menu.'; return 1; }
  row="$(policy_rows | awk -F '|' -v p="$requested_policy" '$1==p{print $2}')"
  valid_connection "$row" ||
    { error 'DVR-policy ontbreekt of is dubbel.'; return 1; }
  ( CONNECTION="$row"; mark_read && rule_check && route_check ) ||
    { error "De VPN van policy $requested_policy ($row) is niet klaar; domein niet gewijzigd."; return 1; }
  list_dir="$(dirname "$POLICIES")"
  domain_list="$list_dir/policy_$requested_policy""_domainlist"
  [ -f "$domain_list" ] && [ ! -L "$domain_list" ] ||
    { error 'DVR-domeinlijst ontbreekt of is een symlink.'; return 1; }
  [ "$(setting "$GLOBAL" ENABLE)" = 1 ] ||
    { error 'DVR staat uit.'; return 1; }
  conflict="$(force_domain_conflict "$requested_policy" "$requested_domain")"
  [ -z "$conflict" ] ||
    { error "Domein $requested_domain staat al in policy: $conflict. Kies een unieke VPN-policy."; return 1; }
  timeout_bin="$(find_bin /usr/bin/timeout /bin/timeout /opt/bin/timeout)"
  flock_bin="$(find_bin /opt/bin/flock /usr/bin/flock /bin/flock)"
  [ -n "$timeout_bin" ] && [ -n "$flock_bin" ] ||
    { error 'timeout of flock ontbreekt voor veilige DVR-koppeling.'; return 1; }
  "$ADDON/vpn_ipcatcher_backup.sh" full || return 1
  case "$("$timeout_bin" --help 2>&1)" in *'[-t '*|*'-t SECS'*) timeout_flag=-t ;; *) timeout_flag='' ;; esac
  POLICY="$requested_policy" "$timeout_bin" -s TERM $timeout_flag 60 "$flock_bin" -n /var/lock/domain_vpn_routing.lock "$DVR" adddomain "$requested_domain" </dev/null || return 1
  grep -Fx "$requested_domain" "$domain_list" >/dev/null ||
    { error 'DVR heeft het domein niet opgeslagen.'; return 1; }
  "$timeout_bin" -s TERM $timeout_flag 90 "$DVR" querypolicy "$requested_policy" </dev/null ||
    { error 'Domein opgeslagen, maar verversen van DVR is mislukt.'; return 1; }
  verify_force_domain_route "$requested_policy" "$requested_domain" "$row" || return 1
  remember_epg_host "$requested_domain"
}

# A tunnel interface that is UP is not enough: the VPN client itself must
# report a connected state (OpenVPN) or a recent handshake (WireGuard).
tunnel_usable(){
  nvram_bin="$(find_bin /bin/nvram /usr/sbin/nvram /sbin/nvram)" || nvram_bin=''
  case "$CONNECTION" in
    ovpnc*)
      [ -n "$nvram_bin" ] || return 0
      client_state="$("$nvram_bin" get "vpn_client${CONNECTION#ovpnc}_state" 2>/dev/null)"
      [ "$client_state" = 2 ] || { error "OpenVPN-client ${CONNECTION#ovpnc} is niet verbonden (state=${client_state:-leeg})."; return 1; }
      ;;
    wgc*)
      wg_bin="$(find_bin /usr/sbin/wg /usr/bin/wg /opt/bin/wg)" || return 0
      handshake="$("$wg_bin" show "$CONNECTION" latest-handshakes 2>/dev/null | awk '{if($2>m)m=$2} END{print m+0}')"
      now="$(date +%s)"
      [ "$handshake" -gt 0 ] && [ $((now - handshake)) -le 300 ] ||
        { error "WireGuard-client ${CONNECTION#wgc} heeft geen recente handshake."; return 1; }
      ;;
  esac
}

# Hostname check for EPG/IPTV hosts: which DVR policy routes it, is that VPN
# usable and does the DVR set contain its current IPv4 addresses?
epg_hosts_file(){ echo "$ADDON/epg-domains"; }
policy_for_host(){
  host="$1"
  policy_rows | while IFS='|' read -r row_policy row_connection; do
    valid_policy "$row_policy" || continue
    list="$(dirname "$POLICIES")/policy_${row_policy}_domainlist"
    [ -f "$list" ] && [ ! -L "$list" ] || continue
    if awk -v h="$host" '
      { gsub(/\r/,""); d=tolower($0) }
      d ~ /^#/ || d=="" {next}
      d==h {found=1; exit}
      substr(d,1,2)=="*." { s=substr(d,3); if (h==s || (length(h)>length(s) && substr(h, length(h)-length(s))=="." s)) {found=1; exit} }
      END{exit found?0:1}' "$list"; then
      printf '%s|%s\n' "$row_policy" "$row_connection"
    fi
  done
}
# Lines that are neither a hostname, a *.wildcard, an IPv4 nor a comment.
lint_domainlists(){
  policy_rows | while IFS='|' read -r row_policy _row_connection; do
    valid_policy "$row_policy" || continue
    list="$(dirname "$POLICIES")/policy_${row_policy}_domainlist"
    [ -r "$list" ] || continue
    awk -v p="$row_policy" '
      { line=$0; gsub(/\r/,"",line) }
      line=="" || line ~ /^#/ {next}
      line !~ /^(\*\.)?[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?(\.[A-Za-z0-9]([A-Za-z0-9-]*[A-Za-z0-9])?)*$/ {
        printf "WAARSCHUWING: ongeldige regel %d in policy %s: %s\n", NR, p, substr(line,1,60) }' "$list"
  done
}
domain_check_one(){
  host="$(normalize_force_vpn_host "$1")" || { error "Ongeldige host of EPG-URL: $1"; return 1; }
  matches="$(policy_for_host "$host")"
  [ -n "$matches" ] || { error "FOUT: $host staat in geen enkele DVR-policy; het verkeer loopt dan via WAN tenzij IP Catcher het leert."; return 1; }
  [ "$(printf '%s\n' "$matches" | wc -l)" -eq 1 ] || { error "FOUT: $host staat in meerdere policies: $(printf '%s' "$matches" | tr '\n' ' ')"; return 1; }
  chk_policy="${matches%%|*}"; CONNECTION="${matches#*|}"
  ( mark_read && rule_check && route_check && tunnel_usable ) || { error "FOUT: $host -> policy $chk_policy, maar $CONNECTION is niet bruikbaar."; return 1; }
  setname="DVR-$chk_policy-v4"
  $IPSET list "$setname" >/dev/null 2>&1 || { error "FOUT: DVR-IPSet $setname ontbreekt."; return 1; }
  resolved="$(nslookup "$host" 127.0.0.1 2>/dev/null | awk '/^Name:/ {n=1; next} n && /^Address/ {for(i=2;i<=NF;i++) if($i ~ /^[0-9]+\.[0-9]+\.[0-9]+\.[0-9]+$/) print $i}' | sort -u)"
  total=0; inset=0
  for ip in $resolved; do
    total=$((total+1))
    $IPSET test "$setname" "$ip" >/dev/null 2>&1 && inset=$((inset+1))
  done
  if [ "$total" -eq 0 ]; then
    printf 'LET OP: %s -> policy %s -> %s, maar de naam gaf geen IPv4-adres.\n' "$host" "$chk_policy" "$CONNECTION"; return 1
  fi
  if [ "$inset" -lt "$total" ]; then
    printf 'LET OP: %s -> policy %s -> %s, maar %s van %s IPv4-adressen staan (nog) niet in %s. DVR voegt ze toe bij de volgende querypolicy.\n' "$host" "$chk_policy" "$CONNECTION" $((total-inset)) "$total" "$setname"
    return 1
  fi
  printf 'OK: %s -> policy %s -> %s (%s/%s IPv4-adressen in %s)\n' "$host" "$chk_policy" "$CONNECTION" "$inset" "$total" "$setname"
}
domain_check(){
  [ -r "$POLICIES" ] || { error 'Domain VPN Routing-configuratie ontbreekt.'; return 1; }
  if [ "$#" -eq 0 ]; then
    [ -s "$(epg_hosts_file)" ] || { echo "Geen EPG-hosts bewaard. Gebruik: vpn_ipcatcher.sh epg-check <host of EPG-URL>"; lint_domainlists; return 0; }
    set -- $(awk 'NF && $1 !~ /^#/ {print $1}' "$(epg_hosts_file)")
  fi
  check_rc=0
  for check_host in "$@"; do domain_check_one "$check_host" || check_rc=1; done
  lint_domainlists
  return "$check_rc"
}
remember_epg_host(){
  [ -n "$1" ] || return 0
  # Remembering is a convenience for "doctor"; it never fails the routing change.
  hosts_file="$(epg_hosts_file)"
  mkdir -p "$ADDON" 2>/dev/null || return 0
  grep -Fx "$1" "$hosts_file" >/dev/null 2>&1 && return 0
  (umask 077; printf '%s\n' "$1" >> "$hosts_file") 2>/dev/null || :
  return 0
}

selection_read(){
  [ -f "$SELECTION" ] || { error 'Nog geen VPN/lijst gekozen. Gebruik routing-setup of de installer.'; return 1; }
  POLICY="$(sed -n '1p' "$SELECTION")"
  CONNECTION="$(sed -n '2p' "$SELECTION")"
  MODE="$(sed -n '3p' "$SELECTION")"
  case "$MODE" in ''|managed-v1) ;; *) error 'Onbekende installatie-instelling.'; return 1 ;; esac
  valid_policy "$POLICY" && valid_connection "$CONNECTION" || { error 'Ongeldige VPN/lijstselectie.'; return 1; }
  SET="DVR-${POLICY}-v4"
}
binding_read(){
  valid_policy "$POLICY" && valid_connection "$CONNECTION" || return 1
  if [ "${MODE:-}" = managed-v1 ]; then
    [ "$POLICY" = "VIPC-$CONNECTION" ] || return 1
  else
  rows="$(awk -F '|' -v policy="$POLICY" '$1==policy {print $4}' "$POLICIES")"
  [ "$rows" = "$CONNECTION" ] || { error 'De geselecteerde lijst ontbreekt, is dubbel of hoort bij een andere VPN.'; return 1; }
  fi
  mark_read || return 1
  SET="DVR-${POLICY}-v4"
}
mark_read(){
  valid_connection "$CONNECTION" || return 1
  # Some Merlin tr builds do not support POSIX character classes.
  case "$CONNECTION" in
    ovpnc*) key="OVPNC${CONNECTION#ovpnc}" ;;
    wgc*) key="WGC${CONNECTION#wgc}" ;;
  esac
  MARK="$(setting "$GLOBAL" "${key}FWMARK")"
  MASK="$(setting "$GLOBAL" "${key}MASK")"
  printf '%s\n' "$MARK/$MASK" | grep -Eq '^0x[0-9a-fA-F]+/0x[0-9a-fA-F]+$' || { error 'VPN-markering ontbreekt of is ongeldig.'; return 1; }
}
# DVR restores its own mark rules only on its next cron run (up to 15 min);
# a firewall restart (Skynet, WebUI, VPN change) wipes them meanwhile. For a
# DVR-bound list, re-add exactly DVR's own PREROUTING/OUTPUT rule when that
# chain has no mark rule for the set. DVR's "-C" then sees it as its own, so
# nothing is duplicated. An existing (possibly different) rule is left alone;
# firewall_check reports conflicts. Needs a rule to the VPN table and the set.
dvr_bound_restore(){
  [ -z "${MODE:-}" ] || return 0
  [ "$(setting "$GLOBAL" ENABLE)" = 1 ] || return 0
  { binding_read && rule_check; } 2>/dev/null || return 0
  $IPSET list "$SET" >/dev/null 2>&1 || return 0
  rules="$($IPTABLES -t mangle -S 2>/dev/null)" || return 0
  for chain in PREROUTING OUTPUT; do
    printf '%s\n' "$rules" | awk -v set="$SET" -v chain="$chain" '
      $1=="-A" && $2==chain {for(i=3;i<NF;i++) if($i=="--match-set" && $(i+1)==set) {for(j=i;j<=NF;j++) if($j=="--set-xmark" || $j=="--set-mark") found=1}}
      END{exit found?0:1}' && continue
    $IPTABLES -t mangle -A "$chain" -m set --match-set "$SET" dst -j MARK --set-xmark "$MARK/$MASK" 2>/dev/null &&
      logger -t vpn_ipcatcher "Markering hersteld na firewall-herstart: $chain $SET $MARK/$MASK" 2>/dev/null
  done
  return 0
}
managed_prepare(){
  [ "${MODE:-}" = managed-v1 ] || return 0
  [ "$(setting "$GLOBAL" ENABLE)" = 1 ] || { error 'De VPN-routing addon staat uit.'; return 1; }
  binding_read && rule_check && route_check || return 1
  owner="$ADDON/managed-$POLICY"
  [ -z "$(awk -F '|' -v policy="$POLICY" '$1==policy {print $1}' "$POLICIES")" ] || { error 'De automatische lijstnaam is al door DVR gebruikt; niets gewijzigd.'; return 1; }
  if [ -f "$owner" ]; then
    [ "$(sed -n '1p' "$owner")" = "$SET" ] || { error 'Onbekende eigenaar van de automatische lijst.'; return 1; }
    if [ "$(sed -n '2p' "$owner")" != "$MARK/$MASK" ]; then
      [ "${ALLOW_REBIND:-no}" = yes ] || { error 'VPN-instelling gewijzigd; kies opnieuw via routing-setup.'; return 1; }
      remove_managed_rules "$POLICY" || return 1
      (umask 077; printf '%s\n%s\n' "$SET" "$MARK/$MASK" > "$owner.new") && mv "$owner.new" "$owner" || return 1
    fi
  elif $IPSET list "$SET" >/dev/null 2>&1; then
    error 'Deze lijst bestaat al maar is niet van IP Catcher. Niets overschreven.'; return 1
  fi
  if ! $IPSET list "$SET" >/dev/null 2>&1; then
    $IPSET create "$SET" hash:ip family inet timeout 604800 counters comment || return 1
  fi
  set_check || return 1
  if [ ! -f "$owner" ]; then
    mkdir -p "$ADDON" || return 1
    (umask 077; printf '%s\n%s\n' "$SET" "$MARK/$MASK" > "$owner.new") && mv "$owner.new" "$owner" || return 1
  fi
  for chain in PREROUTING OUTPUT; do
    # Managed auto-IPTV routing must never overwrite a preceding explicit
    # domain-policy VPN mark. Migrate the old unguarded rule in-place.
    old_count=0
    while $IPTABLES -t mangle -C "$chain" -m set --match-set "$SET" dst -m comment --comment "VPNIPC-$POLICY" -j MARK --set-xmark "$MARK/$MASK" 2>/dev/null; do
      $IPTABLES -t mangle -D "$chain" -m set --match-set "$SET" dst -m comment --comment "VPNIPC-$POLICY" -j MARK --set-xmark "$MARK/$MASK" || return 1
      old_count=$((old_count+1))
      [ "$old_count" -lt 20 ] || { error 'Te veel oude managed markregels; controleer handmatig.'; return 1; }
    done
    $IPTABLES -t mangle -C "$chain" -m set --match-set "$SET" dst -m mark --mark 0x0/0xf000 -m comment --comment "VPNIPC-$POLICY" -j MARK --set-xmark "$MARK/$MASK" 2>/dev/null && continue
    $IPTABLES -t mangle -A "$chain" -m set --match-set "$SET" dst -m mark --mark 0x0/0xf000 -m comment --comment "VPNIPC-$POLICY" -j MARK --set-xmark "$MARK/$MASK" || return 1
  done
}
remove_managed_rules(){
  old_policy="$1"
  case "$old_policy" in VIPC-ovpnc[1-5]|VIPC-wgc[1-5]) ;; *) return 1 ;; esac
  old_owner="$ADDON/managed-$old_policy"
  [ -r "$old_owner" ] || return 1
  old_set="$(sed -n '1p' "$old_owner")"
  old_mark="$(sed -n '2p' "$old_owner")"
  [ "$old_set" = "DVR-$old_policy-v4" ] || return 1
  printf '%s\n' "$old_mark" | grep -Eq '^0x[0-9a-fA-F]+/0x[0-9a-fA-F]+$' || return 1
  for old_chain in PREROUTING OUTPUT; do
    count=0
    # Remove both historical unguarded marks and 2.9.14 guarded marks, but
    # only for IP Catcher-owned rules, never external DVR policies.
    while $IPTABLES -t mangle -C "$old_chain" -m set --match-set "$old_set" dst -m mark --mark 0x0/0xf000 -m comment --comment "VPNIPC-$old_policy" -j MARK --set-xmark "$old_mark" 2>/dev/null; do
      $IPTABLES -t mangle -D "$old_chain" -m set --match-set "$old_set" dst -m mark --mark 0x0/0xf000 -m comment --comment "VPNIPC-$old_policy" -j MARK --set-xmark "$old_mark" || return 1
      count=$((count+1)); [ "$count" -lt 20 ] || return 1
    done
    while $IPTABLES -t mangle -C "$old_chain" -m set --match-set "$old_set" dst -m comment --comment "VPNIPC-$old_policy" -j MARK --set-xmark "$old_mark" 2>/dev/null; do
      $IPTABLES -t mangle -D "$old_chain" -m set --match-set "$old_set" dst -m comment --comment "VPNIPC-$old_policy" -j MARK --set-xmark "$old_mark" || return 1
      count=$((count+1)); [ "$count" -lt 20 ] || return 1
    done
  done
}
available_connections(){
  for connection in ovpnc1 ovpnc2 ovpnc3 ovpnc4 ovpnc5 wgc1 wgc2 wgc3 wgc4 wgc5; do
    if (CONNECTION="$connection"; mark_read && rule_check && route_check) >/dev/null 2>&1; then printf '%s\n' "$connection"; fi
  done
}
connection_label(){
  case "$1" in
    ovpnc*) number="${1#ovpnc}"; kind=OpenVPN; name="$(nvram get "vpn_client${number}_desc" 2>/dev/null)" ;;
    wgc*) number="${1#wgc}"; kind=WireGuard; name="$(nvram get "wgc${number}_desc" 2>/dev/null)" ;;
  esac
  name="$(printf '%s\n' "$name" | awk 'NR==1 {gsub(/[[:cntrl:]]/, ""); printf "%s", substr($0,1,60)}')"
  printf '%s %s%s\n' "$kind" "$number" "${name:+ - $name}"
}
automatic_lan(){
  CAPTURE="$(setting "$CONF" INTERFACES)"
  if [ -z "$CAPTURE" ]; then
    CAPTURE="$($IP -o link show 2>/dev/null | awk -F ': ' '$2 ~ /^br[0-9]+$/ && $0 ~ /<([^>]*,)?UP(,|>)/ {print $2}' | tr '\n' ' ')"
  fi
  [ -n "$CAPTURE" ] || { error 'Geen actief LAN gevonden; installatie afgebroken.'; return 1; }
  for interface in $CAPTURE; do
    case "$interface" in *[!A-Za-z0-9_.:-]*|tun*|tap*|wgc*) error 'Opgeslagen LAN-instelling is ongeldig.'; return 1 ;; esac
    $IP link show "$interface" >/dev/null 2>&1 || { error 'Opgeslagen LAN is niet aanwezig.'; return 1; }
  done
}
rule_check(){
  rules="$($IP rule show 2>/dev/null)" || return 1
  table_number="$(awk -v table="$CONNECTION" '$2==table {print $1}' "$TABLES" 2>/dev/null)"
  printf '%s\n' "$rules" | awk -v expected="$MARK/$MASK" -v name="$CONNECTION" -v number="$table_number" '
    {mark=""; table=""; for(i=1;i<=NF;i++){if($i=="fwmark") mark=$(i+1); if($i=="lookup" || $i=="table") table=$(i+1)}
     if(mark==expected && (table==name || (number!="" && table==number))) good=1;
     if(mark==expected && (table!="" && table!=name && (number=="" || table!=number))) bad=1}
    END{exit (!good || bad)?1:0}' || { error 'Geen eenduidige markering naar de gekozen VPN-routingtabel.'; return 1; }
}
firewall_check(){
  rules="$($IPTABLES -t mangle -S 2>/dev/null)" || return 1
  printf '%s\n' "$rules" | awk -v set="$SET" -v expected="$MARK/$MASK" -v plain="$MARK" -v mode="${MODE:-}" '
    {name=""; mark=""; guard=""; for(i=1;i<=NF;i++) {
       if($i=="--match-set") name=$(i+1)
       if($i=="--set-xmark" || $i=="--set-mark") mark=$(i+1)
       if($i=="--mark") guard=$(i+1)
     }
     if(name==set && mark!="") {
       if(mark!=expected && mark!=plain) bad=1
       else {
         if(mode=="managed-v1" && guard!="0x0/0xf000") bad=1
         if($2=="PREROUTING") pre=1
         if($2=="OUTPUT") out=1
       }
     }
     if((name==set "_cand" || name==set "_exclude" || name==set "_wait") && mark!="") bad=1}
    END{exit (bad || !pre || !out)?1:0}' || { error 'Lijstmarkeringen ontbreken of conflicteren. Herstel de gekozen DVR-policy en verwijder conflicterende oude regels gericht.'; return 1; }
}
route_check(){
  routes="$($IP route show table "$CONNECTION" 2>/dev/null)" || return 1
  # Two /1 routes take precedence over a less specific default. Require both
  # halves on the same device, or a single unambiguous default.
  TUNNEL="$(printf '%s\n' "$routes" | awk '
    $1=="default" || $1=="0.0.0.0/0" || $1=="0.0.0.0/1" || $1=="128.0.0.0/1" {
      prefix=($1=="0.0.0.0/0" ? "default" : $1)
      dev=""
      for(i=2;i<NF;i++) if($i=="dev") {
        if(dev!="" && dev!=$(i+1)) dev="!"
        else dev=$(i+1)
      }
      if(dev=="" || (prefix in via && via[prefix]!=dev)) dev="!"
      via[prefix]=dev
    }
    END {
      if("0.0.0.0/1" in via || "128.0.0.0/1" in via) {
        if(via["0.0.0.0/1"]==via["128.0.0.0/1"]) print via["0.0.0.0/1"]
      } else print via["default"]
    }')"
  case "$TUNNEL" in ''|*[!A-Za-z0-9_.:-]*) error "Geen eenduidige actieve VPN-uitgang in $CONNECTION. Controleer de standaardroute of beide /1-routes."; return 1 ;; esac
  case "$CONNECTION:$TUNNEL" in ovpnc*:tun*|ovpnc*:tap*|wgc*:wgc*) ;; *) error 'De gekozen routingtabel wijst niet naar een herkenbare VPN-tunnel.'; return 1 ;; esac
  link="$($IP link show "$TUNNEL" 2>/dev/null)" || { error 'VPN-interface is niet beschikbaar.'; return 1; }
  printf '%s\n' "$link" | grep -Eq '<([^>]*,)?UP(,|>)' || { error 'VPN-interface staat niet UP.'; return 1; }
}
monitor_check(){
  [ "$(setting "$GLOBAL" ENABLE)" = 1 ] || { error 'De VPN-routing addon staat uit.'; return 1; }
  binding_read && rule_check && firewall_check || return 1
  $IPSET list "$SET" >/dev/null 2>&1 || { error 'De finale DVR-IPSet ontbreekt.'; return 1; }
  set_check || return 1
  configured_set="$(setting "$CONF" IPSET_NAME)"
  [ "$configured_set" = "$SET" ] || { error 'IP Catcher schrijft naar een andere lijst dan de geselecteerde DVR-policy.'; return 1; }
}
binding_check(){
  monitor_check && route_check || return 1
  printf 'OK: %s -> %s -> %s (mark %s/%s)\n' "$SET" "$CONNECTION" "$TUNNEL" "$MARK" "$MASK"
}
list_choices(){
  [ -r "$POLICIES" ] || return 1
  policy_rows | while IFS='|' read -r policy connection; do
    valid_policy "$policy" || continue
    printf '%s | %s | DVR-%s-v4\n' "$connection" "$policy" "$policy"
  done
}
configure(){
  install_dependencies || return 1
  dependencies || return 1
  if [ ! -t 0 ]; then error 'VPN-selectie vereist een interactief SSH/menu-venster.'; return 1; fi
  previous_mode="$(sed -n '3p' "$SELECTION" 2>/dev/null)"
  previous_policy="$(sed -n '1p' "$SELECTION" 2>/dev/null)"
  choices="$(available_connections)"
  [ -n "$choices" ] || { error 'Geen werkende VPN gevonden. Zet je gewenste VPN aan in de ASUS WebUI en probeer opnieuw.'; return 1; }
  total="$(printf '%s\n' "$choices" | wc -l | tr -d ' ')"
  echo 'Welke VPN wil je gebruiken? De lijsten regel ik automatisch.'
  index=0
  for connection in $choices; do index=$((index+1)); printf '  %s) %s\n' "$index" "$(connection_label "$connection")"; done
  if [ "$total" = 1 ]; then answer=1; echo 'Een werkende VPN gevonden; automatisch geselecteerd.'
  else printf 'Kies nummer: '; read -r answer || return 1; fi
  case "$answer" in ''|*[!0-9]*) error 'Vul een nummer uit het overzicht in.'; return 1 ;; esac
  [ "${#answer}" -le 2 ] && [ "$answer" -ge 1 ] && [ "$answer" -le "$total" ] || return 1
  CONNECTION="$(printf '%s\n' "$choices" | sed -n "${answer}p")"
  MODE=managed-v1
  POLICY="VIPC-$CONNECTION"
  # Reuse a compatible configured list without asking users for technical names.
  previous_set="$(setting "$CONF" IPSET_NAME)"
  reuse="$(policy_rows | awk -F '|' -v set="$previous_set" -v connection="$CONNECTION" '$2==connection && "DVR-"$1"-v4"==set {print $1}')"
  if valid_policy "$reuse" && (POLICY="$reuse"; MODE=''; binding_read && firewall_check && set_check) >/dev/null 2>&1; then POLICY="$reuse"; MODE=''; fi
  binding_read && rule_check && route_check && automatic_lan || return 1
  ALLOW_REBIND=yes
  managed_prepare || return 1
  firewall_check && set_check || return 1
  mkdir "$CONFIG_LOCK" 2>/dev/null || { error 'Configuratie is vergrendeld.'; return 1; }
  echo $$ > "$CONFIG_LOCK/pid"
  trap 'rm -f "${CONF}.routing-new" "$SELECTION.new" "$CONFIG_LOCK/pid"; rmdir "$CONFIG_LOCK" 2>/dev/null' EXIT
  trap 'exit 1' HUP INT TERM
  backup="${CONF}.bak-routing-$(date +%Y%m%d-%H%M%S)-$$"
  if ! cp -p "$CONF" "$backup"; then rm -f "$CONFIG_LOCK/pid"; rmdir "$CONFIG_LOCK"; return 1; fi
  awk -v set="$SET" -v capture="$CAPTURE" '
    /^IPSET_NAME=/ {if(!s++) print "IPSET_NAME=\"" set "\""; next}
    /^INTERFACES=/ {if(!c++) print "INTERFACES=\"" capture "\""; next}
    {print}
    END{if(!s) print "IPSET_NAME=\"" set "\""; if(!c) print "INTERFACES=\"" capture "\""}
  ' "$CONF" > "${CONF}.routing-new"
  rc=$?
  if [ "$rc" = 0 ]; then
    chmod 600 "${CONF}.routing-new"
    mv "${CONF}.routing-new" "$CONF" || rc=1
    mkdir -p "$ADDON"
    printf '%s\n%s\n%s\n' "$POLICY" "$CONNECTION" "$MODE" > "$SELECTION.new" || rc=1
    chmod 600 "$SELECTION.new"
    [ "$rc" != 0 ] || mv "$SELECTION.new" "$SELECTION" || rc=1
  fi
  if [ "$rc" != 0 ]; then cp -p "$backup" "$CONF"; fi
  rm -f "${CONF}.routing-new" "$SELECTION.new" "$CONFIG_LOCK/pid"
  rmdir "$CONFIG_LOCK"
  [ "$rc" = 0 ] && binding_check || return 1
  if [ "$previous_mode" = managed-v1 ] && [ "$previous_policy" != "$POLICY" ]; then remove_managed_rules "$previous_policy" || return 1; fi
  echo 'Klaar: VPN gekozen, lijsten en LAN automatisch ingesteld.'
}
case "${1:-check}" in
  configure) configure ;;
  check) selection_read && binding_check ;;
  monitor-check) selection_read && monitor_check ;;
  # Read-only: rule, firewall mark, VPN table route, interface UP, DVR set
  # and the VPN client state. Used before restoring a saved final list.
  ready) selection_read && binding_check >/dev/null && tunnel_usable ;;
  domain-check) shift; domain_check "$@" ;;
  prepare)
    (
      # Firewall hooks and periodic checks must not add the same mark concurrently.
      mkdir "$CONFIG_LOCK" 2>/dev/null || { error 'Configuratie is vergrendeld; prepare overgeslagen.'; exit 1; }
      echo $$ > "$CONFIG_LOCK/pid"
      trap 'rm -f "$CONFIG_LOCK/pid"; rmdir "$CONFIG_LOCK" 2>/dev/null' EXIT
      trap 'exit 1' HUP INT TERM
      selection_read && managed_prepare && dvr_bound_restore && binding_check
    )
    ;;
  domain-add) shift; domain_add "$@" ;;
  policies) policy_rows ;;
  list) list_choices ;;
  dependencies) dependencies ;;
  install-dependencies) install_dependencies && dependencies ;;
  *) error 'Gebruik: routing {configure|check|list|dependencies}' ;;
esac
