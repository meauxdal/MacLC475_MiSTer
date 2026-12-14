// SPDX-License-Identifier: GPL-2.0-or-later
// Copyright (C) 2026 Elle Ball

// tb_via_pa: VIA Port A read-back.  Output pins must read the output latch,
// input pins the pin level (MAME 6522 input_pa(); MacLC 6c8438ff).  Checks
// ORA ($1) and ORA-no-handshake ($F) across DDRA settings, plus a BSET-style
// read-modify-write that must keep the other output bits.
//
// Run (WSL): iverilog -g2012 -o /tmp/tb_via_pa tests/tb_via_pa.sv \
//              rtl/via6522.sv && vvp /tmp/tb_via_pa
`timescale 1ns/1ps
module tb_via_pa;
    reg clk = 0;
    always #5 clk = ~clk;

    // E clock: one rising and one falling strobe every 8 clocks.
    reg [2:0] div = 0;
    always @(posedge clk) div <= div + 1'b1;
    wire rising  = (div == 3'd3);
    wire falling = (div == 3'd7);

    reg        reset = 1;
    reg  [3:0] addr = 0;
    reg        wen = 0, ren = 0;
    reg  [7:0] din = 0;
    wire [7:0] dout;
    reg  [7:0] pa_pins = 8'h12;
    integer    errors = 0;

    via6522 dut (
        .clock(clk), .rising(rising), .falling(falling),
        .timer_tick(falling), .reset(reset),
        .addr(addr), .wen(wen), .ren(ren),
        .data_in(din), .data_out(dout), .phi2_ref(),
        .port_a_o(), .port_a_t(), .port_a_i(pa_pins),
        .port_b_o(), .port_b_t(), .port_b_i(8'hFF),
        .ca1_i(1'b1), .ca2_o(), .ca2_i(1'b1), .ca2_t(),
        .cb1_o(), .cb1_i(1'b1), .cb1_t(),
        .cb2_o(), .cb2_i(1'b1), .cb2_t(),
        .ca2_lvl_i(1'b0), .cb2_lvl_i(1'b0),
        .irq(), .dbg_irq_state(), .sr_active(),
        .sr_ext_complete(1'b0), .sr_ext_load(1'b0), .sr_ext_data(8'd0)
    );

    task automatic wait_falling;
        begin
            @(posedge clk);
            while (!falling) @(posedge clk);
        end
    endtask

    task automatic via_write(input [3:0] a, input [7:0] d);
        begin
            wait_falling();          // align to an E cycle
            addr <= a; din <= d; wen <= 1;
            wait_falling();          // the write lands on this falling
            @(posedge clk);
            wen <= 0;
        end
    endtask

    task automatic via_read(input [3:0] a, output [7:0] d);
        begin
            wait_falling();
            addr <= a; ren <= 1;
            wait_falling();
            @(posedge clk);
            d = dout;
            ren <= 0;
        end
    endtask

    task automatic expect_read(input [3:0] a, input [7:0] want,
                               input [8*40-1:0] what);
        reg [7:0] got;
        begin
            via_read(a, got);
            if (got !== want) begin
                $display("FAIL %0s: reg %h read %h, want %h", what, a, got, want);
                errors = errors + 1;
            end else
                $display("ok   %0s: reg %h = %h", what, a, got);
        end
    endtask

    reg [7:0] v;
    initial begin
        repeat (20) @(posedge clk);
        reset = 0;

        // All inputs: pins come through on both ORA addresses.
        via_write(4'h3, 8'h00);
        via_write(4'h1, 8'hA5);
        expect_read(4'h1, 8'h12, "DDRA=00 ORA");
        expect_read(4'hF, 8'h12, "DDRA=00 ORA-NH");

        // High nibble output: latch there, pins below.
        via_write(4'h3, 8'hF0);
        expect_read(4'h1, 8'hA2, "DDRA=F0 ORA");
        expect_read(4'hF, 8'hA2, "DDRA=F0 ORA-NH");

        // All outputs: the latch, whatever the pins do.
        via_write(4'h3, 8'hFF);
        pa_pins = 8'h00;
        expect_read(4'h1, 8'hA5, "DDRA=FF ORA");

        // BSET #1 then BCLR #5 on ORA keep the other output bits.
        via_read(4'h1, v);
        via_write(4'h1, v | 8'h02);
        via_read(4'h1, v);
        via_write(4'h1, v & ~8'h20);
        expect_read(4'h1, 8'h87, "RMW BSET1/BCLR5");

        if (errors == 0) $display("RESULT: PASS");
        else             $display("RESULT: FAIL (%0d)", errors);
        $finish;
    end
endmodule
