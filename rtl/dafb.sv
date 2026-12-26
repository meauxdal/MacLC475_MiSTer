//============================================================================
//  dafb — DAFB II video as integrated in djMEMC (MAME dafb.cpp DAFB_MEMC,
//  version 3), Quadra 800 flavor.
//
//  Register blocks at $F9800000 (32-bit registers, low 12 bits live):
//    +$000 DAFB:   fb base ($00 bits 20:9, $04 bits 8:5), stride ($08, in
//          longwords), timing ctrl ($0C), config ($10), monitor sense
//          ($1C — the selected monitor's code, see mon_sel), test/version
//          ($2C = version 3 << 9)
//    +$100 Swatch: mode ($00), int enable ($04 bit0 VBL), int status
//          ($08), VBL clear ($14, read or write; $0C cursor), H/V CRTC
//          params ($24-$64, stored, not interpreted — the scanout frame is
//          fixed by the monitor select, see below)
//    +$200 RAMDAC (AC842a): palette address ($00), palette data ($10,
//          R,G,B write cycle), pixel bus control ($20 — bits 4:2 select
//          1/2/4/8/24 bpp)
//    +$300 clockgen (DP8534): writes stored, reads 0; the sim scanout
//          does not model the PLL
//
//  Scanout: a fixed frame per monitor (mon_sel: 640x480, 512x384, 832x624
//  or 1152x870 active), one pixel per clk_vid, 1/2/4/8 bpp through the
//  CLUT and 16/24 bpp direct, from the DDR3 scanline cache (vram_ddr3.sv)
//  a line at a time.  VBL raises int_status bit 0 (when enabled) at the
//  start of the blank; the irq output is simply |int_status (MAME
//  recalc_ints).
//============================================================================

module dafb
(
	input         clk,
	input         nreset,
	input         ce,

	// Scanout clock. The register file, the CLUT writes and the VBL status
	// bit stay on clk (the machine's 33 MHz); everything from hcnt/vcnt down
	// runs on clk_vid, which is the real 25.175 MHz dot clock so the core
	// presents a standard VGA 640x480 @ 59.94 Hz mode. See rtl/pll_video.v
	// for why that matters to the HDMI scaler, and MacLC's maclc_v8_video.sv
	// for the same arrangement -- config 2FF-synced in, VBL toggled back.
	input         clk_vid,
	input         nreset_vid,
	// Monitor on the DA-15.  Quasi-static: the platform latches it under
	// reset, because a real Quadra samples the sense lines only in the ROM's
	// boot probe and QuickDraw lays out for the boot geometry.  It picks
	// both the sense-register answer and the scanout timing (clk_vid is
	// retargeted to the matching dot clock by MacLC475.sv):
	//   0  13" RGB    640x480   sense code 6
	//   1  12" RGB    512x384   sense code 2
	//   2  16" RGB    832x624   extended sense 0x2D (sense 0 and 2 tied)
	//   3  21" RGB   1152x870   sense code 0
	//   4  NTSC      640x480i  sense code 4
	input   [2:0] mon_sel,
	input         diagnostic,
	input  [63:0] diagnostic_status,
	input  [31:0] diagnostic_platform,
	input  [63:0] diagnostic_test_status,
	input  [63:0] diagnostic_error_status,

	// register beat slave ($F9800000 block, addr = offset bits [9:2])
	input         sel,
	input         write,
	input   [9:2] addr,
	input  [31:0] wdata,
	output reg [31:0] rdata,
	output reg    ack,

	output        vbl_irq,

	// video: VRAM word fetch (registered externally, 1-cycle latency)
	output [21:2] vid_addr,
	input  [31:0] vid_rdata,
	// the programmed row pitch, so the platform's VRAM mapper can compact
	// away the never-visible tail of each row (see MacLC475.sv)
	output [13:0] vid_stride,

	// DDR3 Scanline DMA handshake & Ping-Pong cache interface
	output reg  [9:0] vid_col_word,
	output reg        vid_line_req,
	output reg [20:0] vid_line_addr,
	output reg        vid_line_swap,
	// the line's visible bytes (H_ACT at the current depth, at most 2 KB),
	// registered with vid_line_addr: what the SDRAM scanout fetches
	output reg [11:0] vid_line_bytes,

	output  [7:0] vga_r,
	output  [7:0] vga_g,
	output  [7:0] vga_b,
	output reg    vga_hs,
	output reg    vga_vs,
	output reg    vga_f1,
	output        vga_hb,
	output        vga_vb,
	output        ce_pixel
);

