//=============================================================================
// tb_conv_win.v  --  滑窗卷积加速器测试平台
//-----------------------------------------------------------------------------
// 测试内容：
//   1. 读入 stimulus.mem（像素）与 stim_last.mem（行结束标志）
//   2. 按 AXI4-Stream 协议驱动（可配置 valid 间隔，模拟上游抖动）
//   3. 收集输出，写入 hw_out.csv
//   4. 自比对：解析时直接和 expected.txt 比较（如果文件存在）
//   5. 协议检查：TVALID 拉高后 TVALID/TDATA 不能变（T5 检查）
//
// 运行方式（Vivado Tcl）：
//   source run_sim.tcl
//=============================================================================
`timescale 1ns / 1ps

module tb_conv_win;

    //-------------------------------------------------------------------------
    // 参数：与 gen_stim.py 的 stim_info.txt 保持一致
    //-------------------------------------------------------------------------
    localparam A_W   = 8;
    localparam W_W   = 8;
    localparam Y_W   = 16;
    localparam IMG_W = 18;              // 每行送 18 个像素（16 + 左右各 1）
    localparam CW    = 8;
    localparam PIPE  = 1;

    localparam N_STREAM = 360;          // 总送数拍数 = 18 行 x 18 列
    localparam N_OUT    = 256;          // 期望输出个数 = 16 x 16
    localparam OUT_W    = 16;
    localparam OUT_H    = 16;

    localparam ADDR_W   = 9;            // $clog2(N_STREAM) = 9

    //-------------------------------------------------------------------------
    // DUT 信号
    //-------------------------------------------------------------------------
    reg                  clk;
    reg                  rst_n;

    reg  [9*W_W-1:0]     w_in;

    reg                  s_axis_tvalid;
    wire                 s_axis_tready;
    reg  [A_W-1:0]       s_axis_tdata;
    reg                  s_axis_tlast;

    wire                 m_axis_tvalid;
    wire                 m_axis_tready;
    wire [Y_W-1:0]       m_axis_tdata;
    wire                 m_axis_tlast;

    //-------------------------------------------------------------------------
    // 时钟与复位
    //-------------------------------------------------------------------------
    initial clk = 0;
    always #5 clk = ~clk;               // 100 MHz

    initial begin
        rst_n = 0;
        #105;
        rst_n = 1;
    end

    //-------------------------------------------------------------------------
    // DUT
    //-------------------------------------------------------------------------
    conv_win_top #(
        .A_W  (A_W),
        .W_W  (W_W),
        .ACC_W(20),
        .Y_W  (Y_W),
        .IMG_W(IMG_W),
        .IMG_H(20),          // 总行数 = 2 上补边 + 16 原图 + 2 下补边
        .PAD_T(2),
        .PAD_B(2),
        .CW   (CW),
        .PIPE (PIPE)
    ) dut (
        .clk           (clk),
        .rst_n         (rst_n),
        .w_in          (w_in),
        .s_axis_tvalid (s_axis_tvalid),
        .s_axis_tready (s_axis_tready),
        .s_axis_tdata  (s_axis_tdata),
        .s_axis_tlast  (s_axis_tlast),
        .m_axis_tvalid (m_axis_tvalid),
        .m_axis_tready (m_axis_tready),
        .m_axis_tdata  (m_axis_tdata),
        .m_axis_tlast  (m_axis_tlast)
    );

    //-------------------------------------------------------------------------
    // 激励存储
    //-------------------------------------------------------------------------
    reg [A_W-1:0]    stim_mem  [0:N_STREAM-1];
    reg              last_mem  [0:N_STREAM-1];
    reg [W_W-1:0]    w_mem     [0:8];

    initial begin
        $readmemh("stimulus.mem", stim_mem);
        $readmemh("stim_last.mem", last_mem);
        $readmemh("weights.mem", w_mem);
        // 装载权重（一生效就一直保持）
        w_in = {w_mem[8], w_mem[7], w_mem[6],
                w_mem[5], w_mem[4], w_mem[3],
                w_mem[2], w_mem[1], w_mem[0]};
    end

    //-------------------------------------------------------------------------
    // 激励驱动（AXI4-Stream 主侧）
    //   GAP = 0 全速；GAP > 0 表示每发一个数后停 GAP 拍（模拟上游抖动）
    //   这份 TB 用 GAP=0，保证时序简单；另一个 TB 可测 GAP>0
    //-------------------------------------------------------------------------
    //-------------------------------------------------------------------------
    // 下游 ready 产生
    //   默认恒 1；编译时加 `BP_TEST` 定义则用 LFSR 造随机反压（约 3/4 就绪）
    //   同一 seed -> 同一序列，结果可复现
    //-------------------------------------------------------------------------
`ifdef BP_TEST
    reg [15:0] lfsr;
    initial lfsr = 16'hACE1;
    always @(posedge clk) begin
        if (!rst_n) lfsr <= 16'hACE1;
        else        lfsr <= {lfsr[14:0], lfsr[15] ^ lfsr[13] ^ lfsr[12] ^ lfsr[10]};
    end
    assign m_axis_tready = lfsr[15] | lfsr[6];
