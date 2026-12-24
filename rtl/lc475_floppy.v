// lc475_floppy.v - the LC 475's floppy: the SWIM2 (lc475_swim2.v), the
// internal SuperDrive (se30_fdhd.v), and the SE/30 core's image chain -
// loader, track encoder, written-track decoder, SD writer - on the SDRAM
// through se30_flp_dkmux and lc475_flp_sdram.  The SE/30 modules are
// copied from the SE/30 core (MacSE30_MiSTer, dev 13ba5da), with BASE 0:
// lc475_flp_sdram places word 0 at the image region.  All are unchanged
// but se30_fdhd.v, whose RD bit is taken two clocks after the cell starts
// (the track buffer's latency) rather than at the next c16_en: at 25 MHz
// c16_en can come on consecutive clocks.  On the SE/30 (2 clk per FCLK)
// the two are the same clock; the SE/30 repo keeps its own version.
//
// THE CLOCK
//   The SWIM2's Clockin and the drive's FCLK: 15.6672 MHz, an enable from
//   clk_sys (25 MHz) by rate_enable - each enable one Clockin, the average
//   exact, the edges on clk_sys (40 ns), well inside the SWIM2's windows.
//
// THE BOARD (OUR READING - no LC 475 schematic)
//   RDDATA and SENSE: the drive has one RD line (se30_fdhd: sense, the
//   status bit or the data); both SWIM2 inputs take it.  The ROM reads the
//   status on handshake bit 3 (SENSE, $4086ED00) and the data through the
//   FIFO (RDDATA).
//   SEL: the drive's head and register select.  The ROM sets it two ways
//   at once - VIA1 PA5 and the SWIM2's mode bit 5, the Hedsel pin
//   ($4086ECCA with $40871CD8) - so either wiring reads the same; here it
//   is Hedsel (VIA1's port A is not brought out in this core).
//   The phase lines: an input line reads 1 (its pull-up).  One drive, on
//   Enabl1/; Enabl2/ has nothing (an absent drive's RD reads 1).
//
// RESETS
//   The chain and the drive run on the PLL's lock, not the machine's reset:
//   a reset keeps the disk in (se30_fdhd: "the drive is not on RESET*").
//   The SWIM2 is on the machine's reset.  mac_reset_n also lets the loader
//   load a mount held over a disk the Mac had not ejected.

