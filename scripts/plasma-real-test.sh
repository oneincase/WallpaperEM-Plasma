#!/usr/bin/env bash
# 在**真 plasmashell** 里把本插件选为桌面壁纸，验证两件决定性的事：
#
#   1) 帧真的被画到了桌面上，而且**序号一变就换帧**（说明帧是插件按契约拿的，不是一张静态图）；
#   2) 桌面图标 / 面板**没有被盖住**。
#
# 第 2 点是整个「做成 Plasma 壁纸插件」方案的全部理由：WallpaperEM 的置底窗口路线无法
# 与 Folder View 图层共存（P1 系列实测），而壁纸插件天然待在图标图层之下。
#
# 两种跑法（自动选）：
#   * 复用现有会话：若 $SESS_DISP（默认 :0）上有 plasmashell + 桌面窗口，就直接在**活的桌面**上测，
#     不新起合成器、不杀任何进程、跑完还原壁纸。这是最强的取证。
#   * 无活会话时：自起 Xvfb(:98) + kwin_x11 + plasmashell。
#     （注意：plasmashell 要独占会话总线上的 org.kde.plasmashell，已有实例在跑时新实例会立刻退出，
#      所以这条路径只在确实没有 plasmashell 时走。）
#
# 做法（对照实验，避开「目测像不像」）：
#   * 基线：org.kde.image 铺一张**纯洋红**图 → 截图 BASE。非洋红像素 = 图标 + 面板。
#   * 换成本插件，帧文件同样是纯洋红 → 截图 PLUG。
#   * 断言：PLUG 洋红占比达标，且 BASE/PLUG 的「非洋红掩码」逐像素几乎相同（图标没被盖）。
#   * 再把帧换成纯青并推进序号 → 桌面必须变青。只有「插件真在按序号取帧」才能通过。
#
# 与 verify.sh 的分工：verify.sh 证 QML 单元行为（Xvfb + qmlscene + 帧泵）；
# 本脚本证集成行为（plasmashell 认包、认配置键、帧落到桌面、图标仍在）。
#
# 用法：bash scripts/plasma-real-test.sh
#   SESS_DISP=:0  指定要复用的活会话 display（默认 :0）
#   DISP=:98      无活会话时自起的 Xvfb display
#   KEEP=1        跑完不还原壁纸、不卸载（调试用）
# 退出码：0 = 全部断言通过；1 = 有失败。
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG="$(cd "$HERE/.." && pwd)"
PLUGIN_ID="io.github.oneincase.wallpaperem"
QTYPE="Plasma/Wallpaper"
KPT="$(command -v kpackagetool5 || command -v kpackagetool6 || true)"
SESS_DISP="${SESS_DISP:-:0}"
DISP="${DISP:-:98}"
SCREEN="${SCREEN:-1280x800x24}"
KEEP="${KEEP:-0}"
RUNTIME="${XDG_RUNTIME_DIR:-/run/user/$(id -u)}"
LOGDIR="$(mktemp -d /tmp/wem-plasma-real.XXXXXX)"
FRAMEDIR="/dev/shm/wem-real"
MAGENTA="#ff00ff"
CYAN="#00ffff"
FAILED=0
PASSED=0

ok()   { PASSED=$((PASSED+1)); printf '  [ OK ] %s\n' "$*"; }
bad()  { FAILED=$((FAILED+1)); printf '  [FAIL] %s\n' "$*"; }
warn() { printf '  [WARN] %s\n' "$*"; }
say()  { printf '\n=== %s ===\n' "$*"; }

QDBUS=""
for c in qdbus qdbus5 qdbus6 qdbus-qt5 qdbus-qt6; do
  command -v "$c" >/dev/null 2>&1 && { QDBUS="$c"; break; }
done

KWIN_PID=""; PLASMA_PID=""; XVFB_PID=""; INSTALLED=""; REUSE=0; SHOWDESK=0
ORIG_IMAGE=""; W=0; H=0; D=""; CROP=""

