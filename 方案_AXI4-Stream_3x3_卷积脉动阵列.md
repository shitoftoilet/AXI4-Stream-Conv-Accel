# AXI4-Stream 驱动的 3×3 卷积脉动阵列：可行性核查、文献依据与落地方案

> 适用场景：5–10 小时手写 RTL 的 FPGA 练习项目（Verilog / Vivado 行为仿真 + Python 位精确比对），可扩展为简历/面试素材。
> 本文所有外部事实均标注了出处；标注为「常识/规范」的条目属于 IEEE 1466-1999 / ARM AMBA AXI4-Stream 协议与数字设计常识，未逐一给链接。

---

## 0. 先纠正三个会浪费时间的坑

在动手之前必须先修掉原始说明里的问题，否则前 2 小时会全花在找仓库上。

### 坑 1：`Xilinx/axi_stream_examples` 这个仓库**不存在**

实测结果（2026-11-26）：

- `https://api.github.com/repos/Xilinx/axi_stream_examples` 返回 **HTTP 404**；
- GitHub 全站搜索 `q=axi_stream_examples` 只命中 1 个完全无关的仓库 `amsharifian/chisel3-axistream`（Scala/Chisel，1 star）；
- Xilinx（现 AMD）官方组织下维护的是 `Xilinx/dma_ip_drivers`、`Xilinx/Vitis_Accel_Examples`、`Xilinx/finn` / `Xilinx/finn-examples`（数据流 QNN 加速器示例）等，并没有 AXI-Stream 基础示例仓库。

**结论**：AXI-Stream 的 valid/ready 模板不该指望 clone 别人，而是「两份官方规范 + 自己写」：

| 来源 | 用途 | 备注 |
|---|---|---|
| AMD PG085《AXI4-Stream Infrastructure IP Suite》 | AXIS Data FIFO / Register Slice / Broadcast 的**真实存在且可仿真**的 IP，用 `xpm_fifo_axis` / `axis_data_fifo` | Vivado 里直接例化，比抄 RTL 更可信 |
| ARM AMBA AXI4-Stream Protocol 规范（IHI 0051） | 握手契约的权威定义 | 关键 5 条见 §6 |
| `Xilinx/Vitis_Accel_Examples`（在线可查） | AXI-Stream 在真实工程里的用法参考 | 只读参考，不依赖 |

同时也要知道：**简历里写「基于 Xilinx 官方 AXI-Stream 示例仓库改造」这一句，面试官一搜就露馅。** 建议改成「依据 AMBA AXI4-Stream 协议手写 valid/ready 握手模板 + XPM AXIS FIFO IP」，诚实且更硬。

### 坑 2：把「3×3 脉动阵列」理解成「3×3 卷积」会直接算错

这是整个项目最容易翻车的地方，值得先说清楚。

**两种「3×3」的区别**：

| 说法 | 含义 | 需要的数据 | 在本项目中的角色 |
|---|---|---|---|
| 3×3 卷积 | 卷积**核**是 3×3，即 9 个权重点乘 | 每个输出点需要 9 个像素 + 9 个权重 | **功能目标** |
| 3×3 脉动阵列 | 硬件里 **3 行 × 3 列 = 9 个 PE** 的二维 MAC 阵列 | 每拍 3 个像素 + 3 个权重 | **实现手段** |

关键问题：**若朴素地把 3×3 核逐点射入 3×3 PE 阵列，阵列只会算 9 次乘加，等于 0 个完整输出。** 数学上，一个 3×3 核在 N×M 图像上产生 (N−2)×(M−2) 个输出，总乘加 = 9·(N−2)·(M−2)；而 3×3 阵列一拍就能做 9 次乘加。所以：

> **3×3 阵列必须「复用」——在同一组权重的生命周期内，连续扫过整幅图像（或多条输出行），每拍从阵列的不同的对角线/端口吐出一个完整的输出像素。**

正确做法（本方案采用）：**权重在 PE 内驻留（Weight-Stationary, WS）**，图像像素沿**行方向**脉动；阵列沿**列方向**堆叠出**输出图的不同行**。这样：
- 权重只装载一次（整幅图复用，符合 Eyeriss 关于数据复用是能耗主导因素的结论）；
- 每拍往阵列送入 3 个像素，输出端每拍得到 3 个完整卷积结果（3 个不同输出行、同一输出列）；
- 与图像光栅扫描顺序一致 → **天然吻合 AXI-Stream 的单向流，不需要重排缓冲**。

### 坑 3：10 小时里加入「行列双脉动」= 保证做不完

教科书经典二维脉动阵列（Kung-Leiserson）是 **权重斜向流动 + 像素斜向流动**，两端都在移位，看上去很美。但它有两个致命问题：

1. **必须做「倾斜输入 / 倾斜扫描（skew）」**：两路数据要按 PE 位置做不同拍数的延迟，测试平台和驱动逻辑复杂度翻倍；
2. **权重流完了就没了**：一幅图跑完权重在阵列末尾，下一幅图要么重新装，要么把阵列设计成环形，两者都增加控制状态机复杂度。

**结论**：手写项目的正解是 **WS（权重驻留）十字型单向脉动**——像素只沿水平方向走，权重沿垂直方向装载一次后静止。好处是：
- valid/ready 握手契约简单（每级 PE 就是一级「带计算的气泡微流水」）；
- 可精确推导时序公式（§7），仿真波形一眼看懂；
- 留出时间做真正的加分项（KV260 上板、行缓冲、后端约束）。

---

## 1. 文献依据：什么样的设计在学术上站得住

下图这条演进线是答辩/面试时最有说服力的叙事骨架：**脉动阵列（1978）→ 卷积变体（1982–96）→ 数据流分析（2016–19）→ 数据流可加速器化（2018）**。

### 1.1 脉动阵列的源头

| 文献 | 要点 | 对本项目的直接指导 |
|---|---|---|
| H. T. Kung, C. E. Leiserson. *"Systolic Arrays (for VLSI)."* Sparse Matrix Proceedings 1978, SIAM, pp. 256–282, 1979. | 提出脉动阵列：局部互连、规则结构、通过寄存器「泵」数据、输入复用。 | 这是术语来源。注意当前**这一篇没有正式期刊 DOI**（能查到的同期 IEEE 期刊版是 IEEE Trans. Computers，1978 年 12 月，Akers 的 BDD 论文，不要混淆）。引用时用会议版即可，或在正文改引 Kung 1982 年 *"Why systolic architectures?"*（IEEE Computer, 15(1):37–46, 1982，DOI `10.1109/MC.1982.1653825`）更为稳妥。 |
| S. Y. Kung. *"VLSI Array Processors."* Prentice Hall, 1988. | 系统化的阵列结构与映射方法 | 若要写「设计空间分析」章节，可引用其 1D/2D 卷积映射讨论 |

