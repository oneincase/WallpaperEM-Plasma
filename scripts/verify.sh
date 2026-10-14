#!/usr/bin/env bash
# WallpaperEM Plasma 壁纸插件 —— 端到端验证。
#
# 覆盖：
#   0. 静态一致性：metadata.json 关键键、main.xml ↔ QML 的配置键双向对齐
#   1. KPackage 被真实工具链接受：安装 → 列出 → 卸载（不留痕）
#   2. 渲染行为（Xvfb + qmlscene + 截图取样，用 tools/frame-pump.py 按契约写帧）：
#      A 帧能显示（拉伸模式，靠帧号色块验证配置真的生效）
#      B 序号驱动更新（序号变了才换帧，两次取样不同）
#      C 帧缺失 → 兜底色 #101014
#      D 帧损坏（截断）→ 不崩、保留上一张好帧、无 QML 报错
#      E 多屏 %SCREEN% 占位符替换
#      F RefreshMs=0 → 只解码一次（画面冻结）
#
# 用法：bash scripts/verify.sh
# 退出：0 = 全部通过（会自行卸载插件、清理临时目录）；1 = 有失败项。
set -uo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG="$(cd "$HERE/.." && pwd)"
PLUGIN_ID="io.github.oneincase.wallpaperem"
QTYPE="Plasma/Wallpaper"
KPT="$(command -v kpackagetool5 || command -v kpackagetool6 || true)"
WORK="$(mktemp -d /tmp/wem-plasma-verify.XXXXXX)"
FRAMEDIR="/dev/shm/wallpaperem-test"
DISPLAY_NUM=97
FAILED=0
PASSED=0

ok()   { PASSED=$((PASSED+1)); printf '  [ OK ] %s\n' "$*"; }
bad()  { FAILED=$((FAILED+1)); printf '  [FAIL] %s\n' "$*"; }
warn() { printf '  [WARN] %s\n' "$*"; }
say()  { printf '%s\n' "$*"; }

cleanup() {
  stop_qml
  rm -f "$PKG/contents/ui/stub-override.qml"
  [ -n "${XVFB_PID:-}" ] && kill "$XVFB_PID" 2>/dev/null
  [ -n "${KPT:-}" ] && [ -n "${INSTALLED:-}" ] && \
    "$KPT" --type "$QTYPE" --remove "$PLUGIN_ID" >/dev/null 2>&1
  [ -n "${PUMP_PID:-}" ] && kill "$PUMP_PID" 2>/dev/null
  rm -rf "$WORK" "$FRAMEDIR"
}
trap cleanup EXIT

# ---------------------------------------------------------------- 工具函数

# 截图上某点的 RGB，形如 "16,16,20"
px() { convert "$1" -crop 1x1+"$2"+"$3" +repage \
         -format '%[fx:round(255*r)],%[fx:round(255*g)],%[fx:round(255*b)]' info: 2>/dev/null; }

# 直接从 PPM 文件读左上角像素（= 帧泵画的帧号色块），形如 "16,16,20"
frame_marker() {
  python3 - "$1" <<'PY'
import sys
d = open(sys.argv[1], "rb").read()
i = d.index(b"255\n") + 4
print(",".join(str(b) for b in d[i:i+3]))
PY
}

start_xvfb() {
  setsid Xvfb ":$DISPLAY_NUM" -screen 0 400x300x24 +extension GLX >"$WORK/xvfb.log" 2>&1 &
  XVFB_PID=$!
  for _ in $(seq 1 40); do
    [ -e "/tmp/.X11-unix/X$DISPLAY_NUM" ] && return 0
    sleep 0.25
  done
  return 1
}

# start_qml <tag> ；QFILL/other overrides 由调用方写进 stub-override.qml
start_qml() {
  local tag="$1"
  DISPLAY=":$DISPLAY_NUM" qmlscene "$WORK/harness.qml" >"$WORK/qml-$tag.log" 2>&1 &
  QML_PID=$!
  sleep 2.5
}

stop_qml() {
  [ -n "${QML_PID:-}" ] && kill "$QML_PID" 2>/dev/null
  [ -n "${QML_PID:-}" ] && wait "$QML_PID" 2>/dev/null
  QML_PID=""
}

shot() { # shot <tag> <x> <y> ; 回显该点 RGB
  # 注意：bash 5.2 里 `local a=1 b=$a` 的 $a 取不到刚声明的局部变量（会 unbound），
  # 所以这里必须一行一个 local。
  local tag="$1"
  local x="$2"
  local y="$3"
  local out="$WORK/shot-$tag.png"
  rm -f "$out"
  DISPLAY=":$DISPLAY_NUM" import -window root "$out" >/dev/null 2>&1
  px "$out" "$x" "$y"
}

