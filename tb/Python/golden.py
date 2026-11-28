"""3x3 卷积脉动阵列 —— 拍级参考模型

作用：
  1. 先用 Python 把数据流跑通、把时序算出来，再照着写 RTL（比反过来省时间）
  2. RTL 写完后作为「拍级对拍」的黄金模型（L1 级比对）
  3. 生成 numpy 直接卷积作为最终验收（L2 级比对）

--------------------------------------------------------------------------
一、卷积定义（必须先定死，否则行列接反）
--------------------------------------------------------------------------
  I 为已补边的输入图（(N+2) x (M+2)），W 为 3x3 卷积核，合法输出：
      O[i][j] = sum_{a=0..2} sum_{b=0..2} W[a][b] * I[i+a][j+b]      (i<N, j<M)

--------------------------------------------------------------------------
二、阵列拓扑（关键推导）
--------------------------------------------------------------------------
  阵列 3 行 x 3 列，PE(r,k) 持有 W[r][k]。

  每拍从三个行入口送入「像素列 j」的三个相邻行：
      行入口 0 <- I[i+0][j],  行入口 1 <- I[i+1][j],  行入口 2 <- I[i+2][j]
  像素沿行方向脉动（左->右），行内 k 级延迟 => PE(r,k) 看到 I[i+r][j+k]，
  乘以 W[r][k] 正好是 O[i][j] 的第 (r,k) 项。

  => 三行 PE 算的是**同一个输出行 i 的三个竖直抽头**，必须在竖直方向累加
     （din/dout 自上而下）。最底行 PE(2,2) 的 y 即 O[i][j]。

--------------------------------------------------------------------------
三、PE 流水线语义（严格定义，RTL 照着写）
--------------------------------------------------------------------------
  每拍做三步（这是标准「寄存输出」写法，不会重复计算）：

    ① 组合计算：用**当前寄存器** a_r1 / d_r1 / w 算下一级要存的值
         p_comb   = a_r1 * w
         acc_comb = d_r1 + p_comb
    ② 输出：用「2 拍前进入」的数据 a_r2 / d_r2 作为本拍输出
         y      = sat16(d_r2 + a_r2*w)
         a_out  = a_r2        （像素直接往下游送，不再额外延迟）
         dout   = d_r2
         三者的 valid 都是 v_r2（2 拍前进入时置 1 的那个）
    ③ 边沿更新：
         a_r2 <= a_r1 ;  a_r1 <= a_in
         d_r2 <= acc_comb ;  d_r1 <= din
         v_r2 <= v_r1 ;  v_r1 <= a_in_vld|din_vld

  延迟 = 2 拍，吞吐 = 1 拍/像素。a_out 与 y 的延迟一致，因此级联时
  左邻的像素和右邻的结果自然同拍。

  【为什么本轮特意强调语义】上一版把 y 和 a_out 各加了一次延迟，
  导致同一个像素被算了两次（测试值 12 应为 6）。级联硬件时这个错误
  表现为「卷积结果整体放大」，是最难查的一类 bug。
"""

from __future__ import annotations

import numpy as np

# ---------------------------------------------------------------------------
# 位宽参数（与 RTL 保持一致）
# ---------------------------------------------------------------------------
A_W = 8        # 像素位宽（无符号 0..255）
W_W = 8        # 权重位宽（有符号 -128..127）
ACC_W = 20     # 累加器位宽（有符号）
Y_W = 16       # 输出位宽（有符号）

Y_MAX = (1 << (Y_W - 1)) - 1      # 32767
Y_MIN = -(1 << (Y_W - 1))         # -32768


def sat(v: int, lo: int, hi: int) -> int:
    return lo if v < lo else (hi if v > hi else v)


def sat16(v: int) -> int:
    return sat(v, Y_MIN, Y_MAX)


def wrap(v: int, width: int) -> int:
    mask = (1 << width) - 1
    v &= mask
    if v & (1 << (width - 1)):
        v -= (1 << width)
    return v


def mac(a: int, w: int) -> int:
    """像素(无符号8) x 权重(有符号8)"""
    assert 0 <= a <= 255, f"像素超出范围: {a}"
    assert -128 <= w <= 127, f"权重超出范围: {w}"
    return a * w


