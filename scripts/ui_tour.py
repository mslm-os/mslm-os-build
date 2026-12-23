#!/usr/bin/env python3
"""Boot an archiso ISO under QEMU/TCG, log in on a second serial port as root, and capture real screenshots of the
live session: bootloader menu, boot splash, desktop timeline, apps, login screen. Every frame is a QEMU screendump.
Nothing is mocked. Writes out/index.txt with one line per frame (name, brightness, what was done)."""
import base64, json, os, re, shutil, socket, subprocess, sys, threading, time, glob

iso, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)
S = f"{out}/serial.log"; SH = f"{out}/shell.log"; Q = "/tmp/qmp.sock"; SOCK = "/tmp/ttyS1.sock"
index = []
LOGIN_ONLY = os.environ.get("TOUR_ONLY") == "login"
CHAIN_ONLY = os.environ.get("TOUR_ONLY") == "chain"
V2_ONLY = os.environ.get("TOUR_ONLY") == "v2"
DIRECT = os.environ.get("TOUR_ONLY") in ("direct", "direct2")
D2 = os.environ.get("TOUR_ONLY") == "direct2"
SPROBE = os.environ.get("TOUR_ONLY") == "storeprobe"
SP2 = os.environ.get("TOUR_ONLY") == "storeprobe2"
LONG = os.environ.get("TOUR_ONLY") == "long"
AZ = os.environ.get("TOUR_ONLY") == "azure"
APPS = os.environ.get("TOUR_ONLY") == "apps"

def log(msg):
    print(msg, flush=True)

class Qemu:
    def __init__(self, args):
        self.p = subprocess.Popen(["qemu-system-x86_64", "-machine", "q35", "-accel", "tcg", "-cpu", "max", "-m", "3072",
                                   "-smp", "2", "-vga", "std", "-display", "none", "-qmp", f"unix:{Q},server,nowait"] + args)
        for _ in range(40):
            try:
                s = socket.socket(socket.AF_UNIX); s.connect(Q); self.f = s.makefile("rw"); self.f.readline()
                self.cmd({"execute": "qmp_capabilities"}); return
            except OSError:
                time.sleep(1)
        raise SystemExit("no QMP")
    def cmd(self, c):
        self.f.write(json.dumps(c) + "\n"); self.f.flush()
        while True:
            r = json.loads(self.f.readline())
            if "return" in r or "error" in r: return r
    def shot(self, name, note=""):
        path = os.path.abspath(f"{out}/{name}.png")
        self.cmd({"execute": "screendump", "arguments": {"filename": path, "format": "png"}})
        try:
            m = float(subprocess.run(["identify", "-format", "%[fx:mean]", path], capture_output=True, text=True).stdout or 0)
        except Exception:
            m = 0.0
        index.append(f"{name}.png mean={m:.3f} {'BLACK' if m <= 0.03 else 'visible'} {note}")
        log(index[-1]); return m
    def keys(self, *ks):
        self.cmd({"execute": "send-key", "arguments": {"keys": [{"type": "qcode", "data": k} for k in ks]}})
    def mouse(self, dx=12, dy=7):
        self.cmd({"execute": "input-send-event", "arguments": {"events": [
            {"type": "rel", "data": {"axis": "x", "value": dx}}, {"type": "rel", "data": {"axis": "y", "value": dy}}]}})
    def stop(self):
        if self.p.poll() is None: self.p.terminate(); time.sleep(2)

REPO = os.environ.get("GITHUB_REPOSITORY"); TOK = os.environ.get("GH_TOKEN"); RID = os.environ.get("GITHUB_RUN_ID", "x")
BR = f"ui-tour-{RID}"; _repo = "/tmp/tourrepo"
def publish(note):
    """Push every frame so far to an evidence branch, so early frames can be collected while the run continues."""
    if not (REPO and TOK): return
    try:
        write_index()
        if not os.path.exists(_repo):
            subprocess.run(["git", "clone", "-q", "--depth", "1", f"https://x-access-token:{TOK}@github.com/{REPO}", _repo], check=True)
            subprocess.run(["git", "-C", _repo, "checkout", "-q", "--orphan", BR], check=True)
            subprocess.run(["git", "-C", _repo, "rm", "-rfq", "."], check=False)
            subprocess.run(["git", "-C", _repo, "config", "user.email", "ci@example.com"]); subprocess.run(["git", "-C", _repo, "config", "user.name", "ci"])
        for f in glob.glob(f"{out}/*.png") + glob.glob(f"{out}/*.txt") + glob.glob(f"{out}/*.log"):
            shutil.copy(f, _repo)
        subprocess.run(["git", "-C", _repo, "add", "-A"], check=True)
        subprocess.run(["git", "-C", _repo, "commit", "-qm", note], check=False)
        subprocess.run(["git", "-C", _repo, "push", "-q", "-f", "origin", BR], check=True)
        log(f"published: {note}")
    except Exception as e:
        log(f"publish failed: {e}")

def write_index():
    open(f"{out}/index.txt", "w").write("\n".join(index) + "\n")

# ---------- 1. bootloader menu (BIOS boot of the ISO as shipped, no direct kernel) ----------
q = Qemu(["-cdrom", iso, "-boot", "d"])
time.sleep(25); q.shot("01-boot-menu", "syslinux/BIOS menu 25 s after power on")
time.sleep(10); q.shot("01b-boot-menu", "35 s")
q.stop(); write_index()

