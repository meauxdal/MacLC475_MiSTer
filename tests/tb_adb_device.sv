// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Elle Ball

// tb_adb_device: the adb_device wrapper (rtl/adb_device.sv) at the core's
// 25 MHz, with the line formed as cuda_board.sv forms it (the devices'
// release ANDed with the host's pull).  The engines themselves are held to
// the Guide by db0's sim/adbdev; this checks the wrapper's wiring: both
// devices answer at their defaults, a key and a mouse move come through,
// the keyboard's register 2 and Listen-to-handler-3 work, and a quiet mouse
// stays silent.
//
// Run (WSL): iverilog -g2012 -o /tmp/tb_adb_device tests/tb_adb_device.sv \
//              rtl/adb_device.sv rtl/se30_adb_dev.v && vvp -n /tmp/tb_adb_device
`timescale 1ns/1ps
module tb_adb_device;
    reg clk = 0;
    always #20 clk = ~clk;                      // 25 MHz

    reg        reset = 1;
    reg        host_pull = 0;
    wire       dev_line;
    wire       line = dev_line && !host_pull;   // cuda_board.sv's adb_line
    reg [10:0] ps2_key = 0;
    reg [24:0] ps2_mouse = 0;

    adb_device #(.CLK_HZ(25_000_000)) dut (
        .clk(clk), .reset(reset), .host_line(line), .dev_line(dev_line),
        .ps2_key(ps2_key), .ps2_mouse(ps2_mouse),
        .debug_mouse(), .debug_mouse_listen()
    );

    integer fails = 0;
    task is(input [8*48-1:0] what, input integer got, input integer want);
        begin
            if (got == want) $display("ok   %0s: %h", what, got);
            else begin
                fails = fails + 1;
                $display("FAIL %0s: got %h, want %h", what, got, want);
            end
        end
    endtask

    // Host at Table 8-14's nominal timing.
    task low_us(input integer us);  begin host_pull = 1; #(us * 1000); end endtask
    task high_us(input integer us); begin host_pull = 0; #(us * 1000); end endtask
    task hbit(input b);
        begin
            if (b) begin low_us(35); high_us(65); end
            else   begin low_us(65); high_us(35); end
        end
    endtask
    task command(input [7:0] c);
        integer n;
        begin
            low_us(800); high_us(65);
            for (n = 7; n >= 0; n = n - 1) hbit(c[n]);
            low_us(70); host_pull = 0;
            while (!line) #1000;                // a service request holds it
        end
    endtask

    // A Talk's reply: start + 16 data + stop = 18 bits, or none.
    integer nbits;
    reg [63:0] rbits;
    task talk(input [3:0] a, input [1:0] r, output [15:0] w);
        integer t0, tf;
        reg done;
        begin
            command({a, 2'b11, r});
            nbits = 0; rbits = 0; done = 0;
            t0 = $time;
            while (line && ($time - t0) < 260_000) #250;
            if (!line) begin
                while (!done) begin
                    tf = $time;
                    while (!line) #250;
                    rbits = {rbits[62:0], ($time - tf) < 50_000};
                    nbits = nbits + 1;
                    t0 = $time;
                    while (line && ($time - t0) < 150_000) #250;
                    if (line || nbits >= 64) done = 1;
                end
            end
            w = rbits[16:1];
        end
    endtask

    task listen(input [3:0] a, input [1:0] r, input [15:0] word);
        integer n;
        begin
            command({a, 2'b10, r});
            high_us(200);
            hbit(1'b1);
            for (n = 15; n >= 0; n = n - 1) hbit(word[n]);
            low_us(70); host_pull = 0;
            high_us(300);
        end
    endtask

    task key(input ext, input [7:0] c, input down);
        begin ps2_key = {~ps2_key[10], down, ext, c}; #20_000; end
    endtask
    task move(input signed [8:0] x, input signed [8:0] y, input b);
        begin
            ps2_mouse = {~ps2_mouse[24], y[7:0], x[7:0], 2'b00, y[8], x[8],
                         3'b000, b};
            #20_000;
        end
    endtask

    reg [15:0] w;
    initial begin
        #5_000; reset = 0;
        high_us(500);

        talk(4'd2, 2'd3, w); is("keyboard R3", w, 16'h6202);
        talk(4'd3, 2'd3, w); is("mouse R3", w, 16'h6301);
        talk(4'd3, 2'd0, w); is("quiet mouse: no reply (bits)", nbits, 0);

        key(0, 8'h1C, 1);                      // A down, then up
        key(0, 8'h1C, 0);
        talk(4'd2, 2'd0, w); is("keyboard R0: A down, A up", w, 16'h0080);

        move(9'sd5, 9'sd3, 1'b0);              // right 5, up 3 (PS/2 +Y up)
        talk(4'd3, 2'd0, w); is("mouse R0: up 3, right 5", w, 16'hFD85);

        key(0, 8'h12, 1);                      // left Shift down
        talk(4'd2, 2'd0, w);                   // drain it
        talk(4'd2, 2'd2, w); is("keyboard R2: Shift down", w[10], 0);

        listen(4'd2, 2'd3, 16'h0203);          // handler 3
        talk(4'd2, 2'd3, w); is("keyboard R3 after Listen", w, 16'h6203);
        key(0, 8'h59, 1);                      // right Shift: $7B under 3
        talk(4'd2, 2'd0, w); is("right Shift under handler 3", w, 16'h7BFF);

        if (fails == 0) $display("RESULT: PASS");
        else            $display("RESULT: FAIL (%0d)", fails);
        $finish;
    end
endmodule
