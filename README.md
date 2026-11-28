# AXI4-Stream 3×3 卷积加速器（FPGA / Verilog）

一个**已通过 Vivado 仿真验证**的 3×3 卷积加速器：
AXI4-Stream 输入输出、行缓冲滑窗、9 点乘加阵列、16 位饱和输出，
硬件结果与 Python 软件模型**逐点完全一致（256/256）**。

---

## 一、当前状态

| 项目 | 状态 |
|---|---|
| RTL 综合/仿真 | ✅ Vivado 2025.1 行为仿真通过 |
| 数值正确性 | ✅ 256 个输出 vs Python 模型，**0 个不匹配** |
| AXI-Stream 协议检查 | ✅ TVALID 挂起时数据不变（T5 检查 PASS） |
| 输出个数 | ✅ 16×16 图像 → 16×16 输出，数量精确 |
| 综合/时序 | ✅ 综合后 100 MHz 收敛 WNS **+1.375 ns**；布线后内部 reg2reg **+0.692 ns** |
| 资源占用 | ✅ 9 个 DSP48E1、1070 LUT、771 FF（xc7a35ticsg324-1L，post-route） |
| 输出反压 | ✅ 随机 tready 下 256/256 数值一致（§6.2） |
| 多核验证 | ✅ sobel_x / mean / random / edge_y / laplace 全部 256/256 一致（§6.3） |
| 实现（opt/place/route/bit） | ✅ 流程跑通并出 bit；I/O 端口时序因未约束引脚不收敛，见 §6.4 |

仿真/综合都在 G 盘跑，不再复制到 C 盘（详见 §5.2）。

仿真实测输出（Sobel-x 核，前 2 行）：

```
   44    24    24    24    24    24    24   -44   -56     0     0   705   705     0     0  -765
  144    32    32    32    32    32    32  -144  -160     0     0   940   940     0     0 -1020
```

---

## 二、架构

```
              s_axis (8bit, AXI4-Stream)
                     │
                     ▼
          ┌─────────────────────┐
          │   line_buffer_3x3   │  3 行行缓冲，每拍滑出一个 3×3 窗口
          │  row0/row1/row2     │  内部按列号回绕，天然处理上边界
          └──────────┬──────────┘
                     │ 每拍 1 个窗口（9 个像素）
                     ▼
          ┌─────────────────────┐
          │   conv_mac_3x3      │  9 个乘法 + 4 级加法树 + 饱和
          │   9×DSP, 1 级流水    │
          └──────────┬──────────┘
                     │
                     ▼
              m_axis (16bit 有符号)
```

**为什么用行缓冲滑窗，而不用二维脉动阵列？**
3×3 卷积的输入复用度只有 9 倍，脉动阵列在二维方向上的复用优势体现不出来，
反而需要额外的 skew 寄存器；行缓冲 + 滑窗的吞吐同样是 1 像素/拍，
时序更容易收敛，控制逻辑更简单。这是 FPGA 上 3×3 卷积更常见的做法。
（如果想换成脉动阵列，必须能讲清楚这个权衡——见 §七）

---

## 三、接口约定

### 3.1 像素输入（AXI4-Stream）

- 位宽 `A_W = 8`，无符号
- 光栅扫描顺序，**每拍 1 个像素**
- `TLAST` 标记「一行结束」（每行最后一个像素）

### 3.2 补边规则（必须遵守，否则结果错位）

行缓冲**不做补边**，补边由上游负责：

```
每行 = 1 个 0 + 原图 Wd 个像素 + 1 个 0     → 共 IMG_W = Wd + 2 个
图像上方补 2 行全 0，下方补 2 行全 0        → 共 IMG_H = H + 4 行
```

**为什么左右只补 1 个而不是 2 个**：行缓冲在 `col >= 2` 时输出窗口
`(col-2, col-1, col)`；左补 1 个 0 时，`col=2` 的窗口正好对应原图第 0 列。
补多了会多输出一列——这是实际调试中踩过的坑。

### 3.3 权重

`w_in` 是 9×8 bit 的**并行端口**（不是 AXI-Stream），行优先：

