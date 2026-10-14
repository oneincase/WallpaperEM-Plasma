# 引擎 ↔ 插件 帧文件契约（v1）

本文是 WallpaperEM（引擎，Rust/Tauri）与 WallpaperEM-Plasma（Plasma 壁纸插件，QML）
之间**唯一**的接口约定。两侧都只依赖本文，不依赖对方的内部实现。

## 1. 为什么是「帧文件」而不是 socket / 共享内存 / DMA-BUF

- 插件跑在 **plasmashell 进程内**。那里崩溃 = 整个桌面崩溃，所以插件侧必须是
  「只读文件 + 定时轮询」这种最小、最不可能出错的东西。
- 文件 + 原子替换是**跨进程、跨用户权限、跨 Wayland/X11** 都能用的最小公分母；
  不需要 socket 路径协商、不需要版本握手、不需要共享内存生命周期管理。
- 代价是每帧要经过一次「编码 → 落盘（tmpfs）→ 读回 → 解码」。实测这在本用途
  （壁纸，通常 ≤30fps）是可接受的，见 §5。若将来要更高帧率/更低开销，再考虑
  DMA-BUF（那需要 Plasma 6 + 独立窗口/合成器配合，见 WallpaperEM 仓的
  `docs/kde-adaptation-plan.md` §4.5 P9 备注）。

不选 socket 的额外理由：`plasmashell` 里没有可用的 Qt 网络栈保证（QML 的
`XMLHttpRequest` 只能读 `file://` 与 `http(s)://`），而且 socket 断了要处理重连、
半包、超时——每一条都是能把桌面弄崩的路径。

## 2. 数据流

```
WallpaperEM 引擎（独立进程）
  └─ 渲染帧（现有 GL/WebKit 管线，无需改动）
      └─ 帧导出器（新增）
          ├─ 编码为 PPM/PNG/JPEG
          ├─ 写 <FramePath>.tmp-<pid>
          ├─ rename → <FramePath>            ← 原子替换，插件永远读到完整帧
          └─ 写 <SeqPath>.tmp-<pid> → rename → <SeqPath>（自增整数）
                                   │
plasmashell 进程                 │
  └─ WallpaperEM 壁纸插件（QML）  │
      ├─ 每 RefreshMs 毫秒读一次 <SeqPath>（XMLHttpRequest）
      ├─ 序号变了才重新解码 <FramePath>（QQuickImage，异步）
      └─ 解码成功才切换可见缓冲（双缓冲，避免闪黑）
```

## 3. 文件契约

### 3.1 路径

| 配置项 | 默认值 | 说明 |
| --- | --- | --- |
| `FramePath` | `/dev/shm/wallpaperem/frame.ppm` | 当前帧图片 |
| `SeqPath` | `/dev/shm/wallpaperem/frame.seq` | 自增帧号（纯 ASCII 十进制 + `\n`） |
| `PerScreen` | `false` | `true` 时把 `FramePath`/`SeqPath` 里的 `%SCREEN%` 替换为屏幕名 |

- 用 `/dev/shm`（tmpfs）而不是磁盘：不磨损 SSD、延迟低；内存占用就是「一张图」。
- 目录由**引擎**创建（`mkdir -p`，权限 `0755`）。
- 多屏：`PerScreen=true` 时建议引擎按 `<dir>/%SCREEN%/frame.ppm` 输出；
  屏幕名取 KWin/KScreen 的输出名（`DP-1`、`HDMI-A-1`、`eDP-1`…）。
  插件把屏幕名里的非 `[A-Za-z0-9_.-]` 字符替换为 `_` 后再拼路径，避免路径注入。
- 虚拟桌面：**Plasma 不支持每个虚拟桌面不同的壁纸**（上游 bug 341143）。
  插件是按 containment（活动 × 屏幕）实例化的，所以「每个活动不同、
  每个屏幕不同」可以，**每个虚拟桌面不同做不到**——这不是本插件的限制。

### 3.2 原子替换（硬要求）

```text
写入顺序：  写 <path>.tmp-<pid>  →  （可选 fsync）  →  rename(<tmp>, <path>)
```

- **禁止原地覆盖**：插件可能在任意时刻读到文件；原地写会读到半张图
  （表现为撕裂、花屏、解码失败刷屏）。
- 临时文件必须与目标**同目录**（跨文件系统的 rename 不原子）。
- 临时文件名请带上 pid，避免两个引擎实例互相删对方的临时文件。
- 引擎退出时应删除自己遗留的 `.tmp-*`；插件不清理（它只读）。

### 3.3 图片格式

插件用 `QQuickImage` 解码，因此凡是 Qt 支持的格式都能用。推荐：

