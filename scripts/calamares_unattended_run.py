#!/usr/bin/env python3
"""Run test/calamares-unattended/run.sh on an ISO under QEMU/TCG (DRAFT, NOT TESTED on an ISO, TEST ONLY).

Usage:  calamares_unattended_run.py ISO OUTDIR
Env:    FS=ext4|btrfs (default ext4)   INSTALL_TIMEOUT=seconds for run.sh (default 5400)
        REBOOT_WAIT=seconds to watch the installed disk boot (default 600)
        GITHUB_REPOSITORY, GH_TOKEN, GITHUB_RUN_ID: when set, evidence is pushed to the orphan branch unattended-<run_id>
        (not an artifact: the artifact quota is used up). BIOS only in this version.

Steps: boot the ISO with a blank 20 GB virtio disk (/dev/vda), log in on the second serial port, ship the test dir,
run `run.sh /dev/vda bios $FS`, pull back the Calamares log, mount the installed root and check the files an install must
leave, power off, boot the installed disk alone and watch the screen. Writes result.json and result.txt in OUTDIR.
Exit 0 only if run.sh exited 0, every file check passed and the installed disk reached a non-black, changing screen.
The reboot screen check is a weak signal (screendump only): a pass does not prove the installed system is healthy."""
import base64, glob, gzip, io, json, os, re, shutil, socket, subprocess, sys, tarfile, threading, time

CHK_MARK = "UNATT_CHK "
LOG_BEGIN, LOG_END = "UNATT_LOG_BEGIN", "UNATT_LOG_END"

# ---------- pure helpers (unit-tested without QEMU) ----------
def make_tar_b64(path):
    buf = io.BytesIO()
    with tarfile.open(fileobj=buf, mode="w:gz") as t:
        t.add(path, arcname="calamares-unattended", filter=lambda ti: (setattr(ti, "uid", 0), setattr(ti, "gid", 0), ti)[2])
    return base64.b64encode(buf.getvalue()).decode()

def chunks(s, n=500):
    return [s[i:i + n] for i in range(0, len(s), n)]

def ship_cmds(b64):
    out = ["rm -rf /tmp/cu /tmp/cu.b64; mkdir -p /tmp/cu; : > /tmp/cu.b64"]
    out += [f"echo '{c}' >> /tmp/cu.b64" for c in chunks(b64)]
    out.append("base64 -d /tmp/cu.b64 | tar xzf - -C /tmp/cu && chmod +x /tmp/cu/calamares-unattended/run.sh && echo SHIPPED_$((40+2))")
    return out

def parse_block(text, begin, end):
    m = re.search(re.escape(begin) + r"\r?\n(.*?)\r?\n" + re.escape(end), text, re.S)
    return m.group(1) if m else None

def decode_log(block):
    try:
        raw = base64.b64decode("".join(block.split()))
        return gzip.decompress(raw).decode("utf8", "replace")
    except Exception as e:
        return f"(could not decode the log block: {e})"

def parse_checks(text):
    res = {}
    for m in re.finditer(re.escape(CHK_MARK) + r"([a-z_]+)=(\w+)", text):
        res[m.group(1)] = m.group(2)
    return res

CHECKS_WANTED = ["kernel", "initramfs", "fstab", "grub_cfg", "user", "hostname"]

def evaluate(rc, checks, boot):
    """Returns (state, reasons). rc None = run.sh never printed its exit code."""
    why = []
    if rc is None: why.append("run.sh did not finish inside INSTALL_TIMEOUT")
    elif rc != 0: why.append(f"run.sh/calamares exit code {rc}")
    for k in CHECKS_WANTED:
        v = checks.get(k)
        if v != "yes": why.append(f"file check {k}: {v or 'missing'}")
    if not boot.get("ok"): why.append("installed disk: " + boot.get("why", "no result"))
    return ("PASS" if not why else "FAIL"), why

