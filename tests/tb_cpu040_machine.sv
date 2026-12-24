`timescale 1ns/1ps
module tb_cpu040_machine;
reg clk = 0, nreset = 0;
always #20 clk = ~clk;
reg [2:0] irq = 3'b111;
wire mem_req, mem_write, mem_wp_valid, halted, fault, overlay;
wire mem_vram_wp;
wire [31:2] mem_addr, mem_wp_addr;
wire [3:0] mem_be, mem_wp_be;
wire [31:0] mem_wdata, mem_wp_data;
wire [1:0] mem_memsel;
reg ram_ack = 0;
reg [31:0] ram_rdata = 0;
reg vram_phase = 0;
reg [31:0] vram_q = 0;
reg [7:0] vram [0:65535];
wire vram_req = mem_req && mem_memsel == 2;
// RAM_SDRAM: RAM beats go through the hardware chain (below); the fixture's
// own reply covers ROM only
wire        sdr_ack_w;
wire [31:0] sdr_rdata_w;
`ifdef VRAM_DDR3
wire        vram_ddr_ack_w;
wire [31:0] vram_ddr_q;
wire        vram_room;
wire mem_ack = ram_ack || sdr_ack_w || vram_ddr_ack_w;
wire [31:0] mem_rdata = sdr_ack_w ? sdr_rdata_w : mem_memsel == 2 ? vram_ddr_q : ram_rdata;
`elsif VRAM_SDRAM
// VRAM_SDRAM (with RAM_SDRAM): VRAM beats are the SDRAM bridge's, as on
// the hardware (MacLC475.sv); vram_room is its wq_room (below)
wire        vram_room;
wire mem_ack = ram_ack || sdr_ack_w;
wire [31:0] mem_rdata = sdr_ack_w ? sdr_rdata_w : ram_rdata;
`else
wire        vram_room = 1'b1;
wire mem_ack = ram_ack || sdr_ack_w || (vram_req && vram_phase);
wire [31:0] mem_rdata = sdr_ack_w ? sdr_rdata_w : mem_memsel == 2 ? vram_q : ram_rdata;
`endif
reg line_valid = 0, rom_line_valid = 0;
reg [26:4] line_tag = 0;
reg [22:4] rom_line_tag = 0;
reg [127:0] line_data = 0, rom_line_data = 0;
reg retain = 0, room = 1;
// what the DUT's retained-line and write-queue inputs see: the fixture's
// registers, or the hardware bridge's outputs in RAM_SDRAM
wire         ln_valid, ln_pending, wq_room_w;
wire [26:4]  ln_tag, ln_pending_tag;
wire [127:0] ln_data;
`ifndef RAM_SDRAM
assign ln_valid = line_valid; assign ln_tag = line_tag; assign ln_data = line_data;
assign ln_pending = 1'b0; assign ln_pending_tag = 23'd0; assign wq_room_w = room;
assign sdr_ack_w = 1'b0; assign sdr_rdata_w = 32'd0;
`endif
reg [7:0] rom [0:65535];
reg [7:0] ram [0:4194303];
reg [31:0] expected [0:31];
integer pc, signatures = 0, expected_count = 0, signature_slot = 0;
integer delay_cycles = 0, delay_left = 0, transfers = 0, posts = 0;
integer vector_reads = 0, irq_reads = 0, fill_beats = 0, cache_reads = 0;
integer runs = 0, plain_transfers = 0;
reg [31:0] wait_pc, done_pc;

// +DBG_SW=n drives the OSD debug switches (dbg_sw[1]: no retained line)
reg [2:0] tb_dbg_sw = 0;
initial void'($value$plusargs("DBG_SW=%d", tb_dbg_sw));
wire [11:0] vram_pev;  // vram_ddr3 perf events (zero without it)
wire [31:2] vram_fast_addr;  // vram_ddr3's fast read-hit port
wire        vram_fast_take, vram_fast_hit;
wire [31:0] vram_fast_data;

reg nmi_button = 0;
integer nmi_reads = 0;
lc475 #(.CDROM(0), .SONIC(0)) dut (
    .nmi_button(nmi_button),
    .clk(clk), .nreset(nreset), .cuda_power_reset_n(nreset), .cuda_host_reset_n(nreset),
    .ce(1'b1), .clk_vid(clk), .nreset_vid(nreset), .ram_cfg(4'd0), .mon_sel(3'd0), .board_q605(1'b0),
    .dbg_sw(tb_dbg_sw), .eth_ena(1'b0), .adb_diagnostic(1'b0), .video_diagnostic(1'b0),
    .video_platform_status(16'd0), .mem_req(mem_req), .mem_write(mem_write),
    .mem_addr(mem_addr), .mem_be(mem_be), .mem_wdata(mem_wdata), .mem_memsel(mem_memsel),
    .mem_rdata(mem_rdata), .mem_ack(mem_ack), .mem_wq_room(wq_room_w), .mem_vram_wq_room(vram_room),
    .mem_wp_valid(mem_wp_valid), .mem_wp_addr(mem_wp_addr),
    .mem_wp_be(mem_wp_be), .mem_wp_data(mem_wp_data),
    .mem_vram_wp(mem_vram_wp),
    .mem_vram_fast_addr(vram_fast_addr), .mem_vram_fast_take(vram_fast_take),
    .mem_vram_fast_hit(vram_fast_hit), .mem_vram_fast_data(vram_fast_data),
    .mem_line_valid(ln_valid), .mem_line_tag(ln_tag), .mem_line_data(ln_data),
    .mem_line_pending(ln_pending), .mem_line_pending_tag(ln_pending_tag),
    .mem_rom_line_valid(rom_line_valid), .mem_rom_line_tag(rom_line_tag),
    .mem_rom_line_data(rom_line_data), .vid_rdata(32'd0),
    .img_mounted(3'd0), .img_size(64'd0), .io_ack(3'd0),
    .sd_buff_addr(13'd0), .sd_buff_dout(16'd0), .sd_buff_wr(1'b0),
    .ps2_key(11'd0), .ps2_mouse(25'd0), .timestamp(33'd0),
    .pram_h_we(1'b0), .pram_h_addr(7'd0), .pram_h_wdata(16'd0),
    .scc_rxd_a(1'b1), .scc_cts_a(1'b1), .scc_rxd_b(1'b1),
    .eth_mem_accept(1'b0), .eth_mem_rvalid(1'b0), .eth_mem_rdata(64'd0),
    .debug_halted(halted), .debug_fault(fault), .dbg_overlay(overlay),
    .perf_vram_ev(vram_pev)
);

// Exercise CPU interrupt entry at the IOSB output boundary.
always @* force dut.ipl_n = irq;

`ifdef VRAM_DDR3
// The production DDR3 VRAM client (rtl/vram_ddr3.sv) against a DDR3 model
// that follows MacLC475.sv's arbiter: one request at a time, a read acked on
// issue and its beats returned DDR_RD_LAT clocks later, a write burst taking
// one beat per clock.  The vram[] array stays the backing store, so the
// profile's content checks still apply (addresses fold into 64 KB).
// Scanout: a line prefetch every LINE_CLKS clocks, VID_STRIDE bytes, for
// 480 of 525 lines.  Plusargs: +DDR_RD_LAT=n +LINE_CLKS=n +VID_STRIDE=n.
localparam [28:0] TB_VRAM_BASE = 29'h0500_0000;
integer ddr_rd_lat = 8, line_clks = 1059, vid_stride_bytes = 640;
initial begin
    void'($value$plusargs("DDR_RD_LAT=%d", ddr_rd_lat));
    void'($value$plusargs("LINE_CLKS=%d", line_clks));
    void'($value$plusargs("VID_STRIDE=%d", vid_stride_bytes));
