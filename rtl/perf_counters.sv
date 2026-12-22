// perf_counters — free-running 32-bit event counters for profiling on
// hardware, read through the DAFB hex overlay (OSD Debug page, debug builds).
//
// Every counter counts clk cycles (25 MHz) or bus beats while not frozen;
// clear zeroes them all.  Seven pages of six counters; the overlay shows one
// page as four rows:
//   row 1 (64 bits): counters 0, 1     row 3 (64 bits): counters 2, 3
//   row 2 (32 bits): header            row 4 (64 bits): counters 4, 5
// header = C 0 0 p | f 0 0 o: p = page, f = frozen, o = a counter wrapped.
//
// Page 0: cycles, instructions retired, decoder queue empty, DC2 held,
//         WB held, engine class 7 (maintenance and done states)
// Page 1: engine cycles by class: lookup/load (E_S_*), store (E_SP_*,
//         E_W_*), line fill, dirty push, single bus transfer, table walk.
//         Idle = cycles minus classes 1-7.
// Page 2: CPU-side bus beats: ROM ifetch, RAM ifetch, ROM data read,
//         RAM data read, RAM data write, I/O (everything else, r/w)
// Page 3: CPU-side bus request cycles (request held, acked or not), same
//         order as page 2
// Page 4: VRAM read beats, VRAM read cycles, VRAM write beats, VRAM write
//         cycles, machine-side (after the store buffer) request cycles,
//         machine-side request cycles without an ack
// Page 5: VRAM controller (vram_ddr3) hits in the line cache and line
//         fills issued; CPU frame buffer reads sent straight to the bus
//         and reads through the engine's general path; VRAM read-wait
//         cycles under a DMA burst; general-path reads that are split
// Page 6: table walks started; CPU frame buffer stores posted and
//         stores through the general path; CINVA/CPUSHA with the DC;
//         CINV/CPUSHes reaching the instruction cache; lines pushed by
//         CPUSH (the four MMU/cache counts replaced VRAM controller ones
//         on 2026-11-13: fill-beat waits, prefetches issued and used,
//         split general-path stores)
// The CPU-side counts on pages 5 and 6 are accesses as the data engine
// takes them (ap68040_dmu dbg_perf), one each however many bus beats; they
// replaced VRAM wait counters, so captures before 2026-11-13 read
// differently in slots 32, 33, 35, 37, 38 and 41.
//
// Slots 32 and 37 (frame buffer reads sent straight to the bus, stores
// posted) read 0 since the DMU lost those paths.  They now split RAM data
// reads by size: slot 32 counts line (SIZ = 11) read beats, slot 37 the
// request cycles of those line reads.  Against b_ram_rd and r_ram_rd that
// gives fills vs single reads and the cycles per beat of each.  (A
// 2026-11-17 capture counting CIOUT here found no cache-inhibited RAM data
// beats at all.)  Slot 39 (was PFLUSH, which the Mac OS never issues)
// counts CINV/CPUSH of the whole data cache (CINVA/CPUSHA DC or BC).
//
// Counters 50-57 (DDR3 snapshot only, not on the overlay), the CPU's own
// stalls (ap68040 dbg_perf[23:16]): 50 conditional branches (Bcc, DBcc)
// completed, 51 of them guessed wrong, 52 other branches, jumps and
// returns guessed wrong, 53 redirects from the decoder, 54 clocks the
// front end refills after a redirect, 55 clocks the pacer holds EX,
// 56 clocks AG waits for a register, 57 clocks a load waits in DC2 for
// an older store.  (42-49 are the trap capture.)
//
// rd_idx/rd_data read any one counter by number (0-41, page * 6 + slot) for
// the DDR3 snapshot (MacLC475.sv perf_ddr_*): no clear or freeze needed,
// the reader differences successive snapshots.
//
// The CPU side is the CPU's own bus, before the store buffer: a request
// cycle there is a cycle the CPU's bus unit waits.  Beats are acked
// longwords; a line fill is four.

