//=============================================================================
// axis_data_fifo.v  --  轻量 AXI4-Stream FIFO（同步，单时钟，寄存输出）
//-----------------------------------------------------------------------------
// 为什么需要 FIFO（面试常问，四个理由，别只说「速率不匹配」）：
//   1. 打断 valid/ready 组合路径，避免长组合链 / 组合环
//   2. 反压隔离：下游停住时不会把压力一路顶回上游
//   3. 吸收突发：上游 DMA 的突发节奏和下游 PE 阵列的节奏不同
//   4. 跨时钟域（本模块是同步版；真实 SoC 里用 XPM FIFO 的异步版）
//
// 深度选择公式（见方案文档附录 A）：
//   D_out >= R_out * T_backpressure
//   例：每拍 3 个 16bit 输出、反压 256 拍 -> 需要 >= 768 深度
//
// 实现要点（v2）：RAM 采用「组合读」，但读出的数据先打一拍再送端口
//   —— 这就是 AXI-Stream 里的 first-word-fall-through + 输出寄存器。
//   为什么必须打这一拍：综合后最差路径就是
//     mem_d_reg -> 16:1 读 mux -> m_axis_tdata 端口（约 10.2 ns，WNS -0.18 ns）
//   RAM 读 + 大 mux 直接怼到输出口，100 MHz 收不住。
//   打了这一拍之后路径变成「RAM 读 -> 寄存器」，端口上是纯 FF 输出。
//
//   拍数不会掉：下游 ready 的同一拍就从 RAM 里补下一个数进输出寄存器
//   （read-during-pop），稳态仍是 1 word/cycle。
//
// 容量：RAM DEPTH 个字 + 输出寄存器 1 个字 = DEPTH+1
//=============================================================================
`timescale 1ns / 1ps

module axis_data_fifo #(
    parameter DW    = 8,
    parameter DEPTH = 16,          // 必须是 2 的幂
    parameter AW    = 4            // $clog2(DEPTH)，由上层传对
) (
    input  wire            clk,
    input  wire            rst_n,

    // 上游
    input  wire            s_axis_tvalid,
    output wire            s_axis_tready,
    input  wire [DW-1:0]   s_axis_tdata,
    input  wire            s_axis_tlast,

    // 下游
    output wire            m_axis_tvalid,
    input  wire            m_axis_tready,
    output wire [DW-1:0]   m_axis_tdata,
    output wire            m_axis_tlast,

    // 状态（便于 TB 观察与调试，可不接）
    output wire            full,
    output wire            empty,
    output wire [AW:0]     level       // 当前占用深度（0..DEPTH+1），上层用它做提前反压
);

    localparam CAP = DEPTH + 1;        // RAM + 输出寄存器

    reg [DW-1:0] mem_d [0:DEPTH-1];
    reg          mem_l [0:DEPTH-1];

    reg [AW-1:0] wp, rp;
    reg [AW:0]   cnt;              // 仅统计 RAM 里的字数

    reg [DW-1:0] dout_q;           // 输出寄存器（端口直接由它驱动）
    reg          dlast_q;
    reg          ovalid;           // 输出寄存器里是否有有效数据

    wire [AW:0]  level_i = cnt + {{AW{1'b0}}, ovalid};

    assign level         = level_i;
    assign full          = (level_i == CAP[AW:0]);
    assign empty         = (level_i == {(AW+1){1'b0}});
    assign s_axis_tready = ~full;
    assign m_axis_tvalid = ovalid;
    assign m_axis_tdata  = dout_q;
    assign m_axis_tlast  = dlast_q;

    wire wr_en = s_axis_tvalid & s_axis_tready;

    // 输出级是否被取走 / 是否能补新数
    wire take  = ovalid & m_axis_tready;
    wire load  = (cnt != {(AW+1){1'b0}}) & (~ovalid | m_axis_tready);

    // RAM 写
    always @(posedge clk) begin
        if (wr_en) begin
            mem_d[wp] <= s_axis_tdata;
            mem_l[wp] <= s_axis_tlast;
        end
    end

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wp      <= {AW{1'b0}};
            rp      <= {AW{1'b0}};
            cnt     <= {(AW+1){1'b0}};
            ovalid  <= 1'b0;
            dout_q  <= {DW{1'b0}};
            dlast_q <= 1'b0;
        end else begin
            if (wr_en) wp <= wp + 1'b1;

            if (load) begin
                dout_q  <= mem_d[rp];
                dlast_q <= mem_l[rp];
                rp      <= rp + 1'b1;
            end

            // ovalid：取走且没补上新数 -> 空；补上新数（含同时取走）-> 满
            case ({take, load})
                2'b10:   ovalid <= 1'b0;
                2'b01:   ovalid <= 1'b1;
                2'b11:   ovalid <= 1'b1;
                default: ovalid <= ovalid;
            endcase

            // 计数：+1（写）/ -1（补数读走）/ 0
            case ({wr_en, load})
                2'b10:   cnt <= cnt + 1'b1;
                2'b01:   cnt <= cnt - 1'b1;
                default: cnt <= cnt;
            endcase
        end
    end

endmodule
