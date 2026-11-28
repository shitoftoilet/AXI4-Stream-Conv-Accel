"""生成 testbench 激励（.mem 文件）与期望输出

用法：
    python gen_stim.py

输出：
    ../stimulus.mem   —— $readmemh 格式的激励（每行一个 8bit 十六进制）
    ../expected.txt   —— 期望输出（每行一个十进制有符号数）
    ../stim_info.txt  —— 参数说明（图像尺寸、核等）
"""

from __future__ import annotations
import os
import sys
import numpy as np

HERE = os.path.dirname(os.path.abspath(__file__))
OUT = os.path.dirname(HERE)          # tb/

A_W, W_W, Y_W = 8, 8, 16
Y_MAX = (1 << (Y_W - 1)) - 1
Y_MIN = -(1 << (Y_W - 1))

# ---------------------------------------------------------------------------
# 测试图像：16x16，包含平坦区、竖直边缘、棋盘、随机
# ---------------------------------------------------------------------------
H, Wd = 16, 16


def make_image() -> np.ndarray:
    img = np.zeros((H, Wd), dtype=np.int64)
    # 左上 8x8：渐变
    for i in range(8):
        for j in range(8):
            img[i, j] = (i * 8 + j) * 4 % 256
    # 右上 8x8：竖直阶跃（左黑右白）
    for i in range(8):
        for j in range(8, 16):
            img[i, j] = 255 if j >= 12 else 20
    # 左下 8x8：棋盘
    for i in range(8, 16):
        for j in range(8):
            img[i, j] = 200 if (i + j) % 2 == 0 else 40
    # 右下 8x8：伪随机（固定种子，可复现）
    rng = np.random.default_rng(12345)
    img[8:16, 8:16] = rng.integers(0, 256, size=(8, 8))
    return img


KERNELS = {
    "sobel_x": np.array([[-1, 0, 1], [-2, 0, 2], [-1, 0, 1]], dtype=np.int64),
    "mean": np.ones((3, 3), dtype=np.int64),
    "random": np.random.default_rng(777).integers(-128, 128, size=(3, 3)),
    "edge_y": np.array([[-1, -2, -1], [0, 0, 0], [1, 2, 1]], dtype=np.int64),
    "laplace": np.array([[0, 1, 0], [1, -4, 1], [0, 1, 0]], dtype=np.int64),
}
KERNEL_NAME = "sobel_x"      # 默认；可以用命令行参数覆盖，见 main()


def sat16(v: int) -> int:
    return Y_MIN if v < Y_MIN else (Y_MAX if v > Y_MAX else v)


def reference(img: np.ndarray, W: np.ndarray, pad: int = 1) -> np.ndarray:
    a = np.pad(img, pad, mode="constant")
    OH, OW = a.shape[0] - 2, a.shape[1] - 2
    out = np.zeros((OH, OW), dtype=np.int64)
    for i in range(OH):
        for j in range(OW):
            out[i, j] = sat16(int(np.sum(a[i:i + 3, j:j + 3] * W)))
    return out


def build_stream(img: np.ndarray):
    """构造送数序列（含补边），返回 [(pixel, tlast), ...]

    补边规则（与 RTL 约定一致，必须精确）：
      行缓冲宽度 IMG_W = Wd + 2（左右各 1 个 0）
      每行：1 个 0 + 该行 Wd 个像素 + 1 个 0
      上方 2 行全 0，下方 2 行全 0
    每行最后一个像素 tlast=1

    为什么是「左右各 1」而不是「各 2」：
      行缓冲在 col >= 2 时输出窗口 (col-2, col-1, col)，
      若左补 1 个 0，则 col=2 时窗口对应原图第 0 列（左上角），
      这正好是第一个有效输出。同理右边界 col < IMG_W - 1。
      补多了会导致多输出一列（片上跑出来的现象就是每行多一个数）。
    """
    row_w = Wd + 2
    rows = []
    rows.append(np.zeros(row_w, dtype=np.int64))       # 上补边第 1 行
    rows.append(np.zeros(row_w, dtype=np.int64))       # 上补边第 2 行
    for i in range(H):
        line = np.concatenate([[0], img[i], [0]])
        rows.append(line)
    rows.append(np.zeros(row_w, dtype=np.int64))       # 下补边第 1 行
    rows.append(np.zeros(row_w, dtype=np.int64))       # 下补边第 2 行

    stream = []
    for line in rows:
        for j, px in enumerate(line):
            stream.append((int(px), 1 if j == row_w - 1 else 0))
    return stream, row_w


def main():
    global KERNEL_NAME
    if len(sys.argv) > 1:
        name = sys.argv[1]
        if name not in KERNELS:
            print(f"[ERROR] 未知核: {name}")
            print(f"        可选: {', '.join(KERNELS)}")
            return 1
        KERNEL_NAME = name

    img = make_image()
    W = KERNELS[KERNEL_NAME]
    ref = reference(img, W)
    stream, row_w = build_stream(img)

    # 写激励
    with open(os.path.join(OUT, "stimulus.mem"), "w", encoding="ascii") as f:
        for px, _ in stream:
            f.write(f"{px & 0xFF:02x}\n")

    # 写 tlast（单独文件，避免 TB 解析复杂）
    with open(os.path.join(OUT, "stim_last.mem"), "w", encoding="ascii") as f:
        for _, last in stream:
            f.write(f"{last & 1}\n")

    # 写期望输出（按行，每行 Wd 个）
    with open(os.path.join(OUT, "expected.txt"), "w", encoding="ascii") as f:
        for i in range(ref.shape[0]):
            for j in range(ref.shape[1]):
                f.write(f"{int(ref[i, j])}\n")

    # 写权重（9 个，十六进制补码）
    with open(os.path.join(OUT, "weights.mem"), "w", encoding="ascii") as f:
        for v in W.flatten():
            f.write(f"{int(v) & 0xFF:02x}\n")

    with open(os.path.join(OUT, "stim_info.txt"), "w", encoding="ascii") as f:
        f.write(f"H={H}\nWd={Wd}\n")
        f.write(f"ROW_W={row_w}\n")
        f.write(f"N_STREAM={len(stream)}\n")
        f.write(f"OUT_H={ref.shape[0]}\nOUT_W={ref.shape[1]}\n")
        f.write(f"N_OUT={ref.size}\n")
        f.write(f"KERNEL={KERNEL_NAME}\n")
        f.write(f"PIPE=1\n")
        f.write(f"ADDR_W={max(1, (len(stream) - 1).bit_length())}\n")

    print(f"图像 {H}x{Wd}, 每行送 {row_w} 个像素, 共 {len(stream)} 拍")
    print(f"输出 {ref.shape[0]}x{ref.shape[1]} = {ref.size} 个")
    print(f"核: {KERNEL_NAME}")
    print(f"激励 -> {OUT}\\stimulus.mem")
    print(f"期望 -> {OUT}\\expected.txt")
    print()
    print("期望输出前 3 行:")
    for i in range(min(3, ref.shape[0])):
        print("  ", ref[i][:8])
    return 0


if __name__ == "__main__":
    sys.exit(main())
