// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Elle Ball

`timescale 1ns/1ps
module tb_dafb_ntsc;
    reg clk = 0;
    always #5 clk = ~clk;
    reg nreset = 0, nreset_vid = 0;
    reg [2:0] monitor = 3'd4;
    reg sel = 0, write = 0;
    reg [9:2] addr = 0;
    reg [31:0] wdata = 0;
    wire [31:0] rdata;
    wire ack, line_req, line_swap, hs, vs, hb, vb, field1;
    wire [13:0] guest_stride;
    wire [20:0] line_addr;
    wire [21:2] word_addr;
    wire [11:0] line_bytes;

    dafb dut (
        .clk(clk), .nreset(nreset), .ce(1'b1), .clk_vid(clk), .nreset_vid(nreset_vid),
        .mon_sel(monitor), .diagnostic(1'b0), .diagnostic_status(64'd0),
        .diagnostic_platform(32'd0), .diagnostic_test_status(64'd0),
        .diagnostic_error_status(64'd0),
        .sel(sel), .write(write), .addr(addr), .wdata(wdata), .rdata(rdata), .ack(ack),
        .vid_addr(word_addr), .vid_rdata(32'd0), .vid_stride(guest_stride),
        .vid_line_req(line_req), .vid_line_addr(line_addr), .vid_line_swap(line_swap),
        .vid_line_bytes(line_bytes), .vga_hs(hs), .vga_vs(vs), .vga_f1(field1),
        .vga_hb(hb), .vga_vb(vb)
    );

    task automatic access(input reg wr, input [9:0] offset, input [31:0] value);
        @(negedge clk);
        sel = 1; write = wr; addr = offset[9:2]; wdata = value;
        @(negedge clk);
        if (!ack) $fatal(1, "no DAFB ACK at %03x", offset);
        sel = 0;
    endtask

    integer cycle = 0, last_vs = 0, last_hs = 0, last_vbl = 0, vbls = 0;
    integer fields = 0, active_pixels = 0, requests = 0, swaps = 0;
    reg prev_vs = 1, prev_hs = 1, prev_field1 = 1;
    reg check_pixels = 0;
    reg [20:0] expected_addr;

    always @(posedge clk) begin
        if (monitor == 4 && dut.vbl_start_v) begin
            if (vbls != 0 && cycle-last_vbl != 525*393)
                $fatal(1, "VBL spacing %0d", cycle-last_vbl);
            last_vbl = cycle;
            vbls = vbls+1;
        end
    end

    always @(negedge clk) if (nreset_vid && monitor == 4) begin
        cycle = cycle+1;
        if (prev_hs && !hs) begin
            if (last_hs != 0 && cycle-last_hs != 786)
                $fatal(1, "HS spacing %0d", cycle-last_hs);
            last_hs = cycle;
        end
        if (prev_vs && !vs) begin
            if (last_vs != 0 && cycle-last_vs != 525*393)
                $fatal(1, "VS spacing %0d", cycle-last_vs);
            if (field1 == prev_field1) $fatal(1, "field parity did not alternate");
            if (check_pixels && (active_pixels != 240*640 || requests != 240 || swaps != 240))
                $fatal(1, "field size: pixels=%0d requests=%0d swaps=%0d",
                       active_pixels, requests, swaps);
            check_pixels = 1;
            active_pixels = 0;
            requests = 0;
            swaps = 0;
            fields = fields+1;
            last_vs = cycle;
            prev_field1 = field1;
        end
        if (check_pixels && !hb && !vb) active_pixels = active_pixels+1;
        if (check_pixels && line_req) begin
            expected_addr = 21'h1020 + (field1 ? 21'd1024 : 21'd0) + 21'(requests*2048);
            if (line_addr != expected_addr || line_bytes != 640)
                $fatal(1, "field %b row %0d got %06x expected %06x, bytes=%0d",
                       field1, requests, line_addr, expected_addr, line_bytes);
            requests = requests+1;
        end
        if (check_pixels && line_swap) begin
            if (requests != swaps+1 || word_addr != {1'b0, expected_addr[20:2]})
                $fatal(1, "line swap without matching prefetch");
            swaps = swaps+1;
        end
        prev_vs = vs;
        prev_hs = hs;
    end

    task automatic check_progressive(
        input [2:0] select_monitor, input [31:0] expected_sense,
        input integer width, input integer height, input integer clocks_per_frame
    );
        integer pixels;
        @(posedge clk);
        #1 nreset_vid = 0;
        monitor = select_monitor;
        access(0, 10'h01c, 0);
        if (rdata != expected_sense) $fatal(1, "progressive sense readback %x", rdata);
        repeat (4) @(posedge clk);
        #1 nreset_vid = 1;
        @(negedge vs);
        @(negedge clk);
        pixels = 0;
        repeat (clocks_per_frame) begin
            @(negedge clk);
            if (!hb && !vb) pixels = pixels+1;
            if (field1) $fatal(1, "field flag in progressive mode");
        end
        if (pixels != width*height || vs)
            $fatal(1, "progressive monitor %d: pixels=%0d expected=%0d VS=%b",
                   select_monitor, pixels, width*height, vs);
    endtask

    initial begin
        repeat (4) @(negedge clk);
        nreset = 1;
        access(0, 10'h01c, 0);
        if (rdata != 3) $fatal(1, "NTSC sense readback %x", rdata);
        access(1, 10'h000, 8);
        access(1, 10'h004, 1);
        access(1, 10'h008, 512);
        access(1, 10'h010, 'h77);
        access(1, 10'h220, 'h98);
        if (guest_stride != 1024) $fatal(1, "guest row stride %0d", guest_stride);
        repeat (4) @(posedge clk);
        #1 nreset_vid = 1;
        wait (fields == 3);
        $display("PASS: NTSC sense, field timing, VBL cadence and 480 interleaved line fetches");
        check_progressive(3'd0, 32'd1, 640, 480, 800*525);
        check_progressive(3'd1, 32'd5, 512, 384, 640*407);
        $display("PASS: 13-inch and 12-inch progressive sense and raster");
        $finish;
    end

    initial begin
        #22000000;
        $fatal(1, "DAFB raster timed out");
    end
endmodule