module perf_counters #(parameter bit SERIAL = 0) (
	input             clk,
	input             clear,       // level: hold all counters at zero
	input             freeze,      // level: stop counting
	input       [2:0] page,

	input             retire, retire2,
	input      [23:0] core,        // ap68040 dbg_perf

	input             c_req, c_ack, c_write, c_instr,
	input             c_line,          // a line transfer (SIZ = 11)
	input      [31:0] c_addr,
	input             m_req, m_ack,
	input      [11:0] vram_ev,         // vram_ddr3 event strobes, pages 5-6
	input       [5:0] shadow,          // redirect recovery, dbg_pev[63:58]
	input             push_read,       // SDRAM only: a RAM read two idle clocks after a push
	input     [255:0] trap,            // ap68040 dbg_trap: read as 42-49
	input      [92:0] xev,             // ap68040 dbg_xev: the exception recorder
	input             xev_clr,         // the CPU's reset: start recording afresh

	output     [63:0] row1,
	output     [31:0] row2,
	output     [63:0] row3,
	output     [63:0] row4,

	input       [8:0] rd_idx,
	output     [31:0] rd_data
);

localparam N = 42;

wire [2:0] ecls = core[2:0];
wire rom  = c_addr[31:28] == 4'h4;
wire ram  = c_addr[31:30] == 2'b00;
wire vram = c_addr[31:21] == 11'b1111_1001_000;
wire io   = !rom && !ram && !vram;
wire beat = c_req && c_ack;
wire ram_rd_line  = beat  && ram && !c_instr && !c_write && c_line;  // slot 32
wire ram_rd_linec = c_req && ram && !c_instr && !c_write && c_line;  // slot 37

// one request-cycle event per category; beats are the same and c_ack
wire [5:0] cat = {
	c_req && io,
	c_req && ram && !c_instr &&  c_write,
	c_req && ram && !c_instr && !c_write,
	c_req && rom && !c_instr,
	c_req && ram &&  c_instr,
	c_req && rom &&  c_instr
};

wire [N-1:0] ev = {
	// pages 5 and 6: vram_ddr3's events, six replaced by the core's
	core[15:13], core[10], ram_rd_linec, core[12],
	core[8], vram_ev[4] | push_read, core[7], ram_rd_line, vram_ev[1:0],
	// page 4
	m_req && !m_ack, m_req,
	c_req && vram && c_write, beat && vram && c_write,
	c_req && vram && !c_write, beat && vram && !c_write,
	// page 3, page 2
	cat, cat & {6{c_ack}},
	// page 1
	ecls == 3'd6, ecls == 3'd5, ecls == 3'd4,
	ecls == 3'd3, ecls == 3'd2, ecls == 3'd1,
	// page 0
	ecls == 3'd7, core[4], core[3], core[5], 1'b0, 1'b1
};

localparam W = SERIAL ? 8 : 32;
reg  [W-1:0] cnt [0:N-1];
wire [N-1:0] wrap;

