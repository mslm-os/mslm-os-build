#!/bin/bash
# MSLM OS post-install check. Run as root in the VM after the first boot of the INSTALLED system. Original, CC0.
#   sudo bash post_install_check.sh [--json]
# Prints PASS / FAIL / SKIP per check. Exit code 0 only when nothing failed. SKIP is not a pass: read the reason.
# Env: MSLM_LIVE_USERS="muslim" (live-session user names to look for; default muslim, set by the live ISO).
json=0; [ "${1:-}" = --json ] && json=1
fails=0; res=()
LIVE_USERS=${MSLM_LIVE_USERS:-"muslim"}   # live session user (uid 1000); the installer must remove it
rec(){ # status name detail
  res+=("$1|$2|$3"); [ "$1" = FAIL ] && fails=$((fails+1))
  [ $json = 1 ] || printf '%-5s %-28s %s\n' "$1" "$2" "$3"
}
have(){ command -v "$1" >/dev/null 2>&1; }
svc(){ # name unit
  if ! have systemctl; then rec SKIP "$1" "systemctl missing"; return; fi
  if ! systemctl cat "$2" >/dev/null 2>&1; then rec FAIL "$1" "$2 is not installed"; return; fi
  en=$(systemctl is-enabled "$2" 2>/dev/null); ac=$(systemctl is-active "$2" 2>/dev/null)
  if [ "$ac" = active ] && { [ "$en" = enabled ] || [ "$en" = static ] || [ "$en" = alias ]; }; then rec PASS "$1" "$2 enabled and active"
  else rec FAIL "$1" "$2 enabled=$en active=$ac"; fi
}
[ "$(id -u)" -eq 0 ] || [ -n "${MSLM_CHECK_ALLOW_NONROOT:-}" ] || { echo "run as root" >&2; exit 2; }
[ -e /run/archiso ] && rec FAIL "installed-system" "this is the live ISO (/run/archiso exists), run it after installing"

svc sddm sddm.service
svc NetworkManager NetworkManager.service

# zram: a zram swap device must be in use
if have swapon; then
  if swapon --noheadings --show=NAME 2>/dev/null | grep -q '^/dev/zram'; then rec PASS "zram" "$(swapon --noheadings --show=NAME,SIZE,PRIO 2>/dev/null | grep zram | head -1 | tr -s ' ')"
  else rec FAIL "zram" "no active zram swap (is zram-generator installed and /etc/systemd/zram-generator.conf present?)"; fi
else rec SKIP "zram" "swapon missing"; fi

svc earlyoom earlyoom.service

# mslm-theme: helper exists and is executable
if have mslm-theme; then rec PASS "mslm-theme" "$(command -v mslm-theme)"; else rec FAIL "mslm-theme" "command not found"; fi

# snapper: only expected on btrfs roots of 40 GB or more
fst=$(findmnt -no FSTYPE / 2>/dev/null); size_gb=$(df -BG --output=size / 2>/dev/null | tail -1 | tr -dc 0-9)
if [ "$fst" != btrfs ]; then rec SKIP "snapper" "root is $fst, not btrfs"
elif [ "${size_gb:-0}" -lt 40 ]; then rec SKIP "snapper" "disk under 40 GB, snapshots are skipped by design"
else
  if [ -f /etc/snapper/configs/root ] && have snapper && snapper -c root list >/dev/null 2>&1; then
    rec PASS "snapper" "config root present, $(snapper -c root list --columns number 2>/dev/null | tail -n +3 | wc -l) snapshot(s)"
  else rec FAIL "snapper" "no working snapper config 'root'"; fi
  findmnt -no OPTIONS / | grep -q 'subvol=/@\(,\|$\)' && rec PASS "btrfs-layout" "root mounted from subvol @" || rec FAIL "btrfs-layout" "root is not mounted from subvol=/@"
  mountpoint -q /.snapshots && rec PASS "snapshots-mount" "/.snapshots mounted" || rec FAIL "snapshots-mount" "/.snapshots not mounted"
fi

# no leftover live user
left=""
for u in $LIVE_USERS; do getent passwd "$u" >/dev/null && left="$left $u"; done
for u in $LIVE_USERS; do [ -e "/etc/sudoers.d/$u" ] && left="$left (sudoers.d/$u)"; [ -d "/home/$u" ] && left="$left (/home/$u)"; done
[ -z "$left" ] && rec PASS "no-live-user" "none of: $LIVE_USERS" || rec FAIL "no-live-user" "found:$left"
if grep -rqsE 'NOPASSWD' /etc/sudoers /etc/sudoers.d 2>/dev/null; then rec FAIL "no-nopasswd-sudo" "NOPASSWD found in sudoers"; else rec PASS "no-nopasswd-sudo" "no NOPASSWD rules"; fi
# The live ISO autologin file must be gone, and no other autologin user may be set.
al=$(cat /etc/sddm.conf /etc/sddm.conf.d/*.conf 2>/dev/null | awk '/^\[/{sec=$0} sec=="[Autologin]" && /^[[:space:]]*User[[:space:]]*=[[:space:]]*[^[:space:]#]/{print; exit}')
if [ -e /etc/sddm.conf.d/autologin.conf ]; then rec FAIL "no-autologin" "/etc/sddm.conf.d/autologin.conf still exists"
elif [ -n "$al" ]; then rec FAIL "no-autologin" "SDDM autologin set: $al"
else rec PASS "no-autologin" "no SDDM autologin"; fi

if [ $json = 1 ]; then
  python3 - "${res[@]}" <<'PY'
import sys,json
print(json.dumps([dict(zip(("status","check","detail"),r.split("|",2))) for r in sys.argv[1:]],ensure_ascii=False))
PY
fi
[ $json = 1 ] || echo "---- $fails failed"
[ "$fails" -eq 0 ]