```
w_in[7:0]    = 核[0][0]      w_in[15:8]  = 核[0][1]   ...
w_in[63:56]  = 核[2][1]      w_in[71:64] = 核[2][2]
```

**为什么权重不走 AXI-Stream**：权重只在帧开始装载一次，不需要高速通路。
若用 AXI-Stream 送权重，得额外做帧解析状态机；用寄存器/并行端口更简单。
这是可以主动讲的权衡点。

### 3.4 输出

- 位宽 `Y_W = 16`，有符号，**饱和**（不是回绕）
- 每个有效窗口输出 1 个结果
- `TLAST` 标记输出行结束

---

## 四、位宽与数值

| 参数 | 值 | 理由 |
|---|---|---|
| 像素 `A_W` | 8 bit 无符号 | 0..255 |
| 权重 `W_W` | 8 bit 有符号 | -128..127，能表示 Sobel 等差分核 |
| 乘积 | 16 bit | `255 × 128 = 32640` |
| 累加 `ACC_W` | 20 bit 有符号 | 9 项最大 `293760 < 2^19`，留余量 |
| 输出 `Y_W` | 16 bit 有符号 | 饱和到 `[-32768, 32767]` |

> **做 Python 比对时，饱和必须在两边都实现**。
> 只用随机核时结果会超出 16 位，如果软件模型不饱和、
> 硬件饱和，就会出现"大部分对、少数点错"的假象。这是第二次踩的坑。

---

## 五、怎么跑

### 5.1 前置：生成激励

```bash
python tb/Python/gen_stim.py
```

产出 `tb/stimulus.mem`、`stim_last.mem`、`weights.mem`、`expected.txt`。

### 5.2 跑仿真

工作目录就是 `G:\AXI4-Stream-Conv-Accel`（纯 ASCII），Vivado 直接跑，不拷贝、不要别名：

```bat
E:\Xilinx\2025.1\Vivado\bin\vivado.bat -mode batch -source G:\AXI4-Stream-Conv-Accel\run_sim.tcl -nojournal -nolog
```

Vivado GUI 里则是 `cd G:/AXI4-Stream-Conv-Accel` 后 `source run_sim.tcl`。

> **为什么目录名必须是 ASCII**（原来叫 `AXI4‑Stream 卷积…`）：那个 `‑` 是 U+2011
> 不换行连字符，Vivado 内部把路径转 ANSI 时会变成 `?`，直接报
> `couldn't read file "G:\AXI4?Stream …": no such file or directory`。
> 纯中文目录（如 `G:\试验区`）实测是正常的——**卡住的是那个连字符，不是中文**。
> 所以目录名里只用 ASCII 字母、数字、`-`、`_`。

工程产物统一放在 `build/`：

```
build/sim_proj/      run_sim.tcl 建的仿真工程
build/lb_proj/       run_lb.tcl 建的行缓冲单独测试工程
build/synth/PIPE0|1/ run_synth.tcl 的综合工程（各带 reports/）
build/synth_report.txt   PIPE=1 vs PIPE=0 的 WNS / 资源对比（脚本自动生成）
build/logs/          各次 vivado 运行的日志
```

`build/` 现在整包 1.8 MB。若哪天看到 `*.wdb` 涨到 GB 级（batch 模式下 xsim 会记录全部信号），
直接删掉即可，不影响 `hw_out.csv` 里的结果。

### 5.3 比对结果

```bash
python tb/Python/compare.py
```

期望输出：

```
硬件输出个数: 256
期望个数    : 256
[PASS] 全部 256 个输出与 Python 软件模型完全一致
```

---

## 六、综合、时序与验证

### 6.1 综合与时序（PIPE 对比）

`run_synth.tcl` 会把 PIPE=1 与 PIPE=0 各综合一遍，并自动汇总到 `build/synth_report.txt`。
约束：100 MHz（10 ns）+ 输入/输出 delay 各 2 ns，器件 xc7a35ticsg324-1L。下表是**带输出 FIFO** 的最终版：