end
wire        vd_req, vd_we;
wire [28:0] vd_addr;
wire  [7:0] vd_burstcnt;
wire [63:0] vd_din;
wire  [7:0] vd_be;
reg         vd_accept = 0, vd_rd_ack = 0, vd_wait_wr = 0, vd_wait_rd = 0;
reg  [16:0] vd_wr_addr, vd_rd_addr;
reg   [7:0] vd_wr_left, vd_rd_left;
integer     vd_rd_delay = 0;
wire        vd_wr_ack = vd_wait_wr;
wire        vd_rvalid = vd_wait_rd && vd_rd_delay == 0;
reg  [63:0] vd_dout;
always @* begin
    for (integer h = 0; h < 2; h++)
        for (integer i = 0; i < 4; i++)
            vd_dout[h*32 + 31 - i*8 -: 8] = vram[16'({vd_rd_addr, 3'b000} + h*4 + i)];
end
always @(posedge clk) begin
    vd_rd_ack <= 0;
    if (!nreset) begin
        vd_accept <= 0; vd_wait_wr <= 0; vd_wait_rd <= 0;
    end
    else begin
        if (!vd_req && !vd_wait_wr) vd_accept <= 0;
        if (vd_wait_wr) begin
            for (integer h = 0; h < 2; h++)
                for (integer i = 0; i < 4; i++)
                    if (vd_be[h*4 + 3 - i])
                        vram[16'({vd_wr_addr, 3'b000} + h*4 + i)] <= vd_din[h*32 + 31 - i*8 -: 8];
            vd_wr_addr <= vd_wr_addr + 1;
            vd_wr_left <= vd_wr_left - 1;
            if (vd_wr_left == 1) vd_wait_wr <= 0;
        end
        else if (vd_wait_rd) begin
            if (vd_rd_delay != 0) vd_rd_delay <= vd_rd_delay - 1;
            else begin
                vd_rd_addr <= vd_rd_addr + 1;
                vd_rd_left <= vd_rd_left - 1;
                if (vd_rd_left == 1) vd_wait_rd <= 0;
            end
        end
        else if (vd_req && !vd_accept) begin
            vd_accept <= 1;
            if (vd_we) begin
                vd_wait_wr <= 1; vd_wr_addr <= 17'(vd_addr - TB_VRAM_BASE);
                vd_wr_left <= vd_burstcnt;
            end
            else begin
                vd_wait_rd <= 1; vd_rd_addr <= 17'(vd_addr - TB_VRAM_BASE);
                vd_rd_left <= vd_burstcnt; vd_rd_delay <= ddr_rd_lat;
                vd_rd_ack  <= 1;
            end
        end
    end
end

integer line_t = 0, line_n = 0;
reg     line_req = 0, line_swap = 0;
reg [20:0] line_addr = 0;
always @(posedge clk) begin
    line_req <= 0; line_swap <= 0;
    if (nreset) begin
        line_t <= (line_t + 1 == line_clks) ? 0 : line_t + 1;
        if (line_t == 0) begin
            line_n <= (line_n + 1 == 525) ? 0 : line_n + 1;
            if (line_n < 480) begin
                line_req  <= 1;
                line_addr <= 21'(line_n * vid_stride_bytes);
            end
        end
        if (line_t == line_clks - 3) line_swap <= 1;
    end
end