# ---------------------------------------------------------------------------
# 单 PE
# ---------------------------------------------------------------------------
class PE:
    def __init__(self):
        self.w = 0
        self.a_r1, self.a_r2 = 0, 0
        self.d_r1, self.d_r2 = 0, 0
        self.v_r1, self.v_r2 = False, False
        # 输出（边沿后可见）
        self.a_out_vld, self.a_out = False, 0
        self.dout_vld, self.dout = False, 0
        self.y_vld, self.y = False, 0

    def clock(self, w_load: bool, w_in: int,
              a_in_vld: bool, a_in: int,
              din_vld: bool, din: int) -> None:
        # ============================================================
        # 流水线定义（2 级，严格对照 RTL）
        #
        # 端口：
        #   a_in / a_out : 像素，沿水平方向（左 -> 右）
        #   din  / dout  : 部分和，沿垂直方向（上 -> 下）
        #   y            : 本 PE 的最终结果（底行右列才是完整结果）
        #
        # 语义（务必记牢，这是整个阵列唯一容易搞错的地方）：
        #   PE 的输出 dout 必须已经是「包含本级乘加后的完整部分和」，
        #   否则下邻拿不到本级的贡献，竖直方向就永远是 0。
        #
        #   每一拍：
        #     组合：acc_next = din + a_in * w      （用本拍进来的新数据）
        #     输出：dout = 2 拍前算出的 acc_next
        #           y    = 同上（y 就是本级的完整部分和）
        #     寄存器：
        #           a_r1 <= a_in      ; a_r2 <= a_r1     （像素延迟 2 拍）
        #           d_r1 <= acc_next  ; d_r2 <= d_r1     （部分和延迟 2 拍）
        #           v_r1 <= valid     ; v_r2 <= v_r1
        # ============================================================
        # ---- ① 组合：本拍进来的数据算出完整部分和 ----
        acc_next = din + mac(a_in, self.w)

        # ---- ② 输出：取 2 拍前的寄存器 ----
        self.y_vld     = self.v_r2
        self.y         = sat16(self.d_r2) if self.v_r2 else 0
        self.a_out_vld = self.v_r2
        self.a_out     = self.a_r2
        self.dout_vld  = self.v_r2
        self.dout      = self.d_r2

        # ---- ③ 边界更新 ----
        self.a_r2 = self.a_r1
        self.a_r1 = a_in & 0xFF
        self.d_r2 = self.d_r1
        self.d_r1 = acc_next
        self.v_r2 = self.v_r1
        self.v_r1 = a_in_vld or din_vld
        if w_load:
            self.w = wrap(w_in, W_W)


class Array3x3:
    def __init__(self):
        self.pe = [[PE() for _ in range(3)] for _ in range(3)]

    def load_weights(self, W) -> None:
        W = np.asarray(W, dtype=np.int64)
        assert W.shape == (3, 3)
        for r in range(3):
            for k in range(3):
                self.pe[r][k].w = wrap(int(W[r][k]), W_W)

    def clock(self, a_vld: bool, a_row) -> None:
        # 采样本拍所有 PE 的输出（同拍级联会出大错）
        ao_v = [[self.pe[r][k].a_out_vld for k in range(3)] for r in range(3)]
        ao_d = [[self.pe[r][k].a_out     for k in range(3)] for r in range(3)]
        do_v = [[self.pe[r][k].dout_vld  for k in range(3)] for r in range(3)]
        do_d = [[self.pe[r][k].dout      for k in range(3)] for r in range(3)]

        for r in range(3):
            for k in range(3):
                if k == 0:
                    in_v, in_d = a_vld, int(a_row[r])
                else:
                    in_v, in_d = ao_v[r][k - 1], ao_d[r][k - 1]
                if r == 0:
                    dv, dd = False, 0
                else:
                    dv, dd = do_v[r - 1][k], do_d[r - 1][k]
                self.pe[r][k].clock(False, 0, in_v, in_d, dv, dd)

    @property
    def out_valid(self) -> bool:
        return self.pe[2][2].y_vld

    @property
    def out_value(self) -> int:
        return self.pe[2][2].y


def run_pipeline(img_padded: np.ndarray, W: np.ndarray):
    """按列扫描灌入阵列，返回 (值列表, 坐标列表)"""
    arr = Array3x3()
    arr.load_weights(W)

    N, M = img_padded.shape
    OH, OW = N - 2, M - 2

    vals, xy = [], []
    for j in range(M):
        for i in range(OH):
            arr.clock(True, (int(img_padded[i][j]),
                             int(img_padded[i + 1][j]),
                             int(img_padded[i + 2][j])))
            if arr.out_valid:
                vals.append(arr.out_value)
                xy.append((i, j))
    for _ in range(4):
        arr.clock(False, (0, 0, 0))
        if arr.out_valid:
            vals.append(arr.out_value)
            xy.append((-1, -1))
    return vals, xy


