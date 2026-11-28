//=============================================================================
// axis_data_fifo.v  --  轻量 AXI4-Stream FIFO（同步，单时钟）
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
// 实现：简单环形缓冲 + 计数。做了「同时读写」的吞吐优化。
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
    output wire            empty
);

    reg [DW-1:0] mem_d [0:DEPTH-1];
    reg          mem_l [0:DEPTH-1];

    reg [AW-1:0] wp, rp;
    reg [AW:0]   cnt;              // 多 1 bit 表示满

    assign full          = (cnt == DEPTH[AW:0]);
    assign empty         = (cnt == {(AW+1){1'b0}});
    assign s_axis_tready = ~full;
    assign m_axis_tvalid = ~empty;
    assign m_axis_tdata  = mem_d[rp];
    assign m_axis_tlast  = mem_l[rp];

    wire wr_en = s_axis_tvalid & s_axis_tready;
    wire rd_en = m_axis_tvalid & m_axis_tready;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            wp  <= {AW{1'b0}};
            rp  <= {AW{1'b0}};
            cnt <= {(AW+1){1'b0}};
        end else begin
            if (wr_en) begin
                mem_d[wp] <= s_axis_tdata;
                mem_l[wp] <= s_axis_tlast;
                wp        <= wp + 1'b1;
            end
            if (rd_en) begin
                rp <= rp + 1'b1;
            end
            // 计数：+1 / -1 / 0
            case ({wr_en, rd_en})
                2'b10:   cnt <= cnt + 1'b1;
                2'b01:   cnt <= cnt - 1'b1;
                default: cnt <= cnt;
            endcase
        end
    end

endmodule
