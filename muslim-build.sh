#!/usr/bin/env bash
set -euo pipefail
pacman -Sy --noconfirm archiso unzip curl imagemagick
rm -rf profile work out fr
cp -r /usr/share/archiso/configs/releng profile
A=profile/airootfs
T=$A/usr/share/plymouth/themes/muslim
S=$A/usr/share/muslim
mkdir -p $T $S $A/etc/plymouth $A/etc/sddm.conf.d $A/etc/systemd/system $A/etc/xdg/autostart $A/usr/local/bin $A/usr/share/applications $A/home/muslim/Desktop

# chaotic-aur (for calamares, which is not in the official repos)
pacman-key --init >/dev/null 2>&1 || true
if pacman-key --recv-key 3056513887B78AEB --keyserver keyserver.ubuntu.com && pacman-key --lsign-key 3056513887B78AEB \
 && pacman -U --noconfirm 'https://cdn-mirror.chaotic.cx/chaotic-aur/chaotic-keyring.pkg.tar.zst' 'https://cdn-mirror.chaotic.cx/chaotic-aur/chaotic-mirrorlist.pkg.tar.zst'; then
  for pc in /etc/pacman.conf profile/pacman.conf; do
    printf '\n[chaotic-aur]\nInclude = /etc/pacman.d/chaotic-mirrorlist\n' >> $pc
  done
  pacman -Sy --noconfirm
  echo "CHAOTIC ok"
  pacman -Slq 2>/dev/null | grep -i calamares || echo 'NO calamares in any repo'
else echo "CHAOTIC FAILED"; fi

# ---- build calamares from AUR (not in any repo we can use)
pacman -S --noconfirm --needed base-devel git sudo >/dev/null 2>&1 || true
id builder >/dev/null 2>&1 || useradd -m builder
echo 'builder ALL=(ALL) NOPASSWD: ALL' > /etc/sudoers.d/builder
CALA_OK=0
if sudo -u builder bash -c 'cd ~ && rm -rf calamares && git clone --depth 1 https://aur.archlinux.org/calamares.git && cd calamares && makepkg -s --noconfirm --skippgpcheck' > calamares-build.log 2>&1; then
  mkdir -p /tmp/localrepo; cp /home/builder/calamares/calamares-[0-9]*.pkg.tar.zst /tmp/localrepo/
  (cd /tmp/localrepo && repo-add mslm-local.db.tar.gz *.pkg.tar.zst) || true
  ls -l /tmp/localrepo
  printf '\n[mslm-local]\nSigLevel = Optional TrustAll\nServer = file:///tmp/localrepo\n' >> profile/pacman.conf
  printf '\n[mslm-local]\nSigLevel = Optional TrustAll\nServer = file:///tmp/localrepo\n' >> /etc/pacman.conf
  pacman -Sy --noconfirm >/dev/null 2>&1
  CALA_OK=1; echo "CALAMARES BUILT OK"
else tail -40 calamares-build.log; echo "CALAMARES BUILD FAILED"; fi

# ---- mslm-os credential: MSLM_REPO_TOKEN is either a read-only deploy key on mslm-os (SSH, preferred) or a
# fine-grained PAT for mslm-os (HTTPS). A workflow's own GITHUB_TOKEN cannot read another private repo, so the
# credential has to live in this repo's secrets. Nothing here needs access to anything but mslm-os.
MSLM_KEY=/tmp/mslm-deploy-key
mslm_os_url() {
  MSLM_URL="https://github.com/abdalhadymahmoud9-crypto/mslm-os.git"
  case "${MSLM_REPO_TOKEN:-}" in
    "") ;;
    -----BEGIN*)
      pacman -S --noconfirm --needed openssh >/dev/null 2>&1 || true
      printf '%s\n' "$MSLM_REPO_TOKEN" > "$MSLM_KEY"
      chmod 600 "$MSLM_KEY"
      export GIT_SSH_COMMAND="ssh -i $MSLM_KEY -o IdentitiesOnly=yes -o StrictHostKeyChecking=accept-new -o UserKnownHostsFile=/tmp/mslm-known-hosts"
      MSLM_URL="git@github.com:abdalhadymahmoud9-crypto/mslm-os.git" ;;
    *) MSLM_URL="https://x-access-token:${MSLM_REPO_TOKEN}@github.com/abdalhadymahmoud9-crypto/mslm-os.git" ;;
  esac
}

# ---- mslm-os packages: build every system/*/PKGBUILD and install them in the live image through the local repo
# (same route as calamares above). Every package that has a PKGBUILD must build: a broken one stops the build on purpose.
# Same pinned commit as the modules copy further down. Bump it on purpose, not by drift (a newer commit brings newer PKGBUILDs).
MSLM_COMMIT=78e8c4e79c1f68d77ee8603f49560c99b57aa3aa
PKG_SRC=/tmp/mslm-pkg-src
rm -rf "$PKG_SRC"
mslm_os_url
PKG_URL="$MSLM_URL"
command -v makepkg >/dev/null || { echo "MSLM PACKAGES FAILED: makepkg is not installed (base-devel)"; exit 1; }
id builder >/dev/null 2>&1 || { echo "MSLM PACKAGES FAILED: user builder is missing"; exit 1; }
if ! { GIT_TERMINAL_PROMPT=0 git clone --quiet --no-checkout "$PKG_URL" "$PKG_SRC" && git -C "$PKG_SRC" checkout --quiet "$MSLM_COMMIT" && [ "$(git -C "$PKG_SRC" rev-parse HEAD)" = "$MSLM_COMMIT" ]; } >/tmp/mslm-pkg-clone.log 2>&1; then
  tail -n 5 /tmp/mslm-pkg-clone.log
  echo "MSLM PACKAGES FAILED: cannot clone mslm-os @ $MSLM_COMMIT (private repo: needs MSLM_REPO_TOKEN)"; exit 1
fi
MSLM_PKG_HEAD=$(git -C "$PKG_SRC" rev-parse HEAD)   # read it before .git goes away
rm -rf "$PKG_SRC/.git"   # the credential sits in .git/config
echo "MSLM PACKAGES: mslm-os @ $MSLM_PKG_HEAD"
chown -R builder "$PKG_SRC"
mkdir -p /tmp/localrepo
MSLM_PKGS=""
for d in "$PKG_SRC"/system/*/; do
  n=$(basename "$d")
  [ -f "$d/PKGBUILD" ] || { echo "MSLM pkg: skipping system/$n (no PKGBUILD)"; continue; }
  echo "MSLM pkg: building system/$n"
  if ! sudo -u builder bash -c 'cd "$1" && makepkg -s -f --noconfirm --skippgpcheck' _ "$d" > "mslm-pkg-$n.log" 2>&1; then
    tail -n 60 "mslm-pkg-$n.log"; echo "MSLM PACKAGE BUILD FAILED: system/$n"; exit 1
  fi
  ls "$d"*.pkg.tar.zst >/dev/null 2>&1 || { echo "MSLM PACKAGE BUILD FAILED: system/$n made no package"; exit 1; }
  cp "$d"*.pkg.tar.zst /tmp/localrepo/
  MSLM_PKGS="$MSLM_PKGS $(sudo -u builder bash -c 'cd "$1" && source ./PKGBUILD && echo "${pkgname[@]}"' _ "$d")"
done
if [ -n "${MSLM_PKGS// /}" ]; then
  (cd /tmp/localrepo && repo-add mslm-local.db.tar.gz *.pkg.tar.zst) || { echo "MSLM PACKAGES FAILED: repo-add"; exit 1; }
  for pc in /etc/pacman.conf profile/pacman.conf; do
    grep -q '^\[mslm-local\]' "$pc" || printf '\n[mslm-local]\nSigLevel = Optional TrustAll\nServer = file:///tmp/localrepo\n' >> "$pc"
  done
  pacman -Sy --noconfirm >/dev/null 2>&1
  for p in $MSLM_PKGS; do
    pacman -Si "mslm-local/$p" >/dev/null 2>&1 || { echo "MSLM PACKAGES FAILED: $p is not in the local repo"; exit 1; }
    echo "$p" >> profile/packages.x86_64; echo "MSLM pkg: $p added to the image"
  done
fi
rm -rf "$PKG_SRC"

# packages: keep only ones that exist in the repos
: > pk.txt
for p in $(grep -hv "^#" *packages.extra | grep -v ollama) plasma-x11-session xorg-server xf86-video-vesa plasma-desktop sddm kvantum qt6-svg ttf-dejavu breeze-gtk imagemagick $(pacman -Slq mslm-local 2>/dev/null | grep -x calamares | head -1) ckbcomp squashfs-tools mesa-utils zram-generator earlyoom btrfs-progs snapper snap-pac brightnessctl power-profiles-daemon espeak-ng spectacle wmctrl xdotool pacman-contrib libnotify noto-fonts ttf-scheherazade-new wine vulkan-radeon vulkan-intel intel-media-driver; do
  if pacman -Si "$p" >/dev/null 2>&1; then echo "$p" >> pk.txt; else echo "DROPPED $p"; echo "$p" >> dropped.txt; fi
done
sort -u pk.txt >> profile/packages.x86_64
mkdir -p profile/airootfs/usr/share/mslm; touch dropped.txt; cp dropped.txt profile/airootfs/usr/share/mslm/dropped-packages.txt
# lean the live image: drop the stock rescue/server tools and heavy firmware so the ISO fits the runner disk and stays light
for x in clonezilla partimage partclone fsarchiver ddrescue testdisk nmap tcpdump irssi lynx lftp mc screen tmux vim cloud-init hyperv open-vm-tools virtualbox-guest-utils-nox openconnect vpnc openvpn pptpclient wvdial xl2tpd ppp bcachefs-tools jfsutils nilfs-utils udftools open-iscsi nfs-utils dmraid darkhttpd bind ldns sequoia-sq openpgp-card-tools tpm2-tools tpm2-tss sg3_utils sdparm smartmontools lsscsi mmc-utils man-db man-pages archinstall wine-gecko wine-mono linux-firmware linux-firmware-marvell reflector irssi usb_modeswitch usbmuxd gpart b43-fwcutter espeakup brltty rxvt-unicode-terminfo; do
  sed -i "/^${x}\$/d" profile/packages.x86_64
done
printf '%s\n' linux-firmware-intel linux-firmware-amdgpu linux-firmware-radeon linux-firmware-amd linux-firmware-realtek linux-firmware-atheros linux-firmware-broadcom linux-firmware-mediatek linux-firmware-whence >> profile/packages.x86_64
sort -u -o profile/packages.x86_64 profile/packages.x86_64
wc -l profile/packages.x86_64

# plymouth intro
unzip -qo *door_frames.zip -d fr
find fr -name '*.png' -exec cp {} $T/ \;
printf '[Plymouth Theme]\nName=Muslim\nModuleName=script\n[script]\nImageDir=/usr/share/plymouth/themes/muslim\nScriptFile=/usr/share/plymouth/themes/muslim/muslim.script\n' > $T/muslim.plymouth
cat > $T/muslim.script <<'EOF'
Window.SetBackgroundTopColor(0.04,0.05,0.08);
Window.SetBackgroundBottomColor(0.04,0.05,0.08);
fun pad(i) { if (i < 10) return "00" + i; if (i < 100) return "0" + i; return "" + i; }
for (i = 0; i < 60; i++) frame[i] = Image("door-" + pad(i) + ".png");
sprite = Sprite();
sprite.SetX(Window.GetWidth()/2 - frame[0].GetWidth()/2);
sprite.SetY(Window.GetHeight()/2 - frame[0].GetHeight()/2);
n = 0;
fun refresh() { k = Math.Int(n / 4); if (k > 59) k = 59; sprite.SetImage(frame[k]); n++; }
Plymouth.SetRefreshFunction(refresh);
EOF
printf '[Daemon]\nTheme=muslim\nShowDelay=0\n' > $A/etc/plymouth/plymouthd.conf
sed -i 's/ udev / udev plymouth /' $A/etc/mkinitcpio.conf.d/archiso.conf
grep HOOKS $A/etc/mkinitcpio.conf.d/archiso.conf

# boot menu: branding, splash
for f in $(grep -rlE 'Arch Linux|archisosearchuuid' profile/syslinux profile/grub profile/efiboot 2>/dev/null); do
  sed -i 's/Arch Linux install medium/MSLM OS/g; s/Arch Linux/MSLM OS/g; s/archisosearchuuid=%ARCHISO_UUID%/archisosearchuuid=%ARCHISO_UUID% quiet splash cow_spacesize=2G/g' "$f"
done
sed -i 's/^TIMEOUT .*/TIMEOUT 30/' profile/syslinux/*.cfg || true
sed -i 's/^iso_name=.*/iso_name="mslm-os"/;s/^iso_application=.*/iso_application="MSLM OS Live"/;s/^iso_publisher=.*/iso_publisher="MSLM OS"/' profile/profiledef.sh
# squashfs compression: xz instead of zstd. GitHub caps a release asset at 2 GiB and the ISO came out at
# 2,229,387,264 bytes (78 MiB over), so the publish step failed with HTTP 422 Validation Failed even though the
# image built fine. xz with the x86 BCJ filter takes roughly a fifth off the squashfs, putting the image near
# 1.7 GB: real margin under the cap with no packages dropped. Cost is slower first-access decompression.
sed -i "s/^airootfs_image_tool_options=.*/airootfs_image_tool_options=('-comp' 'xz' '-Xbcj' 'x86' '-b' '1M')/" profile/profiledef.sh

# user, login, desktop session
echo 'muslim:x:1000:1000::/home/muslim:/bin/bash' >> $A/etc/passwd
echo 'muslim:x:1000:' >> $A/etc/group
echo 'muslim::14871::::::' >> $A/etc/shadow
echo 'muslim:!::' >> $A/etc/gshadow
sed -i 's|^file_permissions=(|file_permissions=(\n  ["/home/muslim"]="1000:1000:755"\n  ["/home/muslim/Desktop"]="1000:1000:755"\n  ["/usr/local/bin/muslim-first-run"]="0:0:755"|' profile/profiledef.sh
printf '[Autologin]\nUser=muslim\nSession=plasma\nRelogin=false\n' > $A/etc/sddm.conf.d/autologin.conf
ln -sf /usr/lib/systemd/system/sddm.service $A/etc/systemd/system/display-manager.service
[ -f post_install_check.sh ] && install -Dm755 post_install_check.sh $A/usr/local/bin/mslm-post-install-check
sed -i 's|^file_permissions=(|file_permissions=(\n  ["/usr/local/bin/mslm-post-install-check"]="0:0:755"|' profile/profiledef.sh
ln -sf /usr/lib/systemd/system/graphical.target $A/etc/systemd/system/default.target

# look: wallpaper, first-run setup
# wallpapers by Azure-Wrath0. The shipped default is the theme pack's black wallpaper, which is
# copied over $S/wallpaper.jpg in the themes section further down. The Green and Gold copy below is
# kept as a source image only, it is not what boots as the default.
cp mslm-wallpaper-greengold.jpg $S/wallpaper-greengold.jpg
cp mslm-wallpaper-violet.jpg $S/wallpaper-violet.jpg
cp $S/wallpaper-greengold.jpg $S/wallpaper.jpg
cat > $A/usr/local/bin/muslim-first-run <<'EOF'
#!/bin/bash
# single instance: the autostart entry can fire twice, or the user can start it by hand, and a second copy would
# repeat the theme loop and open a second survey window. The lock lives in the session runtime dir (/run itself is
# root-only and this script runs as the live user), so it is per login and it is released when this script exits.
exec 8>"${XDG_RUNTIME_DIR:-/tmp}/mslm-first-run.lock"
flock -n 8 || exit 0
for i in $(seq 1 60); do pgrep -x plasmashell >/dev/null && break; sleep 1; done
sleep 6
for t in 1 2 3; do
  if command -v mslm-theme >/dev/null 2>&1; then mslm-theme apply "$(mslm-theme current)" >/dev/null 2>&1; else plasma-apply-colorscheme BreezeDark >/dev/null 2>&1; plasma-apply-wallpaperimage /usr/share/muslim/wallpaper.jpg >/dev/null 2>&1; fi
  sleep 4
done
if [ ! -f "$HOME/.muslim-done" ]; then
  touch "$HOME/.muslim-done"
  # the survey hands over to http://127.0.0.1:17878/rafiq/index.html, so the module server starts first
  /usr/bin/mslm-app --serve rafiq >/dev/null 2>&1 &
  firefox --new-window file:///usr/share/muslim/survey.html >/dev/null 2>&1 &
fi
EOF
printf '[Desktop Entry]\nType=Application\nName=Muslim first run\nExec=/usr/local/bin/muslim-first-run\nX-KDE-autostart-after=panel\n' > $A/etc/xdg/autostart/muslim-first-run.desktop

# Rafiq and survey. The rafiq page ships from rafiq/ in this repo (copied into $M/modules below and served by
# mslm-app like the store), so nothing is downloaded at build time. The Gemini-mode patch below is applied to
# that module file instead of to a downloaded copy.
# Rafiq: optional Gemini mode (user pastes own free key with /key, kept in the browser on this PC only; offline keyword fallback)
cat > /tmp/rafiq_patch.py <<'MSLMRAFIQEOF'
import sys
p=sys.argv[1]; s=open(p,encoding='utf-8').read()
old="""const ask=q=>{add(q,1);const d=el('<div class="dots"><i></i><i></i><i></i></div>');M.append(d);setTimeout(()=>{d.remove();add(reply(q))},700)};"""
assert s.count(old)==1, 'ask() not found'
new = r"""const LS=window.localStorage,SYS='أنت رفيق، المساعد الذكي داخل نظام MSLM OS. رد بالعربية المصرية البسيطة وبشكل قصير ومفيد. ساعد في الدراسة والبرمجة واستخدام الجهاز. في الأمور الدينية لا تفتي، انصح بسؤال أهل العلم. لا تطلب بيانات شخصية.',H=[];
const gem=async q=>{const k=LS.getItem('rafiq.key'),m=LS.getItem('rafiq.model')||'gemini-3.5-flash-lite',B=LS.getItem('rafiq.base')||'https://generativelanguage.googleapis.com';
 H.push({role:'user',parts:[{text:q}]});if(H.length>12)H.splice(0,H.length-12);
 const r=await fetch(B+'/v1beta/models/'+encodeURIComponent(m)+':generateContent',{method:'POST',headers:{'Content-Type':'application/json','x-goog-api-key':k},body:JSON.stringify({systemInstruction:{parts:[{text:SYS}]},contents:H})});
 if(!r.ok){H.pop();throw new Error('HTTP '+r.status)}
 const j=await r.json();const t=(((j.candidates||[])[0]||{}).content||{}).parts;const a=t&&t.map(x=>x.text||'').join('').trim();if(!a){H.pop();throw new Error('empty')}
 H.push({role:'model',parts:[{text:a}]});return a};
const ask=q=>{add(q,1);
 const c=q.match(/^\/(key|مفتاح|model|موديل|off|ايقاف)\s*(.*)$/i);
 if(c){const w=c[1].toLowerCase(),v=c[2].trim();
  if(w==='key'||w==='مفتاح'){if(v){LS.setItem('rafiq.key',v);add('تم حفظ المفتاح على جهازك بس. أسئلتك هتتبعت لجوجل (Gemini) لما يكون في نت. مش بيتحفظ في النظام ولا في أي ملف مشترك. لمسحه اكتب /off')}else add('اكتب /key ثم المفتاح من Google AI Studio. المفتاح مجاني ومش بيتكتب في النظام.')}
  else if(w==='model'||w==='موديل'){if(v){LS.setItem('rafiq.model',v);add('اتغير الموديل إلى '+v)}else add('الموديل الحالي: '+(LS.getItem('rafiq.model')||'gemini-3.5-flash-lite'))}
  else{LS.removeItem('rafiq.key');H.length=0;add('اتمسح المفتاح. رجعت للردود البسيطة بدون نت.')}
  return}
 const d=el('<div class="dots"><i></i><i></i><i></i></div>');M.append(d);
 const kw=()=>{d.remove();add(reply(q))};
 if(!LS.getItem('rafiq.key')||navigator.onLine===false){setTimeout(kw,700);return}
 gem(q).then(a=>{d.remove();add(a)}).catch(e=>{d.remove();add('مقدرتش أوصل لجوجل ('+e.message+'). دي إجابة بسيطة بدون نت:');add(reply(q))})};"""
s=s.replace(old,new)
open(p,'w',encoding='utf-8').write(s)
MSLMRAFIQEOF
cat > $S/survey.html <<'EOF'
<!doctype html><html lang="ar" dir="rtl"><meta charset="utf-8"><title>أهلا بك في MSLM OS</title>
<body style="margin:0;min-height:100vh;display:flex;align-items:center;justify-content:center;font-family:sans-serif;color:#fff;background:linear-gradient(135deg,#0b2a20,#07130f)">
<form style="width:min(420px,92vw);padding:24px;border-radius:22px;background:rgba(255,255,255,.12);border:1px solid #fff4" onsubmit="localStorage.muslim=JSON.stringify({n:n.value,g:g.value,t:t.value});location='http://127.0.0.1:17878/rafiq/index.html';return false">
<h1 style="margin:0 0 6px;text-align:center">أهلا بك</h1><h2>السلام عليكم، أنا رفيق</h2><p>خمس ثواني نعرفك:</p>
<p>اسمك<br><input id="n" required style="width:100%;padding:8px"></p>
<p>السنة<br><select id="g" style="width:100%;padding:8px"><option>أولى ثانوي</option><option>تانية ثانوي</option><option>تالتة ثانوي</option><option>جامعة</option><option>غير ذلك</option></select></p>
<p>اهتمامك<br><select id="t" style="width:100%;padding:8px"><option>مذاكرة</option><option>برمجة</option><option>قرآن وأذكار</option><option>استخدام عادي</option></select></p>
<button style="width:100%;padding:10px;border:0;border-radius:12px;background:#d4a24c;color:#1a1306;font-size:16px">ابدأ</button></form></body></html>
EOF
# Rafiq icon: the ر mark on a cream tile, rasterized from rafiq.svg at the sizes Plasma asks for
convert -background none rafiq.svg -resize 1024x1024 /tmp/rafiq-1024.png
for s in 32 48 64 128 256; do
  mkdir -p $A/usr/share/icons/hicolor/${s}x${s}/apps
  convert /tmp/rafiq-1024.png -resize ${s}x${s} $A/usr/share/icons/hicolor/${s}x${s}/apps/rafiq.png
done
mkdir -p $A/usr/share/icons/hicolor/scalable/apps
cp rafiq.svg $A/usr/share/icons/hicolor/scalable/apps/rafiq.svg
# ---- app-window look for the browser modules (رفيق, the store, the rest)
# Firefox 161 ignores --app, so a module otherwise opens as a normal window with a tab strip and an address bar.
# Each module gets its own profile copied from a read-only template on first launch: --no-remote makes each launch a
# separate process, so two modules can be open at once, and userChrome.css collapses the browser chrome inside the
# window. The template stays read-only; a module's own copy lives under ~/.local/share/mslm/profiles/MODULE.
mkdir -p $A/usr/share/mslm/firefox-profile/chrome
cat > $A/usr/share/mslm/firefox-profile/user.js <<'EOF'
// MSLM OS app-window profile (template). Tested on the image's Firefox 161.0.1.
user_pref("toolkit.legacyUserProfileCustomizations.stylesheets", true);
user_pref("browser.toolbars.bookmarks.visibility", "never");
user_pref("browser.shell.checkDefaultBrowser", false);
user_pref("browser.startup.homepage_override.mstone", "ignore");
user_pref("browser.startup.page", 0);
user_pref("browser.aboutwelcome.enabled", false);
user_pref("browser.tabs.warnOnClose", false);
user_pref("browser.sessionstore.resume_from_crash", false);
user_pref("browser.sessionstore.max_resumed_crashes", 0);
user_pref("browser.sidebar.revamp", false);
user_pref("sidebar.revamp", false);
user_pref("browser.vertical-tabs.enabled", false);
user_pref("browser.tabs.inTitlebar", 0);
user_pref("datareporting.policy.dataSubmissionEnabled", false);
user_pref("datareporting.healthreport.uploadEnabled", false);
user_pref("toolkit.telemetry.enabled", false);
user_pref("browser.newtabpage.enabled", false);
user_pref("extensions.pocket.enabled", false);
user_pref("browser.urlbar.suggest.searches", false);
// keep links that open a new window/tab inside a window with the same chrome
user_pref("browser.link.open_newwindow", 3);
user_pref("browser.link.open_newwindow.restriction", 0);
EOF
cat > $A/usr/share/mslm/firefox-profile/chrome/userChrome.css <<'EOF'
/* MSLM OS app-window look. Tested on the image's Firefox 161.0.1. */
#TabsToolbar, #nav-bar, #PersonalToolbar, #toolbar-menubar,
#sidebar-main, #sidebar-box, #sidebar-splitter {
  visibility: collapse !important;
}
#TabsToolbar { height: 0 !important; min-height: 0 !important; }
/* with tabs hidden, KDE title bar (server-side decoration) stays as the window frame */
#titlebar { appearance: none !important; }
EOF
# The stamp only means something if both files are really there: cat would otherwise hash half a template
# and stamp a version for a profile that never got its chrome.
for f in user.js chrome/userChrome.css; do
  [ -s $A/usr/share/mslm/firefox-profile/$f ] || { echo "MSLM: firefox profile template is missing $f" >&2; exit 1; }