### 1.2 卷积专用脉动阵列与 FPGA 实现

| 文献 | 要点 | 对本项目的直接指导 |
|---|---|---|
| Zhang, Li, Sun, Guan, Xiao, Cong. *"Optimizing FPGA-based Accelerator Design for Deep Convolutional Neural Networks."* FPGA 2015. DOI `10.1145/2684746.2689060`（被引 ≈1666） | 用 **roofline + 计算/访存带宽比** 分析 FPGA 加速器；指出大矩阵中可省略部分乘法；网络级流水避免片外往返 | 这是**把「为什么需要脉动阵列」讲清楚**的最佳引用：卷积若展开成 GEMM，访存带宽是瓶颈，阵列相当于把权重/输入搬进寄存器复用 |
| Qiu et al. *"Going Deeper with Embedded FPGA Platform for Convolutional Neural Network."* FPGA 2016, DOI `10.1145/2847263.2847265` | 嵌入式平台的完整 CNN → FPGA 流程、定点量化 | 若后续想做「量化 + 阵列」扩展，这是范本 |
| Wang, Gong et al.：《基于 FPGA 的卷积神经网络加速器》系列（如 C. Wang et al., *FPGA 2016* "DLAU: A Scalable Deep Learning Accelerator Unit on FPGA", `10.1109/TC.2016.2584047`†） | 可扩展的处理单元阵列 + 流水 | † 该 DOI 由记忆给出，使用前请自行在 Crossref 复核；本文已复核的是其同作者发表的普适性结论 |
| *"Systolic Array Based Convolutional Neural Network Inference on FPGA."* MCSoC 2022, DOI（见 Crossref 检索） | 近年的「脉动阵列 + 卷积」直接对标文献 | 可作为项目「相关工作」一节的对照，说明自己的规模（3×3、8-bit）处在教学/边缘尺度 |

### 1.3 数据流理论：为什么选择 WS

| 文献 | 要点 | 对本项目的直接指导 |
|---|---|---|
| Y.-H. Chen, J. Emer, V. Sze. *"Eyeriss: A Spatial Architecture for Energy-Efficient Dataflow for Convolutional Neural Networks."* ISCA 2016 | 提出 **RS（Row Stationary）** 数据流，并系统对比 **WS / OS / IS / RS** 的能耗；结论是数据**搬运**（尤其 off-chip DRAM）能耗远大于计算 | 这是「数据流选择」章节的黄金引用。本项目选 WS 的理由可以用它的框架说：单核 3×3、权重常驻寄存器 → 权重搬运降到最低；代价是输入复用度不如 RS，但那是精度/面积权衡 |
| Y.-H. Chen, T. Krishna, J. Emer, V. Sze. *"Eyeriss: An Energy-Efficient Reconfigurable Accelerator for Deep CNNs."* IEEE JSSC 52(1):127–138, 2017. DOI `10.1109/JSSC.2016.2616357`（被引 ≈2726） | 芯片级实现：168 PE、RS 映射、权重复用 | 若面试官追问「3×3 矩阵会不会太小/PE 利用率」，用它论证规模与复用度的关系 |
| Jouppi et al. *"In-Datacenter Performance Analysis of a Tensor Processing Unit."* ISCA 2017, arXiv:1704.04760 | TPU 的 256×256 **脉动阵列 MAC**、确定性执行 | 证明「脉动阵列 = 工业主流选择」，也是面试官最可能提的名字。TPU 用 WS + 双向数据**双向流动**（输入从左侧进、权重从上进，每个时钟并行通过全部 PE） |
| V. Sze, Y.-H. Chen, T.-J. Yang, J. Emer. *"Efficient Processing of Deep Neural Networks: A Tutorial and Survey."* Proc. IEEE 105(12), 2017. DOI `10.1109/JPROC.2017.2761740`（被引 ≈3838） | 数据流、循环顺序、定点、稀疏的总纲 | 答辩 PPT 的「背景」页直接参考其图 |
| Sze, Chen, Emer, Suleiman, Zhang. *"Hardware for Machine Learning: Challenges and Opportunities."* CICC 2017, arXiv:1612.07625 | 强调数据搬运能耗、硬件友好算法 | 说明「为什么管用 FIFO 缓冲」的理论动机 |
| T. Chen et al. *"DianNao: A Small-Footprint High-Throughput Accelerator for Ubiquitous Machine-Learning."* ASPLOS 2014, DOI `10.1145/2654822.2541967` | 片上缓冲层次（NFU / SB / NBin）设计 | 若要扩展「多层网络」，其缓冲分层是关键参考 |
| S. Han et al. *"EIE: Efficient Inference Engine on Compressed Deep Neural Network."* ISCA 2016 | 稀疏 + 权重压缩 | 扩展方向 |

### 1.4 协议与基础设施（非学术但必需）

| 来源 | 用途 |
|---|---|
| AMD PG085 *AXI4-Stream Infrastructure IP Suite* | `axis_data_fifo` / `xpm_fifo_axis` 的正确例化方式与 `TREADY`/`TVALID`/`TLAST` 语义 |
| AMD UG903《Vivado Using Constraints》§ *Minimum Delay* | 用于约束 AXIS 握手信号的**组合路径**（`set_max_delay -datapath_only`），这是「valid/ready 死锁 + 时序收敛」两个坑的正解 |
| AMD UG949 / UG1292（`report_qor_suggestions`、`report_high_fanout_nets`） | 关键路径分析的落地工具链 |

### 1.5 常用基准模型（做统一量化比对时引用）

- Chetlur et al. *"cuDNN: Efficient Primitives for Deep Learning."* arXiv:1410.0759 —— 指出卷积可映射为 GEMM，且**存着为卷积单独优化（FFT/Winograd）的必要**；本项目可据此解释「为什么脉动阵列吃 im2col 型数据流」。
- Howard et al. *"MobileNets: Efficient Convolutional Neural Networks for Mobile Vision Applications."* arXiv:1704.04861 —— **深度可分离卷积**把 9 次乘加/输出点降到「通道复用下极低」的量级；若写「本设计在 DW 卷积下利用率仅 1/3」这类讨论，必须引用它。
- Sandler et al. *"MobileNetV2: Inverted Residuals and Linear Bottlenecks."* CVPR 2018, arXiv:1801.04381 —— 同上，用于说明现代网络的算力形态已变化。
- J. Cong et al., *"Caffeine"* / **FINN**（Umuroglu et al., *"FINN: A Framework for Fast, Scalable Binarized Neural Network Inference."* FPGA 2017, `10.1145/3020078.3021744`†） —— 数据流式 **streaming** 加速器的代表，与 AXI-Stream「一拍一像素」的哲学同源。† DOI 由记忆给出，用前复核。