vram_ddr3 #(.DDR_VRAM_BASE(TB_VRAM_BASE), .VRAM_1MB(1)) vram_inst (
    .clk_sys(clk), .reset(!nreset),
    .mem_req(mem_req), .mem_is_vram(mem_memsel == 2), .mem_write(mem_write),
    .mem_addr(mem_addr), .mem_be(mem_be), .mem_wdata(mem_wdata),
    .mem_vram_wp(mem_vram_wp), .vram_ack(vram_ddr_ack_w), .vram_rdata(vram_ddr_q),
    .vram_wq_room(vram_room), .perf_ev(vram_pev),
    .fast_addr(vram_fast_addr), .fast_take(vram_fast_take),
    .fast_hit(vram_fast_hit), .fast_data(vram_fast_data),
    .clk_vid(clk), .reset_vid(!nreset), .vid_col_word(10'd0),
    .vid_stride(14'(vid_stride_bytes)), .vid_line_req(line_req),
    .vid_line_addr(line_addr), .vid_line_swap(line_swap), .vid_rdata(),
    .vram_ddr_req(vd_req), .vram_ddr_we(vd_we), .vram_ddr_addr(vd_addr),
    .vram_ddr_burstcnt(vd_burstcnt), .vram_ddr_din(vd_din), .vram_ddr_be(vd_be),
    .vram_ddr_busy(1'b0), .vram_ddr_ack(vd_wr_ack || vd_rd_ack),
    .vram_ddr_dout(vd_dout), .vram_ddr_rvalid(vd_rvalid)
);

// profile counters: VRAM write-queue stalls and DDR3 occupancy
integer vq_full = 0, vd_busy_rd = 0, vd_busy_wr = 0;
always @(posedge clk) if (nreset) begin
    if (!vram_room) vq_full++;
    if (vd_wait_rd) vd_busy_rd++;
    if (vd_wait_wr) vd_busy_wr++;
end
`elsif VRAM_SDRAM
// the read cache and fast-hit port are wired with the bridge (RAM_SDRAM)
`else
assign vram_pev = 12'd0;
assign vram_fast_hit  = 1'b0;
assign vram_fast_data = 32'd0;
// Match production BRAM capture/deliver timing; storage omits stride compaction.
always @(posedge clk) begin
    if (!nreset) vram_phase <= 0;
    else if (vram_req) vram_phase <= !vram_phase;
    vram_q <= {vram[{mem_addr[15:2],2'b00}], vram[{mem_addr[15:2],2'b01}],
               vram[{mem_addr[15:2],2'b10}], vram[{mem_addr[15:2],2'b11}]};
    if ((vram_req && mem_write && !vram_phase) || mem_vram_wp)
        for (integer i = 0; i < 4; i++)
            if (mem_be[3-i]) vram[{mem_addr[15:2],2'b00}+i] <= mem_wdata[31-i*8 -: 8];
end
`endif

`ifdef RAM_SDRAM
// RAM through the hardware chain, as MacLC475.sv wires it with SWIM2:
// the machine's RAM beats pass the floppy arbiter
// (rtl/lc475_flp_sdram.v, its dk side idle), then rtl/sdram_beat32.sv (the
// retained line, the posted-write FIFO and push port, wq_room) and
// rtl/sdram.sv at clk_ram = 3 x clk on the same edges, against a pin-level
// chip model below whose storage is ram[] itself, so the profile's preloads
// and content checks still apply.  No scanout (sc_req low) and VRAM stays
// the BRAM model: the hardware's VRAM_SDRAM shares the chip, which this
// leaves out.  ROM keeps the fixture's reply (DDR3 on the hardware).
reg clk_ram = 0;
always @(posedge clk) begin
    clk_ram = 1; #6.667 clk_ram = 0; #6.666 clk_ram = 1;
    #6.667 clk_ram = 0; #6.667 clk_ram = 1; #6.666 clk_ram = 0;
end
reg sdr_init = 1;
initial #200 sdr_init = 0;

wire        sdr_beat_req, sdr_beat_we, sdr_beat_ack, sdr_busy, sdr_line_pending;
wire [26:2] sdr_beat_addr;
wire  [3:0] sdr_beat_be;
wire [31:0] sdr_beat_wdata, sdr_beat_rdata;
wire [15:0] SDRAM_DQ;
wire [12:0] SDRAM_A;
wire  [1:0] SDRAM_BA;
wire        SDRAM_DQML, SDRAM_DQMH, SDRAM_nCS, SDRAM_nWE, SDRAM_nRAS, SDRAM_nCAS;
wire        SDRAM_CKE, SDRAM_CLK;

`ifdef VRAM_SDRAM
// VRAM is SDRAM bytes 63-64 MB through RAM's own path, as MacLC475.sv
// wires it: beats on the beat port, direct writes on the push port
wire        mem_is_vram  = mem_memsel == 2;
wire        sdr_cpu_req  = mem_req && (mem_memsel == 0 || mem_is_vram);
wire [26:2] sdr_cpu_addr = mem_is_vram ? {7'h3F, mem_addr[19:2]} : mem_addr[26:2];
wire        sdr_wp_valid = mem_wp_valid || mem_vram_wp;
wire [26:2] sdr_wp_addr  = mem_vram_wp ? {7'h3F, mem_addr[19:2]} : mem_wp_addr[26:2];
wire  [3:0] sdr_wp_be    = mem_vram_wp ? mem_be    : mem_wp_be;
wire [31:0] sdr_wp_data  = mem_vram_wp ? mem_wdata : mem_wp_data;
`else
wire        sdr_cpu_req  = mem_req && mem_memsel == 0;
wire [26:2] sdr_cpu_addr = mem_addr[26:2];
wire        sdr_wp_valid = mem_wp_valid;
wire [26:2] sdr_wp_addr  = mem_wp_addr[26:2];
wire  [3:0] sdr_wp_be    = mem_wp_be;
wire [31:0] sdr_wp_data  = mem_wp_data;
`endif
wire         sdr_rd_launch, sdr_rd_launch_pf, sdr_line_fill, sdr_pf_fill, sdr_pf_ok;
wire [26:4]  sdr_rd_launch_tag, sdr_pf_tag;
wire [127:0] sdr_pf_data;

lc475_flp_sdram flp (
    .clk(clk), .init(sdr_init), .sdram_sz(16'h8003),
    .cpu_req(sdr_cpu_req), .cpu_we(mem_write),
    .cpu_addr(sdr_cpu_addr), .cpu_be(mem_be), .cpu_wdata(mem_wdata),
    .cpu_ack(sdr_ack_w), .cpu_rdata(sdr_rdata_w),
    .dk_req(1'b0), .dk_we(1'b0), .dk_addr(24'd0), .dk_wdata(16'd0),
    .dk_rdata(), .dk_ack(),
    .beat_req(sdr_beat_req), .beat_we(sdr_beat_we), .beat_addr(sdr_beat_addr),
    .beat_be(sdr_beat_be), .beat_wdata(sdr_beat_wdata), .beat_ack(sdr_beat_ack),
    .beat_rdata(sdr_beat_rdata), .beat_busy(sdr_busy),
    .beat_line_pending(sdr_line_pending)
);

sdram_beat32 #(.RAM_CLK_HZ(75_000_000), .PF_EN(1), .PF_TAG(7'h3F)) sdr (
    .init(sdr_init), .clk_sys(clk), .clk_ram(clk_ram),
    .req(sdr_beat_req), .we(sdr_beat_we), .addr(sdr_beat_addr), .be(sdr_beat_be),
    .wdata(sdr_beat_wdata), .ack(sdr_beat_ack), .rdata(sdr_beat_rdata),
    .busy(sdr_busy), .line_valid_o(ln_valid), .line_tag_o(ln_tag),
    .line_data_o(ln_data), .line_pending_o(sdr_line_pending),
    .line_pending_tag_o(ln_pending_tag),
    .rd_launch_o(sdr_rd_launch), .rd_launch_tag_o(sdr_rd_launch_tag),
    .rd_launch_pf_o(sdr_rd_launch_pf), .line_fill_o(sdr_line_fill),
    .pf_fill_o(sdr_pf_fill), .pf_ok_o(sdr_pf_ok), .pf_tag_o(sdr_pf_tag),
    .pf_data_o(sdr_pf_data),
    .wp_valid(sdr_wp_valid), .wp_addr(sdr_wp_addr), .wp_be(sdr_wp_be),
    .wp_data(sdr_wp_data), .wq_room(wq_room_w),
    .sc_req(sc_req), .sc_addr(sc_addr), .sc_urgent(sc_urgent), .sc_take(sc_take),
    .sc_wvalid(sc_wvalid), .sc_widx(sc_widx), .sc_wdata(sc_wdata), .sc_done(sc_done),
    .SDRAM_DQ(SDRAM_DQ), .SDRAM_A(SDRAM_A), .SDRAM_DQML(SDRAM_DQML),
    .SDRAM_DQMH(SDRAM_DQMH), .SDRAM_BA(SDRAM_BA), .SDRAM_nCS(SDRAM_nCS),
    .SDRAM_nWE(SDRAM_nWE), .SDRAM_nRAS(SDRAM_nRAS), .SDRAM_nCAS(SDRAM_nCAS),
    .SDRAM_CKE(SDRAM_CKE), .SDRAM_CLK(SDRAM_CLK)
);
assign ln_pending = sdr_line_pending;

`ifdef VRAM_SDRAM
// the VRAM read cache and fast-hit port, as in MacLC475.sv
assign vram_room = wq_room_w;
wire vram_wr_now = mem_vram_wp || (mem_req && mem_is_vram && mem_write);
wire        vrc_hit, vrc_filled;
wire [31:0] vrc_data;
vram_rcache #(.VRAM_TAG(7'h3F)) vrc (
    .clk(clk), .reset(sdr_init),
    .launch(sdr_rd_launch), .launch_tag(sdr_rd_launch_tag), .launch_pf(sdr_rd_launch_pf),
    .fill(sdr_line_fill), .fill_tag(ln_tag), .fill_data(ln_data),
    .pf(sdr_pf_fill), .pf_ok(sdr_pf_ok), .pf_tag(sdr_pf_tag), .pf_data(sdr_pf_data),
    .wr(vram_wr_now), .wr_addr(mem_addr[19:2]), .wr_be(mem_be), .wr_data(mem_wdata),
    .rd_addr(vram_fast_addr[19:2]), .hit(vrc_hit), .rd_data(vrc_data), .filled(vrc_filled)
);
wire vbl_hit = ln_valid && (ln_tag == {7'h3F, vram_fast_addr[19:4]});
assign vram_fast_hit  = (vrc_hit || vbl_hit) &&
                        !(vram_wr_now && (mem_addr[19:2] == vram_fast_addr[19:2]));
assign vram_fast_data = vrc_hit ? vrc_data :
                        (vram_fast_addr[3:2] == 2'd0) ? ln_data[127:96] :
                        (vram_fast_addr[3:2] == 2'd1) ? ln_data[95:64]  :
                        (vram_fast_addr[3:2] == 2'd2) ? ln_data[63:32]  :
                                                        ln_data[31:0];
// +TRACE_VRC: the read cache's events through the profile's trace window
always @(posedge clk)
    if ($test$plusargs("TRACE_VRC") && $test$plusargs("TRACE_VRAM_RD") && profile_active &&
        profile_cycles >= trace_from && profile_cycles < trace_from + trace_len &&
        (sdr_rd_launch || sdr_line_fill || sdr_pf_fill || vram_fast_take || (mem_req && mem_is_vram)))
        $display("TRACEV %0d launch=%b/%h pf=%b fill=%b pffill=%b ok=%b/%h take=%b hit=%b/%b mreq=%b fa=%h",
                 profile_cycles, sdr_rd_launch, sdr_rd_launch_tag, sdr_rd_launch_pf, sdr_line_fill,
                 sdr_pf_fill, sdr_pf_ok, sdr_pf_tag, vram_fast_take, vrc_hit, vbl_hit,
                 mem_req && mem_is_vram, {vram_fast_addr, 2'b00});
assign vram_pev = {2'd0, sdr_pf_fill && sdr_pf_ok && (sdr_pf_tag[26:20] == 7'h3F), 7'd0,
                   sdr_rd_launch && (sdr_rd_launch_tag[26:20] == 7'h3F), vram_fast_take};
`endif

// +SCAN=n: the hardware's VRAM_SDRAM scanout (rtl/vram_scan.sv) on the
// bridge's scanout port, n visible bytes a line (640: 640x480 at 8 bpp),
// lines 1024 bytes apart at the VRAM tag, 480 of 525 lines of
// +SCAN_LINE=n clocks (794: 31.8 us at 25 MHz, the 480p line).  The pixels
// are not checked: VRAM itself stays the BRAM model, so this is the
// chip's occupancy and arbitration only.  0 (the default): no scanout.
// +SCAN_START shifts vertical blank away from paired kit measurements.
integer scan_bytes = 0, scan_line_clks = 794;
integer scan_t = 0, scan_n = 0;
initial begin
    void'($value$plusargs("SCAN=%d", scan_bytes));
    void'($value$plusargs("SCAN_LINE=%d", scan_line_clks));
    if ($value$plusargs("SCAN_START=%d", scan_n) && (scan_n < 0 || scan_n >= 525))
        $fatal(1, "SCAN_START must be in 0..524");
end
wire        sc_req, sc_urgent, sc_take, sc_wvalid, sc_done;
wire [26:4] sc_addr;
wire  [1:0] sc_widx;
wire [31:0] sc_wdata;
reg         scan_req = 0, scan_swap = 0;
reg  [20:0] scan_addr = 0;
always @(posedge clk) begin
    scan_req <= 0; scan_swap <= 0;
    if (nreset && scan_bytes != 0) begin
        scan_t <= (scan_t + 1 == scan_line_clks) ? 0 : scan_t + 1;
        if (scan_t == 0) begin
            scan_n <= (scan_n + 1 == 525) ? 0 : scan_n + 1;
            if (scan_n < 480) begin
                scan_req  <= 1;
                scan_addr <= 21'(scan_n * 1024);
            end
        end
        if (scan_t == scan_line_clks - 20) scan_swap <= 1;
    end
end
vram_scan #(.VRAM_TAG(7'h3F)) scan (
    .clk_ram(clk_ram), .reset_ram(sdr_init), .clk_vid(clk), .reset_vid(!nreset),
    .vid_col_word(10'd0), .vid_line_req(scan_req), .vid_line_addr(scan_addr),
    .vid_line_bytes(12'(scan_bytes)), .vid_line_swap(scan_swap), .vid_rdata(),
    .sc_req(sc_req), .sc_addr(sc_addr), .sc_urgent(sc_urgent), .sc_take(sc_take),
    .sc_wvalid(sc_wvalid), .sc_widx(sc_widx), .sc_wdata(sc_wdata), .sc_done(sc_done)
);
integer scan_bursts = 0, scan_urgent_clks = 0;
always @(posedge clk_ram) begin
    if (sc_done) scan_bursts++;
    if (sc_urgent) scan_urgent_clks++;
end

// Pin-level chip model: a 128 MB module of two 64 MB ranks (nCS selects
// rank 0, inverted on the module for rank 1), 4 banks, 13-bit rows,
// 10-bit columns, CL2, sequential BL8 reads, single writes.  The controller
// puts word address addr[26:1] on the pins as rank addr[26], column
// {addr[25], addr[9:1]}, bank addr[24:23], row addr[22:10]; DQM is A[12:11].
// A word's high byte (DQ[15:8]) is the lower byte address, ram[]'s order.
// Read data is driven from the chip edge CL clocks after the READ until
// the next one, so the controller's clk_ram edge in between samples it.
// Protocol errors (READ/WRITE to a closed row, ACTIVE on an open bank,
// REFRESH with a row open, DQ contention) are fatal.
reg  [15:0] sd_drive = 0;
reg         sd_drive_en = 0;
assign SDRAM_DQ = sd_drive_en ? sd_drive : 16'hzzzz;
reg         sd_open [0:7];
reg  [12:0] sd_row [0:7];
reg  [15:0] sd_hi [int];             // words above ram[] (unused today)
reg         sd_due [0:31];           // read words by the chip edge they leave
reg  [26:1] sd_due_addr [0:31];
integer     sd_edge = 0, sd_reads = 0, sd_writes = 0;
initial for (integer i = 0; i < 8; i++) sd_open[i] = 0;
initial for (integer i = 0; i < 32; i++) sd_due[i] = 0;

function automatic [15:0] sd_read_word(input [26:1] w);
    integer b;
    b = {w, 1'b0};
    if (b < 4194304) return {ram[b], ram[b+1]};
`ifdef VRAM_SDRAM
    if (w[26:16] == {7'h3F, 4'h0}) return {vram[16'(b)], vram[16'(b+1)]};
`endif
    return sd_hi.exists(w) ? sd_hi[w] : 16'h0000;
endfunction

always @(posedge SDRAM_CLK) begin : sd_chip
    reg [2:0]  cmd;
    reg [2:0]  bi;
    reg [26:1] w;
    reg [15:0] old;
    integer    b, slot;
    sd_edge++;
    slot = sd_edge % 32;
    if (sd_due[slot]) begin
        if (sdr.sdram.dq_oe) $fatal(1, "SDRAM model: DQ contention at a read word");
        sd_drive    <= sd_read_word(sd_due_addr[slot]);
        sd_drive_en <= 1;
        sd_due[slot] = 0;
    end
    else sd_drive_en <= 0;
    cmd = {SDRAM_nRAS, SDRAM_nCAS, SDRAM_nWE};
    bi  = {SDRAM_nCS, SDRAM_BA};     // rank = nCS (inverted for rank 1)
    // +TRACE_CMD: every chip command in the profile's trace window
    // (+TRACE_VRAM_RD +TRACE_CASE=n), with the controller's state
    if ($test$plusargs("TRACE_CMD") && $test$plusargs("TRACE_VRAM_RD") && profile_active &&
        dut.cpu_instruction_pc >= profile_start[trace_case] - 12 &&
        dut.cpu_instruction_pc <= profile_end[trace_case] && trace_left < trace_len && profile_cycles >= trace_from &&
        !sdr_init && cmd != 3'b111)
        $display("TRACEC %0d.%0d %s b%0d a=%h st=%0d", profile_cycles, sd_edge % 3,
                 cmd == 3'b011 ? "ACT " : cmd == 3'b010 ? "PRE " : cmd == 3'b001 ? "REF " :
                 cmd == 3'b101 ? "READ" : cmd == 3'b100 ? "WRIT" : "??? ",
                 bi, SDRAM_A, sdr.sdram.state);
    if (!sdr_init) case (cmd)
        3'b011: begin                // ACTIVE
            if (sd_open[bi]) $fatal(1, "SDRAM model: ACTIVE on open bank %0d", bi);
            sd_open[bi] = 1; sd_row[bi] = SDRAM_A;
        end
        3'b010: begin                // PRECHARGE
            if (SDRAM_A[10])
                for (integer i = 0; i < 4; i++) sd_open[{SDRAM_nCS, 2'(i)}] = 0;
            else sd_open[bi] = 0;
        end
        3'b001: begin                // AUTO REFRESH
            for (integer i = 0; i < 4; i++)
                if (sd_open[{SDRAM_nCS, 2'(i)}])
                    $fatal(1, "SDRAM model: REFRESH with rank %0d bank %0d open", SDRAM_nCS, i);
        end
        3'b101, 3'b100: begin        // READ, WRITE
            if (!sd_open[bi]) $fatal(1, "SDRAM model: %s to closed bank %0d",
                                     cmd[0] ? "WRITE" : "READ", bi);
            if (SDRAM_A[10]) $fatal(1, "SDRAM model: unexpected auto-precharge");
            w = {SDRAM_nCS, SDRAM_A[9], SDRAM_BA, sd_row[bi], SDRAM_A[8:0]};
            if (cmd[0] == 0) begin
                // WRITE: one word, DQ and DQM at this edge
                b = {w, 1'b0};
                if (b < 4194304) begin
                    if (!SDRAM_DQMH) ram[b]   = SDRAM_DQ[15:8];
                    if (!SDRAM_DQML) ram[b+1] = SDRAM_DQ[7:0];
                end
`ifdef VRAM_SDRAM
                else if (w[26:16] == {7'h3F, 4'h0}) begin
                    if (!SDRAM_DQMH) vram[16'(b)]   = SDRAM_DQ[15:8];
                    if (!SDRAM_DQML) vram[16'(b+1)] = SDRAM_DQ[7:0];
                end
`endif
                else begin
                    old = sd_read_word(w);
                    sd_hi[w] = {SDRAM_DQMH ? old[15:8] : SDRAM_DQ[15:8],
                                SDRAM_DQML ? old[7:0]  : SDRAM_DQ[7:0]};
                end
                sd_writes++;
            end
            else begin
                // READ: BL8, wrapping within the eight-word block, CL2
                for (integer k = 0; k < 8; k++) begin
                    if (sd_due[(sd_edge + 2 + k) % 32])
                        $fatal(1, "SDRAM model: overlapping READ bursts");
                    sd_due[(sd_edge + 2 + k) % 32] = 1;
                    sd_due_addr[(sd_edge + 2 + k) % 32] = {w[26:4], 3'(w[3:1] + k)};
                end
                sd_reads++;
            end
        end
        default: ;                   // NOP, LOAD MODE
    endcase
end
`endif

`ifdef RAM_SDRAM
// +TRACE_SDR: the bridge's view through the profile's trace window
// (+TRACE_VRAM_RD +TRACE_CASE=n)
always @(posedge clk)
    if ($test$plusargs("TRACE_SDR") && $test$plusargs("TRACE_VRAM_RD") && profile_active &&
        dut.cpu_instruction_pc >= profile_start[trace_case] - 12 &&
        dut.cpu_instruction_pc <= profile_end[trace_case] && trace_left < trace_len && profile_cycles >= trace_from)
        $display("TRACES %0d flp=%0d breq=%b back=%b rbusy=%b pend=%b lv=%b ltag=%h tailw=%b wq=%0d/%0d",
                 profile_cycles, flp.state, sdr_beat_req, sdr_beat_ack, sdr.rbusy,
                 sdr_line_pending, ln_valid, ln_tag, dut.bus_tail_wait, sdr.wq_wp, sdr.wq_rp_sys);
`endif

function automatic [31:0] read32(input bit is_rom, input integer a);
    if (is_rom) return {rom[a & 65535], rom[(a+1) & 65535],
                        rom[(a+2) & 65535], rom[(a+3) & 65535]};
    if (a < 0 || a > 4194300) $fatal(1, "Unexpected physical RAM address %h", a);
    return {ram[a], ram[a+1], ram[a+2], ram[a+3]};
endfunction

task automatic write_ram(input integer a, input [3:0] be, input [31:0] data);
    if (a < 0 || a > 4194300) $fatal(1, "Unexpected physical write %h", a);
`ifndef RAM_SDRAM
    for (integer i = 0; i < 4; i++)
        if (be[3-i]) ram[a+i] = data[31-i*8 -: 8];
    line_valid <= 0;
`endif
    if (a >= 'h100 && a < 'h180) begin
        if (signatures >= expected_count || a != 'h100 + signatures*4 || be != 15 || data !== expected[signatures])
            $fatal(1, "Signature %0d: addr=%h be=%h data=%h expected=%h",
                   signatures, a, be, data, expected[signatures]);
        signatures++;
    end
endtask

always @(posedge clk) begin
    ram_ack <= 0;
    if (!nreset) begin
        delay_left <= 0;
        line_valid <= 0; rom_line_valid <= 0;
    end
    else begin
        if (halted || fault || dut.cpu_stall_flt || dut.cpu_berr)
            $fatal(1, "Machine fault at PC %h", dut.cpu_instruction_pc);
        if (mem_wp_valid) begin
`ifdef RAM_SDRAM
            if (sdr.wq_full) $fatal(1, "Posted write overflowed SDRAM FIFO");
`else
            if (!room) $fatal(1, "Posted write ignored FIFO backpressure");
`endif
            write_ram({mem_wp_addr, 2'b00}, mem_wp_be, mem_wp_data);
            posts++;
        end
        if (dut.bus_req && dut.bus_ack && !dut.bus_write) begin
            if (!dut.bus_instr && dut.bus_addr < 8) vector_reads++;
            if (!dut.bus_instr && dut.bus_addr == 'h68) irq_reads++;
            if (!dut.bus_instr && dut.bus_addr == 'h7C) nmi_reads++;
            if (!dut.bus_instr && dut.bus_addr >= 'h2000 && dut.bus_addr < 'h2010)
                cache_reads++;
            if (dut.cpu.c_siz == 3) fill_beats++;
        end
`ifdef RAM_SDRAM
        // a RAM write the bridge accepted: the signature check (the chip
        // model stores it when it drains)
        if (mem_req && mem_memsel == 0 && mem_write && sdr_ack_w) begin
            write_ram({mem_addr, 2'b00}, mem_be, mem_wdata);
            transfers++;
        end
        if (mem_req && mem_memsel == 1 && !mem_ack) begin
`else
        if (mem_req && mem_memsel != 2 && !mem_ack) begin
`endif
            if (delay_left < delay_cycles) delay_left <= delay_left + 1;
            else begin
                delay_left <= 0;
                ram_ack <= 1;
                transfers++;
                if (mem_memsel > 1) $fatal(1, "Unexpected memory select %d", mem_memsel);
                if (mem_write) begin
                    if (mem_memsel == 0) write_ram({mem_addr, 2'b00}, mem_be, mem_wdata);
                end
                else begin
                    ram_rdata <= read32(mem_memsel == 1, {mem_addr, 2'b00});
                    if (mem_memsel == 1) begin
                        rom_line_valid <= retain;
                        rom_line_tag <= mem_addr[22:4];
                        for (integer i = 0; i < 4; i++)
                            rom_line_data[127-i*32 -: 32] <= read32(1, {mem_addr[31:4],4'd0} + i*4);
                    end
                    else begin
                        line_valid <= retain;
                        line_tag <= mem_addr[26:4];
                        for (integer i = 0; i < 4; i++)
                            line_data[127-i*32 -: 32] <= read32(0, {mem_addr[31:4],4'd0} + i*4);
                    end
                end
            end
        end
    end
end

// Device ordering behind posted VRAM stores: count the VRAM writes that
// reach the port (direct pulses and adapter beats), and at each MEMCjr
// holding-latch write (the marker) require exactly the stores the program
// issued before it.  Marker 0 is the bank setup, before any VRAM store.
// The CPU splits a misaligned store the 68040 way: the long at $F9009109
// is byte+word+byte, three writes; the word at $F9009113 two; CAS one.
// +VRAM_LOG lists every write.
integer vram_writes = 0, vram_marker = 0;
integer vram_marker_expect [0:2] = '{0, 35, 45};
always @(posedge clk) begin
    if (!nreset) begin
        vram_writes <= 0; vram_marker <= 0;
    end
    else begin
        if (mem_vram_wp || (mem_req && mem_memsel == 2 && mem_write && mem_ack)) begin
            vram_writes <= vram_writes + 1;
            if ($test$plusargs("VRAM_LOG"))
                $display("VRAM write %0d: %h be=%b data=%h %s", vram_writes,
                         {mem_addr, 2'b00}, mem_be, mem_wdata, mem_vram_wp ? "direct" : "beat");
        end
        if (dut.bus_req && dut.bus_ack && dut.bus_write && dut.bus_addr == 'h5000E07C &&
            !$test$plusargs("PROFILE")) begin
            if (vram_marker > 2 || vram_writes != vram_marker_expect[vram_marker])
                $fatal(1, "Device write %0d passed VRAM stores: %0d written, %0d expected",
                       vram_marker, vram_writes, vram_marker > 2 ? -1 : vram_marker_expect[vram_marker]);
            vram_marker <= vram_marker + 1;
        end
    end
end

task automatic emit16(input [15:0] v);
    rom[pc] = v[15:8]; rom[pc+1] = v[7:0]; pc += 2;
endtask
task automatic emit32(input [31:0] v);
    emit16(v[31:16]); emit16(v[15:0]);
endtask
task automatic store(input [31:0] a, input [31:0] v);
    emit16('h23FC); emit32(v); emit32(a); // MOVE.L #v,(a).L
endtask
task automatic check_read(input [31:0] a, input [31:0] v);
    emit16('h2039); emit32(a); // MOVE.L (a).L,D0
    emit16('h23C0); emit32('h100 + signature_slot*4);
    expected[signature_slot] = v;
    signature_slot++;
endtask

`include "tests/support/cpu040_profile.svh"

initial begin
    for (integer i = 0; i < 65536; i++) rom[i] = 0;
    if ($test$plusargs("PROFILE")) begin
        run_profile();
        $finish;
    end
    pc = 0; emit32('h7000); emit32('h40800400);
    pc = 'h400;
    emit16('hF4D8); // CINVA BC: reset preserves cache contents.
    store('h1000, 'h11223344);
    check_read('h00101000, 'h11223344);
    check_read('h00201000, 'h11223344);
    emit16('h13FC); emit16('h00A5); emit32('h1001); // MOVE.B #$A5,$1001
    emit16('h33FC); emit16('hB6C7); emit32('h1002); // MOVE.W #$B6C7,$1002
    check_read('h1000, 'h11A5B6C7);
    store('h100F, 'h89ABCDEF);
    check_read('h100F, 'h89ABCDEF);
    check_read('h0C000000, 0);
    // Set bank 0 mode 1: all four soldered megabytes are addressable.
    store('h5000E07C, 'h10);
    store('h5000E004, 0);
    check_read('h5000E07C, 'h10);
    store('h00101000, 'h55667788);
    check_read('h00101000, 'h55667788);
    check_read('h1000, 'h11A5B6C7);
    store('h2000, 'hCAFEBABE);
    store('h68, 'h40800800); // level 2 autovector
    store('h7C, 'h40800900); // level 7 autovector
    emit16('h203C); emit32('h80008000);
    emit16('h4E7B); emit16('h0002); // MOVEC D0,CACR
    check_read('h2000, 'hCAFEBABE);
    check_read('h2000, 'hCAFEBABE);
    store('h2000, 'hDEADBEEF);
    check_read('h2000, 'hDEADBEEF);

    // VRAM stores, after the Quadra 800's adapter cases (written for its
    // posted VRAM stores, which this core no longer has; the ordering
    // checks still hold).  A MEMCjr holding-latch write ($5000E07C, the value it already
    // has) is the device marker: every VRAM write before it must have
    // reached the VRAM port by then (vram_marker_expect, checked below).
    emit16('h41F9); emit32('hF9009000);       // LEA $F9009000,A0
    emit16('h323C); emit16(31);               // MOVE.W #31,D1
    emit16('h203C); emit32('h10203040);       // MOVE.L #$10203040,D0
    emit16('h20C0);                           // MOVE.L D0,(A0)+
    emit16('h5280);                           // ADDQ.L #1,D0
    emit16('h51C9); emit16(16'hFFFA);         // DBF D1,*-4
    check_read('hF9009000, 'h10203040);
    check_read('hF9009040, 'h10203050);
    check_read('hF900907C, 'h1020305F);
    // byte and word stores merging into a posted longword, then a device
    store('hF9009100, 'h11223344);
    emit16('h13FC); emit16('h00AA); emit32('hF9009101); // MOVE.B #$AA,abs
    emit16('h33FC); emit16('hBBCC); emit32('hF9009102); // MOVE.W #$BBCC,abs
    store('h5000E07C, 'h10);                  // marker 1: 32 + 3 stores
    check_read('hF9009100, 'h11AABBCC);
    // a locked RMW behind an ordinary queued store
    store('hF9009100, 'h12345678);
    emit16('h41F9); emit32('hF9009100);       // LEA $F9009100,A0
    emit16('h203C); emit32('h12345678);       // MOVE.L #$12345678,D0
    emit16('h223C); emit32('h89ABCDEF);       // MOVE.L #$89ABCDEF,D1
    emit16('h0ED0); emit16('h0040);           // CAS.L D0,D1,(A0)
    check_read('hF9009100, 'h89ABCDEF);
    // stores crossing a longword keep the precise path (split into beats)
    store('hF9009110, 0);
    store('hF9009114, 0);
    store('hF9009109, 'hCAFEBABE);
    check_read('hF9009109, 'hCAFEBABE);
    emit16('h33FC); emit16('h4321); emit32('hF9009113); // MOVE.W #$4321,abs
    check_read('hF9009110, 'h00000043);
    check_read('hF9009114, 'h21000000);
    // cache maintenance right after a posted store, then a device
    store('hF9009100, 'h55667788);
    emit16('hF478);                           // CPUSHA DC
    store('h5000E07C, 'h10);                  // marker 2
    check_read('hF9009100, 'h55667788);
    wait_pc = 'h40800000 + pc;
    emit16('h4E72); emit16('h2000); // STOP, allow interrupts
    check_read('h2100, 'h12345678);
    done_pc = 'h40800000 + pc;
    emit16('h4E72); emit16('h2700);
    emit16('h60FA); // BRA back to the STOP
    expected_count = signature_slot;
    pc = 'h800;
    store('h2100, 'h12345678);
    emit16('h4E73); // RTE
    pc = 'h900;
    emit16('h4E73); // RTE

    // Repeat with platform retained lines, delayed memory and FIFO backpressure.
    for (integer run = 0; run < 2; run++) begin
        nreset = 0; irq = 7;
        repeat (8) @(negedge clk);
        for (integer i = 0; i < 4194304; i++) ram[i] = 0;
        signatures = 0; transfers = 0; posts = 0;
        vector_reads = 0; irq_reads = 0; fill_beats = 0; cache_reads = 0;
        retain = (run != 0); delay_cycles = run*3;
        nreset = 1;
        wait (dut.cpu_instruction_pc == wait_pc);
        repeat (40) @(negedge clk);
        if (overlay || signatures != expected_count-1 || vector_reads != 2)
            $fatal(1, "Overlay/reset execution incomplete");
        if (dut.cpu.cpu.cacr != 'h80008000 || fill_beats == 0 || cache_reads != 4)
            $fatal(1, "Cache fill/hit checks failed: beats=%0d reads=%0d", fill_beats, cache_reads);
        // Block posted stores while the interrupt handler writes RAM.
        room = 0; irq = 3'b101;
        wait (irq_reads == 1);
        @(negedge clk); irq = 7;
        wait (dut.bus_req && dut.bus_write && dut.bus_addr == 'h2100 && dut.bus_ack);
        @(negedge clk); room = 1;
        wait (dut.cpu_instruction_pc == done_pc);
        repeat (40) @(negedge clk);
        if (signatures != expected_count || irq_reads != 1)
            $fatal(1, "Interrupt/RTE execution incomplete");
        // The OSD's NMI, with the mask at 7: one interrupt a press.
        nmi_reads = 0;
        for (integer press = 1; press <= 2; press++) begin
            nmi_button = 1;
            wait (nmi_reads == press);
            repeat (20) @(negedge clk);
            if (dut.nmi_req) $fatal(1, "NMI held past its acknowledge");
            repeat (2000) @(negedge clk);
            nmi_button = 0;
            repeat (20) @(negedge clk);
            if (nmi_reads != press) $fatal(1, "%0d NMIs for %0d presses", nmi_reads, press);
        end
        if (vram_marker != 3)
            $fatal(1, "Saw %0d of 3 device markers", vram_marker);
        if (run == 0) plain_transfers = transfers;
        else if (transfers >= plain_transfers)
            $fatal(1, "Retained lines did not reduce platform reads");
        $display("PASS: CPU040 machine run %0d: %0d signatures, %0d memory beats, %0d posted writes",
                 run, signatures, transfers, posts);
        runs++;
    end
    $display("PASS: CPU040 MEMCjr execution, overlay, aliases, lanes, split access, caches, IRQ/RTE, NMI and reset (%0d runs)", runs);
    $finish;
end

initial begin
    if ($test$plusargs("PROFILE")) #40000000;
    else #4000000;
    $fatal(1, "Machine timeout: PC=%h bus=%h req=%b signatures=%0d irq_reads=%0d",
           dut.cpu_instruction_pc, dut.bus_addr, dut.bus_req, signatures, irq_reads);
end
endmodule