cleanup() {
  [ "$SHOWDESK" = 1 ] && DISPLAY="$D" xprop -root -f _NET_SHOWING_DESKTOP 32c -set _NET_SHOWING_DESKTOP 0 >/dev/null 2>&1
  [ "$KEEP" = 1 ] || restore_wallpaper
  [ -n "${PLASMA_PID:-}" ] && kill "$PLASMA_PID" 2>/dev/null
  [ -n "${KWIN_PID:-}" ] && kill "$KWIN_PID" 2>/dev/null
  [ -n "${XVFB_PID:-}" ] && kill "$XVFB_PID" 2>/dev/null
  if [ "$KEEP" != 1 ] && [ -n "${KPT:-}" ] && [ -n "${INSTALLED:-}" ]; then
    "$KPT" --type "$QTYPE" --remove "$PLUGIN_ID" >/dev/null 2>&1
  fi
  printf '\n会话日志留在 %s\n' "$LOGDIR"
  return 0
}
trap cleanup EXIT

# ---- 工具 ---------------------------------------------------------------

# 在 plasmashell 的脚本引擎里执行 JS（官方设置壁纸的路径：plasma-apply-wallpaperimage 用的就是它）
pscript() { "$QDBUS" org.kde.plasmashell /PlasmaShell org.kde.PlasmaShell.evaluateScript "$1" 2>/dev/null; }

shot() { # shot <out.png> [display]
  local out="$1" d="${2:-$D}" i
  for i in 1 2 3; do
    rm -f "$out"
    DISPLAY="$d" import -window root "$out" >/dev/null 2>&1 && [ -s "$out" ] && return 0
    sleep 0.5
  done
  return 1
}

# 颜色占比：$1=图 $2=#rrggbb → 0..1
frac() {
  convert "$1" -fuzz 8% -fill '#ffffff' -opaque "$2" -fill '#000000' +opaque '#ffffff' \
    -colorspace Gray -format '%[fx:mean]' info: 2>/dev/null
}

# 桌面区（整屏去掉面板那条）里的「非某色」像素数
# 注意顺序：必须先把「非目标色」涂白（此时目标色没被动过），再把「仍是目标色」的涂黑。
# 反过来写（先 -opaque 目标色 再 +opaque 目标色）会全白——第一笔已经把目标色改成黑，
# 第二笔的 +opaque 就再也匹配不到它了。这个坑真踩过：非背景像素数虚报成整块面积。
nonpixels() {
  convert "$1" -crop "$CROP" +repage -fuzz 8% -fill '#ffffff' +opaque "$2" \
    -fill '#000000' -opaque "$2" -colorspace Gray -format '%[fx:mean*w*h]' info: 2>/dev/null
}

# 桌面区的「非某色」二值掩码
nonmask() {
  convert "$1" -crop "$CROP" +repage -fuzz 8% -fill '#ffffff' +opaque "$2" \
    -fill '#000000' -opaque "$2" -colorspace Gray "$3" 2>/dev/null
}

write_frame() { # write_frame <#rrggbb> <seq>
  python3 - "$FRAMEDIR/frame.ppm" "$1" "$2" "$W" "$H" <<'PY'
import os, sys
path, color, seq, w, h = sys.argv[1], sys.argv[2].lstrip('#'), int(sys.argv[3]), int(sys.argv[4]), int(sys.argv[5])
r, g, b = (int(color[i:i+2], 16) for i in (0, 2, 4))
with open(path + ".tmp", "wb") as f:
    f.write(b"P6\n%d %d\n255\n" % (w, h))
    f.write(bytes((r, g, b)) * (w * h))
os.replace(path + ".tmp", path)
with open(path.replace("frame.ppm", "frame.seq"), "w") as f:
    f.write("%d\n" % seq)
PY
}

# 读原来壁纸配置，跑完还原
read_orig_wallpaper() {
  local f="$HOME/.config/plasma-org.kde.plasma.desktop-appletsrc"
  [ -f "$f" ] || return 0
  ORIG_IMAGE="$(awk '/^\[Containments\]\[1\]\[Wallpaper\]\[org\.kde\.image\]\[General\]$/{inb=1;next} /^\[/{inb=0} inb&&/^Image=/{sub(/^Image=/,"");print;exit}' "$f")"
}
restore_wallpaper() {
  [ -n "${ORIG_IMAGE:-}" ] || return 0
  pscript "for (var k in desktops()) { var d = desktops()[k]; d.wallpaperPlugin = 'org.kde.image'; d.currentConfigGroup = ['Wallpaper','org.kde.image','General']; d.writeConfig('Image', '$ORIG_IMAGE'); d.writeConfig('FillMode', 2); }" >/dev/null
}

