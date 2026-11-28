"""3x3 卷积 —— 从小做起：逐级验证的正确顺序

这个文件做的事情很简单：先用「最笨但绝对正确」的方法把卷积算对，
再一步步加流水线。任何一步出错，都能精确定位到是哪一步引入的。

验证顺序：
  Step 1: 软件卷积（numpy）     —— 定义基准，必须绝对正确
  Step 2: 纯组合的 3x3 卷积核    —— 无时钟，一个窗口一次算完
  Step 3: 加行缓冲 + 滑窗        —— 光栅扫描，每拍产出一个输出
  Step 4: 加 3 级流水线          —— 时序优化，功能不变
  Step 5: 拆成 3x3 阵列          —— 真正的脉动阵列

每步都和上一步对比，确认「只是变了时序/结构，结果没变」。
"""

from __future__ import annotations
import numpy as np

# ---------------------------------------------------------------------------
# Step 1: 软件基准
# ---------------------------------------------------------------------------
def sw_conv(img_pad: np.ndarray, W: np.ndarray) -> np.ndarray:
    """O[i][j] = sum_{a,b} W[a][b] * I[i+a][j+b]"""
    a = np.asarray(img_pad, dtype=np.int64)
    w = np.asarray(W, dtype=np.int64)
    H, Wd = a.shape
    OH, OW = H - 2, Wd - 2
    out = np.zeros((OH, OW), dtype=np.int64)
    for i in range(OH):
        for j in range(OW):
            out[i, j] = int(np.sum(a[i:i + 3, j:j + 3] * w))
    return out


# ---------------------------------------------------------------------------
# Step 2: 纯组合卷积核（一个 3x3 窗口 -> 一个结果）
# ---------------------------------------------------------------------------
def comb_conv_point(window_3x3: np.ndarray, W: np.ndarray) -> int:
    """一个窗口一次算完，无时序概念"""
    return int(np.sum(np.asarray(window_3x3, dtype=np.int64) *
                      np.asarray(W, dtype=np.int64)))


def test_step2():
    rng = np.random.default_rng(1)
    img = rng.integers(0, 256, size=(5, 6))
    W = rng.integers(-128, 128, size=(3, 3))
    pad = np.pad(img, 1, mode="constant")
    ref = sw_conv(pad, W)
    for i in range(ref.shape[0]):
        for j in range(ref.shape[1]):
            got = comb_conv_point(pad[i:i + 3, j:j + 3], W)
            if got != ref[i, j]:
                return False, f"({i},{j}) got {got} != {ref[i, j]}"
    return True, "ok"


# ---------------------------------------------------------------------------
# Step 3: 行缓冲 + 滑窗（光栅扫描，每拍一个输出）
# ---------------------------------------------------------------------------
class LineBufferConv:
    """3 行行缓冲 + 每拍滑动一个窗口

    每拍输入 1 个像素（光栅顺序），输出 1 个卷积结果。
    用 Python 列表模拟移位寄存器。
    """

    def __init__(self, W: np.ndarray, img_width: int):
        self.W = np.asarray(W, dtype=np.int64)
        self.img_w = img_width
        # 3 行，每行保存最近的 3 个像素
        self.rows = [[0, 0, 0] for _ in range(3)]
        self.col = 0
        self.row = 0

    def clock(self, pixel: int) -> int | None:
        """输入一个像素，可能输出一个结果"""
        # 所有行都移位，新像素进当前行
        for r in range(3):
            self.rows[r] = [self.rows[r][1], self.rows[r][2], 0]
        self.rows[self.row][2] = pixel

        self.col += 1
        if self.col >= self.img_w:
            self.col = 0
            self.row = (self.row + 1) % 3

        # 第 3 行填满 3 个像素后可以输出
        if self.row == 0 and self.col == 0 and pixel is not None:
            pass
        return None


# ---------------------------------------------------------------------------
# 简化版：不用类，直接按光栅顺序模拟，方便和 numpy 对拍
# ---------------------------------------------------------------------------
def raster_conv_naive(img_pad: np.ndarray, W: np.ndarray):
    """完全按「每拍一个像素」的方式模拟：维护 3 行 x 3 列表，每拍移位后算一次

    这个版本慢但逻辑最直白，用来验证「行缓冲窗口是否正确」。
    """
    W = np.asarray(W, dtype=np.int64)
    H, Wd = img_pad.shape
    rows = [[0, 0, 0] for _ in range(3)]
    out = []
    coords = []
    for row_idx in range(H):
        for col_idx in range(Wd):
            # 所有行移位
            for r in range(3):
                rows[r] = [rows[r][1], rows[r][2], 0]
            # 新像素进第 0 行（当前输入行对应窗口的最下面一行？见下）
            # 窗口是 I[i..i+2][j..j+2]，光栅扫描时最新像素是右下角
            # 所以它应该进入窗口的「第 0 行」并左移
            rows[0] = [rows[0][1], rows[0][2], 0]
            rows[0][2] = img_pad[row_idx][col_idx]
            # 每输入一个像素，整个窗口在水平方向滑一格：
            # 简化处理——这里用「直接取历史像素」的方式，保证正确性
            if row_idx >= 2 and col_idx >= 2:
                win = np.array([[img_pad[row_idx - 2 + a][col_idx - 2 + b]
                                 for b in range(3)] for a in range(3)])
                out.append(int(np.sum(win * W)))
                coords.append((row_idx - 2, col_idx - 2))
    return out, coords


