#!/usr/bin/env python3
"""WallpaperEM 帧泵 —— 插件侧「引擎写帧」契约的参考实现（纯标准库，无第三方依赖）。

它模拟引擎要做的事：
  1. 把当前画面编码成 PPM(P6) 图片；
  2. **先写同目录下的临时文件，再 rename 覆盖最终路径**（原子替换，插件永远读不到半张图）；
  3. 每帧再把一个自增整数原子写进序号文件（插件靠它决定要不要重新解码）。

用它可以在没有 WallpaperEM 引擎的情况下端到端验证插件：
    python3 tools/frame-pump.py --dir /dev/shm/wallpaperem --seconds 20 &
    DISPLAY=:97 qmlscene <harness.qml>     # 画面应出现移动条纹 + 左上角色块

契约全文见 docs/engine-contract.md。
"""

import argparse
import os
import sys
import time

PPM_MAGIC = b"P6\n"


def build_stripe(width: int, height: int, seq: int, bar_px: int = 24):
    """生成整帧原始字节。

    做法：先算一行，再整帧复用同一行（条纹是竖条，逐行相同），
    最后把左上角的「帧号色块」盖上去。这样单帧只要几次切片拼接，
    纯 Python 也能轻松跑满 25fps。
    """
    row_len = width * 3
    # 一行基准图案：按 (x + 偏移) 决定颜色，偏移随 seq 递增 —— 条纹横向滚动
    shift = (seq * 4) % (bar_px * 4)
    stripe = bytearray(row_len)
    for x in range(width):
        phase = ((x + shift) // bar_px) % 4
        if phase == 0:
            r, g, b = 235, 235, 245
        elif phase == 1:
            r, g, b = 30, 32, 44
        elif phase == 2:
            r, g, b = 70, 110, 190
        else:
            r, g, b = 18, 19, 26
        i = x * 3
        stripe[i] = r
        stripe[i + 1] = g
        stripe[i + 2] = b

    frame = bytearray(stripe * height)  # 每行相同，直接复制 height 次

    # 左上角 40x40 的帧号色块：颜色随 seq 变化，方便自动校验「画面确实在更新」
    mw = min(40, width)
    mh = min(40, height)
    mr = seq % 256
    mg = (seq * 7) % 256
    mb = 255 - (seq % 256)
    marker = bytes((mr, mg, mb)) * mw
    for y in range(mh):
        off = y * row_len
        frame[off:off + mw * 3] = marker

    return ppm_header(width, height) + bytes(frame)


def ppm_header(width: int, height: int) -> bytes:
    return PPM_MAGIC + b"%d %d\n255\n" % (width, height)


def atomic_write(path: str, data: bytes) -> None:
    """先写同目录临时文件，再 os.replace 覆盖 —— 插件只会看到完整的旧帧或新帧。"""
    d = os.path.dirname(os.path.abspath(path)) or "."
    os.makedirs(d, exist_ok=True)
    tmp = os.path.join(d, ".%s.tmp-%d" % (os.path.basename(path), os.getpid()))
    try:
        with open(tmp, "wb") as f:
            f.write(data)
        os.chmod(tmp, 0o644)
        os.replace(tmp, path)  # 同文件系统内 rename 是原子的
    except BaseException:
        try:
            os.unlink(tmp)
        except OSError:
            pass
        raise


def main() -> int:
    ap = argparse.ArgumentParser(description="WallpaperEM 帧泵（插件契约参考实现）")
    ap.add_argument("--dir", default="/dev/shm/wallpaperem",
                    help="输出目录（默认 /dev/shm/wallpaperem）")
    ap.add_argument("--frame-name", default="frame.ppm", help="帧文件名")
    ap.add_argument("--seq-name", default="frame.seq", help="序号文件名（空字符串 = 不写序号）")
    ap.add_argument("--width", type=int, default=1280)
    ap.add_argument("--height", type=int, default=800)
    ap.add_argument("--fps", type=float, default=25.0)
    ap.add_argument("--seconds", type=float, default=0.0, help="0 = 一直跑到被中断")
    ap.add_argument("--once", action="store_true", help="只写一帧就退出")
    args = ap.parse_args()

    frame_path = os.path.join(args.dir, args.frame_name)
    seq_path = os.path.join(args.dir, args.seq_name) if args.seq_name else None

    if args.width <= 0 or args.height <= 0:
        print("宽高必须为正数", file=sys.stderr)
        return 2

    interval = 1.0 / args.fps if args.fps > 0 else 0.0
    deadline = time.time() + args.seconds if args.seconds > 0 else None
    seq = 0
    print("帧泵启动：%s（%dx%d @ %.1ffps，序号=%s）"
          % (frame_path, args.width, args.height, args.fps,
             seq_path if seq_path else "关闭"), flush=True)

    try:
        while True:
            started = time.time()
            atomic_write(frame_path, build_stripe(args.width, args.height, seq))
            if seq_path:
                atomic_write(seq_path, b"%d\n" % seq)
            seq += 1
            if args.once:
                break
            if deadline is not None and time.time() >= deadline:
                break
            if interval > 0:
                elapsed = time.time() - started
                if elapsed < interval:
                    time.sleep(interval - elapsed)
    except KeyboardInterrupt:
        print("\n帧泵被中断，已写 %d 帧" % seq, flush=True)
        return 0

    print("帧泵结束，共写 %d 帧" % seq, flush=True)
    return 0


if __name__ == "__main__":
    sys.exit(main())