# ---------------------------------------------------------------------------
# 软件参考（L2 验收基准）
# ---------------------------------------------------------------------------
def numpy_conv(img_padded: np.ndarray, W: np.ndarray) -> np.ndarray:
    a = np.asarray(img_padded, dtype=np.int64)
    w = np.asarray(W, dtype=np.int64)
    H, Wd = a.shape
    out = np.zeros((H - 2, Wd - 2), dtype=np.int64)
    for i in range(H - 2):
        for j in range(Wd - 2):
            out[i, j] = int(np.sum(a[i:i + 3, j:j + 3] * w))
    return out


# ---------------------------------------------------------------------------
# 自检
# ---------------------------------------------------------------------------
def test_pe():
    ok = True
    p = PE()
    p.w = -1
    for _ in range(2):                       # 输入进入
        p.clock(False, 0, True, 7, False, 0)
    for _ in range(2):                       # 2 拍后出结果
        p.clock(False, 0, False, 0, False, 0)
    if not (p.y_vld and p.y == -7):
        print(f"  [FAIL] 单 PE 延迟: y_vld={p.y_vld} y={p.y}")
        ok = False

    p2 = PE()
    p2.w = 2
    ys = []
    for i in range(6):
        p2.clock(False, 0, i < 2, 3, False, 0)
        if p2.y_vld:
            ys.append(p2.y)
    if ys != [6, 6]:
        print(f"  [FAIL] 单 PE 吞吐: {ys} != [6, 6]")
        ok = False
    return ok


def test_unit_kernel():
    W = np.zeros((3, 3), dtype=np.int64)
    W[0, 0] = 1
    img = np.arange(36, dtype=np.int64).reshape(6, 6)
    pad = np.pad(img, 1, mode="constant")
    hw, xy = run_pipeline(pad, W)
    sw = numpy_conv(pad, W)
    for v, (i, j) in zip(hw, xy):
        if i >= 0 and v != sw[i, j]:
            print(f"  [FAIL] 单位核 @({i},{j}): hw={v} sw={sw[i,j]}")
            return False
    cov = {(i, j) for (i, j) in xy if i >= 0}
    exp = {(i, j) for i in range(sw.shape[0]) for j in range(sw.shape[1])}
    if cov != exp:
        print(f"  [FAIL] 覆盖不全，缺 {sorted(exp-cov)[:5]}")
        return False
    return True


def test_random():
    rng = np.random.default_rng(0)
    kernels = {
        "sobel_x": np.array([[-1, 0, 1], [-2, 0, 2], [-1, 0, 1]]),
        "mean": np.ones((3, 3), dtype=np.int64),
        "random": rng.integers(-128, 128, size=(3, 3)),
        "extremes": np.array([[-128, 127, -128], [127, -128, 127], [-128, 127, -128]]),
    }
    ok = True
    for name, W in kernels.items():
        img = rng.integers(0, 256, size=(7, 5))
        pad = np.pad(img, 1, mode="constant")
        hw, xy = run_pipeline(pad, W)
        sw = numpy_conv(pad, W)
        bad = None
        for v, (i, j) in zip(hw, xy):
            if i < 0:
                continue
            if v != sat16(int(sw[i, j])):
                bad = (i, j, v, sat16(int(sw[i, j])))
                break
        if bad:
            print(f"  [FAIL] {name} @({bad[0]},{bad[1]}): hw={bad[2]} sw={bad[3]}")
            ok = False
        else:
            print(f"  [PASS] {name}")
    return ok


if __name__ == "__main__":
    print("=" * 64)
    print("3x3 脉动阵列拍级模型自检")
    print("=" * 64)
    print("[1] 单 PE 测试")
    r1 = test_pe()
    print("    ", "PASS" if r1 else "FAIL")
    print("[2] 坐标映射（单位核）")
    r2 = test_unit_kernel()
    print("    ", "PASS" if r2 else "FAIL")
    print("[3] 随机图 + 多种核")
    r3 = test_random()
    print("    ", "PASS" if r3 else "FAIL")
    print("=" * 64)
    print("结果:", "全部通过" if (r1 and r2 and r3) else "存在失败")