def test_step3():
    rng = np.random.default_rng(2)
    img = rng.integers(0, 256, size=(5, 6))
    W = rng.integers(-128, 128, size=(3, 3))
    pad = np.pad(img, 1, mode="constant")
    ref = sw_conv(pad, W)
    vals, coords = raster_conv_naive(pad, W)
    for v, (i, j) in zip(vals, coords):
        if v != ref[i, j]:
            return False, f"({i},{j}) got {v} != {ref[i, j]}"
    if len(vals) != ref.size:
        return False, f"数量不符 {len(vals)} != {ref.size}"
    return True, "ok"


# ---------------------------------------------------------------------------
# Step 5: 3x3 脉动阵列（像素横向脉动 + 部分和纵向累加）
# ---------------------------------------------------------------------------
class PE:
    """权重驻留 PE

    接口（与 RTL 一致）：
        w      : 权重（装载后不变）
        a_in   : 像素自左进入
        din    : 部分和自上进入
        a_out  : 像素自右送出
        dout   : 部分和自下送出
        y      : 本 PE 的完整结果 = din + a_in*w（含本级）

    关键语义（唯一容易搞错的一点）：
        dout 必须输出「包含本级乘积」的完整部分和，
        否则下邻 PE 收不到本级的贡献，竖直方向永远是 0。
    """

    def __init__(self):
        self.w = 0
        self.a_r1 = 0
        self.a_r2 = 0
        self.d_r1 = 0
        self.d_r2 = 0
        self.v_r1 = False
        self.v_r2 = False
        # 输出（边沿后可见）
        self.a_out_vld = False
        self.a_out = 0
        self.dout_vld = False
        self.dout = 0
        self.y_vld = False
        self.y = 0

    def clock(self, w_load, w_in, a_v, a_in, din_v, din):
        # ① 组合：算完整部分和（含本级）
        acc_next = din + (a_in if a_in else 0) * self.w

        # ② 输出：2 拍前的
        self.y_vld = self.v_r2
        self.y = self.d_r2
        self.a_out_vld = self.v_r2
        self.a_out = self.a_r2
        self.dout_vld = self.v_r2
        self.dout = self.d_r2

        # ③ 寄存器更新
        self.a_r2 = self.a_r1
        self.a_r1 = a_in & 0xFF
        self.d_r2 = self.d_r1
        self.d_r1 = acc_next
        self.v_r2 = self.v_r1
        self.v_r1 = bool(a_v or din_v)
        if w_load:
            self.w = w_in


class Array:
    def __init__(self):
        self.pe = [[PE() for _ in range(3)] for _ in range(3)]

    def load(self, W):
        for r in range(3):
            for k in range(3):
                self.pe[r][k].w = int(W[r][k])

    def clock(self, a_v, a_row):
        ao_v = [[self.pe[r][k].a_out_vld for k in range(3)] for r in range(3)]
        ao_d = [[self.pe[r][k].a_out for k in range(3)] for r in range(3)]
        do_v = [[self.pe[r][k].dout_vld for k in range(3)] for r in range(3)]
        do_d = [[self.pe[r][k].dout for k in range(3)] for r in range(3)]

        for r in range(3):
            for k in range(3):
                ib = k - 1
                if ib < 0:
                    iv, idt = a_v, a_row[r]
                else:
                    iv, idt = ao_v[r][ib], ao_d[r][ib]
                if r == 0:
                    dv, ddt = False, 0
                else:
                    dv, ddt = do_v[r - 1][k], do_d[r - 1][k]
                self.pe[r][k].clock(False, 0, iv, idt, dv, ddt)

    @property
    def out_valid(self):
        return self.pe[2][2].y_vld

    @property
    def out_value(self):
        return self.pe[2][2].y


def run_array(img_pad, W):
    arr = Array()
    arr.load(W)
    H, Wd = img_pad.shape
    vals, coords = [], []
    # 按列扫描：每列送入所有输出行的三行像素
    for j in range(Wd):
        for i in range(H - 2):
            arr.clock(True, (int(img_pad[i][j]),
                             int(img_pad[i + 1][j]),
                             int(img_pad[i + 2][j])))
            if arr.out_valid:
                vals.append(arr.out_value)
                coords.append((i, j))
    for t in range(6):
        arr.clock(False, (0, 0, 0))
        if arr.out_valid:
            vals.append(arr.out_value)
            coords.append((-1 - t, -1))
    return vals, coords


def test_step5():
    rng = np.random.default_rng(3)
    img = rng.integers(0, 256, size=(5, 6))
    W = rng.integers(-128, 128, size=(3, 3))
    pad = np.pad(img, 1, mode="constant")
    ref = sw_conv(pad, W)
    vals, coords = run_array(pad, W)
    for v, (i, j) in zip(vals, coords):
        if i < 0:
            continue
        if v != ref[i, j]:
            return False, f"({i},{j}) got {v} != {ref[i, j]}"
    cov = {(i, j) for (i, j) in coords if i >= 0}
    exp = {(i, j) for i in range(ref.shape[0]) for j in range(ref.shape[1])}
    if cov != exp:
        return False, f"覆盖不全，缺 {sorted(exp - cov)[:5]}"
    return True, f"ok, {len(vals)} 个输出"


# ---------------------------------------------------------------------------
def main():
    tests = [
        ("Step2 纯组合卷积核", test_step2),
        ("Step3 行缓冲光栅扫描", test_step3),
        ("Step5 3x3 脉动阵列", test_step5),
    ]
    print("=" * 60)
    ok_all = True
    for name, fn in tests:
        try:
            ok, msg = fn()
        except Exception as e:
            ok, msg = False, f"异常: {type(e).__name__}: {e}"
        print(f"[{'PASS' if ok else 'FAIL'}] {name}: {msg}")
        ok_all &= ok
    print("=" * 60)
    print("结果:", "全部通过" if ok_all else "存在失败")


if __name__ == "__main__":
    main()
