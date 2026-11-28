//=============================================================================
// tb_lb.v  --  只测行缓冲（最小、最快的定位手段）
//-----------------------------------------------------------------------------
// 不接 MAC，直接看 win_valid / win。
// 送 20 行 x 18 列，每行末 tlast。期望有效窗口 = 16 行 x 16 列 = 256 个。
//=============================================================================
`timescale 1ns / 1ps

module tb_lb;

    localparam A_W = 8, IMG_W = 18, CW = 8;

    reg clk, rst_n;
    reg  s_valid, s_last;
    reg  [A_W-1:0] s_pixel;
    wire win_valid, win_last;
    wire [9*A_W-1:0] win;

    initial clk = 0;
    always #5 clk = ~clk;

    initial begin
        rst_n = 0;
        #105 rst_n = 1;
    end

    line_buffer_3x3 #(
        .A_W(A_W), .IMG_W(IMG_W), .IMG_H(20),
        .PAD_T(2), .PAD_B(2), .CW(CW), .OUT_REG(1)
    ) u_lb (
        .clk(clk), .rst_n(rst_n),
        .s_valid(s_valid), .s_last(s_last), .s_pixel(s_pixel),
        .win_valid(win_valid), .win(win), .win_last(win_last)
    );

    integer i;
    integer n_out;
    integer n_last;

    initial begin
        s_valid = 0; s_last = 0; s_pixel = 0;
        n_out = 0; n_last = 0;
        wait (rst_n === 1'b1);
        repeat (3) @(posedge clk);

        for (i = 0; i < 20 * IMG_W; i = i + 1) begin
            @(negedge clk);
            s_valid = 1'b1;
            s_pixel = (i % IMG_W) + 1;
            s_last  = ((i % IMG_W) == IMG_W - 1);
            @(negedge clk);
            s_valid = 1'b0;
            s_last  = 1'b0;
        end
        repeat (10) @(posedge clk);
        $display("=========================================");
        $display("  行缓冲单独测试结果");
        $display("  有效窗口数 : %0d (期望 256)", n_out);
        $display("  tlast 次数 : %0d (期望 16)", n_last);
        $display("  最终 line_cnt=%0d wr_row=%0d col=%0d",
                 u_lb.line_cnt, u_lb.wr_row, u_lb.col);
        $display("=========================================");
        $finish;
    end

    // 计数（在 posedge 采样）
    always @(posedge clk) begin
        if (rst_n && win_valid) begin
            n_out = n_out + 1;
            if (win_last) n_last = n_last + 1;
        end
    end

endmodule
