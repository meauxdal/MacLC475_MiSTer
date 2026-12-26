// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Elle Ball
//
// Every visible pixel of rtl/dafb.sv against the frame buffer, at each depth
// and monitor: the right pixel in the right column, first and last included.
// The line buffer answers as vram_scan.sv's does (one clock of latency), and
// longwords past the line's end hold a marker that must never be shown.
//   iverilog -g2012 -o t tests/tb_dafb_pixels.sv rtl/dafb.sv && vvp t
// +FULL checks whole frames instead of the first 30 lines, +MON=n one monitor.

`timescale 1ns/1ps
module tb_dafb_pixels;
    reg clk = 0;
    always #5 clk = ~clk;
    reg nreset = 0, nreset_vid = 0;
    reg [2:0] monitor = 0, depth = 0;
    wire [31:0] rdata;
    wire ack, line_req, line_swap, hs, vs, hb, vb;
    wire [20:0] line_addr;
    wire [11:0] line_bytes;
    wire [9:0] col;
    wire [7:0] r, g, b;
    reg [31:0] vid_rdata = 0;

    dafb dut (
        .clk(clk), .nreset(nreset), .ce(1'b1), .clk_vid(clk), .nreset_vid(nreset_vid),
        .mon_sel(monitor), .diagnostic(1'b0), .diagnostic_status(64'd0),
        .diagnostic_platform(32'd0), .diagnostic_test_status(64'd0),
        .diagnostic_error_status(64'd0),
        .sel(1'b0), .write(1'b0), .addr(8'd0), .wdata(32'd0), .rdata(rdata), .ack(ack),
        .vid_rdata(vid_rdata), .vid_col_word(col),
        .vid_line_req(line_req), .vid_line_addr(line_addr), .vid_line_swap(line_swap),
        .vid_line_bytes(line_bytes), .vga_r(r), .vga_g(g), .vga_b(b),
        .vga_hs(hs), .vga_vs(vs), .vga_hb(hb), .vga_vb(vb)
    );

    localparam [20:0] BASE = 21'h01000;
    localparam [13:0] STRIDE = 14'd2048;
    localparam [31:0] MARKER = 32'hDEADBEEF;

    // bits per pixel, and pixel x of row y
    function integer bits(input [2:0] m);
        bits = (m == 5) ? 16 : (1 << m);
    endfunction
    function [15:0] pixel(input [2:0] m, input integer x, input integer y);
        reg [15:0] h;
        begin
            h = (x * 40503) ^ (x >> 3) ^ (y * 9973);
            pixel = (m == 5) ? {1'b0, y[4:0], x[9:0]} :
                    (h >> 5) & ((1 << bits(m)) - 1);
        end
    endfunction

    // the line buffers, filled on request, read with one clock of latency
    reg [31:0] lbuf [0:1023];
    reg shown = 1;
    wire shown_now = line_swap ? ~shown : shown;
    integer i, k, x, y, n;
    reg [31:0] w;
    always @(posedge clk) begin
        vid_rdata <= lbuf[{shown_now, col[8:0]}];
        if (line_swap) shown <= ~shown;
        if (line_req) begin
            y = (line_addr - BASE) / STRIDE;
            n = 32 / bits(depth);
            for (i = 0; i < 512; i = i+1) begin
                w = 0;
                for (k = 0; k < n; k = k+1)
                    w = (w << bits(depth)) | pixel(depth, i*n + k, y);
                lbuf[{~shown, i[8:0]}] = (i*4 < line_bytes) ? w : MARKER;
            end
        end
    end

    function [23:0] colour(input [2:0] m, input [15:0] p);
        colour = (m == 5) ? {p[14:10], p[14:12], p[9:5], p[9:7], p[4:0], p[4:2]} :
                            {p[7:0], p[7:0] ^ 8'h5A, ~p[7:0]};
    endfunction

    integer px = 0, py = 0, bad = 0, checked = 0, lines = 0, total = 0;
    reg on = 0, hb_d = 1;
    reg [23:0] want;
    always @(negedge clk) if (on) begin
        if (!hb && !vb) begin
            want = colour(depth, pixel(depth, px, py));
            checked = checked+1;
            if ({r, g, b} !== want) begin
                bad = bad+1;
                if (depth == 5 && py == 1 && (px < 6 || px >= dut.H_ACT-2))
                    $display("    column %0d shows pixel %0d", px, {g[7:3], b[7:3]});
            end
            px = px+1;
        end
        else if (!hb_d && hb && px != 0) begin
            if (px != dut.H_ACT) begin
                $display("    line %0d is %0d pixels wide", py, px);
                bad = bad+1;
            end
            px = 0; py = py+1; lines = lines+1;
        end
        if ((hb || vb) && {r, g, b} !== 24'd0) bad = bad+1;
        hb_d = hb;
    end

    task automatic run(input [2:0] mon, input [2:0] m);
        integer last;
        begin
            on = 0; monitor = mon; depth = m;
            nreset = 0; nreset_vid = 0;
            repeat (4) @(negedge clk);
            nreset = 1;
            repeat (2) @(negedge clk);
            dut.fb_base = BASE; dut.stride = STRIDE; dut.mode = m; dut.config_r = 0;
            for (i = 0; i < 256; i = i+1) begin
                dut.clut_r_i.mem[i] = i;
                dut.clut_g_i.mem[i] = i ^ 8'h5A;
                dut.clut_b_i.mem[i] = ~i;
            end
            repeat (4) @(negedge clk);
            nreset_vid = 1;
            @(negedge clk);
            dut.vcnt = dut.V_TOT - 2;            // straight to the frame's top
            repeat (4) @(negedge clk);           // the blanks follow a clock later
            px = 0; py = 0; bad = 0; checked = 0; lines = 0; hb_d = 1; on = 1;
            last = !$test$plusargs("FULL") ? 30 : (mon == 4) ? 240 : dut.V_ACT;
            while (lines < last) @(negedge clk);
            $display("%s monitor %0d %2d bpp: %0d pixels, %0d wrong",
                     bad ? "FAIL" : "ok  ", mon, bits(m), checked, bad);
            total = total + bad;
        end
    endtask

    integer mon, m, only;
    initial begin
        if (!$value$plusargs("MON=%d", only)) only = -1;
        for (i = 0; i < 1024; i = i+1) lbuf[i] = MARKER;
        for (mon = 0; mon < 5; mon = mon+1)
            if (only < 0 || only == mon) for (m = 0; m < 6; m = m+1)
                // 24 bpp is unsupported; 1152 pixels at 16 bpp overrun a line
                if (m != 4 && !(mon == 3 && m == 5)) run(mon, m);
        if (total) begin $display("FAILED: %0d wrong", total); $fatal(1); end
        $display("PASS");
        $finish;
    end
endmodule