| 配置 | WNS (ns) | TNS (ns) | 失败端点 | LUT | FF | DSP48E1 |
|---|---|---|---|---|---|---|
| PIPE=1（加法树中间打拍 + 输出打拍 + 输出 FIFO） | **+1.375** | 0.000 | 0 | 1107 | 771 | 9 |
| PIPE=0（纯组合加法树 + 输出 FIFO） | −2.785 | −44.527 | 16 | 1125 | 731 | 9 |

三条可以直接写进报告的结论：

1. **流水线把 100 MHz 从「差 2.8 ns」变成「余量 1.4 ns」**，代价只有 40 个 FF；
   吞吐不变（仍 1 像素/拍），只多 1 拍延迟。
2. **9 个 8×8 乘法全部进 DSP48E1（9/90）**。旧写法「取绝对值再条件取负」看起来省，
   综合后 DSP=0、乘法全落在 LUT 上（1783 LUT）；改成「两个操作数都显式扩成同宽 signed 再相乘」
   之后 DSP 才推断出来。**无符号×有符号混合乘法，想让工具上 DSP，就得先统一符号性。**
3. 加完寄存器后最差路径不再是「RAM 读 → 乘法 → 加法树」，而是
   「最后一级 20 bit 加法 → 饱和比较 → 输出端口」约 9 ns，所以 MAC 输出再打一拍
   （`MAC_OUT_REG`）是达标的关键；不加就只有 −3.5 ns。

### 6.2 输出反压（已完成）

MAC 是 4 级流水，下游一停，在途的 4 个结果没地方落，直接丢。所以
`conv_win_top` 在 MAC 和 `m_axis` 之间插了一级 `axis_data_fifo`（DEPTH=16，加输出寄存器共 17 个字），
并且**提前反压**：`s_axis_tready = (fifo_level < FIFO_DEPTH - FIFO_RESERVE)`，`FIFO_RESERVE=8`。
不能等 `full` 再停 —— 那时 4 个在途结果已经把 FIFO 写爆。

验证方式：TB 加 `` `ifdef BP_TEST ``，用 16 bit LFSR（seed `16'hACE1`）造随机 `m_axis_tready`（约 75% 就绪），
主侧驱动改成严格按 `tvalid/tready` 握手的状态机（valid 挂起期间 `tdata/tlast` 保持不变），
同一 seed 完全可复现。跑法：

```
set BP=1
vivado -mode batch -source run_sim.tcl     # 输出 hw_out_bp.csv
python tb/Python/compare.py tb/hw_out_bp.csv
```

结果：**256/256 数值一致，协议检查 0 错误**（sobel_x 与 laplace 两个核都跑过）。

踩坑：FIFO 第一版是「RAM 组合读直连端口」，16:1 读 mux + 2 ns output delay
让 WNS 从 +1.375 掉到 **−0.177**（17 个失败端点）。给 FIFO 加一级输出寄存器
（read-during-pop，稳态不掉拍）后恢复 +1.375，代价 32 个 FF、69 个 LUT。

### 6.3 多核数值验证（已完成）

`gen_stim.py` 支持命令行选核，配合同一套 TB 就能批量回归：

```
python tb/Python/gen_stim.py laplace
vivado -mode batch -source run_sim.tcl
python tb/Python/compare.py
```

| 核 | 权重 | 结果 |
|---|---|---|
| sobel_x | `[[-1,0,1],[-2,0,2],[-1,0,1]]` | ✅ 256/256 |
| mean | 全 1 | ✅ 256/256 |
| random | `rng(777)` 的 −128..127 | ✅ 256/256 |
| edge_y | `[[-1,-2,-1],[0,0,0],[1,2,1]]` | ✅ 256/256 |
| laplace | `[[0,1,0],[1,-4,1],[0,1,0]]` | ✅ 256/256 |

