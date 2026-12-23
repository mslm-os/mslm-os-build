#!/usr/bin/env python3
"""Seven-app release gate (DRAFT, NOT TESTED on an ISO). Implements docs/app-check-design.md (mslm-os #89).

Usage:  app_check.py ISO OUTDIR
Boots the ISO under QEMU/TCG (same method as ui_tour.py), logs in on the second serial port, then for each of
adhkar prayer qibla quran settings welcome store: closes the previous Firefox, takes a "before" screendump, launches the
app's desktop entry as user muslim, polls the checks, takes an "after" screendump. Then launches two apps together.
Writes OUTDIR/result.json and OUTDIR/result.txt. Exit code 0 only if all seven are PASS and the run is not INVALID.

PASS needs: (1) a Firefox process of that app, (2) the page served with HTTP 200 and the /__mslm.js tag, and
(3) a visible window: the Firefox process line with --profile .../profiles/<app> --name mslm-<app> --class mslm-<app>
is the primary evidence, the screendump is the second signal (not black, mean brightness above 0.05, and different from a
desktop-only baseline captured before any app starts). wmctrl and xdotool are not in the image and are not used. FLAKY = failed once, passed on one retry (never reported as PASS).
Chrome (no tab strip or address bar) is a screenshot note only, as the design says.

Environment: MIN_FREE_MB (default 64: below it the run is INVALID; the live cowspace is 256 MB and a healthy run has
about 221 MB free), WARN_FREE_MB (default 128: below it the run continues with a warning), APP_TIMEOUT (seconds per app, default 120), APPS (comma list, default all seven).

The same file is the guest probe: `app_check.py --guest one ID TIMEOUT` and `--guest pair ID1 ID2`, run inside the VM
as user muslim. It is shipped into the VM over the serial shell. Nothing here changes the installed system.

Do not over-read a green run: the ISO is booted with -kernel and -initrd taken from the ISO, which does not prove that the
ISO boots from its own bootloader (BIOS or UEFI). boot-smoke and the real-hardware checklist cover that.

Evidence: per app before and after PNG, <app>.json (guest log tail, bridge log tail, checks), and per run result.json,
result.txt, serial.log, shell.log, baseline.png. With GITHUB_REPOSITORY, GH_TOKEN and GITHUB_RUN_ID set they are pushed to the
orphan branch results-<run_id> (not an artifact). Retention: keep every run that is not PASS until it is closed and the last
ten PASS runs; PRUNE=dry lists what would go, PRUNE=delete deletes (off by default)."""
import base64, json, os, re, shlex, shutil, socket, subprocess, sys, threading, time, glob

APPS_ALL = ["adhkar", "prayer", "qibla", "quran", "settings", "welcome", "store"]
PORT = 17878
MARK = "APPCHECK_JSON "

# ======================= guest side (runs inside the VM as muslim) =======================
def g_sh(cmd, timeout=20):
    try:
        r = subprocess.run(cmd, capture_output=True, text=True, timeout=timeout)
        return r.returncode, r.stdout, r.stderr
    except Exception as e:
        return 127, "", str(e)

def g_exec_line(app):
    p = f"/usr/share/applications/mslm-{app}.desktop"
    try:
        for l in open(p, encoding="utf8"):
            if l.startswith("Exec="):
                return re.sub(r"\s%[A-Za-z]", "", l[5:].strip())
    except OSError:
        pass
    return None

def g_ps():
    return g_sh(["ps", "-u", str(os.getuid()), "-o", "args="])[1].splitlines()

def g_proc_ok(app, lines):
    # on main the URL is in the Firefox command line; with PR #25 the class/name/profile carries mslm-<app>
    # primary: --profile .../profiles/<app> --name mslm-<app> --class mslm-<app> (PR #25); fallback on main: the module URL
    for l in lines:
        if "firefox" in l and f"profiles/{app}" in l and f"--name mslm-{app}" in l and f"--class mslm-{app}" in l:
            return l[:300]
    for l in lines:
        if "firefox" in l and f"/{app}/index.html" in l:
            return "(URL match only, not the per-app profile) " + l[:280]
    return None

def g_page(app):
    import urllib.request
    try:
        with urllib.request.urlopen(f"http://127.0.0.1:{PORT}/{app}/index.html", timeout=10) as r:
            body = r.read().decode("utf8", "replace")
            return r.status, "/__mslm.js" in body
    except Exception as e:
        return getattr(e, "code", 0), False

