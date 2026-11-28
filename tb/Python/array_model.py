"""3x3 脉动阵列 —— 修正版（严格按 数据流时序推导.md 实现）

============================================================
核心修正（这是之前所有失败的根源）
============================================================
之前：acc = din + a_in * w        （din 滞后 1 拍，a_in 是当拍 -> 不对齐）
现在：acc = din + a_r1 * w        （a_r1 滞后 1 拍，与 din 同拍 -> 对齐）

时序表（STAGES=1）：
  行入口每拍同时送 p[j] = (I[i][j], I[i+1][j], I[i+2][j]) 三行像素

  PE(r,k) 在 t = j+k 拍看到像素列 p[j]
  PE(r,k) 在 t = j+k+1 拍完成本级乘加（含 1 拍寄存器延迟）
  此时 PE(r-1,k) 的部分和也恰好在 t = j+k+1 拍到达 -> 天然对齐，垂直链路无需额外延迟

============================================================
"""
from __future__ import annotations
import numpy as np

A_W, W_W, ACC_W, Y_W = 8, 8, 20, 16
Y_MAX = (1 << (Y_W - 1)) - 1
Y_MIN = -(1 << (Y_W - 1))


def sat16(v: int) -> int:
    return Y_MIN if v < Y_MIN else (Y_MAX if v > Y_MAX else v)


class PE:
    """权重驻留 PE，1 拍输出延迟

    端口：
      a_in  -> a_out : 像素横向（左->右），延迟 1 拍
      din   -> dout  : 部分和纵向（上->下），延迟 1 拍
      y              : = dout，本 PE 的完整部分和（含本级）
    """

    def __init__(self):
        self.w = 0
        self.a_r1 = 0        # 像素，1 拍
        self.din_r = 0       # 垂直输入，1 拍（与 a_r1 同拍）
        self.d_r1 = 0        # 结果，1 拍
        self.v_r1 = False
        # 输出（边沿后可见）
        self.out_vld = False
        self.a_out = 0
        self.dout = 0

    def clock(self, w_load: bool, w_in: int,
              a_v: bool, a_in: int,
              din_v: bool, din: int) -> None:
        if w_load:
            self.w = w_in

        # ============================================================
        # 关键：din 和 a_in 必须同时"进"同一级寄存器后做乘加，
        #       否则两者相差一拍，累加的是不同像素。
        # 所以 din 也要有一个寄存器 d_in_r，与 a_r1 同拍。
        # ============================================================
        acc_next = self.din_r + self.a_r1 * self.w

        # ---- 输出：1 拍前的 acc_next ----
        self.out_vld = self.v_r1
        self.a_out = self.a_r1
        self.dout = self.d_r1

        # ---- 更新寄存器 ----
        self.a_r1 = a_in & 0xFF
        self.din_r = din              # din 与 a_in 同拍进寄存器
        self.d_r1 = acc_next
        self.v_r1 = bool(a_v or din_v)

    @property
    def y(self) -> int:
        return sat16(self.dout)

    @property
    def y_vld(self) -> bool:
        return self.out_vld


class Array3x3:
    def __init__(self):
        self.pe = [[PE() for _ in range(3)] for _ in range(3)]

    def load_weights(self, W) -> None:
        W = np.asarray(W, dtype=np.int64)
        for r in range(3):
            for k in range(3):
                self.pe[r][k].w = int(W[r][k])

    def clock(self, a_v: bool, a_row) -> None:
        # 采样，避免同拍级联
        ao_v = [[self.pe[r][k].out_vld for k in range(3)] for r in range(3)]
        ao_a = [[self.pe[r][k].a_out for k in range(3)] for r in range(3)]
        do_v = [[self.pe[r][k].out_vld for k in range(3)] for r in range(3)]
        do_d = [[self.pe[r][k].dout for k in range(3)] for r in range(3)]

        for r in range(3):
            for k in range(3):
                if k == 0:
                    iv, idt = a_v, int(a_row[r])
                else:
                    iv, idt = ao_v[r][k - 1], ao_a[r][k - 1]
                if r == 0:
                    dv, ddt = False, 0
                else:
                    dv, ddt = do_v[r - 1][k], do_d[r - 1][k]
                self.pe[r][k].clock(False, 0, iv, idt, dv, ddt)

    @property
    def out_valid(self) -> bool:
        return self.pe[2][2].y_vld

    @property
    def out_value(self) -> int:
        return self.pe[2][2].y


