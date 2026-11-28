"""比对硬件输出与 Python 期望结果

用法：
    python compare.py [hw_out.csv] [expected.txt]

默认路径：
    hw_out.csv   —— Vivado 仿真产生的 CSV（在 build/sim_proj/sim_1/new/ 下）
    expected.txt —— gen_stim.py 产生的期望值

输出：PASS / FAIL + 首个差异位置 + 统计
"""

from __future__ import annotations
import csv
import os
import sys

HERE = os.path.dirname(os.path.abspath(__file__))
TB_DIR = os.path.dirname(HERE)


def load_hw(path: str):
    """读 hw_out.csv，返回 [(idx, value, last), ...]"""
    rows = []
    with open(path, newline="", encoding="utf-8") as f:
        for r in csv.reader(f):
            if len(r) < 3:
                continue
            try:
                rows.append((int(r[0]), int(r[1]), int(r[2])))
            except ValueError:
                continue
    return rows


def load_expected(path: str):
    vals = []
    with open(path, encoding="utf-8") as f:
        for line in f:
            line = line.strip()
            if line:
                vals.append(int(line))
    return vals


def load_dim(path: str) -> dict:
    info = {}
    with open(path, encoding="utf-8") as f:
        for line in f:
            if "=" in line:
                k, v = line.strip().split("=", 1)
                info[k] = v
    return info


def main():
    hw_path = sys.argv[1] if len(sys.argv) > 1 else None
    exp_path = sys.argv[2] if len(sys.argv) > 2 else os.path.join(TB_DIR, "expected.txt")

    # 自动找 CSV
    if hw_path is None:
        candidates = [
            os.path.join(TB_DIR, "hw_out.csv"),
            os.path.join(TB_DIR, "..", "build", "sim_proj", "sim_1", "new", "hw_out.csv"),
            os.path.join(os.getcwd(), "hw_out.csv"),
        ]
        for c in candidates:
            if os.path.exists(c):
                hw_path = c
                break

    if not hw_path or not os.path.exists(hw_path):
        print(f"[ERROR] 找不到硬件输出 CSV。请先跑仿真，或手动指定路径。")
        print(f"        尝试过: {hw_path}")
        return 1
    if not os.path.exists(exp_path):
        print(f"[ERROR] 找不到期望文件: {exp_path}")
        print(f"        请先运行 gen_stim.py")
        return 1

    print(f"硬件输出: {hw_path}")
    print(f"期望文件: {exp_path}")

    hw = load_hw(hw_path)
    exp = load_expected(exp_path)

    info_path = os.path.join(TB_DIR, "stim_info.txt")
    OW = 16
    if os.path.exists(info_path):
        info = load_dim(info_path)
        OW = int(info.get("OUT_W", 16))

    print(f"硬件输出个数: {len(hw)}")
    print(f"期望个数    : {len(exp)}")

    hw_vals = [v for (_, v, _) in hw]

    if len(hw_vals) != len(exp):
        print()
        print(f"[FAIL] 数量不一致: hw={len(hw_vals)} exp={len(exp)}")
        n = min(len(hw_vals), len(exp))
        bad = [i for i in range(n) if hw_vals[i] != exp[i]]
        print(f"        前 {n} 个中不匹配 {len(bad)} 个")
        if bad:
            i = bad[0]
            print(f"        首个差异 index={i}: hw={hw_vals[i]} exp={exp[i]}")
        return 1

    # 逐个比对
    diffs = [(i, a, b) for i, (a, b) in enumerate(zip(hw_vals, exp)) if a != b]

    print()
    if not diffs:
        print("[PASS] 全部 %d 个输出与 Python 软件模型完全一致" % len(exp))
        # 附带打印前几行，便于肉眼确认
        print()
        print("前 2 行结果（每行 %d 个）:" % OW)
        for r in range(min(2, len(exp) // OW)):
            sl = exp[r * OW:(r + 1) * OW]
            print("   ", " ".join(f"{v:6d}" for v in sl))
        return 0
    else:
        print("[FAIL] %d / %d 个输出不一致" % (len(diffs), len(exp)))
        print()
        print("前 10 个差异:")
        print(f"{'idx':>6} {'row':>4} {'col':>4} {'hw':>8} {'exp':>8} {'diff':>8}")
        for (i, a, b) in diffs[:10]:
            print(f"{i:>6} {i//OW:>4} {i%OW:>4} {a:>8} {b:>8} {a-b:>8}")
        return 1


if __name__ == "__main__":
    sys.exit(main())