# 在 display 上找第一个 DESKTOP 类型窗口
desktop_window() {
  local d="$1" w
  for w in $(DISPLAY="$d" xprop -root _NET_CLIENT_LIST 2>/dev/null | tr ',' ' ' | tr -d '#'); do
    case "$(DISPLAY="$d" xprop -id "$w" _NET_WM_WINDOW_TYPE 2>/dev/null)" in
      *DESKTOP*) echo "$w"; return 0;;
    esac
  done
  return 1
}

# 面板（DOCK 窗口）几何：回显 "<x> <y> <w> <h>"，找不到返回 1
dock_geometry() {
  local d="$1" w geo
  for w in $(DISPLAY="$d" xprop -root _NET_CLIENT_LIST 2>/dev/null | tr ',' ' ' | tr -d '#'); do
    case "$(DISPLAY="$d" xprop -id "$w" _NET_WM_WINDOW_TYPE 2>/dev/null)" in
      *DOCK*)
        geo="$(DISPLAY="$d" xwininfo -id "$w" 2>/dev/null | awk '
          /Absolute upper-left X/{x=$NF} /Absolute upper-left Y/{y=$NF}
          /Width:/{w=$NF} /Height:/{h=$NF} END{if (w) print x, y, w, h}')"
        [ -n "$geo" ] && { echo "$geo"; return 0; }
        ;;
    esac
  done
  return 1
}

# ---- 0. 前置检查 --------------------------------------------------------
say "0. 前置检查（包目录 $PKG）"
for c in Xvfb kwin_x11 plasmashell xprop xwininfo xdpyinfo import convert python3; do
  command -v "$c" >/dev/null 2>&1 || bad "缺 $c"
done
[ -n "$KPT" ] && ok "kpackagetool: $(basename "$KPT")" || bad "缺 kpackagetool5/6"
[ -n "$QDBUS" ] && ok "qdbus: $QDBUS" || bad "缺 qdbus（无法调用 PlasmaShell 脚本接口）"

BUS="${DBUS_SESSION_BUS_ADDRESS:-}"
[ -z "$BUS" ] && [ -S "$RUNTIME/bus" ] && BUS="unix:path=$RUNTIME/bus"
if [ -n "$BUS" ]; then
  export DBUS_SESSION_BUS_ADDRESS="$BUS"
  ok "用户会话总线 $BUS"
else
  bad "没有真实用户会话总线（KDE 服务需要它；dbus-run-session 私有总线会让 plasmashell 拒绝加载）"
fi
[ "$FAILED" = 0 ] || { echo; echo "前置条件不足，退出"; exit 1; }

read_orig_wallpaper
[ -n "$ORIG_IMAGE" ] && printf '  原壁纸 Image=%s（跑完还原）\n' "$ORIG_IMAGE" || warn "读不到原壁纸配置，跑完不还原"

# ---- 1. 装插件（换壁纸之前就位）-----------------------------------------
say "1. 安装插件"
if "$KPT" --type "$QTYPE" --install "$PKG" >"$LOGDIR/install.log" 2>&1 \
   || "$KPT" --type "$QTYPE" --upgrade "$PKG" >"$LOGDIR/install.log" 2>&1; then
  INSTALLED=1
  ok "安装到 $HOME/.local/share/plasma/wallpapers/$PLUGIN_ID"
else
  bad "安装失败：$(tail -n 3 "$LOGDIR/install.log" | tr '\n' ' ')"
  exit 1
fi

# ---- 2. 选会话：复用活的，或自起一套 -------------------------------------
say "2. 准备会话"
rm -rf "$FRAMEDIR"; mkdir -p "$FRAMEDIR"

if DISPLAY="$SESS_DISP" xdpyinfo >/dev/null 2>&1 && pgrep -x plasmashell >/dev/null 2>&1 \
   && desktop_window "$SESS_DISP" >/dev/null 2>&1; then
  REUSE=1
  D="$SESS_DISP"
  ok "复用活会话 $D（plasmashell pid $(pgrep -x plasmashell | head -1)）；不新起合成器、不动已有进程"
