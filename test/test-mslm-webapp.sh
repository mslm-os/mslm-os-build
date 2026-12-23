#!/bin/sh
# Offline checks for the mslm-webapp launcher that muslim-build.sh writes into the image.
# It pulls the launcher out of muslim-build.sh and runs it against stub firefox and wmctrl binaries, so the
# template refresh and the second-launch path can be checked without building or booting the ISO.
# What it does not cover: how real Firefox behaves - the lock it takes on a profile, and the forwarding that
# brings the open window to the front - which still needs a booted image.
set -u

src=$(cd "$(dirname "$0")/.." && pwd)/muslim-build.sh
[ -f "$src" ] || { echo "missing $src" >&2; exit 2; }

tmp=$(mktemp -d) || exit 2
trap 'rm -rf "$tmp"' EXIT
CALLS=$tmp/calls
mkdir -p "$CALLS" "$tmp/bin"
export CALLS

fail=0
ok()  { printf 'ok   %s\n' "$1"; }
bad() { printf 'FAIL %s\n' "$1"; fail=1; }

cat > "$tmp/bin/firefox" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$CALLS/firefox"
exit 0
STUB
cat > "$tmp/bin/wmctrl" <<'STUB'
#!/bin/sh
printf '%s\n' "$*" >> "$CALLS/wmctrl"
exit "${WMCTRL_STATUS:-0}"
STUB
chmod +x "$tmp/bin/firefox" "$tmp/bin/wmctrl"

# the launcher exactly as the build writes it, with only the template path pointed at this test's copy
launcher=$tmp/mslm-webapp
awk '/mslm-webapp <<.EOF.$/{on=1; next} on && /^EOF$/{exit} on' "$src" > "$launcher"
[ -s "$launcher" ] || { echo "could not extract mslm-webapp from $src" >&2; exit 2; }
template=$tmp/template
mkdir -p "$template/chrome"
sed -i "s|^TEMPLATE=/usr/share/mslm/firefox-profile$|TEMPLATE=$template|" "$launcher"
grep -qx "TEMPLATE=$template" "$launcher" || { echo "could not point the launcher at a test template" >&2; exit 2; }

printf 'user.js v1\n' > "$template/user.js"
printf 'css v1\n' > "$template/chrome/userChrome.css"
printf 'hash-v1\n' > "$template/VERSION"

profile=$tmp/data/mslm/profiles/adhkar
stamp=$profile/.mslm-template-version
url=file:///usr/share/mslm/adhkar/index.html

run() {   # run the launcher with the stubs on PATH
  XDG_DATA_HOME=$tmp/data PATH=$tmp/bin:$PATH sh "$launcher" adhkar "$url" 2>>"$CALLS/stderr"
}

# 1. a first launch starts Firefox on the module's own profile with the app-window flags
: > "$CALLS/firefox"; : > "$CALLS/wmctrl"
run
if grep -q -- "--profile $profile --no-remote --new-window --name mslm-adhkar --class mslm-adhkar" "$CALLS/firefox"; then
  ok "first launch opens Firefox with --no-remote --new-window on the module profile"
else
  bad "first launch used an unexpected Firefox command: $(cat "$CALLS/firefox")"
fi
[ "$(cat "$stamp" 2>/dev/null)" = hash-v1 ] && ok "first launch stamps the template version" || bad "first launch did not stamp the template version"

# 2. a failed template copy must not advance the stamp, and must be retried on the next launch
if [ "$(id -u)" = 0 ]; then
  echo "skip 2: needs a non-root user to make a template file unreadable"
else
  printf 'hash-v2\n' > "$template/VERSION"
  chmod 000 "$template/chrome/userChrome.css"
  run
  [ "$(cat "$stamp" 2>/dev/null)" = hash-v1 ] && ok "failed copy leaves the stamp alone" || bad "stamp moved to $(cat "$stamp") even though the copy failed"
  grep -q 'could not copy' "$CALLS/stderr" && ok "failed copy is reported on stderr" || bad "failed copy was silent"
  chmod 644 "$template/chrome/userChrome.css"
  run
  [ "$(cat "$stamp" 2>/dev/null)" = hash-v2 ] && ok "next launch retries the copy and stamps the new version" || bad "copy was not retried: stamp is $(cat "$stamp")"
fi

# 3. a second launch on a profile whose Firefox is still running hands the URL to that instance, and Firefox
#    forwards it to the process that owns the profile, which is what brings the open window to the front.
#    The launcher must not raise with wmctrl: the shipped session is Plasma on Wayland, where wmctrl only sees
#    X11 clients, so a WM_CLASS match can never fire (a booted Dec-7 ISO listed 0 module windows).
: > "$CALLS/firefox"; : > "$CALLS/wmctrl"
ln -sf "127.0.0.1:+$$" "$profile/lock"
run
grep -q -- "--profile $profile $url" "$CALLS/firefox" && ok "second launch hands the URL to the running instance" || bad "second launch did not hand off: $(cat "$CALLS/firefox")"
grep -q -- '--no-remote' "$CALLS/firefox" && bad "hand-off used --no-remote, which dies on the profile lock" || ok "hand-off does not use --no-remote"
[ -s "$CALLS/wmctrl" ] && bad "second launch still calls wmctrl: $(cat "$CALLS/wmctrl")" || ok "second launch does not call wmctrl"

# 4. a stale lock (owner gone) must not block a real launch
: > "$CALLS/firefox"; : > "$CALLS/wmctrl"
sh -c 'exit 0' &
dead=$!
wait "$dead"
ln -sf "127.0.0.1:+$dead" "$profile/lock"
run
grep -q -- '--no-remote' "$CALLS/firefox" && ok "stale lock does not block a launch" || bad "stale lock blocked the launch"

# 5. the same hand-off with a wmctrl that would refuse: the URL still goes to the running instance instead of
#    a second Firefox dying on the lock
: > "$CALLS/firefox"; : > "$CALLS/wmctrl"
ln -sf "127.0.0.1:+$$" "$profile/lock"
export WMCTRL_STATUS=1
run
unset WMCTRL_STATUS
if grep -q -- "--profile $profile $url" "$CALLS/firefox"; then
  ok "with no window to raise, the URL is handed to the running instance"
else
  bad "no fallback handoff: $(cat "$CALLS/firefox")"
fi

[ "$fail" = 0 ] && echo "all checks passed" || echo "some checks failed"
exit "$fail"
