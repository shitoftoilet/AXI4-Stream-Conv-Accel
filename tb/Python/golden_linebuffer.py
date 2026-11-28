"""3x3 卷积滑窗加速器 —— 黄金模型（位精确）

============================================================
架构：行缓冲（Line Buffer）+ 流水线滑窗
============================================================
为什么用这个而不是脉动阵列：
  - 3x3 卷积的输入复用度只有 9，脉动阵列的二维复用优势体现不出来
  - 滑窗架构在 FPGA 上更常见、时序更容易收敛、控制逻辑更简单
  - 每拍产出一个输出，吞吐 1 pixel/cycle，与 AXI-Stream 天然匹配

数据流（光栅扫描，每拍 1 个输入像素）：
      输入像素 (1/拍)
          │
          ▼
   ┌──────────────┐
   │ 3 行行缓冲    │  每行保存 W 个像素（W = 图像宽）
   │ row0/row1/row2│
   └──────┬───────┘
          │ 每拍从三行各取最新 3 个像素 → 3x3 窗口
          ▼
   ┌──────────────┐
   │ 9 个乘法 + 加法 │  组合逻辑或流水线
   └──────┬───────┘
          ▼
     输出 (1/拍，前 2 列/行无效)

============================================================
位宽定义（硬件与模型严格一致）
============================================================
  像素   A_W = 8  bit 无符号   0..255
  权重   W_W = 8  bit 有符号   -128..127
  乘积       16 bit（|8bit signed × 8bit unsigned| <= 32640）
  累加   ACC_W = 20 bit 有符号（9 项最大 |293760| < 2^19，留余量）
  输出   Y_W = 16 bit 有符号，饱和
"""

from __future__ import annotations
import numpy as np

A_W, W_W, ACC_W, Y_W = 8, 8, 20, 16
Y_MAX = (1 << (Y_W - 1)) - 1
Y_MIN = -(1 << (Y_W - 1))


def sat16(v: int) -> int:
    return Y_MIN if v < Y_MIN else (Y_MAX if v > Y_MAX else v)


def sw_conv(img: np.ndarray, W: np.ndarray, pad: int = 1) -> np.ndarray:
    """软件参考：补边 + valid 卷积 + **饱和到 16 位有符号**

    返回 (H, Wd) 的矩阵，形状与原图一致（补边后 valid 卷积的尺寸）

    注意：必须做饱和，否则高对比度核（如 Sobel、极端随机核）的结果
    会超出 16 位范围，与硬件不一致——这是最容易漏的比对细节。
    """
    a = np.pad(np.asarray(img, dtype=np.int64), pad, mode="constant")
    w = np.asarray(W, dtype=np.int64)
    H, Wd = a.shape
    OH, OW = H - 2, Wd - 2
    out = np.zeros((OH, OW), dtype=np.int64)
    for i in range(OH):
        for j in range(OW):
            out[i, j] = sat16(int(np.sum(a[i:i + 3, j:j + 3] * w)))
    return out


# ---------------------------------------------------------------------------
# 行缓冲模型（与 RTL 一一对应）
# ---------------------------------------------------------------------------
class LineBuffer:
    """3 行行缓冲，每行是长度 W 的循环缓冲

    RTL 里每行用 BRAM 或移位寄存器实现；这里用 Python 列表模拟。
    每拍输入 1 个像素，输出当前 3x3 窗口。
    """

    def __init__(self, width: int, W: np.ndarray):
        self.width = width
        self.w = np.asarray(W, dtype=np.int64).flatten()   # 行优先 9 个
        self.rows = [np.zeros(width, dtype=np.int64) for _ in range(3)]
        self.col = 0          # 当前行内列号
        self.row = 0          # 当前行号模 3
        self.abs_row = 0      # 绝对行号（0,1,2,...）
        self.valid_rows = 0   # 已填过的行数（最多 3）

    def clock(self, pixel: int):
        """输入一个像素，返回 (valid, value)

        窗口条件：绝对行号 >= 2（已有 3 行数据）且列号 >= 2（已有 3 列）。
        此时新像素位于窗口右下角，窗口坐标为 (abs_row-2, col-2)。
        """
        # 写入当前行
        self.rows[self.row][self.col] = pixel

        # 判断是否能形成完整窗口
        can_emit = (self.abs_row >= 2) and (self.col >= 2)

        if can_emit:
            r2 = self.row
            r1 = (self.row - 1) % 3
            r0 = (self.row - 2) % 3
            win = np.array([
                [self.rows[r0][self.col - 2], self.rows[r0][self.col - 1], self.rows[r0][self.col]],
                [self.rows[r1][self.col - 2], self.rows[r1][self.col - 1], self.rows[r1][self.col]],
                [self.rows[r2][self.col - 2], self.rows[r2][self.col - 1], self.rows[r2][self.col]],
            ], dtype=np.int64)
            val = int(np.sum(win * self.w.reshape(3, 3)))
            result = (True, sat16(val))
        else:
            result = (False, 0)

        # 推进指针（放在最后，保证本拍写入的是正确位置）
        self.col += 1
        if self.col == self.width:
            self.col = 0
            self.row = (self.row + 1) % 3
            self.abs_row += 1
            # 新行开始，清空这一行（模拟 RTL 中行缓冲被覆盖）
            if self.abs_row >= 3:
                pass  # 行数据会被逐个写入覆盖，无需显式清空
        return result


def run_linebuffer(img: np.ndarray, W: np.ndarray):
    """光栅扫描驱动行缓冲，返回 (输出列表, 坐标列表)"""
    H, Wd = img.shape
    lb = LineBuffer(Wd, W)
    vals, coords = [], []
    for i in range(H):
        for j in range(Wd):
            v, val = lb.clock(int(img[i][j]))
            if v:
                vals.append(val)
                coords.append((i - 1, j - 1))
    return vals, coords