# the commands run in the VM after run.sh: mount the installed root and report what is there
VERIFY = r"""
mkdir -p /mnt/inst; R=$(python3 -c "import json;print([p['device'] for p in json.load(open('/tmp/mslm-unattended.json'))['partitions'] if p['mountPoint']=='/'][0])"); mount "$R" /mnt/inst 2>&1 | head -2
t() { if eval "$2"; then echo "UNATT_CHK $1=yes"; else echo "UNATT_CHK $1=no"; fi; }
t kernel '[ -s /mnt/inst/boot/vmlinuz-linux ]'
t initramfs '[ -s /mnt/inst/boot/initramfs-linux.img ]'
t fstab 'grep -q "^UUID=\|^/dev/" /mnt/inst/etc/fstab'
t grub_cfg '[ -s /mnt/inst/boot/grub/grub.cfg ]'
t user 'grep -q "^mslmtest:" /mnt/inst/etc/passwd'
t hostname '[ "$(cat /mnt/inst/etc/hostname 2>/dev/null)" = mslm-test ]'
echo FSTAB_BEGIN; cat /mnt/inst/etc/fstab; echo FSTAB_END
umount /mnt/inst 2>/dev/null
echo UNATT_VERIFY_DONE
"""

def main(iso, out):
    os.makedirs(out, exist_ok=True)
    S, SH, Q, SOCK = f"{out}/serial.log", f"{out}/shell.log", "/tmp/qmp-unatt.sock", "/tmp/ttyS1-unatt.sock"
    FS = os.environ.get("FS", "ext4"); itimeout = int(os.environ.get("INSTALL_TIMEOUT", "5400"))
    rwait = int(os.environ.get("REBOOT_WAIT", "600"))
    log = lambda m: print(m, flush=True)
    result = {"iso": os.path.basename(iso), "fs": FS, "firmware": "bios", "state": "FAIL", "reasons": []}
    here = os.path.dirname(os.path.abspath(__file__))
    testdir = os.path.join(here, "..", "test", "calamares-unattended")

    class Qemu:
        def __init__(s, args):
            s.p = subprocess.Popen(["qemu-system-x86_64", "-machine", "q35", "-accel", "tcg", "-cpu", "max", "-m", "3072", "-smp", "2",
                                    "-vga", "std", "-display", "none", "-qmp", f"unix:{Q},server,nowait"] + args)
            for _ in range(40):
                try:
                    k = socket.socket(socket.AF_UNIX); k.connect(Q); s.f = k.makefile("rw"); s.f.readline()
                    s.cmd({"execute": "qmp_capabilities"}); return
                except OSError: time.sleep(1)
            raise SystemExit("no QMP")
        def cmd(s, c):
            s.f.write(json.dumps(c) + "\n"); s.f.flush()
            while True:
                r = json.loads(s.f.readline())
                if "return" in r or "error" in r: return r
        def shot(s, name):
            path = os.path.abspath(f"{out}/{name}.png")
            s.cmd({"execute": "screendump", "arguments": {"filename": path, "format": "png"}}); return path
        def mouse(s):
            s.cmd({"execute": "input-send-event", "arguments": {"events": [
                {"type": "rel", "data": {"axis": "x", "value": 12}}, {"type": "rel", "data": {"axis": "y", "value": 7}}]}})
        def stop(s):
            if s.p.poll() is None: s.p.terminate(); time.sleep(2)
            if s.p.poll() is None: s.p.kill()
    def mean(path):
        try: return float(subprocess.run(["identify", "-format", "%[fx:mean]", path], capture_output=True, text=True).stdout or 0)
        except Exception: return 0.0

    REPO, TOK, RID = os.environ.get("GITHUB_REPOSITORY"), os.environ.get("GH_TOKEN"), os.environ.get("GITHUB_RUN_ID", "x")
    BR, rd_ = f"unattended-{RID}", "/tmp/unattrepo"
    def publish(note):
        if not (REPO and TOK): return
        try:
            if not os.path.exists(rd_):
                subprocess.run(["git", "clone", "-q", "--depth", "1", f"https://x-access-token:{TOK}@github.com/{REPO}", rd_], check=True)
                subprocess.run(["git", "-C", rd_, "checkout", "-q", "--orphan", BR], check=True)
                subprocess.run(["git", "-C", rd_, "rm", "-rfq", "."], check=False)
                subprocess.run(["git", "-C", rd_, "config", "user.email", "ci@example.com"]); subprocess.run(["git", "-C", rd_, "config", "user.name", "ci"])
            for g in ("png", "json", "txt", "log"):
                for fn in glob.glob(f"{out}/*.{g}"): shutil.copy(fn, rd_)
            subprocess.run(["git", "-C", rd_, "add", "-A"], check=True)
            subprocess.run(["git", "-C", rd_, "commit", "-qm", note], check=False)
            subprocess.run(["git", "-C", rd_, "push", "-q", "-f", "origin", BR], check=True)
            log(f"published: {note}")
        except Exception as e:
            log(f"publish failed: {e}")
    def finish(code):
        result["finished"] = time.strftime("%Y-%m-%d %H:%M:%S")
        json.dump(result, open(f"{out}/result.json", "w"), indent=1)
        open(f"{out}/result.txt", "w").write(f"calamares-unattended {result['iso']} fs={FS}: {result['state']}\n" + "\n".join(result["reasons"]) + "\n"
                                             "TEST ONLY. The screen check after reboot is a weak signal.\n")
        log(open(f"{out}/result.txt").read()); publish("result " + result["state"])
        try: q.stop()
        except Exception: pass
        sys.exit(code)

    subprocess.run(["xorriso", "-osirrox", "on", "-indev", iso, "-extract", "/arch/boot/x86_64", "/tmp/boot"],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    kernel = glob.glob("/tmp/boot/vmlinuz-*")[0]; initrd = sorted(glob.glob("/tmp/boot/initramfs-*.img"))[0]
    disk = "/tmp/unatt-disk.qcow2"
    subprocess.run(["qemu-img", "create", "-f", "qcow2", disk, "20G"], check=True, stdout=subprocess.DEVNULL)
    cmdline = ("archisobasedir=arch archisodevice=/dev/sr0 console=tty0 console=ttyS0,115200 splash "
               "systemd.show_status=1 loglevel=6 systemd.wants=serial-getty@ttyS1.service")
    if os.path.exists(SOCK): os.remove(SOCK)
    q = Qemu(["-cdrom", iso, "-drive", f"file={disk},if=virtio", "-kernel", kernel, "-initrd", initrd, "-append", cmdline, "-no-reboot",
              "-serial", f"file:{S}", "-serial", f"unix:{SOCK},server,nowait"])
    PASSM = re.compile(r"Started .*Simple Desktop Display Manager|Reached target .*Graphical Interface")
    FAILM = re.compile(r"Kernel panic|emergency mode|Cannot open root device|unable to find a medium")
    rd = lambda: open(S, errors="replace").read() if os.path.exists(S) else ""
    t0 = time.time(); marker = None
    while time.time() - t0 < 3600:
        time.sleep(15)
        m = PASSM.search(rd())
        if m: marker = m.group(0); break
        if FAILM.search(rd()) or q.p.poll() is not None:
            result["reasons"].append("ISO boot failed before the graphical marker"); finish(1)
    if not marker:
        result["reasons"].append("no graphical marker within 3600 s"); finish(1)
    log(f"marker at t+{int(time.time() - t0)}s")

    buf = []
    sh = socket.socket(socket.AF_UNIX)
    for _ in range(30):
        try: sh.connect(SOCK); break
        except OSError: time.sleep(2)
    def reader():
        while True:
            try: d = sh.recv(65536)
            except Exception: return
            if not d: return
            buf.append(d.decode("utf8", "replace")); open(SH, "a").write(buf[-1])
    threading.Thread(target=reader, daemon=True).start()
    text = lambda: "".join(buf)
    send = lambda s: sh.sendall((s + "\n").encode())
    def waitfor(pat, sec, since=0):
        e = time.time() + sec
        while time.time() < e:
            if re.search(pat, text()[since:]): return True
            time.sleep(2)
        return False

    ok = False; send("")
    for i in range(12):
        q.mouse(); time.sleep(30)
        send("root"); time.sleep(3); send(""); time.sleep(3); send("echo SHELL_$((20+22))_OK")
        if waitfor(r"SHELL_42_OK\r?\n", 20): ok = True; break
    if not ok:
        result["reasons"].append("serial shell login failed"); finish(1)
    send("export TERM=dumb; stty -echo 2>/dev/null; true")
    q.shot("01-live-desktop")

    for c in ship_cmds(make_tar_b64(testdir)):
        send(c); time.sleep(0.15)
    if not waitfor(r"SHIPPED_42", 90):
        result["reasons"].append("could not ship the test dir into the VM"); finish(1)

    since = len(text())
    send(f"cd /tmp/cu/calamares-unattended && TEST_DISK_ERASE=yes ./run.sh /dev/vda bios {FS}; echo UNATT_RC_$?_END")
    rc = None; t1 = time.time(); n = 0
    while time.time() - t1 < itimeout:
        time.sleep(10)
        m = re.search(r"UNATT_RC_(\d+)_END", text()[since:])
        if m: rc = int(m.group(1)); break
        if time.time() - t1 > n * 180:
            q.shot(f"02-install-{n:02d}"); n += 1
            if n % 3 == 0: publish("install in progress")
    result["run_sh_exit_code"] = rc
    q.shot("03-after-install")
    log(f"run.sh exit code: {rc}")

    # the whole Calamares log, gzip+base64 over the serial shell
    since = len(text())
    send(f"echo {LOG_BEGIN}; gzip -c /tmp/mslm-unattended.log 2>/dev/null | base64; echo; echo {LOG_END}")
    waitfor(LOG_END, 120, since)
    blk = parse_block(text()[since:], LOG_BEGIN, LOG_END)
    open(f"{out}/calamares.log", "w").write(decode_log(blk) if blk else "(no log came back)")
    since = len(text())
    send(f"echo {LOG_BEGIN}; cat /tmp/mslm-unattended.json 2>&1; echo {LOG_END}")
    waitfor(LOG_END, 30, since)

    since = len(text())
    for line in VERIFY.strip().splitlines():
        send(line); time.sleep(0.3)
    waitfor(r"UNATT_VERIFY_DONE", 120, since)
    checks = parse_checks(text()[since:]); result["checks"] = checks
    fs_ = parse_block(text()[since:], "FSTAB_BEGIN", "FSTAB_END")
    if fs_: open(f"{out}/fstab.txt", "w").write(fs_ + "\n")
    publish("install finished, checks done")

    send("sync; poweroff")
    for _ in range(60):
        if q.p.poll() is not None: break
        time.sleep(2)
    q.stop()

    # boot the installed disk alone and watch the screen (weak signal)
    boot = {"ok": False, "why": "not run"}
    q = Qemu(["-drive", f"file={disk},if=virtio", "-boot", "c", "-no-reboot", "-serial", f"file:{out}/serial2.log"])
    frames = []; t2 = time.time(); k = 0
    while time.time() - t2 < rwait:
        time.sleep(30); k += 1
        if q.p.poll() is not None:
            boot = {"ok": False, "why": "QEMU exited during the reboot"}; break
        p = q.shot(f"04-reboot-{k:02d}"); frames.append((p, mean(p)))
    if frames:
        late = [m for _, m in frames[-2:]]
        try:
            d = subprocess.run(["compare", "-metric", "RMSE", frames[0][0], frames[-1][0], "null:"], capture_output=True, text=True).stderr
            mm = re.search(r"\(([0-9.eE+-]+)\)", d); diff = float(mm.group(1)) if mm else 0.0
        except Exception: diff = 0.0
        result["reboot"] = {"frames": len(frames), "late_means": late, "first_vs_last_diff": diff}
        if all(m > 0.05 for m in late) and diff > 0.01:
            boot = {"ok": True}
        else:
            boot = {"ok": False, "why": f"late frames dark or unchanged (means {late}, diff {diff})"}
    if boot.get("ok") is False and boot.get("why") == "not run": boot["why"] = "no frames taken"
    result["state"], result["reasons"] = evaluate(rc, checks, boot)
    finish(0 if result["state"] == "PASS" else 1)

if __name__ == "__main__":
    if len(sys.argv) != 3: sys.exit("usage: calamares_unattended_run.py ISO OUTDIR")
    main(sys.argv[1], sys.argv[2])
