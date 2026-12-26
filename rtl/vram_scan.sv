//============================================================================
//  vram_scan — DAFB scanout from VRAM held in SDRAM (VRAM_SDRAM builds).
//
//  The machine's VRAM lives in the SDRAM beside RAM (MacLC475.sv,
//  VRAM_SDR_TAG): CPU reads and writes take RAM's own path through
//  sdram_beat32, so a VRAM access costs what a RAM access costs.  The LC 475
//  Developer Note has MEMCjr provide "control and timing signals for the
//  ROM, RAM, and VRAM", all 80 ns DRAM; no document gives the cycle counts,
//  and the same path for both is the nearest thing to it.
//
//  This module is the other port.  A real LC 475's VRAM is dual-ported:
//  "a separate pixel data bus handles data transfers from the VRAM to the
//  Antelope IC", so the screen is read without the CPU's bus.  Here the line
//  the DAFB asks for (vid_line_req, 16 pixels into the line before it is
//  shown) is read from SDRAM through sdram_beat32's scanout port, 16 bytes
//  a request, streamed back to back within an SDRAM row, into a ping-pong
//  line buffer, which the DAFB reads on its
//  pixel clock exactly as it read vram_ddr3's (one clock of latency,
//  vid_col_word the longword from the line's start, vid_line_swap at the
//  end of each line).  A burst goes when the CPU leaves the SDRAM free, or
//  first when the line would otherwise not be in by its deadline (the line
//  period, measured between requests, less a margin).
//
//  A CPU write is not copied into a line already fetched: like a VRAM's
//  transfer cycle, which loads a whole row into the serial port at the
//  start of the line, the line shows what memory held when it was read.
//============================================================================

module vram_scan #(
	parameter [6:0] VRAM_TAG = 7'h3F,     // SDRAM byte address bits 26:20 of VRAM
	parameter       STICKY   = 1          // a late line stays urgent until it is in
)(
	input             clk_ram,
	input             reset_ram,           // clk_ram domain

	// DAFB (clk_vid)
	input             clk_vid,
	input             reset_vid,
	input       [9:0] vid_col_word,
	input             vid_line_req,
	input      [20:0] vid_line_addr,
	input      [11:0] vid_line_bytes,
	input             vid_line_swap,
	output     [31:0] vid_rdata,

	// sdram_beat32's scanout port (clk_ram)
	output            sc_req,
	output     [26:4] sc_addr,
	output            sc_urgent,
	input             sc_take,
	input             sc_wvalid,
	input       [1:0] sc_widx,
	input      [31:0] sc_wdata,
	input             sc_done
);

//----------------------------------------------------------------------------
// line buffer: two lines of 512 longwords (2 KB, a 16 bpp 832-pixel line)
//----------------------------------------------------------------------------
(* ramstyle = "M10K, no_rw_check" *) reg [31:0] lbuf [0:1023];

reg        lb_we = 1'b0;
reg  [9:0] lb_wa = 10'd0;
reg [31:0] lb_wd = 32'd0;
always @(posedge clk_ram) if (lb_we) lbuf[lb_wa] <= lb_wd;

reg        buf_display_vid = 1'b1;
wire       eff_buf_display = vid_line_swap ? ~buf_display_vid : buf_display_vid;
reg [31:0] vid_rdata_r = 32'd0;
always @(posedge clk_vid) vid_rdata_r <= lbuf[{eff_buf_display, vid_col_word[8:0]}];
assign vid_rdata = vid_rdata_r;

// requests and the buffer swap on clk_vid; the line's address and length
// are held from the request to the next one, a line later
reg        fetch_tog_vid = 1'b0;
reg [20:0] req_addr_vid  = 21'd0;
reg [11:0] req_bytes_vid = 12'd0;
always @(posedge clk_vid) begin
	if (reset_vid) begin
		buf_display_vid <= 1'b1;
		fetch_tog_vid   <= 1'b0;
	end
	else begin
		if (vid_line_swap) buf_display_vid <= ~buf_display_vid;
		if (vid_line_req) begin
			fetch_tog_vid <= ~fetch_tog_vid;
			req_addr_vid  <= vid_line_addr;
			req_bytes_vid <= vid_line_bytes;
		end
	end
end

//----------------------------------------------------------------------------
// clk_ram: the fetch.  clk_vid is another PLL's: the toggle and the buffer
// level cross through synchronizers, the held address and length are read
// after the toggle has (two clk_ram or more after they settled).
//----------------------------------------------------------------------------
reg [2:0] tog_s = 3'd0;
reg [1:0] disp_s = 2'b11;
always @(posedge clk_ram) begin
	tog_s  <= {tog_s[1:0], fetch_tog_vid};
	disp_s <= {disp_s[0], buf_display_vid};
