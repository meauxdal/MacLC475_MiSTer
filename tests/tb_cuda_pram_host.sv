// cuda_pram_host: load at mount, save after a guest write, and the OSD's
// "Clear PRAM and reset", with and without an image mounted.  An image
// picked in the OSD while the machine runs waits for the next reset.
`timescale 1ns/1ps
module tb_cuda_pram_host;
reg clk = 0;
always #20 clk = ~clk;

reg         stuck = 0, no_ack = 0;  // a card that never answers, or never ends
reg         power = 0, mounted = 0, osd = 0, clear = 0, ack = 0, buff_wr = 0, guest_wr = 0;
reg  [63:0] size = 0;
reg  [12:0] buff_addr = 0;
reg  [15:0] buff_dout = 0;
wire        rd, wr, h_we, h_zero, ready, force_reset, pending;
reg         button = 0;                 // "Apply and reset"
// as in the top: the CUDA's reset, and the machine's
wire        host_reset = button | force_reset;
wire        machine_reset = host_reset | ~ready;
wire  [6:0] h_addr;
// 25 clocks to the millisecond keeps the timers short
cuda_pram_host #(.SYS_CLK_HZ(25_000)) dut (
	.clk(clk), .power_reset_n(power), .img_mounted(mounted), .img_size(size),
	.OSD_STATUS(osd), .clear(clear), .machine_reset(machine_reset), .pram_pending(pending),
	.pram_ack(ack), .sd_buff_addr(buff_addr),
	.sd_buff_wr(buff_wr), .pram_wr_stb(guest_wr), .pram_rd(rd), .pram_wr(wr),
	.pram_h_we(h_we), .pram_h_zero(h_zero), .pram_h_addr(h_addr),
	.pram_ready(ready), .pram_force_reset(force_reset));

reg [15:0] pram [0:127], card [0:255];
integer i, loads = 0, saves = 0, resets = 0, fails = 0;
reg force_q = 0;
always @(posedge clk) begin
	if (h_we) pram[h_addr] <= h_zero ? 16'h0000 : buff_dout;
	if (h_we && h_zero && !force_reset) begin fails = fails + 1; $display("FAIL cleared out of reset"); end
	force_q <= force_reset;
	if (force_reset && !force_q) resets = resets + 1;
end

// the HPS: one sector for each request
initial forever begin
	@(posedge clk);
	if ((rd || wr) && !no_ack) begin : sector
		reg is_rd; is_rd = rd;
		repeat (30) @(posedge clk);
		if (rd || wr) begin             // not dropped meanwhile
		#1 ack = 1;
		for (i = 0; i < 256; i = i + 1) begin
			buff_addr = i; buff_dout = card[i];
			repeat (2) @(posedge clk);
			if (is_rd) begin #1 buff_wr = 1; @(posedge clk); #1 buff_wr = 0; end
			else card[i] = i < 128 ? pram[h_addr] : 16'h0000;
			@(posedge clk); #1;
		end
		wait (!stuck);
		ack = 0;
		if (is_rd) loads = loads + 1; else saves = saves + 1;
		end
	end
end

function integer nonzero_pram(input integer unused);
	integer k; begin nonzero_pram = 0; for (k = 0; k < 128; k = k + 1) if (pram[k] !== 0) nonzero_pram = nonzero_pram + 1; end
endfunction
function integer nonzero_card(input integer unused);
	integer k; begin nonzero_card = 0; for (k = 0; k < 128; k = k + 1) if (card[k] !== 0) nonzero_card = nonzero_card + 1; end
endfunction
task check(input ok, input [8*60-1:0] what);
	begin
		$display("%0s %0s", ok ? "pass" : "FAIL", what);
		if (!ok) fails = fails + 1;
	end
endtask
task start(input [63:0] bytes);
	integer k;
	begin
		power = 0; repeat (4) @(posedge clk); #1 power = 1;
		for (k = 0; k < 256; k = k + 1) card[k] = k < 128 ? 16'hA500 + k : 0;
		for (k = 0; k < 128; k = k + 1) pram[k] = 16'h1111;
		loads = 0; saves = 0; resets = 0;
		size = bytes; mounted = 1; repeat (2) @(posedge clk); #1 mounted = 0;
		wait (ready); repeat (50) @(posedge clk);
	end
endtask

// a new file, known by its words; picked in the OSD, which Main closes just
// before it reports the mount
task file(input [15:0] base);
	integer k; begin for (k = 0; k < 256; k = k + 1) card[k] = k < 128 ? base + k : 0; end
endtask
function integer pram_is(input [15:0] base);
	integer k; reg [15:0] e;
	begin pram_is = 1; for (k = 0; k < 128; k = k + 1) begin e = base + k; if (pram[k] !== e) pram_is = 0; end end
endfunction
function integer card_is(input [15:0] base);
	integer k; reg [15:0] e;
	begin card_is = 1; for (k = 0; k < 128; k = k + 1) begin e = base + k; if (card[k] !== e) card_is = 0; end end
endfunction
task pick(input [63:0] bytes);
	begin
		#1 osd = 1; repeat (3000) @(posedge clk); #1 osd = 0; repeat (200) @(posedge clk);
		#1 size = bytes; mounted = 1; repeat (100) @(posedge clk); #1 mounted = 0;
		repeat (20) @(posedge clk);
	end
endtask
// press the button; the CUDA must not run before the load is in
integer early;
task apply(input [15:0] base, input integer len);
	integer k;
	begin
		early = 0; #1 button = 1; repeat (4) @(posedge clk); #1 button = 0;
		for (k = 0; k < len; k = k + 1) begin
			@(negedge clk); if (!host_reset && !pram_is(base)) early = early + 1;
		end
	end
endtask
integer l0, s0, r0;

initial begin
	start(512);
	check(loads == 1 && pram[5] == 16'hA505 && resets == 0, "the mount loads the image");
	#1 guest_wr = 1; @(posedge clk); #1 guest_wr = 0; pram[5] = 16'hBEEF;
	repeat (25 * 2100 + 3000) @(posedge clk);
	check(saves == 1 && card[5] == 16'hBEEF, "a guest write is saved");
	#1 clear = 1;
	repeat (6000) @(posedge clk);
	check(nonzero_pram(0) == 0, "clear zeroes the PRAM");
	check(resets == 1 && !force_reset, "one reset for one press, released");
	check(saves == 2 && nonzero_card(0) == 0, "the cleared PRAM is saved");
	repeat (25 * 2100) @(posedge clk);
	check(resets == 1 && saves == 2, "a held button does nothing more");
	#1 clear = 0;

	// pressed while a save runs: the save ends first
	pram[9] = 16'h1234;
	#1 guest_wr = 1; @(posedge clk); #1 guest_wr = 0; osd = 1;
	wait (ack); #1 clear = 1; repeat (4) @(posedge clk); #1 clear = 0;
	repeat (8000) @(posedge clk);
	check(resets == 2 && saves == 4 && nonzero_pram(0) == 0 && nonzero_card(0) == 0, "clear during a save");
	osd = 0;

	start(0);
	#1 clear = 1; repeat (6000) @(posedge clk); #1 clear = 0;
	check(nonzero_pram(0) == 0 && resets == 1 && !force_reset, "clear without an image");
	check(saves == 0 && loads == 0, "nothing sent to the card");
	// a load that fails must not let this session's PRAM over the saved one
	no_ack = 1; start(512);
	check(ready && loads == 0, "no answer: boots on defaults");
	repeat (25 * 6000) @(posedge clk);    // until the last retry gives up
	no_ack = 0;
	#1 guest_wr = 1; @(posedge clk); #1 guest_wr = 0;
	repeat (25 * 2100 + 3000) @(posedge clk);
	check(saves == 0 && card[5] == 16'hA505, "no answer: the saved PRAM is kept");

	stuck = 1; start(512);
	check(ready, "endless transfer: boots");
	stuck = 0; repeat (100) @(posedge clk);
	#1 guest_wr = 1; @(posedge clk); #1 guest_wr = 0;
	repeat (25 * 2100 + 3000) @(posedge clk);
	check(saves == 0 && card[5] == 16'hA505, "endless transfer: the saved PRAM is kept");

	start(512);
	#1 guest_wr = 1; @(posedge clk); #1 guest_wr = 0; pram[5] = 16'hBEEF;
	repeat (25 * 2100 + 3000) @(posedge clk);
	check(loads == 1 && saves == 1 && card[5] == 16'hBEEF, "a good mount saves again");

	// picked while the machine runs
	start(512); l0 = loads; s0 = saves; r0 = resets;
	pick(512); file(16'h2000); repeat (3000) @(posedge clk);
	check(pending && loads == l0 && resets == r0 && !machine_reset && pram_is(16'hA500), "picked: pending, nothing loaded or reset");
	#1 guest_wr = 1; @(posedge clk); #1 guest_wr = 0;
	repeat (25 * 2100 + 3000) @(posedge clk);
	#1 osd = 1; repeat (3000) @(posedge clk); #1 osd = 0;
	check(saves == s0 && card_is(16'h2000) && pending, "the running PRAM is not saved to it");
	apply(16'h2000, 6000);
	check(!pending && loads == l0 + 1 && pram_is(16'h2000), "the reset loads it");
	check(early == 0 && !machine_reset, "the CUDA held until it was in, then released");
	#1 guest_wr = 1; @(posedge clk); #1 guest_wr = 0; pram[7] = 16'hCAFE;
	repeat (25 * 2100 + 3000) @(posedge clk);
	check(saves == s0 + 1 && card[7] == 16'hCAFE, "it then takes saves");

	// picked, then ejected
	start(512); l0 = loads;
	pick(512); check(pending, "picked again");
	pick(0); check(!pending, "ejected: no longer pending");
	apply(16'hA500, 4000);
	check(loads == l0 && saves == 0 && pram_is(16'hA500) && !machine_reset, "the reset then loads nothing");

	// picked, then cleared
	start(512); l0 = loads; r0 = resets;
	pick(512); file(16'h3000);
	#1 clear = 1; repeat (4) @(posedge clk); #1 clear = 0; repeat (8000) @(posedge clk);
	check(!pending && resets == r0 + 1 && saves == 1 && loads == l0 && !machine_reset, "picked, then cleared: one save, one reset");
	check(nonzero_pram(0) == 0 && nonzero_card(0) == 0, "the zeros are in the picked image");

	// picked, and never served
	start(512); pick(512); file(16'h4000); no_ack = 1;
	#1 button = 1; repeat (4) @(posedge clk); #1 button = 0; repeat (2000) @(posedge clk);
	check(machine_reset && !pending, "never served: held at first");
	repeat (25 * 9000) @(posedge clk);
	check(!machine_reset && pram_is(16'hA500), "released in the end, the PRAM as it was");
	no_ack = 0;
	#1 guest_wr = 1; @(posedge clk); #1 guest_wr = 0; repeat (25 * 2100 + 3000) @(posedge clk);
	check(saves == 0 && card_is(16'h4000), "the file never written");

	// a mount while a save waits
	start(512); no_ack = 1;
	#1 guest_wr = 1; @(posedge clk); #1 guest_wr = 0; osd = 1; repeat (100) @(posedge clk);
	check(wr, "a save waits");
	#1 size = 512; mounted = 1; repeat (100) @(posedge clk); #1 mounted = 0; osd = 0;
	file(16'h5000); no_ack = 0; repeat (25 * 2100 + 3000) @(posedge clk);
	check(!wr && saves == 0 && card_is(16'h5000) && pending, "dropped at the mount, the new file untouched");
	apply(16'h5000, 6000);
	check(pram_is(16'h5000) && early == 0 && !machine_reset, "which then loads");
	if (fails == 0) $display("==== PASS"); else $display("==== FAIL: %0d", fails);
	$finish;
end
endmodule
