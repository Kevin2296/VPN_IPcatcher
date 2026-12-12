#!/bin/sh
# Version: 2.10.10
# Documented amtm personal_script.mod registry, not the amtm program itself.
set -eu
PATH="/opt/bin:/opt/sbin:/usr/sbin:/usr/bin:/sbin:/bin"
export PATH
umask 077
DIRECTORY=/jffs/addons/amtm
REGISTRY="$DIRECTORY/personalscript.conf"
ENGINE=/jffs/scripts/vpn_ipcatcher.sh
LOCK=/tmp/vpn_ipcatcher_amtm.lock
[ -s "$ENGINE" ] || { echo 'IP Catcher ontbreekt.' >&2; exit 1; }
if ! grep -q 'personalscript.conf' "$DIRECTORY/a_fw/amtm.mod" "$DIRECTORY/amtm.mod" "$DIRECTORY/personal_script.mod" 2>/dev/null; then
  echo 'Open eerst amtm en werk amtm bij. Persoonlijke scripts worden door deze versie nog niet herkend.' >&2
  exit 1
fi
[ ! -L "$REGISTRY" ] || { echo 'Registratie is een symlink; niets gewijzigd.' >&2; exit 1; }
mkdir "$LOCK" 2>/dev/null || { echo 'Registratie bezig; probeer later opnieuw.' >&2; exit 1; }
trap 'rm -f "$REGISTRY.new"; rmdir "$LOCK" 2>/dev/null || true' EXIT
trap 'exit 1' HUP INT TERM
# Detect the actual personal-script selector so older amtm installations keep their limit.
limit=4
if grep -Fq '[Pp][1-8]' "$DIRECTORY/a_fw/amtm.mod" "$DIRECTORY/amtm.mod" 2>/dev/null; then
  limit=8
fi
if [ -f "$REGISTRY" ]; then
  if grep -Fxq "$ENGINE" "$REGISTRY"; then echo 'IP Catcher staat al bij de persoonlijke scripts in amtm.'; exit 0; fi
  count="$(awk '{n+=NF} END{print n+0}' "$REGISTRY")"
  [ "$count" -lt "$limit" ] || { echo "Alle $limit amtm-plaatsen zijn bezet. Verwijder eerst een vermelding via amtm > p." >&2; exit 1; }
  cp -p "$REGISTRY" "$REGISTRY.bak-vpnipc-$(date +%Y%m%d-%H%M%S)-$$"
  awk 'NF {print}' "$REGISTRY" > "$REGISTRY.new"
else
  : > "$REGISTRY.new"
fi
printf '%s\n' "$ENGINE" >> "$REGISTRY.new"
chmod 600 "$REGISTRY.new"
mv "$REGISTRY.new" "$REGISTRY"
echo "Toegevoegd. Open amtm opnieuw en kies p$((${count:-0}+1))."
echo 'Dit is een persoonlijk script, geen officieel amtm-addon.'