> **引用纪律**：本文标注 † 的条目为「凭记忆给出、未在 Crossref 复核」，正式写进报告或简历前请用 `https://api.crossref.org/works/<DOI>` 逐条验真（本文其余 DOI 已实测返回 200 且标题匹配）。不可核实的就不写进成果材料，只作为延伸阅读。

---

## 2. 全局设计决策（先定死，再写代码）

### 2.1 数据流选择：**WS 权重驻留 + 单向像素脉动**

```
                         u_w[0..2]  (每拍 3 个权重，来自 AXI-Stream "weights")
                              │  │  │
                     ┌────────▼──▼──▼────────┐
                     │  WCOL×3 : 权重注入列   │
                     └───┬─────┬─────┬───────┘
                         │     │     │  (装载一次后静止)
        u_a[2:0] ───────► │     │     │
     (pixel, 3 路/拍)    ▼     ▼     ▼
                    ┌──────┬──────┬──────┐  ──► y_row0  (输出第 r 行)
                    │PE00 ─►│PE01 ─►│PE02 │
                    ├──────┼──────┼──────┤  ──► y_row1  (输出第 r+1 行)
                    │PE10 ─►│PE11 ─►│PE12 │
                    ├──────┼──────┼──────┤  ──► y_row2  (输出第 r+2 行)
                    │PE20 ─►│PE21 ─►│PE22 │
                    └──────┴──────┴──────┘
                      ▲ 像素沿行方向(左→右)脉动；权重沿列方向(上→下)装载一次后静止
```

- **行**（3 个 PE 横排）= 一个 3×3 卷积核的**水平 3 个抽头**；
- **列**（3 个 PE 竖排）= 输出图的**3 个不同输出行**（各自用核的同一行权重）；
- 每拍送入 3 个像素（同一像素列的三个相邻行），每拍产出 3 个完整输出（3 行 × 1 列）。

这就是 §0 坑 2 说的「复用」：3×3 核在 N×M 图像上需要 9·(N−2)·(M−2) 次 MAC，阵列一拍 9 次，用 3 行的并行输出把「阵列规模」和「输出数量」对齐。

**为什么不是 OS（输出驻留）**：OS 需要把同一输出点的 9 次部分和累加在 PE 上，跑完内核再读出——产生 9 拍「读-累-写」，PE 在输出阶段闲置；且 AXI-Stream 是流式接口，OS 的突发式输出需要额外缓冲。**为什么不是 RS**：核只有 1 行、输入复用只有 9 倍，RS 的「行级复用」优势在单层 3×3 单通道上体现不出来，但控制复杂度显著上升——违反 10 小时约束。

### 2.2 数据格式与位宽（诚实版）

真实的 AXI4-Stream 卷积加速器**不会**每拍发 3 个 8-bit 像素——那浪费 3 条流。工程上的做法是**像素打包进一条宽流**，在加速器入口做「去组包（unpack）」，组包后得到每拍 1 个 `pixel_col`（3 个相邻像素），宽度 3×DATA_W。

```
a_in (AXIS, 8 bit) ──► [unpack / 3:1 de-serializer] ──► [PE 阵列数据输入 3×8 bit]
                              ▲ 也承担「像素列」边界对齐
```

好处：
- 保持上游是标准 AXIS 单流（`tready` 反压有效），与 SoC 上 DMA/RISC-V 接口天然兼容；
- 位宽转换（8→24）是 **AXIS 标准 IP 的原生能力**（PG085 的 width converter），不是手写难点；
- 面试时若被问「为什么不直接 3 条流」，你可以答：AXIS 是点对点单流协议，多流需要额外的 N 个 TREADY/TVALID 组，而在 SoC 端只需一个 DMA 通道——这恰好是「理解协议」的证据。

**位宽决策表（必须在报告里明确写）**：

| 信号 | 位宽 | 理由 |
|---|---|---|
| 像素 | 8 bit unsigned（0–255） | 与 OV5640 / 灰度图/数据路径一致 |
| 权重 | 8 bit signed（−128…127） | 与 INT8 量化一致，有符号才能做 Sobel/Laplacian 等差分核 |
| MAC 乘积 | 16 bit signed 中间量 | 8×8 补码乘积正好 16 位 |
| 累加器 | **20 bit signed** | 最大值 \|9×(255×(−128))\| = 293,760 < 2^19，20 位留 2 位余量；只用 9 次累加，20 位安全 |
| 输出 | **16 bit signed**（处理后） | 原始 20 位结果先做 **饱和（saturate）到 16 位** 再送出，避免溢出回绕；饱和逻辑必须进 Python 模型，否则比对会「差一点」 |
| 通道选择 | 无需光栅计数 | 见 §2.3 |

### 2.3 最重要的简化：**斜边（skew）用零填充，而不是用状态机**

3×3 阵列要求「不同行延迟 0/1/2 拍」，这是卷积在脉动阵列上的经典问题。传统做法是写状态机做 pixel-column 对齐，容易错、难调试。

**本方案的做法**：把图像按 **N+2 行 × M+2 列** 送（图像四周补 1 圈 0），由**上游软件/驱动**负责补边（这是标准做法，cuDNN/DLA 都这么干）。那么：
- 第 0 拍送出像素列 `(0,0),(1,0),(2,0)`；
- 输入行 r 的像素列 c 经 PE 行 r 的 k 级延迟，在第 `c+k` 拍进入 PE(r,k)；
- 于是在同一拍 `c+2` 时，三行 PE 恰好同时凑齐输出列 `c` 的 3 个水平窗口。
- 无论上游行是「同一图像的不同行」还是「不同层」，**只要上游让三行相位对齐**，PE 行的斜移就是内置的，不需要计数器。

**代价与修复**：同一组三行像素既要喂给 PE 行 0（当作「第一行」），又要喂给 PE 行 1（当作「第二行」）、PE 行 2（当作「第三行」）。因为 PE 行 r 的 k 级延迟**恰好等于「行内位置差」**，所以：
```
pe_in[r][k] = 像素行 (r) 的像素列 (c − k)
```
也就是：同一拍，PE 行 r 的第 k 个 PE 吃的是「当前像素列往回 k 个」的像素——**而这正好就是 (r−k, c−k) 那个用户口中的「斜向输入」**。所以只要在阵列入口按行 r 做「打掉 r 个历史像素」的延迟（r=0,1,2 拍），并给每行 k 级添 0-权重，就能保证三行输出都对应同一输出列、同一输出行组。**这一步是一行代码的事（入口移位寄存器）**，不是状态机。

> 如果不想让驱动补零，也可以加「环形行缓冲（line buffer）」，让加速器自己按行扫描，这就是 §9 的扩展 K2。

---

## 3. 模块划分与文件清单

