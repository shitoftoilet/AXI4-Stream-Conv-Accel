//=============================================================================
// axis_register_slice.v  --  AXI4-Stream 打拍切片（1 深度弹性缓冲）
//-----------------------------------------------------------------------------
// 作用：在 valid/ready 之间插入一级寄存器，切断组合路径。
//   - TVALID 不依赖 TREADY（协议硬性要求）
//   - 一旦 TVALID 拉高而 TREADY 为低，TDATA/TLAST 必须保持稳定
//
// 这是理解 AXI-Stream 「为什么会死锁」的最小模型：
//   如果去掉这一级、把 valid 组合地连过去，反压就会沿着组合逻辑
//   一路回传，慢的话形成长路径，坏的话形成组合环。
//=============================================================================
`timescale 1ns / 1ps

module axis_register_slice #(
    parameter DW = 8
) (
    input  wire            clk,
    input  wire            rst_n,

    // 上游（slave 侧，加速器作为接收方）
    input  wire            s_axis_tvalid,
    output wire            s_axis_tready,
    input  wire [DW-1:0]   s_axis_tdata,
    input  wire            s_axis_tlast,

    // 下游（master 侧）
    output wire            m_axis_tvalid,
    input  wire            m_axis_tready,
    output reg  [DW-1:0]   m_axis_tdata,
    output reg             m_axis_tlast
);

    reg  full;                  // 寄存器里是否有待发数据

    assign s_axis_tready = ~full;          // 空时才收
    assign m_axis_tvalid = full;           // 有数据就声明有效（不看 tready）

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            full         <= 1'b0;
            m_axis_tdata <= {DW{1'b0}};
            m_axis_tlast <= 1'b0;
        end else begin
            if (s_axis_tvalid && s_axis_tready) begin
                // 收：数据进寄存器
                full         <= 1'b1;
                m_axis_tdata <= s_axis_tdata;
                m_axis_tlast <= s_axis_tlast;
            end else if (m_axis_tvalid && m_axis_tready) begin
                // 发：清空
                full <= 1'b0;
            end
            // 其余情况：保持（这正是「失速时数据不能变」的实现）
        end
    end

endmodule