genvar g;
generate for (g = 0; g < N; g = g + 1) begin : g_cnt
	// counter 1 (retired) can step by two in a dual-issue clock
	wire  [1:0] inc = (g == 1) ? {retire && retire2, retire ^ retire2} :
	                             {1'b0, ev[g]};
	wire [W:0] nxt = {1'b0, cnt[g]} + {{(W-1){1'b0}}, inc};
	initial cnt[g] = {W{1'b0}};
	always @(posedge clk)
		if (clear) cnt[g] <= '0;
		else if (!freeze) cnt[g] <= nxt[W-1:0];
	assign wrap[g] = !clear && !freeze && nxt[W];
end endgenerate

// counters 50-57: the CPU's stalls
reg  [W-1:0] cx [0:7];
generate for (g = 0; g < 8; g = g + 1) begin : g_cx
	initial cx[g] = {W{1'b0}};
	always @(posedge clk)
		if (clear) cx[g] <= '0;
		else if (!freeze && core[16 + g]) cx[g] <= cx[g] + 1'b1;
end endgenerate

// counters 58-63 (DDR3 snapshot only): the cycles a VRAM read waits in
// vram_ddr3 (cpu_rd_pend), by what holds it -- 58 idle (a queued write to
// the line, a write's clock, turnaround), 59 the write FIFO draining, 60
// the DDR3 accepting the fill, 61 the fill's data beats, 62 of 58: a write
// to the line queued, 63 of 61: another line's fill tail (the scanline DMA
// wait is counter 34).  With VRAM in the SDRAM (vram_ddr3 not built, those
// strobes zero): 58 shadow loads, 59 AG restarts, 60-62 empty issue slots
// after shadow, other backend and decoder redirects, 63 with no words ready.
`ifdef VRAM_SDRAM
wire [5:0] vw = shadow;
`else
wire [5:0] vw = {vram_ev[11], vram_ev[7], vram_ev[6], vram_ev[5], vram_ev[3], vram_ev[2]};
`endif
reg  [W-1:0] cv [0:5];
generate for (g = 0; g < 6; g = g + 1) begin : g_cv
	initial cv[g] = {W{1'b0}};
	always @(posedge clk)
		if (clear) cv[g] <= '0;
		else if (!freeze && vw[g]) cv[g] <= cv[g] + 1'b1;
end endgenerate
wire [5:0] cv_k = rd_idx[5:0] - 6'd58;

generate if (SERIAL) begin : g_no_overlay
	assign {row1, row2, row3, row4} = '0;
end else begin : g_overlay
	reg ovf = 1'b0;
	wire [2:0] pg = (page > 3'd6) ? 3'd6 : page;
	wire [5:0] base = pg * 3'd6;
	always @(posedge clk)
		if (clear) ovf <= 1'b0;
		else if (|wrap) ovf <= 1'b1;
	assign row1 = {cnt[base], cnt[base + 6'd1]};
	assign row2 = {12'hC00, 1'b0, pg, 3'd0, freeze, 3'd0, ovf, 8'h00};
	assign row3 = {cnt[base + 6'd2], cnt[base + 6'd3]};
	assign row4 = {cnt[base + 6'd4], cnt[base + 6'd5]};
end endgenerate

// The exception recorder (2026-11-30, the FixFindFile crash): every
// exception the CPU takes other than A-line, TRAP #n, interrupts and trace
// (ap68040_backend dbg_xev), in a 64-row block RAM.  Rows 0-47 keep the
// first 48 since the CPU's reset, so the one that starts a cascade survives
// it (the ROM's own bus errors while it sizes memory and probes slots come
// first, seconds earlier); rows 48-63 are a ring of every later one.  A row:
// {time, vector/format/SR, fault address, PC} -- read as 64 + 4*row + k for
// k = 0 PC, 1 the fault address (the PC when the exception has none), 2
// {vector, format, 4'h0, the SR before}, 3 the time since reset in units of
// 256 clocks (10.24 us at 25 MHz).  320 is the number taken since reset,
// 321 {rows of the first 48 used, 8'h0, the ring's next row (48-63), 8'hA5}.
// The block RAM answers a clock after rd_idx: the DDR3 snapshot waits a clock
// for every read (MacLC475.sv).
reg  [31:0] xr_time = 32'd0;
reg   [7:0] xr_pre  = 8'd0;
reg  [31:0] xr_n    = 32'd0;
reg   [5:0] xr_first = 6'd0;          // rows used of 0-47
reg   [3:0] xr_ring  = 4'd0;          // next of 48-63
(* ramstyle = "M10K, no_rw_check" *) reg [127:0] xr_mem [0:63];
wire        xr_we  = xev[92];
wire  [5:0] xr_row = (xr_first < 6'd48) ? xr_first : {2'b11, xr_ring};
always @(posedge clk) begin
	{xr_time, xr_pre} <= xev_clr ? 40'd0 : {xr_time, xr_pre} + 40'd1;
	if (xev_clr) begin
		xr_n <= 32'd0; xr_first <= 6'd0; xr_ring <= 4'd0;
	end
	else if (xr_we) begin
		if (xr_n != 32'hFFFFFFFF) xr_n <= xr_n + 32'd1;
		if (xr_first < 6'd48) xr_first <= xr_first + 6'd1;
		else xr_ring <= xr_ring + 4'd1;
	end
end
always @(posedge clk)
	if (xr_we && !xev_clr)
		xr_mem[xr_row] <= {xr_time, xev[91:84], xev[83:80], 4'h0, xev[79:64], xev[31:0], xev[63:32]};
reg [127:0] xr_q = 128'd0;
reg   [1:0] xr_k = 2'd0;
wire  [8:0] xr_i = rd_idx - 9'd64;
always @(posedge clk) begin
	xr_q <= xr_mem[xr_i[7:2]];
	xr_k <= xr_i[1:0];
end
wire [31:0] xr_word = xr_q[32 * xr_k +: 32];

// 42-49 are not counters: the CPU's last F-line / illegal trap capture
wire [5:0] trap_k = rd_idx[5:0] - 6'd42;
wire [W-1:0] count = (rd_idx < N) ? cnt[rd_idx[5:0]] :
                     (rd_idx < 9'd58) ? cx[rd_idx[2:0] - 3'd2] : cv[cv_k[2:0]];
wire [31:0] value;
generate if (SERIAL) begin : g_serial
	// At most 128 increments per 64-clock sweep, even with dual retire.
	// Bit 7 therefore toggles at most once between visits.
	wire [63:0] phase;
	for (g = 0; g < N; g = g + 1) begin : g_cnt_phase
		assign phase[g] = cnt[g][7];
	end
	assign phase[49:42] = 8'd0;
	for (g = 0; g < 8; g = g + 1) begin : g_cx_phase
		assign phase[50+g] = cx[g][7];
	end
	for (g = 0; g < 6; g = g + 1) begin : g_cv_phase
		assign phase[58+g] = cv[g][7];
	end

	(* ramstyle = "M10K, no_rw_check" *) reg [24:0] upper [0:63];
	// During the first sweep only slots below the write pointer are valid.
	reg first = 1'b1;
	reg [5:0] scan = 6'd1, slot = 6'd0;
	reg [24:0] prev, sample;
	wire [24:0] old_hi = first ? 25'd0 : prev;
	wire [24:0] next_hi = old_hi + {24'd0, phase[slot] ^ old_hi[0]};
	wire [5:0] idx = rd_idx[5:0];
	reg collision;
	reg [24:0] bypass;
	always @(posedge clk) begin
		scan <= clear ? 6'd1 : scan + 1'b1;
		slot <= clear ? 6'd0 : scan;
		prev <= upper[scan];
		upper[slot] <= next_hi;
		if (clear) first <= 1'b1;
		else if (&slot) first <= 1'b0;
		sample <= upper[idx];
		collision <= idx == slot;
		bypass <= next_hi;
	end
	// The snapshot reader holds rd_idx for a clock, as for xr_mem.
	wire [24:0] hi = first && idx >= slot ? 25'd0 : collision ? bypass : sample;
	assign value = {hi + {24'd0, count[7] ^ hi[0]}, count[6:0]};
end else begin : g_parallel
	assign value = count;
end endgenerate

assign rd_data = (rd_idx == 9'd320) ? xr_n :
                 (rd_idx == 9'd321) ? {2'b00, xr_first, 8'h00, 4'b0011, xr_ring, 8'hA5} :
                 (rd_idx >= 9'd64)  ? xr_word :
                 (rd_idx >= 9'd42 && rd_idx < 9'd50) ? trap[trap_k[2:0] * 32 +: 32] : value;

endmodule