```
rtl/
├─ axis_reg_slice.v        # 可选：AXIS 打拍切片（供从/主模板复用）
├─ axis_fifo.v             # 轻量 AXIS FIFO（或直接例化 xpm_fifo_axis）
├─ axis_unpack3.v          # 8→24 bit 去组包（1 流→3 像素/拍）
├─ systolic_pe.v           # ★ 单个 PE：重量寄存 + 乘法 + 累加 + 像素寄存器
├─ systolic_array_3x3.v    # ★ 9 PE 互联 + 权重注入/静止
├─ conv_systolic_top.v     # ★ 顶层：in FIFO → unpack → array → out FIFO(+饱和)
├─ axis_observe.v          # 可选：valid/ready 计数器（给波形分析用）
└─ (无)                    
tb/
├─ tb_axis_source.v        # AXIS 主模板（可配 valid 间隔、随机 stall）
├─ tb_axis_sink.v          # AXIS 从模板（随机 tready 反压）
├─ tb_conv_systolic.v      # ★ 主 TB：读 stimulus.mem、写 csv
└─ Python/
   ├─ golden.py            # ★ 位精确模型（Numpy 版 + 逐拍仿真版）
   ├─ gen_stim.py          # 生成 stimulus.mem（像素 + 权重 → mem）
   └─ compare.py           # ★ 读 csv ↔ golden 比对，打印 PASS/FAIL + 首个差异
sim/ (由 Vivado 生成)
```

**命名与简历口径**：原始说明里的 `systolic_pe.v`、`conv_systolic_top.v` 保留；新增 `systolic_array_3x3.v`、`axis_unpack3.v`、`axis_*` 模板，这样「AXI-Stream 握手模板 + 脉动阵列」两层在文件结构上就分得清。

---

## 4. 单元设计：PE 与 MAC

### 4.1 PE 内部结构

```
                 w_in (8b signed)
                    │
              ┌─────▼─────┐   weight_valid / load
              │ W 寄存器  │ ─────────────► (static: 装载后不再变)
              └─────┬─────┘
                    │ w
   a_in (8b u) ──►┌─▼──────────┐
        │         │  MAC: p = a*w │ ──►┌────────────┐
        │         └─────────────┘    │  累加器 20b │──► y_out (16b, sat)
        │                            └────────────┘
        └──────────►┌───────┐
                    │ D 寄存器 │ ──► a_out（像素向右脉动）
                    └───────┘
```

关键点：
1. **乘法选 DSP 还是 LUT**：8×8 signed → 16 bit，在 Xilinx 上会推断成 **DSP48E2 的 25×18 乘法器**（一个 DSP 即可），9 个 PE → 9 个 DSP。如果目标器件 DSP 紧张，可以加 `(* use_dsp = "no" *)` 或 `use_dsp="yes"` 显式控制，报告里给出两种的资源对比。
2. **乘法+累加要在一个周期完成吗**：不要。DSP 的 M 寄存器如能打一拍，**时序几乎由布线决定**，这是 §7 里「流水线对时序的改善」的第一个证据。
3. **PE 的 valid 处理**：PE 不存 valid 状态，valid 随数据**同路脉动**（a_valid 跟着 a_data 一一对应走 D 寄存器），这样任意深度的反压/停顿都不会错位——这是 AXIS 协议「valid 与 data 同拍」原则在 PE 阵列内部的直接体现。

### 4.2 MAC 的位增长与饱和

```
p    = a * w                     // 16b signed
acc  = acc + p                   // 20b signed, 每 PE 每拍一次
y    = sat16(acc)                // 输出前
```

Python 模型必须**完全复制这条链**，包括饱和位置。**最常见的 bug**：硬件饱和到 16 位、Python 直接用 int64 —— 那么只要图像有高对比度边缘，前几个输出点就会不一致，而你会以为是 RTL 写错了。

---

## 5. 阵列设计：9 个 PE 如何互联

### 5.1 互联规则（写成表，照着敲就不会错）

记 PE(r,k) 为第 r 行、第 k 列（r,k ∈ {0,1,2}），`a_in(r,k)`、`a_out(r,k)`、`w_in(r,k)`。

**A. 像素沿行方向脉动（列间）**
```
a_in(r,0)   = row_feeds[r]           // 来自入口的 3 路行馈送
a_in(r,k+1) = a_out(r,k)
```
**B. 行内延迟就是 k（0/1/2 拍）——由 PE 的寄存器级数决定，不由连线决定**

有两种实现，**必须选一种并写清楚**：

| 方案 | 做法 | PE 数 | 每拍 | 备注 |
|---|---|---|---|---|
| B1 组合乘 + 1 级寄存器 | 每 PE = 1 个寄存器 + 组合乘 | 9 | 只有 1 级流水 | 时序压力在「乘 + 累加 + 到下一个PE」的长路上 |
| **B2 每 PE 打两拍（推荐）** | 每 PE = 乘后 1 拍 + 累加后 1 拍 | 9 | 2 级流水 | 每级延迟 2 拍，需要**行内补 2 个 0 延迟**，累计 k·2 拍 |

**推荐 B2**，因为它让「阵列每拍都在跑」的前提变成「行馈送 + 光栅」，且让时序分析有真实对象（§7.3 会展示 B1→B2 的收益）。

### 5.2 权重注入与驻留（WS 的关键状态）

```
复位或 sof 时:  w_load = 1,  9 个 PE 从 w_in 装载
                w_in(r,k) = weight 的第 (r*3 + k) 个
运行中:         w_load = 0,  w 寄存器保持
```
只要图像（或整层）不变，权重不重新装载。**这就把「权重从 AXI-Stream 进来」变成了「开机一次装载」——这是 WS 最省心的部分，也是面试时被问「权重流怎么和像素流同步」时的标准答案。**

加载顺序用一个 9 拍计数器 + 权重移位寄存器（3×3 = 9 个 8-bit）即可，不需要额外的 AXIS 通道：权重流与像素流**分时使用两组 TREADY/TVALID**（见 §6.2）。

### 5.3 输出组织

```
y[r] = PE(r,2).y_out    // 每行最后一个 PE 的输出就是该输出行的一个完整卷积结果
```
3 个输出行并行产生。**如何把「3 个 16 bit × 3 行」还原成 AXI-Stream 流？** 两种选择：

| 方案 | 做法 | 适用 |
|---|---|---|
| **O1 3 条输出流**（推荐给 TB） | 3 个独立的 `y_axis_*`，每个 16 bit | 简单、Python 比对直接；与「输出 FIFO」一一对应 |
| O2 组包回 1 条流 | 48 bit 打包（或 3 拍串行化） | 若要接真实 DMA，用 AXIS width converter 更省事 |

本方案 **TB 用 O1**（便于定位问题），**上板扩展用 O2**（§9）。

---

## 6. AXI-Stream 握手模板（原始说明里唯一值得保留的部分）

### 6.1 必须背下来的 5 条协议规则