| 格式 | 一帧（1920×1080） | 引擎编码开销 | 插件解码开销 | 建议 |
| --- | --- | --- | --- | --- |
| **PPM (P6)** | ~6.2 MB | 几乎为零（直接 dump RGB） | 低（memcpy 级别） | **默认**：引擎省 CPU，tmpfs 里也无所谓 |
| PNG | 1–3 MB | 中（zlib 压缩） | 中 | 想省内存带宽、帧率 ≤10fps 时 |
| JPEG | 0.2–0.5 MB | 中 | 中（+有损） | 静态/低帧率、带宽敏感时 |

- PPM 必须是 **P6 二进制**（`P6\n<w> <h>\n255\n` + RGB 原始字节），不是 P3 ASCII。
- 单帧像素格式为 8bit RGB（每像素 3 字节）。RGBA 的 alpha 会被 Qt 丢弃/预乘，
  建议引擎自己丢 alpha 后再写。
- 尺寸改变（换屏、改缩放）时插件会重新解码，不需要额外通知。

### 3.4 序号文件

- 内容：纯十进制整数 + 换行，例如 `1234\n`。**必须单调递增**，回退视为新帧也可。
- 作用：插件只在序号变化时重新解码（省 CPU/GPU）；序号超过 `StallMs`
  （默认 3000ms）没变化就认为引擎已停止，显示「引擎已停止输出（显示最后一帧）」。
- 引擎若暂时没有新帧（静态壁纸、暂停），**保持序号不变**即可，不要继续递增。
- 序号文件可选：插件读不到时会自动退回「每个 tick 都重新解码」并只打一条
  `console.info`（不影响功能，只影响 CPU）。

### 3.5 权限与清理

- 帧文件与序号文件权限 `0644`，目录 `0755`。插件由 plasmashell 以**当前用户**
  身份运行，通常与引擎同用户；若引擎以 root/其他用户跑，插件读不到（这也是
  设计上不鼓励的做法）。
- 引擎正常退出时：建议删除帧文件（插件随即显示兜底背景色/兜底图，语义正确）
  或保留最后一帧（用户看到「冻结」的画面）。两种都可，**二选一写进配置**。
- 引擎异常退出（崩溃）：留下的最后一帧会被继续显示，`StallMs` 后插件提示
  「引擎已停止输出」。这是有意行为。

## 4. 插件保证（引擎可以依赖的行为）

1. **只读**：插件从不写、不删、不改名任何文件。
2. **不崩**：帧文件缺失、为空、被截断、格式错误、序号文件不可读——都只降级
   （保留上一张好帧 / 显示兜底色），不抛异常、不 `Qt.quit()`、不打印错误洪泛
   （同一类错误每 50 次才再打一条）。
3. **不阻塞**：解码走 `QQuickImage`（`asynchronous: true`），不阻塞 plasmashell
   的事件循环；双缓冲保证切换时不闪黑。
4. **不做 IPC**：不连 D-Bus、不监听端口、不碰 `org_kde_kwin_plasma_shell`。
5. **配置键**见 `contents/config/main.xml`；`RefreshMs=0` 表示只解码一次（静态）。

## 5. 性能预算（供引擎侧决策）

- 轮询成本：每 `RefreshMs` 读一个小文件（序号）→ 40ms 间隔下约 25 次/秒，
  可忽略。
- 解码成本：只在序号变化时发生；1920×1080 PPM 解码约 1–3ms（CPU），
  加上纹理上传约 3–8ms。因此**插件侧可持续 30–60fps**（取决于机器）。
- 写帧成本（引擎侧）：PPM 免编码，纯粹是写 tmpfs；1920×1080×25fps ≈ 155 MB/s
  的内存写带宽。若机器紧张，降 `max_fps` 或改用 PNG。
- 内存：解码后的 RGBA 帧 ×2（双缓冲）≈ 16 MB（1080p）；tmpfs 里一张 PPM ≈ 6 MB。
- **建议引擎默认值**：`/dev/shm/wallpaperem`、PPM、`max_fps = 30`、
  「画面无变化时不写帧也不递增序号」。

## 6. 引擎侧接入建议（Rust）

新增一个独立模块（例如 `src-tauri/src/frame_export.rs`），与现有渲染/壁纸窗口
逻辑解耦，接口大致如下（伪代码，签名可按仓库风格调整）：

