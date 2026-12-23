#!/usr/bin/env python3
"""Boot an archiso ISO under QEMU/TCG and pass only if a marker appears on the serial console."""
import json, os, re, socket, subprocess, sys, time, glob

iso, out = sys.argv[1], sys.argv[2]
os.makedirs(out, exist_ok=True)
timeout = int(os.environ.get("TIMEOUT_MIN", "120")) * 60
serial, qmp_path = f"{out}/serial.log", "/tmp/qmp.sock"

# Direct kernel boot: the stock Arch menu has no serial console. Kernel and initramfs come from the ISO itself.
subprocess.run(["xorriso", "-osirrox", "on", "-indev", iso, "-extract", "/arch/boot/x86_64", "/tmp/boot"],
               check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
kernel = glob.glob("/tmp/boot/vmlinuz-*")[0]
initrd = sorted(glob.glob("/tmp/boot/initramfs-*.img"))[0]
cmdline = ("archisobasedir=arch archisodevice=/dev/sr0 console=tty0 console=ttyS0,115200 "
           "systemd.show_status=1 systemd.journald.forward_to_console=1 loglevel=6")
open(f"{out}/cmdline.txt", "w").write(f"{os.path.basename(iso)}\n{cmdline}\n")

# PASS: the system reached the graphical target (what the live image boots to).
PASS = re.compile(r"Reached target .*Graphical Interface|Started .*Simple Desktop Display Manager|Started .*SDDM")
FAIL = re.compile(r"Kernel panic|Failed to mount|emergency mode|Cannot open root device|Dependency failed for Initrd|"
                  r"unable to find a medium containing a live file system|You are in emergency")

qemu = subprocess.Popen(["qemu-system-x86_64", "-machine", "q35", "-accel", "tcg", "-cpu", "max", "-m", "3072", "-smp", "2",
    "-cdrom", iso, "-kernel", kernel, "-initrd", initrd, "-append", cmdline, "-vga", "std", "-display", "none",
    "-serial", f"file:{serial}", "-qmp", f"unix:{qmp_path},server,nowait", "-no-reboot"])

def qmp_connect():
    for _ in range(30):
        try:
            s = socket.socket(socket.AF_UNIX); s.connect(qmp_path); f = s.makefile("rw"); f.readline()
            f.write(json.dumps({"execute": "qmp_capabilities"}) + "\n"); f.flush(); f.readline()
            return f
        except OSError:
            time.sleep(1)
    raise SystemExit("cannot reach QMP")
q = qmp_connect()

def shot(name):
    p = os.path.abspath(f"{out}/{name}")
    try:
        q.write(json.dumps({"execute": "screendump", "arguments": {"filename": p, "format": "png"}}) + "\n"); q.flush()
        while True:  # skip async events until the reply
            r = json.loads(q.readline())
            if "return" in r or "error" in r: break
    except Exception as e:
        print("screendump failed:", e)

def read_log():
    try: return open(serial, errors="replace").read()
    except OSError: return ""

start, last_shot, result, why = time.time(), 0, "TIMEOUT", ""
while time.time() - start < timeout:
    time.sleep(15)
    log = read_log()
    mp = PASS.search(log)
    if mp: result, why = "PASS", "marker: " + mp.group(0); break
    m = FAIL.search(log)
    if m: result, why = "FAIL", m.group(0); break
    if qemu.poll() is not None: result, why = "FAIL", "qemu exited"; break
    if time.time() - last_shot > 600:
        shot("progress.png"); last_shot = time.time()
        print(f"[{int(time.time()-start)}s] serial bytes: {len(log)}", flush=True)

def qcmd(c):
    try:
        q.write(json.dumps(c) + "\n"); q.flush()
        while True:
            r = json.loads(q.readline())
            if "return" in r or "error" in r: break
    except Exception as e:
        print("qmp failed:", e)

def mean(path):
    try:
        return float(subprocess.run(["identify", "-format", "%[fx:mean]", path], capture_output=True, text=True).stdout or 0)
    except Exception:
        return 0.0

history = []
if result == "PASS":
    # Desktop painting under TCG is slow and the display may blank: nudge the mouse, shoot every 60 s for up to
    # 10 frames, stop after two consecutive frames that are not black (mean brightness > 0.03).
    import shutil
    good, first_good = 0, None
    for n in range(10):
        qcmd({"execute": "input-send-event", "arguments": {"events": [
            {"type": "rel", "data": {"axis": "x", "value": 15 * (1 if n % 2 else -1)}},
            {"type": "rel", "data": {"axis": "y", "value": 9}}]}})
        time.sleep(60)
        name = f"shot-{n:02d}.png"
        shot(name)
        m = mean(f"{out}/{name}")
        black = m <= 0.03
        history.append(f"{name} t+{(n+1)*60}s mean={m:.3f} {'BLACK' if black else 'visible'}")
        print(history[-1], flush=True)
        if not black and first_good is None:
            first_good = name; shutil.copy(f"{out}/{name}", f"{out}/first-visible.png")
        good = 0 if black else good + 1
        if good >= 2: break
    shutil.copy(f"{out}/{name}", f"{out}/screen.png")
    if first_good is None:
        result, why = "FAIL", "serial marker reached but every frame was black (no visible desktop)"
else:
    shot("screen.png")
time.sleep(2)
if qemu.poll() is None: qemu.terminate()
log = read_log()
tail = "\n".join(log.splitlines()[-60:])
open(f"{out}/serial-tail.txt", "w").write(tail + "\n")
open(f"{out}/result.txt", "w").write(f"{result} {why} after {int(time.time()-start)}s\n" + "\n".join(history) + "\n")
print(f"RESULT: {result} {why} after {int(time.time()-start)}s\n--- serial tail ---\n{tail}")
sys.exit(0 if result == "PASS" else 1)
