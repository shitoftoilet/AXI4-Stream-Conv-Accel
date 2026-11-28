//=============================================================================
// line_buffer_3x3.v  --  3 行行缓冲，每拍产出一个 3x3 窗口
//-----------------------------------------------------------------------------
// 功能：
//   光栅扫描输入像素（每拍 1 个），内部维护 3 行历史，
//   每拍输出一个 3x3 窗口（9 个像素）以及有效标志。
//
// 结构：
//   row0 / row1 / row2 三块 RAM，每块 IMG_W 深，按列号回绕
//   每拍：
//     - 新像素写入 row[wr_row][col]
//     - 同时从三块 RAM 读出 col-2, col-1, col 三个位置（共 9 个像素）
//
// 边界处理（重要，也是这个模块的设计核心）：
//   1. 上边界：RAM 初值全 0，前 2 行输入时窗口上沿天然是 0  -> 免费补边
//   2. 左边界：col < 2 时不输出（窗口不完整）
//   3. 右边界：需要上游在每行末尾多发 2 个 0（见 top 模块的说明）
//   4. 下边界：需要上游在图像后多发 2 行 0
//   也就是说：**上游负责上下左右的补边**，行缓冲只管滑窗。
//   这是标准做法（cuDNN / DLA 都这么干），让硬件逻辑最简单。
//
// 位宽参数：
//   A_W  像素位宽（8）
//   IMG_W 图像宽度（参数化，综合时需要是常量）
//=============================================================================
`timescale 1ns / 1ps

module line_buffer_3x3 #(
    parameter A_W    = 8,
    parameter IMG_W  = 32,          // 送数时每行的像素个数（含左右补边）
    parameter IMG_H  = 16,          // 送数时的总行数（含上下补边）
    parameter PAD_T  = 2,           // 上补边行数
    parameter PAD_B  = 2,           // 下补边行数
    parameter CW     = 8,           // 列计数位宽，需满足 2^CW >= IMG_W
    parameter OUT_REG = 1           // 1 = 窗口输出打一拍（改善时序）
) (
    input  wire            clk,
    input  wire            rst_n,

    // ---- 输入流 -----------------------------------------------------------
    input  wire            s_valid,      // 本拍有像素
    input  wire            s_last,       // 本行最后一个像素
    input  wire [A_W-1:0]  s_pixel,

    // ---- 3x3 窗口输出（每拍）--------------------------------------------
    output wire            win_valid,    // 窗口有效（3 行 3 列都齐了）
    output wire [9*A_W-1:0] win,         // {row2,row1,row0} 各 3 个像素
    output wire            win_last      // 本行最后一个有效窗口
);

    //-------------------------------------------------------------------------
    // 三块行存储
    //-------------------------------------------------------------------------
    reg [A_W-1:0] row_mem [0:2][0:IMG_W-1];

    // 写指针
    reg [CW-1:0]  col;          // 当前列号
    reg [1:0]     wr_row;       // 当前写入行（环形 0,1,2）
    reg [15:0]    line_cnt;     // 已接收的行数

    // 行号映射：
    //   wr_row      = 当前正在写入的行（窗口底行，最新）
    //   wr_row-1    = 窗口中间行
    //   wr_row-2    = 窗口顶行（最早）
    //   在模 3 意义下：
    //     底行   = wr_row
    //     中行   = (wr_row + 2) % 3
    //     顶行   = (wr_row + 1) % 3
    wire [1:0] row_bot = wr_row;
    wire [1:0] row_mid = (wr_row == 2'd0) ? 2'd2 : (wr_row - 2'd1);
    wire [1:0] row_top = (wr_row >= 2'd2) ? (wr_row - 2'd2)
                                          : ((wr_row == 2'd1) ? 2'd2 : 2'd1);

    // 读地址：c0 = 当前列（最右），c1 = col-1，c2 = col-2（最左）
    wire [CW-1:0] c0 = col;
    wire [CW-1:0] c1 = (col == 0) ? (IMG_W - 1) : col - 1;
    wire [CW-1:0] c2 = (col <= 1) ? (IMG_W + col - 2) : col - 2;

    //-------------------------------------------------------------------------
    // 窗口有效条件
    //   行：窗口三行都必须是「原图行」，不能含补边行。
    //       当前写入行 = 第 line_cnt 行（0 起）。
    //       补边约定：上 PAD_T 行补边 + 中间原图 + 下 PAD_B 行补边。
    //       窗口顶行 = line_cnt - 2，必须 >= PAD_T          -> line_cnt >= PAD_T + 2
    //       窗口底行 = line_cnt，必须 < PAD_T + (IMG_H-PAD_T-PAD_B)
    //               即 line_cnt < IMG_H - PAD_B
    //   列：col >= 2 且 col < IMG_W
    //
    //   以 PAD_T = PAD_B = 2、IMG_H = 20（16 原图 + 4 补边）、IMG_W = 18 为例：
    //     line_cnt ∈ [4, 17]  -> 14 行？
    //   —— 不对，重算：窗口顶 line_cnt-2 >= 2 -> line_cnt >= 4；
    //        窗口底 line_cnt < 18 -> line_cnt <= 17。
    //         个数 = 14，但期望 16。
    //   原因：上补边只需「使窗口顶行 >= 0」，而顶行 = line_cnt-2 本身就是行号，
    //         上补边的作用是让前两行参与计算，不是要排除它们。
    //         正确的有效条件是：
    //           窗口顶行 = line_cnt - 2 >= PAD_T - 2 = 0  -> 恒成立（PAD_T=2）
    //         但必须保证窗口三行都在 [-PAD_T, IMG_H-PAD_B) 范围内。
    //
    //   结论（正确做法）：
    //     输出行 O[i][j] 需要窗口覆盖原图行 i-1..i+1（补边后）。
    //     当前写入行号 L = line_cnt（0 起，L=0 是上补边第一行）。
    //     窗口顶行 = L-2，底行 = L。
    //     O 的行号 i = (L-2) - (PAD_T-1) = L - PAD_T - 1
    //     有效条件：0 <= i < IMG_H - PAD_T - PAD_B（= 原图高）
    //       => PAD_T+1 <= L <= PAD_T + (原图高) + 0
    //     即 L ∈ [PAD_T+1, PAD_T + OH]，共 OH 个。✓
    //-------------------------------------------------------------------------
    wire [15:0] oi = (line_cnt >= (PAD_T + 1)) ? (line_cnt - PAD_T - 1) : 16'hFFFF;
    wire rows_ok = (line_cnt >= (PAD_T + 1)) && (oi < (IMG_H - PAD_T - PAD_B));
    wire cols_ok = (col >= 2) && (col < IMG_W);
    // 注意：win_valid / win_last 的驱动统一放在下面的 generate 里，
    // 这里绝不能再 assign 一次——wire 双驱动会变成 X，仿真表现为 0 个输出。
    wire win_valid_c = s_valid & rows_ok & cols_ok;
    wire win_last_c  = s_last  & rows_ok & cols_ok;

    //-------------------------------------------------------------------------
    // 窗口读出（异步读，组合输出）
    //   注意：当前行的当前列必须用 s_pixel（同拍写入的数据 RAM 还读不到）
    //-------------------------------------------------------------------------
    wire [A_W-1:0] r_top_c0 = row_mem[row_top][c0];
    wire [A_W-1:0] r_top_c1 = row_mem[row_top][c1];
    wire [A_W-1:0] r_top_c2 = row_mem[row_top][c2];

    wire [A_W-1:0] r_mid_c0 = (row_mid == wr_row) ? s_pixel : row_mem[row_mid][c0];
    wire [A_W-1:0] r_mid_c1 = row_mem[row_mid][c1];
    wire [A_W-1:0] r_mid_c2 = row_mem[row_mid][c2];

    wire [A_W-1:0] r_bot_c0 = s_pixel;          // 当前行、当前列 = 最新像素
    wire [A_W-1:0] r_bot_c1 = row_mem[row_bot][c1];
    wire [A_W-1:0] r_bot_c2 = row_mem[row_bot][c2];

    // 打包：行优先、列号递增，槽 0 = 左上角，槽 8 = 右下角
    wire [9*A_W-1:0] win_comb = { r_bot_c0, r_bot_c1, r_bot_c2,
                                  r_mid_c0, r_mid_c1, r_mid_c2,
                                  r_top_c0, r_top_c1, r_top_c2 };

    //-------------------------------------------------------------------------
    // 可选输出寄存器（OUT_REG=1）
    //
    // 为什么需要这一级：
    //   综合报告显示，最差路径的源是行缓冲内部的 wr_row_reg[_]，
    //   路径穿过「RAM 读地址译码 → 读数据 → 乘法 → 加法树」共 19 级逻辑、
    //   14.3 ns，10 条最差路径全是同一类。
    //   在行缓冲与 MAC 之间插一级寄存器，把这条长路切成两段，
    //   每段都不超过半个周期。代价：输出延迟 +1 拍，吞吐不变。
    //-------------------------------------------------------------------------
    reg [9*A_W-1:0] win_r;
    reg             win_valid_r, win_last_r;

    generate
        if (OUT_REG == 1) begin : G_OUTREG
            always @(posedge clk or negedge rst_n) begin
                if (!rst_n) begin
                    win_r       <= {9*A_W{1'b0}};
                    win_valid_r <= 1'b0;
                    win_last_r  <= 1'b0;
                end else begin
                    win_r       <= win_comb;
                    win_valid_r <= win_valid_c;
                    win_last_r  <= win_last_c;
                end
            end
            assign win       = win_r;
            assign win_valid = win_valid_r;
            assign win_last  = win_last_r;
        end else begin : G_NOOUTREG
            assign win       = win_comb;
            assign win_valid = win_valid_c;
            assign win_last  = win_last_c;
        end
    endgenerate

    //-------------------------------------------------------------------------
    // 控制
    //-------------------------------------------------------------------------
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            col      <= {CW{1'b0}};
            wr_row   <= 2'd0;
            line_cnt <= 16'd0;
        end else if (s_valid) begin
            // 写 RAM
            row_mem[wr_row][col] <= s_pixel;

            if (s_last) begin
                // 行结束
                col    <= {CW{1'b0}};
                wr_row <= (wr_row == 2'd2) ? 2'd0 : wr_row + 2'd1;
                line_cnt <= line_cnt + 16'd1;
            end else begin
                col <= col + {{(CW-1){1'b0}}, 1'b1};
            end
        end
    end

endmodule