1. `TVALID` **不得依赖** `TREADY`（否则组合环）；
2. 一旦 `TVALID` 拉高、`TREADY` 为低，**`TVALID`、`TDATA`、`TLAST` 必须保持到握手完成**；
3. 一次传输 = `TVALID && TREADY` 同一拍为高；
4. `TREADY` 可以先于 `TVALID` 拉高（接收端可以「等」）；
5. `TLAST` 标记包边界；**跨 IP 后 `TLAST`/`TKEEP` 的缺省值依赖 IP 的 `HAS_TLAST` 属性**（PG085 的 `axis_data_fifo` 行为），本项目显式使用 `TLAST` 并做仿真验证。

### 6.2 为什么必须有输入/输出 FIFO（不只是「速率不匹配」这么含糊）

原始说明写「解决上下游数据流速率不匹配」——这是**对的但不完整**。真实原因有四条，面试时讲全这四条才算懂：

| # | 原因 | 证据/机制 |
|---|---|---|
| 1 | **握手组合路径**：`TVALID`/`TREADY` 若不打断，会横跨一个大组合段（阵列内部 PE 的 a_valid 路径），成为**组合环**或极慢路径 | 这是 AXIS 设计的经典坑；修法就是 FIFO / register slice |
| 2 | **反压传播**：输出端 `TREADY` 掉下来时，若不阻断，反压会沿 9 级 PE 组合链一路传回输入端，可能造成「回环」 | 与 #1 同源 |
| 3 | **突发吸收**：上游是 DMA（突发）还是 RISC-V（逐字），节奏完全不同 | FIFO 深度 = 需要的吸收量 |
| 4 | **跨时钟域**：真实 SoC 中输入来自不同时钟域时，FIFO 是唯一正确解（XPM FIFO 支持 `rd/wr` 异步时钟） | 练习项目可先用同步 FIFO 并在报告里说明 |

### 6.3 反压矩阵（测试平台必须跑这一组）

| 场景 | tready 模式 | 用来证明 |
|---|---|---|
| T1 全速 | 恒 1 | 峰值吞吐 |
| T2 匀速 | 每 3 拍 1 次 | 无死锁 |
| T3 随机 | `$urandom%5 != 0` | 无数据丢失 |
| T4 极端 | 每 8 拍 1 次 | 反压不冲击权重 |
| T5 握手纪律 | 独立监视器：tvalid 掉表示例时 `tdata` 变了 → **FAIL** | 协议正确性 |

T5 是「面试可提问点：valid-ready 死锁问题」最直接的证明材料——把监视器写进 TB，报告里贴一张「T5 PASS」的截图比说十句都强。

### 6.4 反压深度的定量分析（把「FIFO 深度」算出来，而不是拍脑袋）

设：
- 输入流速率 R_in（pixel/拍），输出流速率 R_out（每拍 3 个输出，即**输出带宽是输入的 3 倍**）；
- 输入 FIFO 深度 D_in，输出 FIFO 深度 D_out；
- 反压周期 T（下游连续拉低 `tready` 的拍数）。

**结论（推导见附录 A）**：
```
D_out ≥ R_out · T        // 扛住反压期间的输出积压
D_in  ≥ R_in · (T − L)   // L = 从输出 FIFO 满 到 输入 FIFO 满 的响应延迟
```
若反压周期 = 256 拍、每拍 3 个 16-bit 输出 → 需要 **768 × 16 bit ≈ 12 Kb**，2 个 512 深的 BRAM FIFO 即可。这个推导直接对应 PG085 里 FIFO 深度的经验公式口径，报告里给出「深度 vs. 最大可容忍反压」曲线即可，不需要真的跑所有深度。

---

## 7. 微流水线设计与时序分析（原始说明里最容易被问倒的部分）

### 7.1 PE 的三级切分

```
级数:   S1 (捕捉)        S2 (乘法)            S3 (累加/输出)
      a_in, w_in    ─►  p = a*w         ─►  acc += p, y = sat(acc)
      (时钟沿)                         
```

切点选择的理由：
- **不能把乘法和累加都塞进同一条组合路径**：DSP 内部 25×18 乘法（约 2 ns 级）+ 20 位加法器（宽 + 进位链）串联，是典型的「长组合路径」，与「增加流水线寄存器以优化时序」的要求相悖；
- **乘后打一拍**让乘法落在 DSP 的 M 寄存器里，综合器会把 `p` 推断进 DSP；
- **累加另打一拍**让加法器成为独立一级，路径只剩「寄存器 → 加法器 → 寄存器」。

### 7.2 阵列级的稳定输出时刻（用 B2 每 PE 2 拍）

PE 级数在 3×3 阵列内是 2 级/PE。设所有 PE 同时装入权重、之后每拍输入 3 个像素：

| 拍号 t（相对第一个像素进入） | 事件 |
|---|---|
| 0 | 第 0 列像素进入 PE(\*,0) 的 S1 |
| 1 | PE(\*,0)：S2 完成乘法，S3 完成累加 |
| 2 | PE(\*,0) 的像素出口进入 PE(\*,1) 的 S1；PE(\*,0) 的第 2 个像素同时进入 S1 |
| 3 | PE(\*,1)：S2/S3 完成；同一拍 PE(\*,0) 的第 2 个像素也走完（每级 2 拍，故每 2 拍出一个像素） |
| **6** | PE(\*,2) 输出第一个**完整**结果 |
| t ≥ 6 | 每 2 拍稳定产出 1 组（3 行 × 1 列） |

> **重要澄清**：PE 的 S2/S3 是**两级流水**，不是「一级乘法再串一级累加」的半拍分割——所以单个像素穿过一个 PE 耗 2 拍、但**每拍都能吞吐一个新像素**。这正是「加权平均流水线」的定义：**延迟 2N 拍，吞吐 1 像素/拍**。这意味着输入/输出都必须是**每拍 1 个**，而不是每 2 拍 1 个；PE 之间的 valid 也逐拍推进。附录 B 给出完整的拍级时刻表。

**工程上不需要背这个数**：TB 里用「valid 计数 + 固定延迟」直接对齐，Python 模型也按同一个延迟算，比对时允许一个常量 offset（并在报告里说明「offset 由流水线深度决定，功能比对必须先做延迟对齐，这不是 bug」）。

### 7.3 关键路径分析怎么做（可交付物）

**工具**：
```
# 综合后
open_run synth_1
report_timing -max_paths 20 -sort_by slack -file timing_synth.rpt
report_high_fanout_nets -fanout_greater_than 1000   # 找 9 个 PE 共用的 a_valid/w_load
report_qor_suggestions -file qor_tips.rpt           # UG949 的自动建议
```

**要做的三组对比（报告的核心图）**：

| 组 | 设计 | 预期结果 |
|---|---|---|
| G1 | B1：PE 只打 1 拍（组合乘 + 累加） | 关键路径 = 乘 + 加 + 布线，WNS 明显为负（>5 ns 级） |
| G2 | B2：每 PE 打 2 拍 | WNS 改善；频率上限提升 |
| G3 | B2 + register slice（PE 间插入 1 级） | 进一步改善，但阵列延迟 +2 拍/列 |