done
(cd $A/usr/share/mslm/firefox-profile && cat user.js chrome/userChrome.css | sha256sum | cut -c1-12 > VERSION)
chmod -R a+rX $A/usr/share/mslm/firefox-profile
cat > $A/usr/local/bin/mslm-webapp <<'EOF'
#!/bin/sh
# Usage: mslm-webapp MODULE URL     e.g. mslm-webapp adhkar file:///usr/share/mslm/adhkar/index.html
# Per-module profile, refreshed from the read-only template whenever the template's VERSION changes.
MODULE="$1"; URL="$2"
[ -n "$MODULE" ] && [ -n "$URL" ] || { echo "usage: $0 MODULE URL" >&2; exit 2; }
TEMPLATE=/usr/share/mslm/firefox-profile
PROFILE="${XDG_DATA_HOME:-$HOME/.local/share}/mslm/profiles/$MODULE"
mkdir -p "$PROFILE/chrome" || exit 1
# VERSION is a hash of user.js + userChrome.css, stamped at build time, so any change to either reaches
# profiles that already exist instead of only fresh installs. The stamp is written only after both copies
# have landed: a copy that fails leaves the old stamp in place, so the next launch tries again instead of
# treating a half-refreshed profile as current.
WANT=$(cat "$TEMPLATE/VERSION" 2>/dev/null || echo none)
HAVE=$(cat "$PROFILE/.mslm-template-version" 2>/dev/null || echo none)
if [ "$WANT" != "$HAVE" ]; then
  if cp -f "$TEMPLATE/user.js" "$PROFILE/user.js" 2>/dev/null &&
     cp -f "$TEMPLATE/chrome/userChrome.css" "$PROFILE/chrome/userChrome.css" 2>/dev/null; then
    printf '%s\n' "$WANT" > "$PROFILE/.mslm-template-version" 2>/dev/null || true
  else
    echo "mslm-webapp: could not copy the $MODULE profile from $TEMPLATE, retrying on the next launch" >&2
  fi
fi
# One Firefox process holds a module's profile lock, so a second launch of the same module has to raise the
# window that is already open: starting a second Firefox on the same profile only dies on that lock.
lock_owner() {
  [ -L "$PROFILE/lock" ] || [ -f "$PROFILE/lock" ] || return 1
  owner=$(readlink "$PROFILE/lock" 2>/dev/null) || owner=$(cat "$PROFILE/lock" 2>/dev/null) || return 1
  pid=${owner##*+}
  case "$pid" in ''|*[!0-9]*) return 1 ;; esac
  kill -0 "$pid" 2>/dev/null || return 1
  printf '%s\n' "$pid"
}
if lock_owner >/dev/null 2>&1; then
  # The hand-off below is the raise: Firefox forwards the URL to the process that owns the profile, and that
  # window comes to the front with the module page loaded. Do not add a wmctrl raise here: the live image runs
  # Plasma on Wayland, Firefox opens a native Wayland window, and wmctrl only sees X11 clients, so a WM_CLASS
  # match can never fire there (a booted Dec-7 ISO listed 0 module windows in wmctrl -lx).
  exec firefox --profile "$PROFILE" "$URL"
fi
exec firefox --profile "$PROFILE" --no-remote --new-window --name "mslm-$MODULE" --class "mslm-$MODULE" "$URL"
EOF
chmod 755 $A/usr/local/bin/mslm-webapp
sed -i 's|^file_permissions=(|file_permissions=(\n  ["/usr/local/bin/mslm-webapp"]="0:0:755"|' profile/profiledef.sh

# rafiq.desktop in /usr/share/applications is generated from the module manifest (Exec=/usr/bin/mslm-app rafiq,
# the same route the store takes). This is the copy on the user's Desktop, which Plasma only trusts when it is
# root-owned and executable, so it is written here too.
cat > $A/home/muslim/Desktop/rafiq.desktop <<'EOF'
[Desktop Entry]
Type=Application
Name=رفيق
Exec=/usr/bin/mslm-app rafiq
Icon=rafiq
StartupWMClass=mslm-rafiq
StartupNotify=true
Categories=Utility;
EOF
chmod +x $A/home/muslim/Desktop/rafiq.desktop
# Plasma only trusts a .desktop file outside the XDG applications dirs when it is executable or owned by root
# (KDesktopFile::isAuthorizedDesktopFile). mkarchiso copies airootfs without its modes (so 0755 arrives as 0644) and
# chowns the user's home to 1000:1000, so these launchers ended up non-executable and not root-owned and Plasma
# badged them untrusted. file_permissions is applied after that copy, so this is what reaches the image.
sed -i 's|^file_permissions=(|file_permissions=(\n  ["/home/muslim/Desktop/rafiq.desktop"]="0:0:755"|' profile/profiledef.sh

# ---- boot menu look (syslinux + grub): MSLM OS glass/dark, not Arch-looking
convert -size 640x480 radial-gradient:'#17402f-#050d0a' -fill 'rgba(255,255,255,0.07)' -draw 'roundrectangle 70,90 570,400 22,22' -stroke 'rgba(212,162,76,0.65)' -fill none -draw 'roundrectangle 70,90 570,400 22,22' profile/syslinux/splash.png || true
for f in profile/syslinux/archiso_head.cfg profile/syslinux/archiso_sys-linux.cfg; do
  [ -f "$f" ] && sed -i 's/^MENU TITLE.*/MENU TITLE MSLM OS/' "$f"
done
cat > profile/syslinux/archiso_head.cfg <<'XEOF'
SERIAL 0 115200
UI vesamenu.c32
MENU TITLE MSLM OS
MENU BACKGROUND splash.png
MENU WIDTH 52
MENU MARGIN 4
MENU ROWS 6
MENU VSHIFT 8
MENU HSHIFT 12
MENU TABMSGROW 14
MENU CMDLINEROW 14
MENU HELPMSGROW 16
MENU HELPMSGENDROW 29
MENU COLOR border       30;44   #00000000 #00000000 none
MENU COLOR title        1;36;44 #ffffffff #00000000 none
MENU COLOR sel          7;37;40 #ffffffff #40ffffff all
MENU COLOR unsel        37;44   #ccffffff #00000000 none
MENU COLOR help         37;40   #ccffffff #00000000 none
MENU COLOR timeout_msg  37;40   #99ffffff #00000000 none
MENU COLOR timeout      1;37;40 #ffffffff #00000000 none
MENU COLOR msg07        37;40   #99ffffff #00000000 none
MENU COLOR tabmsg       31;40   #99ffffff #00000000 none
MENU CLEAR
MENU IMMEDIATE
XEOF
sed -i 's/Boot MSLM OS (x86_64, BIOS)/Start MSLM OS/; s/MSLM OS install medium (x86_64, BIOS)/Start MSLM OS/' profile/syslinux/*.cfg
sed -i 's/^MENU LABEL .*Copy to RAM.*/MENU LABEL Start MSLM OS (load to RAM)/' profile/syslinux/*.cfg
for f in profile/grub/*.cfg profile/efiboot/loader/entries/*.conf; do
  [ -f "$f" ] && sed -i 's/MSLM OS install medium[^"]*/Start MSLM OS/g' "$f"
done
sed -i 's/^set color_normal=.*/set color_normal=white\/black/;s/^set color_highlight=.*/set color_highlight=black\/light-gray/' profile/grub/grub.cfg 2>/dev/null || true

# ---- installer: Calamares with MSLM OS branding (layout/feel only, own assets)
C=$A/etc/calamares
mkdir -p $C/branding/mslm $C/modules $A/etc/sudoers.d
printf 'muslim ALL=(ALL) NOPASSWD: ALL\n' > $A/etc/sudoers.d/muslim
chmod 440 $A/etc/sudoers.d/muslim
sed -i 's|^file_permissions=(|file_permissions=(\n  ["/etc/sudoers.d/muslim"]="0:0:440"|' profile/profiledef.sh
cat > $C/settings.conf <<'XEOF'
---
modules-search: [ local ]
local: [ ar_EG.UTF-8 ]
instances:
- id: mslmfix
  module: shellprocess
  config: shellprocess-mslmfix.conf
- id: mslmsecurity
  module: shellprocess
  config: shellprocess-mslmsecurity.conf
- id: mkinit
  module: shellprocess
  config: shellprocess-mkinit.conf
- id: snapshots
  module: shellprocess
  config: shellprocess-snapshots.conf
sequence:
- show:
  - welcome
  - locale
  - keyboard
  - partition
  - users
  - summary
- exec:
  - partition
  - mount
  - unpackfs
  - shellprocess@mslmfix
  - shellprocess@mslmsecurity
  - machineid
  - fstab
  - locale
  - keyboard
  - localecfg
  - users
  - shellprocess@snapshots
  - displaymanager
  - networkcfg
  - hwclock
  - services-systemd
  - shellprocess@mkinit
  - initcpio
  - bootloader
  - umount
- show:
  - finished