`timescale 1ns/1ps

module lc475_floppy (
  input         clk,
  input         pll_locked,
  input         mac_reset_n,

  input         sel,                   // one clk per access
  input         write,
  input   [2:0] addr,
  input   [7:0] wdata,
  output  [7:0] rdata,

  input         img_mounted,
  input  [63:0] img_size,
  input         img_readonly,
  input         write_en,              // the OSD's Floppy Write, live
  output [31:0] sd_lba,
  output        sd_rd,
  output        sd_wr,
  input         sd_ack,
  input   [7:0] sd_buff_addr,
  input  [15:0] sd_buff_dout,
  input         sd_buff_wr,
  output [15:0] sd_buff_din,

  input  [15:0] sdram_sz,
  input         init,
  input         cpu_req,
  input         cpu_we,
  input  [26:2] cpu_addr,
  input   [3:0] cpu_be,
  input  [31:0] cpu_wdata,
  output        cpu_ack,
  output [31:0] cpu_rdata,
  output        beat_req,
  output        beat_we,
  output [26:2] beat_addr,
  output  [3:0] beat_be,
  output [31:0] beat_wdata,
  input         beat_ack,
  input  [31:0] beat_rdata,
  input         beat_busy,
  input         beat_line_pending
);

  wire flp_reset_n = pll_locked;
  wire c16_en;
  rate_enable #(.CLK_HZ(25_000_000), .RATE_HZ(15_667_200)) c16 (
    .clk(clk), .nreset(flp_reset_n), .ce(1'b1), .tick(c16_en));

  // ------------------------------------------------------- the SWIM2
  wire [3:0] ph_out, ph_oe;
  wire [3:0] ph_pin = (ph_oe & ph_out) | ~ph_oe;
  wire       enbl1_n, enbl2_n, hdsel, wrdata, wrreq_n, rd;
  lc475_swim2 swim (
    .clk(clk), .c16_en(c16_en), .reset_n(mac_reset_n && flp_reset_n),
    .sel(sel), .strobe(sel), .rw(!write), .rs(addr), .wdata(wdata), .rdata(rdata),
    .ph_out(ph_out), .ph_oe(ph_oe), .ph_in(ph_pin),
    .enbl1_n(enbl1_n), .enbl2_n(enbl2_n), .motoen_n(), .hdsel(hdsel), .sel35(),
    .rddata(rd), .sense(rd), .wrdata(wrdata), .wrreq_n(wrreq_n), .dat1byte());

  // ------------------------------------------------------- the drive
  wire        disk_in, img_ds, img_800k, img_tags, img_mfm, img_hd, flp_readonly, flp_loading, disk_eject;
  wire  [6:0] disk_cyl, trk_cyl;
  wire        trk_valid, trk_side, trk_bit;
  wire [17:0] trk_addr;
  wire        trk_we, trk_wbit, arc_done, arc_side, arc_whole;
  wire [17:0] trk_cells, arc_start, arc_end;
  wire        drv_sense;
  assign rd = enbl1_n ? 1'b1 : drv_sense;

  // /WRTPRT, which also gates the drive's recording.  A change of write_en
  // waits for 0.67 s with nothing recorded, so it never cuts into a write;
  // the chain behind the drive follows the image's own flag, so what was
  // recorded before a change to Off still reaches the card.
  reg         flp_write = 0;
  reg  [23:0] flp_quiet = 24'hFFFFFF;
  always @(posedge clk) begin
    if (trk_we) flp_quiet <= 0;
    else if (!(&flp_quiet)) flp_quiet <= flp_quiet + 1'd1;
    else flp_write <= write_en;
  end

  se30_fdhd drive (
    .clk(clk), .c16_en(c16_en), .reset_n(flp_reset_n),
    .enbl_n(enbl1_n), .ph(ph_pin), .sel(hdsel),
    .sense(drv_sense), .disk_in(disk_in), .eject(disk_eject),
    .cyl(disk_cyl), .trk_cyl(trk_cyl), .trk_valid(trk_valid), .trk_addr(trk_addr), .trk_side(trk_side), .trk_bit(trk_bit),
    .hd(img_hd), .wprot(flp_readonly || !flp_write), .wrreq_n(wrreq_n), .wrdata(wrdata),
    .trk_we(trk_we), .trk_wbit(trk_wbit), .trk_cells(trk_cells),
    .arc_done(arc_done), .arc_side(arc_side), .arc_start(arc_start), .arc_end(arc_end), .arc_whole(arc_whole),
    .dbg());

  // ------------------------------------------------- the image chain
  wire        ld_req, ld_ack, en_req, en_ack, de_req, de_ack, wr_req, wr_ack, cm_done, cm_ready;
  wire [23:0] ld_addr, en_addr, de_addr, wr_addr;
  wire [15:0] ld_wdata, en_rdata, de_wdata, wr_rdata;
  wire        enc_hold, enc_idle, dec_bit, ds_eff, flp_dc42;
  wire [18:0] dec_addr;
  wire  [5:0] hdr_addr;
  wire [15:0] hdr_data;
  wire [12:0] flp_blks;
  wire [11:0] cm_blk;
  wire [31:0] rd_lba, wr_lba;
  wire        dk_req, dk_we, dk_ack;
  wire [23:0] dk_addr;
  wire [15:0] dk_wdata, dk_rdata;

  assign sd_lba = sd_wr ? wr_lba : rd_lba;

  se30_flp_loader #(.BASE(24'h000000)) loader (
    .clk(clk), .reset_n(flp_reset_n),
    .img_mounted(img_mounted), .img_size(img_size), .img_readonly(img_readonly),
    .sd_lba(rd_lba), .sd_rd(sd_rd), .sd_ack(sd_ack),
    .sd_buff_addr(sd_buff_addr), .sd_buff_dout(sd_buff_dout), .sd_buff_wr(sd_buff_wr),
    .mem_req(ld_req), .mem_addr(ld_addr), .mem_wdata(ld_wdata), .mem_ack(ld_ack),
    .eject(disk_eject), .mac_reset_n(mac_reset_n),
    .disk_in(disk_in), .img_ds(img_ds), .img_800k(img_800k), .img_tags(img_tags),
    .img_mfm(img_mfm), .img_hd(img_hd),
    .readonly(flp_readonly), .loading(flp_loading),
    .hdr_addr(hdr_addr), .hdr_data(hdr_data), .is_dc42(flp_dc42), .file_blks(flp_blks),
    .dbg());

  se30_flp_encoder #(.BASE(24'h000000)) encoder (
    .clk(clk), .reset_n(flp_reset_n),
    .disk_in(disk_in), .img_ds(ds_eff), .img_tags(img_tags), .img_800k(img_800k),
    .img_mfm(img_mfm), .img_hd(img_hd),
    .cyl(disk_cyl), .trk_cyl(trk_cyl), .trk_valid(trk_valid),
    .trk_addr(trk_addr), .trk_side(trk_side), .trk_bit(trk_bit),
    .trk_we(trk_we), .trk_wbit(trk_wbit), .hold(enc_hold), .dec_addr(dec_addr), .dec_bit(dec_bit), .enc_idle(enc_idle),
    .mem_req(en_req), .mem_addr(en_addr), .mem_rdata(en_rdata), .mem_ack(en_ack),
    .dbg());

  se30_flp_decoder #(.BASE(24'h000000)) decoder (
    .clk(clk), .reset_n(flp_reset_n),
    .disk_in(disk_in), .loading(flp_loading), .write_ok(!flp_readonly),
    .img_ds(img_ds), .img_800k(img_800k), .img_tags(img_tags), .img_mfm(img_mfm), .img_hd(img_hd), .ds_eff(ds_eff),
    .arc_done(arc_done), .arc_side(arc_side), .arc_start(arc_start), .arc_end(arc_end),
    .arc_whole(arc_whole), .trk_cells(trk_cells), .cyl(disk_cyl),
    .dec_addr(dec_addr), .dec_bit(dec_bit), .enc_idle(enc_idle), .hold(enc_hold),
    .mem_req(de_req), .mem_addr(de_addr), .mem_wdata(de_wdata), .mem_ack(de_ack),
    .cm_done(cm_done), .cm_blk(cm_blk), .cm_ready(cm_ready),
    .dbg());

  se30_flp_sdwriter #(.BASE(24'h000000)) sdwriter (
    .clk(clk), .reset_n(flp_reset_n),
    .img_mounted(img_mounted), .loading(flp_loading), .write_ok(!flp_readonly),
    .dc42(flp_dc42), .img_tags(img_tags), .img_800k(img_800k), .file_blks(flp_blks),
    .cm_done(cm_done), .cm_blk(cm_blk), .cm_ready(cm_ready),
    .flush_req(disk_eject),
    .hdr_addr(hdr_addr), .hdr_data(hdr_data),
    .mem_req(wr_req), .mem_addr(wr_addr), .mem_rdata(wr_rdata), .mem_ack(wr_ack),
    .sd_lba(wr_lba), .sd_wr(sd_wr), .sd_ack(sd_ack),
    .sd_buff_addr(sd_buff_addr), .sd_buff_din(sd_buff_din),
    .busy(), .dbg());

  se30_flp_dkmux dkmux (
    .clk(clk), .reset_n(flp_reset_n),
    .ld0_req(ld_req), .ld0_addr(ld_addr), .ld0_wdata(ld_wdata), .ld0_ack(ld_ack),
    .en0_req(en_req), .en0_addr(en_addr), .en0_rdata(en_rdata), .en0_ack(en_ack),
    .ld1_req(1'b0), .ld1_addr(24'd0), .ld1_wdata(16'd0), .ld1_ack(),
    .en1_req(1'b0), .en1_addr(24'd0), .en1_rdata(), .en1_ack(),
    .de0_req(de_req), .de0_addr(de_addr), .de0_wdata(de_wdata), .de0_ack(de_ack),
    .wr0_req(wr_req), .wr0_addr(wr_addr), .wr0_rdata(wr_rdata), .wr0_ack(wr_ack),
    .de1_req(1'b0), .de1_addr(24'd0), .de1_wdata(16'd0), .de1_ack(),
    .wr1_req(1'b0), .wr1_addr(24'd0), .wr1_rdata(), .wr1_ack(),
    .dk_req(dk_req), .dk_we(dk_we), .dk_addr(dk_addr), .dk_wdata(dk_wdata), .dk_rdata(dk_rdata), .dk_ack(dk_ack));

  lc475_flp_sdram sdram (
    .clk(clk), .init(init), .sdram_sz(sdram_sz),
    .cpu_req(cpu_req), .cpu_we(cpu_we), .cpu_addr(cpu_addr), .cpu_be(cpu_be), .cpu_wdata(cpu_wdata),
    .cpu_ack(cpu_ack), .cpu_rdata(cpu_rdata),
    .dk_req(dk_req), .dk_we(dk_we), .dk_addr(dk_addr), .dk_wdata(dk_wdata), .dk_rdata(dk_rdata), .dk_ack(dk_ack),
    .beat_req(beat_req), .beat_we(beat_we), .beat_addr(beat_addr), .beat_be(beat_be), .beat_wdata(beat_wdata),
    .beat_ack(beat_ack), .beat_rdata(beat_rdata), .beat_busy(beat_busy), .beat_line_pending(beat_line_pending));

endmodule