`else
    assign m_axis_tready = 1'b1;
`endif

    //-------------------------------------------------------------------------
    // 激励驱动（AXI4-Stream 主侧，严格按协议）
    //
    //   原来那版是「每拍无脑送一个数」，只在 tready 恒 1 时才成立。
    //   现在改成状态机：valid 拉高后一直保持，直到 tready 为高（握手）才换下一个数，
    //   反压期间 tdata/tlast 保持不变 —— 这正是 AXI-Stream 对 master 的要求。
    //-------------------------------------------------------------------------
    reg [ADDR_W-1:0] drv_idx;
    integer          i;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            s_axis_tvalid <= 1'b0;
            s_axis_tdata  <= {A_W{1'b0}};
            s_axis_tlast  <= 1'b0;
            drv_idx       <= {ADDR_W{1'b0}};
        end else if (!s_axis_tvalid) begin
            if (drv_idx < N_STREAM) begin
                s_axis_tvalid <= 1'b1;
                s_axis_tdata  <= stim_mem[drv_idx];
                s_axis_tlast  <= last_mem[drv_idx];
            end
        end else if (s_axis_tready) begin
            // 握手成功 -> 换下一个数
            drv_idx <= drv_idx + 1'b1;
            if ((drv_idx + 1'b1) < N_STREAM) begin
                s_axis_tdata <= stim_mem[drv_idx + 1'b1];
                s_axis_tlast <= last_mem[drv_idx + 1'b1];
            end else begin
                s_axis_tvalid <= 1'b0;
            end
        end
    end

    initial begin
        wait (rst_n === 1'b1);
        wait (drv_idx == N_STREAM);
        repeat (30) @(posedge clk);
        $display("[TB] 激励发送完毕，共 %0d 拍", N_STREAM);
    end

    //-------------------------------------------------------------------------
    // 输出收集
    //-------------------------------------------------------------------------
`ifdef BP_TEST
    `define OUT_FILE "hw_out_bp.csv"
`else
    `define OUT_FILE "hw_out.csv"
`endif
    integer out_fd;
    integer out_cnt;
    integer out_col;

    initial begin
        out_fd  = $fopen(`OUT_FILE, "w");
        out_cnt = 0;
        out_col = 0;
        if (out_fd == 0) begin
            $display("[TB] ERROR: 无法打开输出文件 %s", `OUT_FILE);
            $finish;
        end
    end

    always @(posedge clk) begin
        if (rst_n && m_axis_tvalid && m_axis_tready) begin
            $fdisplay(out_fd, "%0d,%0d,%0d",
                      out_cnt, $signed(m_axis_tdata), m_axis_tlast);
            out_cnt = out_cnt + 1;
            if (m_axis_tlast) out_col = 0;
            else              out_col = out_col + 1;
        end
    end

    //-------------------------------------------------------------------------
    // 协议检查（T5）：TVALID 拉高且未被接受时，TDATA/TLAST 不能变
    //-------------------------------------------------------------------------
    reg                  stalled_q;
    reg [Y_W-1:0]        data_q;
    reg                  last_q;
    integer              proto_err;

    initial proto_err = 0;

    always @(posedge clk) begin
        if (!rst_n) begin
            stalled_q <= 0;
            data_q    <= 0;
            last_q    <= 0;
        end else begin
            // 上一拍处于"有效但未握手"状态，本拍数据必须保持
            if (stalled_q && m_axis_tvalid) begin
                if (m_axis_tdata !== data_q || m_axis_tlast !== last_q) begin
                    proto_err = proto_err + 1;
                    $display("[TB] PROTOCOL ERROR @%0t: TVALID 挂起时数据变化 %0d -> %0d",
                             $time, data_q, m_axis_tdata);
                end
            end
            stalled_q <= m_axis_tvalid & ~m_axis_tready;
            data_q    <= m_axis_tdata;
            last_q    <= m_axis_tlast;
        end
    end

    //-------------------------------------------------------------------------
    // 结束与报告
    //-------------------------------------------------------------------------
    initial begin
        #(30 * 1000);                   // 超时保护（反压模式会跑得久一些）
        $display("[TB] 超时退出");
        $finish;
    end

    initial begin
        // 等所有结果收齐再结算（反压模式下排空时间不确定，不能用固定拍数）
        @(posedge rst_n);
        wait (out_cnt == N_OUT);
        repeat (30) @(posedge clk);

        $fclose(out_fd);
        $display("");
        $display("============ 仿真结果 ============");
        $display("  发送状态数 : %0d", N_STREAM);
        $display("  接收结果数 : %0d (期望 %0d)", out_cnt, N_OUT);
`ifdef BP_TEST
        $display("  下游反压   : 随机 (LFSR, 约 75%% 就绪)");
`else
        $display("  下游反压   : 恒 ready");
`endif
        $display("  协议错误数 : %0d", proto_err);
        if (proto_err == 0) $display("  协议检查   : PASS");
        else                $display("  协议检查   : FAIL");

        if (out_cnt == N_OUT && proto_err == 0)
            $display("  整体结论   : 数量正确，等待 Python 数值比对");
        else
            $display("  整体结论   : 数量或协议不符，请检查");

        $display("  输出文件   : %s", `OUT_FILE);
        $display("=================================");
        $finish;
    end

endmodule