**这一步抓到一个真 bug**：`random` 核第一轮 6/256 不匹配 —— 期望 32767（饱和上限），
硬件给 −28552，两者差 61319。反推发现硬件算出的真和是 +36984，被截成了 16 位补码
（36984 − 65536 = −28552）。根因在饱和器：`y_hi` 写成 `{1'b0, 16'h7FFF, 4'b0}`，
拼出来是 32767 左移 4 位（≈2^19），比较永远不成立 —— 等于**根本没做饱和**，
超出 16 位的和直接回绕。sobel 核的动态范围只有 ±1020，所以一直没暴露。
改成 `localparam signed [19:0] Y_HI = 32767;` 之后 5 个核全过。
教训：**验证用例的数值范围必须覆盖饱和边界**，否则等于没测。

### 6.4 实现（post-route）

`run_impl.tcl` 走完 synth → opt → place → route → bitstream，结果写入 `build/impl_summary.txt`：

| 指标 | 数值 |
|---|---|
| post-route WNS（含 I/O 端口） | **−1.857 ns**（18 个违规端点，全部是 FF → 输出端口） |
| post-route 内部 reg2reg WNS | **+0.692 ns**（0 个违规） |
| LUT / FF / DSP | 1070 / 771 / 9 |
| 最差内部路径 | `u_mac.wgt_q_reg[59] → u_mac.sbm_d1_reg[17]`（乘法 → 加法树一级） |

**怎么读这个 −1.857**：本工程没有引脚约束，`clk` 的 IBUF→BUFG 走线是工具随便放的（这里 1.97 ns），
输出 OBUF 在 −1L 慢速角又是 2.83 ns，叠上 2 ns output delay，FF→端口这条路就差了 1.9 ns。
它不代表逻辑跑不到 100 MHz —— **内部 reg2reg 是 +0.692 ns，全部收敛**。
真上板要配 XDC（引脚 + IOSTANDARD + 板级时钟），然后重新评估 I/O 时序。

bitstream 已生成（`build/impl/conv_accel.bit`，2.09 MB），但 NSTD-1 / UCIO-1 被降级为警告，
**只能证明流程跑通，不能直接烧板**。

---

## 七、面试点：每个都能对应到代码

| 问题 | 回答要点 | 代码位置 |
|---|---|---|
| 为什么行缓冲要 3 行？ | 3×3 卷积需要当前行 + 前 2 行 | `line_buffer_3x3.v` |
| 边界怎么处理？ | 上游补边（上下 2 行 0、左右各 1 个 0），行缓冲只做滑窗 | `gen_stim.py: build_stream` |
| TVALID 能不能依赖 TREADY？ | 不能，会形成组合环 | `axis_register_slice.v` |
| 死锁怎么避免？ | 三条：TVALID 不依赖 TREADY、失速时数据保持、FIFO 打断组合路径 | `tb_conv_win.v` 协议检查 |
| FIFO 干什么用？ | 吸收突发 / 打断组合路径 / 反压隔离 / 跨时钟域 | `axis_data_fifo.v` 注释 |
| 无符号×有符号乘法怎么写才能省 DSP？ | 不能直接 `a * w`（a≥128 会被当成负数）；也不能靠「取绝对值+条件取负」，那样 DSP=0。做法是先把 a 零扩展、w 符号扩展成**同宽 signed** 再相乘 | `conv_mac_3x3.v` 的 `a_s / w_s` |
| 流水线怎么加？ | 乘法后打 1 拍，加法树在下一级 | `conv_mac_3x3.v` 的 `G_PIPE` |
| 为什么输出要饱和？ | 防止溢出回绕，且软件模型必须同步饱和 | `conv_mac_3x3.v: sat_val` |
| 3×3 阵列能不能算 3×3 卷积？ | 能，但必须复用（权重驻留 + 连续扫描），否则 PE 利用率只有 1/(N-2) | 见 `方案_AXI4-Stream_3x3_卷积脉动阵列.md` |

---

## 八、文件清单

