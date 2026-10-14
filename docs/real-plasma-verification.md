# 真机验证记录：把本插件选为真实 Plasma 桌面的壁纸

这份记录回答的是整个方案的**决定性问题**：把 WallpaperEM 做成 Plasma 壁纸插件，
在**真实运行的 plasmashell** 里被选中之后——

1. 帧是不是真的画到了桌面上？
2. 桌面图标 / 面板有没有被盖住？

`scripts/verify.sh` 只能回答「QML 显示端在 Xvfb + qmlscene 下行为正确」，
回答不了「plasmashell 认不认这个包、认不认这些配置键、帧到不到桌面、图标还在不在」。
所以另做了 `scripts/plasma-real-test.sh`。

## 环境

| 项 | 值 |
| --- | --- |
| 系统 | Ubuntu 24.04.3 LTS（aarch64，Parallels VM） |
| Plasma | 5.27.11 / KWin X11 |
| 会话 | SDDM 登录的**真实会话** `:0`，1024x768，plasmashell pid 2347 常驻 |
| 工具链 | kpackagetool5、qdbus、ImageMagick（import/convert/compare）、python3 |

测法：**复用活会话**（不新起合成器、不杀任何进程），跑完还原壁纸并卸载插件。
用的是官方的 Plasmashell 脚本接口——`plasma-apply-wallpaperimage` 内部走的就是它：

```js
for (var k in desktops()) {
  var d = desktops()[k];
  d.wallpaperPlugin = 'io.github.oneincase.wallpaperem';
  d.currentConfigGroup = ['Wallpaper', 'io.github.oneincase.wallpaperem', 'General'];
  d.writeConfig('FramePath', '/dev/shm/wem-real/frame.ppm');
  d.writeConfig('SeqPath', '/dev/shm/wem-real/frame.seq');
  d.writeConfig('UseSeqFile', true);
  d.writeConfig('RefreshMs', 40);
  d.writeConfig('FillMode', 0);
  d.writeConfig('ShowStatusText', false);
}
```

（`plasma-apply-wallpaperimage` 是 ELF 二进制，上面这三行 `wallpaperPlugin` /
`currentConfigGroup` / `writeConfig` 的组合是从它内嵌的脚本字符串里取出来的，
不是猜的。）

## 对照实验（避开「目测像不像」）

只截图看「有没有壁纸」很容易自欺欺人，所以做成对照：

1. **基线**：用 `org.kde.image` 铺一张**纯洋红**图 → 截图。
   此时「非洋红像素」正好等于图标 + 面板这些 plasmashell 自己画的图层。
2. **被测**：换成本插件，帧文件也是**同一张纯洋红** → 截图。
3. 断言：壁纸占比达标（帧真的画上去了），并且两次的「非洋红掩码」**逐像素**一致
   （图标没被盖掉、位置数量都没变）。
4. 再把帧换成**纯青**并推进序号 → 桌面必须变青。这一步只有「插件真的在按序号取帧」才能过，
   静态图或缓存都过不去。

面板那条（`_NET_WM_WINDOW_TYPE_DOCK`，1024x50@(0,718)）不参与图标统计，
统计只取桌面区 1024x718。

## 结果（18 项断言全过）

| 断言 | 实测 |
| --- | --- |
| 基线背景是纯洋红（取样链路可信） | 洋红占比 **0.9342** |
| 基线桌面区图标在画 | 非背景像素 **3645** |
| 插件壁纸生效（帧画到桌面） | 洋红占比 **0.9342** |
| 插件没把 plasmashell 带崩 | pid 2347 存活 |
| **图标/面板图层逐像素保持** | 掩码差异 **0** 像素（非背景 3645 同上） |
| **序号驱动换帧** | 换青后 青 **0.9342** / 洋红 **0.0039** |
| 收尾 | 已还原原壁纸、已卸载插件 |

两次截图 `base.png` 与 `plug.png` 的 md5 完全相同
（`1b0bcb8c7879972eef6a2d4bfc5a13d5`）——即本插件渲染出的桌面与
`org.kde.image` 渲染同一张纯色图**逐字节一致**，而换帧后立刻变成另一张（`next.png`）。

视觉证据：`docs/evidence/real-plasma/plug.png`——洋红铺满桌面，
左上角 `desktop.ini` 图标仍然可见，底部面板与时钟正常。

## 复现

```bash
# 在有真实 Plasma 会话的机器上（脚本自动发现 :0 上的 plasmashell）
bash scripts/plasma-real-test.sh
# 指定会话/自起 Xvfb：
SESS_DISP=:0 bash scripts/plasma-real-test.sh
DISP=:98 bash scripts/plasma-real-test.sh      # 没有活会话时自起 Xvfb+KWin+plasmashell
```

退出码 0 = 全部断言通过。截图落在 `/tmp/wem-plasma-real.*/`。

## 踩过的坑（都写进脚本了）

* **桌面被窗口盖住**：这台机上 WallpaperEM 自己开着，第一版截图拍到的是应用窗口，
  壁纸断言全假失败。脚本改为先用 EWMH 的 `_NET_SHOWING_DESKTOP=1` 最小化所有普通窗口，
  跑完还原；面板是 DOCK，不受影响。
* **第二个 plasmashell 起不来**：`plasmashell` 要独占会话总线上的 `org.kde.plasmashell`，
  已有实例在跑时新实例会立刻退出（日志里只有两行 "Checking screens"）。
  所以脚本优先复用活会话，没有活会话才自起。
* **ImageMagick 掩码顺序**：先 `-opaque 目标色` 再 `+opaque 目标色` 会得到全白
  （第一笔已把目标色改掉，第二笔再也匹配不到），非背景像素数会虚报成整块面积。
  正确顺序是「先把非目标色涂白，再把仍是目标色的涂黑」。
* **`local a=1 b=$a`**：bash 5.2 里同一 `local` 语句右侧取不到刚声明的局部变量（`unbound variable`），
  必须一行一个 `local`。

## 仍未验证 / 边界

* **引擎↔插件的真实接入**：本记录用帧泵（`tools/frame-pump.py`）代跑引擎，
  真引擎的 `frame_export` 模块尚未实现（契约见 `docs/engine-contract.md` §6）。
* **每虚拟桌面不同壁纸**：上游不支持（Plasma bug 341143），插件按 containment 实例化。
* **多屏按屏幕分帧**：`%SCREEN%` 占位符已实现并在 verify.sh 里验证，
  但没在多物理屏机器上实测。
* **Plasma 6**：只在 Plasma 5.27 上验证；Plasma 6 需要改用 `kpackagetool6` 与
  `metadata.json` 的 `KPackageStructure`（脚本已兼容挑 kpackagetool6，但未实测）。
