//=============================================================================
// conv_mac_3x3.v  --  9 点乘加 + 饱和
//-----------------------------------------------------------------------------
// 输入：3x3 窗口（9 个像素）+ 9 个权重
// 输出：卷积结果（16 位有符号，饱和）
//
// 数据流：
//   window 是 8 bit 无符号（0..255）
//   weight 是 8 bit 有符号（-128..127）
//   乘积最大 255*128 = 32640，9 项累加最大 293760
//   累加器用 20 bit（2^19 = 524288，足够）
//
// 流水线（可选，由 PIPE_DSP 参数控制）：
//   PIPE_DSP=0: 组合乘法 + 组合加法（时序压力大，用于对比实验）
//   PIPE_DSP=1: 乘法后打 1 拍，加法树再打 1 拍（推荐）
//
// 加法树：9 个乘积用 4 级加法树相加，比线性累加短一半
//   L1: 4 个加法器（p0+p1, p2+p3, p4+p5, p6+p7）
//   L2: 2 个加法器
//   L3: 1 个加法器 + p8
//=============================================================================
`timescale 1ns / 1ps

module conv_mac_3x3 #(
    parameter A_W    = 8,
    parameter W_W    = 8,
    parameter ACC_W  = 20,
    parameter Y_W    = 16,
    parameter PIPE   = 1,          // 0 = 纯组合，1 = 加法树中间结果打一拍
    parameter IN_REG = 1,          // 1 = 乘法前先把 window/weight 寄存
    parameter OUT_REG = 1          // 1 = 饱和结果再打一拍（切断到输出端口的长组合路径）
) (
    input  wire              clk,
    input  wire              rst_n,

    input  wire              in_valid,
    input  wire [9*A_W-1:0]  window,       // 行优先，槽 0 = 左上角
    input  wire [9*W_W-1:0]  weight,       // 行优先，与 window 一一对应
    input  wire              in_last,

    output wire              out_valid,
    output wire [Y_W-1:0]    out_value,
    output wire              out_last
);

    //-------------------------------------------------------------------------
    // 输入寄存器（IN_REG=1）
    //
    // 为什么需要：
    //   综合报告里，最差路径是「行缓冲 RAM 读地址译码 → 读数据 → 乘法 → 加法树」
    //   共 19 级逻辑 14.3 ns。行缓冲出口加了一级寄存器后，
    //   乘法器的输入就成了寄存器输出，这一个 flip-flop 让工具能把
    //   乘法映射到 DSP48（DSP 内部自带输入/输出寄存器，路径被吸收）。
    //   同时 weight 也寄存——weight 是静态的，打拍不影响功能，只是让路径更短。
    //-------------------------------------------------------------------------
    wire [9*A_W-1:0] win_i;
    wire [9*W_W-1:0] wgt_i;
    wire             vld_i, lst_i;

    generate
        if (IN_REG == 1) begin : G_INREG
            reg [9*A_W-1:0] win_q;
            reg [9*W_W-1:0] wgt_q;
            reg             vld_q, lst_q;

            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    win_q <= {9*A_W{1'b0}};
                    wgt_q <= {9*W_W{1'b0}};
                    vld_q <= 1'b0;
                    lst_q <= 1'b0;
                end else begin
                    win_q <= window;
                    wgt_q <= weight;
                    vld_q <= in_valid;
                    lst_q <= in_last;
                end
            end

            assign win_i = win_q;
            assign wgt_i = wgt_q;
            assign vld_i = vld_q;
            assign lst_i = lst_q;
        end else begin : G_NOINREG
            assign win_i = window;
            assign wgt_i = weight;
            assign vld_i = in_valid;
            assign lst_i = in_last;
        end
    endgenerate

    //-------------------------------------------------------------------------
    // 乘积：像素(无符号) x 权重(有符号)
    //
    // 为什么用「幅度 + 取负」：Verilog 里无符号和有符号混合运算，
    // 若直接 a * w 而 a 被当成 signed，a>=128 会变成负数。
    // 这里把 w 取绝对值做无符号乘法，再按符号位取负，结果正确且能映射 DSP。
    //-------------------------------------------------------------------------
    // 乘法实现（v2）：
    //   旧版用「取绝对值再条件取负」，综合后 9 个乘法器全落在 LUT 上（DSP=0），
    //   因为 wm 前的 mux + 结果取负让工具放弃了 DSP 推断。
    //   现在把两个操作数都显式扩展成 17 bit 有符号再相乘：
    //     像素 8 bit 无符号 -> 17 bit 有符号 {9'b0, a}
    //     权重 8 bit 有符号 -> 17 bit 有符号（符号扩展）
    //   17x17 有符号乘法正好落进 DSP48E1（25x18），9 个乘法 = 9 个 DSP。
    localparam PW = A_W + W_W + 1;          // 乘积位宽 17

    genvar gi;
    wire signed [PW-1:0] p_sgn [0:8];       // 带符号乘积（17 bit）
    wire signed [ACC_W-1:0] p_ext [0:8];    // 扩展到累加器位宽

    generate
        for (gi = 0; gi < 9; gi = gi + 1) begin : G_MUL
            wire [A_W-1:0] a = win_i[gi*A_W +: A_W];
            wire [W_W-1:0] w = wgt_i[gi*W_W +: W_W];

            wire signed [PW-1:0] a_s = {{(PW-1-A_W){1'b0}}, 1'b0, a};
            wire signed [PW-1:0] w_s = {{(PW-W_W){w[W_W-1]}}, w};

            assign p_sgn[gi] = a_s * w_s;
            assign p_ext[gi] = {{(ACC_W-PW){p_sgn[gi][PW-1]}}, p_sgn[gi]};
        end
    endgenerate

    //-------------------------------------------------------------------------
    // 加法树（4 级，9 -> 1）
    //-------------------------------------------------------------------------
    wire signed [ACC_W-1:0] s01 = p_ext[0] + p_ext[1];
    wire signed [ACC_W-1:0] s23 = p_ext[2] + p_ext[3];
    wire signed [ACC_W-1:0] s45 = p_ext[4] + p_ext[5];
    wire signed [ACC_W-1:0] s67 = p_ext[6] + p_ext[7];
    wire signed [ACC_W-1:0] s0123 = s01 + s23;
    wire signed [ACC_W-1:0] s4567 = s45 + s67;
    wire signed [ACC_W-1:0] sum_all = s0123 + s4567 + p_ext[8];

    //-------------------------------------------------------------------------
    // 饱和到 Y_W 位有符号
    //   上限 = 2^(Y_W-1) - 1 = 32767  （16 位）
    //   下限 = -2^(Y_W-1)    = -32768
    //   在 ACC_W 位宽下表示：高位符号扩展 + 低位数据
    //-------------------------------------------------------------------------
    localparam [ACC_W-1:0] Y_HI_BITS = (1 << (Y_W-1)) - 1;   // 0x7FFF
    localparam [ACC_W-1:0] Y_LO_BITS = (1 << (Y_W-1));       // 0x8000（补码即 -32768）

    wire signed [ACC_W-1:0] y_hi = $signed({1'b0, Y_HI_BITS[Y_W-1:0],
                                            {(ACC_W-Y_W){1'b0}}});
    wire signed [ACC_W-1:0] y_lo = -$signed({1'b0, Y_LO_BITS[Y_W-1:0],
                                             {(ACC_W-Y_W){1'b0}}});

    //-------------------------------------------------------------------------
    // 流水线 1：加法树中间结果打一拍
    //   s0123 / s4567 / p8 之前是组合加法，打一拍后
    //   「乘法 → 两级加法」和「最后一级加法 + 饱和比较」各自成一段。
    //-------------------------------------------------------------------------
    wire signed [ACC_W-1:0] sum_stage;
    wire                    v_stage, l_stage;

    generate
        if (PIPE == 1) begin : G_PIPE
            reg              v_d1, l_d1;
            reg signed [ACC_W-1:0] sap_d1, sbm_d1, p8_d1;

            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    v_d1    <= 1'b0;
                    l_d1    <= 1'b0;
                    sap_d1  <= {ACC_W{1'b0}};
                    sbm_d1  <= {ACC_W{1'b0}};
                    p8_d1   <= {ACC_W{1'b0}};
                end else begin
                    v_d1   <= vld_i;
                    l_d1   <= lst_i;
                    sap_d1 <= s0123;
                    sbm_d1 <= s4567;
                    p8_d1  <= p_ext[8];
                end
            end

            assign sum_stage = sap_d1 + sbm_d1 + p8_d1;
            assign v_stage   = v_d1;
            assign l_stage   = l_d1;
        end else begin : G_COMB
            assign sum_stage = sum_all;
            assign v_stage   = vld_i;
            assign l_stage   = lst_i;
        end
    endgenerate

    wire signed [Y_W-1:0] sat_stage =
        (sum_stage > y_hi) ? y_hi[Y_W-1:0] :
        (sum_stage < y_lo) ? y_lo[Y_W-1:0] :
                             sum_stage[Y_W-1:0];

    //-------------------------------------------------------------------------
    // 流水线 2（OUT_REG）：饱和结果再打一拍
    //
    // 为什么必须加：综合后最差路径是
    //   sbm_d1_reg[2] -> 最后一级 20bit 加法(6 级 CARRY4) -> 饱和比较 -> 输出端口
    //   9.02 ns（含 2 ns output delay），WNS = -3.5 ns。
    //   这一级寄存器把「加法+比较」与「到端口的走线」切开，是达标 100 MHz 的关键。
    //-------------------------------------------------------------------------
    wire                    v_out, l_out;
    wire signed [Y_W-1:0]   y_out;

    generate
        if (OUT_REG == 1) begin : G_OUTREG
            reg             v_o, l_o;
            reg signed [Y_W-1:0] y_o;

            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    v_o <= 1'b0;
                    l_o <= 1'b0;
                    y_o <= {Y_W{1'b0}};
                end else begin
                    v_o <= v_stage;
                    l_o <= l_stage;
                    y_o <= sat_stage;
                end
            end

            assign v_out = v_o;
            assign l_out = l_o;
            assign y_out = y_o;
        end else begin : G_NOOUTREG
            assign v_out = v_stage;
            assign l_out = l_stage;
            assign y_out = sat_stage;
        end
    endgenerate

    assign out_valid = v_out;
    assign out_last  = l_out;
    assign out_value = y_out;

endmodule
