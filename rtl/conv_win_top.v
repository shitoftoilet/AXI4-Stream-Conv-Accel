//=============================================================================
// conv_win_top.v  --  AXI4-Stream 3x3 卷积加速器（滑窗架构顶层）
//-----------------------------------------------------------------------------
// 架构：
//
//   s_axis ──► [输入 FIFO] ──► [行缓冲 3x3] ──► [9 点 MAC] ──► [输出 FIFO] ──► m_axis
//     8bit                       3 行历史          加法树+饱和        16bit
//
// 接口约定（上游必须遵守，否则结果不对）：
//   § 权重：单独一条 AXI-Lite 风格的总线太多余，这里用**寄存器输入**，
//          即 w_* 端口由顶层 TB 或 SoC 的寄存器接口驱动。
//          理由：权重只在帧开始时装载一次，不需要高速通路，
//                用 AXI-Stream 送权重反而要额外做帧解析状态机。
//                面试时这是可以主动讲的权衡点。
//
//   § 像素：AXI-Stream，8 bit，光栅顺序
//           **上游负责补边**：每行开头 2 个 0、行尾 2 个 0，
//           图像上方 2 行 0、下方 2 行 0。
//           这样行缓冲内部不需要任何边界状态机，逻辑最简。
//           TLAST 标记"一行结束"（每个 TLAST 对应一行最后一个像素）。
//
// 输出约定：
//   m_axis_tdata 16 bit 有符号卷积结果
//   m_axis_tlast 标记一个**输出行**的结束
//   有效输出 = 每行的 (IMG_W - 2) 个结果
//
// 参数：
//   IMG_W  = 送数时每行像素个数（含左右补边）→ 输出每行 IMG_W - 2 个
//   PIPE   = 1 启用乘法后流水线（时序优化），0 为纯组合（对比用）
//=============================================================================
`timescale 1ns / 1ps

module conv_win_top #(
    parameter A_W   = 8,
    parameter W_W   = 8,
    parameter ACC_W = 20,
    parameter Y_W   = 16,
    parameter IMG_W = 32,          // 每行像素数（含左右补边）
    parameter IMG_H = 16,          // 总行数（含上下补边）
    parameter PAD_T = 2,
    parameter PAD_B = 2,
    parameter CW    = 8,
    parameter PIPE  = 1,
    parameter LB_OUT_REG = 1,      // 行缓冲输出打一拍（时序优化）
    parameter MAC_IN_REG = 1,      // MAC 输入打一拍（时序优化 + 助 DSP 推断）
    parameter MAC_OUT_REG = 1,     // MAC 饱和结果打一拍（切断到输出端口的长路径）
    parameter USE_OUT_FIFO = 1,    // 1 = MAC 后接输出 FIFO，支持下游反压
    parameter FIFO_DEPTH = 16,     // 输出 FIFO 深度（必须是 2 的幂）
    parameter FIFO_AW    = 4,      // = $clog2(FIFO_DEPTH)
    parameter FIFO_RESERVE = 8     // 提前反压阈值：剩余空位 <= RESERVE 就停上游
) (
    input  wire            clk,
    input  wire            rst_n,

    // ---- 权重（装载一次，软件/寄存器接口驱动）---------------------------
    input  wire [9*W_W-1:0] w_in,

    // ---- 像素输入 AXI4-Stream --------------------------------------------
    input  wire             s_axis_tvalid,
    output wire             s_axis_tready,
    input  wire [A_W-1:0]   s_axis_tdata,
    input  wire             s_axis_tlast,

    // ---- 卷积结果输出 AXI4-Stream ----------------------------------------
    output wire             m_axis_tvalid,
    input  wire             m_axis_tready,
    output wire [Y_W-1:0]   m_axis_tdata,
    output wire             m_axis_tlast
);

    //=========================================================================
    // 行缓冲
    //=========================================================================
    wire              win_valid;
    wire [9*A_W-1:0]  win;
    wire              win_last;

    line_buffer_3x3 #(
        .A_W    (A_W),
        .IMG_W  (IMG_W),
        .IMG_H  (IMG_H),
        .PAD_T  (PAD_T),
        .PAD_B  (PAD_B),
        .CW     (CW),
        .OUT_REG(LB_OUT_REG)
    ) u_lb (
        .clk      (clk),
        .rst_n    (rst_n),
        .s_valid  (s_axis_tvalid & s_axis_tready),
        .s_last   (s_axis_tlast),
        .s_pixel  (s_axis_tdata),
        .win_valid(win_valid),
        .win      (win),
        .win_last (win_last)
    );

    //=========================================================================
    // 9 点 MAC
    //=========================================================================
    wire             mac_valid, mac_last;
    wire [Y_W-1:0]   mac_data;

    conv_mac_3x3 #(
        .A_W    (A_W),
        .W_W    (W_W),
        .ACC_W  (ACC_W),
        .Y_W    (Y_W),
        .PIPE   (PIPE),
        .IN_REG (MAC_IN_REG),
        .OUT_REG(MAC_OUT_REG)
    ) u_mac (
        .clk      (clk),
        .rst_n    (rst_n),
        .in_valid (win_valid),
        .window   (win),
        .weight   (w_in),
        .in_last  (win_last),
        .out_valid(mac_valid),
        .out_value(mac_data),
        .out_last (mac_last)
    );

    //=========================================================================
    // 输出侧：可选 FIFO + 反压
    //-------------------------------------------------------------------------
    // 为什么加了流水线就必须有 FIFO：
    //   流水线让「输入」和「输出」之间隔了 4 拍。下游一停，这 4 个在途结果
    //   没有地方落，直接丢。FIFO 用来吸收这段在途延迟 + 下游的短时停顿。
    //
    // 为什么不能用 full 才反压：
    //   MAC 有 4 级流水，从「停上游」到「最后一个结果进 FIFO」还要 4 拍，
    //   等 full 再停就已经写爆了。所以用「剩余空位 <= RESERVE」提前反压，
    //   RESERVE 必须 >= 流水级数（这里取 8，留足余量）。
    //
    // 代价：反压生效时 s_axis_tready 会拉低，上游必须按 AXI-Stream 协议
    //       保持数据不变（tb_conv_win.v 的 BP_TEST 模式专门验证这一点）。
    //=========================================================================
    generate
        if (USE_OUT_FIFO == 1) begin : G_OUT_FIFO
            wire             fifo_full, fifo_empty;
            wire [FIFO_AW:0] fifo_level;

            axis_data_fifo #(
                .DW   (Y_W),
                .DEPTH(FIFO_DEPTH),
                .AW   (FIFO_AW)
            ) u_ofifo (
                .clk           (clk),
                .rst_n         (rst_n),
                .s_axis_tvalid (mac_valid),
                .s_axis_tready (),
                .s_axis_tdata  (mac_data),
                .s_axis_tlast  (mac_last),
                .m_axis_tvalid (m_axis_tvalid),
                .m_axis_tready (m_axis_tready),
                .m_axis_tdata  (m_axis_tdata),
                .m_axis_tlast  (m_axis_tlast),
                .full          (fifo_full),
                .empty         (fifo_empty),
                .level         (fifo_level)
            );

            assign s_axis_tready = (fifo_level < (FIFO_DEPTH - FIFO_RESERVE));
        end else begin : G_NO_FIFO
            assign s_axis_tready = 1'b1;
            assign m_axis_tvalid = mac_valid;
            assign m_axis_tdata  = mac_data;
            assign m_axis_tlast  = mac_last;
        end
    endgenerate

endmodule