elif [ -n "$(pgrep -x plasmashell || true)" ]; then
  bad "已有 plasmashell 在跑，但 $SESS_DISP 上拿不到桌面窗口。"
  echo "       plasmashell 要独占会话总线名，新实例会立刻退出。请用 SESS_DISP=<它的 display> 复用。"
  exit 1
else
  D="$DISP"
  if ! DISPLAY="$D" xdpyinfo >/dev/null 2>&1; then
    setsid Xvfb "$D" -screen 0 "$SCREEN" +extension GLX +render -noreset >"$LOGDIR/xvfb.log" 2>&1 </dev/null &
    XVFB_PID=$!
    for _ in $(seq 1 40); do DISPLAY="$D" xdpyinfo >/dev/null 2>&1 && break; sleep 0.5; done
    DISPLAY="$D" xdpyinfo >/dev/null 2>&1 && ok "Xvfb $D 就绪" || { bad "Xvfb 起不来"; exit 1; }
  else
    ok "$D 已有 X server，复用"
  fi
  setsid env DISPLAY="$D" XDG_CURRENT_DESKTOP=KDE KDE_FULL_SESSION=true \
    KDE_SESSION_VERSION=5 XDG_SESSION_TYPE=x11 GDK_BACKEND=x11 LIBGL_ALWAYS_SOFTWARE=1 \
    kwin_x11 --replace >"$LOGDIR/kwin.log" 2>&1 </dev/null &
  KWIN_PID=$!
  for _ in $(seq 1 60); do DISPLAY="$D" xprop -root _NET_SUPPORTING_WM_CHECK >/dev/null 2>&1 && break; sleep 0.5; done
  DISPLAY="$D" xprop -root _NET_SUPPORTING_WM_CHECK >/dev/null 2>&1 && ok "KWin 接管 WM" || { bad "KWin 没起来"; tail -5 "$LOGDIR/kwin.log"; exit 1; }
  setsid env DISPLAY="$D" XDG_CURRENT_DESKTOP=KDE KDE_FULL_SESSION=true \
    KDE_SESSION_VERSION=5 XDG_SESSION_TYPE=x11 QT_QPA_PLATFORM=xcb LIBGL_ALWAYS_SOFTWARE=1 \
    plasmashell --no-respawn >"$LOGDIR/plasmashell.log" 2>&1 </dev/null &
  PLASMA_PID=$!
  for _ in $(seq 1 80); do desktop_window "$D" >/dev/null 2>&1 && break; kill -0 "$PLASMA_PID" 2>/dev/null || break; sleep 0.5; done
  desktop_window "$D" >/dev/null 2>&1 && ok "plasmashell 桌面容器就绪" || {
    bad "没等到桌面容器；plasmashell.log 尾部："; tail -12 "$LOGDIR/plasmashell.log" | sed 's/^/      /'; exit 1; }
fi

# 屏幕几何 + 面板带 → 桌面区裁剪框
GEOM="$(DISPLAY="$D" xdpyinfo 2>/dev/null | awk '/dimensions:/{print $2; exit}')"
W="${GEOM%x*}"; H="${GEOM#*x}"
[ -n "$W" ] && [ -n "$H" ] && ok "屏幕 ${W}x${H}" || { bad "拿不到屏幕尺寸（$GEOM）"; exit 1; }
DOCK="$(dock_geometry "$D" || true)"
if [ -n "$DOCK" ]; then
  set -- $DOCK; dx=$1; dy=$2; dw=$3; dh=$4
  if [ $((dy + dh / 2)) -gt $((H / 2)) ]; then CROP="${W}x${dy}+0+0"
  else CROP="${W}x$((H - dh))+0+$dh"; fi
  printf '        面板 %sx%s@(%s,%s) → 桌面区裁剪 %s\n' "$dw" "$dh" "$dx" "$dy" "$CROP"
else
  CROP="${W}x${H}+0+0"; warn "没找到面板窗口，按整屏统计"