# ---------- 2. direct-kernel boot with splash + second serial login ----------
subprocess.run(["xorriso", "-osirrox", "on", "-indev", iso, "-extract", "/arch/boot/x86_64", "/tmp/boot"],
               check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
kernel = glob.glob("/tmp/boot/vmlinuz-*")[0]; initrd = sorted(glob.glob("/tmp/boot/initramfs-*.img"))[0]
cmd = ("archisobasedir=arch archisodevice=/dev/sr0 console=tty0 console=ttyS0,115200 splash "
       "systemd.show_status=1 systemd.journald.forward_to_console=1 loglevel=6 systemd.wants=serial-getty@ttyS1.service")
if AZ: cmd += " plymouth.ignore-serial-consoles"
if os.path.exists(SOCK): os.remove(SOCK)
q = Qemu(["-cdrom", iso, "-kernel", kernel, "-initrd", initrd, "-append", cmd, "-no-reboot",
          "-serial", f"file:{S}", "-serial", f"unix:{SOCK},server,nowait"])
PASS = re.compile(r"Started .*Simple Desktop Display Manager|Reached target .*Graphical Interface")
FAIL = re.compile(r"Kernel panic|emergency mode|Cannot open root device|unable to find a medium")
rd = lambda: open(S, errors="replace").read() if os.path.exists(S) else ""

t0 = time.time(); n = 0; marker = None
while time.time() - t0 < 3600:
    time.sleep(8 if (AZ or APPS) else 20)
    if AZ or APPS:
        q.shot(f"02-boot-{n:03d}", f"boot, t+{int(time.time()-t0)}s")
        if n % 8 == 7: publish("azure boot frames")
    elif n % 3 == 0: q.shot(f"02-boot-{n//3:02d}", f"boot, t+{int(time.time()-t0)}s")
    n += 1
    m = PASS.search(rd())
    if m: marker = m.group(0); break
    if FAIL.search(rd()) or q.p.poll() is not None:
        q.shot("02-boot-fail", "boot failed"); write_index(); log("BOOT FAILED"); sys.exit(1)
if not marker:
    q.shot("02-boot-timeout"); write_index(); sys.exit(1)
log(f"marker: {marker} at t+{int(time.time()-t0)}s")

# serial shell (second port)
buf = []
def reader():
    while True:
        try: d = sh.recv(4096)
        except Exception: return
        if not d: return
        buf.append(d.decode("utf8", "replace")); open(SH, "a").write(buf[-1])
sh = socket.socket(socket.AF_UNIX)
for _ in range(30):
    try: sh.connect(SOCK); break
    except OSError: time.sleep(2)
threading.Thread(target=reader, daemon=True).start()
text = lambda: "".join(buf)
def send(s): sh.sendall((s + "\n").encode())
def waitfor(pat, sec):
    e = time.time() + sec
    while time.time() < e:
        if re.search(pat, text()): return True
        time.sleep(1)
    return False

# desktop timeline while the session paints
shell_ok = False
send("")
for i in range(6):
    q.mouse(15 if i % 2 else -15, 9); time.sleep(60)
    _m = q.shot(f"03-desktop-t{i+1:02d}", f"{(i+1)} min after marker")
    if not shell_ok and (waitfor(r"login:", 1) or re.search(r"# $", text())):
        send("root"); time.sleep(3); send(""); time.sleep(3)
        send("echo SHELL_$((20+22))_OK")
        shell_ok = waitfor(r"SHELL_42_OK\r?\n", 20)
        log(f"shell login ok={shell_ok}")
    if _m > 0.03:
        log("desktop visible; stopping the timeline early so the calamares watch covers more of the boot")
        break
if not shell_ok:
    send("root"); time.sleep(3); send(""); time.sleep(3); send("echo SHELL_$((20+22))_OK")
    shell_ok = waitfor(r"SHELL_42_OK\r?\n", 30)
index.append(f"# serial shell on ttyS1 ok={shell_ok}")
q.shot("03-desktop-final", "desktop before launching apps")
write_index()

def run(c, wait=3):
    send(c); time.sleep(wait)

def await_marker(start, marker, limit=210):
    """Serial output on a TCG guest can land a minute or more after run() returns, so wait for the marker
    itself instead of trusting the sleep. The console echoes the command first, so the marker shows up once
    in the echo and once as real output: wait for the second one. Returns the console text since `start`."""
    end = time.time() + limit
    while time.time() < end:
        t = text()[start:]
        if t.count(marker) >= 2: return t
        time.sleep(3)
    return text()[start:]

def HTTP(path):
    # python3 is in the image (mslm-app and mslm-store are python), curl is not guaranteed: use it for the check
    return ("python3 -c 'import urllib.request as u;print(\"HTTP=%d\"%u.urlopen(\"http://127.0.0.1:17878" + path + "\",timeout=10).status)' 2>&1 | tail -1")

if shell_ok:
    send("export TERM=dumb")
    send("setopt nocorrect nomatch 2>/dev/null || true")
    # Calamares stage: the watch starts only now that the desktop is actually up, and covers 12 minutes
    cal_up = False
    run("echo CAL_WATCH_FIRST; date +%H:%M:%S; echo CAL_WATCH_FIRST_END", 4)
    _wm = len(text()); _wc = time.time()
    for _i in range(26):
        run("pgrep -x calamares >/dev/null 2>&1 && echo CALUP_$((40+2)) || echo CALDOWN_$((40+2))", 4)
        if re.search(r"CALUP_42", text()[_wm:]):
            cal_up = True
            break
        if time.time() - _wc > 700:
            break
        time.sleep(28)
    run("echo CAL_WATCH_LAST; date +%H:%M:%S; pgrep -a calamares | cut -c1-140; echo CAL_WATCH_LAST_END", 6)
    if cal_up:
        run("echo CAL_HIT; pgrep -a calamares | cut -c1-160; ls -l /tmp/cal.err 2>&1; head -20 /tmp/cal.err 2>&1; journalctl -b --no-pager 2>&1 | grep -i calamares | tail -15; echo CAL_HIT_END", 12)
        time.sleep(15); q.mouse(); q.shot("13-calamares-stage-00", "calamares process seen, +15s")
        run("echo CAL_AR; localectl status 2>&1 | head -8; cat /etc/locale.conf 2>&1; echo '--cmdline--'; cat /proc/cmdline; pgrep -a calamares | cut -c1-120; echo CAL_AR_END", 10)
        time.sleep(45); q.mouse(); q.shot("13-calamares-stage-01", "calamares +60s")
        time.sleep(45); q.mouse(); q.shot("13-calamares-stage-02", "calamares +105s")
        publish("calamares stage")
    else:
        index.append("# calamares never appeared inside the 12 min watch window that started when the desktop came up")
        write_index()
    U = ("runuser -u muslim -- env XDG_RUNTIME_DIR=/run/user/1000 DISPLAY=:0 "
         "WAYLAND_DISPLAY=$(basename $(ls /run/user/1000/wayland-? 2>/dev/null | head -1)) "
         "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus QT_QPA_PLATFORM=wayland ")
    run("echo INV1; ls /run/user/1000/ | tr '\\n' ' '; echo; ls /usr/share/applications | grep -iE 'mslm|muslim|awwab|calamares|discover|settings|store|dolphin|konsole|firefox' | tr '\\n' ' '; echo; ls /home/muslim/Desktop | tr '\\n' ' '; echo; ls /usr/share/muslim /usr/share/mslm 2>&1 | tr '\\n' ' '; echo INV2", 6)
    run("for f in /home/muslim/Desktop/*.desktop; do echo \"== $f\"; grep -E '^(Name|Exec|Icon)' $f; done; echo DESK_DONE", 6)
    run("echo DESKSTAT; stat -c '%U:%G %a %n' /home/muslim/Desktop/*.desktop 2>&1; echo DESKSTAT_END", 6)
    q.mouse(); q.shot("04-desktop-icons", "desktop with its launchers")

    if AZ:
        # branding pack check: Calamares window as it comes up, then a clean desktop. Read-only probes, no apps started.
        publish("azure: boot + desktop timeline")
        run("echo AZ1; cat /etc/plymouth/plymouthd.conf; ls /usr/share/plymouth/themes | tr '\\n' ' '; echo; grep -iE 'PRETTY_NAME|^NAME' /etc/os-release; echo AZ1_END", 8)
        run("echo AZ2; ls /usr/share/calamares/branding/default | tr '\\n' ' '; echo; grep -E 'productName|logo|icon|welcome|sidebar|windowIcon' /usr/share/calamares/branding/default/branding.desc | head -14; echo AZ2_END", 10)
        run("echo AZ4; grep -E 'Theme' /home/muslim/.config/kdeglobals | head -5; ls /usr/share/icons/MSLM | head -12 | tr '\\n' ' '; echo; cat /usr/share/icons/default/index.theme 2>/dev/null | head -4; echo AZ4_END", 10)
        run("echo AZ3; ls /usr/share/icons | tr '\\n' ' '; echo; pgrep -a calamares | cut -c1-140; echo AZ3_END", 8)
        run("echo AZ5; echo '--plymouth-start--'; journalctl -b -u plymouth-start --no-pager -o cat 2>&1 | tail -20; echo '--plymouth-quit--'; journalctl -b -u plymouth-quit --no-pager -o cat 2>&1 | tail -20; echo '--plymouth-errors--'; journalctl -b --no-pager 2>&1 | grep -iE 'plymouth' | grep -iE 'error|fail|cannot|unable|not found|invalid|theme|no such' | tail -25; echo AZ5_END", 20)
        run("echo AZ6; echo '--set-default-theme-l--'; plymouth-set-default-theme -l 2>&1; echo '--plymouthd.conf--'; cat /etc/plymouth/plymouthd.conf 2>&1; echo '--theme-file--'; cat /usr/share/plymouth/themes/mslm-black/*.plymouth 2>&1 | head -25; echo '--theme-dir--'; ls -la /usr/share/plymouth/themes/mslm-black 2>&1; echo '--themes-dir--'; ls -la /usr/share/plymouth/themes 2>&1 | head -30; echo AZ6_END", 25)
        run("echo AZ7; for i in $(find /boot /run/archiso/bootmnt/arch/boot/x86_64 -maxdepth 1 -name 'initramfs*.img' 2>/dev/null); do echo \"FILE $i\"; ls -l \"$i\"; command -v lsinitcpio >/dev/null && lsinitcpio -l \"$i\" 2>&1 | grep -iE 'plymouth|mslm' | head -30 || echo NO_LSINITCPIO; done; echo AZ7_END", 45)
        run("echo AZ8; echo '--user-theme--'; (runuser -u muslim -- env HOME=/home/muslim kreadconfig6 --file kdeglobals --group Icons --key Theme 2>/dev/null); echo '--system-theme--'; (kreadconfig6 --file /etc/xdg/kdeglobals --group Icons --key Theme 2>/dev/null); echo '--etc-xdg-kdeglobals--'; cat /etc/xdg/kdeglobals 2>&1; echo '--mslm-index--'; grep -E 'Inherits|Name=|Directories' /usr/share/icons/MSLM/index.theme 2>&1 | head -6; echo '--mslm-files--'; find /usr/share/icons/MSLM -type f | wc -l; echo AZ8_END", 20)
        run("echo AZ9; echo '--icon-lookup-failures--'; journalctl -b --no-pager 2>&1 | grep -iE 'icon' | grep -iE 'not found|missing|no such|fallback|failed|cannot' | tail -25; echo '--tray-plugins--'; grep -nE 'plugin=|^\\[Applets\\]\\[' /home/muslim/.config/plasma-org.kde.plasma.desktop-appletsrc 2>&1 | head -40; echo AZ9_END", 20)
        run("echo AZ10; echo '--appletsrc-size--'; wc -l /home/muslim/.config/plasma-org.kde.plasma.desktop-appletsrc 2>&1; echo '--appletsrc-head--'; sed -n '1,110p' /home/muslim/.config/plasma-org.kde.plasma.desktop-appletsrc 2>&1; echo AZ10_END", 25)
        run("echo AZ11; echo '--containments-geometry--'; grep -nE '^\\[Containments\\]|plugin=|geometry=|ItemGeometries|location=|formfactor=|activityId=' /home/muslim/.config/plasma-org.kde.plasma.desktop-appletsrc 2>&1 | head -70; echo AZ11_END", 20)
        run("echo AZ12; echo '--desktop-icon-files--'; ls -la /home/muslim/Desktop 2>&1; echo '--icon-files-awwab--'; find /usr/share/icons/MSLM -name 'awwab*' 2>&1 | head -5; find /usr/share/icons -maxdepth 3 -name 'awwab*' 2>&1 | head -5; echo '--mslm-install-icon--'; find /usr/share/icons/MSLM -name '*software*' 2>&1 | head -5; echo AZ12_END", 20)
        q.mouse(); time.sleep(5); q.shot("12-calamares", "desktop as it stands, Calamares window if it is up")
        run("echo CAL_UP; pgrep -a calamares | cut -c1-100; echo CAL_UP_END", 6)
        time.sleep(20); q.shot("12-calamares-2", "20s later, before killing Calamares")
        publish("azure calamares")
        # Calamares autostarts from muslim-first-run (sudo -E calamares after plasmashell + 25s); under TCG it can take ~6-12 min.
        seen = False
        for k in range(36):
            send("pgrep -f '[c]alamares' > /dev/null && echo CAL_Y_$((6*7)) || echo CAL_N_$((6*7))")
            time.sleep(3)
            q.mouse(); q.shot(f"12-poll-{k:02d}", "polling for Calamares, +%ds" % (k * 20))
            if re.search(r"CAL_Y_42", text()):
                seen = True; log("calamares process seen at poll %d" % k); break
            time.sleep(17)
            if k % 5 == 4: publish("azure polling")
        if seen:
            time.sleep(90); q.mouse(); q.shot("12-calamares-launched", "Calamares process up +90s")
            time.sleep(40); q.shot("12-calamares-launched-2", "+40s")
            time.sleep(40); q.shot("12-calamares-launched-3", "+40s more")
            publish("azure calamares window")
        run("echo CAL_RUN; pgrep -a calamares | cut -c1-120; head -5 /tmp/cal.err | cut -c1-200; echo CAL_RUN_END", 8)
        time.sleep(40); q.shot("12-calamares-launched-2", "40s later"); publish("azure calamares launched")
        run("pkill -f calamares; sleep 5; pkill -f calamares; sleep 3; echo CAL_KILLED; pgrep -a calamares | cut -c1-100; echo CAL_KILLED_END", 12)
        time.sleep(15); q.mouse(); q.shot("12-desktop-clean", "desktop after Calamares closed")
        time.sleep(25); q.shot("12-desktop-clean-2", "25s later")
        q.stop(); publish("azure final"); log("done (azure)"); sys.exit(0)
    if APPS:
        # app-mode frames: awwab and the store launched exactly as their .desktop files launch them, nothing mocked
        W = "WAYLAND_DISPLAY=$(basename $(ls /run/user/1000/wayland-? 2>/dev/null | head -1))"
        E = ("runuser -u muslim -- env XDG_RUNTIME_DIR=/run/user/1000 DISPLAY=:0 " + W +
             " DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus MOZ_ENABLE_WAYLAND=1")
        # what firefox the image actually ships
        run("echo FFVER; command -v firefox; firefox --version 2>&1 | head -3; pacman -Q firefox 2>&1; grep -m1 -E '^Version' /usr/lib/firefox/application.ini 2>&1; grep -m1 -E '^Version' /usr/lib/firefox/platform.ini 2>&1; echo FFVER_END", 20)
        # app stage, first and before any probe: awwab the way the desktop opens it, then one store module
        run("rm -f /tmp/winprobe.log; echo IyEvYmluL3NoClRBRz0iJDEiOyBUPSIkMiIKewplY2hvICI9PSAkVEFHIHQrJFQiCmVjaG8gIi0tcGdyZXAtZmlyZWZveC0tIgpwZ3JlcCAtYWYgZmlyZWZveCB8IGN1dCAtYzEtMTQwCmVjaG8gIi0ta3dpbi0tIgppZiBjb21tYW5kIC12IHFkYnVzID4vZGV2L251bGwgMj4mMTsgdGhlbiBxZGJ1cyBvcmcua2RlLktXaW4gL0tXaW4gcXVlcnlXaW5kb3dJbmZvIDI+JjEgfCBoZWFkIC0yMAplbGlmIGNvbW1hbmQgLXYgcWRidXM2ID4vZGV2L251bGwgMj4mMTsgdGhlbiBxZGJ1czYgb3JnLmtkZS5LV2luIC9LV2luIHF1ZXJ5V2luZG93SW5mbyAyPiYxIHwgaGVhZCAtMjAKZWxzZSBlY2hvIE5PUURCVVM7IGZpCmVjaG8gIi0td21jdHJsLS0iCmlmIGNvbW1hbmQgLXYgd21jdHJsID4vZGV2L251bGwgMj4mMTsgdGhlbiB3bWN0cmwgLWwgMj4mMSB8IGhlYWQgLTIwOyBlbHNlIGVjaG8gTk9XTUNUUkw7IGZpCmVjaG8gIi0teGRvdG9vbC0tIgppZiBjb21tYW5kIC12IHhkb3Rvb2wgPi9kZXYvbnVsbCAyPiYxOyB0aGVuIGZvciB3IGluICQoeGRvdG9vbCBzZWFyY2ggLS1uYW1lIC4gMj4vZGV2L251bGwgfCBoZWFkIC0yMCk7IGRvIGVjaG8gIiR3ICQoeGRvdG9vbCBnZXR3aW5kb3duYW1lICR3IDI+L2Rldi9udWxsKSI7IGRvbmU7IGVsc2UgZWNobyBOT1hET1RPT0w7IGZpCn0gPj4gL3RtcC93aW5wcm9iZS5sb2cgMj4mMQpmZj0kKHBzIC1lIC1vIGNvbW09IHwgZ3JlcCAtYyBmaXJlZm94KQp3bT0tMTsgY29tbWFuZCAtdiB3bWN0cmwgPi9kZXYvbnVsbCAyPiYxICYmIHdtPSQod21jdHJsIC1sIDI+L2Rldi9udWxsIHwgd2MgLWwpCnhkPS0xOyBjb21tYW5kIC12IHhkb3Rvb2wgPi9kZXYvbnVsbCAyPiYxICYmIHhkPSQoeGRvdG9vbCBzZWFyY2ggLS1uYW1lIC4gMj4vZGV2L251bGwgfCB3YyAtbCkKZWNobyAiV1AgJFRBRyBmZj0kZmYgd209JHdtIHhkPSR4ZCIK | base64 -d > /tmp/wp.sh; chmod +x /tmp/wp.sh; echo WP_READY", 6)
        run("pkill -u muslim firefox; sleep 4; echo APP_CLEAR; pgrep -a firefox | cut -c1-100; echo APP_CLEAR_END", 8)
        # Mohammed's app-window approach, installed into the live session so it can be tested on this image
        run('echo WEBAPP_INSTALL; mkdir -p /usr/share/mslm/firefox-profile/chrome; echo Ly8gTVNMTSBPUyBhcHAtd2luZG93IHByb2ZpbGUgKHRlbXBsYXRlKS4gVU5URVNURUQgb24gRmlyZWZveCAxNDAgRVNSLgp1c2VyX3ByZWYoInRvb2xraXQubGVnYWN5VXNlclByb2ZpbGVDdXN0b21pemF0aW9ucy5zdHlsZXNoZWV0cyIsIHRydWUpOwp1c2VyX3ByZWYoImJyb3dzZXIudG9vbGJhcnMuYm9va21hcmtzLnZpc2liaWxpdHkiLCAibmV2ZXIiKTsKdXNlcl9wcmVmKCJicm93c2VyLnNoZWxsLmNoZWNrRGVmYXVsdEJyb3dzZXIiLCBmYWxzZSk7CnVzZXJfcHJlZigiYnJvd3Nlci5zdGFydHVwLmhvbWVwYWdlX292ZXJyaWRlLm1zdG9uZSIsICJpZ25vcmUiKTsKdXNlcl9wcmVmKCJicm93c2VyLnN0YXJ0dXAucGFnZSIsIDApOwp1c2VyX3ByZWYoImJyb3dzZXIuYWJvdXR3ZWxjb21lLmVuYWJsZWQiLCBmYWxzZSk7CnVzZXJfcHJlZigiYnJvd3Nlci50YWJzLndhcm5PbkNsb3NlIiwgZmFsc2UpOwp1c2VyX3ByZWYoImJyb3dzZXIuc2Vzc2lvbnN0b3JlLnJlc3VtZV9mcm9tX2NyYXNoIiwgZmFsc2UpOwp1c2VyX3By | base64 -d > /usr/share/mslm/firefox-profile/user.js', 20)
        run('echo ZWYoImJyb3dzZXIuc2Vzc2lvbnN0b3JlLm1heF9yZXN1bWVkX2NyYXNoZXMiLCAwKTsKdXNlcl9wcmVmKCJicm93c2VyLnNpZGViYXIucmV2YW1wIiwgZmFsc2UpOwp1c2VyX3ByZWYoInNpZGViYXIucmV2YW1wIiwgZmFsc2UpOwp1c2VyX3ByZWYoImJyb3dzZXIudmVydGljYWwtdGFicy5lbmFibGVkIiwgZmFsc2UpOwp1c2VyX3ByZWYoImJyb3dzZXIudGFicy5pblRpdGxlYmFyIiwgMCk7CnVzZXJfcHJlZigiZGF0YXJlcG9ydGluZy5wb2xpY3kuZGF0YVN1Ym1pc3Npb25FbmFibGVkIiwgZmFsc2UpOwp1c2VyX3ByZWYoImRhdGFyZXBvcnRpbmcuaGVhbHRocmVwb3J0LnVwbG9hZEVuYWJsZWQiLCBmYWxzZSk7CnVzZXJfcHJlZigidG9vbGtpdC50ZWxlbWV0cnkuZW5hYmxlZCIsIGZhbHNlKTsKdXNlcl9wcmVmKCJicm93c2VyLm5ld3RhYnBhZ2UuZW5hYmxlZCIsIGZhbHNlKTsKdXNlcl9wcmVmKCJleHRlbnNpb25zLnBvY2tldC5lbmFibGVkIiwgZmFsc2UpOwp1c2VyX3ByZWYoImJyb3dzZXIudXJsYmFyLnN1Z2dlc3Qu | base64 -d >> /usr/share/mslm/firefox-profile/user.js', 20)
        run('echo c2VhcmNoZXMiLCBmYWxzZSk7Ci8vIGtlZXAgbGlua3MgdGhhdCBvcGVuIGEgbmV3IHdpbmRvdy90YWIgaW5zaWRlIGEgd2luZG93IHdpdGggdGhlIHNhbWUgY2hyb21lCnVzZXJfcHJlZigiYnJvd3Nlci5saW5rLm9wZW5fbmV3d2luZG93IiwgMyk7CnVzZXJfcHJlZigiYnJvd3Nlci5saW5rLm9wZW5fbmV3d2luZG93LnJlc3RyaWN0aW9uIiwgMCk7Cg== | base64 -d >> /usr/share/mslm/firefox-profile/user.js; ls -l /usr/share/mslm/firefox-profile/user.js; wc -c /usr/share/mslm/firefox-profile/user.js', 20)
        run('echo LyogTVNMTSBPUyBhcHAtd2luZG93IGxvb2suIFVOVEVTVEVEIG9uIEZpcmVmb3ggMTQwIEVTUi4gKi8KI1RhYnNUb29sYmFyLCAjbmF2LWJhciwgI1BlcnNvbmFsVG9vbGJhciwgI3Rvb2xiYXItbWVudWJhciwKI3NpZGViYXItbWFpbiwgI3NpZGViYXItYm94LCAjc2lkZWJhci1zcGxpdHRlciB7CiAgdmlzaWJpbGl0eTogY29sbGFwc2UgIWltcG9ydGFudDsKfQojVGFic1Rvb2xiYXIgeyBoZWlnaHQ6IDAgIWltcG9ydGFudDsgbWluLWhlaWdodDogMCAhaW1wb3J0YW50OyB9Ci8qIHdpdGggdGFicyBoaWRkZW4sIEtERSB0aXRsZSBiYXIgKHNlcnZlci1zaWRlIGRlY29yYXRpb24pIHN0YXlzIGFzIHRoZSB3aW5kb3cgZnJhbWUgKi8KI3RpdGxlYmFyIHsgYXBwZWFyYW5jZTogbm9uZSAhaW1wb3J0YW50OyB9Cg== | base64 -d > /usr/share/mslm/firefox-profile/chrome/userChrome.css; ls -l /usr/share/mslm/firefox-profile/chrome/userChrome.css; wc -c /usr/share/mslm/firefox-profile/chrome/userChrome.css', 20)
        run('echo IyEvYmluL3NoCiMgVXNhZ2U6IG1zbG0td2ViYXBwIE1PRFVMRSBVUkwgICAgIGUuZy4gbXNsbS13ZWJhcHAgYWRoa2FyIGZpbGU6Ly8vdXNyL3NoYXJlL21zbG0vYWRoa2FyL2luZGV4Lmh0bWwKIyBQZXItbW9kdWxlIHByb2ZpbGUsIHJlZnJlc2hlZCBmcm9tIHRoZSByZWFkLW9ubHkgdGVtcGxhdGUgd2hlbmV2ZXIgdGhlIHRlbXBsYXRlJ3MgVkVSU0lPTiBjaGFuZ2VzLgpNT0RVTEU9IiQxIjsgVVJMPSIkMiIKWyAtbiAiJE1PRFVMRSIgXSAmJiBbIC1uICIkVVJMIiBdIHx8IHsgZWNobyAidXNhZ2U6ICQwIE1PRFVMRSBVUkwiID4mMjsgZXhpdCAyOyB9ClRFTVBMQVRFPS91c3Ivc2hhcmUvbXNsbS9maXJlZm94LXByb2ZpbGUKUFJPRklMRT0iJHtYREdfREFUQV9IT01FOi0kSE9NRS8ubG9jYWwvc2hhcmV9L21zbG0vcHJvZmlsZXMvJE1PRFVMRSIKbWtkaXIgLXAgIiRQUk9GSUxFL2Nocm9tZSIKIyBWRVJTSU9OIGlzIGEgaGFzaCBvZiB1c2VyLmpzICsgdXNlckNocm9tZS5jc3MsIHN0YW1wZWQgYXQgYnVpbGQgdGltZSwg | base64 -d > /usr/local/bin/mslm-webapp', 20)
        run('echo c28gYW55IGNoYW5nZSB0byBlaXRoZXIgcmVhY2hlcwojIHByb2ZpbGVzIHRoYXQgYWxyZWFkeSBleGlzdCBpbnN0ZWFkIG9mIG9ubHkgZnJlc2ggaW5zdGFsbHMuCldBTlQ9JChjYXQgIiRURU1QTEFURS9WRVJTSU9OIiAyPi9kZXYvbnVsbCB8fCBlY2hvIG5vbmUpCkhBVkU9JChjYXQgIiRQUk9GSUxFLy5tc2xtLXRlbXBsYXRlLXZlcnNpb24iIDI+L2Rldi9udWxsIHx8IGVjaG8gbm9uZSkKaWYgWyAiJFdBTlQiICE9ICIkSEFWRSIgXTsgdGhlbgogIGNwIC1mICIkVEVNUExBVEUvdXNlci5qcyIgIiRQUk9GSUxFL3VzZXIuanMiIDI+L2Rldi9udWxsIHx8IHRydWUKICBjcCAtZiAiJFRFTVBMQVRFL2Nocm9tZS91c2VyQ2hyb21lLmNzcyIgIiRQUk9GSUxFL2Nocm9tZS91c2VyQ2hyb21lLmNzcyIgMj4vZGV2L251bGwgfHwgdHJ1ZQogIHByaW50ZiAnJXNcbicgIiRXQU5UIiA+ICIkUFJPRklMRS8ubXNsbS10ZW1wbGF0ZS12ZXJzaW9uIgpmaQpleGVjIGZpcmVmb3ggLS1wcm9maWxlICIkUFJPRklMRSIgLS1uby1yZW1vdGUg | base64 -d >> /usr/local/bin/mslm-webapp', 20)
        run('echo LS1uZXctd2luZG93IC0tbmFtZSAibXNsbS0kTU9EVUxFIiAtLWNsYXNzICJtc2xtLSRNT0RVTEUiICIkVVJMIgo= | base64 -d >> /usr/local/bin/mslm-webapp; chmod 755 /usr/local/bin/mslm-webapp; ls -l /usr/local/bin/mslm-webapp; wc -c /usr/local/bin/mslm-webapp', 20)
        run("cd /usr/share/mslm/firefox-profile && cat user.js chrome/userChrome.css | sha256sum | cut -c1-12 > VERSION; echo -n VERSION=; cat VERSION; chmod -R a+rX /usr/share/mslm/firefox-profile; ls -l /usr/share/mslm/firefox-profile /usr/share/mslm/firefox-profile/chrome /usr/local/bin/mslm-webapp; echo WEBAPP_INSTALL_END", 25)
        run("echo CAL_RECHECK; pkill -f calamares; sleep 3; pgrep -a calamares | cut -c1-80; echo CAL_RECHECK_END", 15)
        # the first-run autostart is what starts the module server the survey hands over to: check it before
        # anything is launched by hand, so a dead first-run path cannot hide behind a working desktop icon
        run("echo FIRST_RUN; ls -l /home/muslim/.muslim-done 2>&1; pgrep -af 'muslim-first-run|mslm-app' | cut -c1-200; ss -ltn | grep 17878 || echo NO_SERVER_AFTER_LOGIN; tail -5 /tmp/mslm-app.log 2>&1; echo FIRST_RUN_END", 15)
        # awwab, exactly as its desktop entry opens it: mslm-app starts the module server on 17878 and opens the page.
        # The stage used to open file:///usr/share/muslim/rafiq.html, a file the build stopped writing when that page
        # moved to modules/rafiq, so it could only ever show a Firefox error page and the run still passed.
        run("echo AWWAB_DESKTOP; grep -hE '^(Name|Exec|Icon|StartupWMClass)=' /usr/share/applications/mslm-awwab.desktop /home/muslim/Desktop/awwab.desktop 2>&1; echo AWWAB_DESKTOP_END", 10)
        # where the Awwab mark actually landed: the desktop entry asks for Icon=mslm-awwab, so the theme has to find it
        _r_ic = text()
        run("echo AWWAB_ICON; find /usr/share/icons -name 'mslm-awwab*' 2>/dev/null | head -10; echo '--theme--'; (kreadconfig6 --file kdeglobals --group Icons --key Theme 2>/dev/null); grep -m1 '^Inherits=' /usr/share/icons/MSLM/index.theme 2>&1; echo AWWAB_ICON_END", 12)
        # print it in the job log too: on a green run the console is not echoed anywhere else
        log("AWWAB ICON: " + await_marker(len(_r_ic), "AWWAB_ICON_END", 90).replace("\n", " | ")[-900:])
        run("echo AWWAB_CLEAN; pkill -u muslim -f mslm-app; pkill -u muslim firefox; sleep 4; ss -ltn | grep 17878 || echo PORT_FREE; echo AWWAB_CLEAN_END", 12)
        _r0 = text()
        run("echo AWWAB_LAUNCH; R=$(grep -m1 '^Exec=' /usr/share/applications/mslm-awwab.desktop | cut -d= -f2- | sed 's/ *%[a-zA-Z]//g'); echo AWWAB_EXEC=$R; " + E + " sh -c \"$R\" >/tmp/awwab.out 2>&1 & echo AWWAB_LAUNCHED", 10)
        run("echo AWWAB_SRV; for i in $(seq 1 25); do ss -ltn | grep -q 17878 && break; sleep 2; done; ss -ltn | grep 17878 || echo AWWAB_NO_SERVER; pgrep -af mslm-app | cut -c1-160; " + HTTP("/awwab/index.html") + "; echo '--log--'; tail -5 /tmp/mslm-app.log 2>&1; echo '--out--'; head -8 /tmp/awwab.out 2>&1; echo AWWAB_SRV_END", 20)
        _rout = await_marker(len(_r0), "AWWAB_SRV_END")
        # the console echoes the whole command, so the words AWWAB_NO_SERVER and HTTP=200 both appear in the
        # echo; only a bare HTTP=200 line is the probe's own answer
        if not re.search(r"^HTTP=200\s*$", _rout, re.M):
            q.mouse(); q.shot("30-awwab-FAILED", "awwab did not serve on 17878")
            publish("awwab failed")
            log("AWWAB FAILED: awwab/index.html did not answer 200 on 127.0.0.1:17878. " + _rout[-1200:])
            q.stop(); write_index(); sys.exit(1)
        for k in range(12):
            time.sleep(20); q.mouse(); q.shot(f"30-awwab-{k:02d}", f"awwab from its desktop entry +{(k+1)*20}s")
            run(f"/tmp/wp.sh awwab {(k+1)*20}", 6)
        run("echo AWWAB_OUT; pgrep -af 'mslm-app|awwab' | cut -c1-200; ss -ltn | grep 17878 || echo AWWAB_NO_SERVER; " + HTTP("/awwab/index.html") + "; head -8 /tmp/awwab.out 2>&1; echo AWWAB_OUT_END", 15)
        # second launch of the same module through the same entry: the double-click case main asked to prove
        run("echo AWWAB_2ND; R=$(grep -m1 '^Exec=' /usr/share/applications/mslm-awwab.desktop | cut -d= -f2- | sed 's/ *%[a-zA-Z]//g'); (" + E + " sh -c \"$R\" >/tmp/awwab2.out 2>&1; echo RC=$? >/tmp/awwab2.rc) & sleep 18; echo '--rc--'; cat /tmp/awwab2.rc 2>&1; echo '--procs--'; pgrep -af 'mslm-app|awwab' | cut -c1-200; echo '--out--'; head -14 /tmp/awwab2.out 2>&1; echo AWWAB_2ND_END", 30)
        q.mouse(); q.shot("32-awwab-second-launch", "second awwab launch while the first is still open")
        publish("awwab second launch")
        # what the compositor calls these windows: on Wayland the app id is what groups them
        run("echo APPID; for c in 'qdbus6 org.kde.KWin /KWin org.kde.KWin.getWindowInfo' 'qdbus6 org.kde.KWin /KWin supportInformation' 'busctl --user call org.kde.KWin /KWin org.kde.KWin getWindowInfo'; do echo \"== $c\"; eval $c 2>&1 | head -30; done; echo '--cmdlines--'; for p in $(pgrep -f 'mslm-app|awwab'); do tr '\\0' ' ' < /proc/$p/cmdline; echo; done; echo APPID_END", 40)
        publish("awwab second launch and app id")
        publish("awwab from the desktop entry")
        run("pkill -u muslim firefox; sleep 5; echo AWWAB_KILLED; pgrep -a firefox | cut -c1-80; echo AWWAB_KILLED_END", 8)
        run("X=$(grep -m1 '^Exec=' /usr/share/applications/mslm-store.desktop | cut -d= -f2- | sed 's/ *%[a-zA-Z]//g'); echo STORE_EXEC=$X; " + E + " sh -c \"$X\" >/tmp/store.log 2>&1 & echo STORE_LAUNCHED", 8)
        _s0 = text()
        run("for i in $(seq 1 25); do ss -ltn | grep -q 17878 && break; sleep 2; done; echo STORE_SRV; ss -ltn | grep 17878 || echo STORE_NO_SERVER; pgrep -af mslm-app | cut -c1-160; " + HTTP("/store/index.html") + "; pkill -u muslim firefox; sleep 3; echo STORE_FF_CLEARED; pgrep -a firefox | cut -c1-80; echo STORE_SRV_END", 20)
        _sout = await_marker(len(_s0), "STORE_SRV_END")
        if not re.search(r"^HTTP=200\s*$", _sout, re.M):
            q.mouse(); q.shot("31-store-FAILED", "the store module did not serve on 17878")
            publish("store failed")
            log("STORE FAILED: store/index.html did not answer 200 on 127.0.0.1:17878. " + _sout[-1200:])
            q.stop(); write_index(); sys.exit(1)
        run("echo STORE_LAUNCH; " + E + " /usr/local/bin/mslm-webapp store http://127.0.0.1:17878/store/index.html >/tmp/store2.log 2>&1 & echo STORE_LAUNCHED2", 10)
        for k in range(9):
            time.sleep(20); q.mouse(); q.shot(f"31-store-{k:02d}", f"store module +{(k+1)*20}s")
            run(f"/tmp/wp.sh store {(k+1)*20}", 6)
        run("echo STORE_OUT; pgrep -af 'mslm-app' | cut -c1-200; pgrep -af 'store/index.html' | cut -c1-220; ss -ltn | grep 17878; head -8 /tmp/store2.log 2>&1; ls -l /home/muslim/.local/share/mslm/profiles/store/user.js 2>&1; echo STORE_OUT_END", 12)
        publish("store module")
        run("pkill -u muslim firefox; pkill -u muslim -f mslm-app; sleep 4; echo STORE_KILLED; pgrep -a firefox | cut -c1-80; echo STORE_KILLED_END", 8)
        run("echo WINPROBE_LOG; cat /tmp/winprobe.log 2>&1 | cut -c1-200; echo WINPROBE_LOG_END", 15)
        run("echo APP1; grep -hE '^(Name|Exec|Icon)=' /usr/share/applications/mslm-awwab.desktop /usr/share/applications/mslm-store.desktop 2>&1; echo; ss -ltn 2>&1 | head -8; echo APP1_END", 10)
        run("echo AZ5F; journalctl -b -u plymouth-start --no-pager -o cat 2>&1 | tail -6; echo '--quit--'; journalctl -b -u plymouth-quit --no-pager -o cat 2>&1 | tail -6; echo '--errs--'; journalctl -b --no-pager 2>&1 | grep -iE 'plymouth' | grep -iE 'error|fail|cannot|unable|not found|invalid|theme|no such' | tail -20; echo AZ5F_END", 20)
        run("echo AZ6F; plymouth-set-default-theme -l 2>&1 | tr '\\n' ' '; echo; cat /etc/plymouth/plymouthd.conf 2>&1; ls -la /usr/share/plymouth/themes/mslm-black 2>&1; echo AZ6F_END", 20)
        run("echo AZ7F; for i in $(find /boot /run/archiso/bootmnt/arch/boot/x86_64 -maxdepth 1 -name 'initramfs*.img' 2>/dev/null); do echo \"FILE $i\"; ls -l \"$i\"; command -v lsinitcpio >/dev/null && lsinitcpio -l \"$i\" 2>&1 | grep -iE 'plymouth|mslm' | head -30 || echo NO_LSINITCPIO; done; echo AZ7F_END", 45)
        run("echo AZ8F; (runuser -u muslim -- env HOME=/home/muslim kreadconfig6 --file kdeglobals --group Icons --key Theme 2>/dev/null); echo '--system--'; (kreadconfig6 --file /etc/xdg/kdeglobals --group Icons --key Theme 2>/dev/null); echo '--etc--'; cat /etc/xdg/kdeglobals 2>&1; echo '--mslm--'; grep -E 'Inherits|Directories' /usr/share/icons/MSLM/index.theme 2>&1 | head -4; find /usr/share/icons/MSLM -type f | wc -l; echo AZ8F_END", 20)
        run("echo AZ9F; journalctl -b --no-pager 2>&1 | grep -iE 'icon' | grep -iE 'not found|missing|no such|fallback|failed|cannot' | tail -20; echo '--plugins--'; grep -nE 'plugin=|^\\[Applets\\]\\[' /home/muslim/.config/plasma-org.kde.plasma.desktop-appletsrc 2>&1 | head -40; echo AZ9F_END", 20)
        run("echo AZ11F; grep -nE '^\\[Containments\\]|plugin=|geometry=|ItemGeometries|location=|formfactor=' /home/muslim/.config/plasma-org.kde.plasma.desktop-appletsrc 2>&1 | head -70; echo AZ11F_END", 20)
        run("echo AZ13; grep -nE 'extraItems|knownItems|shownItems' /home/muslim/.config/plasma-org.kde.plasma.desktop-appletsrc 2>&1 | head -20; echo '--tray-section--'; awk '/plugin=org.kde.plasma.systemtray/,/^$/' /home/muslim/.config/plasma-org.kde.plasma.desktop-appletsrc 2>&1 | head -40; echo AZ13_END", 20)
        run("echo SYSTRAY; echo '--sni-busctl--'; busctl --user get-property org.kde.StatusNotifierWatcher /StatusNotifierWatcher org.kde.StatusNotifierWatcher RegisteredStatusNotifierItems 2>&1 | head -20; echo '--sni-qdbus6--'; qdbus6 org.kde.StatusNotifierWatcher /StatusNotifierWatcher org.kde.StatusNotifierWatcher.RegisteredStatusNotifierItems 2>&1 | head -20; echo '--applets-in-order--'; awk '/^\\[Applets/{sec=$0} /^(plugin|icon)=/{print sec\" || \"$0}' /home/muslim/.config/plasma-org.kde.plasma.desktop-appletsrc 2>&1 | head -80; echo SYSTRAY_END", 30)
        run("echo AZ14; (kreadconfig6 --file kdeglobals --group Icons --key Theme 2>/dev/null || kreadconfig5 --file kdeglobals --group Icons --key Theme 2>/dev/null); echo '--icon-keys--'; grep -o 'icon=[^,}]*' /home/muslim/.config/plasma-org.kde.plasma.desktop-appletsrc | sort -u | head -30; echo '--plugin-keys--'; grep -o 'plugin=[^,}]*' /home/muslim/.config/plasma-org.kde.plasma.desktop-appletsrc | sort -u | head -30; echo AZ14_END", 20)
        run("echo AZ15; bash -lc 'N=$( { grep -o \"icon=[^,}]*\" /home/muslim/.config/plasma-org.kde.plasma.desktop-appletsrc | sed s/^icon=// | sort -u; echo notifications notifier audio-volume-high audio-volume-muted network-wireless network-wired bluetooth bluetooth-active battery input-keyboard clipboard edit-paste drive-harddisk media-eject system-software-update update-none kdeconnect dialog-error; } | sort -u ); for n in $N; do m=$(find /usr/share/icons/MSLM \\( -name \"$n.*\" -o -name \"$n-symbolic.*\" \\) 2>/dev/null | head -1); b=$(find /usr/share/icons/breeze \\( -name \"$n.*\" -o -name \"$n-symbolic.*\" \\) 2>/dev/null | head -1); a=$(find /usr/share/icons/Adwaita \\( -name \"$n.*\" -o -name \"$n-symbolic.*\" \\) 2>/dev/null | head -1); echo \"$n MSLM=${m:-NONE} breeze=${b:-NONE} Adwaita=${a:-NONE}\"; done'; echo AZ15_END", 70)
        run("echo AZ16; journalctl -b --no-pager 2>&1 | grep -iE 'icon.*(not found|missing)' | tail -20; echo AZ16_END", 15)
        run("echo AZ17; pgrep -a plymouthd | cut -c1-120; ls -l /run/plymouth/pid 2>&1; cat /proc/cmdline; echo AZ17_PRE_END", 8)
        run("echo AZ17_LOG; (plymouthd --debug --debug-file=/tmp/ply.log --no-daemon &) ; sleep 2; plymouth show-splash; sleep 3; plymouth quit; sleep 2; cat /tmp/ply.log 2>&1; echo AZ17_END", 30)
        run("pkill -f calamares; sleep 5; P=$(pgrep calamares); if [ -n \"$P\" ]; then kill -9 $P; fi; sleep 3; echo PRE_APPS_KILL; pgrep -a calamares | cut -c1-80; echo PRE_APPS_KILL_END", 14)
        q.stop(); publish("apps final"); log("done (apps)"); sys.exit(0)

    if LONG:
        # store then welcome, one at a time, long wait for the page to paint. Only apps are started and killed.
        run("pkill -u muslim firefox; pkill -f calamares; sleep 3; echo FF_CLOSED", 8)
        for mid in ("store", "welcome"):
            run("pkill -u muslim -f mslm-app; pkill -u muslim firefox; sleep 4; echo CLEAN_" + mid, 8)
            send(f"({U}/usr/bin/mslm-app {mid} >/tmp/{mid}.out 2>/tmp/{mid}.err &) ; echo LAUNCHED_{mid}")
            time.sleep(120); run("pkill -f calamares; echo K1", 4)
            time.sleep(100); run("pkill -f calamares; sleep 3; echo CAL_" + mid + "; pgrep -a calamares | cut -c1-100; echo CAL_END", 8)
            time.sleep(40); q.mouse(); q.shot("11-long-" + mid + "-1", mid + " ~270s after launch")
            publish("long " + mid + " 1")
            time.sleep(30); run("pkill -f calamares; echo K2", 4); q.shot("11-long-" + mid + "-2", mid + " 30s later")
            run("echo CHK_" + mid + "; pgrep -a firefox | cut -c1-140; ss -ltn | grep 17878; echo CHK_END", 8)
            publish("long " + mid + " 2")
        q.stop(); publish("long final"); log("done (long)"); sys.exit(0)

    if SP2:
        # does the mslm-app server block on one request? read-only; only starts mslm-app store and curls localhost
        send(f"({U}/usr/bin/mslm-app store >/tmp/store.out 2>/tmp/store.err &) ; echo LAUNCHED_store")
        time.sleep(30)
        run("echo P1; date +%T; pgrep -af mslm-app | cut -c1-160; pgrep -a firefox | cut -c1-120; ss -ltnp | grep 17878; echo P1_END", 8)
        time.sleep(15)
        run("echo P2; date +%T; pgrep -af mslm-app | cut -c1-160; pgrep -a firefox | cut -c1-120; ss -ltnp | grep 17878; echo P2_END", 8)
        run("echo LS0; ls -la /usr/share/mslm/modules/store/; wc -c /usr/share/mslm/modules/store/index.html; cat /tmp/store.err | head -20; echo LS0_END", 8)
        run("echo Q0; for i in $(seq 1 40); do ss -ltn | grep -q 17878 && break; sleep 3; done; date +%T; ss -ltnp | grep 17878; echo Q0_END", 130)
        run(r"echo Q1; curl -s -m 10 -o /dev/null -w 'store %{http_code} %{size_download} %{time_total}\n' http://127.0.0.1:17878/store/index.html; echo RC=$?; echo Q1_END", 20)
        run(r"echo Q2; curl -s -m 10 -o /dev/null -w 'bridge %{http_code} %{size_download} %{time_total}\n' http://127.0.0.1:17878/__mslm.js; echo RC=$?; echo Q2_END", 20)
        run(r"echo Q3; (curl -s -m 30 http://127.0.0.1:17878/store/index.html > /dev/null &) ; curl -s -m 10 -o /dev/null -w 'parallel %{http_code} %{time_total}\n' http://127.0.0.1:17878/adhkar/index.html; echo RC=$?; echo Q3_END", 25)
        run("echo Q5; cat /tmp/store.err | head -20; cat /tmp/store.out | head -5; ss -ltnp; echo Q5_END", 8)
        q.stop(); publish("storeprobe2"); log("done (storeprobe2)"); sys.exit(0)

    if SPROBE:
        # read-only probe of the store module and its server (nothing on the image is modified)
        run("echo SP0; ls -la /usr/share/mslm/modules/store/; wc -c /usr/share/mslm/modules/store/index.html; echo SP0_END", 8)
        run("echo SP1; head -60 /usr/share/mslm/modules/store/index.html | cut -c1-200; echo SP1_END", 10)
        run("echo SP2; grep -noE 'https?:[^ )<>]*|fetch[(]|XMLHttpRequest|import[(]|src=[^ >]*|href=[^ >]*' /usr/share/mslm/modules/store/index.html | head -40 | cut -c1-200; echo SP2_END", 10)
        run("echo SP3; ls -R /usr/share/mslm/modules/store | head -40; which curl; echo SP3_END", 8)
        send(f"({U}/usr/bin/mslm-app store >/tmp/store.out 2>/tmp/store.err &) ; echo LAUNCHED_store")
        time.sleep(40)
        run("echo SP4; curl -s -m 10 -o /tmp/store.html -w '%{http_code} %{size_download}\\n' http://127.0.0.1:17878/store/index.html; echo RC=$?; echo SP4_END", 20)
        run("echo SP5; curl -s -m 10 -o /tmp/ad.html -w '%{http_code} %{size_download}\\n' http://127.0.0.1:17878/adhkar/index.html; echo RC=$?; python3 -c \"import urllib.request as u;r=u.urlopen('http://127.0.0.1:17878/store/index.html',timeout=10);print(r.status,len(r.read()))\"; echo SP5_END", 30)
        run("echo SP6; ss -ltnp | grep 17878; cat /tmp/store.out /tmp/store.err | head; ls -la /tmp/store.html; echo SP6_END", 8)
        q.stop(); publish("store probe"); log("done (storeprobe)"); sys.exit(0)

    if DIRECT:
        # direct path: mslm-app <id> as the muslim user, one at a time, long waits. Only apps are started and killed.
        run("pkill -u muslim firefox; sleep 3; echo FF_CLOSED", 8)
        time.sleep(8); q.mouse(); q.shot("08-desktop-clean", "desktop with no browser window")
        publish("direct: desktop")
        run("echo V1; head -3 /etc/os-release; ls /usr/share/mslm/modules; ls /home/muslim/Desktop; echo V1_END", 6)
        run("echo SRC1; grep -rhoiE '<title>[^<]*</title>' /usr/share/mslm/modules/welcome | head -5; grep -rniE 'document\\.title' /usr/share/mslm/modules/welcome | head -8 | cut -c1-200; echo SRC2; grep -rniE 'blur' /usr/share/mslm/modules/settings | head -12 | cut -c1-220; echo SRC_END", 8)
        for mid in (("store", "welcome", "settings") if D2 else ("store", "welcome", "settings", "prayer", "adhkar", "qibla", "quran")):
            run("pkill -u muslim -f mslm-app; pkill -u muslim firefox; sleep 4; echo CLEAN_" + mid, 8)
            send(f"({U}/usr/bin/mslm-app {mid} >/tmp/{mid}.out 2>/tmp/{mid}.err &) ; echo LAUNCHED_{mid}")
            time.sleep(60)
            for _k in range(2):
                run("pkill -f calamares; sleep 4; echo CAL_" + mid + "; pgrep -a calamares | cut -c1-120; echo CAL_END", 8)
            time.sleep(8); q.mouse(); q.shot("10-app-" + mid, "mslm-app " + mid + " run directly as muslim")
            run("echo CHK_" + mid + "; pgrep -a firefox | cut -c1-200; pgrep -af mslm-app | cut -c1-200; ss -ltn | grep 17878; echo OUT; cat /tmp/" + mid + ".out /tmp/" + mid + ".err | head -15 | cut -c1-220; echo CHK_END", 8)
            run("pkill -f calamares; sleep 3; echo CAL2_" + mid + "; pgrep -a calamares | cut -c1-120; echo CAL2_END", 8)
            time.sleep(10); q.shot("10-app-" + mid + "-later", "same app 20s later")
            publish("direct " + mid)
        if D2:
            shutil.copy(f"{out}/03-desktop-final.png", f"{out}/desktop.png")
            q.stop(); publish("direct2 final"); log("done (direct2)"); sys.exit(0)
        run("pkill -u muslim -f mslm-app; pkill -u muslim firefox; sleep 3; echo AWWAB_TRY", 8)
        send(f"({U}kioclient6 exec /home/muslim/Desktop/awwab.desktop >/tmp/awwab.out 2>&1 &) ; echo LAUNCHED_awwab")
        time.sleep(75); q.mouse(); q.shot("10-icon-awwab", "kioclient6 exec awwab.desktop")
        run("echo CHK_awwab; grep -E '^(Exec|Icon)' /home/muslim/Desktop/awwab.desktop; pgrep -a firefox | cut -c1-200; cat /tmp/awwab.out | head -10; echo CHK_END", 8)
        shutil.copy(f"{out}/03-desktop-final.png", f"{out}/desktop.png")
        q.stop(); publish("direct final"); log("done (direct)"); sys.exit(0)

    if V2_ONLY:
        # desktop path check: close the first-run survey window, grab a clean desktop, then start each MSLM app the way a user
        # does (Meta key, type the name, Enter). Only apps are started and killed; nothing on the image is changed.
        run("pkill -u muslim firefox; sleep 3; echo FF_CLOSED", 8)
        time.sleep(8); q.mouse(); q.shot("08-desktop-clean", "desktop with no browser window")
        publish("mascot desktop")
        run("echo V1; cat /etc/os-release | head -3; ls /usr/share/applications/mslm-*.desktop; ls /usr/share/mslm/modules; ls /home/muslim/Desktop; echo V1_END", 6)
        def keyname(ch):
            return "spc" if ch == " " else ch
        def launcher_app(mid, typed):
            run("pkill -u muslim -f mslm-app; pkill -u muslim firefox; sleep 2; echo CLEAN_" + mid, 6)
            q.keys("meta_l"); time.sleep(20)
            for ch in typed:
                q.keys(keyname(ch)); time.sleep(0.6)
            time.sleep(15); q.shot("09-search-" + mid, "launcher search for " + typed)
            q.keys("ret"); time.sleep(55); q.mouse(); q.shot("09-app-" + mid, "after Enter in the launcher: " + typed)
            run("echo CHK_" + mid + "; pgrep -a firefox | cut -c1-200; pgrep -af mslm-app | cut -c1-200; ss -ltn | grep 17878; journalctl _UID=1000 --no-pager --since -120s | grep -iE 'mslm|firefox|kioclient|failed' | tail -12 | cut -c1-230; echo CHK_END", 10)
            publish("v2 " + mid)
        for mid, typed in (("adhkar", "adhkar"), ("prayer", "prayer"), ("qibla", "qibla"), ("quran", "quran"), ("settings", "mslm settings"), ("welcome", "welcome")):
            launcher_app(mid, typed)
        run("pkill -u muslim -f mslm-app; pkill -u muslim firefox; echo STORE_TRY; ls /usr/share/mslm/modules | grep -i store; ls /usr/share/applications | grep -i store; echo STORE_LS_END", 6)
        send(f"({U}/usr/bin/mslm-app store >/tmp/store.out 2>/tmp/store.err &) ; echo LAUNCHED_store")
        time.sleep(50); q.mouse(); q.shot("09-app-store", "mslm-app store run directly as muslim")
        run("echo STORE_OUT; cat /tmp/store.out /tmp/store.err | head -20; pgrep -a firefox | cut -c1-200; echo STORE_END", 6)
        shutil.copy(f"{out}/03-desktop-final.png", f"{out}/desktop.png")
        q.stop(); publish("v2 final"); log("done (v2)"); sys.exit(0)

    if CHAIN_ONLY:
        # read-only diagnosis of the mslm-app launcher chain (nothing on the image is modified; only apps are started)
        run("echo CH1; ls /usr/share/applications/mslm-*.desktop; echo ---MODULES; ls -d /usr/share/mslm/modules/*/ ; ls /usr/share/mslm/modules/*/index.html; echo ---CMDV; command -v firefox python3 mslm-app; ls -l /usr/bin/mslm-app; echo ---AUTOSTART; ls /etc/xdg/autostart /home/muslim/.config/autostart 2>&1 | head -40; echo ---PROCS; pgrep -a firefox | cut -c1-200; pgrep -a -f mslm-app; echo ---LISTEN; ss -ltn | grep 17878; echo CH1_END", 8)
        run("echo CH2; for f in /usr/share/applications/mslm-*.desktop; do echo \"== $f\"; grep -E '^(Name|Exec|Icon|Terminal)=' $f; done; echo CH2_END", 8)
        run("echo CH3; head -60 /usr/bin/mslm-app; echo CH3_END", 6)
        # decisive: run mslm-app adhkar as the session user, stderr to a file
        send(f"({U}/usr/bin/mslm-app adhkar >/tmp/adhkar.out 2>/tmp/adhkar.err &) ; echo LAUNCHED_adhkar")
        time.sleep(60); q.mouse(); q.shot("07-mslm-app-adhkar", "mslm-app adhkar run directly as muslim")
        run("echo CH4; cat /tmp/adhkar.out /tmp/adhkar.err | head -40; echo ---PGREP; pgrep -a firefox | cut -c1-220; pgrep -a -f mslm-app; echo ---LISTEN; ss -ltn | grep 17878; echo CH4_END", 8)
        # the Exec line of mslm-quran, run directly
        send("EX=$(grep -m1 '^Exec=' /usr/share/applications/mslm-quran.desktop | cut -d= -f2- | sed 's/ %.//g'); echo EXEC_IS: $EX")
        time.sleep(3)
        send(f"({U}sh -c \"$EX\" >/tmp/quran.out 2>/tmp/quran.err &) ; echo LAUNCHED_quran_exec")
        time.sleep(50); q.mouse(); q.shot("07-mslm-quran-exec", "mslm-quran Exec line run directly")
        run("echo CH5; cat /tmp/quran.out /tmp/quran.err | head -30; pgrep -a firefox | cut -c1-220; echo CH5_END", 6)
        # store, same chain
        send("ls /usr/share/applications | grep -i store; ls /usr/share/mslm/modules | grep -i store; echo STORE_LS_END")
        time.sleep(3)
        send(f"({U}/usr/bin/mslm-app store >/tmp/store.out 2>/tmp/store.err &) ; echo LAUNCHED_store")
        time.sleep(50); q.mouse(); q.shot("07-mslm-app-store", "mslm-app store run directly as muslim")
        run("echo CH6; cat /tmp/store.out /tmp/store.err | head -30; pgrep -a firefox | cut -c1-220; echo CH6_END", 6)
        for m in ("welcome", "settings"):
            send(f"({U}/usr/bin/mslm-app {m} >/tmp/{m}.out 2>/tmp/{m}.err &) ; echo LAUNCHED_{m}")
            time.sleep(45); q.mouse(); q.shot(f"07-mslm-app-{m}", f"mslm-app {m} run directly as muslim")
            run(f"echo CH7_{m}; cat /tmp/{m}.out /tmp/{m}.err | head -20; echo CH7_END", 5)
        shutil.copy(f"{out}/03-desktop-final.png", f"{out}/desktop.png")
        q.stop(); publish("chain diagnosis"); log("done (chain only)"); sys.exit(0)

    def app(name, command, wait=45, note="", kill=None):
        # Calamares runs as root (sudo), so `pkill -u muslim` never ends it and its window covers every later app frame
        send("pkill -f '[c]alamares'; sleep 2; echo CAL_CLEARED")
        time.sleep(3)
        send(f"({U}{command} >/tmp/{name}.log 2>&1 &) ; echo LAUNCHED_{name}")
        time.sleep(wait); q.mouse(); q.shot(f"05-{name}", note or command)
        time.sleep(wait // 3); q.shot(f"05-{name}-later", "later frame, same app")
        send(f"pkill -u muslim -f '{kill or command.split()[0]}' ; sleep 2; echo KILLED_{name}"); time.sleep(5)

    # app launcher (Meta key)
    q.keys("meta_l"); time.sleep(25); q.shot("04-app-launcher", "Meta key (application launcher)"); q.keys("esc"); time.sleep(3)
    publish("batch1a: boot, desktop, launcher")
    # read-only probes: branding strings, plymouth theme, sddm config (nothing is changed on the image)
    run("echo PROBE1; cat /etc/os-release | head -8; echo ---ISSUE; cat /etc/issue; echo ---USRLIB; grep -E 'PRETTY_NAME|^NAME' /usr/lib/os-release; ls -l /etc/os-release; echo PROBE1_END", 5)
    run("echo PROBE2; cat /etc/plymouth/plymouthd.conf; ls -R /usr/share/plymouth/themes | head -60; du -ab /usr/share/plymouth/themes | sort -n | tail -25; echo PROBE2_END", 8)
    run("echo PROBE3; cat /etc/sddm.conf /etc/sddm.conf.d/* /usr/lib/sddm/sddm.conf.d/* 2>&1 | head -60; echo PROBE3_END", 5)
    # login screen: end the session, SDDM shows the greeter (or autologin starts a new session; the probes tell which)
    run("loginctl terminate-user muslim; echo TERMINATED; sleep 3; loginctl list-sessions --no-legend; fgconsole; echo SESS_END", 8)
    for i in range(5):
        time.sleep(50); q.mouse(); q.shot(f"06-login-screen-{i+1}", f"after ending the session, +{(i+1)*50}s")
        run("loginctl list-sessions --no-legend; pgrep -a sddm-greeter | head -3; fgconsole; echo POLL", 3)
    for vt in (1, 2, 7):
        run(f"chvt {vt}; echo VT{vt}", 3); time.sleep(40); q.mouse(); q.shot(f"06-login-vt{vt}", f"after chvt {vt}")
    run("journalctl -u sddm --no-pager -n 40 | cut -c1-200; echo JOURNAL_END", 6)
    publish("batch1b: login screen")
    if LOGIN_ONLY:
        shutil.copy(f"{out}/03-desktop-final.png", f"{out}/desktop.png")
        q.stop(); publish("final"); log("done (login only)"); sys.exit(0)
    # back into the session (autologin on sddm restart), wait for it to paint
    run("systemctl restart sddm; echo RESTARTED", 5)
    for i in range(5):
        time.sleep(60); q.mouse(); q.shot(f"03-desktop-again-{i+1}", "session after sddm restart")
    app("system-settings", "systemsettings", 70, "System Settings home")
    app("settings-icons", "systemsettings kcm_icons", 60, "Settings > Icons", "systemsettings")
    app("settings-appearance", "systemsettings kcm_lookandfeel", 60, "Settings > Global theme", "systemsettings")
    app("settings-about", "systemsettings kcm_about-distro", 60, "Settings > About this system", "systemsettings")
    publish("batch2a: settings pages")
    app("files", "dolphin", 50, "Dolphin file manager")
    app("terminal", "konsole", 40, "Konsole terminal")
    app("awwab", "kioclient6 exec /usr/share/applications/mslm-awwab.desktop", 90, "Awwab opened from its desktop entry (mslm-app on 17878)", "mslm-app")
    app("welcome-survey", "firefox --no-remote --new-window file:///usr/share/muslim/survey.html", 80, "first-run survey page", "firefox")
    app("software-center", "plasma-discover", 90, "Discover software center, if installed", "plasma-discover")
    # every .desktop launcher shipped by MSLM and the ones on the desktop
    send("echo LIST_START; ls /usr/share/applications/*.desktop /home/muslim/Desktop/*.desktop 2>/dev/null | grep -iE 'mslm|muslim|awwab|calamares|install' | tr '\\n' ' '; echo; echo LIST_END")
    time.sleep(6)
    mm = re.findall(r"LIST_START\r?\n(.*?)\r?\nLIST_END", text(), re.S)
    files = (mm[-1].split() if mm else [])
    seen = set()
    for f in files[:12]:
        base = os.path.basename(f).replace(".desktop", "")
        if base in seen: continue
        seen.add(base)
        app("launcher-" + re.sub(r"[^a-z0-9-]", "-", base.lower()), f"kioclient6 exec {f}", 60, f"launched {f}", "mslm|muslim|calamares")

else:
    index.append("# no shell: apps and login screen NOT captured")

shutil.copy(f"{out}/03-desktop-final.png", f"{out}/desktop.png")
q.stop(); publish("final"); log("done")