```
rtl/
├── line_buffer_3x3.v     3 行行缓冲 + 窗口越界判断
├── conv_mac_3x3.v        9 点乘加 + 加法树 + 饱和 + 可选流水线
├── conv_win_top.v        顶层：AXIS 输入 → 行缓冲 → MAC → 输出
├── axis_data_fifo.v      AXIS 同步 FIFO（寄存输出，已接入输出侧，DEPTH=16）
└── axis_register_slice.v AXIS 打拍切片（讲解用，未接入数据通路）

tb/
├── Python/
│   ├── golden_linebuffer.py   位精确黄金模型（已通过 5 种核的自检）
│   ├── gen_stim.py            生成激励 .mem + expected.txt
│   └── compare.py             hw_out.csv ↔ expected.txt 比对
├── tb_conv_win.v        主测试平台（协议检查 + CSV 导出）
├── tb_debug.v           调试平台（逐拍打印内部信号）
├── stimulus.mem         激励（由 gen_stim.py 生成）
├── stim_last.mem        行结束标志
├── weights.mem          权重
├── expected.txt         期望输出
└── hw_out.csv           仿真实际输出（证据）

run_sim.tcl               Vivado 仿真脚本（主 TB）
run_lb.tcl                Vivado 脚本：只测行缓冲（排查窗口问题最快）
run_synth.tcl             Vivado 脚本：PIPE=1/0 综合 + 时序/资源对比
run_impl.tcl              Vivado 脚本：opt/place/route + bitstream + post-route 时序
build/                    所有 Vivado 产物（工程、报告、日志），见 §5.2
方案_AXI4-Stream_3x3_卷积脉动阵列.md   完整方案文档（含文献依据）
```

---

## 九、调试记录（踩过的坑，写报告时有用）

| 现象 | 根因 | 修法 |
|---|---|---|
| 输出全 0 | TB 的 `tvalid` 在 `tlast` 有效前就拉低，行缓冲看不到行结束 | 用 negedge 驱动，保证信号在 posedge 前稳定 |
| 输出 324 个 | 窗口没做列边界判断 | `cols_ok` 加 `col < IMG_W` |
| 每行多 1 个 | 左右补边补了 2 个 | 改成左右各 1 个 |
| Sobel-x 符号全反 | 窗口打包顺序与权重行优先顺序相反 | `win` 改成 `{r_bot_c0, ..., r_top_c2}` 行优先 |
| 只输出 224 个 | `IMG_H` 参数写成 18，实际送 20 行 | 改成 20 |
| `.mem` 找不到 | xsim 工作目录与工程目录不同 | Tcl 里向多个候选目录各拷一份 |
| Vivado 读不到脚本 | 目录名含 U+2011 连字符，ANSI 转换后变 `?` | 目录名改成纯 ASCII `AXI4-Stream-Conv-Accel`（§5.2） |
| 加了输出寄存器后 **0 个输出**，`tb_lb` 也是 0 窗口 | `line_buffer_3x3.v` 里 `win_valid` 被 `assign` 两次（主语句 + generate 分支），wire 双驱动 → X | 只保留 generate 里的驱动，中间信号 `win_valid_c / win_last_c` 各定义一次 |
| 256 个结果全是错的，数值正好是正确值的 **256 倍** | `a_s` 拼接写成了 `{1'b0, a, 8'b0}`，把像素放到了 bit[15:8]，等于左移 8 位 | 改成 `{{(PW-1-A_W){1'b0}}, 1'b0, a}`；改完立刻用 `compare.py` 复验 |
| 综合 DSP = 0，乘法全在 LUT 上 | 「取绝对值 + 条件取负」让工具放弃 DSP 推断 | 两个操作数显式扩成同宽 signed 再乘（§6.1 第 2 条） |
| WNS = −3.508 ns（100 MHz 不收敛） | 饱和比较 + 输出端口在同一个组合段里，9.02 ns | 加 `MAC_OUT_REG`，饱和结果再打一拍 |
| random 核 6/256 错，硬件值比期望小 65536 | 饱和上限写成 `{1'b0, 16'h7FFF, 4'b0}`，实际是 32767<<4，比较永不成立 → 没饱和，超范围就截断 | `localparam signed [19:0] Y_HI = (1<<15)-1`（§6.3） |
| 加了输出 FIFO 后 WNS 从 +1.375 掉到 −0.177 | FIFO 的 RAM 组合读 + 16:1 mux 直接驱动 m_axis 端口 | FIFO 加一级输出寄存器，read-during-pop 不掉拍（§6.2） |