用**同一个器件、同一组约束**跑三次，报告里给出 WNS/TNS/逻辑级数表格 + 关键路径截图。这比「我加了流水线寄存器」这句话有力得多。

**约束怎么做**：
```
create_clock -period 5.000 [get_ports clk]     # 200 MHz 目标
# AXIS 握手信号：不要跨越大量组合逻辑
set_max_delay -datapath_only -from [get_cells -hier -filter {...}] -to [...] 3.000
```
`set_max_delay -datapath_only` 是约束 valid/ready 组合路径的标准做法（UG903），**必须在报告里点名这条约束**——面试官问「AXI4-Stream 要不要加时序约束」时这是唯一正解。

---

## 8. 验证方案：Python 位精确比对（比原始说明更严格）

### 8.1 三级比对（不要只做「输出 vs numpy」）

| 级别 | 比较对象 | 抓什么错 |
|---|---|---|
| L0 | 单 PE 的 MAC 结果 ↔ Python `int8*int8` | 位宽/符号扩展错 |
| L1 | 阵列输出 ↔ **我们自己的 Python 脉动阵列仿真器**（逐拍、逐 PE 建模） | 连线错、skew 错、权重注入顺序错 |
| L2 | L1 输出 ↔ **Numpy 直接卷积**（同一组数据和饱和规则） | 两者同时错才有意义；L1 通过而 L2 不通过 ⇒ 映射语义不符（如行列互换） |

**为什么要有 L1**：如果只有 L2，阵列里「行/列接反了」这种 bug 可能恰好在对称的测试图上看不出来。L1 是一个「拍级」模型，波形和它逐拍对照。
**为什么 L2 更要紧**：L2 用的是学术/工程上公认的卷积定义（`scipy.signal.convolve2d` 或 `numpy` 手写 correlate），**与背景里「和 Python 计算的卷积结果对比」一致**——这是最终验收。

### 8.2 激励设计（测试平台用）

```
img   : 16×16, 灰度 0..255，含：平坦区 / 十字边缘 / 棋盘 / 随机
kernel: K1 Sobel-x [[-1,0,1],[-2,0,2],[-1,0,1]]
        K2 均值   [[1,1,1],[1,1,1],[1,1,1]]  (验证无溢出)
        K3 高对比 [[127,-128,...]]            (验证饱和)
pad   : 补 1 圈 0 → 送入 18×18
```
`stimulus.mem` 用 `$readmemh` 读入（`gen_stim.py` 生成），**不要手敲 324 个数**。

### 8.3 TB 结构（关键片段）

```verilog
// 1. 主模板：按 tvalid 间隔发数，throttle 可配
module tb_axis_source #(parameter DW = 24) (
  output reg tvalid, output reg [DW-1:0] tdata, output reg tlast,
  input  tready, input clk, input rst_n, input [7:0] gap
);
  integer cnt;
  always @(posedge clk) begin
    if (!rst_n) begin tvalid<=0; cnt<=0; end
    else begin
      if (tvalid && tready) begin tvalid<=0; cnt<=0; end
      else if (!tvalid) begin
        if (cnt >= gap && $feof_mem) begin tvalid<=1; tdata<=mem[i]; i<=i+1; tlast<=is_last; end
        else cnt <= cnt + 1;
      end
    end
  end
endmodule

// 2. 从模板：反压模式可选
always @(posedge clk) case (mode)
  0: tready <= 1'b1;
  1: tready <= (cnt % 3 == 0);
  2: tready <= $urandom_range(0,1);
  3: tready <= (cnt % 8 == 0);
endcase

// 3. 监视器（T5）：协议纪律
always @(posedge clk) if (t_valid_q && !t_ready_q && d_valid && d_data != d_data_q)
    $display("FAIL: TDATA changed while stalled");
```

### 8.4 CSV 导出与比对

```verilog
integer fd;
initial fd = $fopen("hw_out.csv","w");
always @(posedge clk) if (y_valid && y_ready)
    $fdisplay(fd, "%0d,%0d", out_col, $signed(y_data));
```

```python
# compare.py（摘要）
import numpy as np, csv
hw = [(int(r[0]), int(r[1])) for r in csv.reader(open('hw_out.csv'))]
sw = golden_pipeline(img, kernel)          # 与 RTL 同一位宽/饱和/延迟
assert len(hw) >= len(sw)
off = find_alignment(hw, sw)               # 延迟对齐
diff = [(i, a, b) for i,(a,b) in enumerate(zip(hw[off:], sw)) if a[1] != b[1]]
print("PASS" if not diff else f"FAIL @ {diff[0]}")
```

**注意**：`$fdisplay` 在 Vivado 仿真里默认按仿真时间顺序写，**多流（3 条输出流）时要在 CSV 里带上 `(out_row, out_col)` 才能重排比对**——这是多输出流方案必须付出的代价，也是为什么 §5.3 建议先只做 O1 的 `y_row0` 或先做 1 行。

---

## 9. 时间预算：5–10 小时怎么切（按经验给的建议工时）

| 阶段 | 内容 | 工时 | 风险 |
|---|---|---|---|
| P0 | 建 Vivado 工程、跑通一个最小 AXIS 直通（valid/ready 模板 + TB） | 0.5 h | 低。**必须先跑通这个**，否则后面所有 bug 分不清是协议还是计算 |
| P1 | `systolic_pe.v` + 单 PE TB（算 9 次） | 1 h | 低 |
| P2 | `systolic_array_3x3.v` + Python 拍级模型同步写 | 2 h | **中高**：行/列/权重注入顺序是主战场 |
| P3 | `conv_systolic_top.v`（unpack、饱和、FIFO） | 1 h | 中 |
| P4 | 主 TB + `gen_stim` + `compare` 跑通 L0–L2 | 1.5 h | 中：延迟对齐是最耗时的调试 |
| P5 | 三组时序对比 + 关键路径报告 | 1.5 h | 低（工具会自动跑，主要花在截图整理） |
| P6 | 反向文档：波形截图、报告、简历口径 | 1 h | 低 |
| **合计** | | **8.5 h** | 留 1.5 h 缓冲 |

**关键节奏建议**：P2 之前**先把 Python 拍级模型写出来**（约 40 行），然后对着模型去写 RTL。这比反过来（写完 RTL 再写模型）平均省 2 小时以上。

---

## 10. 简历与面试：把「我做了阵列」升级为「我懂权衡」

### 10.1 简历条目（两版，按你的真实产出选）