end
wire new_line = tog_s[2] ^ tog_s[1];

reg         active   = 1'b0;
reg         held     = 1'b0;           // a request that came with a read in flight
reg         buf_w    = 1'b0;           // the buffer being filled
reg  [15:0] chunk0   = 16'd0;          // the first 16-byte chunk (VRAM bits 19:4)
reg   [1:0] off      = 2'd0;           // the line's first longword in that chunk
reg   [9:0] nwords   = 10'd0;          // longwords to store (at most 512)
reg   [8:0] nchunks  = 9'd0;
reg   [8:0] issued   = 9'd0;           // chunks asked for
reg   [8:0] landed   = 9'd0;           // chunks whose data is in
reg  [11:0] elapsed  = 12'd0;          // clk_ram since this line's request
reg  [11:0] since    = 12'd0;          // clk_ram since the last request
reg  [11:0] period   = 12'd2383;       // the last line period (640x480: 2383)

// running late: the chunks left, at 10 clk_ram each (8 streamed, a new
// row or a refresh now and then), and a margin no longer fit before the
// line is due (its swap comes about 60 clk_ram before the next request)
wire  [8:0] cleft    = nchunks - landed;
wire [13:0] finish_at = {2'd0, elapsed} + {2'd0, cleft, 3'd0} + {4'd0, cleft, 1'b0} + 14'd200;
// once late, the rest of the line streams through: a chunk at a time
// between CPU accesses costs nearly twice the SDRAM time of a stream
reg         late_r   = 1'b0;
assign sc_urgent = active && (late_r || (finish_at >= {2'd0, period}));
// the next chunk is always on offer: the bridge starts a read with it when
// it is free, or streams it behind the chunk in flight (only sc_addr's
// successor, so a new line never follows the old one's stream)
assign sc_req    = active && !held && (issued < nchunks);
assign sc_addr   = {VRAM_TAG, chunk0 + {7'd0, issued}};

// A new grant cannot complete at this edge. Keep the arbitration result
// out of the counter arithmetic even when an older chunk lands with it.
wire drained = !sc_take && (issued == landed + {8'd0, sc_done});

// where a longword of the chunk in flight goes in the line
wire [10:0] li   = {landed, sc_widx} - {9'd0, off};

task automatic start(input [20:0] a, input [11:0] bytes);
	reg [11:0] w;
	w        = bytes[11:2];
	active   <= (bytes != 12'd0);
	buf_w    <= ~disp_s[1];
	chunk0   <= a[19:4];
	off      <= a[3:2];
	nwords   <= (w > 12'd512) ? 10'd512 : w[9:0];
	nchunks  <= ({1'b0, w} + {11'd0, a[3:2]} + 13'd3) >> 2;
	issued   <= 9'd0;
	landed   <= 9'd0;
	elapsed  <= 12'd0;
	held     <= 1'b0;
	late_r   <= 1'b0;
endtask

always @(posedge clk_ram) begin
	lb_we <= 1'b0;
	if (reset_ram) begin
		active  <= 1'b0;
		held    <= 1'b0;
		late_r  <= 1'b0;
		issued  <= 9'd0;
		landed  <= 9'd0;
		since   <= 12'd0;
		period  <= 12'd2383;
	end
	else begin
		if (since != 12'hFFF) since <= since + 1'b1;
		if (elapsed != 12'hFFF) elapsed <= elapsed + 1'b1;

		if (sc_take) issued <= issued + 1'b1;
		if (STICKY && sc_urgent) late_r <= 1'b1;
		if (sc_wvalid && !li[10] && (li[9:0] < nwords)) begin
			lb_we <= 1'b1;
			lb_wa <= {buf_w, li[8:0]};
			lb_wd <= sc_wdata;
		end

		if (new_line) begin
			// (not the first after the vertical blank, which saturates)
			if (since > 12'd256 && since != 12'hFFF) period <= since;
			since <= 12'd0;
		end

		// a new line: at once if no read is in flight after this edge, else
		// when the last lands; the rest of a late line is dropped.  (While
		// held no chunk is asked for, so the landings that release it have
		// no take.)
		if (new_line) begin
			if (!drained) begin
				held <= 1'b1;
				// a chunk landing now still counts, or held never drains
				if (sc_done) landed <= landed + 1'b1;
			end
			else start(req_addr_vid, req_bytes_vid);
		end
		else if (sc_done) begin
			if (held && drained) start(req_addr_vid, req_bytes_vid);
			else begin
				landed <= landed + 1'b1;
				if (!held && landed + 1'b1 == nchunks) active <= 1'b0;
			end
		end
	end
end

endmodule
