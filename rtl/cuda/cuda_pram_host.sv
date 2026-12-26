module cuda_pram_host #(parameter integer SYS_CLK_HZ = 25_000_000) (
    input clk,
    input power_reset_n,
    input img_mounted,
    input [63:0] img_size,
    input OSD_STATUS,
    input clear,               // rising edge: zero the PRAM and reset
    input machine_reset,       // the machine is held in reset
    input pram_ack,
    input [12:0] sd_buff_addr,
    input sd_buff_wr,
    input pram_wr_stb,
    output reg pram_rd = 0,
    output reg pram_wr = 0,
    output pram_h_we,
    output pram_h_zero,        // this write is the clear's: data 0
    output [6:0] pram_h_addr,
    output reg pram_ready = 0,
    output reg pram_force_reset = 0,
    output reg pram_pending = 0  // a picked image waits for the next reset
 );

localparam [2:0] P_IDLE = 3'd0, P_LD_RD = 3'd1, P_LD_KICK = 3'd2, P_LD_DAT = 3'd3,
                 P_SV_WR = 3'd4, P_SV_DAT = 3'd5, P_RST = 3'd6,
                 P_CLR = 3'd7;
reg   [2:0] pst = P_IDLE;
reg   [6:0] pram_clr_addr = 0;
reg         pram_clr_pending = 0, old_clear = 0;
// the load's words go into the CUDA PRAM as they arrive (words 128+ are the pad)
assign pram_h_zero = (pst == P_CLR);
assign pram_h_we = pram_h_zero ||
                   ((pst == P_LD_DAT) && pram_ack && sd_buff_wr && (sd_buff_addr[12:7] == 6'd0));
assign pram_h_addr = pram_h_zero ? pram_clr_addr : sd_buff_addr[6:0];
reg         pram_sel = 0;              // an image is mounted (size != 0)
reg         pram_ena = 0;              // ... and loaded, so it takes saves
reg         pram_dirty = 0;            // the guest wrote PRAM since the last save
reg         pram_load_pending = 0, pram_flush_pending = 0;
// the three timers count milliseconds from one shared prescaler
reg  [15:0] pram_ms_div = 0;
wire        pram_ms = (pram_ms_div == SYS_CLK_HZ / 1000 - 1);
reg  [11:0] pram_settle = 0;           // eager-flush settle timer
reg  [11:0] pram_ld_wd = 0;            // load watchdog
reg   [1:0] pram_ld_try = 0;
reg  [11:0] pram_rdy_cnt = 0;          // ready backstop
reg   [6:0] pram_rst_hold = 0;
reg         old_pack = 0, old_osd = 0, old_pmnt = 0;
reg   [9:0] osd_recent = 0;            // ms since the OSD closed, counting down
wire        pram_mount = img_mounted && !old_pmnt;
// Main closes the OSD just before it reports the file picked in it
wire        pram_picked = OSD_STATUS || (osd_recent != 0);
localparam [11:0] PRAM_SETTLE  = 12'd2000;   // ms
localparam [11:0] PRAM_LD_WD   = 12'd2000;   // ms per load attempt
localparam [11:0] PRAM_RDY_MAX = 12'd3000;   // ms backstop
localparam  [9:0] OSD_RECENT   = 10'd1000;   // ms after the OSD closed that still make a mount a pick

always @(posedge clk) begin
	if (!power_reset_n) begin
		pst <= P_IDLE; pram_rd <= 0; pram_wr <= 0;
		pram_ena <= 0; pram_dirty <= 0; pram_ready <= 0; pram_force_reset <= 0;
		pram_load_pending <= 0; pram_flush_pending <= 0;
		pram_ms_div <= 0;
		pram_settle <= 0; pram_ld_wd <= 0; pram_ld_try <= 0; pram_rdy_cnt <= 0;
		pram_clr_addr <= 0; pram_clr_pending <= 0; old_clear <= 0;
		pram_rst_hold <= 0; old_pack <= 0; old_osd <= 0; old_pmnt <= 0;
		pram_sel <= 0; pram_pending <= 0; osd_recent <= 0;
	end
	else begin
		old_pack <= pram_ack;
		old_osd  <= OSD_STATUS;
		old_pmnt <= img_mounted;
		old_clear <= clear;
		if (clear && !old_clear) pram_clr_pending <= 1'b1;
		pram_ms_div <= pram_ms ? 16'd0 : pram_ms_div + 1'b1;

		if (pram_wr_stb) pram_dirty <= 1'b1;

		if (OSD_STATUS)                      osd_recent <= OSD_RECENT;
		else if (pram_ms && osd_recent != 0) osd_recent <= osd_recent - 1'b1;

		if (OSD_STATUS && !old_osd && pram_dirty && pram_ena) pram_flush_pending <= 1'b1;
		if (pram_wr_stb)                 pram_settle <= PRAM_SETTLE;
		else if (pram_ms && pram_settle > 12'd1) pram_settle <= pram_settle - 1'b1;
		else if (pram_ms && pram_settle == 12'd1) begin
			pram_settle <= 12'd0;
			if (pram_dirty && pram_ena) pram_flush_pending <= 1'b1;
		end
		if (!pram_ready && pram_ms) begin
			if (pram_rdy_cnt >= PRAM_RDY_MAX) pram_ready <= 1'b1;
			else pram_rdy_cnt <= pram_rdy_cnt + 1'b1;
		end
		if (pram_force_reset) begin
			if (!pram_ready)             pram_rst_hold <= 7'd127;  // a load at reset: hold on
			else if (pram_rst_hold == 0) pram_force_reset <= 1'b0;
			else                         pram_rst_hold <= pram_rst_hold - 1'b1;
		end

		// An image picked in the OSD while the machine runs waits for the
		// next reset.  The CUDA is then held with the machine until the new
		// PRAM is in.  Nothing is saved to an image before it has been
		// loaded, so the running machine's PRAM never lands in a new file.
		if (pram_mount) begin
			pram_sel <= (img_size != 0);
			pram_ena <= 1'b0; pram_flush_pending <= 1'b0;
			pram_load_pending <= (img_size != 0) && !pram_picked;
			pram_pending      <= (img_size != 0) && pram_picked;
			if (img_size == 0) pram_ready <= 1'b1;   // no image: boot on defaults now
		end
		else if (pram_pending && machine_reset) begin
			pram_pending <= 1'b0; pram_load_pending <= 1'b1;
			pram_ready <= 1'b0; pram_rdy_cnt <= 0;
			pram_force_reset <= 1'b1; pram_rst_hold <= 7'd127;
		end

		// Main switches the file at the mount: drop a request still open
		if (pram_mount && pst != P_CLR && pst != P_RST) begin
			pram_rd <= 1'b0; pram_wr <= 1'b0; pst <= P_IDLE;
		end
		else case (pst)
		P_IDLE:
			if (pram_ack) ;            // a dropped request's transfer: let it end
			else if (pram_load_pending) begin
				pram_load_pending <= 0; pram_rd <= 1'b1;
				pram_ld_wd <= 0; pram_ld_try <= 0; pst <= P_LD_RD;
			end
			else if (pram_clr_pending) begin
				pram_clr_pending <= 0; pram_clr_addr <= 0;
				pram_force_reset <= 1'b1; pram_rst_hold <= 7'd127; pst <= P_CLR;
				// the image selected takes the zeros, one still pending too
				pram_pending <= 1'b0; pram_ena <= pram_sel;
			end
			else if (pram_flush_pending) begin
				// a guest write from here on makes the image dirty again and
				// schedules another save after it settles
				pram_flush_pending <= 0; pram_dirty <= 0;
				pram_wr <= 1'b1; pst <= P_SV_WR;
			end

		// ---- LOAD: one sector, straight into the CUDA PRAM ----
		P_LD_RD:
			if (pram_ack) begin pram_rd <= 1'b0; pram_ld_wd <= 0; pst <= P_LD_DAT; end
			else if (pram_ld_wd == PRAM_LD_WD) begin
				pram_ld_wd <= 0;
				if (pram_ld_try == 2'd3) begin      // give up: boot on defaults, and
					pram_ena <= 0; pram_flush_pending <= 0;   // keep the saved PRAM
					pram_rd <= 1'b0; pram_ready <= 1'b1; pst <= P_IDLE;
				end
				else begin                          // drop and re-arm the request
					pram_ld_try <= pram_ld_try + 1'b1;
					pram_rd <= 1'b0; pst <= P_LD_KICK;
				end
			end
			else if (pram_ms) pram_ld_wd <= pram_ld_wd + 1'b1;
		P_LD_KICK: begin pram_rd <= 1'b1; pst <= P_LD_RD; end
		P_LD_DAT:
			if (old_pack && !pram_ack) begin
				pram_dirty <= 0; pram_ena <= 1'b1;
				// landed after the machine was released: restart it on the
				// loaded PRAM (a manual mount-then-reset, automated)
				if (pram_ready) pst <= P_RST;
				else begin pram_ready <= 1'b1; pst <= P_IDLE; end
			end
			else if (pram_ld_wd == PRAM_LD_WD) begin
				pram_ena <= 0; pram_flush_pending <= 0;       // wedged ack: the same
				pram_ld_wd <= 0; pram_ready <= 1'b1; pst <= P_IDLE;
			end
			else if (pram_ms) pram_ld_wd <= pram_ld_wd + 1'b1;

		// ---- SAVE: the CUDA PRAM read out through the host port ----
		P_SV_WR:  if (pram_ack) begin pram_wr <= 1'b0; pst <= P_SV_DAT; end
		P_SV_DAT: if (old_pack && !pram_ack) pst <= P_IDLE;

		// ---- CLEAR: the machine held in reset, then the zeroed PRAM saved ----
		P_CLR: begin
			pram_rst_hold <= 7'd127;
			pram_clr_addr <= pram_clr_addr + 1'b1;
			if (&pram_clr_addr) begin pram_flush_pending <= pram_ena && !pram_mount; pst <= P_IDLE; end
		end

		P_RST: begin pram_force_reset <= 1'b1; pram_rst_hold <= 7'd127; pst <= P_IDLE; end
		default: pst <= P_IDLE;
		endcase
	end
end

endmodule