//----------------------------------------------------------------------------
// registers
//----------------------------------------------------------------------------
reg [20:0] fb_base;
reg [13:0] stride;               // bytes
reg  [2:0] sense_drive;          // last value written to the sense register
reg [11:0] timing_ctrl, config_r, swatch_mode, test_r, swatch_test;
assign vid_stride = (mon_sel == 3'd4 && config_r[2]) ? (stride >> 1) : stride;
reg [11:0] hparam [0:9];
reg [11:0] vparam [0:6];
// MAME's DAFB has VBL on status bit 0 (clear at +$114); QEMU's macfb has
// it on bit 2 (clear at +$10C, irq masked by +$104).  The ROM boots on
// both, so serve both conventions: VBL raises bits {2,0} as enabled,
// either clear address drops them, irq = |(status & enable).
reg  [2:0] int_en;
reg  [2:0] int_status;
reg [11:0] cursor_line, anim_line;

reg  [7:0] pal_addr;
reg  [1:0] pal_idx;
// The CLUT is a true dual-port, dual-clock RAM per plane: port A (clk) is
// the RAMDAC write and its readback, port B (clk_vid) is the scan-out.  As
// three plain arrays with a second read port on clk, synthesis kept the M10K
// for the scan-out and rebuilt the readback from logic — 6.7k LUTs and 3.5k
// registers for this module.  With explicit ports it is three M10Ks.
wire [7:0] pal_q_r, pal_q_g, pal_q_b;     // port A readback of pal_addr
wire [7:0] clut_r, clut_g, clut_b;        // port B scan-out
wire [7:0] clut_idx;
wire [5:0] rsel = addr[7:2];
wire [1:0] blk = addr[9:8];
reg        pal_rd_pend;                   // readback: one cycle for the RAM
// RAMDAC data register ($200+$10): the write lands in the access cycle, at
// the address the RAMDAC currently points at (it auto-increments after B).
wire       pal_acc  = sel && !ack && (blk == 2'd2) && (rsel == 6'h04);
wire       pal_rd   = pal_acc && !write;
wire       pal_wr   = pal_acc &&  write && ce;
wire       pal_we_r = pal_wr && (pal_idx == 2'd0);
wire       pal_we_g = pal_wr && (pal_idx == 2'd1);
wire       pal_we_b = pal_wr && (pal_idx == 2'd2);
dafb_clut clut_r_i (.clka(clk), .aa(pal_addr), .da(wdata[7:0]), .wea(pal_we_r), .qa(pal_q_r),
                    .clkb(clk_vid), .ab(clut_idx), .qb(clut_r));
dafb_clut clut_g_i (.clka(clk), .aa(pal_addr), .da(wdata[7:0]), .wea(pal_we_g), .qa(pal_q_g),
                    .clkb(clk_vid), .ab(clut_idx), .qb(clut_g));
dafb_clut clut_b_i (.clka(clk), .aa(pal_addr), .da(wdata[7:0]), .wea(pal_we_b), .qa(pal_q_b),
                    .clkb(clk_vid), .ab(clut_idx), .qb(clut_b));
reg  [7:0] pbctrl;
// Antelope PCBR1 is selected through the palette address and PCBR0.
reg  [7:0] pcbr1;
wire pcbr1_sel = (pal_addr == 8'd1) && (pbctrl[2:1] == 2'b11);
reg  [2:0] mode;                 // 0=1bpp 1=2bpp 2=4bpp 3=8bpp 4=24bpp 5=16bpp

assign vbl_irq = |(int_status & int_en);

// pulsed in the clk domain one clk_vid VBL later; see the CDC below
wire vbl_start;

// Monitor sense ($1C).  A bit reads 1 for a sense line that is LOW.  A
// standard monitor grounds a fixed pattern of the three lines (its code is
// the lines left high: 6 = 13" grounds sense 0 only), so the register reads
// ~code plus whatever the DAFB itself holds low.  An extended-sense monitor
// leaves all three open (code 7) and ties two of them through diodes, so a
// line the ROM drives low pulls its partner low as well; the ROM drives each
// line in turn and reads the other two (Apple TN HW30, and QEMU's
// macfb_sense_read is the same model).  The 16" RGB ties sense 0 to sense 2,
// which reads as Apple's extended code 0x2D (10 11 01).
wire [2:0] sense_low  = ~sense_drive;                     // lines driven low
wire [2:0] sense_code = (mon_sel == 3'd1) ? 3'd2 :
                        (mon_sel == 3'd2) ? 3'd7 :
                        (mon_sel == 3'd3) ? 3'd0 :
                        (mon_sel == 3'd4) ? 3'd4 : 3'd6;
wire [2:0] sense_tied = ((mon_sel == 3'd2) && (sense_low[0] | sense_low[2])) ? 3'b101 : 3'b000;
wire [2:0] sense_rd   = ~sense_code | sense_low | sense_tied;

always @(posedge clk) begin
	if (!nreset) begin
		ack <= 0; rdata <= 0;
		fb_base <= 0; stride <= 14'd1024; sense_drive <= 3'b111;
		timing_ctrl <= 0; config_r <= 0; swatch_mode <= 12'd1;
		test_r <= 0; swatch_test <= 0;
		int_en <= 0; int_status <= 0;
		cursor_line <= 0; anim_line <= 0;
		pal_addr <= 0; pal_idx <= 0; pbctrl <= 0; mode <= 3'd0;
		pcbr1 <= 8'h02;
		pal_rd_pend <= 0;
	end
	else if (ce) begin
		ack <= 0;

		// VBL: status rises at the blank unconditionally (QEMU macfb — the
		// ROM polls INTR_STAT with the mask off); the irq output is masked
		if (vbl_start) begin
			int_status[0] <= 1'b1;
			int_status[2] <= 1'b1;
		end

		// RAMDAC data readback: cycle 1 lets the RAM present pal_addr, cycle
		// 2 returns it.  Every other access still completes in one cycle.
		if (pal_rd && !pal_rd_pend) begin
			pal_rd_pend <= 1;
		end
		else if (sel && !ack) begin
			ack   <= 1;
			rdata <= 32'h0;
			pal_rd_pend <= 0;
			case (blk)
			2'd0: begin                                   // DAFB
				if (write) begin
`ifdef VERILATOR
					// bring-up tap: what the ROM/driver actually programs.
					// The 308 KB VRAM only covers 480 rows if stride <= 640.
					if (rsel <= 6'h04)
						$display("[DAFB] reg %02h <= %03h  (fb_base=%06h stride=%0d mode=%0d)",
						         {rsel, 2'b00}, wdata[11:0], fb_base, stride, mode);
`endif
					case (rsel)
					6'h00: fb_base[20:9] <= wdata[11:0];
					6'h01: fb_base[8:5]  <= wdata[3:0];
					6'h02: stride        <= {wdata[11:0], 2'b00};
					6'h03: timing_ctrl   <= wdata[11:0];
					6'h04: config_r      <= wdata[11:0];
					6'h07: sense_drive   <= wdata[2:0];
					6'h0B: test_r        <= wdata[11:0];
					default: ;                            // SCSI ctl etc
					endcase
				end
				else begin
					case (rsel)
					6'h00: rdata <= {20'd0, fb_base[20:9]};
					6'h01: rdata <= {28'd0, fb_base[8:5]};
					6'h02: rdata <= {20'd0, stride[13:2]};
					6'h03: rdata <= {20'd0, timing_ctrl};
					6'h04: rdata <= {20'd0, config_r};
					6'h07: rdata <= {29'd0, sense_rd};
					6'h0B: rdata <= {20'd0, 3'd3, test_r[8:0]};  // DAFB version 3
					default: ;
					endcase
				end
			end
			2'd1: begin                                   // Swatch
				if (write) begin
					case (rsel)
					6'h00: swatch_mode <= wdata[11:0];
					6'h01: begin
						int_en <= wdata[2:0];
						if (!wdata[0]) int_status[0] <= 0;
						if (!wdata[2]) int_status[2] <= 0;
					end
					6'h03: int_status <= 0;               // clear (macfb $10C)
					6'h05: int_status <= 0;               // clear (DAFB $114)
					6'h06: cursor_line <= wdata[11:0];
					6'h07: anim_line   <= wdata[11:0];
					6'h08: swatch_test <= wdata[11:0];
					default: begin
						if (rsel >= 6'h09 && rsel <= 6'h12)
							hparam[rsel - 6'h09] <= wdata[11:0];
						if (rsel >= 6'h13 && rsel <= 6'h19)
							vparam[rsel - 6'h13] <= wdata[11:0];
					end
					endcase
				end
				else begin
					case (rsel)
					6'h02: rdata <= {29'd0, int_status};
					6'h03: begin rdata <= 0; int_status <= 0; end
					6'h05: begin rdata <= 0; int_status <= 0; end
					6'h08: rdata <= {20'd0, swatch_test};
					default: begin
						if (rsel >= 6'h09 && rsel <= 6'h12)
							rdata <= {20'd0, hparam[rsel - 6'h09]};
						if (rsel >= 6'h13 && rsel <= 6'h19)
							rdata <= {20'd0, vparam[rsel - 6'h13]};
					end
					endcase
				end
			end
			2'd2: begin                                   // RAMDAC (AC842a)
				if (write) begin
					case (rsel)
					6'h00: begin pal_addr <= wdata[7:0]; pal_idx <= 0; end
					6'h04: begin
						// the plane write itself is pal_we_* above
						if (pal_idx == 2'd2) begin
							pal_idx  <= 0;
							pal_addr <= pal_addr + 1'b1;
						end
						else pal_idx <= pal_idx + 1'b1;
					end
					6'h08: begin
						if (pcbr1_sel) pcbr1 <= {wdata[7:4], 4'h2};
						else begin
						pbctrl <= wdata[7:0];
						// 16 bpp: the lean Q800 donor's AC842a rule (PCBR1 bits 7:6
						// set, then PCBR0 bits 2:1). Unverified on Antelope.
						if ((pcbr1[7:6] == 2'b11) && (wdata[2:1] == 2'b11))
							mode <= 3'd5;                    // 16 bpp DirectColor x555
						else
						case (wdata[4:2])
						3'b000: mode <= 3'd0;             // 1bpp
						3'b010: mode <= 3'd1;             // 2bpp
						3'b100: mode <= 3'd2;             // 4bpp
						3'b110: mode <= 3'd3;             // 8bpp
							3'b111: mode <= 3'd4;            // unsupported 24bpp
							default: ;                       // control-register access
						endcase
						end
					end
					default: ;
					endcase
				end
				else begin
					case (rsel)
					6'h00: begin rdata <= {24'd0, pal_addr}; pal_idx <= 0; end
					6'h04: begin
						rdata <= {24'd0, (pal_idx == 2'd0) ? pal_q_r :
						                 (pal_idx == 2'd1) ? pal_q_g :
						                                     pal_q_b};
						pal_idx <= (pal_idx == 2'd2) ? 2'd0 : pal_idx + 1'b1;
					end
					6'h08: rdata <= {24'd0, pcbr1_sel ? pcbr1 : pbctrl};
					default: ;
					endcase
				end
			end
			default: ;                                    // clockgen: inert
			endcase
		end
	end
end

//----------------------------------------------------------------------------
// clk -> clk_vid config crossing.  fb_base/stride/mode are quasi-static: the
// guest programs them once per mode set and then redraws the whole screen, so
// a 2FF sync per bit is enough and the worst case on a change is one torn
// frame.  MacLC does exactly this (maclc_v8_video.sv *_meta stages); the meta
// stages are false-pathed in MacLC475.sdc.
//----------------------------------------------------------------------------
reg [20:0] fb_base_meta, fb_base_v;
reg [13:0] stride_meta,  stride_v;
reg  [2:0] mode_meta,    mode_v;
reg  [2:0] mon_meta,     mon_v;
reg        interlace_meta, interlace_v;
always @(posedge clk_vid) begin
	fb_base_meta <= fb_base; fb_base_v <= fb_base_meta;
	stride_meta  <= stride;  stride_v  <= stride_meta;
	mode_meta    <= mode;    mode_v    <= mode_meta;
	mon_meta     <= mon_sel; mon_v     <= mon_meta;
	interlace_meta <= config_r[2]; interlace_v <= interlace_meta;
end

//----------------------------------------------------------------------------
// scanout: one pixel per clk_vid.  The platform swaps the dot clock with the
// monitor (rtl/pll_video.v), so the counters simply follow mon_v; a change
// holds the scanout in reset anyway (pix_quiet).  Every frame is shaped for
// ~60 Hz, which is what the HDMI scaler and Main's vsync_adjust want, rather
// than for the real monitors' 66.7 / 74.6 / 75 Hz (the 13" was already VGA
// timing for that reason):
//   13" RGB   640x480 in  800x525 at 25.175 MHz -> 59.94 Hz (VGA)
//   12" RGB   512x384 in  640x407 at 15.664 MHz -> 60.14 Hz (real 15.6672
//             MHz; sync 528-576 / 385-388 as MacLC's 12" table, MAME's
//             512-active shape)
//   16" RGB   832x624 in 1152x784 at 54.223 MHz -> 60.04 Hz (real: 1152x667
//             at 57.2832 MHz, 74.55 Hz)
//   21" RGB  1152x870 in 1296x906 at 70.490 MHz -> 60.03 Hz (real: 1456x915
//             at 100 MHz, 75.06 Hz)
// The sync pulse sits H_FP after the active area and lasts H_SYNC (same
// vertically); the scaler only needs it inside the blank.
//----------------------------------------------------------------------------
wire ntsc = mon_v == 3'd4;
wire [10:0] H_ACT  = (mon_v == 3'd1) ? 11'd512 : (mon_v == 3'd2) ? 11'd832  : (mon_v == 3'd3) ? 11'd1152 : 11'd640;
wire [10:0] H_FP   = (mon_v == 3'd1) ? 11'd16  : (mon_v == 3'd2) ? 11'd32   : (mon_v == 3'd3) ? 11'd32   : ntsc ? 11'd24  : 11'd16;
wire [10:0] H_SYNC = (mon_v == 3'd1) ? 11'd48  : (mon_v == 3'd2) ? 11'd64   : ntsc ? 11'd58  : 11'd96;
wire [10:0] H_TOT  = (mon_v == 3'd1) ? 11'd640 : (mon_v == 3'd2) ? 11'd1152 : (mon_v == 3'd3) ? 11'd1296 : ntsc ? 11'd786 : 11'd800;
wire [10:0] V_ACT  = (mon_v == 3'd1) ? 11'd384 : (mon_v == 3'd2) ? 11'd624  : (mon_v == 3'd3) ? 11'd870  : 11'd480;
wire [10:0] V_FP   = (mon_v == 3'd1) ? 11'd1   : (mon_v == 3'd2 || mon_v == 3'd3) ? 11'd3 : 11'd10;
wire [10:0] V_SYNC = (mon_v >= 3'd1 && mon_v <= 3'd3) ? 11'd3 : 11'd2;
wire [10:0] V_TOT  = (mon_v == 3'd1) ? 11'd407 : (mon_v == 3'd2) ? 11'd784  : (mon_v == 3'd3) ? 11'd906  : 11'd525;

reg [10:0] hcnt;
reg [10:0] vcnt;

wire hactive = (hcnt < H_ACT);
// HS remains continuous. The second VS pulse starts half a line later.
wire half_line = hcnt >= 11'd393;
wire ntsc_odd_rows = (vcnt >= 11'd243) && (vcnt < 11'd505 || (vcnt == 11'd505 && !half_line));
wire ntsc_vsync = (vcnt >= 11'd243 && vcnt < 11'd246) ||
                  (vcnt == 11'd505 && half_line) ||
                  (vcnt > 11'd505 && vcnt < 11'd508) ||
                  (vcnt == 11'd508 && !half_line);
wire vactive = ntsc ? (vcnt < 11'd240 || (vcnt >= 11'd263 && vcnt < 11'd503))
                     : (vcnt < V_ACT);
wire last_active_line = ntsc ? (vcnt == 11'd239 || vcnt == 11'd502)
                              : (vcnt == V_ACT-1);
assign ce_pixel = 1'b1;
wire vbl_start_v = nreset_vid && (ntsc ?
                   ((vcnt == 11'd240 && hcnt == 11'd393) || (vcnt == 11'd503 && hcnt == 0)) :
                   (vcnt == V_ACT && hcnt == 0));

// VBL back the other way: toggle in the scanout domain, 2FF into clk, edge
// detect there. A level would be one clk_vid cycle wide (40 ns) against a
// 30 ns clk and could be missed or double-counted.
reg vbl_tog = 1'b0;
always @(posedge clk_vid) if (vbl_start_v) vbl_tog <= ~vbl_tog;

reg vbl_meta, vbl_s, vbl_s_d;
always @(posedge clk) begin
	vbl_meta <= vbl_tog;
	vbl_s    <= vbl_meta;
	vbl_s_d  <= vbl_s;
end
assign vbl_start = vbl_s ^ vbl_s_d;

// pixels per 32-bit word by depth: 32/16/8/4/2/1 for 1/2/4/8/16/24bpp
wire [5:0] pix_per_word = (mode_v == 3'd0) ? 6'd32 :
                          (mode_v == 3'd1) ? 6'd16 :
                          (mode_v == 3'd2) ? 6'd8  :
                          (mode_v == 3'd3) ? 6'd4  :
                          (mode_v == 3'd5) ? 6'd2  : 6'd1;

// Fetch pipeline: a trigger at cycle T presents vid_addr during T+1, the
// platform registers the VRAM read at the T+1 edge, and fetch_word
// captures it at the T+2 edge.  16 bpp refills every 2 pixels, so the word
// is also taken straight from vid_rdata during T+2, in the clock it lands;
// the other depths refill every 4 pixels or more and find it in fetch_word,
// as does pixel 0 after the line prime at hcnt==H_TOT-3.
reg [31:0] shreg;
reg  [5:0] shcnt;
reg [21:0] fetch_addr;            // byte address in VRAM space
reg [31:0] fetch_word;
reg  [1:0] fpipe;

assign vid_addr = fetch_addr[21:2];

// current word: the freshly fetched one on a refill boundary
wire [31:0] fetched = fpipe[1] ? vid_rdata : fetch_word;
wire [31:0] cur = (shcnt == 0) ? fetched : shreg;
assign clut_idx = (mode_v == 3'd3) ? cur[31:24] :
                  (mode_v == 3'd0) ? {7'd0, cur[31]} :
                  (mode_v == 3'd1) ? {6'd0, cur[31:30]} :
                                     {4'd0, cur[31:28]};

// Direct color unpack:
// 16 bpp: x555 RGB
wire [7:0] dir16_r = {cur[30:26], cur[30:28]};
wire [7:0] dir16_g = {cur[25:21], cur[25:23]};
wire [7:0] dir16_b = {cur[20:16], cur[20:18]};

// 24/32 bpp: 888 RGB
wire [7:0] true_r  = cur[23:16];
wire [7:0] true_g  = cur[15:8];
wire [7:0] true_b  = cur[7:0];

// Direct color skips the CLUT, so it needs a register of its own to stay
// level with the CLUT's read, act_q and the blanks.
reg [23:0] direct_rgb;
always @(posedge clk_vid)
	direct_rgb <= (mode_v == 3'd5) ? {dir16_r, dir16_g, dir16_b} :
	                                 {true_r, true_g, true_b};

reg       act_q;                  // active-video, aligned with the CLUT read
reg [63:0] diagnostic_latch = 0, diagnostic_meta, diagnostic_v;
reg [31:0] platform_latch = 0, platform_meta, platform_v;
reg [63:0] test_latch = 0, test_meta, test_v;
reg [63:0] error_latch = 0, error_meta, error_v;
reg [4:0] diagnostic_frames = 0;
reg diagnostic_meta_en, diagnostic_v_en;
always @(posedge clk) begin
	if (vbl_start) begin
		diagnostic_frames <= diagnostic_frames + 1'b1;
		if (diagnostic_frames == 0) begin
			diagnostic_latch <= diagnostic_status;
			platform_latch <= diagnostic_platform;
			test_latch <= diagnostic_test_status;
			error_latch <= diagnostic_error_status;
		end
	end
end
always @(posedge clk_vid) begin
	diagnostic_meta <= diagnostic_latch;
	diagnostic_v <= diagnostic_meta;
	platform_meta <= platform_latch;
	platform_v <= platform_meta;
	test_meta <= test_latch;
	test_v <= test_meta;
	error_meta <= error_latch;
	error_v <= error_meta;
	diagnostic_meta_en <= diagnostic;
	diagnostic_v_en <= diagnostic_meta_en;
end

function [14:0] hex_glyph(input [3:0] digit);
	case (digit)
		0: hex_glyph = 15'b111_101_101_101_111;
		1: hex_glyph = 15'b010_110_010_010_111;
		2: hex_glyph = 15'b111_001_111_100_111;
		3: hex_glyph = 15'b111_001_111_001_111;
		4: hex_glyph = 15'b101_101_111_001_001;
		5: hex_glyph = 15'b111_100_111_001_111;
		6: hex_glyph = 15'b111_100_111_101_111;
		7: hex_glyph = 15'b111_001_010_010_010;
		8: hex_glyph = 15'b111_101_111_101_111;
		9: hex_glyph = 15'b111_101_111_001_111;
		10: hex_glyph = 15'b111_101_111_101_101;
		11: hex_glyph = 15'b110_101_110_101_110;
		12: hex_glyph = 15'b111_100_100_100_111;
		13: hex_glyph = 15'b110_101_101_101_110;
		14: hex_glyph = 15'b111_100_111_100_111;
		15: hex_glyph = 15'b111_100_111_100_100;
	endcase
endfunction

wire [10:0] diagnostic_x = hcnt - 11'd32;
wire diagnostic_error_row = vcnt >= 128;
wire diagnostic_test_row = vcnt >= 96 && !diagnostic_error_row;
wire diagnostic_platform_row = vcnt >= 64 && !diagnostic_test_row && !diagnostic_error_row;
wire [10:0] diagnostic_y = vcnt - (diagnostic_error_row ? 11'd128 : diagnostic_test_row ? 11'd96 :
                                                diagnostic_platform_row ? 11'd64 : 11'd32);
wire [3:0] diagnostic_digit = diagnostic_error_row ?
                             error_v[63 - diagnostic_x[7:4]*4 -: 4] : diagnostic_test_row ?
                             test_v[63 - diagnostic_x[7:4]*4 -: 4] : diagnostic_platform_row ?
                             platform_v[31 - diagnostic_x[6:4]*4 -: 4] :
                             diagnostic_v[63 - diagnostic_x[7:4]*4 -: 4];
wire [14:0] diagnostic_glyph = hex_glyph(diagnostic_digit);
wire diagnostic_text = hcnt >= 32 &&
                       (diagnostic_error_row ? (hcnt < 288 && vcnt < 148) :
                        diagnostic_test_row ? (hcnt < 288 && vcnt < 116) :
                        diagnostic_platform_row ? (hcnt < 160 && vcnt < 84) :
                                                  (hcnt < 288 && vcnt >= 32 && vcnt < 52)) &&
                       diagnostic_x[3:2] < 3 &&
                       diagnostic_glyph[14 - diagnostic_y[4:2]*3 - diagnostic_x[3:2]];
reg [23:0] diagnostic_rgb;
always @(posedge clk_vid) begin
	if (vcnt < 160) diagnostic_rgb <= diagnostic_text ? 24'hFFFFFF : 24'h202020;
	else diagnostic_rgb <= {{8{hcnt[7]}}, {8{hcnt[6]}}, {8{hcnt[5]}}};
end
reg       hb_r, vb_r;
assign vga_r = !act_q ? 8'd0 : diagnostic_v_en ? diagnostic_rgb[23:16] :
               (mode_v == 3'd4 || mode_v == 3'd5) ? direct_rgb[23:16] : clut_r;

assign vga_g = !act_q ? 8'd0 : diagnostic_v_en ? diagnostic_rgb[15:8] :
               (mode_v == 3'd4 || mode_v == 3'd5) ? direct_rgb[15:8] : clut_g;

assign vga_b = !act_q ? 8'd0 : diagnostic_v_en ? diagnostic_rgb[7:0] :
               (mode_v == 3'd4 || mode_v == 3'd5) ? direct_rgb[7:0] : clut_b;

assign vga_hb = hb_r;
assign vga_vb = vb_r;

// Swatch stride is the distance between lines in one field. The odd
// field starts one framebuffer row (half the programmed stride) later.
reg [21:0] line_base_next;
wire [21:0] field_offset = interlace_v ? {9'd0, stride_v[13:1]} : 22'd0;
wire first_even_next = (vcnt == V_TOT-1);
wire first_odd_next = ntsc && (vcnt == 11'd262);
wire fetch_line_next = first_even_next || first_odd_next || (vactive && !last_active_line);
wire [21:0] next_offset = first_even_next ? 22'd0 : first_odd_next ? field_offset : line_base_next;
wire [21:0] next_line_addr = {1'b0, fb_base_v} + next_offset;

// the visible bytes of a line at the current depth (24 bpp: four a pixel)
wire [12:0] line_bytes_full = (mode_v == 3'd0) ? {5'd0, H_ACT[10:3]} :
                              (mode_v == 3'd1) ? {4'd0, H_ACT[10:2]} :
                              (mode_v == 3'd2) ? {3'd0, H_ACT[10:1]} :
                              (mode_v == 3'd3) ? {2'd0, H_ACT} :
                              (mode_v == 3'd5) ? {1'b0, H_ACT, 1'b0} :
                                                 {H_ACT, 2'b00};

always @(posedge clk_vid) begin
	if (!nreset_vid) begin
		hcnt <= 0; vcnt <= 0;
		vga_hs <= 1; vga_vs <= 1; vga_f1 <= 0;
		hb_r <= 1; vb_r <= 1;
		shreg <= 0; shcnt <= 0;
		fetch_addr <= 0; fetch_word <= 0; fpipe <= 0;
		act_q <= 0;
		line_base_next <= 0;
		vid_col_word <= 10'd0;
		vid_line_req <= 1'b0;
		vid_line_addr <= 21'd0;
		vid_line_swap <= 1'b0;
		vid_line_bytes <= 12'd0;
	end
	else begin
		vid_line_req  <= 1'b0;
		vid_line_swap <= 1'b0;

		if (hcnt == H_TOT-1) begin
			hcnt <= 0;
			vcnt <= (vcnt == V_TOT-1) ? 11'd0 : vcnt + 1'b1;
		end
		else hcnt <= hcnt + 1'b1;

		// Scanline prefetch trigger to the DDR3 DMA, 16 pixels into the line:
		// the buffer swap at H_TOT-3 and this request cross into clk_sys
		// through separate synchronizers, and at 70 MHz three pixels would be
		// under two clk_sys cycles between them
		if (hcnt == 11'd16) begin
			if (fetch_line_next) begin
				vid_line_addr <= next_line_addr[20:0];
				vid_line_req  <= 1'b1;
			end
			vid_line_bytes <= (line_bytes_full > 13'd2048) ? 12'd2048 : line_bytes_full[11:0];
		end

		// outputs registered once, so blanks/syncs stay pixel-aligned
		vga_hs <= ~((hcnt >= H_ACT+H_FP) && (hcnt < H_ACT+H_FP+H_SYNC));
		vga_vs <= ntsc ? !ntsc_vsync : ~((vcnt >= V_ACT+V_FP) && (vcnt < V_ACT+V_FP+V_SYNC));
		// ascal weaves the VGA_F1=1 field onto the lower (odd) output lines,
		// so the flag marks the odd-VRAM-row field, not the row-0 field.  The
		// analog CRT takes field order from the half-line vsync instead and is
		// unaffected by this bit.
		vga_f1 <= ntsc && ntsc_odd_rows;
		hb_r   <= ~hactive;
		vb_r   <= ~vactive;

		fpipe <= {fpipe[0], 1'b0};
		if (fpipe[1]) fetch_word <= vid_rdata;

		if (hcnt == H_TOT-3) begin
			vid_col_word  <= 10'd0;
			// prime the next line (or frame) while still in the blank
			if (fetch_line_next) begin
				vid_line_swap <= 1'b1;
				fetch_addr <= next_line_addr;
				fpipe <= 2'b01;
				shcnt <= 0;
			end
		end
		else if (hcnt == H_TOT-1) begin
			if (fetch_line_next) line_base_next <= next_offset + {8'd0, stride_v};
		end
		else if (hactive && vactive) begin
			if (shcnt == 0) begin
				shreg <= (mode_v == 3'd0) ? {cur[30:0], 1'b0} :
				         (mode_v == 3'd1) ? {cur[29:0], 2'b0} :
				         (mode_v == 3'd2) ? {cur[27:0], 4'b0} :
				         (mode_v == 3'd3) ? {cur[23:0], 8'b0} :
				         (mode_v == 3'd5) ? {cur[15:0], 16'b0} : 32'd0;
				shcnt <= pix_per_word - 1'b1;
				fetch_addr <= fetch_addr + 22'd4;
				fpipe <= 2'b01;
				vid_col_word <= vid_col_word + 1'b1;
			end
			else begin
				shcnt <= shcnt - 1'b1;
				shreg <= (mode_v == 3'd0) ? {shreg[30:0], 1'b0} :
				         (mode_v == 3'd1) ? {shreg[29:0], 2'b0} :
				         (mode_v == 3'd2) ? {shreg[27:0], 4'b0} :
				         (mode_v == 3'd3) ? {shreg[23:0], 8'b0} :
				         (mode_v == 3'd5) ? {shreg[15:0], 16'b0} : 32'd0;
			end
		end

		act_q <= hactive && vactive;
	end
end

endmodule

//============================================================================
//  dafb_clut — one 256 x 8 CLUT plane as a true dual-port, dual-clock RAM.
//  Port A (clka): write and registered readback of the same address.
//  Port B (clkb): registered read for the scan-out.  Read-during-write on
//  the same address never happens on hardware (the RAMDAC readback follows
//  a write by at least a bus turnaround), so no bypass logic is asked for.
//============================================================================
module dafb_clut
(
	input        clka,
	input  [7:0] aa,
	input  [7:0] da,
	input        wea,
	output reg [7:0] qa,
	input        clkb,
	input  [7:0] ab,
	output reg [7:0] qb
);
(* ramstyle = "M10K, no_rw_check" *) reg [7:0] mem [0:255];
always @(posedge clka) begin
	if (wea) mem[aa] <= da;
	qa <= mem[aa];
end
always @(posedge clkb) qb <= mem[ab];
endmodule
