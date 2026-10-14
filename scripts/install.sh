#!/usr/bin/env bash
# 安装（或升级）WallpaperEM Plasma 壁纸插件。
#
# 用法：
#   bash scripts/install.sh            # 已装过则升级
#   bash scripts/install.sh --install  # 强制走首次安装
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
PKG="$(cd "$HERE/.." && pwd)"
PLUGIN_ID="io.github.oneincase.wallpaperem"
QTYPE="Plasma/Wallpaper"

KPT="$(command -v kpackagetool6 || command -v kpackagetool5 || true)"
if [ -z "$KPT" ]; then
  echo "找不到 kpackagetool5/6。请安装 plasma-framework / plasma-workspace 相关包：" >&2
  echo "  Debian/Ubuntu: sudo apt install plasma-framework" >&2
  echo "  Fedora:        sudo dnf install kf5-kpackage（或 kf6-kpackage）" >&2
  exit 1
fi

echo "使用 $(basename "$KPT")，包目录 = $PKG"

if "$KPT" --type "$QTYPE" --list 2>/dev/null | grep -qF "$PLUGIN_ID"; then
  echo "已安装，执行升级…"
  "$KPT" --type "$QTYPE" --upgrade "$PKG"
else
  echo "首次安装…"
  "$KPT" --type "$QTYPE" --install "$PKG"
fi

echo "完成。桌面右键 → 配置桌面和壁纸 → 壁纸类型选 “WallpaperEM”。"
echo "引擎接入前的快速验证：python3 tools/frame-pump.py --seconds 30 &"
