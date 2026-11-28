//=============================================================================
// tb_debug.v  --  最小调试平台：逐拍打印内部信号
//-----------------------------------------------------------------------------
// 目的：定位输出为 0 / 数量不对的问题
// 观察点：
//   - 行缓冲的 col / wr_row / line_cnt 是否在推进
//   - win_valid 何时为 1（行缓冲出口，可能已打拍）
//   - MAC 输出 m_axis_tvalid
//=============================================================================
`timescale 1ns / 1ps

module tb_debug;

    localparam A_W = 8, W_W = 8, IMG_W = 18, CW = 8;

    reg clk, rst_n;
    reg [9*W_W-1:0] w_in;
    reg s_axis_tvalid;
    wire s_axis_tready;
    reg [A_W-1:0] s_axis_tdata;
    reg s_axis_tlast;
    wire m_axis_tvalid;
    reg m_axis_tready;
    wire [15:0] m_axis_tdata;
    wire m_axis_tlast;

    initial clk = 0;
    always #5 clk = ~clk;

    initial begin
        rst_n = 0;
        #105 rst_n = 1;
    end

    conv_win_top #(
        .A_W(A_W), .W_W(W_W), .ACC_W(20), .Y_W(16),
        .IMG_W(IMG_W), .IMG_H(20), .PAD_T(2), .PAD_B(2),
        .CW(CW), .PIPE(1), .LB_OUT_REG(1), .MAC_IN_REG(1)
    ) dut (
        .clk(clk), .rst_n(rst_n), .w_in(w_in),
        .s_axis_tvalid(s_axis_tvalid), .s_axis_tready(s_axis_tready),
        .s_axis_tdata(s_axis_tdata), .s_axis_tlast(s_axis_tlast),
        .m_axis_tvalid(m_axis_tvalid), .m_axis_tready(m_axis_tready),
        .m_axis_tdata(m_axis_tdata), .m_axis_tlast(m_axis_tlast)
    );

    // 权重全 1（均值核，结果 = 窗口和）
    initial w_in = {9{8'h01}};

    integer i;
    initial begin
        s_axis_tvalid = 0; s_axis_tdata = 0; s_axis_tlast = 0;
        m_axis_tready = 1;
        wait (rst_n === 1'b1);
        repeat (3) @(posedge clk);

        // 送 20 行 x 18 列，行尾 tlast
        for (i = 0; i < 20 * IMG_W; i = i + 1) begin
            @(negedge clk);
            s_axis_tvalid = 1'b1;
            s_axis_tdata  = (i % IMG_W) + 1;      // 1..18，非零便于观察
            s_axis_tlast  = ((i % IMG_W) == IMG_W - 1);
            @(negedge clk);
            s_axis_tvalid = 1'b0;
        end
        repeat (15) @(posedge clk);
        $display("[DBG] 送完后: line_cnt=%0d wr_row=%0d col=%0d",
                 dut.u_lb.line_cnt, dut.u_lb.wr_row, dut.u_lb.col);
        $finish;
    end

    // 逐拍打印
    integer cyc;
    initial cyc = 0;
    always @(posedge clk) begin
        if (rst_n) begin
            cyc = cyc + 1;
            if (cyc > 1 && cyc < 150) begin
                $display("cyc=%3d tdata=%2d tlast=%b | lb.col=%2d row=%0d cnt=%2d | rows_ok=%b cols_ok=%b s_valid=%b | win_v=%b out_v=%b out=%0d",
                    cyc, s_axis_tdata, s_axis_tlast,
                    dut.u_lb.col, dut.u_lb.wr_row, dut.u_lb.line_cnt,
                    dut.u_lb.rows_ok, dut.u_lb.cols_ok, dut.u_lb.s_valid,
                    dut.win_valid, m_axis_tvalid, $signed(m_axis_tdata));
            end
        end
    end

endmodule