```rust
pub struct FrameExportConfig {
    pub dir: PathBuf,          // /dev/shm/wallpaperem
    pub format: FrameFormat,   // Ppm | Png | Jpeg
    pub per_screen: bool,      // true → dir/<screen>/frame.ppm
    pub max_fps: u32,          // 30
    pub write_seq: bool,       // true
    pub keep_last_frame: bool, // 退出时是否保留最后一帧
}

impl FrameExporter {
    /// 每渲染完一帧调用；内部做节流（max_fps）、变化检测、编码、原子替换。
    pub fn publish(&self, screen: &str, rgba: &[u8], width: u32, height: u32) -> Result<()>;
    /// 引擎退出时调用：可选删除帧文件。
    pub fn shutdown(&self);
}
```

要点：

- `publish` 必须**非阻塞或极短**；建议放在渲染线程之外，用一次性缓冲 + 丢帧
  （上一帧还没写完就跳过当前帧），不要阻塞 GPU 提交。
- 变化检测：对帧做一次廉价哈希（如按 64×64 下采样后比较），相同则跳过写盘，
  这样静止画面下插件零解码、零 CPU。
- 原子替换用 `std::fs::rename`（同目录）；不要用 `File::create` 直接写目标路径。
- 与现有功能的关系：**插件模式与「桌面窗口」模式互斥**——如果插件已经在显示
  画面，引擎不要再创建自己的桌面层窗口，否则两层会互相遮挡。
  建议在设置里做成三选一：`桌面窗口（默认）` / `Plasma 壁纸插件` / `关闭`。

## 7. 验收清单（可直接当测试用例）

引擎侧（可用 `tools/frame-pump.py` 反向验证插件；引擎实现后用同样条目自测）：

1. 引擎启动后 1 秒内 `<FramePath>` 与 `<SeqPath>` 存在，`SeqPath` 内容可解析为整数。
2. 连续 3 秒内 `SeqPath` 至少递增 10 次；`FramePath` 每帧都能被 `identify` 读出
   正确尺寸（无半张图）。
3. 强杀引擎：插件先保留最后一帧，`StallMs` 后显示「引擎已停止输出」。
4. 删除 `FramePath`：插件显示兜底色/兜底图，不报错。
5. 把 `FramePath` 截断为半张图：插件不崩，恢复后自动继续显示。
6. 多屏 + `PerScreen=true`：两块屏各自显示自己的帧（互不串台）。
7. 静态画面：`SeqPath` 不递增，插件不重复解码（`strace`/CPU 占用验证）。

## 8. 版本

- 本文为 v1（2026-10-14）。插件 `metadata.json` 的 `KPlugin.Version` 表示插件版本，
  与本契约版本独立；契约发生不兼容变化时，插件会**同时兼容新旧行为**
  （例如序号文件缺失时自动降级），因此引擎可以安全地先实现最小子集。

## 9. 引擎侧实现状态（2026-10-14，主仓 WallpaperEM）

主仓 `src-tauri/src/wallpaper/frame_export.rs` 已按本契约实现，MCP 工具
`frame_export_start` / `frame_export_status` / `frame_export_stop` 即入口：

```jsonc
// frame_export_start
{
  "dir": "/dev/shm/wallpaperem", // 默认值，与插件默认配置一致
  "fps": 20,                     // 1..=60
  "maxWidth": 1920,
  "windowCapture": true,         // Linux 必开，见下
  "hideWindow": true             // 插件模式必开，见下
}
```

实测行为（Ubuntu 24.04 + Plasma 5.27 + X11 + Xvfb/KWin，19 项端到端断言全过）：

- 落盘方式与 §3.2 一致：先写 `<name>.tmp-<pid>` 再 `rename`，先帧后序号；
  每帧算 SHA-256，**内容没变就不写盘、序号也不动**（静态画面下插件零解码）。
- `windowCapture: true`：帧源改为**抓引擎自己的 X11 壁纸窗口**（`GetImage`）。
  原因是 Linux/WebKitGTK 上 §6 建议的「页面 `drawImage` + `toDataURL`」返回**全黑**
  （WebGL 画布读回失效，实测 miku 场景帧 99.96% 纯黑；同一缺陷也让既有
  `wallpaper_screenshot` 产出全黑预览）。抓窗口则是 1280x800、平均亮度 192.4、纯黑 0%。
- `hideWindow: true`：把引擎那扇 `_NET_WM_WINDOW_TYPE_DESKTOP` 窗口的
  `_NET_WM_WINDOW_OPACITY` 设为 0（保持**映射**），`stop` 时改回 1.0。
  **不要用隐藏窗口**：`windowunmap` 会让 WebKitGTK 停掉 rAF，实测 8 秒 140 帧只有 1 帧
  变化；保持映射 + 透明则 83/83 帧都在变。
- §6 里「插件模式与桌面窗口模式互斥」目前靠调用方约定（`hideWindow`），
  设置面板的三选一还没做。