# 检查 QML 日志里有没有真正的错误（main.qml:行号: 形式）。
# 排除两类**设计内**的降级输出：
#   * QML Image: Cannot open      —— 帧文件还不存在（正常：引擎没起）
#   * QML Image: Error decoding   —— 帧文件损坏/半张（正常：插件保留上一张好帧）
# 这两条是 Qt 自己打的，插件无法屏蔽，但它们不代表插件出错。
qml_errors() {
  grep -E 'main\.qml:[0-9]+:' "$1" 2>/dev/null \
    | grep -v 'QML Image: Cannot open' \
    | grep -v 'QML Image: Error decoding' \
    | grep -v 'stub-override' \
    | head -n 2
}

# 覆盖配置（独立渲染用）。参数：FramePath SeqPath UseSeq RefreshMs PerScreen FillMode
write_override() {
  cat >"$PKG/contents/ui/stub-override.qml" <<EOF
import QtQuick 2.15
QtObject {
    property string framePath: "$1"
    property string seqPath: "$2"
    property bool useSeqFile: $3
    property int refreshMs: $4
    property bool perScreen: $5
    property int stallMs: 3000
    property int fillMode: $6
    property string fallbackColor: "#101014"
    property string fallbackImage: ""
    property bool showStatusText: false
}
EOF
}

pump_once() { # pump_once <dir>
  python3 "$PKG/tools/frame-pump.py" --dir "$1" --width 640 --height 400 --once >/dev/null 2>&1
}

pump_loop() { # pump_loop <dir> <fps> <seconds>
  python3 "$PKG/tools/frame-pump.py" --dir "$1" --width 640 --height 400 \
    --fps "$2" --seconds "$3" >/dev/null 2>&1 &
  PUMP_PID=$!
}

say "=== WallpaperEM Plasma 插件验证 ==="
say "包目录 = $PKG"
say ""

# ---------------------------------------------------------------- 0. 静态一致性
say "--- 0. 包结构与配置键一致性 ---"
for f in metadata.json contents/config/main.xml contents/ui/main.qml contents/ui/config.qml; do
  [ -f "$PKG/$f" ] && ok "存在 $f" || bad "缺文件 $f"
done
[ -f "$PKG/docs/engine-contract.md" ] && ok "存在 docs/engine-contract.md" || warn "缺契约文档"

if command -v python3 >/dev/null 2>&1; then
  if python3 - "$PKG" <<'PY'
import json, re, sys, pathlib
pkg = pathlib.Path(sys.argv[1])
meta = json.loads((pkg / "metadata.json").read_text())
k = meta.get("KPlugin", {})
assert k.get("Id") == "io.github.oneincase.wallpaperem", "KPlugin.Id 不对"
assert k.get("Name"), "KPlugin.Name 缺失"
assert "Plasma/Wallpaper" in k.get("ServiceTypes", []), "ServiceTypes 必须含 Plasma/Wallpaper"
assert meta.get("X-KDE-ParentApp") == "org.kde.plasmashell", "X-KDE-ParentApp 必须是 org.kde.plasmashell"

xml = (pkg / "contents/config/main.xml").read_text()
entries = re.findall(r'<entry\s+name="([A-Za-z0-9_]+)"\s+type="([A-Za-z0-9_]+)"', xml)
assert entries, "main.xml 里没有 entry"
types = dict(entries)
main_qml = (pkg / "contents/ui/main.qml").read_text()
conf_qml = (pkg / "contents/ui/config.qml").read_text()

# 方向 1：每个 entry 都要在 config.qml 里有 cfg_<Name> 绑定
missing_cfg = [n for n in types if f"cfg_{n}" not in conf_qml]
assert not missing_cfg, f"config.qml 缺绑定: {missing_cfg}"
# 方向 2：main.qml 里 c("<Key>") 的键必须在 main.xml 中（防拼写错）
used = set(re.findall(r'c\("([A-Za-z0-9_]+)"', main_qml))
unknown = sorted(used - set(types))
assert not unknown, f"main.qml 用了 main.xml 没有的键: {unknown}"
# 方向 3：类型都是 KConfigXT 认的（小写）
bad_types = sorted({t for t in types.values() if t not in {"bool", "int", "String", "Color", "StringList", "Double", "Path", "Url"}})
assert not bad_types, f"main.xml 里类型名可疑: {bad_types}"
print(f"        entries={len(types)} main.qml 用到 {len(used)} 个，全部对齐")
PY
  then ok "metadata.json + main.xml ↔ QML 配置键双向一致"; else bad "静态一致性检查失败"; fi