# ---------------------------------------------------------------------------
# 测试
# ---------------------------------------------------------------------------
def test_against_sw():
    """行缓冲输入 **原始图像**（不补边），行缓冲自带补边

    行缓冲初值全 0，因此图像前两行输入时窗口上沿天然是 0
    （相当于 top padding）。左/右边界由「列号 >= 2 才输出」和
    「行缓冲每行按宽度回绕」天然处理。
    
    这里做一个简化：为了让左右边界也对，驱动时在每行开头补 2 个 0，
    行尾补 1 个 0 —— 这等价于上游做左右补边（RTL 里由 axis_unpack 或
    驱动负责，是标准做法）。
    """
    rng = np.random.default_rng(2024)
    kernels = {
        "sobel_x": np.array([[-1, 0, 1], [-2, 0, 2], [-1, 0, 1]]),
        "sobel_y": np.array([[-1, -2, -1], [0, 0, 0], [1, 2, 1]]),
        "mean": np.ones((3, 3), dtype=np.int64),
        "random": rng.integers(-128, 128, size=(3, 3)),
        "extremes": np.array([[-128, 127, -128], [127, -128, 127], [-128, 127, -128]]),
    }
    ok = True
    for name, W in kernels.items():
        img = rng.integers(0, 256, size=(6, 7))
        ref = sw_conv(img, W)                     # (6,7) 带补边的 valid 卷积

        # 驱动：每行补 2 个 0 在左、1 个 0 在右；行缓冲宽度 = 7 + 3 = 10
        Wd = img.shape[1]
        lb_w = Wd + 3
        hw, coords = run_linebuffer_padded(img, W, lb_w)

        if len(hw) != ref.size:
            print(f"  [FAIL] {name}: 数量 {len(hw)} != {ref.size}")
            ok = False
            continue

        bad = None
        for v, (i, j) in zip(hw, coords):
            if v != int(ref[i, j]):
                bad = (i, j, v, int(ref[i, j]))
                break
        if bad:
            print(f"  [FAIL] {name} @({bad[0]},{bad[1]}): hw={bad[2]} sw={bad[3]}")
            ok = False
        else:
            print(f"  [PASS] {name}: {len(hw)} 个输出全部一致")
    return ok


def run_linebuffer_padded(img, W, lb_width):
    """带左右补边的行缓冲驱动

    驱动序列（模拟上游送数）：
      第 0,1 行：全 0（上边补）          共 2 行
      第 2..H+1 行：0,0 + img[i-2] + 0   共 H 行
      第 H+2 行：全 0（下边补）          共 1 行
    总行数 = H + 3

    输出的窗口坐标：
      当新像素写入第 L 行第 c 列时，三行窗口是 (L-2, L-1, L)，
      列窗口是 (c-2, c-1, c)。
      对应到补边图坐标：(L-2, c-2) 就是窗口左上角。
      再减去 1 个 pad 得到原图坐标。
    """
    H, Wd = img.shape
    lb = LineBuffer(lb_width, W)
    vals, coords = [], []
    total_rows = H + 3                      # 上1 + 原图H + 下1 + 额外1
    for L in range(total_rows):
        if L < 2:
            line = np.zeros(lb_width, dtype=np.int64)          # 上边补 2 行
        elif L < H + 2:
            line = np.concatenate([[0, 0], img[L - 2], [0]])    # 原图行 + 左右补
        else:
            line = np.zeros(lb_width, dtype=np.int64)          # 下边补
        for c in range(lb_width):
            v, val = lb.clock(int(line[c]))
            if v:
                # 旁补图坐标 = (L-2, c-2)；原图坐标 = 再各减 1
                oi, oj = L - 3, c - 3
                if 0 <= oi < H and 0 <= oj < Wd:
                    vals.append(val)
                    coords.append((oi, oj))
    return vals, coords


def sw_conv_valid(img_padded: np.ndarray, W: np.ndarray) -> np.ndarray:
    """对已补边图像做 valid 3x3 卷积"""
    a = np.asarray(img_padded, dtype=np.int64)
    w = np.asarray(W, dtype=np.int64)
    H, Wd = a.shape
    OH, OW = H - 2, Wd - 2
    out = np.zeros((OH, OW), dtype=np.int64)
    for i in range(OH):
        for j in range(OW):
            out[i, j] = int(np.sum(a[i:i + 3, j:j + 3] * w))
    return out


def test_sobel_visual():
    """用已知图像验证 Sobel 边缘检测是否符合直觉"""
    # 左半黑右半白的竖直边缘
    img = np.zeros((6, 8), dtype=np.int64)
    img[:, 4:] = 255
    W = np.array([[-1, 0, 1], [-2, 0, 2], [-1, 0, 1]])
    out = sw_conv(img, W)
    print("  竖直阶跃图像的 Sobel-x 输出:")
    for row in out:
        print("   ", " ".join(f"{v:5d}" for v in row))
    # 边缘在列 3-4 之间，Sobel-x 应该在那一列附近有最大响应
    col_energy = np.abs(out).sum(axis=0)
    peak = int(np.argmax(col_energy))
    print(f"  能量峰值列 = {peak}（期望 2 或 3，对应原图边缘）")
    return peak in (2, 3)


if __name__ == "__main__":
    print("=" * 64)
    print("滑窗卷积黄金模型自检")
    print("=" * 64)
    print("[1] 行缓冲 vs 软件卷积")
    r1 = test_against_sw()
    print("[2] Sobel 边缘检测直觉验证")
    r2 = test_sobel_visual()
    print("=" * 64)
    print("结果:", "全部通过" if (r1 and r2) else "存在失败")