fi
DW="$(desktop_window "$D")"
printf '        桌面容器窗口 %s（%s）\n' "$DW" "$(DISPLAY="$D" xprop -id "$DW" _NET_WM_WINDOW_TYPE 2>/dev/null | cut -d= -f2-)"
"$QDBUS" org.kde.plasmashell /PlasmaShell >/dev/null 2>&1 && ok "PlasmaShell 脚本接口可用" || bad "PlasmaShell 接口不可用"

# 桌面可能被普通窗口盖住（这台机上就开着 WallpaperEM 自己）：用 EWMH 的「显示桌面」把窗口全最小化，
# 否则截图拍到的是那个窗口，壁纸断言（洋红占比）会假失败。面板是 DOCK，不受影响。
COVERING=0
for w in $(DISPLAY="$D" xprop -root _NET_CLIENT_LIST 2>/dev/null | tr ',' ' ' | tr -d '#'); do
  case "$(DISPLAY="$D" xprop -id "$w" _NET_WM_WINDOW_TYPE 2>/dev/null)" in
    *DESKTOP*|*DOCK*) continue;;
  esac
  case "$(DISPLAY="$D" xprop -id "$w" _NET_WM_STATE 2>/dev/null)" in
    *HIDDEN*) continue;;
  esac
  COVERING=$((COVERING+1))
done
if [ "$COVERING" -gt 0 ]; then
  DISPLAY="$D" xprop -root -f _NET_SHOWING_DESKTOP 32c -set _NET_SHOWING_DESKTOP 1 >/dev/null 2>&1
  SHOWDESK=1
  sleep 3
  ok "有 $COVERING 个普通窗口盖着桌面 → 已切到「显示桌面」（跑完还原）"
else
  ok "桌面上没有盖住的普通窗口"
fi

# ---- 3. 基线：纯洋红静态图（同一套图标/面板图层）-------------------------
say "3. 基线（org.kde.image 铺纯洋红 ${W}x${H}）"
convert -size "${W}x${H}" xc:'#ff00ff' "$FRAMEDIR/solid.png" >/dev/null 2>&1
pscript "for (var k in desktops()) { var d = desktops()[k]; d.wallpaperPlugin = 'org.kde.image'; d.currentConfigGroup = ['Wallpaper','org.kde.image','General']; d.writeConfig('Image', 'file://$FRAMEDIR/solid.png'); d.writeConfig('FillMode', 2); }" >/dev/null
sleep 4
shot "$LOGDIR/base.png" && ok "基线截图 $LOGDIR/base.png" || bad "基线截图失败"
base_mag="$(frac "$LOGDIR/base.png" "$MAGENTA")"
base_non="$(nonpixels "$LOGDIR/base.png" "$MAGENTA")"
printf '        洋红占比 %s，桌面区非洋红像素 %s（≈ 图标数）\n' "$base_mag" "$base_non"
python3 -c "import sys;sys.exit(0 if float('$base_mag')>=0.7 else 1)" \
  && ok "基线背景确实是纯洋红（截图与取样链路正常）" \
  || bad "基线背景不是洋红（$base_mag）——取样链路有问题，后面断言不可信"
python3 -c "import sys;sys.exit(0 if float('$base_non')>=200 else 1)" \
  && ok "基线桌面区有 $base_non 个非背景像素（桌面图标真的在画）" \
  || warn "基线桌面区几乎没有非背景像素（$base_non）——这台机器桌面可能没有 Folder View，图标断言会退化"

# ---- 4. 换成本插件：同一张洋红帧 ---------------------------------------
say "4. 把壁纸换成 $PLUGIN_ID（帧=纯洋红）"
write_frame "$MAGENTA" 1
pscript "for (var k in desktops()) { var d = desktops()[k]; d.wallpaperPlugin = '$PLUGIN_ID'; d.currentConfigGroup = ['Wallpaper','$PLUGIN_ID','General']; d.writeConfig('FramePath', '$FRAMEDIR/frame.ppm'); d.writeConfig('SeqPath', '$FRAMEDIR/frame.seq'); d.writeConfig('UseSeqFile', true); d.writeConfig('RefreshMs', 40); d.writeConfig('FillMode', 0); d.writeConfig('ShowStatusText', false); d.writeConfig('StallMs', 5000); }" >/dev/null
sleep 6
if [ "$REUSE" = 1 ]; then
  pgrep -x plasmashell >/dev/null && ok "plasmashell 仍然存活（插件没把它带崩）" || bad "plasmashell 挂了"
