//============================================================================
//  vram_rcache — a small read cache for VRAM in SDRAM (VRAM_SDRAM builds).
//
//  In VRAM_SDRAM builds the CPU's VRAM reads take RAM's path through
//  sdram_beat32, whose one retained 16-byte line every write throws away.
//  QuickDraw reads and writes the screen alternately (read a longword,
//  write it back, read the next), so nearly every VRAM read went to the
//  SDRAM: 7.1 clk_sys a longword on the board against vram_ddr3's 2.9
//  (capture of 2026-11-29).  vram_ddr3 held 128 bytes in four ways with
//  next-line prefetch; this does the same for the SDRAM.
//
//  Four 16-byte lines.  When the bridge launches a VRAM read beat
//  (rd_launch), a way is set aside for its line, and another for the line
//  after it if the bridge will stream that one too (rd_launch_pf).  Both
//  come in as memory was at the launch: the bridge launches a read only
//  with its write FIFO empty, and drains the FIFO only once both are in.
//  Every VRAM write from the launch on is merged into the way waiting for
//  its line and remembered byte by byte (wm), and those bytes are kept
//  over what the line brings.  Once a line is in, writes update it in
//  place.  So what is held is always what memory will hold once the FIFO
//  drains.  The machine reads it through lc475's fast port, one clock a
//  longword.
//============================================================================

module vram_rcache #(
	parameter [6:0] VRAM_TAG = 7'h3F      // SDRAM byte address bits 26:20 of VRAM
)(
	input              clk,
	input              reset,

	// the bridge (sdram_beat32's rd_launch_* / line_fill_o / pf_*)
	input              launch,
	input       [26:4] launch_tag,
	input              launch_pf,
	input              fill,
	input       [26:4] fill_tag,
	input      [127:0] fill_data,         // longword 0 in [127:96]
	input              pf,
	input              pf_ok,
	input       [26:4] pf_tag,
	input      [127:0] pf_data,

	// every VRAM write (a request held over several clocks merges the same
	// bytes each clock)
	input              wr,
	input       [19:2] wr_addr,
	input        [3:0] wr_be,             // be[3] = wdata[31:24], the lowest byte
	input       [31:0] wr_data,

	// lookup
	input       [19:2] rd_addr,
	output             hit,
	output      [31:0] rd_data,
	output             filled             // a line came in this clock (perf)
);

localparam integer W = 4;

reg         valid [0:W-1];
reg         busy  [0:W-1];                // waiting for its line
reg         kind  [0:W-1];                // 0: the read's own line, 1: the streamed one
reg  [19:4] tag   [0:W-1];
reg [127:0] data  [0:W-1];
reg  [15:0] wm    [0:W-1];                // bytes written while waiting (byte 0 = [127:120])
reg   [1:0] rr = 2'd0;

integer i;
initial for (i = 0; i < W; i = i + 1) begin
	valid[i] = 1'b0; busy[i] = 1'b0; kind[i] = 1'b0; tag[i] = 16'd0; data[i] = 128'd0; wm[i] = 16'd0;
end

wire        la   = launch && (launch_tag[26:20] == VRAM_TAG);
wire [19:4] la_t = launch_tag[19:4];
wire [19:4] pf_t = launch_tag[19:4] + 1'b1;
wire        f_ok = fill && (fill_tag[26:20] == VRAM_TAG);
wire        p_in = pf && (pf_tag[26:20] == VRAM_TAG);

// ways holding (or waiting for) the launched line and the one after it
reg [W-1:0] has_la, has_pf, free;
always @* for (i = 0; i < W; i = i + 1) begin
	has_la[i] = (valid[i] || busy[i]) && (tag[i] == la_t);
	has_pf[i] = (valid[i] || busy[i]) && (tag[i] == pf_t);
	free[i]   = !valid[i] && !busy[i];
end

