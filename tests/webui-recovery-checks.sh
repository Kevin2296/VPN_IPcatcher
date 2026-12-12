#!/bin/sh
set -eu
work="${TMPDIR:-/tmp}/vpnipc-menu-$$"
mkdir -p "$work/user"
trap 'rm -rf "$work"' EXIT
sed -e '/^case "\$1" in/,$d' -e "s|/www/user|$work/user|g" addons/vpn_ipcatcher.d/vpn_ipcatcher_webui.sh > "$work/library"
original_path="$PATH"
set +e
. "$work/library"
PATH="$original_path"
set -e
ASP_SRC="$work/source.asp"
MENU_TREE="$work/live"
TMP_MENU_TREE="$work/tree"
printf 'vpn_ipcatcher\n' > "$ASP_SRC"
mount_webui(){ echo repair >> "$work/calls"; }
ensure_webui
[ ! -e "$work/calls" ]
printf '%s\n' 'menuName: "Addons"' '{url: "user11.asp", tabName: "vpn_ipcatcher"},' > "$TMP_MENU_TREE"
cp "$TMP_MENU_TREE" "$MENU_TREE"
cp "$ASP_SRC" "$work/user/user11.asp"
echo vpn_ipcatcher > "$work/user/user11.title"
ensure_webui
[ ! -e "$work/calls" ]
rm "$work/user/user11.asp"
ensure_webui
cp "$ASP_SRC" "$work/user/user11.asp"
echo 'menuName: "Addons"' > "$MENU_TREE"
ensure_webui
[ "$(wc -l < "$work/calls")" -eq 2 ]
echo 'PASS: missing Addons waits, healthy page untouched, lost page or stale menu triggers repair'