else
  kill -0 "$PLASMA_PID" 2>/dev/null && ok "plasmashell 仍然存活（插件没把它带崩）" \
    || { bad "plasmashell 挂了，日志尾部："; tail -20 "$LOGDIR/plasmashell.log" | sed 's/^/      /'; }
fi
shot "$LOGDIR/plug.png" && ok "插件壁纸截图 $LOGDIR/plug.png" || bad "插件壁纸截图失败"
plug_mag="$(frac "$LOGDIR/plug.png" "$MAGENTA")"
plug_non="$(nonpixels "$LOGDIR/plug.png" "$MAGENTA")"
printf '        洋红占比 %s，桌面区非洋红像素 %s\n' "$plug_mag" "$plug_non"
python3 -c "import sys;sys.exit(0 if float('$plug_mag')>=0.7 else 1)" \
  && ok "插件把帧画到了桌面上（洋红占比 $plug_mag）" \
  || bad "桌面上没看到插件的帧（洋红占比 $plug_mag）——包或配置键没被 plasmashell 接受"

# 图标是否仍在：比对「非洋红掩码」逐像素
if [ "$(python3 -c "print(1 if float('$base_non')>=200 and float('$plug_non')>=200 else 0)")" = 1 ]; then
  nonmask "$LOGDIR/base.png" "$MAGENTA" "$LOGDIR/base-mask.png"
  nonmask "$LOGDIR/plug.png" "$MAGENTA" "$LOGDIR/plug-mask.png"
  diffpx="$(compare -metric AE "$LOGDIR/base-mask.png" "$LOGDIR/plug-mask.png" null: 2>&1 | tr -dc '0-9')"
  printf '        非洋红掩码差异像素 = %s\n' "${diffpx:-?}"
  python3 -c "import sys;d=int('${diffpx:-999999}');p=int(float('$plug_non'));sys.exit(0 if d<=0.1*p else 1)" \
    && ok "图标/面板图层逐像素保持（差异 $diffpx ≤ 10% 的桌面区非背景像素）——壁纸没盖住桌面项" \
    || bad "图标区域变了（差异 $diffpx）——需要人工看图：$LOGDIR"
else
  warn "跳过图标掩码比对（有一侧没有可比的非背景像素）"
fi

# ---- 5. 序号驱动：换青并 +1 ---------------------------------------------
say "5. 序号驱动换帧（帧→纯青，seq 1→2）"
write_frame "$CYAN" 2
sleep 3
shot "$LOGDIR/next.png" >/dev/null
next_cy="$(frac "$LOGDIR/next.png" "$CYAN")"
next_mag="$(frac "$LOGDIR/next.png" "$MAGENTA")"
printf '        青色占比 %s，洋红占比 %s\n' "$next_cy" "$next_mag"
python3 -c "import sys;sys.exit(0 if float('$next_cy')>=0.7 and float('$next_mag')<=0.05 else 1)" \
  && ok "桌面跟着帧文件变了（青 $next_cy / 洋红 $next_mag）——真的是插件在按序号取帧" \
  || bad "界面没换帧（青 $next_cy / 洋红 $next_mag）——序号轮询或解码没生效"

# ---- 6. 收尾 ------------------------------------------------------------
say "6. 收尾"
if [ "$KEEP" = 1 ]; then
  warn "KEEP=1：保留插件与壁纸设置（当前壁纸仍是本插件）"
else
  restore_wallpaper
  [ -n "$ORIG_IMAGE" ] && ok "已还原原壁纸" || warn "无可还原的原壁纸"
  if [ -n "$KPT" ]; then
    "$KPT" --type "$QTYPE" --remove "$PLUGIN_ID" >/dev/null 2>&1 && INSTALLED="" && ok "已卸载插件" || warn "卸载失败"
  fi
fi

printf '\n通过 %s 项，失败 %s 项（会话 %s，截图在 %s）\n' "$PASSED" "$FAILED" "$D" "$LOGDIR"
[ "$FAILED" = 0 ] || exit 1