branding: mslm
prompt-install: false
dont-chroot: false
oem-setup: false
disable-cancel: false
disable-cancel-during-exec: false
quit-at-end: false
XEOF
cat > $C/modules/shellprocess-mslmfix.conf <<'XEOF'
---
dontChroot: false
timeout: 60
script:
- "rm -f /etc/mkinitcpio.conf.d/archiso.conf /etc/sddm.conf.d/autologin.conf /etc/sudoers.d/muslim /etc/sudoers.d/g_wheel"
- "rm -f /etc/xdg/autostart/muslim-first-run.desktop /usr/local/bin/muslim-first-run /usr/share/muslim/demo-install"
- "printf 'HOOKS=(base udev plymouth autodetect microcode modconf kms keyboard keymap consolefont block filesystems fsck)\\n' > /etc/mkinitcpio.conf.d/mslm.conf"
- "printf \"ALL_config='/etc/mkinitcpio.conf'\\nALL_kver='/boot/vmlinuz-linux'\\nPRESETS=('default')\\ndefault_image='/boot/initramfs-linux.img'\\n\" > /etc/mkinitcpio.d/linux.preset"
- "userdel -r muslim 2>/dev/null || true"
- "systemctl disable livecd-talk.service 2>/dev/null || true"
XEOF
cat > $A/usr/local/bin/mslm-mkinit <<'XEOF'
case "$(cat /etc/hostname 2>/dev/null)" in derp*|"") echo mslm-pc > /etc/hostname;; esac
if [ -d /usr/share/mslm/grub-theme/mslm-black ]; then mkdir -p /boot/grub/themes && cp -r /usr/share/mslm/grub-theme/mslm-black /boot/grub/themes/ && printf 'GRUB_THEME=/boot/grub/themes/mslm-black/theme.txt\nGRUB_GFXMODE=1280x800,1024x768,auto\n' >> /etc/default/grub; fi
K=$(ls -d /usr/lib/modules/*/ | head -1); [ -f /boot/vmlinuz-linux ] || cp "${K}vmlinuz" /boot/vmlinuz-linux
mkinitcpio -p linux >/tmp/mk.log 2>&1 && exit 0
echo "MKINIT-FAILED boot: $(ls /boot | paste -sd,) mods: $(ls /usr/lib/modules | paste -sd,)"
grep -iE 'error|warning|not found|no such|fail' /tmp/mk.log | head -4 | cut -c1-90
tail -3 /tmp/mk.log | cut -c1-90
exit 1
XEOF
cat > $C/modules/shellprocess-mkinit.conf <<'XEOF'
---
dontChroot: false
timeout: 300
script:
- command: "sh /usr/local/bin/mslm-mkinit"
  timeout: 300
XEOF
cat > $A/usr/local/bin/mslm-security-check <<'XEOF'
# MSLM OS security checks, run by shellprocess-mslmsecurity.conf. Calamares expands dollar signs in shellprocess
# commands itself and aborts on any variable it does not know, so the logic lives in this file and is called by path.
# Same five checks, in the same order and with the same exits, as the first five script items of the old conf. The three
# tools (firewall-setup, auth-setup, security-status) stay separate conf items after this one, as before.
if [ ! -e /usr/bin/mslm-firewall-setup ] && [ ! -e /usr/bin/mslm-auth-setup ] && [ ! -e /usr/bin/mslm-security-status ]; then echo 'MSLM: no mslm-security scripts in this image, skipping the security step'; fi
for f in /usr/bin/mslm-firewall-setup /usr/bin/mslm-auth-setup /usr/bin/mslm-security-status; do [ -f "$f" ] && [ -x "$f" ] && [ -s "$f" ] && head -n 1 "$f" | grep -q "^#!" || { echo "MSLM: missing, empty, not executable or no #! line: $f" >&2; exit 1; }; done
grep -q 'MSLM_STRICT:-0}' /usr/bin/mslm-firewall-setup || { echo "MSLM: old mslm-firewall-setup without MSLM_STRICT" >&2; exit 1; }
for f in /usr/lib/sysctl.d/90-mslm-hardening.conf /etc/sudoers.d/10-mslm /usr/lib/NetworkManager/conf.d/90-mslm-privacy.conf /usr/lib/systemd/system-preset/90-mslm-security.preset /etc/ssh/sshd_config.d/90-mslm.conf /etc/xdg/kscreenlockerrc /usr/lib/firefox/distribution/policies.json; do [ -f "$f" ] && [ -s "$f" ] || { echo "MSLM: missing or empty $f" >&2; exit 1; }; done
[ "$(stat -c %a /etc/sudoers.d/10-mslm)" = 440 ] && visudo -c -f /etc/sudoers.d/10-mslm || { echo "MSLM: /etc/sudoers.d/10-mslm must be mode 0440 and pass visudo -c" >&2; exit 1; }
XEOF
cat > $C/modules/shellprocess-mslmsecurity.conf <<'XEOF'
---
# MSLM OS security defaults (calamares/shellprocess-mslmsecurity.conf in mslm-os, checks kept in full, now in /usr/local/bin/mslm-security-check).
# Calamares expands dollar variables in shellprocess commands and aborts on undefined ones (the old inline for-loops used a loop variable),
# so no command in this file contains one.
# All or nothing. With none of the mslm-security scripts in the image the step prints one line and exits 0, so a build
# without the package still installs. If any of them is present the upstream checks run in full and a failure stops the
# install, exactly as upstream.
dontChroot: false
timeout: 60
verbose: true
script:
- "sh /usr/local/bin/mslm-security-check"
- "MSLM_STRICT=1 /usr/bin/mslm-firewall-setup"
- "/usr/bin/mslm-auth-setup"
- "/usr/bin/mslm-security-status"
XEOF
cat > $C/modules/shellprocess-snapshots.conf <<'XEOF'
---
# MSLM OS btrfs snapshots via snapper (installer/calamares/shellprocess-snapshots.conf in mslm-os).
# mslm-snapshot-setup exits 0 on every problem by design, so this step never fails the install. If the helper is not in
# the image yet, the step says so and carries on.
dontChroot: false
timeout: 120
script:
- "if [ -x /usr/bin/mslm-snapshot-setup ]; then /usr/bin/mslm-snapshot-setup; else echo 'MSLM: mslm-snapshot-setup not in this image yet, skipping the snapshots step'; fi"
XEOF
cat > $C/modules/initcpio.conf <<'XEOF'
---
kernel: linux
XEOF
cat > $C/modules/unpackfs.conf <<'XEOF'
---
unpack:
- source: "/run/archiso/bootmnt/arch/x86_64/airootfs.sfs"
  sourcefs: "squashfs"
  destination: ""
XEOF
cat > $C/modules/displaymanager.conf <<'XEOF'
---
displaymanagers:
- sddm
defaultDesktopEnvironment:
  executable: "startplasma-wayland"
  desktopFile: "plasma"
basicSetup: false
XEOF
cat > $C/modules/services-systemd.conf <<'XEOF'
---
units:
- name: "NetworkManager.service"
  action: "enable"
  mandatory: true
- name: "sddm.service"
  action: "enable"
  mandatory: false
XEOF
cat > $C/modules/welcome.conf <<'XEOF'
---
showSupportUrl: false
showKnownIssuesUrl: false
showReleaseNotesUrl: false
requirements:
  requiredStorage: 8
  requiredRam: 1.0
  check: [ storage, ram ]
  required: [ storage ]
XEOF
B=$C/branding/mslm
convert -size 128x128 xc:'#12362a' -fill '#d4a24c' -draw 'circle 64,64 64,24' $B/logo.png
cp $B/logo.png $B/welcome.png
cat > $B/branding.desc <<'XEOF'
---
componentName: mslm
welcomeStyleCalamares: true
welcomeExpandingLogo: false
windowExpanding: normal
windowSize: 900px,600px
windowPlacement: center
strings:
  productName: "MSLM OS"
  shortProductName: "MSLM"
  version: "1.0"
  shortVersion: "1.0"
  versionedName: "MSLM OS 1.0"
  shortVersionedName: "MSLM 1.0"
  bootloaderEntryName: "MSLM OS"
  productUrl: ""
  supportUrl: ""
  knownIssuesUrl: ""
  releaseNotesUrl: ""
images:
  productLogo: "logo.png"
  productIcon: "logo.png"
  productWelcome: "welcome.png"
slideshow: "show.qml"
style:
  SidebarBackground: "#10261d"
  SidebarText: "#ffffff"
  SidebarBackgroundCurrent: "#d4a24c"
  SidebarTextCurrent: "#ffffff"
XEOF
cat > $B/show.qml <<'XEOF'
import QtQuick 2.0;
import calamares.slideshow 1.0;
Presentation {
  id: presentation
  Timer { interval: 6000; running: true; repeat: true; onTriggered: presentation.goToNextSlide() }
  Slide { Rectangle { anchors.fill: parent; color: "#10261d"
    Text { anchors.centerIn: parent; color: "white"; font.pixelSize: 30; horizontalAlignment: Text.AlignHCenter
      text: "أهلا بك في MSLM OS\nنظام سريع وجميل بشكل زجاجي" } } }
  Slide { Rectangle { anchors.fill: parent; color: "#16202f"
    Text { anchors.centerIn: parent; color: "white"; font.pixelSize: 30; horizontalAlignment: Text.AlignHCenter
      text: "رفيق معاك في كل خطوة\nومواقيت الصلاة والمصحف والأذكار جوه النظام" } } }
}
XEOF
printf '[Daemon]\nAutolock=false\nLockOnResume=false\n' > $A/etc/xdg/kscreenlockerrc
printf '[KSplash]\nEngine=none\nTheme=None\n' > $A/etc/xdg/ksplashrc
# One launcher for both entry points, the live-session autostart and the Desktop icon, so only one Calamares can
# run at a time: two runs unpack two root trees onto the same disk. The lock is taken on fd 9 and it survives the
# exec into calamares, so it is held for as long as the installer runs. A second launch says so and exits 0.
cat > $A/usr/local/bin/mslm-install <<'XEOF'
#!/bin/sh
# the lock lives in the session runtime dir: /run itself is root-only and this launcher runs as the live user
exec 9>"${XDG_RUNTIME_DIR:-/tmp}/mslm-install.lock"
if ! flock -n 9; then
  if command -v kdialog >/dev/null 2>&1; then kdialog --title "MSLM OS" --sorry "المثبت شغال بالفعل." >/dev/null 2>&1 || true
  elif command -v notify-send >/dev/null 2>&1; then notify-send "MSLM OS" "المثبت شغال بالفعل." >/dev/null 2>&1 || true; fi
  echo "MSLM: the installer is already running" >&2
  exit 0
fi
exec sudo -E calamares "$@"
XEOF
sed -i 's|^file_permissions=(|file_permissions=(\n  ["/usr/local/bin/mslm-install"]="0:0:755"|' profile/profiledef.sh

# test-only flag: opens the installer in the live session so the boot test can screenshot it.
# Opt-in only: the marker is written when the build runs with MSLM_DEMO_INSTALL=1, and never otherwise, so a normal
# ISO does not autostart the installer. A boot test that expects the installer on screen has to set it.
if [ "${MSLM_DEMO_INSTALL:-0}" = 1 ]; then touch $S/demo-install; fi
cat >> $A/usr/local/bin/muslim-first-run <<'XEOF'
# live session only, and only when the build opted in with MSLM_DEMO_INSTALL=1. mslm-install takes the lock, so the
# Desktop icon cannot start a second installer while this one is running.
if [ -f /usr/share/muslim/demo-install ]; then sleep 25; /usr/local/bin/mslm-install >/dev/null 2>&1 & fi
XEOF
printf '[Desktop Entry]\nType=Application\nName=Install MSLM OS\nName[ar]=تثبيت MSLM OS\nExec=/usr/local/bin/mslm-install\nIcon=system-software-install\n' > $A/usr/share/applications/mslm-install.desktop
cp $A/usr/share/applications/mslm-install.desktop $A/home/muslim/Desktop/
chmod +x $A/home/muslim/Desktop/mslm-install.desktop
sed -i 's|^file_permissions=(|file_permissions=(\n  ["/home/muslim/Desktop/mslm-install.desktop"]="0:0:755"|' profile/profiledef.sh

# ---- MSLM OS brand pack (logo 2): Calamares branding, SDDM, Plymouth, GRUB, icons
if [ -f mslm-brand.tar.xz ]; then
  mkdir -p /tmp/brand && tar -xJf mslm-brand.tar.xz -C /tmp/brand
  BR=/tmp/brand
  # Calamares: Azure branding.desc (sidebar, style) + logo 2 images; keep our Arabic slideshow, recolored to the black look
  for f in branding.desc logo.png icon.png welcome.png logo.svg stylesheet.qss; do cp $BR/calamares-branding/mslm/$f $B/$f; done
  sed -i 's#^\( *\(productUrl\|supportUrl\|knownIssuesUrl\|releaseNotesUrl\):\).*#\1 ""#' $B/branding.desc
  sed -i 's/^slideshow:.*/slideshow: "show.qml"/' $B/branding.desc
  grep -q '^slideshowAPI' $B/branding.desc || echo 'slideshowAPI: 2' >> $B/branding.desc
  # version comes from the release name, not from the tarball's stale 0.1
  sed -i -E 's/^  version: .*/  version: "2026.12.03"/; s/^  shortVersion: .*/  shortVersion: "2026.12.03"/; s/^  versionedName: .*/  versionedName: "MSLM OS 2026.12.03"/; s/^  shortVersionedName: .*/  shortVersionedName: "MSLM 2026.12.03"/' $B/branding.desc
  grep -nE '^  (short)?[Vv]ersion|^  versionedName|^  shortVersionedName' $B/branding.desc || echo 'BRANDING VERSION SED MISSED'
  # Calamares 3.4 knows four style keys and nothing else: SidebarBackground, SidebarText,
  # SidebarBackgroundCurrent, SidebarTextCurrent (Branding.cpp validateStyleEntries). The pack still
  # ships the Calamares 3.2 spellings, which 3.4 reports as "Unknown branding *style* entry".
  # 3.2 read sidebarTextHighlight as the selected step's background and sidebarTextSelect as its text.
  sed -i -E \
    -e 's/^([[:space:]]*)sidebarBackground:/\1SidebarBackground:/' \
    -e 's/^([[:space:]]*)sidebarText:/\1SidebarText:/' \
    -e 's/^([[:space:]]*)sidebarTextSelect:/\1SidebarTextCurrent:/' \
    -e 's/^([[:space:]]*)sidebarTextHighlight:/\1SidebarBackgroundCurrent:/' \
    $B/branding.desc
  if grep -qE '^[[:space:]]*sidebar' $B/branding.desc; then echo 'BRANDING STYLE SED MISSED: legacy style keys still in branding.desc'; fi
  sed -i 's/#10261d/#050505/; s/#16202f/#1E1E1E/' $B/show.qml
  # SDDM login theme (black)
  mkdir -p $A/usr/share/sddm/themes $A/etc/sddm.conf.d
  cp -r $BR/12-sddm/mslm-black $A/usr/share/sddm/themes/mslm-black
  sed -i -e '/^    font.family:/d' -e '/^import SddmComponents/d' $A/usr/share/sddm/themes/mslm-black/Main.qml  # Rectangle has no font property: QML failed to load, login screen was black
  # first boot after install has no "last user": use the first user in the model so Sign in has a name
  printf '%s\n' '    property string uname: ul.currentItem ? ul.currentItem.un : ""' '    ListView { id: ul; visible: false; width: 1; height: 1; model: userModel; currentIndex: userModel.lastIndex >= 0 ? userModel.lastIndex : 0; delegate: Item { property string un: model.name } }' > /tmp/uq.txt
  sed -i 's/userModel\.lastUser/root.uname/g' $A/usr/share/sddm/themes/mslm-black/Main.qml
  sed -i '/^    LayoutMirroring.enabled/r /tmp/uq.txt' $A/usr/share/sddm/themes/mslm-black/Main.qml
  sed -i 's/^QTVersion=/QtVersion=/' $A/usr/share/sddm/themes/mslm-black/metadata.desktop  # SDDM reads QtVersion (case-sensitive); QTVersion made it start the Qt5 greeter (libQt5Quick missing, exit 127)
  # test-only variant (workflow build-sddmv2): Azure's SDDM v2 login theme instead of the stock one
  if [ -n "${MSLM_SDDM_V2:-}" ]; then cp test/sddm-v2/black-Main.qml $A/usr/share/sddm/themes/mslm-black/Main.qml; fi
  printf '[Theme]\nCurrent=mslm-black\n' > $A/etc/sddm.conf.d/10-mslm-theme.conf
  # Plymouth boot theme (black), replaces the old muslim door theme
  mkdir -p $A/usr/share/plymouth/themes
  cp -r $BR/12-plymouth/mslm-black $A/usr/share/plymouth/themes/mslm-black
  printf '[Daemon]\nTheme=mslm-black\nShowDelay=0\n' > $A/etc/plymouth/plymouthd.conf
  # GRUB theme for the installed system: fonts built here, copied and enabled by mslm-mkinit
  mkdir -p $A/usr/share/mslm/grub-theme
  cp -r $BR/12-grub/mslm-black $A/usr/share/mslm/grub-theme/mslm-black
  if pacman -S --noconfirm --needed grub ttf-dejavu >/dev/null 2>&1; then
    for sz in 30 24; do grub-mkfont -s $sz -o $A/usr/share/mslm/grub-theme/mslm-black/dejavu-sans-$sz.pf2 /usr/share/fonts/TTF/DejaVuSans.ttf || echo "GRUB FONT FAILED $sz"; done
  else echo "GRUB FONT TOOLS MISSING"; fi
  # logos and icons
  mkdir -p $A/usr/share/mslm/brand $A/usr/share/icons
  cp -r $BR/05-brand/logo $BR/12-topbar $A/usr/share/mslm/brand/
  cp -r $BR/05-brand/icons/hicolor $A/usr/share/icons/ || true
  cp $BR/05-brand/logo/png/logo-black-256.png $A/usr/share/pixmaps/mslm.png 2>/dev/null || { mkdir -p $A/usr/share/pixmaps; cp $BR/05-brand/logo/png/logo-black-256.png $A/usr/share/pixmaps/mslm.png; }
else echo "NO mslm-brand.tar.xz"; fi

rm -rf /home/builder /var/cache/pacman/pkg/* calamares-build.log
# ---- MSLM OS identity: no visible Arch branding (credits keep the honest "built on" line)
echo mslm > $A/etc/hostname
# RAM tuning: compressed swap in RAM, early OOM killer, file indexer off
mkdir -p $A/etc/systemd $A/etc/systemd/system/multi-user.target.wants $A/etc/xdg
printf '[zram0]\nzram-size = ram / 2\ncompression-algorithm = zstd\n' > $A/etc/systemd/zram-generator.conf
ln -sf /usr/lib/systemd/system/earlyoom.service $A/etc/systemd/system/multi-user.target.wants/earlyoom.service
printf '[Basic Settings]\nIndexing-Enabled=false\n' > $A/etc/xdg/baloofilerc
# os-release baked into the image: PID 1 reads it before any service starts, so the
# boot banner must not depend on mslm-brand.service (that unit only tops up the installed system)
mkdir -p $A/usr/lib $A/usr/share/mslm
cat > $A/usr/share/mslm/os-release <<'OEOF'
NAME="MSLM OS"
PRETTY_NAME="MSLM OS"
ID=mslm
ID_LIKE=arch
BUILD_ID=rolling
ANSI_COLOR="38;2;79;209;165"
HOME_URL="https://mslm-os.vercel.app/"
LOGO=mslm
OEOF
# /etc/os-release stays the filesystem package's own symlink to ../usr/lib/os-release (one source of truth)
# archiso copies airootfs before pacstrap and pacman still runs its file-conflict check for NoExtract paths, so the baked
# file cannot sit at /usr/lib/os-release (the filesystem package owns it). A pacman hook copies it into place once
# the filesystem package is installed; the PRETTY_NAME line it prints is the proof in the build log.
mkdir -p $A/usr/share/libalpm/hooks
cat > $A/usr/share/libalpm/hooks/zz-mslm-os-release.hook <<'HEOF'
[Trigger]
Operation = Install
Operation = Upgrade
Type = Package
Target = filesystem

[Action]
Description = Baking MSLM os-release
When = PostTransaction
Exec = /bin/sh -c "/usr/bin/install -m644 /usr/share/mslm/os-release /usr/lib/os-release && /usr/bin/grep -m1 PRETTY_NAME /usr/lib/os-release"
HEOF

cat > $A/usr/local/bin/mslm-brand <<'BEOF'
#!/bin/sh
# runs at every boot (live and installed): idempotent identity
cat > /usr/lib/os-release <<'OEOF'
NAME="MSLM OS"
PRETTY_NAME="MSLM OS"
ID=mslm
ID_LIKE=arch
BUILD_ID=rolling
ANSI_COLOR="38;2;79;209;165"
HOME_URL="https://mslm-os.vercel.app/"
LOGO=mslm
OEOF
ln -sf ../usr/lib/os-release /etc/os-release
printf 'MSLM OS \\r (\\l)\n\n' > /etc/issue
printf 'MSLM OS\n' > /etc/motd
printf 'DISTRIB_ID="MSLM OS"\nDISTRIB_DESCRIPTION="MSLM OS"\n' > /etc/lsb-release
exit 0
BEOF
chmod +x $A/usr/local/bin/mslm-brand
cat > $A/etc/systemd/system/mslm-brand.service <<'BEOF'
[Unit]
Description=MSLM OS identity
DefaultDependencies=no
After=local-fs.target
Before=getty@tty1.service display-manager.service
[Service]
Type=oneshot
ExecStart=/usr/local/bin/mslm-brand
[Install]
WantedBy=sysinit.target
BEOF
mkdir -p $A/etc/systemd/system/sysinit.target.wants
ln -sf /etc/systemd/system/mslm-brand.service $A/etc/systemd/system/sysinit.target.wants/mslm-brand.service
sed -i 's|^file_permissions=(|file_permissions=(\n  ["/usr/local/bin/mslm-brand"]="0:0:755"|' profile/profiledef.sh
cat > $S/CREDITS.md <<'BEOF'
# MSLM OS credits
MSLM OS is built on Arch Linux and KDE Plasma. Arch Linux is a trademark of its owner; MSLM OS is not Arch Linux and is not endorsed by it.
- Quran text: Tanzil Project (https://tanzil.net), CC BY 3.0, unchanged.
- Adhan audio: "The Adhan - Muslim Call to Prayer - Aaqib Azeez" by Atcovi, Wikimedia Commons, CC BY-SA 4.0 (converted, see ADHAN-LICENSE.md).
- Places data: GeoNames, CC BY 4.0.
- Wallpapers and colour palettes: Azure-Wrath0 (Mahmoud). Prayer, qibla, adhkar and Quran modules: Mohammed (MahPlayZ).
- Package licences: /usr/share/licenses. Source for GPL/LGPL packages is available on request (see SOURCE-OFFER.txt).
BEOF
cat > $S/SOURCE-OFFER.txt <<'BEOF'
MSLM OS contains software under the GPL, LGPL and similar licences. For any such package you can get the source code
from the Arch Linux package sources (https://gitlab.archlinux.org/archlinux/packaging/packages) or from the MSLM OS team on request.
Changes made by MSLM OS to licensed code are published in the MSLM OS repositories.
BEOF

# ---- MSLM colour schemes (Green and Gold default, Violet option; from mslm-os design/ palettes)
mkdir -p $A/usr/share/color-schemes
cat > $A/usr/share/color-schemes/MSLMGreenGold.colors <<'CEOF'
[ColorEffects:Disabled]
Color=127,165,147
ColorAmount=0
ColorEffect=0
ContrastAmount=0.65
ContrastEffect=1
IntensityAmount=0.1
IntensityEffect=2

[ColorEffects:Inactive]
ChangeSelectionColor=true
Color=127,165,147
ColorAmount=0.025
ColorEffect=2
ContrastAmount=0.1
ContrastEffect=2
Enable=false
IntensityAmount=0
IntensityEffect=0

[Colors:Button]
BackgroundAlternate=33,76,59
BackgroundNormal=15,61,43
DecorationFocus=31,165,104
DecorationHover=230,190,70
ForegroundActive=230,190,70
ForegroundInactive=127,165,147
ForegroundLink=230,190,70
ForegroundNegative=255,92,108
ForegroundNeutral=255,176,32
ForegroundNormal=244,251,241
ForegroundPositive=61,214,140
ForegroundVisited=235,211,130

[Colors:Complementary]
BackgroundAlternate=5,26,18
BackgroundNormal=4,18,13
DecorationFocus=31,165,104
DecorationHover=230,190,70
ForegroundActive=230,190,70
ForegroundInactive=127,165,147
ForegroundLink=230,190,70
ForegroundNegative=255,92,108
ForegroundNeutral=255,176,32
ForegroundNormal=244,251,241
ForegroundPositive=61,214,140
ForegroundVisited=235,211,130

[Colors:Header]
BackgroundAlternate=29,72,55
BackgroundNormal=15,61,43
DecorationFocus=31,165,104
DecorationHover=230,190,70
ForegroundActive=230,190,70
ForegroundInactive=127,165,147
ForegroundLink=230,190,70
ForegroundNegative=255,92,108
ForegroundNeutral=255,176,32
ForegroundNormal=244,251,241
ForegroundPositive=61,214,140
ForegroundVisited=235,211,130

[Colors:Selection]
BackgroundAlternate=27,144,91
BackgroundNormal=31,165,104
DecorationFocus=255,233,160
DecorationHover=230,190,70
ForegroundActive=5,26,18
ForegroundInactive=12,61,40
ForegroundLink=5,26,18
ForegroundNegative=255,92,108
ForegroundNeutral=255,176,32
ForegroundNormal=5,26,18
ForegroundPositive=61,214,140
ForegroundVisited=5,26,18

[Colors:Tooltip]
BackgroundAlternate=33,76,59
BackgroundNormal=15,61,43
DecorationFocus=31,165,104
DecorationHover=230,190,70
ForegroundActive=230,190,70
ForegroundInactive=127,165,147
ForegroundLink=230,190,70
ForegroundNegative=255,92,108
ForegroundNeutral=255,176,32
ForegroundNormal=244,251,241
ForegroundPositive=61,214,140
ForegroundVisited=235,211,130

[Colors:View]
BackgroundAlternate=5,26,18
BackgroundNormal=4,22,15
DecorationFocus=31,165,104
DecorationHover=230,190,70
ForegroundActive=230,190,70
ForegroundInactive=127,165,147
ForegroundLink=230,190,70
ForegroundNegative=255,92,108
ForegroundNeutral=255,176,32
ForegroundNormal=244,251,241
ForegroundPositive=61,214,140
ForegroundVisited=235,211,130

[Colors:Window]
BackgroundAlternate=10,44,30
BackgroundNormal=5,26,18
DecorationFocus=31,165,104
DecorationHover=230,190,70
ForegroundActive=230,190,70
ForegroundInactive=127,165,147
ForegroundLink=230,190,70
ForegroundNegative=255,92,108
ForegroundNeutral=255,176,32
ForegroundNormal=244,251,241
ForegroundPositive=61,214,140
ForegroundVisited=235,211,130


[General]
ColorScheme=MSLMGreenGold
Name=MSLM Green and Gold
shadeSortColumn=true

[KDE]
contrast=4

[WM]
activeBackground=15,61,43
activeBlend=244,251,241
activeForeground=244,251,241
inactiveBackground=5,26,18
inactiveBlend=127,165,147
inactiveForeground=127,165,147
CEOF
cat > $A/usr/share/color-schemes/MSLMViolet.colors <<'CEOF'
[ColorEffects:Disabled]
Color=143,127,168
ColorAmount=0
ColorEffect=0
ContrastAmount=0.65
ContrastEffect=1
IntensityAmount=0.1
IntensityEffect=2

[ColorEffects:Inactive]
ChangeSelectionColor=true
Color=143,127,168
ColorAmount=0.025
ColorEffect=2
ContrastAmount=0.1
ContrastEffect=2
Enable=false
IntensityAmount=0
IntensityEffect=0

[Colors:Button]
BackgroundAlternate=64,39,96
BackgroundNormal=48,21,82
DecorationFocus=164,92,255
DecorationHover=214,140,255
ForegroundActive=214,140,255
ForegroundInactive=143,127,168
ForegroundLink=214,140,255
ForegroundNegative=255,92,108
ForegroundNeutral=255,176,32
ForegroundNormal=246,240,255
ForegroundPositive=61,214,140
ForegroundVisited=225,175,255

[Colors:Complementary]
BackgroundAlternate=26,10,46
BackgroundNormal=18,7,32
DecorationFocus=164,92,255
DecorationHover=214,140,255
ForegroundActive=214,140,255
ForegroundInactive=143,127,168
ForegroundLink=214,140,255
ForegroundNegative=255,92,108
ForegroundNeutral=255,176,32
ForegroundNormal=246,240,255
ForegroundPositive=61,214,140
ForegroundVisited=225,175,255

[Colors:Header]
BackgroundAlternate=60,34,92
BackgroundNormal=48,21,82
DecorationFocus=164,92,255
DecorationHover=214,140,255
ForegroundActive=214,140,255
ForegroundInactive=143,127,168
ForegroundLink=214,140,255
ForegroundNegative=255,92,108
ForegroundNeutral=255,176,32
ForegroundNormal=246,240,255
ForegroundPositive=61,214,140
ForegroundVisited=225,175,255

[Colors:Selection]
BackgroundAlternate=143,80,224
BackgroundNormal=164,92,255
DecorationFocus=242,217,255
DecorationHover=214,140,255
ForegroundActive=26,10,46
ForegroundInactive=60,30,98
ForegroundLink=26,10,46
ForegroundNegative=255,92,108
ForegroundNeutral=255,176,32
ForegroundNormal=26,10,46
ForegroundPositive=61,214,140
ForegroundVisited=26,10,46

[Colors:Tooltip]
BackgroundAlternate=64,39,96
BackgroundNormal=48,21,82
DecorationFocus=164,92,255
DecorationHover=214,140,255
ForegroundActive=214,140,255
ForegroundInactive=143,127,168
ForegroundLink=214,140,255
ForegroundNegative=255,92,108
ForegroundNeutral=255,176,32
ForegroundNormal=246,240,255
ForegroundPositive=61,214,140
ForegroundVisited=225,175,255

[Colors:View]
BackgroundAlternate=26,10,46
BackgroundNormal=22,8,39
DecorationFocus=164,92,255
DecorationHover=214,140,255
ForegroundActive=214,140,255
ForegroundInactive=143,127,168
ForegroundLink=214,140,255
ForegroundNegative=255,92,108
ForegroundNeutral=255,176,32
ForegroundNormal=246,240,255
ForegroundPositive=61,214,140
ForegroundVisited=225,175,255

[Colors:Window]
BackgroundAlternate=37,16,64
BackgroundNormal=26,10,46
DecorationFocus=164,92,255
DecorationHover=214,140,255
ForegroundActive=214,140,255
ForegroundInactive=143,127,168
ForegroundLink=214,140,255
ForegroundNegative=255,92,108
ForegroundNeutral=255,176,32
ForegroundNormal=246,240,255
ForegroundPositive=61,214,140
ForegroundVisited=225,175,255


[General]
ColorScheme=MSLMViolet
Name=MSLM Violet
shadeSortColumn=true

[KDE]
contrast=4

[WM]
activeBackground=48,21,82
activeBlend=246,240,255
activeForeground=246,240,255
inactiveBackground=26,10,46
inactiveBlend=143,127,168
inactiveForeground=143,127,168
CEOF

# ---- MSLM apps: modules from mslm-os main at a pinned commit (the snapshot tarball is only a fallback)
pacman -S --noconfirm --needed librsvg python >/dev/null 2>&1 || true
M=$A/usr/share/mslm
mkdir -p $M $A/usr/bin $A/usr/share/applications $A/usr/share/icons/hicolor/256x256/apps $A/usr/share/polkit-1/rules.d $A/usr/share/polkit-1/actions $A/etc/xdg/autostart
# mslm-os is a private repo: the clone needs a token with read access, passed in as the repo secret MSLM_REPO_TOKEN.
# The commit is pinned so the same source builds the same ISO; bump it on purpose, not by drift.
# MSLM_COMMIT is set in the mslm-os packages block near the top (one pin for packages and modules).
MSLM_SRC=/tmp/mslm-src
MSLM_OK=0
rm -rf "$MSLM_SRC"
mslm_os_url
if GIT_TERMINAL_PROMPT=0 git clone --quiet --no-checkout "$MSLM_URL" "$MSLM_SRC" >/tmp/mslm-clone.log 2>&1 \
   && git -C "$MSLM_SRC" checkout --quiet "$MSLM_COMMIT" >>/tmp/mslm-clone.log 2>&1 \
   && [ "$(git -C "$MSLM_SRC" rev-parse HEAD)" = "$MSLM_COMMIT" ] \
   && [ -d "$MSLM_SRC/modules" ]; then
  cp -r "$MSLM_SRC/modules" "$M/"
  MSLM_OK=1
  echo "MSLM: modules from mslm-os @ $(git -C "$MSLM_SRC" rev-parse HEAD)"
else
  echo "MSLM: mslm-os clone failed, falling back to mslm-snapshot.tar.xz"
  tail -n 5 /tmp/mslm-clone.log || true
fi
# Rafiq module: ships from this repo (rafiq/), not from a download. mslm-app serves it on 127.0.0.1:17878
# exactly like the store, and the launcher below opens it through mslm-app.
mkdir -p $M/modules/rafiq
cp rafiq/index.html $M/modules/rafiq/index.html
cp rafiq/manifest.json $M/modules/rafiq/manifest.json
cp rafiq/icon.svg $M/modules/rafiq/icon.svg
python3 /tmp/rafiq_patch.py $M/modules/rafiq/index.html || echo 'rafiq gemini patch skipped'

# Awwab module: ships from awwab/ in this repo and is served by mslm-app exactly like the store and Rafiq, so it
# gets a panel entry, an applications entry and its own window. awwab/app/ is optional: when a Flutter web build is
# committed there it is copied in and the app works offline; without it the module hands the window to the hosted app.
if [ -f awwab/index.html ] && [ -f awwab/manifest.json ]; then
  mkdir -p $M/modules/awwab
  cp awwab/index.html awwab/manifest.json $M/modules/awwab/
  [ -f awwab/icon.svg ] && cp awwab/icon.svg $M/modules/awwab/icon.svg
  if [ -f awwab/app/index.html ]; then
    rm -rf $M/modules/awwab/app; cp -r awwab/app $M/modules/awwab/app
    echo "MSLM AWWAB: bundled web build copied, the module works offline"
  else
    echo "MSLM AWWAB: no local web build (awwab/app/), the module opens the hosted app"
  fi
else
  echo "MSLM AWWAB: awwab/index.html or awwab/manifest.json missing, module not installed"
fi
[ -d "$MSLM_SRC/design" ] && { rm -rf /tmp/mslm-design; cp -r "$MSLM_SRC/design" /tmp/mslm-design; } || true   # branding pack source, applied below
rm -rf "$MSLM_SRC"   # the credential sits in .git/config: never leave the clone inside the image
rm -f "$MSLM_KEY"    # and never leave the deploy key in the image
unset GIT_SSH_COMMAND
# ---- branding pack from mslm-os design/ (icon theme, 12 Plymouth themes, installer logos). Runs after the mslm-brand.tar.xz block, so these win.
D=/tmp/mslm-design
if [ -d $D/plymouth/mslm-black ] && [ -f $D/icon-theme/MSLM/index.theme ] && [ -f $D/installer-logos/installer-black-256.png ]; then
  # icon theme: installed but NOT the default. The default stays Breeze until the Breeze fallback is proven on a boot.
  mkdir -p $A/usr/share/icons
  rm -rf $A/usr/share/icons/MSLM
  cp -r $D/icon-theme/MSLM $A/usr/share/icons/MSLM
  # Plymouth: all 12 themes. The default stays mslm-black (plymouthd.conf is written in the brand block above).
  rm -rf $A/usr/share/plymouth/themes/mslm-black
  for t in $D/plymouth/mslm-*; do cp -r "$t" $A/usr/share/plymouth/themes/; done
  # installer: every logo is kept under /usr/share/mslm/brand/installer-logos, Calamares uses the black set
  mkdir -p $A/usr/share/mslm/brand/installer-logos
  cp $D/installer-logos/installer-*.png $A/usr/share/mslm/brand/installer-logos/
  cp $D/installer-logos/installer-black-256.png $B/logo.png
  cp $D/installer-logos/installer-black-128.png $B/icon.png
  # Calamares sidebar: mark above wordmark, centred, on the same #222222 field. Composed at build time
  # from the pack own installer logo, so no new art is introduced.
  # Calamares loads this branding from /etc/calamares/branding/mslm (settings.conf sits in /etc/calamares),
  # so a url() naming /usr/share/calamares/branding/mslm points at a file nothing ever writes: Qt then logs
  # "Could not create pixmap from ..." and drops the image. Point every such url at the real directory.
  if [ -f $B/stylesheet.qss ]; then
    sed -i 's#/usr/share/calamares/branding/mslm/#/etc/calamares/branding/mslm/#g' $B/stylesheet.qss
  fi
  if [ -f $D/logo/png/welcome-white.png ]; then
    if convert -size 360x480 xc:'#222222' \( $D/logo/png/welcome-white.png -resize 280x280 \) -gravity center -composite $B/sidebar.png && [ -s $B/sidebar.png ]; then
      printf '\n#sidebarApp { background-image: url("/etc/calamares/branding/mslm/sidebar.png"); background-position: center; background-repeat: no-repeat; }\n' >> $B/stylesheet.qss
      echo "MSLM SIDEBAR: sidebar.png composed from design/logo/png/welcome-white.png on #222222"
    else echo "MSLM SIDEBAR: sidebar.png compose FAILED, no background rule written"; fi
  else echo "MSLM SIDEBAR: welcome-white.png missing, sidebar stays the flat #222222"; fi
  # system icon theme fallback: GTK/X11 apps read /usr/share/icons/default/index.theme, which shipped as Adwaita
  mkdir -p $A/usr/share/icons/default
  printf '[Icon Theme]\nName=Default\nInherits=MSLM\n' > $A/usr/share/icons/default/index.theme
  echo "MSLM PACK: icon theme $(find $A/usr/share/icons/MSLM -type f | wc -l) files, plymouth $(ls -d $A/usr/share/plymouth/themes/mslm-* | wc -l) themes, installer logos $(ls $A/usr/share/mslm/brand/installer-logos | wc -l) files"
else echo "MSLM PACK: design/ pack missing from the mslm-os checkout, keeping the mslm-brand.tar.xz assets"; fi
# ---- Azure SDDM and GRUB themes for the 9 other themes (FORK BRANCH, UNTESTED, never greeter/boot tested).
# Additive only: copied next to mslm-black, nothing selects them. Current=mslm-black in sddm.conf.d and the GRUB theme stay as they are.
if [ -d $D/sddm ]; then
  mkdir -p $A/usr/share/sddm/themes $A/usr/share/mslm/grub-theme
  for t in $D/sddm/mslm-*; do if [ -d "$t" ] && [ "$(basename $t)" != mslm-black ]; then cp -r "$t" $A/usr/share/sddm/themes/; fi; done
  for t in $D/grub/mslm-*; do if [ -d "$t" ] && [ "$(basename $t)" != mslm-black ]; then cp -r "$t" $A/usr/share/mslm/grub-theme/; fi; done
  echo "MSLM AZURE SDDM/GRUB (extra, not selected): sddm $(ls -d $A/usr/share/sddm/themes/mslm-* 2>/dev/null | wc -l) themes, grub $(ls -d $A/usr/share/mslm/grub-theme/mslm-* 2>/dev/null | wc -l) themes"
fi
rm -rf /tmp/mslm-design
if [ "$MSLM_OK" != 1 ]; then
  tar -xJf mslm-snapshot.tar.xz -C "$M"
fi
# MSLM Settings module (theme picker, glass, language, network, sound)
mkdir -p $M/modules/settings
cat > $M/modules/settings/index.html <<'SETEOF'
<!doctype html>
<html lang="ar" dir="rtl"><head><meta charset="utf-8"><title>MSLM Settings</title>
<meta name="viewport" content="width=device-width,initial-scale=1">
<style>
:root{--bg:#051A12;--sf:#0F3D2B;--pr:#1FA568;--ac:#E6BE46;--fg:#EEF3F1;--dim:#9db1a9;--fill:.55;--blur:40px;--bd:rgba(255,255,255,.18)}
body.light{--fg:#1e1818;--dim:#6b625f;--bd:rgba(0,0,0,.18)}
*{box-sizing:border-box}html,body{margin:0;height:100%}
body{font:15px/1.5 "Noto Sans Arabic","Noto Sans",system-ui,sans-serif;color:var(--fg);background:radial-gradient(120% 120% at 70% 0%,var(--sf),var(--bg));display:flex;align-items:center;justify-content:center;padding:20px}
.win{width:min(960px,100%);height:min(600px,calc(100vh - 40px));display:flex;border-radius:18px;border:1px solid var(--bd);overflow:hidden;background:color-mix(in srgb,var(--bg) calc(var(--fill)*100%),transparent);backdrop-filter:blur(var(--blur))}
nav{width:200px;padding:14px;border-inline-end:1px solid var(--bd);display:flex;flex-direction:column;gap:6px}
nav button{all:unset;cursor:pointer;padding:9px 14px;border-radius:10px;border:1px solid transparent}
nav button:hover{background:rgba(255,255,255,.06)}
nav button.on{background:color-mix(in srgb,var(--ac) 22%,transparent);border-color:var(--ac)}
main{flex:1;padding:22px 26px;overflow:auto}
h1{margin:0 0 4px;font-size:22px}p.s{margin:0 0 16px;color:var(--dim)}
.grid{display:grid;grid-template-columns:repeat(auto-fill,minmax(150px,1fr));gap:12px}
.card{all:unset;cursor:pointer;border:1px solid var(--bd);border-radius:14px;padding:8px;text-align:center;font-size:13px;display:block}
.card.on{border:2px solid var(--ac);padding:7px}
.pv{border-radius:9px;height:64px;padding:8px;display:flex;flex-direction:column;justify-content:space-between;margin-bottom:6px}
.pv i{display:block;height:20px;border-radius:6px;position:relative}
.pv i b{position:absolute;top:6px;width:8px;height:8px;border-radius:50%;inset-inline-start:7px}
.pv i u{position:absolute;top:8px;height:4px;width:28px;border-radius:2px;inset-inline-end:7px}
.sw{display:flex;gap:4px}.sw s{flex:1;height:12px;border-radius:4px;display:block}
.row{display:flex;align-items:center;gap:14px;padding:12px 0;border-top:1px solid var(--bd)}
.row label{flex:0 0 150px}.row .v{width:56px;text-align:end;color:var(--dim)}
input[type=range]{flex:1;accent-color:var(--ac)}
select,.btn{background:transparent;color:var(--fg);border:1px solid var(--bd);border-radius:10px;padding:8px 14px;font:inherit;cursor:pointer}
select option{color:#000}
.btn.on{border-color:var(--ac);background:color-mix(in srgb,var(--ac) 22%,transparent)}
.seg{display:flex;gap:8px;flex-wrap:wrap}
.msg{color:var(--ac);min-height:22px;margin-top:10px}
.sec{display:none}.sec.on{display:block}
</style></head><body>
<div class="win"><nav id="nav"></nav><main>
<section class="sec" id="s-appearance"><h1 data-t="theme"></h1><p class="s" data-t="theme_s"></p><div class="grid" id="themes"></div>
<div class="row"><label data-t="blur"></label><input type="range" id="blur" min="0" max="80" step="2"><span class="v" id="blurv"></span></div>
<div class="row"><label data-t="opacity"></label><input type="range" id="fill" min="20" max="90" step="1"><span class="v" id="fillv"></span></div></section>
<section class="sec" id="s-display"><h1 data-t="display"></h1><p class="s" data-t="display_s"></p>
<div class="row"><label data-t="profile"></label><div class="seg" id="prof"></div></div>
<div class="row"><label data-t="dir"></label><div class="seg" id="dirs"></div></div><p class="s" data-t="dir_note"></p></section>
<section class="sec" id="s-wallpaper"><h1 data-t="wallpaper"></h1><p class="s" data-t="wall_s"></p><div class="seg"><button class="btn" id="rewall" data-t="rewall"></button></div></section>
<section class="sec" id="s-language"><h1 data-t="language"></h1><p class="s" data-t="lang_s"></p>
<div class="row"><label data-t="lang"></label><select id="lsel"></select></div>
<div class="row"><label data-t="tz"></label><select id="tzsel"></select></div></section>
<section class="sec" id="s-network"><h1 data-t="network"></h1><p class="s" data-t="net_s"></p><div class="seg"><button class="btn" id="opennet" data-t="open"></button></div></section>
<section class="sec" id="s-sound"><h1 data-t="sound"></h1><p class="s" data-t="snd_s"></p><div class="seg"><button class="btn" id="opensnd" data-t="open"></button></div><p class="s" id="ssnote"></p><div class="seg"><button class="btn" id="startsnd"></button></div></section>
<section class="sec" id="s-about"><h1 data-t="about"></h1><p class="s" data-t="about_s"></p></section>
<div class="msg" id="msg"></div></main></div>
<script>
const T={ar:{theme:'السمة',theme_s:'اختر مظهر MSLM OS',blur:'ضبابية الزجاج',opacity:'شفافية الزجاج',display:'العرض',display_s:'مظهر الزجاج واتجاه الواجهة',profile:'ملف الزجاج',dir:'اتجاه الواجهة',dir_note:'اتجاه تطبيقات MSLM فقط. اتجاه بقية النظام يتبع اللغة.',wallpaper:'الخلفية',wall_s:'كل سمة لها خلفيتها الخاصة',rewall:'إعادة خلفية السمة',language:'اللغة',lang_s:'لغة النظام والمنطقة الزمنية',lang:'لغة النظام',tz:'المنطقة الزمنية',network:'الشبكة',net_s:'إعدادات الواي فاي والاتصال',sound:'الصوت',snd_s:'مستوى الصوت والمخرج',ss_on:'صلِّ على محمد عند التشغيل: مفعّل',ss_off:'صلِّ على محمد عند التشغيل: متوقف',ss_note:'تسجيل صوتي قصير يُشغَّل مرة واحدة عند الدخول.',open:'فتح',about:'حول',about_s:'MSLM OS. نظام مفتوح المصدر مبني على Arch Linux وبيئة KDE Plasma. غير تابع لأي منهما.',
 nav:['المظهر','العرض','الخلفية','اللغة','الشبكة','الصوت','حول'],prof:{auto:'تلقائي',full:'كامل',light:'خفيف',off:'بدون'},dirs:{auto:'تلقائي',rtl:'من اليمين',ltr:'من اليسار'},ok:'تم التطبيق.',err:'تعذر التنفيذ: ',nobridge:'هذه الصفحة تعمل داخل النظام فقط.',lg:{ar_EG:'العربية (مصر)',ar_SA:'العربية (السعودية)',en_US:'English (US)',en_GB:'English (UK)'},relog:'سجّل الخروج لتظهر اللغة الجديدة.',
 names:{'green-gold':'الأخضر والذهبي',violet:'البنفسجي',burgundy:'عنابي','desert-dusk':'غروب الصحراء','nile-night':'ليل النيل','rose-marble':'رخام وردي','saffron-souk':'سوق الزعفران','mono-ink':'حبر أحادي','oasis-light':'واحة فاتحة','midnight-plum':'برقوق منتصف الليل',white:'أبيض',black:'أسود'}},
en:{theme:'Theme',theme_s:'Choose how MSLM OS looks',blur:'Glass blur',opacity:'Glass opacity',display:'Display',display_s:'Glass profile and layout direction',profile:'Glass profile',dir:'Layout direction',dir_note:'Applies to MSLM apps only. The rest of the system follows the language.',wallpaper:'Wallpaper',wall_s:'Each theme has its own wallpaper',rewall:'Reset to theme wallpaper',language:'Language',lang_s:'System language and time zone',lang:'System language',tz:'Time zone',network:'Network',net_s:'Wi-Fi and connection settings',sound:'Sound',snd_s:'Volume and output',ss_on:'Startup salawat: on',ss_off:'Startup salawat: off',ss_note:'A short recording that plays once at login.',open:'Open',about:'About',about_s:'MSLM OS. Open source, built on Arch Linux and KDE Plasma. Not affiliated with or endorsed by either project.',
 nav:['Appearance','Display','Wallpaper','Language','Network','Sound','About'],prof:{auto:'Auto',full:'Full',light:'Light',off:'Off'},dirs:{auto:'Auto',rtl:'Right to left',ltr:'Left to right'},ok:'Applied.',err:'Failed: ',nobridge:'This page works inside MSLM OS only.',lg:{ar_EG:'العربية (مصر)',ar_SA:'العربية (السعودية)',en_US:'English (US)',en_GB:'English (UK)'},relog:'Log out to see the new language.',names:{}}};
const $=i=>document.getElementById(i);
const ls={get:k=>{try{return localStorage.getItem(k)}catch(e){return null}},set:(k,v)=>{try{localStorage.setItem(k,v)}catch(e){}}};
let lang=ls.get('mslm-lang')||'ar',dirpref=ls.get('mslm-dir')||'auto',THEMES=[],cur='black',tune={blur_px:40,fill:.55},sec=0,prof=ls.get('mslm-glass')||'auto';
const IDS=['appearance','display','wallpaper','language','network','sound','about'];
const run=(c,a)=>window.mslm?window.mslm.run(c,a||[]).then(r=>r.stdout||''):Promise.reject(new Error(T[lang].nobridge));
const say=m=>$('msg').textContent=m;
function paint(){const t=THEMES.find(x=>x.id===cur);if(!t)return;const r=document.documentElement.style;r.setProperty('--bg',t.bg);r.setProperty('--sf',t.sf);r.setProperty('--pr',t.pr);r.setProperty('--ac',t.ac);r.setProperty('--fill',tune.fill);r.setProperty('--blur',tune.blur_px+'px');document.body.classList.toggle('light',!!t.light)}
let SS=true;function updSS(){const t=T[lang];$("startsnd").textContent=SS?t.ss_on:t.ss_off;$("ssnote").textContent=t.ss_note}
function draw(){const t=T[lang];try{updSS()}catch(e){}document.documentElement.lang=lang;document.documentElement.dir=dirpref==='auto'?(lang==='ar'?'rtl':'ltr'):dirpref;
 document.querySelectorAll('[data-t]').forEach(e=>e.textContent=t[e.dataset.t]);
 $('nav').innerHTML=t.nav.map((n,i)=>'<button class="'+(i===sec?'on':'')+'" data-i="'+i+'">'+n+'</button>').join('')+'<button data-i="L" style="margin-top:auto;border:1px solid var(--bd)">'+(lang==='ar'?'English':'العربية')+'</button>';
 IDS.forEach((id,i)=>$('s-'+id).classList.toggle('on',i===sec));
 $('themes').innerHTML=THEMES.map(x=>{const n=t.names[x.id]||x.name;return '<button class="card'+(x.id===cur?' on':'')+'" data-id="'+x.id+'"><div class="pv" style="background:'+x.bg+'"><i style="background:'+x.sf+'"><b style="background:'+x.pr+'"></b><u style="background:'+x.ac+'"></u></i><div class="sw"><s style="background:'+x.ac+'"></s><s style="background:'+x.pr+'"></s><s style="background:'+x.sf+'"></s><s style="background:'+x.bg+';border:1px solid rgba(128,128,128,.4)"></s></div></div>'+n+(x.id===cur?' ✓':'')+'</button>'}).join('');
 $('blur').value=tune.blur_px;$('blurv').textContent='\u2066'+tune.blur_px+' px\u2069';$('fill').value=Math.round(tune.fill*100);$('fillv').textContent=Math.round(tune.fill*100)+'%';
 $('prof').innerHTML=['auto','full','light','off'].map(m=>'<button class="btn'+(m===prof?' on':'')+'" data-p="'+m+'">'+t.prof[m]+'</button>').join('');
 $('dirs').innerHTML=['auto','rtl','ltr'].map(m=>'<button class="btn'+(m===dirpref?' on':'')+'" data-d="'+m+'">'+t.dirs[m]+'</button>').join('');
 paint()}
$('nav').onclick=e=>{const i=e.target.dataset.i;if(i==null)return;if(i==='L'){lang=lang==='ar'?'en':'ar';ls.set('mslm-lang',lang)}else sec=+i;draw()};
$('themes').onclick=e=>{const b=e.target.closest('[data-id]');if(!b)return;cur=b.dataset.id;draw();run('mslm-theme',['apply',cur]).then(()=>say(T[lang].ok)).catch(x=>say(T[lang].err+x.message))};
let tt;function tuneNow(){tune.blur_px=+$('blur').value;tune.fill=$('fill').value/100;$('blurv').textContent='\u2066'+tune.blur_px+' px\u2069';$('fillv').textContent=$('fill').value+'%';paint();clearTimeout(tt);tt=setTimeout(()=>run('mslm-theme',['tune',String(tune.blur_px),String(tune.fill)]).catch(x=>say(T[lang].err+x.message)),400)}
$('blur').oninput=tuneNow;$('fill').oninput=tuneNow;
$('prof').onclick=e=>{const m=e.target.dataset.p;if(!m)return;prof=m;ls.set('mslm-glass',m);draw();run('mslm-glass',[m]).then(()=>say(T[lang].ok)).catch(x=>say(T[lang].err+x.message))};
$('dirs').onclick=e=>{const m=e.target.dataset.d;if(!m)return;dirpref=m;ls.set('mslm-dir',m);draw()};
$('rewall').onclick=()=>run('mslm-theme',['apply',cur]).then(()=>say(T[lang].ok)).catch(x=>say(T[lang].err+x.message));
$('opennet').onclick=()=>run('systemsettings',['kcm_networkmanagement']).catch(x=>say(T[lang].err+x.message));
$('startsnd').onclick=()=>{const n=!SS;run('mslm-startup-sound',['set',n?'on':'off']).then(()=>{SS=n;updSS();say(T[lang].ok)}).catch(x=>say(T[lang].err+x.message))};
$('opensnd').onclick=()=>run('systemsettings',['kcm_pulseaudio']).catch(x=>say(T[lang].err+x.message));
$('lsel').onchange=()=>run('pkexec',['/usr/bin/mslm-locale','set-language',$('lsel').value]).then(()=>say(T[lang].ok+' '+T[lang].relog)).catch(x=>say(T[lang].err+x.message));
$('tzsel').onchange=()=>run('pkexec',['/usr/bin/mslm-locale','set-timezone',$('tzsel').value]).then(()=>say(T[lang].ok)).catch(x=>say(T[lang].err+x.message));
const jl=s=>s.split('\n').filter(Boolean).map(l=>{try{return JSON.parse(l)}catch(e){return null}}).filter(Boolean);
async function init(){
 try{SS=(await run('mslm-startup-sound',['get'])).trim()!=='off';updSS()}catch(e){}
 draw();
 try{THEMES=jl(await run('mslm-theme',['list']));cur=(await run('mslm-theme',['current'])).trim()||'black';try{tune=JSON.parse(await run('mslm-theme',['get-tune']))}catch(e){};tune.fill=+tune.fill;draw()}catch(e){say(T[lang].nobridge)}
 try{const L=jl(await run('pkexec',['/usr/bin/mslm-locale','list-languages']));$('lsel').innerHTML=L.map(x=>'<option value="'+(x.locale)+'">'+(T[lang].lg[x.locale]||x.name_native)+'</option>').join('')}catch(e){}
 try{const Z=jl(await run('pkexec',['/usr/bin/mslm-locale','list-timezones']));$('tzsel').innerHTML=Z.map(x=>{const v=x.tz;return '<option>'+v+'</option>'}).join('')}catch(e){}
}
init();
</script></body></html>
SETEOF
cat > $M/modules/settings/manifest.json <<'SETEOF'
{"id":"settings","name_ar":"إعدادات MSLM","name_en":"MSLM Settings","description_ar":"السمة والزجاج واللغة والشبكة والصوت","description_en":"Theme, glass, language, network and sound","version":"0.1.0","entry":"index.html","icon":"icon.svg","category":"system"}
SETEOF
cat > $M/modules/settings/icon.svg <<'SETEOF'
<svg xmlns="http://www.w3.org/2000/svg" width="256" height="256" viewBox="0 0 256 256"><rect x="8" y="8" width="240" height="240" rx="56" fill="#0F3D2B"/><circle cx="128" cy="128" r="50" fill="none" stroke="#E6BE46" stroke-width="22"/><g stroke="#E6BE46" stroke-width="22" stroke-linecap="round"><path d="M128 36v26M128 194v26M36 128h26M194 128h26M63 63l18 18M175 175l18 18M63 193l18-18M175 81l18-18"/></g></svg>
SETEOF
# icons: icon.png from icon.svg (rsvg handles fill-opacity)
for d in $M/modules/*/; do
  id=$(basename "$d")
  [ -f "$d/icon.svg" ] && rsvg-convert -w 256 -h 256 "$d/icon.svg" -o "$A/usr/share/icons/hicolor/256x256/apps/mslm-$id.png" && cp "$A/usr/share/icons/hicolor/256x256/apps/mslm-$id.png" "$d/icon.png"
done
# .desktop files from manifest.json
python3 - "$M/modules" "$A/usr/share/applications" <<'PYEOF'
import json,os,sys
src,dst=sys.argv[1:3]
for mid in sorted(os.listdir(src)):
    mf=os.path.join(src,mid,'manifest.json')
    if not os.path.isfile(mf): continue
    m=json.load(open(mf,encoding='utf-8'))
    cat='System;' if m.get('category')=='system' else 'Utility;'
    t=[ '[Desktop Entry]','Type=Application','Name=%s'%m.get('name_en',mid),'Name[ar]=%s'%m.get('name_ar',mid),
        'Comment=%s'%m.get('description_en',''),'Comment[ar]=%s'%m.get('description_ar',''),
        'Exec=/usr/bin/mslm-app %s'%mid,'Icon=mslm-%s'%mid,'Terminal=false','Categories=%s'%cat,'StartupNotify=false','StartupWMClass=mslm-%s'%mid]
    open(os.path.join(dst,'mslm-%s.desktop'%mid),'w',encoding='utf-8').write('\n'.join(t)+'\n')
    print('desktop',mid)
PYEOF
# every module icon must have a page behind it: a module with no index.html is a dead icon in the panel
for id in adhkar prayer qibla quran settings welcome store rafiq awwab; do
  [ -f "$M/modules/$id/index.html" ] || { echo "MSLM: module $id has no index.html under $M/modules, the icon would be dead" >&2; exit 1; }
done
# launcher: tiny local server + browser window; the page gets window.mslm.run / logout
cat > $A/usr/bin/mslm-app <<'AEOF'
#!/usr/bin/env python3
# mslm-app <module>: serves /usr/share/mslm/modules on 127.0.0.1:17878 and opens it in the browser.
# Bridge for pages: window.mslm.run('pkexec', ['/usr/bin/mslm-locale', ...]) and window.mslm.logout().
# Only the mslm-locale helper (through pkexec) and logout are allowed.
import http.server, json, os, re, secrets, signal, socketserver, subprocess, sys, threading, time, urllib.parse
ROOT = '/usr/share/mslm/modules'
PORT = 17878
HOST = '127.0.0.1'
TOKEN_FILE = os.path.join(os.environ.get('XDG_RUNTIME_DIR', '/tmp'), 'mslm-app.token')
def log(msg):
    # One line per refused, failed or timed-out bridge call, so a page error can be traced.
    # Logs the command name, exit code and time only: no token, no argument values, no command output.
    # O_NOFOLLOW: /tmp is world-writable, so refuse to write through a symlink someone planted at this path.
    # 0o600 only applies when the file is created, so after opening: skip the log unless the file is ours, then fchmod it to 0600
    # (an older 0644 file from before this change is fixed on first use).
    try:
        fd = os.open('/tmp/mslm-app.log', os.O_WRONLY | os.O_APPEND | os.O_CREAT | os.O_NOFOLLOW, 0o600)
        try:
            if os.fstat(fd).st_uid != os.getuid(): os.close(fd); return
            os.fchmod(fd, 0o600)
            with os.fdopen(fd, 'a') as f: f.write(time.strftime('%H:%M:%S ') + msg + '\n')
        except BaseException:
            try: os.close(fd)
            except OSError: pass
            raise
    except OSError: pass
APP_ID = re.compile(r'[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9][A-Za-z0-9_-]*){2,}')   # same pattern as the allowlist below: at least 3 dot-separated parts
# KEEP IN STEP: APP_ID must stay identical to the id pattern in the mslm-store allowlist below (and in mslm-store itself),
# or the id_pattern_match value in the log will not tell the truth about why a call was refused.
def arg_shape(cmd, args):
    # Shape only, never values: how many arguments, and for mslm-store install/remove whether the id has the allowed form.
    if not isinstance(args, list): return 'args=notalist'
    shape = 'argc=%d' % len(args)
    if cmd == 'mslm-store' and len(args) == 2 and args[0] in ('install', 'remove') and isinstance(args[1], str):
        shape += ' id_pattern_match=%s' % ('yes' if APP_ID.fullmatch(args[1]) else 'no')
    return shape
def stale_pacman_lock():
    # A killed install can leave /var/lib/pacman/db.lck behind. The bridge runs as the user and cannot remove it:
    # it only detects it (lock present, no pacman running) and logs it. Clearing it needs a root helper.
    try:
        return os.path.exists('/var/lib/pacman/db.lck') and subprocess.run(['pgrep', '-x', 'pacman'], capture_output=True).returncode != 0
    except OSError: return False
ALLOWED = {'set-timezone', 'set-language', 'set-country', 'list-timezones', 'list-languages'}
def bridge_js(token):
    return ("(function(){const T=%s;function post(p,b){return fetch(p,{method:'POST',headers:{'Content-Type':'application/json','X-Mslm':T},body:JSON.stringify(b||{})}).then(r=>r.json())}"
            "window.mslm={run:function(c,a){return post('/__run',{cmd:c,args:a}).then(r=>{if(r.code!==0){const e=new Error(r.stderr||'failed');e.result=r;throw e}return r})},logout:function(){return post('/__logout')}}})();" % json.dumps(token))
def serve(token):
    class H(http.server.SimpleHTTPRequestHandler):
        def __init__(s, *a, **k): super().__init__(*a, directory=ROOT, **k)
        def log_message(s, *a): pass
        def end_headers(s):
            s.send_header('Cache-Control', 'no-store'); super().end_headers()
        def do_GET(s):
            p = urllib.parse.urlparse(s.path).path
            if p == '/__mslm.js':
                b = bridge_js(token).encode(); s.send_response(200); s.send_header('Content-Type', 'application/javascript'); s.send_header('Content-Length', str(len(b))); s.end_headers(); s.wfile.write(b); return
            return super().do_GET()
        def send_json(s, o, code=200):
            b = json.dumps(o).encode(); s.send_response(code); s.send_header('Content-Type', 'application/json'); s.send_header('Content-Length', str(len(b))); s.end_headers(); s.wfile.write(b)
        def do_POST(s):
            if s.headers.get('X-Mslm') != token or s.headers.get('Origin') not in (None, 'http://%s:%d' % (HOST, PORT)):
                log('denied: %s token_sent=%s' % (s.path, bool(s.headers.get('X-Mslm'))))
                return s.send_json({'code': 1, 'stderr': 'denied'}, 403)
            n = int(s.headers.get('Content-Length') or 0)
            try: body = json.loads(s.rfile.read(n) or b'{}')
            except Exception: return s.send_json({'code': 1, 'stderr': 'bad request'}, 400)
            if s.path == '/__logout':
                for c in (['qdbus6', 'org.kde.Shutdown', '/Shutdown', 'logout'], ['loginctl', 'terminate-user', str(os.getuid())]):
                    try: subprocess.Popen(c); break
                    except Exception: continue
                return s.send_json({'code': 0, 'stdout': '', 'stderr': ''})
            if s.path == '/__run':
                cmd, args = body.get('cmd'), body.get('args') or []
                ok = all(isinstance(x, str) and len(x) < 100 for x in args) and (
                    (cmd == 'pkexec' and len(args) >= 2 and args[0] == '/usr/bin/mslm-locale' and args[1] in ALLOWED)
                    or (cmd == 'mslm-theme' and args[:1] in (['list'], ['current'], ['get-tune']))
                    or (cmd == 'mslm-theme' and len(args) == 2 and args[0] == 'apply' and re.fullmatch(r'[a-z0-9-]{1,40}', args[1]))
                    or (cmd == 'mslm-theme' and len(args) == 3 and args[0] == 'tune' and re.fullmatch(r'[0-9]{1,2}', args[1]) and re.fullmatch(r'0?\.[0-9]{1,3}|1', args[2]))
                    or (cmd == 'mslm-glass' and len(args) == 1 and args[0] in ('auto', 'full', 'light', 'off'))
                    or (cmd == 'mslm-setting' and len(args) == 2 and args[0] == 'get' and args[1] in ('prayer.lat', 'prayer.lng', 'prayer.method', 'prayer.asr', 'prayer.adhan_enabled'))
                    or (cmd == 'mslm-setting' and len(args) == 3 and args[0] == 'set' and args[1] in ('prayer.lat', 'prayer.lng') and re.fullmatch(r'-?[0-9]{1,3}(\.[0-9]{1,6})?', args[2]))
                    or (cmd == 'mslm-setting' and len(args) == 3 and args[0] == 'set' and args[1] == 'prayer.method' and args[2] in ('egyptian', 'mwl', 'isna', 'makkah', 'karachi'))
                    or (cmd == 'mslm-setting' and len(args) == 3 and args[0] == 'set' and args[1] == 'prayer.asr' and args[2] in ('shafi', 'hanafi'))
                    or (cmd == 'mslm-setting' and len(args) == 3 and args[0] == 'set' and args[1] == 'prayer.adhan_enabled' and args[2] in ('true', 'false'))
                    or (cmd == 'mslm-store' and (args in (['catalog'], ['catalog-start'], ['catalog-status'], ['update'])
                        or (len(args) == 2 and args[0] == 'search' and re.fullmatch(r'[^-\x00-\x1f][^\x00-\x1f]{0,59}', args[1]))
                        or (len(args) == 2 and args[0] in ('install', 'remove') and re.fullmatch(r'[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9][A-Za-z0-9_-]*){2,}', args[1]))))
                    or (cmd == 'mslm-store-browse' and (args in (['categories'], ['job-status'], ['job-start', 'update'], ['job-start', 'outdated'])
                        or (len(args) in (2, 3) and args[0] == 'browse' and re.fullmatch(r'[a-z]{3,12}', args[1]) and (len(args) == 2 or re.fullmatch(r'[0-9]{1,2}', args[2])))
                        or (len(args) == 2 and args[0] == 'detail' and re.fullmatch(r'[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9][A-Za-z0-9_-]*){2,}', args[1]))
                        or (len(args) == 3 and args[0] == 'job-start' and args[1] in ('install', 'remove', 'update') and re.fullmatch(r'[A-Za-z][A-Za-z0-9_]*(\.[A-Za-z0-9][A-Za-z0-9_-]*){2,}', args[2]))))
                    or (cmd == 'mslm-startup-sound' and args in (['get'], ['set', 'on'], ['set', 'off']))
                    or (cmd == 'systemsettings' and args in (['kcm_networkmanagement'], ['kcm_pulseaudio'])))
                if ok and cmd == 'systemsettings':
                    subprocess.Popen([cmd] + args, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL); return s.send_json({'code': 0, 'stdout': '', 'stderr': ''})
                if not ok:
                    log('not allowed: cmd=%r %s' % (cmd if isinstance(cmd, str) and len(cmd) < 40 else '?', arg_shape(cmd, args)))
                    return s.send_json({'code': 1, 'stderr': 'not allowed'}, 403)
                try:
                    argv = (['pkexec'] + args) if cmd == 'pkexec' else ['/usr/bin/' + cmd] + args
                    # Limits: pkexec 60 s. mslm-store install, update and remove run as background jobs (mslm-store-browse job-start), which return at once.
                    # mslm-store (the one-shot catalog fallback): 90 s, a live ISO measured the catalog at 80-120 s.
                    # mslm-store-browse: 75 s, because browse and detail read the installed apps (`flatpak list`, up to 60 s in the backend) and then fetch Flathub (5 s).
                    # Everything else: 10 s.
                    lim = 60 if cmd == 'pkexec' else 90 if cmd == 'mslm-store' else 75 if cmd == 'mslm-store-browse' else 10
                    t0 = time.time()
                    p = subprocess.Popen(argv, stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True, start_new_session=True)
                    try:
                        out, err = p.communicate(timeout=lim)
                    except subprocess.TimeoutExpired:
                        try: os.killpg(p.pid, signal.SIGKILL)   # the whole group: a grandchild holding stdout open would keep the pipe read alive past the timeout
                        except OSError: pass
                        out, err = p.communicate()   # reaps the direct child
                        for _ in range(50):          # then wait (up to 5 s) until nothing is left in the killed group, so a dying pacman is not mistaken for a running one
                            try: os.killpg(p.pid, 0)
                            except OSError: break
                            time.sleep(0.1)
                        log('timed out after %ds: cmd=%s%s' % (lim, cmd, ' (stale pacman lock present, needs root to clear)' if stale_pacman_lock() else ''))
                        return s.send_json({'code': 1, 'stdout': '', 'stderr': 'timed out'})
                    if p.returncode != 0: log('exit %s after %.1fs: cmd=%s' % (p.returncode, time.time() - t0, cmd))
                    return s.send_json({'code': p.returncode, 'stdout': out, 'stderr': err})
                except Exception as e:
                    log('failed to run: cmd=%s error=%s' % (cmd, type(e).__name__))
                    return s.send_json({'code': 1, 'stderr': str(e)})
            s.send_json({'code': 1, 'stderr': 'unknown'}, 404)
    return H
def main():
    serve_only = '--serve' in sys.argv[1:]   # keep the server up without opening a window (the first-run survey hands over to it)
    args = [a for a in sys.argv[1:] if a != '--serve']
    mod = args[0] if args else 'welcome'
    if not os.path.isfile(os.path.join(ROOT, mod, 'index.html')):
        # fail loudly: a silent exit leaves a dead icon and a browser that never opens
        have = ','.join(sorted(os.listdir(ROOT))) if os.path.isdir(ROOT) else 'none'
        msg = 'mslm-app: module %r has no index.html under %s; modules present: %s' % (mod, ROOT, have)
        sys.stderr.write(msg + '\n')
        log(msg)
        sys.exit(1)
    token = secrets.token_hex(16)
    socketserver.ThreadingTCPServer.allow_reuse_address = True
    try:
        srv = socketserver.ThreadingTCPServer((HOST, PORT), serve(token))
        with open(TOKEN_FILE, 'w') as f: f.write(token)
        os.chmod(TOKEN_FILE, 0o600)
        started = True
    except OSError:
        started = False
        token = open(TOKEN_FILE).read().strip() if os.path.exists(TOKEN_FILE) else token
    url = 'http://%s:%d/%s/index.html' % (HOST, PORT, mod)
    # Firefox no longer honours --app: the flag is ignored and the module opens as a plain New Tab window.
    # mslm-webapp gives the module its own profile and collapses the browser chrome, so the window looks like an app.
    if serve_only:
        if started: srv.serve_forever()   # serve and open nothing
        return
    subprocess.Popen(['/usr/local/bin/mslm-webapp', mod, url], stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    if started:
        srv.serve_forever()   # serve on the main thread: the process cannot exit while the server is up
main()
AEOF
chmod +x $A/usr/bin/mslm-app
# inject the bridge into every module page at build time (served as-is, so the script tag lives in the file copy)
for f in $M/modules/*/index.html; do
  grep -q '__mslm.js' "$f" || sed -i '0,/<head>/s|<head>|<head><script src="/__mslm.js"></script>|' "$f"
done
# locale helper (root, whitelisted)
cat > $A/usr/bin/mslm-locale <<'LEOF'
#!/usr/bin/env python3
import json, os, pwd, re, subprocess, sys
LANGS = [('ar_EG.UTF-8', 'العربية (مصر)', 'Arabic (Egypt)'), ('ar_SA.UTF-8', 'العربية (السعودية)', 'Arabic (Saudi Arabia)'),
         ('en_US.UTF-8', 'English (US)', 'English (US)'), ('en_GB.UTF-8', 'English (UK)', 'English (UK)')]
def zones():
    out = []
    for l in open('/usr/share/zoneinfo/zone1970.tab', encoding='utf-8'):
        if l.startswith('#') or not l.strip(): continue
        c = l.rstrip('\n').split('\t')
        for cc in c[0].split(','): out.append((c[2], cc))
    return out
def fail(m): sys.stderr.write(m + '\n'); sys.exit(1)
def user_home():
    u = os.environ.get('PKEXEC_UID')
    return pwd.getpwuid(int(u)) if u else None
def plasma(group, key, val):
    p = user_home()
    if not p: return
    subprocess.run(['runuser', '-u', p.pw_name, '--', 'kwriteconfig6', '--file', 'plasma-localerc', '--group', group, '--key', key, val], check=False)
def main():
    a = sys.argv[1:]
    if not a: fail('usage: mslm-locale list-timezones|list-languages|set-timezone TZ|set-language LOCALE|set-country CC')
    cmd = a[0]
    if cmd == 'list-timezones':
        for tz, cc in zones(): print(json.dumps({'tz': tz, 'country': cc}, ensure_ascii=False))
    elif cmd == 'list-languages':
        for l, n, e in LANGS: print(json.dumps({'locale': l, 'name_native': n, 'name_en': e}, ensure_ascii=False))
    elif cmd == 'set-timezone':
        if len(a) != 2 or a[1] not in {z for z, _ in zones()}: fail('invalid timezone')
        subprocess.run(['timedatectl', 'set-timezone', a[1]], check=True)
    elif cmd == 'set-language':
        if len(a) != 2 or a[1] not in {l for l, _, _ in LANGS}: fail('invalid language')
        subprocess.run(['localectl', 'set-locale', 'LANG=' + a[1]], check=True)
        plasma('Formats', 'LANG', a[1]); plasma('Translations', 'LANGUAGE', a[1].split('_')[0])
    elif cmd == 'set-country':
        if len(a) != 2 or not re.fullmatch(r'[A-Z]{2}', a[1]) or a[1] not in {c for _, c in zones()}: fail('invalid country')
        os.makedirs('/etc/mslm', exist_ok=True); open('/etc/mslm/country', 'w').write(a[1] + '\n')
        for l, _, _ in LANGS:
            if l.split('_')[1].split('.')[0] == a[1]:
                for k in ('LC_TIME', 'LC_NUMERIC', 'LC_MONETARY'): plasma('Formats', k, l)
                break
    else: fail('unknown command')
main()
LEOF
chmod 755 $A/usr/bin/mslm-locale $A/usr/bin/mslm-app
cat > $A/usr/share/polkit-1/actions/org.mslm.locale.policy <<'PEOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE policyconfig PUBLIC "-//freedesktop//DTD PolicyKit Policy Configuration 1.0//EN" "http://www.freedesktop.org/standards/PolicyKit/1/policyconfig.dtd">
<policyconfig>
  <action id="org.mslm.locale.run">
    <description>Change language, time zone and region</description>
    <message>Authentication is required to change language, time zone and region</message>
    <defaults><allow_any>no</allow_any><allow_inactive>no</allow_inactive><allow_active>auth_admin_keep</allow_active></defaults>
    <annotate key="org.freedesktop.policykit.exec.path">/usr/bin/mslm-locale</annotate>
  </action>
</policyconfig>
PEOF
cat > $A/usr/share/polkit-1/rules.d/49-mslm-locale.rules <<'REOF'
polkit.addRule(function(action, subject) {
  if (action.id == "org.mslm.locale.run" && subject.active && subject.local && subject.isInGroup("wheel")) { return polkit.Result.YES; }
});
REOF
# the live/installed user is in wheel (calamares users module adds installed users to wheel too)
python3 - "$A/etc/group" <<'GEOF'
import sys
p=sys.argv[1]; L=open(p).read().splitlines(); done=False
for i,l in enumerate(L):
    if l.startswith('wheel:'):
        f=l.split(':'); u=[x for x in f[3].split(',') if x]
        if 'muslim' not in u: u.append('muslim')
        f[3]=','.join(u); L[i]=':'.join(f); done=True
if not done: L.append('wheel:x:998:muslim')
open(p,'w').write('\n'.join(L)+'\n')
GEOF
# locales: ar + en only
mkdir -p $A/etc
printf '%s\n' 'ar_EG.UTF-8 UTF-8' 'ar_SA.UTF-8 UTF-8' 'en_US.UTF-8 UTF-8' 'en_GB.UTF-8 UTF-8' > $A/etc/locale.gen
printf 'LANG=ar_EG.UTF-8\n' > $A/etc/locale.conf
cat > $A/etc/systemd/system/mslm-locale-gen.service <<'SEOF'
[Unit]
Description=Generate MSLM OS locales (once)
ConditionPathExists=!/var/lib/mslm/locale-done
After=local-fs.target
[Service]
Type=oneshot
ExecStart=/bin/sh -c 'locale-gen && mkdir -p /var/lib/mslm && touch /var/lib/mslm/locale-done'
[Install]
WantedBy=sysinit.target
SEOF
ln -sf /etc/systemd/system/mslm-locale-gen.service $A/etc/systemd/system/sysinit.target.wants/mslm-locale-gen.service
# welcome app: once, installed system only (not the live session)
cat > $A/usr/bin/mslm-welcome-once <<'WEOF'
#!/bin/bash
[ -d /run/archiso ] && exit 0
F="$HOME/.config/mslm/welcome-done"
[ -f "$F" ] && exit 0
mkdir -p "$HOME/.config/mslm"; touch "$F"
sleep 8
exec /usr/bin/mslm-app welcome
WEOF
chmod 755 $A/usr/bin/mslm-welcome-once
printf '[Desktop Entry]\nType=Application\nName=MSLM welcome\nExec=/usr/bin/mslm-welcome-once\nX-KDE-autostart-after=panel\n' > $A/etc/xdg/autostart/mslm-welcome-once.desktop
sed -i 's|^file_permissions=(|file_permissions=(\n  ["/usr/bin/mslm-app"]="0:0:755"\n  ["/usr/bin/mslm-locale"]="0:0:755"\n  ["/usr/bin/mslm-welcome-once"]="0:0:755"|' profile/profiledef.sh

# ---- Startup salawat (user-approved recording, plays once at login, off switch in Settings). All other sounds off.
mkdir -p $A/usr/share/mslm/sounds
base64 -d > $A/usr/share/mslm/sounds/salawat.ogg <<'B64EOF'
T2dnUwACAAAAAAAAAAAn/yvdAAAAADuaXysBHgF2b3JiaXMAAAAAAUSsAAAAAAAA8E8BAAAAAAC4
AU9nZ1MAAAAAAAAAAAAAJ/8r3QEAAACgre3PD0H/////////////////kQN2b3JiaXMNAAAATGF2
ZjU4Ljc2LjEwMAEAAAAgAAAAZW5jb2Rlcj1MYXZjNTguMTM0LjEwMCBsaWJ2b3JiaXMBBXZvcmJp
cyZCQ1YBAAgAAIAiTBjEgNCQVQAAEAAAoKw3lnvIvffee4GoRxR7iL333nvjrEfQeoi599577r2n
GnvLvffecyA0ZBUAAAQAgCkImnLgQuq99x4Z5hFRGirHvfceGYWJMJQZhT2V2lrrIZPcQuo95x4I
DVkFAAACAEAIIYQUUkghhRRSSCGFFFJIKaWYYooppphiyimnHHPMMccggw466KSTUEIJKaRQSiqp
pJRSSi3WWnPuvQfdc+9B+CCEEEIIIYQQQgghhBBCCEJDVgEAIAAABEIIIWQQQgghhBRSSCGmmGLK
KaeA0JBVAAAgAIAAAAAASZEUy7EczdEczfEczxElURIl0TIt01I1UzM9VVRF1VRVV1VdXXdt1XZt
1ZZt11Zt1XZt1VZtWbZt27Zt27Zt27Zt27Zt27ZtIDRkFQAgAQCgIzmSIymSIimS4ziSBISGrAIA
ZAAABACgKIrjOI7kSI4laZJmeZZniZqomZroqZ4KhIasAgAAAQAEAAAAAADgeIrneI5neZLneI5n
eZqnaZqmaZqmaZqmaZqmaZqmaZqmaZqmaZqmaZqmaZqmaZqmaZqmaZqmaZqmaUBoyCoAQAIAQMdx
HMdxHMdxHEdyJAcIDVkFAMgAAAgAQFIkx3IsR3M0x3M8R3REx3RMyZRUybVcCwgNWQUAAAIACAAA
AAAAQBMsRVM8x5M8zxM1z9M0zRNNUTRN0zRN0zRN0zRN0zRN0zRN0zRN0zRN0zRN0zRN0zRN0zRN
0zRNUxSB0JBVAAAEAAAhnWaWaoAIM5BhIDRkFQCAAAAAGKEIQwwIDVkFAAAEAACIoeQgmtCa8805
DprloKkUm9PBiVSbJ7mpmJtzzjnnnGzOGeOcc84pypnFoJnQmnPOSQyapaCZ0JpzznkSmwetqdKa
c84Z55wOxhlhnHPOadKaB6nZWJtzzlnQmuaouRSbc86JlJsntblUm3POOeecc84555xzzqlenM7B
OeGcc86J2ptruQldnHPO+WSc7s0J4ZxzzjnnnHPOOeecc84JQkNWAQBAAAAEYdgYxp2CIH2OBmIU
IaYhkx50jw6ToDHIKaQejY5GSqmDUFIZJ6V0gtCQVQAAIAAAhBBSSCGFFFJIIYUUUkghhhhiiCGn
nHIKKqikkooqyiizzDLLLLPMMsusw84667DDEEMMMbTSSiw11VZjjbXmnnOuOUhrpbXWWiullFJK
KaUgNGQVAAACAEAgZJBBBhmFFFJIIYaYcsopp6CCCggNWQUAAAIACAAAAPAkzxEd0REd0REd0REd
0REdz/EcURIlURIl0TItUzM9VVRVV3ZtWZd127eFXdh139d939eNXxeGZVmWZVmWZVmWZVmWZVmW
ZQlCQ1YBACAAAABCCCGEFFJIIYWUYowxx5yDTkIJgdCQVQAAIACAAAAAAEdxFMeRHMmRJEuyJE3S
LM3yNE/zNNETRVE0TVMVXdEVddMWZVM2XdM1ZdNVZdV2Zdm2ZVu3fVm2fd/3fd/3fd/3fd/3fd/X
dSA0ZBUAIAEAoCM5kiIpkiI5juNIkgSEhqwCAGQAAAQAoCiO4jiOI0mSJFmSJnmWZ4maqZme6ami
CoSGrAIAAAEABAAAAAAAoGiKp5iKp4iK54iOKImWaYmaqrmibMqu67qu67qu67qu67qu67qu67qu
67qu67qu67qu67qu67qu67pAaMgqAEACAEBHciRHciRFUiRFciQHCA1ZBQDIAAAIAMAxHENSJMey
LE3zNE/zNNETPdEzPVV0RRcIDVkFAAACAAgAAAAAAMCQDEuxHM3RJFFSLdVSNdVSLVVUPVVVVVVV
VVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVVdU0TdM0gdCQlQAAEAAADTr4GnvJmMSSe2iMQgx6
65hzjnrNjCLIcewQM4h5C5UjBHmNmUSIcSA0ZEUAEAUAABiDHEPMIeecpE5S5Jyj0lFqnHOUOkod
pRRryrWjVGJLtTbOOUodpYxSyrW02lFKtaYaCwAACHAAAAiwEAoNWREARAEAEAghpZBSSCnmnHIO
KaWcY84hppRzyjnlnIPSSamcc9I5KZFSyjnlnHLOSemcVM45KZ2EAgAAAhwAAAIshEJDVgQAcQIA
DsfxPEnTRFHSNFH0TNF1PdF0XUnTTFMTRVXVRFFVTVe1bdFUZVvSNNPURFFVNVFUVVE1bdlUVdv2
TNOWTdfVbVFVdVu2bWF4bdv3PdO0bVFVbd10XVt3bdn3ZVvXjUfTTFMTRVfVRFF1TVfVbVN1bV0T
RdcVVVeWRdWVZVeWdV+VZd3XRNF1RdWUXVF1ZVuVXd92ZVn3Tdf1dVWWhV+VZeG3dV0Ybt83nlFV
dV+VXd9XZdkXbt02ftv3hWfSNNPURNFVNdFUXdNVdd10XdvWRNF1RVe1ZdFUXdmVbd9XXdn2NVF0
XdFVZVl0VVlWZdn3XVn2dVFVfVuVZd9XXdn3bd8XhtnWfeF0XV1XZdkXVln2fdvXleXWdeH4TNO2
TdfVddN1fd/2dWeZdV34Rdf1fVWWfWO1ZV/4hd+p+8bxjKqq66rtCr8qy8KwC7vz3L4vlHXb+G3d
Z9y+j/Hj/MaRa9vCMeu2c9y+riy/8zN+ZVh6pmnbpuv6uum6vi/rujHcvq8UVdXXVVs2htWVheMW
fuPYfeE4Rtf1fVWWfWO1ZWHYfd94fmF4nte2jeH2fcps60YffJ/yzLqN7fvGcvs653eOzvAMCQAA
GHAAAAgwoQwUGrIiAIgTAGAQcg4xBSFSDEIIIaUOQkoRYxAy56RkzEkJpaQWSkktYgxC5piUzDkp
oZSWQikthRJaC6XEFkpprbVWa2ot1hBKa6GUGEMpLabWakyt1RoxBiFzTkrmnJRSSmuhlNYy56h0
DlLqIKSUUmqxpBRj5ZyUDDoqHYSUSioxlZRiDKnEVlKKtaRUY2ux5RZjzqGUFksqsZWUYm0x5Rhj
zDliDELmnJTMOSmhlNZKSS1WzknpIKSUOSippBRjKSnFzDlJHYSUOugolZRiTC3FFkqJraRUYymp
xRZjzi3FWENJLZaUYi0pxdhizLnFllsHobWQSoyhlBhbjDm31moNpcRYUoq1pFRjjLX2GGPOoZQY
Syo1lpRibTX22mKsObWWa2qx5hZjz7Xl1mvOvafWak2x5dpizD3mGGTNuQcPQmuhlBZDKTG21mpt
MeYcSomtpFRjKSnWGGPOLdbaQykxlpRiLSnVGmPMOdbYa2ot1xZjz6nFmmvOwceYY08t1hxjzD3F
lmvNufeaW5AFAAAMOAAABJhQBgoNWQkARAEAEIQoxRiEBiHGnJPQIMSYc1IqxpyDkErFmHMQSsqc
g1BKSplzEEpJKZSSSkqthVJKSqm1AgAAChwAAAJs0JRYHKDQkJUAQCoAgMFxLMvzRFE1ZdmxJM8T
RdNUVdt2LMvzRNE0VdW2Lc8TRdNUVdfVdcvzRNFUVdV1dd0TRdVUVdeVZd/3RNE0VdV1Zdn3TdN0
VdeVZdv2fdM0Vdd1ZVm2fWF1VdeVZdvWbWNYVdd1Zdm2bV05bt3WdeEXhmGY2rru+74vDMfwTAMA
wBMcAIAKbFgd4aRoLLDQkJUAQAYAAGEMQgYhhQxCSCGFlEJIKSUAAGDAAQAgwIQyUGjISgAgFQAA
IMRaa6211lpiqbXWWmuttYZKa6211lprrbXWWmuttdZaa6211lprrbXWWmuttdZaa621lFJKKaWU
UkoppZRSSimllFJKKaWUUkoppZRSSimllFJKKaWUUkoppZRSSimllFJKKaWUUkopFQDoV+EA4P9g
w+oIJ0VjgYWGrAQAwgEAAGOUYgw66SSk1DDlGIRSUkmllUYx5yCUklJKrVXOSUilpdZai7FyTkpJ
KbUWW4wdhJRaai3GGGPsIKSUWmsxxhhjKKWlGGOsMdZaQ0mptRhjjDXXWlJqLcZaa62595JSizHG
XGvuuZfWYqy15pxzzj21FmOtNefcc/CptRhjzrX33ntQrcVYa645B+F7AQDcDQ4AEAk2zrCSdFY4
GlxoyEoAICQAgECIMcaccw5CCCFESjHmnHMQQgghhEgpxpxzDkIIIYSQMeaccxBCCKGUUjLGnHMO
QggllFBK5pxzEEIIoZRSSsmccw5CCCGUUkopHXQQQgihlFJKKaVzDkIIoZRSSimlhBBCKKWUUkop
pZQQQgillFJKKaWUEkIIpZRSSimllFJCCKGUUkoppaRSSgihlFJKKaWUUkoJIZRSSimllFJKKaGE
UkoppZRSSikllFBKKaWUUkoqpRQAAHDgAAAQYASdZFRZhI0mXHgACg1ZCQAAAQAgzlpsKUZGMecg
hsggxCCGCinFnLUMKYMcpkwphJSVzjGGiJMWWwsVAwAAQBAAQCBkAoECKDCQAQAHCAlSAEBhgaFD
hAgQo8DAuLi0AQAIQmSGSEQsBokJ1UBRMR0ALC4w5ANAhsZG2sUFdBnggi7uOhBCEIIQxOIACkjA
wQk3PPGGJ9zgBJ2iUgcBAAAAAHAAAA8AAMcGEBHRHEeHxwdIiMgISUkAAAAAAOAAwAcAwGECREQ0
x9Hh8QESIjJCUhIAAAAAAAAAAAAEBAQAAAAAAAIAAAAEBE9nZ1MAAMCvAAAAAAAAJ/8r3QIAAAAF
AiTIMAEYm6Cot7Ops6qtsrStt7GwqbS3tLwjKyy6tbivsK2yubCtsrKrramwsq6zqK2gtgA6lvzv
LF+6AG4AYAoAAACAAn9yfwIXhwE+lnxflm+5giRZCLlRtoIY3bBkCgAAcnw9Y+zIV82rKqTv92XK
puuG3z5Bzme5NwuuSSwZaINrio5U2tGx9pzM7CBuKesOJ8kcxzIgNrq75e8MZnMI+mlh9uIjJY9O
P22vPbYXacBv59ecjlfpAzKyrrYWSJUj1EvkKcoe5fH9KTzytepxhLZy4HhYCegPEKgC4KRvODZM
vwJSAP6V/Dz8vV0PPLSWZPglwKbjR1XPGg6TLAEAkNM65Jvt/2jFT/Ny396VrV2zacTwX2buPayN
GRuO7GIzKUkdbVJ6+MBIZ4bnJIISDcztB5dy2FpY1l0GOQyYOQAUcpiXyMuht4fthALMWlmKFpBV
BJntRv6lLBZg0S4DmR9dbAVOxp/LQOkAcFY2aPBNi+v91xYVQPOd6Z0bwCq2pXGvYRwelpxO9dsv
/zEXz/Cw6sFK5wbqebFldyVNlRQXGACAaLo1LbHrNyIPyzrv/2yG3719HVjKy569v3ZTtsH3PmgH
+JYIv+Ic5XtL5juV0eHJA72Kb/NqFi4ApZhR2MP6k0J/SWlMrvh/s+A50aTzuXt5nkYyh8zn6gHk
5UDOtmthUVI1+HKd2LK2Ikba2HEAbv4KizgE6zblQP4XN5RU5EPXzugUBAAmAgDelSQtJcj/E9Jq
p9+w/IwAx572vm6OBucBGuiVbq2j4ziA6myvJkBHYy19AAAAAP+Vu8/3U8+uSf/FthT9klOh6zGn
XVse8+8q6v+/72H64i/Y79YR7JG+khYVAciBW+0/mDKL8YFpcuBuPfqukLGige2hDidztkac55BT
9Pr0uQ+KHsxd+Vr4n5iOvc14WraYcb9pvEVhO8skDPQhCa3nOTmOL052HDpKy2lO5LGCfT2Dyzg/
aw0eZ0wgSGz/+7ic8sI6MGM4w+1buERu7HYvAFSS6l2KToIaUmcec0cCAAAQPjtSkXvWC2XXpNVL
+1ItGTF6vuVm76zrOdWktnkla64/AQeAKYy69LpS3edn4iZGOnUqKEoHtY7h8ENHRce8tZlbcP71
9vp2bAKBO8z6xXmmlvqMH6pun6NV80eK85cbpGDWnN/VqzIbXyqMZCLUdPO6KpzlwIT3KKX1N9+a
yY3We5s8nM+r7N6WrEQm6+r/BMU7/IZqAp8Wt2cZEnLeQAM01XNxDQAAs3r77vrldTm6jDinbS93
yG0WMQysakbzOWBwBi0dx3gqk2cW5Yj2khzjJ4HOfWtnhini5j3YQpphrF6HAQrRHmRKwsm+I6tv
sWoQPazJ/vlaRjzMUsUxzkia1ciYLF6OoDU93eTIU0Tr8AtNbq9MdOc3ajvRtNr11msretijNfrg
fNLMOgQSAAAeZmzEUPbr/32s3uOToFjiwkk5GU3uwGCNpIGKM0TCXCeoLmsAAIgtpGv1/dbxvZBP
ZdHPaHKaIYr2Hs2ob/xngoNcdNfUT+ERbw51AnJU07GW1ezenTLciYuD/8vkbKqP5qjbvRWZ70Mb
hziP0UiemO90tjPSoTdp36khjlXvPZ1WTwR4mGEwzKUtaCQkd6qIkync5QZb+tVQmH3YbvzR3Sqf
1Mnt0N16cK5B9PPggQAAAL6VnDCvPgF/lrK69yV1mCzZ2az3hK6RrYNYAE3FXCrKAACe3xvSeoYj
/98Xbri6j/CWkLd0p/dWi/egJseqzEsED7pWkoOizb9C2IyiKQgel0Ik5T/IlX7l6Re9+plr5Ize
HChW3To4lezLyWrp3E2eVPfS2Hx5RC6MAOK/0qxEifHk8wZJkg85fwu1zyvbaf+t7gFC53E21OMJ
A4PIKFqTL2LVeaA7AQAAXpe827KK68fqVk40FmSjhDfeJm7pa05SiQLrWpEhYArADTatNswXzTXy
FZ3bSeS+bim6XTIOvoflQynyjk+aSGGnw3886PzZpZQKbuClBCcRtnjLuuUM7jD7iRcnoiLtxFqj
Q51/IpMyY5evFjMelYndP/d0c+biQA7hytuJuTQ16nmzTJN4vKwq4vPzutwhcwBMVweOp2qdlym9
VjlzzK8kFgDE7uy9N0wKAgAelzw4l2w8uJV72oQAK24FAGju7UsQJKEAbIJQTT1sA5pKWcewpACW
23hF0lmCnb0VPWBwDBTgssw6UX3p/K/s1EZXReD2GSrl28sn1GQ66VaWC81hxLja4eEOnDgoqNjK
3CPOoakKIaYyV3FfQD0sbv7PuVLUER8jyrVWjc1ny6uq7mkjIneu0NuT5rSL/WUDYALGK9tkwfWG
ZF+YapvX9NXPC8CDibYGOCJxroY8sA0A3pbcZkzSdmLofm5PhGD/02dy/2XtLRPqkmBQkQTIQplb
AhDFUYPISgE41Yz8tJ1iyyJG5mLTz08r5fg1R/vvKcEBOowHk5Vh22fZGUwKnfrVkaH8xVv4N5P4
LVV7FdtKOYOlLJEOyY5ck3BtOfJSGgNKdyugsxOt1pUxERY4dYe8mLvpmU5XN03abw5CL9xfKbrC
sHRGlWLJmkpVdpKeKVoCyS9igG2aXFLre22RBzJTigkAPpd85qMigTTtPvAsL1YLs9/ZwV8d3gg9
OLhnJEAoADuDyE2ikZ4lBcBbnMP//OQU6wvVR5RE/cGEcgCisiziB2NwTZeaLqB2Bsvt3Htr3n9b
83WEMwyj1IGE8ufHMqieWYkbESfhg3mL7+8ijePNZqW8oKCGll+p02Re41J28NU/4uxXxZlKZnZZ
pSsQ0RsK01Qwcn1eoTVKUkAxpDgJvcwjW+YEGvKCJOloKgBelnzZQvMA3hhP/3rCRN63BAAAAMhC
SQ6WBRvDbuJVUgDBW2iguRIAxBGje0wTFhcEfETpfT3GThqSl0H/V1k+eLK6FRHplBgjvaew78e2
wKgjDEn+jumdqNP4lRwqgxCvk4lIReLUtnxiNhKxuByRtYzAt6W6sx9nWRmFdjDEsawL7qzBDnLx
5Bh2yh7sacuGGFa+D7EjUFtxOhRiy5bTo3QUJVznjKxmWNWdozq+s8Cj+DCy9AS+lvzgolrV1Lvf
PrByEW8FAFhuU7NACYUHJywEVcYoSwDAMR0WImBII9NVu7ontmcRhixBCuDWL9Ll6kZkk3m57RCZ
FqaysvJg4cUeRuW+rzZoqSgfobZJlGOCJK3vQYpQhFY3QidAXeD6ck2kktCcOru8/eO9CR5lpzh1
P15A4HLczJxfOWo1ATjutqYv4WHD/CR+5wdelFrCkFo32vVt4PGFwyAVW3Gh1ViKOcdowAO+lnyi
qjKAhtXt/j89YZSckbYCAGA6JQFkcVAxHDgsASAZ4j7A4X58J4bUcQWICpwaXexBL+MrlkuRYb3H
j6/AiRsEwJcKnnzL4nKXPjZz265834i/avI9jMYE8m/BR6YwXaREdcjQPZOR6Ay8IeEqtuyWrge2
cJSGVNM8dZL3wC0KF/26hK0/5ZfVR4Guo0s094AbTKI9J0wUHU7mQT9GzXlxzQH5u7zH8UZrN2u6
Av6WfImqSQJJ13yb/wtGySL+CgDAtXaCBLLI2pQME0mmAHAbZ0DT8pGztiblEh2ezOBDL+XSy3Kx
bCDdn3JelRWImlrDgCu5TiPlSnZFFZktP/gGzxA3y+yexFSRanRfFJ8O6nam8qcSXkHd3fwfXdaI
hEsearY1D/QR68SMTj0h1sEC23YFy+FhxycaASWm7BYX9i7Qy/IyigPAbmmEHLRs6XnkuHeACQDe
lvyiTZNRd+1b/xew4PRfAQDoYLYBJGI7YlCRECQAsOcskJit6Co7gzgdzpeEMpa3/t9Sk+AQUdBC
mrT32uK5sZV58qJvEG8Rt5fOflKz1kOr7xvQUZIhn3m0NFSKaNiaBGSEMsfpZ99z+01KdT/WVnVv
EXU3INiG2LTqBvXHcC5QGqUug0YVPS2zfYDZM47ls6NqC3Q9rD3OVgzURJ/m3aycFXcSMFKI2I3N
UK5mJhhqovM+lvziRrUOXD3uYfmfPId9OkmkrQAALMsXIIuD7NWESUkBhK0wATzT2ll6nE0FIlRU
/t1XeP9yuEuw/ErvW2DVrwO/+7GWDeJmTL/9AilkALjd51KmbLfjb/zT2u5gcZ24vg/9IhB36LKc
tB4E42C10J+JznW8OgAAmPpp7QwjZSZDUNlOohGiVh2nFdWdz46RbMF273PIRUvocpsjSFKU39W4
GveXgzKBTG2VkesTYp//BgWeBQAelrwTs5oCYpa/Yvk2rxEtO5y8p6u4zhb/Pidsbyc4SSAEWLBB
CElSkmCGr1JmCuBqTf7T+Q0M3o9KqgLla08UqKqubOiBI4ijg56eHaVA+YcpxGCDGljIyO1B6buO
fXXZc9btMGmDjaHi0liRU00B6gDAQHCX3+l8nSiIS75C5KgNtIlDd0scD025M8roqPIptT58AIa9
re2CCZjaYxu6u4osiWGyuwfKVDRq27qz8voEPABWlpzx9pxb1z+7o0ZIT+hZwQhLCwAgFAiwIKyp
iQS4ZYs0pARAF66KHQoAJJDxBu/WHz7xcteEshRY1qcHurtJOfDz1bMf9DS9UJe3xL7KQ4S6hXmd
+iVw7GJGjUJZ45wymt1+IpWLej4Il6maPhKTghXdzPxXU38SDnSQ3uSqVC8rQuCO3+DVkxyUY+Z9
qoSCNObIgHe9q55efXDTnXFmZF1t+KT/BxkKe58Y5Br30usjfDY7KoNFsK91ANQl87USnSb86lGN
ACSARQBAg8++SESvop2/ttm5pJY4bdABxCXl3wtZ6dXzP3xYMhoAqPPX3U7x5y50gr6vh+Ya53k7
9tSUFs5IGXmN4wQmwT/vzcptt6Tq5ztZggJEEABwylFu2ma8Xo2etz/ER5LzbXTXbMt3ESaWGpa0
0MOCvNEf68ihJnJWNC0AwAE4AIAjNERRZF0fZpIC9O5T+jgdAc4mC3yxCyzFhQkVexBvrRWZE5Me
ffTzgU5/zHr/oFX1jGJMfrVacdwGIQPgkGP7b74d9vt+JUW4ksHiMwCBc0w01507eh859VrP+1jh
Urxuv6t9kgU00w+1GhZsPQr6o09fpkQygEDRTXdTMgtodNqswsE/ypfnlyIRMBdcoI+MFcsE5dYX
xlCULL7hrBZpwA0AHpYc4H8s4jRcfMiRppda2RUAgCAJEkYOWxuQlpkCNJu20AGN0T2tnipJxQaZ
jKac6ansvr6qNPi7UvcG9CzhfOUsgVnkAb5at1ClNHyzcQaIu8PX5/mlKTvLlM6qbM1L5xf261a2
CvXNTlGpb+bTos4Zmmawko2PDcaq61SdNQjC+HZZW/TE+XjjAI+tH/8OunqG3hgyqV3XAe6yg3W1
uNX2JTmKOwBAsRg8w0yzKFXRo4GJB/6VHLD+s8MT6M3/1cNiTN9n9NX5Sd+q9O91M/vxtjYB0EfM
pTYSOBRget1gb7oy1+U9LFuzNM6NGsQsyitKxHSm4lHOpWDVdO9UimdwHak+L+n27UpXAeNeFD8I
9W/zetwWLtqRHrd93WLtbSYl0Gu+ve+rMwcyzv5OUIXpYELvFdi8ejUf7TGIhKj5FZ8bteT7rrcr
FTn0kW2AH11rdofbU4dtAc7riwEgI0KX8EsSQkSPZKWuTQCelswp/1v9IceH8tdrKzN8GT06V/iF
iTTrM+GwANBLc0krCRwK4Kd6zabJzPJuJUdsuVLB+PLAzo212VKUtZuuIpuDErRqokibYvz6kpZW
R71ecN1TffAVE9GypM8k8QuuKFkPSsgeP26sN59Tzj0YiUrrW/WksAYuNVpktaIe8jlL/4GsVJ6f
aKqYiOlsRqpZ6Zq1FkfudAT+Iv9fr42aqM6DKoDF1qAQtP7p/EoA/pXMK/9b6Wz0H5ZnZx3ZRtFz
RH9Fr4t67MfcNAOCXLGKbYoZACz9/qnjN8f0P90cEg/rpy8sh3ar7ngQr27Xe/LJtc9kXapLGkUU
GeqjVsPcTsHmW3kq1ouLx4sePSWeV/DXuhl59YQdySoyX5LgQhTEkbPjaD4JJ6Yet1AarwumwiEy
whjDgMmenqzO1fkInPV5HjkXlPXcb2+nywyAb30MwMLUyPE2ORtxLQc6fAFelgy4/60INdBNVhVM
8Ge2d+ohsb9P3w+UmtThfkFNAthuKlGRkhIAHF0/1xdvzX/at8SJ8RerZCOd+FMJG7JuQdRENh0Y
0pK0vwLJmKzUR/ycqqPAoqqSQ8jjRnbzar7YNh1Ik77/qJdpQV5kocT3cFbp4BGfDdNeRYKyPZC9
KinOnfjyUiN8/06QLSgr/jx3w0WPIjZtwN0uLd/gOFsDEJNonVxFyZywu9KMAh6WDLl/auVuoJ5g
30Aj3woAcB4ZGpaDyjZaaQ1LCtBUAGw7PpcrftZi4ypgBlUjZxfrR4QX69MhTor3RFomE225BfWs
LsaJsfa2t+VGA5FIh/D7Cmq6dF1ZmLx0kxZfB3HGQCzSfDyJZi2yEDofLoTMENm4vdAfij2Kn0G6
CJrDsbMV13VqTgr6yY1WVio/t9ryrZiqbd77kP88V1LXEvsrXgJZMDRO/OJXoTlDxSTRMAHelcyq
/8Z/x8v4BrPp9Sbys2R4S5gSO2z1BgDoFVSR0UhJAXjmyPRhl0u03wMAuFi3sLPIDAuRFyomLGZ0
Xl5gxr2n3pUpNi5rDVMVRzaIjWB9A9CYniCaE9BPvj0hPzMVZan80feIvDaSQHft+DAjnQG661nv
qowp8nCnFPsNq1oQ95ZMplZT8EXpMqAcPHXseAD0X9WAc4qbJRvdGGmj7s49I5DAIQKzaciIOeVc
rds06jI9jOhQAF6WtPi/ORX49P4fsF2PTcefl/BHepVmfTZubMCCuYuMGwMykpICVGKv93arPHVT
yxg1B9xAXVpmWpsTQKEXeiH/i/JS68lLnWUX6ZPR03RS6p/P+PmhuwFk43qDapD6WMyWnIe99mkb
hNY4jv94v3torz8fCZF2NMorbKlMXC2EjritiMK8Ql8z2yAsDBnjqvL0uYezJUewoVil4mgJ8BBI
p9xTeIzIJJmUO6P+DMAD3pVEuXverIi//dyHFsYKmuDP70Rlf2hDp51jF4AdQhFmABIbLlKSTAHu
4mpmG/dG1dYWT5dEmvRmVFot7GyfaptVATxE4I9tsjo9kzO0mAg9UQOSmVkbGtVQ64R9HtSrqg9w
l6vLXaV50Yqdn6wSAS3l0FVDcS31yeu2mOz4bTFh9VBfWAqSena6B5sNisL14z2a5SdrO+GoSR85
uSJBQjeUkkMJ/WCOehPFggcelpTK1QaHrIE/53aAF1wwHVsBAByZC4AsDiqKBEgVAoClSx1AosNs
SfyQtQcHQsu2f2jQ8dTLIWMyFfdBu19/qdcwGupnPsJBM1qrALf4IbRdcqx5ftiKvzfqMxnGl/DX
AYy0L4R432UJU4y5k+lOMFQeYozCQyp3DVEiUwhvuxiUjbb5/1q3FHfQ3AI+qNSseAi2cLgZfwWT
GOiDrXRXqoBjOo0UCpl6DcoO6Lwww5YeXpak3FH8dpIeHw3nSrRW6nzxodL/qY9peEpSAzQbDw2Q
IWzqVBeAH2EjaFgCoCT7zPFMzvju/eyMIUEmc6Onlgr1zCpMiOjwvheuXXKnO9fCgiHPzFs15rWh
F/JsA82dXzGOtKVWYciFhymzNjnc52FL8Hi+j8pRJFwZsin6PWFaMN6NxiFjZyrY2MHgngsXdNPl
6PZChM7Y4Rhw+ywZH65PqiMKsEC76lxj76RSmmShN56WhPxp53zi13MWSfUdGIVz86S/p5vCnxXq
8mgOAAAoIAS0PQX4rC3REEgAVPP9lYf9xVSeDMrE+dpsuKGEyqAEK9XbBfEXvemW4Q1E/TOneTCn
iTacTXUztRD9ly9qRFY6yrqlag8HLvWAlSusXzXCpq5L2QJYiVR9YqMHgO2JeKYmybRjc+aQCfuF
91o4nDZ0rA2HWhRtnFCeVocw/FgA0PRZIE9SHrsoBF6WBPxph2ni+jmHy8eKNhuFnafs/zO8VOx/
Du9gJkDyJEgAgOYlYCJZOwCpQMsQWQKgmp5nbJYlWfxY+Y1YpfAJCQzmyT3UU1yohKtgKSVoYQFD
XPsV9RSEpzjCAkBMTmGgbpKFqw/U51K+/9nviqn9+SowvQy4MMrV79NVDEBzd6Mi6ksePq0E3mvK
z9VtaPyNgvLjac1XRFAMwQe/BQBAmaAi1aJodpSVHS8AXpYkyG352Inrfd7UoWCCO1v6pWL/HSaq
ygpLA+AobQEAgAUhoJkBqUqJWLJwUIASvJJ5NodK4xi23PUQTviUhF74FjKeQqMCZZm9viCkCq+D
tJjqBCVpxKHxBwMB80KGQ4Cx/fpkznk4w/cgkvu/eVrBpHaRwx1D0UCRosUtALcc09zUPejTniLy
ceYLiwDkHO18ICQ1IEuzjABQ2Cfyuo0GTd4gADodCT6WBMpRv2zidetPKsTZBL/ZSqMa/pP+Nvf3
+UkFBwEAJEESJ64cpCEZACTsQ1/OnPn4t6mQs5jmlj7Bqg9aKDw2aT1Bv9nEEf3txM0TzsXAofEf
soRzjFF/G8UaESzi10Sn2vEokfwjm530aS+uhi/e1hcRNzKRd6Ha5MCBokqZnWwE1SKi84Fn86K3
b1etL9AerJD9TroEQiGvGp0rFgVofIOUUDQ4ph2dfcpL73gB/pVE9lg/LuXXbX/rWCVoEe+o6ls1
MVf1U/h8ms0DsCxwCgAhNIq+AfhKiUlDCBIAJKa2bW/1O6XtxEoIjVZkU4dg1FepRbFSFxb3/nNj
X+gloEB4akDcAAav4ZmhN++0Gb+Zpq5EoZ5o1hLPd1tlIJaefObMXD/y2E7G/cfnbWPtW9ctDCCh
yhGMpvEAAcdG0bn9KuzhZSrdCnnHKjFgs20+R+kcCwDoIERQAsRSm3x4Gh6WhOpe3GbSXrf5pE4D
E/ymK/1ZRV3ppkJd+UEAAEESJIQgCRcLgQlnxzADwIdNvzLso9gvD2liyUKDCSccAtDFA1QlOMJL
TnQCrEaz09rMX+ELAjMXw+u2mU8er+qpve4Hc4q7+GmQdo388SSsBYLlxX8nPTRVvmypGkDrd4iS
B6P2gC4BYNy3jjbjNR7WgTSEnd1hW83gQL6g2dtmrDoUJdKBT5tdUYxkTpPdBl6WpPbRfzsZv/93
jqMp+KUJ/1yV/h0+pG/hfVggBMkIQTpCA6wbszSkpAD+mTPVWfufFXLZq2xvmrH9XNGBMcjQX/QK
rhviBHon4axJcjGxSjMB2eDlxm4pkoiY5FkuV42AnAPL7GWZWm0PAKY7C1PxO4JpCcTxbYB/xBfl
UkUgwjl2lfolb/X6zXn/IddbpkTTJwNMn+/6xSykGJ7g+9O5564DAEulGjXxGLQsmUrBBAQAfpb0
3NHsNZnrf/XjAynZ0XDfdPrP4dM8QUcOYYAZYH1YqGaNNoeRsEqmAL54i/m/Zn0e6TXR16oOccCJ
f/qtSftTfjMSrxU/rX4FE4N93Ynzhf4esDow1+yeP8/UpA+gP/ycpdGNiquYlMVqCVW2D+PEx1j1
AXx7ldBQzX0K3UxqfFoAE4C5q+o9AQDrGAlu8O+eZykJu2iKEtwa5E70ZjKLIU/DQxIAfpZ07JWz
gsl433a5UWEFAFDz0ABd0MeUlUaZAjRqzQA/reoZbuP1rsNgdjWObvS032su0U+VqEnRrCeER2bB
DhdovwaVHOxmld6z75r3mq3t/dAaFunFISBPDD0uj7xNM87JBEXoZ5T2OSSUdp+qe3h9tO9pJMhU
F3M56JkN8Nrm4oz/l7Lo2Iv/gqIvVZrK8dfVFbm9q9iXo4uURdEEc+iXUjx4KkTpKwL3gAS+lvTs
sz3hNMLfpmKT4rnS+TR9lZZlUKcFGBOL0AAfbgaTkgHgNVyeTVpOrMzmifi5cAiOfAAeKqchiQQF
GlKzEAVBm0myhUMkaM7seYglDYCZoQT0tpEVz8qvaR0vHNq18LRNALpRMEV5k6kKlWkBFfRI22Fc
0KA6yO8tnYTRnJwCSfdQW6PweZm2oPmAayszZAGE7nY4ojfKVXSJzgAAHpYUxGe5pjHofiahF8Er
AICgBEjGRMIGwFZK1asEQPOaJLCU/K93YWn97FxK4tddT1GnA2ZCTv0QjwpdMyYpybiKwnPNV6ga
KQfzGQyCxSSO8PgZDJAwxphUDUQ13IcI3RXTuMl4M8kFFCR8i3Y2p323ZQlWfM+gJ/94rXjdiq6Y
gozEDuJrAs1rLfyto/6v8Ue0/2JitSdVK8pm42NqZ8OgsnBZtmnX5FulgNPXS2MLUWknRwRPZ2dT
AATiSwEAAAAAACf/K90DAAAAn21D4yixsKiqqZ+ps62yvKWuq6ioq7Oqq5ummZyYopuUppmcqrGt
qKqso0gBXpb05Eu50RF1Y2rJDhG8eedXvX+fFHojj4qNUZUMgDlfGu9M+489mx63aP39rc+t3H1R
uUOC3Km9srnUJR1glNfbrZrz8mYIAAAwwbXx0tjbWS+gGkoZpzY+V4JsKLJNmR/Z90ywTaDDMjQv
yRQra5aOp3bvLw31W/xKTehmoobBJsecS47OvFOZpE7rbWqHYa/ju3Y3xFUKhG7UkegRFElTVlCS
1Mro+WD0qJiL4wgAnpZc4zXVDb2wDlcXJ6CIPsOeFGqypbqOAOQiV8VYXqWkAC6y1Ov/6uaqqS8v
LTEepwQzS7totOrUMcm8SVkAZFnRFSozjyt4Rt976W6vJt2DJPlYie6neMiEKx1QcbIxdgG6cyiI
HuBwZK+Dti+onITnyK1lkZWgbb3quQDRDF0LNldmlPdbKLdjPi3A1GJxf1Rk1QWUmY6C0jh/pUOg
BDF1kdhWubp1dypTlHSTYAF+lkxp+0YkeF8l/NlxxL+teULWhLU5lzMAeo5JtOqZKcD8X8gvH9/a
VDxue4zgQhHNRUD2TV5l8BuMj4RZcvD7HuKxCLEEf4mtX/891njIKAXMYIf7z1+zvGNKCwoV9HwN
5KABpLGHGEaDZu8NM/pUEHfUwHEvA/2nzkfGpTEHdieA3y+8/LlkEpmpWKOWBsDaAYuqdLvF0uHC
FqlxCsycBzbL+++YsACelYRue+JNyv4vzWwGG0XP2i/xFLZ1Z9gAMpBtW1ZEOiwpAEmyrp6uaZfH
/4+zBf+a1fIvS7niTzue79ca0iMjjIedNcKfXiOPqFpwx4DnLZGkJ2XFOj5kxMkviiGZV/SDVjgw
UClCiRcKS8oufYxrY+c3QCfoVpZtsdZHqryXCiMDHF5tt1QZ4USTBLR3JRMPdNEkdf0tzg1gspjl
uP968EUounZ2Ka0oAL6VJOv1idXo/e9YF5FtlJynM2+1e2kjVh4Zm0DQg6aMoHoCBgC+Jv/H0aWv
6U3UHJdl/c6MHumQfIEqN1KLs7MuX193B4YPx4gdXSyHuiWYOX/jUFovUsMk83hyyjBsu6paqHZB
JyL8NovAAm2EN/xFRd+qpJjxxakAjo9clFRarQNmuZR8Xo4P9G4EUlR5I68CplqeefEe6hajChIA
ROWlPk/BKrM+Cw8elqR9/9q2lBqKeXkyizMKfOiycNMYecgYMyAgqqYxgRGBAUDjpUf1Jxq+NYTW
r4SA1Ax/48hmld+Oc1/zc9enZhUiq4+js/H5pMHfwhyp/+csBiA9Sd9r9OpoHLlLmwQMXmEv17fz
3kYTiFX4Et0kFg20BGRFSuN+FTLEM7C2tGILv+w+Zrn3bVPgJzgoK+TI87n/lcyiWAEAgNYl0wKe
lqTgiLwncnAyqqGMHh3ncaQjUe/RcaRtWKjsuwoFIAaJLAJKAfj/628d1yv+YY60VnNc89tk93BV
UAF5KukNkjCSPckgB1TJIA/vEihmoQ6u/dkqxfcwCimX4P5lu10FaiL0yX6Evoam2OOuY+EqeAKT
gi21Oh9yXHRIszXW/sXRjNqx/DEy7T0O96Pr2e16i04VEYjIOtKX2cRJc6E/7g4BAAEELAEAnpaE
6J7sNGLoX1GxETijtLPTvUx4guCEAKI3UDmJJpOGlAAA++TrOVQezXrd23xI+NIvpN6ka+b061Gh
P+4L/XFbXJy0JXDSFb7jA/3o4U3303o/tyyN1FAExU8Up7J6e0tFHe7XbWvT+ov74rLtdO0OirYY
2y5MsouJS953F4hQI/d09a04B7Xqzdf15KUps2E0ioyvJgk3pZb9QPaIxdtLAQAmQ8Bs+k83JDHT
ONmfWAC+lpTcd9ZutOz/iU7ARghM9DcbvlOf2JlZzj6IRZQsAVD/OY9Kk3ss5lyWtRGsHx2iucdk
/+/bKFhs2f42kvxgf55r3q1w+pKgPJVF6iUNc+rNkvWEPQTUiXCYMHvRqX8p1f3iC0dexVTEZU14
PnskPcZEkJv+x3igWpaD2LdVHaFL9U7JbElGi2TTE/OsSbdjb0X20FuWd8uqN53ucqNBC+7xx1/J
WOtkLoGCBN6W9PJL5YKmv/tgSrKyNsIy0m1mL3fHvMJMzJtFgW+iKikBQFY3ob+Ypf40xDP6f9o4
OZ66wvjW3kczPu1oW8Q5i9Y6RxQ7pemQF5O6svBtDNGTY4mflw9l7ApA/PzdktppioaksZAEOP+1
3MRpUjYgGHP3ObQpNgkXy85QJE06d+SXvmIp+h2UFaelptZdI6mnG99KwkxIgzFhY55MstPG5PKO
xYmvprB0L5Vm9ivPDQB+ljT1p/RfXd/oW5KsVAUTLC0AQIltjBpVJQB4wmqAaFa0X4+trid+dG6u
jeVHdQ6HmPG3/rzj0A42lJglsGYD04WLrx/HjNK1U5n7MUUEGM2v39bj7dhvx3UbWMPiNkEv6FYo
KlKP23eoi9Svaz8dOlOepBbrxVrPbZvEtfNNNdC5qfn+CGcvT7yeN8TGcrNixTCjB3/7ZsQ1V9m0
p7SmdJspc+ghiOQq2OJ5TOlJ8r6xhBnavBqu0sXRBL6WjPGtxsksX54aSpF7QvU+H1c0lsRiCYhF
NiZEVZIB4LJe+d4tU5wya7w+Y7Z5hnZbggdH+OGn1FJLncYz/IQw6dhnC/anNa3eyqHXg5FniHeR
cZACWIltxRpb0S36GjQYMqXltrIXqtoXRRKNm0A+VRf3Yy0+8CRd1qob07L/nZUNpbieFeStWc0e
Cv21jqcMqZRm/Sy6kKhW5QjNEZWV69xtGP6WHOtDbaF/kbdhpxBxJ/tw6mVuyDpQY4ZQ4pKNiYaU
FMA/bjeqx5+EaMLzmv0vM1Svao5ZhLNEsbE+y0u+H2oC2XdTvEtRYZD+5AQOBJhSEam9fnqSB7V+
AJphIXXNJPNk7b4kcsoj0+jYxMypVst7HaWPwb3urWLD1dNf8nCKfICnRMT/vEqkK9fU412aqgW+
2GGbD69hsUtsnFUdFN5d2l5jbrXvgaSGeSYkAD6WLOZRzt9cPzxTMb7wHl2545kUyD4aK7MT5O46
TSXKDACfcaz/MoabUYHZWy3rSLzGWAvPDPUq6hra+lKrKRX2brBA7tXJkEnO7dEvI4lXgwpKtFIk
jyGR614/XscA+Z217yW68+dWkm0y17xqWFATEBVFhAhtvsM6IjcCArAJHPjp9C77HE3PsZ5Fzr7i
zLMOuyurKpWX1tF9aXwl15U325xKRuYG86YQBF6WnPylXL97/HC3gaR3k33YeCKCbVFVbIhGVVIA
H5b0i8FaVfWudth4rTb+e9ioJx9WOStwC5djnXl/LH3X7YYOtZigGMg8RUawUuDk6NP0mbAMPwiJ
S2+gMgd2RR8HsNuIJ7br9YdUBXtSOehqxO5thjUAuqwDKn2KmgR5j8hfAks1UCytvv4o6JHEqXWO
9ZNWhtIlG+n2vjGompy7sW2XQoemQIIOAN6VHM21rmP6Z/CWZGXxba5+LttxtIytaoxWd0gJgHpt
n4tXm29MwltLnfbLV7z12VfNryQOoRCFUGVW+rdsRbxZOmyt50MwP8JxlseoCRkMIqnq5dPYOu3C
sU95jZDE3raTAVV6yU2pS97L2jo36fWZCR7urqSyJS71gwUc80GGAj7RJE8fsta6SKvUQ5tBcoh4
noRT5t4+q2gyJumr8kr5BoP9SCE6AL6VXOR69hSWsdj/DhYfBjju57CxemYeM9vYBjlIlc+qkgIA
9LZlL4updE6rUef6X3x/FGqcGYi0bE2Bu1H3ZB3lZ5/JYRa1y/f3JLVGDySmvhmaoayEvG1tB+4F
tHPptzz2m+w1YAyq2jhq1BHhaq0nhj0VzNLZ1SykXgWFjBjOL2fqtV/UoZ5/ozp5RiGXYk45Xuir
hDSqrYKqh+EQaXcVc26Mx3iT5ojuAb6VPETfug182s/hgeQqfdqE23jquq6PjLp2ZLax5CCGSaYA
jP19rSfv0PNLRv42+N7eX32+1jN+C1NH7i2YS2eIzgw85CyKbj88dCl9KMt2Ens4HyXu6m2i7WPl
pZkjxy+A/oKEUVfmD8d95x5pn8XHuP3VITSLMmUVU3H3NQEIQMzKrVorXwW3dhbmRpGgmRtjAva0
Q9mPtcZUnJVEaWh7MDni48tucD9BctgpA72kRIcOvpXc/TqWMLzc95DtWEwidOPzPMtkDuSK0Xcj
SQcAfmOc3zqPq0+s/9uq9Z+NVedLz2yY/g8JMVyjELLWBLX659Du6snkamwmsx6t3IDOtlalqkHZ
ReU/mpHqDxlRRROc3dXRmnk/4hWv8rRbtfe7hnZMcBzGhTYgsPH089skGw+3rqPtFFtNLtliDrbj
Dld/83JufmqclHYUl7RhixmvviTCABcqG2yhTwDelbyv+6UIZdU0xBF6+im1ja1hNJAhoKprlfUk
A4C6YsjP/Zfe0vV7RloPXyZVrQCf3ngnJwxI4dwXL9bNAQNX5i+3xGYyJGV+myjdj7Eb7aXZT2sH
GWDhmDlZge2IAr4TTRIy0FJuUIfhpvIVI+rNIUK5Mqv8wyweQ5nJf+qEFlLmWAzUcVqtHj3omWF+
5Ga/JySinocsO2S6lOshldhjNjRKsUvLqXIhqiTelbydyxmhYBbgtzFPWRqt9ZhEb71DMgCYEkMO
BMm1thd5TQ5a/8aqEEAma96+m44yQV+MXm5ZynbI00asvFukTyqwNGaIAvXsz5v4Iq41zajapV/E
tsev4m1U4b6j4sV62qPdMXRk3GdL9nHV3ZL1TeLbzZPiMKKMNxmRu8uPlSwnXz5JeDfI1bSrd0+Y
BUSQqGb/SCJ3aCZgAt6VfB/jGSguUgLvxvsHGQl043O0FSMpAUCfZawal8RneOvf1mZux67I5945
BL1P6s/lEUMnyLWxvHmL6EYLHgWuyY+5NKLym8aoq9STyovosxONZI6YWeRIwxopyNI1pkOVEfmo
pF73L0nyWBG5fS8EEPdg2DNZO+Q3HofkvqJHy0r4AmuHk/FCmWlPPTElQWOs+ZQLgYVoxgaYCNQ4
ZAv3KLYDrQC+lXweyw4KmMCmP5/FosUcja2wE6gyBUCNvHgtq5Wn+bCneispzTPaZ9Zuz7n+czh4
pxwzVcb0ROf/LO5bTDZjmd4AeuXQW2J8PCgakRe7vGMoamPKOKsmUXNBlsoA4kIvwZFcc1ux5kC9
LuDe83WWtMy6IJzJqyB7qYnbZbm3OcM18N3OEeilRpY9pQXsXBGj30Y+Ixo3NAkelvy4rA9CQTKB
Ta+ogZYVyzU2UQkAMLOcSVkT5GvfepsM4hk9omjTcwPbnrrmJfFKrc1lJOTHnJ42K3xJDru5Httf
nkiGdvJKieWZnF85ljtsItkYxXyPl/XCmcejLxmkqCRG3mvw831Z8WZblGR+jQhLZQGYe85CPD89
myLraA4kdyiFOrFJWRpOlZY4r8ALfDIHvDIhE+PGAwC+lXwcywIFDGBTdtV4AawqVVsxUgoAVjk1
3EOi+pL75+7K0qyn8YyVI61wYCuoBa0SamXHAjOB5Hv3grUtxGKi2BIZlqIbcpzcf/rHn8hkYjYW
M8m44WGfV9TONcuIBu9ezu5kqJb+BDRH0YanQZ24Lp2acbbX2gusY9aEC+UbC0Vli836ef+W5C1a
OzNpf9zjPnHRqWICAJ6VfB5LQAAJvJu+JrJBjsyKFbWCyBIAN8pvKl7klC/5zo11wnS/OrR8Ahdr
hTOSglbqR4aEjrRW07ZglYOFWAWIKfZcjyCdV2iMwcFFATALK0w9ijkdqMXDdC5YVRJh5x2jWoJm
uLVJR72dpcskPxKD+5Qroj/Cgex6PCe/x2I6RQ0xyAn6nqKo0Q5AUU+k5tR07VOailnMWeEeCyGk
pFwRCf6V/Lj2AQZo4F7wtUUuIMVEA62KkgFAUw0iTbVLqXuONfrPAp8SJX5kvQ9mmI/pmgF/6sqF
5XiZmtXmpL0efx4Zlvv9XlLr3uv3iKWhgOzT0F4+0WJDFRLCilRzT6JQ/jsmv6nxkB7U99mq7CSB
rYnljfOXnGSMAVaSK2zuss9CwBYslFmOiNhViRkwTGeQ3EIIBiCZJVuZBXwH/pV8XaY7aiCaRnD2
mDMzAUAASMo36tooAQDMkQ/TvphI3H9rgcKWCydhTnU1Egsi0F8qd5LSByEY3dEIWnPWVPRTbUKP
MIfzgfWDsvMJZZFWIsmQpTULOpnZwbP0OOwImJwRu6YzNwxZ426HyhDqPtCy1K+raoHJ7cyOzqfP
Rn78RTR5QJTIo43Ct7eRaSSBSG4AHv6VvB3nvTkDhjXejdzC7IJUFb2xFUkGAEuch28/y2QZ8puy
92Mv5/3bHMP9ulooStn0gGAB7mbFrswJzmIBh0WJYOfqfSHZk0fmM1EjFD04JE43Ty3fzj27+iyO
wuL1nFuaQZXqXNhtWdXCmLvy+r6//rq1knQ4RwGRScYkqImTjic6O7kflU/9zwq5pKDJjrbn83lc
uXxHorUy6ALHjnZoXbCgTAD+lVzr6hdeODA+yEiY7rrRYfWtWBxlokgmtgEAwI7HF/s4dVsPy7Ud
cb5x+OHUY/BZ1Sn9vD8DRTf1fyoB1ePxj9ouEQRuzoQLvh5HwPw5Hmund2RGnDVWOzC898f+4kjM
/2j6T/SwdcjCIgWJwak2BmUH8XvHd50y0IFdkRmUYCRoA3YuUZFIOW5wajuVOrBdunlVRn1/AQD+
lVzjLOF9GeqojF9Lv4wuRdJE9cjOdj0HPQTmAALdbbI01QIAgPGtZ9LFdKW/HnTa6x632IxgeN94
jYaKpu+kRLn3uU/oB8P3ZnFdnHljfBPWWHQzuns2aj0nACbNmm3N6THjKOpInWDjz2YvAaQRwKtJ
JB4aWqNGL5EwbAH4zSgMRDSKv+iqWgKEgafp3umCrpc33/zjpjtJAQAelry0Rb8f0JCNscrNSgdG
4bYxE77ulFAhABwglyX6hEBSAOq41LDGJl1ilXpAC20HKqXN6zFf300Jr3qdtfqwAW3ZnyuUGRNN
T5Y9D9fF9eGw+5dFFPNhitPbTRIK5CQY2RKGt2SWJtlifWx0pBj0SgoE1RO2U2BstkpvD5yCTkCZ
x7bhZy0bpRS4UxT8ODMrzqIx6eQ5piNPlRIAcDaqByvFoTJwJAQAD/6V7NP5PRvnWZ2S5VLqjYIr
AEAEIzVAFieVaCIJQVIAQAHM9L4bbk+uKroUmEkxNJddnr8+UJPXBiH1PaifBUm/R6JAamjrpYf1
eW7hiOdBrhrkiH+JDwyHY7NId8stU1Vwypmi+cl5iDZcuq8zWEnEjslLp3TKw97iMQLVvTFzdg1U
SgSX+vQTM15yVtsIHlrGflMxZqIx5+LCLlejW+e9OAIMnZDC4pa6HylwhGbpAP6VXOr2V4NxR60Y
PGSQwci/AgBIdBJAryQb4yNLCgD0CSAxyLYjkluMMQKGZMHV+evqmpGsKKdlVp94eu8PBK4BICaI
p/ZtKeY6YT1Y7DZ98CERgbIKnqiLR5u95yU6gCspNGAUrFQ3ajY1NF291iRzp+VaLq8VWQKJruSa
0o8CRppJXP5SVTENC1lZ7Ifkp/f8KhHWYmtJ9hwVZAXkPGNWKUNKPB6f8wcaAlUAHpa89/nfc+PZ
a4VcEFGETwsA0INYrtHIkgIAewYAT2JS3V2Ztpw1iqg313rhF9X6WTiLYa6JhCNa6lO7qISRmkbl
IawRjpwmY/90+FknHASqENEUufFWCslTVajvKkxU87oLfnd4KFM4rBTpKVu1FDMzqoEqoxVQXMhl
NU/ryper7u0m/eadn3uizqUDH+id1DfiuzGATXO3YmkDEYcwWp8xwEyHEh0AHpa8TdN3t85eBUk6
2ZcWACApYzWohMMAAOIIAEqVVC7OeVatrwg5H8++75FrLhHtZtx+mP3JYEIwCbB8CVsrAT2bXUJB
Qe6P9QVPzt+5yN0T8X57uMmMQl2CEF2WXvryq+7M48wgc5gw7H43KFR93X1F/jKE1KNjKRAHl68P
WK/whaEDxw61Rse1sPfkgm0bMpWNU3xY1dubzVCYuvecd4u7EETHh4g6WAIelnzs/TuFU3olJ+31
6pcWAKCqrHUrkpICAF0FAAhhfrWE5lAJwYhVGjVkdE0UDOZty/3KWSMoU3OFHVa+osukzAjPWNtg
uxc36xQRwIYpHUAkiUwMNY9d1yxcuKi+IiFYMSQYkFiddoxDxklHG7on5FzRfXMiiLM4PYVVfHvy
YrMKbVV+gVktrqUJ3y3H5YcW2Ha0z3bXrWQDmvEnDpgLrUhDmuT23qfvCg0APpb8dfSvZwoWxYT3
AE8NAGBOZGutDSqSDACA8r7nBOtaBaBGWVLzQohTrx41ddaf1SMMCdn6JGH3BX0zmTKmXUvERoP/
6WBWytH+aCMYjf2Ztk0MiEx4yxMp7FU5nIiaCPzIalR7WcMuVVIjQfzsdZypOh/twkH8h9ioXXw/
htMXOuzZkv0g1J+hkhnr+RCZfkMprIa6qV69P23XhwTz/wgaAD6W/O+sP0oBG1CZWEkASgEAAG9z
OgDkrxF1Xoc3ARjDbaOyJNbVEcD/NmfDUp2H/fZmYQOAR61vbAirzkuq7k6cVcEDQ1AFAA4=
B64EOF
cat > $A/usr/bin/mslm-startup-sound <<'SSEOF'
#!/bin/sh
C="$HOME/.config/mslm/startup-sound"
case "$1" in
  get) cat "$C" 2>/dev/null || echo on; exit 0 ;;
  set) mkdir -p "$HOME/.config/mslm"; echo "$2" > "$C"; exit 0 ;;
esac
[ "$(cat "$C" 2>/dev/null)" = "off" ] && exit 0
# live ISO session: play only after the user is logged in, once per session (autostart runs once)
F=/usr/share/mslm/sounds/salawat.ogg
sleep 4
for i in 1 2 3 4 5 6; do
  if command -v pw-play >/dev/null 2>&1; then pw-play "$F" && exit 0
  elif command -v paplay >/dev/null 2>&1; then paplay "$F" && exit 0
  else exit 0; fi
  sleep 2
done
exit 0
SSEOF
chmod 755 $A/usr/bin/mslm-startup-sound
printf '[Desktop Entry]\nType=Application\nName=MSLM startup salawat\nExec=/usr/bin/mslm-startup-sound\nX-KDE-autostart-after=panel\n' > $A/etc/xdg/autostart/mslm-startup-sound.desktop
sed -i 's|^file_permissions=(|file_permissions=(\n  ["/usr/bin/mslm-startup-sound"]="0:0:755"|' profile/profiledef.sh
# every other sound off: no login sound event, no sound theme for notifications
mkdir -p $A/etc/xdg
printf '[Event/startkde]\nAction=\n\n[Event/logout]\nAction=\n' > $A/etc/xdg/plasma_workspace.notifyrc
printf '\n[Sounds]\nEnable=false\nTheme=none\n' >> $A/etc/xdg/kdeglobals

# ---- MSLM Glass: Plasma theme (translucent), look-and-feel with centered floating dock, Firefox policy, glass profile
# Tunable values (Azure spec): fill 55%, blur 40px (kwin), border white 18%, radius 18px
GLASS_FILL=0.55
GLASS_BORDER=0.18
P=$A/usr/share/plasma
mkdir -p $P/desktoptheme/mslm-glass/widgets $P/desktoptheme/mslm-glass/dialogs $P/desktoptheme/mslm-glass/translucent/widgets $P/desktoptheme/mslm-glass/translucent/dialogs
cat > $P/desktoptheme/mslm-glass/metadata.json <<'XEOF'
{"KPlugin":{"Id":"mslm-glass","Name":"MSLM Glass","Description":"Translucent glass theme for MSLM OS","Authors":[{"Name":"MSLM OS"}],"License":"GPL-2.0+"},"X-Plasma-API":"5.0"}
XEOF
cat > $P/desktoptheme/mslm-glass/colors <<'XEOF'
[Colors:Window]
BackgroundNormal=14,38,30
ForegroundNormal=238,243,241
[Colors:View]
BackgroundNormal=14,38,30
ForegroundNormal=238,243,241
[Colors:Button]
BackgroundNormal=24,60,46
ForegroundNormal=238,243,241
[Colors:Complementary]
BackgroundNormal=14,38,30
ForegroundNormal=238,243,241
[Colors:Selection]
BackgroundNormal=212,162,76
ForegroundNormal=26,19,6
[Colors:Tooltip]
BackgroundNormal=14,38,30
ForegroundNormal=238,243,241
XEOF
# one frame SVG used for panel, dialogs/menus, tooltips; 3x3 pieces, 18px corners
mkframe() { cat > "$1" <<SEOF
<svg xmlns="http://www.w3.org/2000/svg" width="60" height="60" viewBox="0 0 60 60">
 <defs><style>.f{fill:#0e2a20;fill-opacity:$GLASS_FILL;stroke:none}.b{fill:none;stroke:#ffffff;stroke-opacity:$GLASS_BORDER;stroke-width:1}</style></defs>
 <rect id="hint-top-margin" width="6" height="6" fill="none"/><rect id="hint-bottom-margin" width="6" height="6" fill="none"/>
 <rect id="hint-left-margin" width="6" height="6" fill="none"/><rect id="hint-right-margin" width="6" height="6" fill="none"/>
 <rect id="center" class="f" x="20" y="20" width="20" height="20"/>
 <g id="top"><rect class="f" x="20" y="0" width="20" height="20"/><path class="b" d="M20 .5H40"/></g>
 <g id="bottom"><rect class="f" x="20" y="40" width="20" height="20"/><path class="b" d="M20 59.5H40"/></g>
 <g id="left"><rect class="f" x="0" y="20" width="20" height="20"/><path class="b" d="M.5 20V40"/></g>
 <g id="right"><rect class="f" x="40" y="20" width="20" height="20"/><path class="b" d="M59.5 20V40"/></g>
 <g id="topleft"><path class="f" d="M20 20V0H18A18 18 0 0 0 0 18V20Z"/><path class="b" d="M20 .5H18A17.5 17.5 0 0 0 .5 18V20"/></g>
 <g id="topright"><path class="f" transform="translate(40 0)" d="M0 20V0H2A18 18 0 0 1 20 18V20Z"/><path class="b" d="M40 .5H42A17.5 17.5 0 0 1 59.5 18V20"/></g>
 <g id="bottomleft"><path class="f" transform="translate(0 40)" d="M20 0V20H18A18 18 0 0 1 0 2V0Z"/><path class="b" d="M.5 40V42A17.5 17.5 0 0 0 18 59.5H20"/></g>
 <g id="bottomright"><path class="f" transform="translate(40 40)" d="M0 0V20H2A18 18 0 0 0 20 2V0Z"/><path class="b" d="M59.5 40V42A17.5 17.5 0 0 1 42 59.5H40"/></g>
</svg>
SEOF
}
for f in widgets/panel-background widgets/tooltip dialogs/background widgets/menu translucent/widgets/panel-background translucent/dialogs/background; do mkframe "$P/desktoptheme/mslm-glass/$f.svg"; done
# look-and-feel: centered floating dock, wallpaper set at first start, glass theme
LF=$P/look-and-feel/org.mslm.glass/contents
mkdir -p $LF/layouts
cat > $P/look-and-feel/org.mslm.glass/metadata.json <<'XEOF'
{"KPlugin":{"Id":"org.mslm.glass","Name":"MSLM Glass","Description":"MSLM OS glass look","Authors":[{"Name":"MSLM OS"}],"License":"GPL-2.0+"},"KPackageStructure":"Plasma/LookAndFeel","X-Plasma-APIVersion":"2"}
XEOF
cat > $LF/defaults <<'XEOF'
[kdeglobals][General]
ColorScheme=MSLMGreenGold
[kdeglobals][KDE]
widgetStyle=Breeze
[kdeglobals][Icons]
Theme=MSLM
[plasmarc][Theme]
name=mslm-glass
XEOF
cat > $LF/layouts/org.kde.plasma.desktop-layout.js <<'XEOF'
var desk = desktops()[0];
desk.wallpaperPlugin = "org.kde.image";
desk.currentConfigGroup = ["Wallpaper", "org.kde.image", "General"];
desk.writeConfig("Image", "file:///usr/share/muslim/wallpaper.jpg");
var panel = new Panel();
panel.location = "bottom";
panel.height = 52;
panel.alignment = "center";
panel.lengthMode = "fit";
panel.floating = true;
panel.addWidget("org.kde.plasma.kickoff");
panel.addWidget("org.kde.plasma.icontasks");
panel.addWidget("org.kde.plasma.systemtray");
panel.addWidget("org.kde.plasma.digitalclock");
XEOF
# make it the default look-and-feel and theme for every user
mkdir -p $A/etc/xdg
cat >> $A/etc/xdg/kdeglobals <<'XEOF'

[KDE]
LookAndFeelPackage=org.mslm.glass

[Icons]
Theme=MSLM
XEOF
# MSLM is the active icon theme for Qt and GTK; index.theme inherits breeze,hicolor so undrawn names still resolve
mkdir -p $A/etc/gtk-3.0 $A/etc/gtk-4.0 $A/home/muslim/.config/gtk-3.0 $A/home/muslim/.config/gtk-4.0
printf '[Settings]\ngtk-icon-theme-name=MSLM\n' > $A/etc/gtk-3.0/settings.ini
printf '[Settings]\ngtk-icon-theme-name=MSLM\n' > $A/etc/gtk-4.0/settings.ini
printf '[Settings]\ngtk-icon-theme-name=MSLM\n' > $A/home/muslim/.config/gtk-3.0/settings.ini
printf '[Settings]\ngtk-icon-theme-name=MSLM\n' > $A/home/muslim/.config/gtk-4.0/settings.ini
# ---- Fonts per Azure's font note (FORK BRANCH, UNTESTED, additive): DejaVu Sans 10 pt UI, DejaVu Sans Mono, window titles bold,
# Arabic text prefers Noto Sans Arabic (both from ttf-dejavu / noto-fonts, already installed above). Never checked on a real display.
cat >> $A/etc/xdg/kdeglobals <<'FEOF'

[General]
font=DejaVu Sans,10,-1,5,400,0,0,0,0,0,0,0,0,0,0,1
menuFont=DejaVu Sans,10,-1,5,400,0,0,0,0,0,0,0,0,0,0,1
toolBarFont=DejaVu Sans,10,-1,5,400,0,0,0,0,0,0,0,0,0,0,1
smallestReadableFont=DejaVu Sans,9,-1,5,400,0,0,0,0,0,0,0,0,0,0,1
fixed=DejaVu Sans Mono,10,-1,5,400,0,0,0,0,0,0,0,0,0,0,1

[WM]
activeFont=DejaVu Sans,10,-1,5,700,0,0,0,0,0,0,0,0,0,0,1
FEOF
mkdir -p $A/etc/fonts/conf.d
cat > $A/etc/fonts/conf.d/61-mslm-arabic.conf <<'FEOF'
<?xml version="1.0"?>
<!DOCTYPE fontconfig SYSTEM "urn:fontconfig:fonts.dtd">
<fontconfig>
  <!-- MSLM (fork, untested): Arabic text prefers Noto Sans Arabic, Latin stays DejaVu Sans -->
  <match target="pattern"><test name="lang" compare="contains"><string>ar</string></test><test name="family"><string>sans-serif</string></test>
    <edit name="family" mode="prepend" binding="strong"><string>Noto Sans Arabic</string></edit></match>
  <alias><family>sans-serif</family><prefer><family>DejaVu Sans</family></prefer></alias>
  <alias><family>monospace</family><prefer><family>DejaVu Sans Mono</family></prefer></alias>
</fontconfig>
FEOF
grep -q '^Theme=MSLM$' $A/etc/xdg/kdeglobals && echo "MSLM ICONS: kdeglobals Theme=MSLM, gtk3+gtk4 set, $(find $A/usr/share/icons/MSLM -type f | wc -l) files, inherits $(sed -n 's/^Inherits=//p' $A/usr/share/icons/MSLM/index.theme)"
printf '[Theme]\nname=mslm-glass\n' > $A/etc/xdg/plasmarc
# KWin: blur on, compositing on (glass profile script adjusts per machine)
cat > $A/etc/xdg/kwinrc <<'XEOF'
[Plugins]
blurEnabled=true
[Effect-blur]
BlurStrength=10
NoiseStrength=2
XEOF
# glass profile: Full (blur) on machines with GPU and more than ~2.5 GB RAM, Light (no blur) otherwise; per-user
cat > $A/usr/bin/mslm-glass <<'GEOF'
#!/bin/bash
# mslm-glass auto|full|light|off   (per user, no root)
mode=${1:-auto}
if [ "$mode" = auto ]; then
  ram=$(awk '/MemTotal/{print int($2/1024)}' /proc/meminfo)
  soft=0; (glxinfo -B 2>/dev/null | grep -qi 'llvmpipe\|softpipe') && soft=1
  if [ "$soft" = 1 ] || [ "$ram" -lt 2600 ]; then mode=light; else mode=full; fi
fi
case $mode in
  full)  blur=true;  comp=true ;;
  light) blur=false; comp=true ;;
  off)   blur=false; comp=false ;;
  *) echo "usage: mslm-glass auto|full|light|off" >&2; exit 1 ;;
esac
kwriteconfig6 --file kwinrc --group Plugins --key blurEnabled $blur
kwriteconfig6 --file kwinrc --group Compositing --key Enabled $comp
mkdir -p "$HOME/.config/mslm"; echo "$mode" > "$HOME/.config/mslm/glass"
qdbus6 org.kde.KWin /KWin reconfigure >/dev/null 2>&1 || true
echo "$mode"
GEOF
chmod 755 $A/usr/bin/mslm-glass
sed -i 's|^file_permissions=(|file_permissions=(\n  ["/usr/bin/mslm-glass"]="0:0:755"|' profile/profiledef.sh
printf '[Desktop Entry]\nType=Application\nName=MSLM glass profile\nExec=/bin/sh -c "[ -f $HOME/.config/mslm/glass ] || /usr/bin/mslm-glass auto"\nX-KDE-autostart-phase=1\n' > $A/etc/xdg/autostart/mslm-glass-profile.desktop
# Firefox: no first-run pages, no telemetry, fewer content processes
mkdir -p $A/etc/firefox/policies
cat > $A/etc/firefox/policies/policies.json <<'XEOF'
{"policies":{"DisableTelemetry":true,"DisablePocket":true,"DisableFirefoxStudies":true,"OverrideFirstRunPage":"","OverridePostUpdatePage":"","DontCheckDefaultBrowser":true,"NoDefaultBookmarks":true,"Preferences":{"dom.ipc.processCount":{"Value":2,"Status":"default"},"browser.shell.checkDefaultBrowser":{"Value":false,"Status":"default"},"browser.translations.automaticallyPopup":{"Value":false,"Status":"default"}}}}
XEOF

# ---- MSLM themes: data-driven (theme.json per theme). Bundled in the ISO: the ones listed as "bundled" in themes/index.json
mkdir -p $A/usr/share/mslm/themes /tmp/th
tar xJf mslm-themes.tar.xz -C /tmp/th
cp /tmp/th/themes/index.json $A/usr/share/mslm/themes/index.json
python3 - $A/usr/share/mslm/themes/index.json <<'PY'
import json,sys
p=sys.argv[1]; d=json.load(open(p))
d["default"]="black"
d["order"]=["black","white"]+[i for i in d["order"] if i not in ("black","white")]
d["bundled"]=d["order"]
json.dump(d,open(p,"w"))
PY
for t in $(python3 -c "import json;print(' '.join(json.load(open('$A/usr/share/mslm/themes/index.json'))['bundled']))"); do cp -r /tmp/th/themes/$t $A/usr/share/mslm/themes/$t; done
cat > $A/usr/bin/mslm-theme <<'TEOF'
#!/usr/bin/env python3
# mslm-theme list | current | apply <id>      (per user, no root; themes are data in /usr/share/mslm/themes/<id>/theme.json)
import json, os, sys, subprocess, shutil, re
T = os.environ.get("MSLM_T","/usr/share/mslm/themes")
H = os.environ.get("MSLM_H",os.path.expanduser("~"))
def rgb(h): h = h.lstrip("#"); return [int(h[i:i+2], 16) for i in (0, 2, 4)]
def mix(a, b, t): return [round(x + (y - x) * t) for x, y in zip(a, b)]
def s(c): return ",".join(str(int(x)) for x in c)
def load(i): return json.load(open(f"{T}/{i}/theme.json"))
def installed():
    idx = json.load(open(f"{T}/index.json"))
    return [i for i in idx["order"] if os.path.isdir(f"{T}/{i}")], idx["default"]
def scheme(i, d):
    bg, sf, pr, ac = (rgb(d[k]) for k in ("bg", "sf", "pr", "ac"))
    light = d.get("light", False)
    fg = [30, 24, 24] if light else [238, 243, 241]
    dim = mix(fg, bg, 0.45)
    selfg = [255, 255, 255] if sum(pr) < 380 else [20, 14, 10]
    def sect(name, back, alt):
        return (f"[Colors:{name}]\nBackgroundAlternate={s(alt)}\nBackgroundNormal={s(back)}\nDecorationFocus={s(pr)}\n"
                f"DecorationHover={s(pr)}\nForegroundActive={s(ac)}\nForegroundInactive={s(dim)}\nForegroundLink={s(ac)}\n"
                f"ForegroundNegative=255,92,108\nForegroundNeutral=240,180,60\nForegroundNormal={s(fg)}\n"
                f"ForegroundPositive=60,200,120\nForegroundVisited={s(ac)}\n")
    view = mix(bg, sf, 0.35)
    out = sect("Window", bg, mix(bg, sf, 0.5)) + "\n" + sect("View", view, mix(view, sf, 0.4)) + "\n"
    out += sect("Button", sf, mix(sf, pr, 0.2)) + "\n" + sect("Complementary", bg, sf) + "\n"
    out += sect("Tooltip", bg, sf) + "\n"
    sel = sect("Selection", pr, mix(pr, bg, 0.2)).replace(f"ForegroundNormal={s(fg)}", f"ForegroundNormal={s(selfg)}")
    out += sel + "\n"
    out += "[General]\nColorScheme=MSLM-%s\nName=MSLM %s\n\n[KDE]\ncontrast=4\n\n[WM]\nactiveBackground=%s\nactiveForeground=%s\ninactiveBackground=%s\ninactiveForeground=%s\n" % (i, d.get("name", i), s(bg), s(fg), s(bg), s(dim))
    return out
def sh(*a):
    try: subprocess.run(a, check=False, stdout=subprocess.DEVNULL, stderr=subprocess.DEVNULL)
    except OSError: pass
def tuned():
    try: return json.load(open(f"{H}/.config/mslm/tune.json"))
    except Exception: return {}
def glass(d):
    # glass theme recoloured with this theme's surface colour and the user's tuned fill
    src = os.environ.get("MSLM_G", "/usr/share/plasma/desktoptheme/mslm-glass"); dst = f"{H}/.local/share/plasma/desktoptheme/mslm-glass-user"
    if not os.path.isdir(src): return
    shutil.rmtree(dst, ignore_errors=True); shutil.copytree(src, dst)
    surf = d.get("surface", d["bg"]).lower(); border = "#000000" if d.get("light") else "#ffffff"
    fill = float(tuned().get("fill", d.get("glass_fill", 0.55)))
    for r, _, fs in os.walk(dst):
        for f in fs:
            if f.endswith(".svg"):
                q = os.path.join(r, f); t = open(q).read()
                t = t.replace("#0e2a20", surf).replace("stroke:#ffffff", "stroke:" + border)
                t = re.sub(r"(\.f\{fill:#[0-9a-f]+;fill-opacity:)[0-9.]+", lambda m: m.group(1) + str(fill), t)
                open(q, "w").write(t)
    m = json.load(open(dst + "/metadata.json")); m["KPlugin"]["Id"] = "mslm-glass-user"; json.dump(m, open(dst + "/metadata.json", "w"))
    sh("kwriteconfig6", "--file", "plasmarc", "--group", "Theme", "--key", "name", "mslm-glass-user")
def tune(blur, fill):
    blur = max(0, min(80, int(blur))); fill = max(0.1, min(0.9, float(fill)))
    os.makedirs(f"{H}/.config/mslm", exist_ok=True)
    json.dump({"blur_px": blur, "fill": fill}, open(f"{H}/.config/mslm/tune.json", "w"))
    sh("kwriteconfig6", "--file", "kwinrc", "--group", "Effect-blur", "--key", "BlurStrength", str(max(1, min(15, round(blur / 6)))))
    sh("qdbus6", "org.kde.KWin", "/KWin", "reconfigure")
    p = f"{H}/.config/mslm/theme"; cur = open(p).read().strip() if os.path.exists(p) else installed()[1]
    glass(load(cur)); print(json.dumps({"blur_px": blur, "fill": fill}))
def apply(i):
    ids, _ = installed()
    if i not in ids: sys.exit("unknown theme: " + i)
    d = load(i)
    if d.get("scheme"): name = d["scheme"]
    else:
        name = "MSLM-" + i
        p = f"{H}/.local/share/color-schemes"; os.makedirs(p, exist_ok=True)
        open(f"{p}/{name}.colors", "w").write(scheme(i, d))
    sh("plasma-apply-colorscheme", name)
    w = f"{T}/{i}/wallpaper.jpg"
    if os.path.exists(w): sh("plasma-apply-wallpaperimage", w)
    glass(d)
    os.makedirs(f"{H}/.config/mslm", exist_ok=True); open(f"{H}/.config/mslm/theme", "w").write(i + "\n")
    # UNTESTED: only when the login theme differs from the one SDDM already has, ask the root helper (no second argument, no path).
    try:
        cur = ""
        try:
            for ln in open("/etc/sddm.conf.d/10-mslm-theme.conf", encoding="utf8"):
                if ln.startswith("Current="): cur = ln.strip()[8:]
        except OSError: pass
        if cur != "mslm-" + i:
            r = subprocess.run(["pkexec", "/usr/bin/mslm-sddm-theme", i], capture_output=True, text=True, timeout=60)
            if r.returncode != 0: print("mslm-theme: login screen theme not changed: " + ((r.stderr or r.stdout).strip() or "exit %d" % r.returncode), file=sys.stderr)
    except Exception as e: print("mslm-theme: login screen theme not changed: %s" % e, file=sys.stderr)
    print(i)
c = sys.argv[1] if len(sys.argv) > 1 else "list"
if c == "list":
    ids, dflt = installed()
    for i in ids:
        d = load(i); d.update({"id": i, "name": d.get("name", i), "default": i == dflt})
        print(json.dumps(d, ensure_ascii=False))
elif c == "current":
    p = f"{H}/.config/mslm/theme"; print(open(p).read().strip() if os.path.exists(p) else installed()[1])
elif c == "apply" and len(sys.argv) > 2: apply(sys.argv[2])
elif c == "tune" and len(sys.argv) > 3: tune(sys.argv[2], sys.argv[3])
elif c == "get-tune": t = tuned(); print(json.dumps({"blur_px": t.get("blur_px", 40), "fill": t.get("fill", 0.55)}))
else: sys.exit("usage: mslm-theme list|current|apply <id>|tune <blur> <fill>|get-tune|tune <blur_px> <fill>|get-tune")
TEOF
chmod 755 $A/usr/bin/mslm-theme
# ---- SDDM follows the chosen theme (FORK BRANCH ONLY, UNTESTED, never run, greeter themes other than black never booted).
# Root helper, whitelisted like mslm-locale: only writes the Current= line, only for an installed /usr/share/sddm/themes/mslm-<id>. GRUB is NOT touched.
cat > $A/usr/bin/mslm-sddm-theme <<'SEOF'
#!/bin/sh
# mslm-sddm-theme <theme-id>
[ "$#" -eq 1 ] || { echo "one theme id only" >&2; exit 1; }
case "$1" in ""|-*|*[!a-z0-9-]*) echo "bad theme id" >&2; exit 1;; esac
[ ${#1} -le 40 ] || exit 1
[ -f "/usr/share/sddm/themes/mslm-$1/Main.qml" ] || { echo "no sddm theme mslm-$1" >&2; exit 1; }
mkdir -p /etc/sddm.conf.d
printf '[Theme]\nCurrent=mslm-%s\n' "$1" > /etc/sddm.conf.d/10-mslm-theme.conf
SEOF
chmod 755 $A/usr/bin/mslm-sddm-theme
cat > $A/usr/share/polkit-1/actions/org.mslm.sddmtheme.policy <<'PEOF'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE policyconfig PUBLIC "-//freedesktop//DTD PolicyKit Policy Configuration 1.0//EN" "http://www.freedesktop.org/standards/PolicyKit/1/policyconfig.dtd">
<policyconfig>
  <action id="org.mslm.sddmtheme.run">
    <description>Set the MSLM login screen theme</description>
    <message>Authentication is required to change the login screen theme</message>
    <defaults><allow_any>no</allow_any><allow_inactive>no</allow_inactive><allow_active>auth_admin_keep</allow_active></defaults>
    <annotate key="org.freedesktop.policykit.exec.path">/usr/bin/mslm-sddm-theme</annotate>
  </action>
</policyconfig>
PEOF
cat > $A/usr/share/polkit-1/rules.d/49-mslm-sddmtheme.rules <<'REOF'
polkit.addRule(function(action, subject) {
  if (action.id == "org.mslm.sddmtheme.run" && subject.active && subject.local && subject.isInGroup("wheel")) { return polkit.Result.YES; }
});
REOF
sed -i 's|^file_permissions=(|file_permissions=(\n  ["/usr/bin/mslm-sddm-theme"]="0:0:755"|' profile/profiledef.sh
cp $A/usr/share/mslm/themes/black/wallpaper.jpg $A/usr/share/muslim/wallpaper.jpg 2>/dev/null || true  # default theme is Black (user decision 7:07 AM Nov 28)
sed -i 's|^file_permissions=(|file_permissions=(\n  ["/usr/bin/mslm-theme"]="0:0:755"|' profile/profiledef.sh

# ---- ISO build: the work dir and the ISO output must not compete for the same device.
# This runner has one 72 GB device: `overlay 72G 61G 12G /` and `/dev/root 72G 61G 12G /mnt` are the same
# filesystem, so putting the work dir on / and the ISO on /mnt does not separate them. Run #51 showed it: with
# 11.5 GB free, the work dir grew to about 7.7 GB, leaving 1966 MiB for a 2.2 GB image and xorriso refused it.
# So the work dir stays where mkarchiso is told (./work) and the ISO goes to a RAM-backed tmpfs, which is a
# genuinely separate filesystem. Once mkarchiso returns the work dir is dead weight, so drop it before the ISO
# is moved onto /mnt/out, which is what the release step reads.
rm -rf /home/builder/calamares /tmp/th /tmp/brand /tmp/mslm-pkg-src /tmp/mslm-src 2>/dev/null || true
pacman -Sc --noconfirm >/dev/null 2>&1 || true
free_mb() { df -Pk "$1" 2>/dev/null | awk 'NR==2{print int($4/1024)}'; }
mkdir -p work /mnt/out /out
ISO_TMPFS=0
if mount -t tmpfs -o size=4G,mode=0755 tmpfs /out 2>/dev/null; then
  ISO_TMPFS=1
  ISO_OUT=/out
  echo "MSLM ISO: tmpfs mounted at /out (4G), writing the ISO there"
else
  ISO_OUT=/mnt/out
  echo "MSLM ISO: tmpfs unavailable, writing to /mnt/out"
fi
echo "MSLM ISO: work dir ./work, output $ISO_OUT"
df -h / /mnt /out | cat
echo "MSLM ISO: free before write: / $(free_mb /) MiB, /mnt $(free_mb /mnt) MiB, $ISO_OUT $(free_mb "$ISO_OUT") MiB"
mkarchiso -v -w work -o "$ISO_OUT" profile
ls -lh "$ISO_OUT"
if [ "$ISO_TMPFS" = 1 ]; then
  rm -rf work
  mkdir -p /mnt/out
  mv "$ISO_OUT"/*.iso /mnt/out/
  ISO_OUT=/mnt/out
fi
ls -lh "$ISO_OUT"
ls "$ISO_OUT"/*.iso > /mnt/iso-path
# the release step reads /mnt/iso-path and uploads that exact file: prove it exists and is not empty
test -s "$(cat /mnt/iso-path)"
echo "MSLM ISO: release asset source ok: $(du -h "$(cat /mnt/iso-path)" | cut -f1) at $(cat /mnt/iso-path)"