else
  warn "无 python3，跳过键一致性检查"
fi

# ---------------------------------------------------------------- 1. 安装/注册/卸载
say ""
say "--- 1. KPackage 安装与注册 ---"
if [ -z "$KPT" ]; then
  warn "没有 kpackagetool5/6，跳过（本机不是 Plasma 环境？）"
else
  if "$KPT" --type "$QTYPE" --install "$PKG" >"$WORK/install.log" 2>&1; then
    INSTALLED=1
    ok "$(basename "$KPT") 安装成功"
  else
    bad "安装失败：$(tail -n 3 "$WORK/install.log" | tr '\n' ' ')"
  fi
  "$KPT" --type "$QTYPE" --list 2>/dev/null | grep -qF "$PLUGIN_ID" \
    && ok "已在 --list 中注册" || bad "未出现在 --list"
fi

# ---------------------------------------------------------------- 2. 渲染行为
say ""
say "--- 2. 渲染行为（Xvfb + qmlscene + 帧泵） ---"
RENDER_OK=1
for c in Xvfb qmlscene convert import python3; do
  command -v "$c" >/dev/null 2>&1 || { warn "缺 $c，跳过渲染验证"; RENDER_OK=0; }
done

if [ "$RENDER_OK" = 1 ]; then
  rm -f "$PKG/contents/ui/stub-override.qml"
  cat >"$WORK/harness.qml" <<EOF
import QtQuick 2.15
import QtQuick.Window 2.15
Window {
    width: 400; height: 300
    visible: true
    Loader { anchors.fill: parent; source: "file://$PKG/contents/ui/main.qml" }
}
EOF

  if start_xvfb; then
    ok "Xvfb :$DISPLAY_NUM 就绪"
  else
    bad "Xvfb 没起来"; RENDER_OK=0
  fi
fi

# ---- A. 帧能显示（FillMode=0 拉伸，色块在 (6,6) 可见；若覆盖配置没生效则看不到）----
if [ "$RENDER_OK" = 1 ]; then
  rm -rf "$FRAMEDIR"; mkdir -p "$FRAMEDIR"
  pump_once "$FRAMEDIR"
  expectA="$(frame_marker "$FRAMEDIR/frame.ppm")"
  write_override "$FRAMEDIR/frame.ppm" "$FRAMEDIR/frame.seq" true 40 false 0
  start_qml A
  gotA="$(shot A 6 6)"
  errA="$(qml_errors "$WORK/qml-A.log")"
  if [ -n "$errA" ]; then bad "A QML 报错：$errA"
  elif [ "$gotA" = "$expectA" ]; then ok "A 帧显示正确（(6,6)=$gotA = 帧泵色块）"
  else bad "A 帧没显示：取样 $gotA ≠ 期望 $expectA"
  fi
  stop_qml
fi

# ---- B. 序号驱动更新 ----
if [ "$RENDER_OK" = 1 ]; then
  rm -rf "$FRAMEDIR"; mkdir -p "$FRAMEDIR"
  write_override "$FRAMEDIR/frame.ppm" "$FRAMEDIR/frame.seq" true 40 false 0
  pump_loop "$FRAMEDIR" 4 8
  start_qml B
  b1="$(shot B1 6 6)"; sleep 1.2; b2="$(shot B2 6 6)"
  stop_qml; kill "$PUMP_PID" 2>/dev/null; PUMP_PID=""
  if [ -n "$(qml_errors "$WORK/qml-B.log")" ]; then bad "B QML 报错"
  elif [ "$b1" != "$b2" ]; then ok "B 序号更新生效（$b1 → $b2）"
  else bad "B 画面没有更新（两次都是 $b1）—— 序号驱动或解码有问题"
  fi
fi

# ---- C. 帧缺失 → 兜底色 ----
if [ "$RENDER_OK" = 1 ]; then
  rm -rf "$FRAMEDIR"; mkdir -p "$FRAMEDIR"
  write_override "$FRAMEDIR/frame.ppm" "$FRAMEDIR/frame.seq" true 40 false 0
  start_qml C
  gotC="$(shot C 6 6)"
  errC="$(qml_errors "$WORK/qml-C.log")"
  stop_qml
  if [ -n "$errC" ]; then bad "C 帧缺失时报错：$errC"
  elif [ "$gotC" = "16,16,20" ]; then ok "C 帧缺失走兜底色 #101014"
  else bad "C 兜底色不对：$gotC ≠ 16,16,20"
  fi
fi