# ---------------------------------------------------------------------------
# 驱动：对每个输出行 i，连续送入 j = 0..(W-3) 的像素列
# ---------------------------------------------------------------------------
def run_array(img_pad: np.ndarray, W: np.ndarray):
    """返回 {(i,j): 结果} 字典"""
    arr = Array3x3()
    arr.load_weights(W)
    H, Wd = img_pad.shape
    OH, OW = H - 2, Wd - 2

    res = {}
    # 按输出行 i 驱动：每行连续送 OW 个像素列，然后排空
    for i in range(OH):
        for j in range(OW):
            arr.clock(True, (int(img_pad[i][j]),
                             int(img_pad[i + 1][j]),
                             int(img_pad[i + 2][j])))
        # 排空 6 拍，收集输出
        outs = []
        for _ in range(8):
            arr.clock(False, (0, 0, 0))
            if arr.out_valid:
                outs.append(arr.out_value)
        # 输出顺序：第 j 个输出对应第 j 个窗口
        for j, v in enumerate(outs[:OW]):
            res[(i, j)] = v
        if len(outs) < OW:
            raise RuntimeError(f"行 {i}: 输出不足 {len(outs)} < {OW}")
    return res


def sw_conv(img_pad, W):
    a = np.asarray(img_pad, dtype=np.int64)
    w = np.asarray(W, dtype=np.int64)
    H, Wd = a.shape
    out = np.zeros((H - 2, Wd - 2), dtype=np.int64)
    for i in range(H - 2):
        for j in range(Wd - 2):
            out[i, j] = int(np.sum(a[i:i + 3, j:j + 3] * w))
    return out


def test_pe_chain():
    """两个 PE 垂直串联：同一像素加两次"""
    p0, p1 = PE(), PE()
    p0.w = 1
    p1.w = 1
    got = []
    for t in range(8):
        v = t < 3
        a = [5, 6, 7][t] if v else 0
        p0.clock(False, 0, v, a, False, 0)
        d0v, d0d = p0.out_vld, p0.dout
        p1.clock(False, 0, v, a, d0v, d0d)
        if p1.out_vld:
            got.append(p1.dout)
    exp = [10, 12, 14]
    ok = got == exp
    print(f"  [{'PASS' if ok else 'FAIL'}] PE 垂直串联: got={got} exp={exp}")
    return ok


def test_array():
    ok = True
    rng = np.random.default_rng(11)
    kernels = {
        "unit": np.array([[1, 0, 0], [0, 0, 0], [0, 0, 0]]),
        "sobel_x": np.array([[-1, 0, 1], [-2, 0, 2], [-1, 0, 1]]),
        "mean": np.ones((3, 3), dtype=np.int64),
        "random": rng.integers(-128, 128, size=(3, 3)),
    }
    for name, W in kernels.items():
        img = rng.integers(0, 256, size=(5, 6))
        pad = np.pad(img, 1, mode="constant")
        ref = sw_conv(pad, W)
        try:
            res = run_array(pad, W)
        except RuntimeError as e:
            print(f"  [FAIL] {name}: {e}")
            ok = False
            continue
        bad = None
        for (i, j), v in res.items():
            e = sat16(int(ref[i, j]))
            if v != e:
                bad = (i, j, v, e)
                break
        if bad:
            print(f"  [FAIL] {name} @({bad[0]},{bad[1]}): got={bad[2]} exp={bad[3]}")
            ok = False
        else:
            print(f"  [PASS] {name}: {len(res)} 个输出全部正确")
    return ok


if __name__ == "__main__":
    print("=" * 60)
    print("[1] PE 垂直串联")
    r1 = test_pe_chain()
    print("[2] 3x3 阵列 vs 软件卷积")
    r2 = test_array()
    print("=" * 60)
    print("结果:", "全部通过" if (r1 and r2) else "存在失败")