def g_kwin_note(app):
    if not shutil.which("busctl"):
        return "busctl not found"
    rc, out, err = g_sh(["busctl", "--user", "call", "org.kde.KWin", "/KWin", "org.kde.KWin", "getWindowInfo", "s", f"mslm-{app}"])
    return f"rc={rc} out={out.strip()[:200]} err={err.strip()[:200]}"

def g_window(app):
    """Returns (True|False|None, method). Always None here: the host decides from the screendump."""
    # No window-list tool is in the image (no wmctrl, no xdotool). The KWin call below is optional and UNVERIFIED: its
    # answer is recorded as a note only and never decides pass or fail. The window verdict stays unknown (None) and the
    # host decides from the screendump.
    return None, "none"

def g_store_probe():
    import urllib.request
    tok = ""
    for d in (os.environ.get("XDG_RUNTIME_DIR", ""), "/tmp"):
        try:
            tok = open(os.path.join(d, "mslm-app.token")).read().strip(); break
        except OSError:
            continue
    res = {}
    # catalog-start and catalog-status are refused (403) by a bridge without muslim-os #31: that is recorded as a note, not a failure
    for args in (["catalog"], ["catalog-start"], ["catalog-status"]):
        t0 = time.time()
        req = urllib.request.Request(f"http://127.0.0.1:{PORT}/__run", data=json.dumps({"cmd": "mslm-store", "args": args}).encode(),
                                     headers={"Content-Type": "application/json", "X-Mslm": tok}, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=300) as r:
                status, body = r.status, r.read().decode("utf8", "replace")
        except Exception as e:
            status, body = getattr(e, "code", 0), (e.read().decode("utf8", "replace") if hasattr(e, "read") else str(e))
        res[" ".join(args)] = {"http": status, "seconds": round(time.time() - t0, 1), "body_head": body[:300]}
        if status == 403 and args[0] != "catalog":
            res[" ".join(args)]["note"] = "403 expected until muslim-os #31 (bridge allowlist) is on the ISO; not a failure"
    return res

def g_launch(app):
    cmd = g_exec_line(app)
    if not cmd:
        return None, None
    os.makedirs("/tmp/appcheck", exist_ok=True)
    lf = open(f"/tmp/appcheck/{app}.log", "w")
    p = subprocess.Popen(shlex.split(cmd), stdin=subprocess.DEVNULL, stdout=lf, stderr=lf, start_new_session=True)
    return cmd, p

def g_close_firefox():
    g_sh(["pkill", "-u", str(os.getuid()), "-f", "firefox"])
    time.sleep(3)

def g_one(app, timeout):
    r = {"app": app, "checks": {}}
    g_close_firefox()
    cmd, p = g_launch(app)
    r["command"] = cmd
    if not cmd:
        r.update(state="FAIL", reason=f"no desktop entry mslm-{app}.desktop")
        return r
    t0 = time.time()
    proc = page = None
    win, wm = None, "none"
    while time.time() - t0 < timeout:
        time.sleep(5)
        proc = g_proc_ok(app, g_ps())
        page = g_page(app)
        win, wm = g_window(app)
        if proc and page[0] == 200 and page[1] and win is not False and (win or wm == "none"):
            break
    r["seconds"] = round(time.time() - t0, 1)
    r["checks"] = {"process": proc, "page_http": page[0] if page else None, "page_has_bridge_tag": page[1] if page else None,
                   "window": win, "window_method": wm}
    ff = [l for l in g_ps() if "firefox" in l]
    r["firefox_cmdline_note"] = ff[0][:300] if ff else None   # chrome check: note only, never a fail
    r["kwin_note"] = g_kwin_note(app)
    if app == "store":
        r["store_probe"] = g_store_probe()
    try: r["log_tail"] = open(f"/tmp/appcheck/{app}.log").read()[-600:]
    except OSError: r["log_tail"] = ""
    try: r["bridge_log_tail"] = open("/tmp/mslm-app.log").read()[-600:]
    except OSError: r["bridge_log_tail"] = ""
    ok = bool(proc) and page and page[0] == 200 and page[1] and win is not False
    r["state"] = "PASS" if ok else "FAIL"
    if not ok:
        r["reason"] = ("no Firefox process for the app; " if not proc else "") + \
                      ("page not served with 200 and the bridge tag; " if not (page and page[0] == 200 and page[1]) else "") + \
                      ("window tool says no window; " if win is False else "")
    r["needs_screendump_for_window"] = (win is None)
    return r

def g_pair(a, b, wait=30):
    g_close_firefox()
    for app in (a, b):
        g_launch(app)
        time.sleep(3)
    time.sleep(wait)
    lines = g_ps()
    ra, rb = g_proc_ok(a, lines), g_proc_ok(b, lines)
    return {"pair": [a, b], "both_running": bool(ra and rb), "first": ra, "second": rb,
            "state": "PASS" if (ra and rb) else "FAIL"}

