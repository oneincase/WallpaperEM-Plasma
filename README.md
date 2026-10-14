# WallpaperEM Plasma

**WallpaperEM 在 KDE Plasma 桌面下的官方解决方案：一个 Plasma 壁纸插件。**

引擎把画面按固定契约写成「帧文件」，插件（跑在 plasmashell 内）把帧显示出来。
因为插件和桌面图标属于**同一个桌面容器**，所以**动态壁纸和桌面图标可以同时可见**。

工作原理与帧契约全文：[docs/engine-contract.md](docs/engine-contract.md)

## 为什么必须做成插件（而不是继续用窗口）

这是被真机实验推翻出来的结论，不是偏好问题：

| 尝试 | 机制 | 真机结果 |
| --- | --- | --- |
| 让壁纸窗口沉到「桌面视图」之下 | 各种 X11 手段：改 `_NET_WM_WINDOW_TYPE_DESKTOP`、`_NET_WM_STATE_BELOW`、`_NET_RESTACK_WINDOW`、`XConfigureWindow`、KWin 窗口规则 | **全部无效**。plasmashell 的桌面视图自己带着 `_NET_WM_STATE_BELOW` 并钉在 stacking 最底（`#1`），任何外部窗口只能在它**之上**（`#2`）。 |
| 让 plasmashell 的桌面背景透明 | 用 `org.kde.PlasmaShell.evaluateScript` 改桌面容器的壁纸配置 | 空操作。桌面背景不是「可关闭的图层」，图标就画在这个不透明窗口里。 |
| **做成 Plasma 壁纸插件** | 与图标同属一个 containment | ✅ **正解**：图标在上、壁纸在下，两者都可见；X11 与 Wayland 行为一致。 |

关键代价：**插件代码跑在 `plasmashell` 进程里，插件崩 = 桌面崩**。因此
`contents/ui/main.qml` 被刻意写成「只读文件 + 轮询 + 全程降级」，
不做阻塞 IO、不抛异常、不做 IPC。契约全文见 [docs/engine-contract.md](docs/engine-contract.md)。

## 依赖

- KDE Plasma **5.27+**（实测底座：Ubuntu 24.04 的 Plasma 5.27.11；Plasma 6 同样适用，
  本插件只用到 QtQuick 2.15 与 KConfigXT，没有版本特定的协议）。
- `kpackagetool5`（Plasma 5）或 `kpackagetool6`（Plasma 6），用于安装。
- `qml-module-qtquick2` / `qml-module-qtquick-controls2` / `qml-module-qtquick-layouts`
  （`contents/ui/config.qml` 用到 Controls/Layouts；显示端 `main.qml` 只需要 QtQuick）。
- 可选（仅验证脚本用）：`xvfb`、`qmlscene`、`imagemagick`、`python3`。

## 安装

```bash
# 方式一：脚本（自动挑选 kpackagetool5/6）
bash scripts/install.sh

# 方式二：手工
kpackagetool5 --type Plasma/Wallpaper --install .
# 升级已安装的版本：
kpackagetool5 --type Plasma/Wallpaper --upgrade .
```

安装后：**桌面右键 → 配置桌面和壁纸 → 壁纸类型选 “WallpaperEM”**。

## 配置

配置界面（同一面板的「配置」）里的每一项都对应 `contents/config/main.xml` 的一个
entry，默认值就是引擎契约里推荐的默认值：

| 项 | 默认 | 说明 |
| --- | --- | --- |
| 帧文件路径 | `/dev/shm/wallpaperem/frame.ppm` | 引擎写出的当前帧 |
| 每块屏幕独立帧 | 关 | 打开后把路径里的 `%SCREEN%` 替换为屏幕名 |
| 帧序号文件 | `/dev/shm/wallpaperem/frame.seq` | 自增整数，用来避免重复解码 |
| 用序号文件 | 开 | 关闭则退回「每 tick 重新解码」 |
| 判定引擎停止 | 3000 ms | 序号静默超过这个时长就提示「引擎已停止」 |
| 刷新间隔 | 40 ms | `0` = 只解码一次（静态画面） |
| 填充方式 | 等比裁切 | 拉伸 / 等比裁切 / 等比适应 |
| 兜底色 | `#101014` | 引擎未运行时的背景 |
| 兜底图 | 空 | 引擎未运行时的静态图片 |
| 显示状态文字 | 开 | 「引擎未运行 / 已停止输出」提示 |

## 引擎已接上：用 WallpaperEM 自己的帧导出

WallpaperEM（主仓）的 `frame_export` 已经实现，Engine → 插件这条路可以直接跑：
它按本仓 [`docs/engine-contract.md`](docs/engine-contract.md) 的契约往固定路径写帧，
**并在插件模式下把自己那扇壁纸窗口整窗透明**（壁纸交给插件画，图标层不受影响）。

引擎侧开导出（MCP 工具，需要开着 WallpaperEM 并在设置里启用 MCP 服务）：

```jsonc
// frame_export_start
{ "dir": "/dev/shm/wallpaperem", "fps": 20, "windowCapture": true, "hideWindow": true }
// frame_export_status  → { "running": true, "hidden_windows": 1, "source": "x11-window", ... }
// frame_export_stop    → 停止（并把窗口不透明度还原）
```

- `windowCapture: true`（Linux 必开）：从引擎自己的 X11 壁纸窗口抓帧。**不要**依赖默认的
  页面自抓帧 —— 在 Linux/WebKitGTK 上 `drawImage(webglCanvas)` + `toDataURL` 读回的是**全黑**
  （同一时刻屏幕上的桌面有内容且在变），这条路的产物在插件里只会是一张黑壁纸。