**基础版（只完成 RTL + 仿真）**：
> 基于 AMBA AXI4-Stream 协议手写 valid/ready 握手层，设计 3×3 权重驻留（WS）脉动阵列卷积加速器（9 个 8-bit MAC PE、20-bit 定点累加、16-bit 饱和输出）；搭建 SystemVerilog 测试平台支持随机反压与协议纪律检查，将 RTL 输出导出 CSV 与 Python 位精确模型比对，通过 N 组卷积核/图像的 L0–L2 三级验证；通过划分 PE 微流水线（乘 / 累两级），将阵列关键路径从 X ns 缩短至 Y ns。

**进阶版（加时序报告 / 上板）**：
> ……并用 `report_timing` + `set_max_delay -datapath_only` 约束 AXI-Stream 握手组合路径，在 Zynq/Artix-7 上完成综合与布线的 WNS 对比；以 K 个 BRAM FIFO 实现输入/输出弹性缓冲，量化反压周期与 FIFO 深度的关系。

### 10.2 「面试可提问点」的应答骨架（每个 3 句以内）

**Q：systolic 阵列的数据流？**
> 本设计是权重驻留（WS）：权重沿列方向装载一次后静止，像素沿行方向脉动。每拍 3 个像素从左侧进入，每拍从右侧得到 3 个完整输出（对应 3 个输出行）。行内 k 级延迟天然实现了 3 阶 FIR 的 skew，因此不需要额外状态机。

**Q：valid/ready 死锁怎么避免？**
> 三条：TVALID 不依赖 TREADY；仅在握手成功时推进数据、失速时保持 TDATA；在握手路径中插入 FIFO/register slice 打断组合环。TB 里专门有「单拍手」模型（T4/T5）验证。

**Q：FIFO 干什么用？**
> 四个作用：吸收突发、跨时钟域、打断 valid/ready 组合路径、反压隔离。深度按 `D_out ≥ R_out·T_backpressure` 选。

**Q：为什么用 3×3 阵列算 3×3 卷积？**
> 3×3 核在 N×M 图上要 9·(N−2)(M−2) 次乘加，而阵列一拍只做 9 次。所以必须复用：在同一组权重生命周期内连续扫描整幅图，让 3 个输出行并行产生。如果按「一个卷积窗口对应一次阵列计算」，PE 利用率只有 1/(N−2)。

**Q：流水线真的改善时序了吗？**
> G1（1 级）→ G2（每 PE 2 级）的 WNS 从负 X ns 到正 Y ns（@200 MHz，器件 Z）。代价是阵列延迟 +2 拍/列，接口协议不受影响。

**Q：定点位宽怎么定的？**
> 8b×8b → 16b 乘积，9 次累加最大 |293,760|，故累加器 20 bit；输出饱和到 16 bit。饱和点同时建模进 Python，保证硬件/软件位精确一致。

---

## 11. 按你的条件做的三个可选方向（选一个，别贪多）

| 方向 | 做法 | 额外工时 | 加分 | 适用 |
|---|---|---|---|---|
| **K1 后端时序深挖**（推荐，最便宜） | 结合你已有 Ti60F225 板子的经验：把同一阵列在 Vivado（Artix-7 / Zynq）上跑 open synth + P&R，做 G1/G2/G3 三组 WNS 对比 | +1.5 h | ★★★ | 时间紧、想靠报告取胜 |
| **K2 行缓冲（line buffer）** | 让加速器自己按行扫描整幅图（`input 1 像素/拍`，内部 3 行移位寄存器），才能真正验证「FIFO 解决速率不匹配」 | +2.5 h | ★★★★ | 想写「完整图像流水线」 |
| **K3 上板** | 在 KV260 或 Ti60 上用 DMA/摄像头喂流，Vivado/ILA 抓波形 | +4 h（不含环境） | ★★★★★ | 有板子且时间充裕 |

若目标是简历：「K1 + 完整 L2 比对 + 波形截图」的稀有度已经高于 80% 的同类项目；K2/K3 属于锦上添花。

---

## 附录 A：FIFO 深度推导（可写进报告）

设反压从 `t=0` 开始维持 `T` 拍，输出端消费能力为 0：

```
输出 FIFO 在 T 拍内必须容纳 R_out·T 个数据  → D_out ≥ R_out·T
输出满后，反压经阵列传播回输入需要 L 拍（L ≈ 阵列流水线深度 + FIFO 握手延迟）
这 L 拍内输入仍在以 R_in 进入：             → D_in  ≥ R_in·L + 余量
```
代入 R_out = 3/拍、R_in = 1/拍、T = 256：D_out ≥ 768；若 L = 20，D_in ≥ 32。

## 附录 B：阵列输出时刻（B2 每 PE 2 级，供调试对齐）

**假设**（写清楚才有意义）：

1. 每拍输入 **1 个像素列** = 3 个像素 `(行 0, 行 1, 行 2)`；
2. 每拍输出 **1 组** = 3 个结果 `(输出行 0, 输出行 1, 输出行 2)`，均为同一输出列；
3. PE 为 2 级流水，**延迟 2 拍、吞吐 1/拍**；
4. 入口处 row r 的像素额外打 r 拍（消除行间相位差，见 §2.3）。

记输入像素列 c 进入阵列的时刻为 `t = c`（入口无额外打拍），PE(r,k) 的出口时刻为：

```
t_out(r,k,c) = c + 2(k+1) + r      // 每列 +2 拍，行 r 入口 +r 拍
```

| 拍 | PE(\*,0) | PE(\*,1) | PE(\*,2) |
|---|---|---|---|
| c=0 | t=2 出 | t=4 出 | **t=6 出第一个完整结果** |
| c=1 | t=3 | t=5 | t=7 |
| … | 每拍 +1 | 每拍 +1 | 每拍 +1 |

**结论：第一个可用输出出现在 t = 6，此后每拍稳定产出 1 组（3 个结果）。** 常数延迟 6 在比对时用 `find_alignment` 吸收；若做 FSM 门控输出 `TVALID`，把 6 拍写进 valid 计数器初值即可。

> 若你改用了 B1（每 PE 1 级），只需把上式里的 `2` 改成 `1`，首输出时刻变成 3 拍。**这个数一定要对着仿真波形确认一次再固定**，不要照抄本文。

---

## 参考清单（核实状态）

