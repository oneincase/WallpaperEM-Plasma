#!/usr/bin/env bash
# 卸载 WallpaperEM Plasma 壁纸插件（含清理引擎写在 /dev/shm 的帧文件，可选）。
#
# 用法：
#   bash scripts/uninstall.sh              # 只卸载插件
#   bash scripts/uninstall.sh --purge-frames  # 顺手删除 /dev/shm/wallpaperem
set -uo pipefail

PLUGIN_ID="io.github.oneincase.wallpaperem"
QTYPE="Plasma/Wallpaper"
KPT="$(command -v kpackagetool6 || command -v kpackagetool5 || true)"

if [ -z "$KPT" ]; then
  echo "找不到 kpackagetool5/6，无法卸载。" >&2
  exit 1
fi

if "$KPT" --type "$QTYPE" --remove "$PLUGIN_ID"; then
  echo "已卸载 $PLUGIN_ID"
else
  echo "卸载失败（可能本来就没装）。" >&2
fi

if [ "${1:-}" = "--purge-frames" ]; then
  # 只删我们自己约定的目录，避免误删
  if [ -d /dev/shm/wallpaperem ]; then
    rm -rf /dev/shm/wallpaperem
    echo "已删除 /dev/shm/wallpaperem"
  fi
  if [ -d /dev/shm/wallpaperem-test ]; then
    rm -rf /dev/shm/wallpaperem-test
    echo "已删除 /dev/shm/wallpaperem-test"
  fi
fi

echo "注意：桌面上如果还选着 WallpaperEM，请改回其它壁纸类型。"