def g_space():
    out = {}
    for path in ("/", "/tmp"):
        st = os.statvfs(path)
        out[path] = {"free_mb": st.f_bavail * st.f_frsize // 1048576}
    return out

def guest_main(a):
    if a[0] == "space": r = g_space()
    elif a[0] == "one": r = g_one(a[1], int(a[2]))
    elif a[0] == "pair": r = g_pair(a[1], a[2])
    else: sys.exit(2)
    print(MARK + json.dumps(r, ensure_ascii=False), flush=True)
    print("APPCHECK_END", flush=True)

# ======================= host side (QEMU driver) =======================
def host_main(iso, out):
    os.makedirs(out, exist_ok=True)
    S, SH, Q, SOCK = f"{out}/serial.log", f"{out}/shell.log", "/tmp/qmp-appcheck.sock", "/tmp/ttyS1-appcheck.sock"
    apps = [x for x in os.environ.get("APPS", ",".join(APPS_ALL)).split(",") if x]
    timeout = int(os.environ.get("APP_TIMEOUT", "120"))
    min_free = int(os.environ.get("MIN_FREE_MB", "64")); warn_free = int(os.environ.get("WARN_FREE_MB", "128"))
    log = lambda m: print(m, flush=True)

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
            s.cmd({"execute": "screendump", "arguments": {"filename": path, "format": "png"}})
            return path
        def mouse(s):
            s.cmd({"execute": "input-send-event", "arguments": {"events": [
                {"type": "rel", "data": {"axis": "x", "value": 12}}, {"type": "rel", "data": {"axis": "y", "value": 7}}]}})
        def stop(s):
            if s.p.poll() is None: s.p.terminate(); time.sleep(2)

    def mean(path):
        try: return float(subprocess.run(["identify", "-format", "%[fx:mean]", path], capture_output=True, text=True).stdout or 0)
        except Exception: return 0.0
    def differs(a, b):
        # RMSE between two frames, normalised 0..1; compare prints "raw (normalised)" on stderr
        try:
            e = subprocess.run(["compare", "-metric", "RMSE", a, b, "null:"], capture_output=True, text=True).stderr
            m = re.search(r"\(([0-9.eE+-]+)\)", e)
            return float(m.group(1)) if m else 0.0
        except Exception: return 0.0

    subprocess.run(["xorriso", "-osirrox", "on", "-indev", iso, "-extract", "/arch/boot/x86_64", "/tmp/boot"],
                   check=True, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    kernel = glob.glob("/tmp/boot/vmlinuz-*")[0]; initrd = sorted(glob.glob("/tmp/boot/initramfs-*.img"))[0]
    cmdline = ("archisobasedir=arch archisodevice=/dev/sr0 console=tty0 console=ttyS0,115200 splash "
               "systemd.show_status=1 loglevel=6 systemd.wants=serial-getty@ttyS1.service")
    if os.path.exists(SOCK): os.remove(SOCK)
    q = Qemu(["-cdrom", iso, "-kernel", kernel, "-initrd", initrd, "-append", cmdline, "-no-reboot",
              "-serial", f"file:{S}", "-serial", f"unix:{SOCK},server,nowait"])
    result = {"iso": os.path.basename(iso), "apps": {}, "state": "INVALID", "notes": []}

    REPO, TOK, RID = os.environ.get("GITHUB_REPOSITORY"), os.environ.get("GH_TOKEN"), os.environ.get("GITHUB_RUN_ID", "x")
    BR, repo_dir = f"results-{RID}", "/tmp/appcheckrepo"
    def publish(note):
        # orphan branch results-<run_id>, not an artifact (artifact quota is used up)
        if not (REPO and TOK): return
        try:
            if not os.path.exists(repo_dir):
                subprocess.run(["git", "clone", "-q", "--depth", "1", f"https://x-access-token:{TOK}@github.com/{REPO}", repo_dir], check=True)
                subprocess.run(["git", "-C", repo_dir, "checkout", "-q", "--orphan", BR], check=True)
                subprocess.run(["git", "-C", repo_dir, "rm", "-rfq", "."], check=False)
                subprocess.run(["git", "-C", repo_dir, "config", "user.email", "ci@example.com"]); subprocess.run(["git", "-C", repo_dir, "config", "user.name", "ci"])
            for g in ("png", "json", "txt", "log"):
                for fn in glob.glob(f"{out}/*.{g}"): shutil.copy(fn, repo_dir)
            subprocess.run(["git", "-C", repo_dir, "add", "-A"], check=True)
            subprocess.run(["git", "-C", repo_dir, "commit", "-qm", note], check=False)
            subprocess.run(["git", "-C", repo_dir, "push", "-q", "-f", "origin", BR], check=True)
            log(f"published: {note}")
        except Exception as e:
            log(f"publish failed: {e}")
    def prune():
        # keep every non-PASS run and the ten newest PASS runs; dry run unless PRUNE=delete
        mode = os.environ.get("PRUNE")
        if not (mode and REPO and TOK): return
        import urllib.request
        def api(path, method="GET"):
            rq = urllib.request.Request("https://api.github.com/repos/" + REPO + path, method=method, headers={"Authorization": "Bearer " + TOK})
            with urllib.request.urlopen(rq, timeout=30) as r:
                b = r.read(); return json.loads(b) if b else {}
        try:
            refs = [x["ref"][len("refs/heads/"):] for x in api("/git/matching-refs/heads/results-")]
            passes = []
            for b in refs:
                if b == BR: continue
                try: j = json.loads(base64.b64decode(api(f"/contents/result.json?ref={b}")["content"]))
                except Exception: continue          # unreadable: keep it
                if j.get("state") == "PASS":
                    passes.append((j.get("finished", ""), b))
            passes.sort(reverse=True)
            for _, b in passes[10:]:
                log(("deleting " if mode == "delete" else "would delete ") + b)
                if mode == "delete": api(f"/git/refs/heads/{b}", "DELETE")
        except Exception as e:
            log(f"prune failed: {e}")
    def finish(code):
        result["notes"].append("Booted with -kernel/-initrd from the ISO: this does not prove the ISO boots from its own bootloader. Do not over-read a green run.")
        result["finished"] = time.strftime("%Y-%m-%d %H:%M:%S")
        json.dump(result, open(f"{out}/result.json", "w"), indent=1, ensure_ascii=False)
        lines = [f"app-check {result['iso']}: {result['state']}"] + result["notes"]
        for k, v in result["apps"].items():
            lines.append(f"{k}: {v['state']} {v.get('reason', '')}".rstrip())
        if "pair" in result: lines.append(f"pair: {result['pair']['state']}")
        open(f"{out}/result.txt", "w").write("\n".join(lines) + "\n")
        log("\n".join(lines)); publish("final result " + result["state"]); prune(); q.stop(); sys.exit(code)

    PASSM = re.compile(r"Started .*Simple Desktop Display Manager|Reached target .*Graphical Interface")
    FAILM = re.compile(r"Kernel panic|emergency mode|Cannot open root device|unable to find a medium")
    rd = lambda: open(S, errors="replace").read() if os.path.exists(S) else ""
    t0 = time.time(); marker = None
    while time.time() - t0 < 3600:
        time.sleep(15)
        m = PASSM.search(rd())
        if m: marker = m.group(0); break
        if FAILM.search(rd()) or q.p.poll() is not None:
            result["notes"].append("boot failed before the graphical marker"); finish(1)
    if not marker:
        result["notes"].append("no graphical marker within 3600 s"); finish(1)
    log(f"marker at t+{int(time.time() - t0)}s")

    buf = []
    sh = socket.socket(socket.AF_UNIX)
    for _ in range(30):
        try: sh.connect(SOCK); break
        except OSError: time.sleep(2)
    def reader():
        while True:
            try: d = sh.recv(4096)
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
            time.sleep(1)
        return False

    shell_ok = False
    send("")
    for i in range(12):
        q.mouse(); time.sleep(30)
        send("root"); time.sleep(3); send(""); time.sleep(3); send("echo SHELL_$((20+22))_OK")
        if waitfor(r"SHELL_42_OK\r?\n", 20): shell_ok = True; break
    if not shell_ok:
        result["notes"].append("serial shell login failed"); finish(1)
    send("export TERM=dumb")
    # wait for the muslim session (the desktop) before launching anything
    for _ in range(40):
        send("[ -S /run/user/1000/bus ] && echo SESSION_$((40+2))_UP || echo SESSION_$((40+2))_DOWN")
        time.sleep(6)
        if "SESSION_42_UP" in text(): break
        time.sleep(15)

    # ship this file into the VM and run the probe as muslim with the environment the design lists
    src = base64.b64encode(open(os.path.abspath(__file__), "rb").read()).decode()
    send("rm -f /tmp/app_check.b64; : > /tmp/app_check.b64")
    for i in range(0, len(src), 500):
        send(f"echo '{src[i:i + 500]}' >> /tmp/app_check.b64"); time.sleep(0.15)
    send("base64 -d /tmp/app_check.b64 > /tmp/app_check.py && chmod 755 /tmp/app_check.py && echo SHIPPED_$((40+2))")
    if not waitfor(r"SHIPPED_42", 60):
        result["notes"].append("could not ship the probe into the VM"); finish(1)
    ENV = ("runuser -u muslim -- env HOME=/home/muslim XDG_RUNTIME_DIR=/run/user/1000 "
           "WAYLAND_DISPLAY=$(basename $(ls /run/user/1000/wayland-? 2>/dev/null | head -1)) DISPLAY=:0 "
           "DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/1000/bus QT_QPA_PLATFORM=wayland ")
    def guest(args, wait):
        since = len(text()); end = "APPCHECK_END"
        send(f"{ENV}python3 /tmp/app_check.py --guest {args}; echo")
        if not waitfor(end, wait, since):
            return None
        m = re.search(re.escape(MARK) + r"(\{.*\})", text()[since:])
        return json.loads(m.group(1)) if m else None

    sp = guest("space", 90)
    result["space"] = sp
    if sp:
        low = min(v["free_mb"] for v in sp.values())
        result["free_mb_min"] = low
        if low < min_free:
            result["notes"].append(f"free space {low} MB is under MIN_FREE_MB={min_free}: run INVALID"); finish(2)
        if low < warn_free:
            result["notes"].append(f"WARNING: free space {low} MB is under WARN_FREE_MB={warn_free}")
    else:
        result["notes"].append("free space could not be read")
    # desktop-only baseline: no app has started yet, so any later frame can be compared with the bare desktop
    guest("space", 30)
    q.mouse(); time.sleep(3)
    baseline = q.shot("baseline"); result["baseline_mean"] = round(mean(baseline), 3)
    if result["baseline_mean"] <= 0.05:
        result["notes"].append("baseline frame is dark (mean <= 0.05): the screendump signal is weak")

    def run_app(app, tag):
        before = q.shot(f"{app}-{tag}-before")
        r = guest(f"one {app} {timeout}", timeout + 240)
        after = q.shot(f"{app}-{tag}-after")
        if r is None:
            return {"state": "FAIL", "reason": "no answer from the guest probe (serial shell stuck or the probe crashed)"}
        r["screens"] = {"before": os.path.basename(before), "after": os.path.basename(after), "baseline": "baseline.png",
                        "after_mean": round(mean(after), 3), "diff_vs_baseline": round(differs(baseline, after), 4),
                        "diff_vs_before": round(differs(before, after), 4)}
        if r.get("needs_screendump_for_window"):
            shot_ok = r["screens"]["after_mean"] > 0.05 and r["screens"]["diff_vs_baseline"] > 0.01
            r["checks"]["window"] = "screendump:" + ("changed" if shot_ok else "unchanged or black")
            if r["state"] == "PASS" and not shot_ok:
                r["state"], r["reason"] = "FAIL", "the screendump is dark or not different from the desktop-only baseline"
        return r

    for app in apps:
        r = run_app(app, "try1")
        if r["state"] == "FAIL":
            r1 = r
            r = run_app(app, "try2")
            if r["state"] == "PASS":
                r["state"] = "FLAKY"; r["reason"] = "failed once, passed on retry; first failure: " + str(r1.get("reason", ""))
            else:
                r["first_try"] = r1
        result["apps"][app] = r
        json.dump(r, open(f"{out}/{app}.json", "w"), indent=1, ensure_ascii=False)
        log(f"{app}: {r['state']}")
        publish("after " + app)
    if len(apps) >= 2:
        pr = guest(f"pair {apps[0]} {apps[1]}", 240)
        result["pair"] = pr or {"state": "FAIL", "reason": "no answer from the guest probe"}
        q.shot("pair-after")
    ok = len(result["apps"]) == 7 and all(v["state"] == "PASS" for v in result["apps"].values()) and result.get("pair", {}).get("state") == "PASS"
    result["state"] = "PASS" if ok else "FAIL"
    if len(apps) != 7: result["notes"].append("APPS was set: fewer than seven apps ran, so this is never PASS for release")
    finish(0 if ok else 1)

if __name__ == "__main__":
    if len(sys.argv) > 2 and sys.argv[1] == "--guest":
        guest_main(sys.argv[2:])
    elif len(sys.argv) == 3:
        host_main(sys.argv[1], sys.argv[2])
    else:
        sys.exit("usage: app_check.py ISO OUTDIR")