// victims: a free way first, else round robin from rr, a waiting way last
function automatic [1:0] pick(input [W-1:0] fr, input [W-1:0] bz, input [W-1:0] excl, input [1:0] start);
	integer k;
	reg found;
	reg [1:0] w;
	begin
		pick = start; found = 0;
		for (k = 0; k < W; k = k + 1) begin
			w = start + k[1:0];
			if (!found && fr[w] && !excl[w]) begin pick = w; found = 1; end
		end
		for (k = 0; k < W; k = k + 1) begin
			w = start + k[1:0];
			if (!found && !bz[w] && !excl[w]) begin pick = w; found = 1; end
		end
		for (k = 0; k < W; k = k + 1) begin
			w = start + k[1:0];
			if (!found && !excl[w]) begin pick = w; found = 1; end
		end
	end
endfunction

reg [W-1:0] bz_v;
always @* for (i = 0; i < W; i = i + 1) bz_v[i] = busy[i];

wire       la_reuse = |has_la;
reg  [1:0] la_reuse_w;
always @* begin
	la_reuse_w = 2'd0;
	for (i = 0; i < W; i = i + 1) if (has_la[i]) la_reuse_w = i[1:0];
end
wire [1:0] v_la  = la_reuse ? la_reuse_w : pick(free, bz_v, 4'd0, rr);
wire       pf_al = la && launch_pf && !(|has_pf);
wire [1:0] v_pf  = pick(free, bz_v, 4'd1 << v_la, rr + 2'd1);

function automatic [127:0] keep(input [127:0] old, input [127:0] nw, input [15:0] m);
	integer b;
	begin
		for (b = 0; b < 16; b = b + 1)
			keep[127 - 8 * b -: 8] = m[15 - b] ? old[127 - 8 * b -: 8] : nw[127 - 8 * b -: 8];
	end
endfunction

always @(posedge clk) begin
	if (reset) begin
		for (i = 0; i < W; i = i + 1) begin valid[i] <= 1'b0; busy[i] <= 1'b0; end
		rr <= 2'd0;
	end
	else begin
		for (i = 0; i < W; i = i + 1) begin : way
			reg          v, b, k;
			reg  [19:4]  t;
			reg [127:0]  d;
			reg  [15:0]  m;
			v = valid[i]; b = busy[i]; k = kind[i]; t = tag[i]; d = data[i]; m = wm[i];
			// a line coming in for this way
			if (b && !k && f_ok && t == fill_tag[19:4]) begin
				d = keep(d, fill_data, m); v = 1'b1; b = 1'b0;
			end
			if (b && k && p_in && t == pf_tag[19:4]) begin
				if (pf_ok) begin d = keep(d, pf_data, m); v = 1'b1; end
				b = 1'b0;
			end
			// set aside for a launched read
			if (la && v_la == i[1:0]) begin
				v = 1'b0; b = 1'b1; k = 1'b0; t = la_t; m = 16'd0;
			end
			else if (pf_al && v_pf == i[1:0]) begin
				v = 1'b0; b = 1'b1; k = 1'b1; t = pf_t; m = 16'd0;
			end
			// a write: into the line, and remembered while waiting
			if (wr && (v || b) && t == wr_addr[19:4]) begin
				if (wr_be[3]) d[127 - 32 * wr_addr[3:2] -: 8]      = wr_data[31:24];
				if (wr_be[2]) d[127 - 32 * wr_addr[3:2] - 8 -: 8]  = wr_data[23:16];
				if (wr_be[1]) d[127 - 32 * wr_addr[3:2] - 16 -: 8] = wr_data[15:8];
				if (wr_be[0]) d[127 - 32 * wr_addr[3:2] - 24 -: 8] = wr_data[7:0];
				if (b) m[15 - 4 * wr_addr[3:2] -: 4] = m[15 - 4 * wr_addr[3:2] -: 4] | wr_be;
			end
			valid[i] <= v; busy[i] <= b; kind[i] <= k; tag[i] <= t; data[i] <= d; wm[i] <= m;
		end
		if (la && !la_reuse) rr <= v_la + 2'd1;
	end
end

reg [W-1:0] h;
always @* for (i = 0; i < W; i = i + 1) h[i] = valid[i] && (tag[i] == rd_addr[19:4]);
assign hit = |h;

reg [127:0] hl;
always @* begin
	hl = 128'd0;
	for (i = 0; i < W; i = i + 1) if (h[i]) hl = hl | data[i];
end
assign rd_data = hl[127 - 32 * rd_addr[3:2] -: 32];
assign filled  = f_ok || (p_in && pf_ok);

endmodule