# ---- D. 帧损坏（截断）→ 保留上一张好帧、不崩 ----
if [ "$RENDER_OK" = 1 ]; then
  rm -rf "$FRAMEDIR"; mkdir -p "$FRAMEDIR"
  pump_once "$FRAMEDIR"
  expectD="$(frame_marker "$FRAMEDIR/frame.ppm")"
  write_override "$FRAMEDIR/frame.ppm" "$FRAMEDIR/frame.seq" true 40 false 0
  start_qml D
  d0="$(shot D0 6 6)"
  # 破坏：把帧文件截断成半张，并把序号推进（让插件去重新解码）
  head -c 200 "$FRAMEDIR/frame.ppm" >"$FRAMEDIR/frame.ppm.tmp" && mv "$FRAMEDIR/frame.ppm.tmp" "$FRAMEDIR/frame.ppm"
  printf '999\n' >"$FRAMEDIR/frame.seq"
  sleep 1.5
  d1="$(shot D1 6 6)"
  errD="$(qml_errors "$WORK/qml-D.log")"
  stop_qml
  if [ -n "$errD" ]; then bad "D 帧损坏时 QML 报错：$errD"
  elif [ "$d0" = "$expectD" ] && [ "$d1" = "$expectD" ]; then ok "D 帧损坏后保留上一张好帧（$d1），未崩"
  else bad "D 帧损坏处理不对：初始 $d0（期望 $expectD），损坏后 $d1"
  fi
fi

# ---- E. 多屏 %SCREEN% 替换 ----
if [ "$RENDER_OK" = 1 ]; then
  rm -rf "$FRAMEDIR"; mkdir -p "$FRAMEDIR"
  write_override "$FRAMEDIR/%SCREEN%/frame.ppm" "$FRAMEDIR/%SCREEN%/frame.seq" true 40 true 0
  start_qml E
  # 插件会在 console.info 里报出自己算出来的屏幕名
  scr="$(grep -o 'screen=[A-Za-z0-9_.-]*' "$WORK/qml-E.log" | head -n 1 | cut -d= -f2)"
  if [ -z "$scr" ]; then
    bad "E 没能从日志拿到屏幕名（覆盖配置可能没生效）"
  else
    mkdir -p "$FRAMEDIR/$scr"
    pump_once "$FRAMEDIR/$scr"
    expectE="$(frame_marker "$FRAMEDIR/$scr/frame.ppm")"
    sleep 1.2
    gotE="$(shot E 6 6)"
    if [ "$gotE" = "$expectE" ]; then ok "E %SCREEN% → '$scr' 替换生效（(6,6)=$gotE）"
    else bad "E %SCREEN% 替换失败：取样 $gotE ≠ 期望 $expectE（屏幕名 $scr）"
    fi
  fi
  stop_qml
fi

# ---- F. RefreshMs=0 → 只解码一次 ----
if [ "$RENDER_OK" = 1 ]; then
  rm -rf "$FRAMEDIR"; mkdir -p "$FRAMEDIR"
  write_override "$FRAMEDIR/frame.ppm" "$FRAMEDIR/frame.seq" true 0 false 0
  pump_loop "$FRAMEDIR" 4 8
  start_qml F
  f1="$(shot F1 6 6)"; sleep 1.5; f2="$(shot F2 6 6)"
  nowFrame="$(frame_marker "$FRAMEDIR/frame.ppm")"
  stop_qml; kill "$PUMP_PID" 2>/dev/null; PUMP_PID=""
  if [ "$f1" = "$f2" ] && [ "$nowFrame" != "$f1" ]; then
    ok "F RefreshMs=0 只解码一次（画面冻结在 $f1，帧文件已变成 $nowFrame）"
  else
    bad "F 静态模式不对：两次取样 $f1/$f2，当前帧文件 $nowFrame"
  fi
fi

rm -f "$PKG/contents/ui/stub-override.qml"

# ---------------------------------------------------------------- 3. 卸载
say ""
say "--- 3. 卸载 ---"
if [ -n "$KPT" ] && [ -n "${INSTALLED:-}" ]; then
  if "$KPT" --type "$QTYPE" --remove "$PLUGIN_ID" >/dev/null 2>&1; then
    INSTALLED=""
    "$KPT" --type "$QTYPE" --list 2>/dev/null | grep -qF "$PLUGIN_ID" \
      && bad "卸载后仍在 --list 中" || ok "卸载干净（--list 已无 $PLUGIN_ID）"
  else
    bad "卸载失败"
  fi
fi

say ""
say "通过 $PASSED 项，失败 $FAILED 项"
[ "$FAILED" = 0 ] || exit 1