- `hideWindow: true`（插件模式必开）：把引擎那扇 `_NET_WM_WINDOW_TYPE_DESKTOP` 窗口的
  `_NET_WM_WINDOW_OPACITY` 设为 0。**不能改成隐藏窗口**：`xdotool windowunmap` 之后
  WebKitGTK 会停掉 rAF，实测 8 秒里 140 帧只有 1 帧变化；保持映射 + 透明则 83/83 全在变。
  停止导出时引擎会把不透明度改回 1.0。

## 怎么验证（不依赖引擎）

本仓库自带一个参考实现「帧泵」，按契约写帧（含原子替换与序号文件）：

```bash
python3 tools/frame-pump.py --dir /dev/shm/wallpaperem --seconds 30 &
# 然后在桌面配置里选 WallpaperEM：应看到滚动的条纹 + 左上角随帧号变色的色块
```

一键端到端验证（结构 → 安装注册 → 引擎写帧 → 插件显示 → 帧号驱动更新 →
缺失/损坏帧降级 → 卸载）：

```bash
bash scripts/verify.sh
```

上面这个跑在 Xvfb + qmlscene 里，只证明「显示端 QML 行为正确」。
**真桌面**验证（在有真实 Plasma 会话的机器上，复用活会话、跑完还原）：

```bash
bash scripts/plasma-real-test.sh          # 自动发现 :0 上的 plasmashell
SESS_DISP=:0 bash scripts/plasma-real-test.sh
DISP=:98 bash scripts/plasma-real-test.sh # 无活会话时自起 Xvfb+KWin+plasmashell
```

它做对照实验：先用 `org.kde.image` 铺纯色图取基线，再换成本插件铺同一张图，
要求壁纸占比达标**且**「非背景像素掩码」（=桌面图标层）逐像素不变，最后推进序号要求桌面换色。
结果见 [docs/real-plasma-verification.md](docs/real-plasma-verification.md)。

## 卸载

```bash
bash scripts/uninstall.sh
# 或：kpackagetool5 --type Plasma/Wallpaper --remove io.github.oneincase.wallpaperem
```

## 已验证 / 未验证

| 项 | 状态 | 证据 |
| --- | --- | --- |
| KPackage 结构被真实工具链接受（安装/列出/卸载） | ✅ | `scripts/verify.sh` 在 Ubuntu 24.04 + Plasma 5.27.11 上通过 |
| 帧文件能显示出来（含帧号驱动更新） | ✅ | Xvfb + qmlscene 截图取样，像素随帧号变化 |
| 帧缺失/损坏时降级、不崩 | ✅ | 同上，兜底色断言 |
| **在真实 plasmashell 里被选为壁纸、帧画到桌面** | ✅ | `scripts/plasma-real-test.sh`：18 项断言全过（Plasma 5.27.11 真实会话 `:0`）；截图 [docs/evidence/real-plasma/](docs/evidence/real-plasma/) |
| **壁纸不遮盖桌面图标 / 面板** | ✅ | 同上，非背景像素掩码逐像素差异 = 0；`plug.png` 里 `desktop.ini` 图标可见 |
| 序号驱动换帧（真桌面） | ✅ | 同上，帧换纯青后青色占比 0.9342 / 洋红降到 0.0039 |
| 引擎↔插件契约长期运行（真引擎） | 🟡 | 真引擎（主仓 `frame_export`）在 Xvfb+KWin 上跑通：帧 8 秒内 md5 变化、非黑占比 1.000、序号持续增长（主仓 `scripts/kde-frame-export-check.sh`，19 项断言）；**小时级长跑与内存/CPU 观察仍未做** |
| 每虚拟桌面不同壁纸 | ⛔ 上游不支持 | Plasma bug 341143；插件是按 containment 实例化的 |
| 多物理屏按屏幕分帧 | ⛔ 未实测 | `%SCREEN%` 已实现并在 `verify.sh` 里验证过替换，但无多屏机器实测 |
| 与引擎的自动化接入（`frame_export` 模块） | ✅ | 主仓已实现 `frame_export_start/status/stop` 三个 MCP 工具（`windowCapture` + `hideWindow`），端到端 19 项断言全过；应用内一键启用（图形界面按钮）仍**未做**，目前走 MCP 调用 |

## 目录结构

```
metadata.json                  Plasma 包元数据（ServiceTypes = Plasma/Wallpaper）
contents/config/main.xml       KConfigXT 配置项定义（改完必须重装插件）
contents/ui/main.qml           显示端（plasmashell 内运行，只读 + 轮询 + 降级）
contents/ui/config.qml         配置界面（系统设置里的那个）
docs/engine-contract.md        引擎 ↔ 插件 帧文件契约 v1（实现方看这份）
docs/real-plasma-verification.md  真桌面验证记录（对照实验、原始数字、踩坑）
docs/evidence/real-plasma/     上述记录的截图（基线/插件/换帧）
tools/frame-pump.py            帧泵：契约的参考实现，用来在引擎接入前验证
scripts/install.sh             安装/升级
scripts/uninstall.sh           卸载
scripts/verify.sh              端到端验证（结构→安装→显示→降级→卸载）
scripts/plasma-real-test.sh    真 Plasma 会话集成验证（对照实验 + 图标不被遮盖）
```

## 许可

MIT，与 WallpaperEM 主仓一致。