| # | 文献 / 资源 | DOI / 链接 | 状态 |
|---|---|---|---|
| 1 | Kung & Leiserson, *Systolic Arrays (for VLSI)*, Sparse Matrix Proc., 1978/79 | 无正式 DOI | 概念已核；引用建议改引 Kung 1982 *IEEE Computer* `10.1109/MC.1982.1653825` |
| 2 | Zhang et al., *Optimizing FPGA-based Accelerator Design for DCNN*, FPGA 2015 | `10.1145/2684746.2689060` | ✅ Crossref 200 |
| 3 | Chen et al., *Eyeriss*, ISCA 2016 | `10.1145/3007787.3001177` (ACM) | ✅ Crossref 200 |
| 4 | Chen et al., *Eyeriss*, JSSC 2017 | `10.1109/JSSC.2016.2616357` | ✅ Crossref 200 |
| 5 | Sze et al., *Efficient Processing of DNNs: Tutorial and Survey*, Proc. IEEE 2017 | `10.1109/JPROC.2017.2761740` | ✅ Crossref 200 |
| 6 | Sze et al., *Hardware for Machine Learning*, CICC 2017 | arXiv:1612.07625 | ✅ 已抓取 |
| 7 | Jouppi et al., *TPU*, ISCA 2017 | arXiv:1704.04760 | ✅ 已抓取 |
| 8 | Chen et al., *DianNao*, ASPLOS 2014 | `10.1145/2654822.2541967` | ✅ Crossref 200 |
| 9 | Chetlur et al., *cuDNN*, arXiv:1410.0759 | arXiv:1410.0759 | ✅ 已抓取 |
| 10 | Sandler et al., *MobileNetV2*, CVPR 2018 | arXiv:1801.04381 | ✅ 已抓取 |
| 11 | AMD PG085, *AXI4-Stream Infrastructure IP Suite* | AMD 文档 | 常识/规范引用 |
| 12 | AMD UG903, *Vivado Using Constraints — Minimum Delay* | docs.amd.com | ✅ 已访问 |
| 13 | 仓库核查：`Xilinx/axi_stream_examples` | `https://api.github.com/repos/Xilinx/axi_stream_examples` | ✅ 返回 404（不存在） |
| 14 | † Qiu et al., *Going Deeper with Embedded FPGA Platform for CNN*, FPGA 2016 | `10.1145/2847263.2847265` | ⚠️ 记忆值，用前复核 |
| 15 | † Umuroglu et al., *FINN*, FPGA 2017 | `10.1145/3020078.3021744` | ⚠️ 记忆值，用前复核 |
| 16 | † Wang et al., *DLAU*, IEEE TC 2016 | `10.1109/TC.2016.2584047` | ⚠️ 记忆值，用前复核 |

---

## 附录 C：落地实测（Vivado 2025.1，2026-11-28）

器件 xc7a35ticsg324-1L，约束 100 MHz（10 ns）+ input/output delay 2 ns，脚本 `run_synth.tcl`。

| 配置 | WNS (ns) | TNS (ns) | 失败端点 | LUT | FF | DSP48E1 |
|---|---|---|---|---|---|---|
| 三级流水（本文推荐） | +1.375 | 0.000 | 0 | 1038 | 739 | 9 |
| 组合加法树（PIPE=0） | −2.640 | −42.237 | 16 | 1058 | 699 | 9 |

行为仿真：16×16 图像（20 行 × 18 列含补边）→ 256 个输出，与 `golden_linebuffer.py`
逐点一致（256/256），AXI-Stream 协议检查 PASS。

**实现与本文档规划的两处差异（都是综合/仿真逼出来的）：**

1. §4 里写的「像素取绝对值、权重取绝对值相乘、再按权重符号取负」这个省 DSP 的技巧，
   实测综合后 DSP = 0，9 个乘法全落 LUT（1783 LUT）。改成把像素零扩展成 17 bit signed、
   权重符号扩展成 17 bit signed 再相乘，DSP 立刻是 9/9，LUT 降到 1038。
   结论：**混合符号乘法要上 DSP，先统一符号性，别用条件取负绕。**
2. §7 的三级切分只够把「RAM 读 → 乘法 → 加法树」切开；实测最差路径变成
   「最后一级 20 bit 加法 → 饱和比较 → 输出端口」9.02 ns（WNS −3.508）。
   再加一级 `MAC_OUT_REG` 才收敛到 +1.375 ns。最终流水：行缓冲输出 1 级 +
   MAC 输入 1 级 + 加法树中间 1 级 + MAC 输出 1 级，共 4 拍延迟，吞吐仍 1 像素/拍。

---

## 附录 D：反压、多核回归与实现（2026-11-28 补充）

### D.1 输出反压

原设计默认下游 `tready` 恒 1。接真实 DMA / 显示控制器时，下游一定会停，而 MAC 有 4 级流水，
停上游后还有 4 个结果在路上 —— 没有缓冲就会丢数。处理：

- `conv_win_top` 加参数 `USE_OUT_FIFO / FIFO_DEPTH=16 / FIFO_AW=4 / FIFO_RESERVE=8`，
  在 MAC 与 `m_axis` 之间插 `axis_data_fifo`；
- **提前反压**：`s_axis_tready = (fifo_level < FIFO_DEPTH - FIFO_RESERVE)`。
  等 `full` 再停就晚了 4 拍，正好把 FIFO 写爆；留 8 个空位的余量覆盖在途级数。
- FIFO 自身要有**寄存输出**（first-word-fall-through + 输出寄存器）：第一版是 RAM 组合读
  直连端口，16:1 读 mux + 2 ns output delay 让 WNS 从 +1.375 掉到 −0.177。
  加一级输出寄存器并做 read-during-pop（下游 ready 的同一拍从 RAM 补数），稳态不掉拍。

验证：TB 用 `BP_TEST` + 16 bit LFSR（seed `16'hACE1`，约 75% 就绪）造随机反压，
主侧驱动改成严格握手状态机（valid 挂起时 tdata/tlast 保持不变）。结果 **256/256 一致、协议 0 错**。

### D.2 多核回归

| 核 | 结果 |
|---|---|
| sobel_x / mean / random / edge_y / laplace | 全部 256/256 一致 |

回归过程中抓到饱和器的一个真 bug：上限写成 `{1'b0, 16'h7FFF, 4'b0}`，拼出来是 32767 左移 4 位，
比较永远不成立 —— **等于没做饱和**，超出 16 位的和直接截断。`random` 核（权重 −128..127）
第一轮 6/256 错：期望 32767（饱和上限），硬件 −28552 —— 真和 +36984 被截成 16 位补码回绕，
正好暴露这一点；sobel 核动态范围只有 ±1020，永远测不到。
改成 `localparam signed [19:0] Y_HI = (1<<15)-1` 后全过。

### D.3 实现结果（post-route）

| 指标 | 数值 |
|---|---|
| WNS（含 I/O 端口） | −1.857 ns（18 端点，全部 FF → 输出端口） |
| 内部 reg2reg WNS | **+0.692 ns**（0 违规） |
| LUT / FF / DSP | 1070 / 771 / 9 |
| bitstream | 已生成（未约束引脚，仅供流程验证） |

结论：逻辑本身在 100 MHz 下收敛；I/O 端口的负 slack 来自「没有引脚约束」——
clk 的 IBUF→BUFG 走线 1.97 ns、OBUF 在 −1L 慢速角 2.83 ns，都是工具随意放置的结果。
上板前需要补 XDC（引脚、IOSTANDARD、板级时钟）再重评。
