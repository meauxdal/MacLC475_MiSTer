//============================================================================
//  iosb — the Quadra 800's I/O ASIC on the machine beat port.
//
//  Stage 2 scope (MAME iosb.cpp / pseudovia.cpp as reference): VIA1 (real
//  6522 at $50000000, 512-byte register stride, byte replicated across the
//  lanes), the quadra pseudo-VIA at $50002000 (ports + IFR/IER only, no
//  timers), the IOSB config registers at $50018000, the $A55A2BAD ID at
//  $5FFF0000, and the 3-level interrupt scheme (SCC=4, VIA2=2, VIA1=1).
//  Optional SWIM II uses the external floppy register port below.
//
//  Beat slave: sel is held until the single-cycle ack; rdata valid at ack.
//============================================================================

module iosb
#(
	parameter CDROM     = 1,        // 0 = no CD-ROM target (see rtl/ncr53c96.sv)
	parameter SYS_CLK_HZ = 25_000_000,
	// Escape hatch for a wedged pseudo-DMA beat (A_SDMA).  ce is tied high at
	// 25 MHz, so 2^18 ~ 10.5 ms: orders of magnitude longer than a legitimate
	// DRQ latency (a byte arrives in microseconds), and ~8x SHORTER than the
	// AP040 core's own 2^21 stall watchdog in wombat_cpu.sv.  That ordering is
	// the point -- the fault is reported here, with the bus released, instead
	// of surfacing as an unrecoverable core stall.  See the A_SDMA comment.
	//
	// This budget only covers IDLE waiting: the counter is frozen while a
	// platform block transfer is outstanding, because SD latency dwarfs it.
	// Do not "fix" a spurious timeout by growing this -- past 2^21 the core
	// watchdog wins and the deadlock this exists to break comes back.
	parameter SDMA_TIMEOUT_BITS = 18
)
(
	input         clk,
	input         nreset,
	// Board model strap, latched by the top level under reset: 0 = LC 475
	// ($A55A2221), 1 = Quadra 605 ($A55A2225).  On the real board this is the
	// J118 jumper; the two machines are otherwise the same hardware.
	input         board_q605,
	// The 68040's RSTO (RESET instruction), low for 512 bus clocks.  On the
	// real board it resets the I/O chips but not Cuda, the memory controller
	// or the disks.  NetBSD reboots by jumping to ROM+$90, whose RESET must
	// put VIA1 back to inputs (Cuda's TIP/BYTEACK idle) and quiet the EASC
	// and SCC, or the ROM hangs before the chime.
	input         cpu_rsto_n,
	input         cuda_power_reset_n,
	input         cuda_host_reset_n,
	output        cuda_reset_n,
	output        cuda_storage_ready,
	input         ce,

	// beat slave (offset within $50000000-$5FFFFFFF)
	input         sel,
	input         write,
	input  [27:2] addr,
	input   [3:0] be,
	input  [31:0] wdata,
	output reg [31:0] rdata,
	output reg    ack,
	// Asserted with the ack that releases a TIMED-OUT pseudo-DMA beat, so the
	// bus adapter can turn it into a bus error instead of returning junk data.
	output reg    sdma_fault,

`ifdef SWIM2
	output        floppy_sel,
	output        floppy_write,
	output  [2:0] floppy_addr,
	output  [7:0] floppy_wdata,
	input   [7:0] floppy_rdata,
`endif

	// device interrupt lines (stage 3+ sources; quiet today)
	input         vbl_irq,
	input         sonic_irq,       // built-in Ethernet (rtl/sonic_mbx.sv): slot $9, VIA2 port A bit 0
	input         scsi_irq,
	input         scsi_drq,
	input         asc_irq,

	// SCC (Zilog 85C30) serial pins.  The chip itself is instantiated in this
	// module.  On real hardware it is NOT inside the IOSB -- MAME wires it
	// straight into the CPU map at $5000C000 (macquadra800.cpp:163) -- but on
	// this core every $5xxxxxxx beat already lands here, so this is where the
	// bus adapter belongs.  Channel A = modem port, channel B = printer port.
	input         scc_rxd_a,
	output        scc_txd_a,
	input         scc_cts_a,
	output        scc_rts_a,
	input         scc_rxd_b,
	output        scc_txd_b,

	output  [2:0] ipl_n,           // active-low to the CPU

	output signed [15:0] audio_l,
	output signed [15:0] audio_r,
	// CD audio PCM from the SCSI CD-ROM target (mixed at the top level)
	output signed [15:0] cd_snd_l,
	output signed [15:0] cd_snd_r,

	// SCSI disk on the MiSTer block-device interface
	// three SCSI targets (ID 0/1 disks, ID 3 CD-ROM): see rtl/ncr53c96.sv
	input   [2:0] img_mounted,
	input  [63:0] img_size,
	output [31:0] io_lba,
	output  [2:0] io_rd,
	output  [2:0] io_wr,
	output  [5:0] io_blk_cnt,           // blocks - 1 the CD-DA frame fetch wants (else 0)
	input   [2:0] io_ack,
	input  [12:0] sd_buff_addr,
	input  [15:0] sd_buff_dout,
	output [15:0] sd_buff_din,
	input         sd_buff_wr,

	// ADB input devices
	input  [10:0] ps2_key,
	input  [24:0] ps2_mouse,
	output [63:0] debug_adb_mouse,
	output [63:0] debug_adb_host,
	output [31:0] debug_scc,        // se30_scc dbg: {accesses, ptr, /INT, MIE, IP, RR0 B}

	// Unix seconds from the HPS to CUDA
	input  [32:0] timestamp,
	// CUDA PRAM image host port: one hps_io WIDE word per
	// index, load at core start, save when the guest has written PRAM
	input         pram_h_we,
	input   [6:0] pram_h_addr,
	input  [15:0] pram_h_wdata,
	output [15:0] pram_h_rdata,
	output        pram_wr_stb,

	// DEBUG: the bus adapter's fault channel, so the SCSI trace below can
	// report WHERE a driver went when it did not reach this chip.
	input         stall_flt,            // the CPU's stall watchdog fired (tracer "W")
	input         berr_active,
	input  [31:2] berr_addr
);

localparam A_IDLE = 3'd0, A_VIA = 3'd1, A_CAPTURE = 3'd2, A_SDMA = 3'd3,
           A_ASC = 3'd4, A_SCC_ACC = 3'd5, A_SCC_REL = 3'd6;
reg [2:0] astate;
wire easc_irq;
wire       ncr_irq, ncr_drq;
wire [7:0] wbyte;


//----------------------------------------------------------------------------
// E-clock enables and the 60.15 Hz tick
//----------------------------------------------------------------------------
reg        ephase;
wire       e_pulse;
wire       e_rising  = e_pulse && !ephase;
wire       e_falling = e_pulse &&  ephase;

reg        tick_60hz;
wire       tick_pulse;

// The I/O chips' reset: the machine's, or the CPU's RESET instruction.
wire io_nreset = nreset && cpu_rsto_n;

rate_enable #(.CLK_HZ(SYS_CLK_HZ), .RATE_HZ(1_566_720)) via_rate (
	.clk(clk), .nreset(nreset), .ce(ce), .tick(e_pulse)
);
// 120.3 edges per second: scale both frequencies to retain the fraction.
rate_enable #(.CLK_HZ(SYS_CLK_HZ * 10), .RATE_HZ(1203)) ca1_rate (
	.clk(clk), .nreset(nreset), .ce(ce), .tick(tick_pulse)
);

always @(posedge clk) begin
	if (!nreset) begin
		ephase <= 0;
		tick_60hz <= 0;
	end else begin
		if (e_pulse) ephase <= ~ephase;
		if (tick_pulse) tick_60hz <= ~tick_60hz;
	end
end

// VIA1: CUDA TIP/TACK/TREQ on PB5/PB4/PB3 and serial on CB1/CB2.
reg        via1_ren, via1_wen;
reg  [3:0] via1_addr;
reg  [7:0] via1_din;
wire [7:0] via1_dout;
wire       via1_irq;
wire [7:0] via1_pbo, via1_pbt;

wire cuda_tip = !via1_pbt[5] || via1_pbo[5];
wire cuda_tack = !via1_pbt[4] || via1_pbo[4];
wire cuda_treq, cuda_cb1, cuda_cb2, cuda_nmi_n;
wire via1_cb2_out, via1_cb2_oe;
wire adb_line, adb_release;
cuda_board #(.CLK_HZ(SYS_CLK_HZ), .HOST_STORAGE(1)) cuda (
	.clk(clk), .power_reset_n(cuda_power_reset_n), .ce(1'b1),
	.timestamp(timestamp), .pram_h_we(pram_h_we), .pram_h_addr(pram_h_addr),
	.pram_h_wdata(pram_h_wdata), .pram_h_rdata(pram_h_rdata),
	.pram_wr_stb(pram_wr_stb), .storage_ready(cuda_storage_ready),
	.tip(cuda_tip), .tack(cuda_tack),
	.via_data_release(!via1_cb2_oe || via1_cb2_out), .adb_device_release(adb_release),
	.adb_power_n(1'b1), .fast_reset_n(1'b1), .external_reset_n(cuda_host_reset_n),
	.external_nmi_n(1'b1), .iic_data_release(1'b1), .adb_line(adb_line),
	.treq(cuda_treq), .via_clock(cuda_cb1), .via_data(cuda_cb2),
	.reset_n(cuda_reset_n), .nmi_n(cuda_nmi_n), .iic_data(), .iic_clock()
);
wire [15:0] debug_mouse_listen;
wire [31:0] via1_irq_state;
reg [7:0] debug_sr_reads;
reg [31:0] debug_sr_data;
assign debug_adb_host = {debug_mouse_listen, debug_sr_reads, via1_irq_state[31:24], debug_sr_data};
always @(posedge clk) begin
	if (!cuda_power_reset_n) begin
		debug_sr_reads <= 0;
		debug_sr_data <= 0;
	end else if (e_falling && via1_ren && via1_addr == 4'hA) begin
		debug_sr_reads <= debug_sr_reads + 1'b1;
		debug_sr_data <= {debug_sr_data[23:0],via1_dout};
	end
end
adb_device #(.CLK_HZ(SYS_CLK_HZ)) adb_devices (
	.clk(clk), .reset(!cuda_power_reset_n), .host_line(adb_line),
	.dev_line(adb_release), .ps2_key(ps2_key), .ps2_mouse(ps2_mouse),
	.debug_mouse(debug_adb_mouse), .debug_mouse_listen(debug_mouse_listen)
);

via6522 via1 (
	.clock     (clk),
	.rising    (e_rising),
	.falling   (e_falling),
	.timer_tick(e_falling),        // T1/T2 count at the 783 kHz E rate
	.reset     (!io_nreset),

	.addr      (via1_addr),
	.wen       (via1_wen),
	.ren       (via1_ren),
	.data_in   (via1_din),
	.data_out  (via1_dout),

	.phi2_ref  (),

	.port_a_o  (),
	.port_a_t  (),
	.port_a_i  (8'h12),
	.port_b_o  (via1_pbo),
	.port_b_t  (via1_pbt),
	.port_b_i  ({2'b11, cuda_tip, cuda_tack, cuda_treq, 3'b111}),

	.ca1_i     (tick_60hz),
	.ca2_o     (),
	.ca2_i     (1'b1),
	.ca2_t     (),
	.cb1_o     (),
	.cb1_i     (cuda_cb1),
	.cb1_t     (),
	.cb2_o     (via1_cb2_out),
	.cb2_i     (cuda_cb2),
	.cb2_t     (via1_cb2_oe),
	.ca2_lvl_i (1'b0),
	.cb2_lvl_i (1'b0),

	.irq       (via1_irq),
	.dbg_irq_state (via1_irq_state),
	.sr_active (),

	.sr_ext_complete (1'b0),
	.sr_ext_load     (1'b0),
	.sr_ext_data     (8'd0)
);

//----------------------------------------------------------------------------
// VIA2 — quadra pseudo-VIA (MAME quadra_pseudovia_device): ports and
// IFR/IER only.  IFR bits: 0 SCSI DRQ, 1 any-slot (VBL/NuBus/SONIC via
// nubus_irqs), 3 SCSI IRQ, 4 ASC (latched).  Port A reads the active-low
// per-source slot status.
//----------------------------------------------------------------------------
reg  [7:0] via2_ifr;      // bit 7 = summary, computed below
reg  [7:0] via2_ier;
wire [7:0] nubus_irqs = {1'b1, ~vbl_irq, 5'b11111, ~sonic_irq};  // bit 6 = internal video (QEMU VIA2_NUBUS_IRQ_INTVIDEO); 5:1 = slots E..A idle; 0 = slot $9, the SONIC (MAME via2_irq_w<0x01>)
wire       slot_any   = (nubus_irqs & 8'h79) != 8'h79;

reg vbl_d, scsi_d, drq_d, asc_d, slot_d;
// The ASC interrupt: the port comes in from lc475.sv (tied 0 there) and
// the real source is the EASC below. Without it the Sound Manager fills the
// FIFO once and is never told to refill, so a sound plays for 1024 samples
// (46 ms) and stops.
wire asc_irq_i = asc_irq | easc_irq;


wire scsi_irq_i = scsi_irq | ncr_irq;
wire scsi_drq_i = scsi_drq | ncr_drq;
wire via2_active = |(via2_ifr[6:0] & via2_ier[6:0] & 7'h1b);
// Bit 0 (SCSI DREQ) reads as a LIVE LEVEL, not as the latched flag.
//
// On this machine DREQ is not an interrupt source that anyone acknowledges;
// it is a status line drivers spin on.  The Quadra 800 ROM polls it at
// $408D1988 / $408D1FA8 and never writes it back, and A/UX's c94 PDMA loop
// does the same -- read the IFR long, mask, spin up to a million times
// (docs/scsi/aux-c94-driver.md).  QEMU patched mac_via for exactly this,
// presenting the bit live rather than latched.
//
// The latched copy below still follows the level, but an IFR write-1-to-clear
// (bit 0 is inside the $1b mask) would knock it down while DRQ was still
// asserted, and the edge-detect can only put it back when DRQ CHANGES -- so a
// driver that acknowledges the whole IFR word mid-transfer would spin its
// DREQ poll out and give up.  rtl-gap-analysis.md item 11 asked for this to
// be verified; it was reachable.  The latched bit is left driving via2_active
// so interrupt behaviour is untouched.
wire [7:0] via2_ifr_r = {via2_active, via2_ifr[6:1], scsi_drq_i};

//----------------------------------------------------------------------------
// IOSB config registers: 16-bit scratch at 256-byte strides, readback only
// (reg 2 also times Turbo SCSI pseudo-DMA — consumed in stage 3)
//----------------------------------------------------------------------------
// Scratch storage lives in MLABs (the register-file pattern: no reset,
// asynchronous read) instead of 512 flops with a 32:1 mux; a valid bit per
// slot gives the reset readback without a reset
// loop over the array, which would keep it in registers.  2026-09-25.
(* ramstyle = "MLAB, no_rw_check" *) reg [7:0] iosb_regs_hi [0:31];
(* ramstyle = "MLAB, no_rw_check" *) reg [7:0] iosb_regs_lo [0:31];
reg [31:0] iosb_regs_v;
wire [15:0] iosb_regs_q = iosb_regs_v[addr[12:8]] ? {iosb_regs_hi[addr[12:8]], iosb_regs_lo[addr[12:8]]}
                                                  : ((addr[12:8] == 5'd0 && SYS_CLK_HZ >= 33_000_000) ? 16'd1 : 16'd0);

//----------------------------------------------------------------------------
// djMEMC memory controller registers at $5000E000 (QEMU hw/misc/djmemc.c:
// interleave, bank0-9 config, memtop, config, refresh).  Architecturally
// djMEMC's, but they live in the I/O block this module decodes.  The ROM's
// RAM sizing writes bank configurations and reads them back — scratch
// readback is what the known-good QEMU model provides.
//----------------------------------------------------------------------------
(* ramstyle = "MLAB, no_rw_check" *) reg [31:0] djmemc_regs [0:15];
reg [15:0] djmemc_regs_v;
wire [31:0] djmemc_regs_q = djmemc_regs_v[addr[5:2]] ? djmemc_regs[addr[5:2]] : 32'd0;

//----------------------------------------------------------------------------
// Decode (offset relative to $50000000; MAME iosb.cpp map with mirrors)
//----------------------------------------------------------------------------
wire in_low     = (addr[27:24] == 4'h0);
wire sel_via1   = in_low && (addr[17:13] == 5'b00000);
wire sel_via2   = in_low && (addr[19:13] == 7'b0000001);
wire sel_regs   = in_low && (addr[19:13] == 7'b0001100);
wire sel_djmemc = in_low && (addr[19:13] == 7'b0000111);   // $E000-$FFFF
wire sel_asc    = in_low && (addr[19:12] == 8'h14);
// I/O space repeats every $40000 (dev note: $50040000-$53FFFFFF are images),
// so bits 19:18 are don't-care here.  The ROM uses the +$40000 image of the
// PDMA window as its 32-bit bulk port ($50F50100) and the base image for
// word/byte accesses — both must decode.
wire sel_scsi   = in_low && (addr[17:8] == 10'h100);   // 53C96 regs, 16-byte strides
wire sel_sdma   = in_low && (addr[17:8] == 10'h101);   // Turbo SCSI pseudo-DMA
wire sel_id     = (addr[27:16] == 12'hFFF);
// SCC at $5000C000-$5000DFFF.  MAME maps it .mirror(0x00fc0000), i.e. bits
// 23:18 are don't-care, so this decodes on [17:13] rather than the strict
// [19:13] the VIA2/djMEMC selects use -- same reasoning as sel_scsi above.
wire sel_scc    = in_low && (addr[17:13] == 5'b00110);
wire [3:0] rsel = addr[12:9];

`ifdef SWIM2
// PrimeTime SWIM II: 512-byte register stride, mirrored every MiB.
wire sel_swim = in_low && addr[19:13] == 7'h0f;
assign floppy_sel = ce && nreset && astate == A_IDLE && sel && !ack && sel_swim;
assign floppy_write = write;
assign floppy_addr = addr[11:9];
// Each 16-bit word accepts either lane; a word write uses its low byte.
assign floppy_wdata = (be[3] || be[2]) ? (be[2] ? wdata[23:16] : wdata[31:24]) :
                                       (be[0] ? wdata[7:0] : wdata[15:8]);
`endif

//----------------------------------------------------------------------------
// NCR 53C96 + Turbo SCSI pseudo-DMA
//----------------------------------------------------------------------------
wire       scsi_strobe = ce && (astate == A_IDLE) && sel && !ack && sel_scsi;
wire [7:0] ncr_rdata;
reg        sdma_rd, sdma_wr;
wire [7:0] sdma_rbyte;
reg  [7:0] sdma_wbyte;
wire       sdma_valid;


reg  [2:0] sdma_left;              // bytes still to move in this beat
reg [31:0] sdma_shift;
reg [SDMA_TIMEOUT_BITS-1:0] sdma_watch;   // A_SDMA hold-off watchdog

`ifdef SIMULATION
// Own cycle counter so the timeout tap can print in the same "[NCR <cycle>]"
// form as the ncr53c96 taps (ncr53c96's dbg_cyc is local to that module).
reg [63:0] iosb_dbg_cyc;
initial iosb_dbg_cyc = 0;
always @(posedge clk) if (ce) iosb_dbg_cyc <= iosb_dbg_cyc + 64'd1;
`endif

wire [7:0] scsi_dbg_op, scsi_dbg_st;          // tracer taps (see SCSI_TRACE below)
wire       scsi_dbg_op_stb, scsi_dbg_op_cd, scsi_dbg_st_stb;
wire [47:0] scsi_dbg_cd;
ncr53c96 #(.CDROM(CDROM), .CLK_HZ(SYS_CLK_HZ)) scsi (
	.clk(clk),
	.nreset(nreset),
	.ce(ce),

	.sel(scsi_strobe),
	.write(write),
	.rs(addr[7:4]),
	.wdata(wbyte),
	.rdata(ncr_rdata),

	.dma_rd(sdma_rd),
	.dma_wr(sdma_wr),
	.dma_wdata(sdma_wbyte),
	.dma_rdata(sdma_rbyte),
	.dma_valid(sdma_valid),
	.drq(ncr_drq),
	.irq(ncr_irq),

	.img_mounted(img_mounted),
	.img_size(img_size),
	.io_lba(io_lba),
	.io_rd(io_rd),
	.io_wr(io_wr),
	.io_blk_cnt(io_blk_cnt),
	.io_ack(io_ack),
	.sd_buff_addr(sd_buff_addr),
	.sd_buff_dout(sd_buff_dout),
	.sd_buff_din(sd_buff_din),
	.sd_buff_wr(sd_buff_wr),
	.cd_snd_l(cd_snd_l),
	.cd_snd_r(cd_snd_r),
	.dbg_op(scsi_dbg_op), .dbg_op_stb(scsi_dbg_op_stb), .dbg_op_cd(scsi_dbg_op_cd),
	.dbg_st(scsi_dbg_st), .dbg_st_stb(scsi_dbg_st_stb), .dbg_cd(scsi_dbg_cd)
);

//----------------------------------------------------------------------------
// SCSI protocol trace, out the serial port.
//
//   *** DEBUG ONLY.  COMPILED OUT UNLESS `SCSI_TRACE` IS DEFINED. ***
//
// Enable it with a SCSI_TRACE VERILOG_MACRO line in MacLC475.qsf; the build
// script then prints a DEBUG BUILD banner so a traced bitstream cannot be
// mistaken for a release one.  When enabled this takes over the guest's modem
// port outright (scc_txd_a below), so it must never ship.
//
// The Quadra 800 ROM drives this chip by POLLING, so every hardware problem it
// can have shows up as a visible hang.  A/UX's c94 driver instead uses the
// interrupt line, the sequence-step register and the MESSAGE phases, none of
// which the ROM ever touches — so when A/UX fails there is no surface to look
// at at all, only "Protocol Error Processing SCSI request", which is its
// catch-all default (docs/scsi/aux-c94-driver.md).
//
// This gives it a surface.  From the moment a BARE (non-DMA-bit) select or a
// SET ATN is written — commands only a Unix driver issues, never the ROM —
// every SCSI register access and every interrupt/DREQ edge is streamed as
// ASCII out UART_TXD, which the MiSTer exposes as /dev/ttyS1:
//
//     stty -F /dev/ttyS1 115200 raw -echo && cat /dev/ttyS1 > trace.txt
//
// One 4-character record per event: tag, two hex digits, a space.
//   =AA armed        C cmd write     F FIFO write    S SELID write
//   L/M count write  w other write   r INTR read     f FIFO read
//   s STEP read      t STATUS read (on change)       g FIFO-flags (on change)
//   I irq edge       q DREQ edge
// Bulk PDMA beats are deliberately NOT traced — they would swamp the link and
// the DREQ edges carry the same information.  DBG_BUDGET bounds the records
// per EPOCH (it refills at every epoch boundary, 2026-09-03): the stream
// used to stop for good after 4000 records, which froze the first failure
// in place but went silent ten minutes into an install and missed the
// stall we were after.  The epoch tables clear anyway, so each epoch is a
// self-contained snapshot.
//----------------------------------------------------------------------------
// The SCC's own transmit line.  Which of it and the tracer reaches the pin is
// decided at the bottom of this block.
wire scc_txd_int;

`ifdef SCSI_TRACE

localparam integer DBG_BAUD_DIV = SYS_CLK_HZ / 115200;
localparam integer DBG_BUDGET   = 4000;
// Dedup EPOCH, in heartbeats (~1 s each).  First sightings used to be scoped to
// the whole session, which quietly destroyed the one measurement that mattered:
// A/UX Startup drives the disk through the ROM's SCSI Manager, so every command
// it can produce was already marked seen during the Mac OS boot, and its entire
// boot attempt showed up as silence.  Clearing the tables every epoch makes each
// epoch report what is in use *then*, at a few tens of records per epoch.
localparam integer DBG_EPOCH_HB = 8;

reg         dbg_armed;
reg  [11:0] dbg_left;
reg   [3:0] dbg_hb_cnt;            // heartbeats into the current epoch
reg   [7:0] dbg_epoch;             // epoch number, reported by the "E" record
reg         dbg_epoch_clr;         // registered one-shot: wipe the seen tables
reg  [47:0] dbg_cd_hold;
reg   [2:0] dbg_cd_left;
reg  [15:0] dbg_q [0:63];
reg   [5:0] dbg_wp, dbg_rp;
wire        dbg_qempty = (dbg_wp == dbg_rp);
wire        dbg_qfull  = ((dbg_wp + 6'd1) == dbg_rp);

// heartbeat before arming, so that a silent port can be told apart from a
// working port that simply never saw a Unix-dialect command
reg  [24:0] dbg_hb;
wire        dbg_hb_tick = (dbg_hb == 25'd0);
// Bus faults are traced unconditionally (they need no arming) but DEDUPED by
// address, so the handful of distinct addresses a probe touches is legible
// instead of a storm of repeats.
reg         dbg_be_d;
reg  [15:0] dbg_be_last;
reg         dbg_be_p1, dbg_be_p2;
reg   [7:0] dbg_be_v1, dbg_be_v2;
reg         dbg_lo_p;              // second half of a probe address
reg   [7:0] dbg_lo_v;

// FIRST-SIGHTING-PER-EPOCH event generation.  Streaming every access is
// useless: the ROM's own traffic bursts faster than a 115200 link can drain,
// so a short A/UX burst could be dropped on a full queue and its absence would
// prove nothing.  Emitting only the first sighting of each distinct value
// bounds the stream -- but scoping "first" to the whole session was worse than
// useless.  It made a whole A/UX boot attempt look like silence, and that
// silence was read as "A/UX never touches the chip", which sent an entire
// session chasing a machine-identity theory.  A/UX Startup is a Mac
// application: it drives the disk through the ROM's SCSI Manager, so it can
// only ever produce commands the ROM already produced while booting Mac OS.
// See docs/scsi/aux-startup-boot-path.md.  So "first" is now scoped to an
// EPOCH (DBG_EPOCH_HB heartbeats), and every epoch re-reports what is in use.
// High-volume, low-information channels (FIFO data, TC loads, DREQ edges) are
// still dropped entirely.
reg [255:0] seen_cmd;              // command bytes written to r3
reg [255:0] seen_intr;             // values read back from r5
reg [255:0] seen_stat;             // values read back from r4
reg  [15:0] seen_selid;            // target ids written to r4
reg [255:0] seen_und;              // 16-byte-strided pages outside the window
reg  [12:0] seen_reg;              // first write to each of r5..rC
reg [255:0] seen_fifo;             // FIFO-flags values read from r7
reg  [15:0] seen_step;             // sequence-step values read from r6
// what the TARGET did, from ncr53c96's taps: CDB opcodes executed per
// target class and STATUS bytes returned -- the two things register
// traffic cannot show (CDBs travel by PDMA, status by FIFO data reads),
// added 2026-09-03 when an installer failure was invisible without them.
reg [255:0] seen_op_d, seen_op_c;  // opcodes on the disks / the CD-ROM
reg [255:0] seen_st_d, seen_st_c;  // status bytes from the disks / the CD-ROM
reg         seen_wd;               // the CPU stall watchdog fired this epoch
reg         stall_flt_d;

reg   [7:0] dbg_tag, dbg_val;
reg         dbg_ev;
always @(*) begin
	dbg_ev  = 1'b0;
	dbg_tag = 8'h00;
	dbg_val = 8'h00;
	// target-side events first: rarer and worth more than the register
	// access that might share the cycle
	if (stall_flt && !stall_flt_d) begin
		dbg_ev = !seen_wd; dbg_tag = "W"; dbg_val = 8'h01;
	end
	else if (scsi_dbg_op_stb) begin
		dbg_val = scsi_dbg_op;
		if (scsi_dbg_op_cd) begin dbg_ev = !seen_op_c[scsi_dbg_op]; dbg_tag = "d"; end
		else                 begin dbg_ev = !seen_op_d[scsi_dbg_op]; dbg_tag = "D"; end
	end
	else if (scsi_dbg_st_stb) begin
		dbg_val = scsi_dbg_st;
		if (scsi_dbg_op_cd) begin dbg_ev = !seen_st_c[scsi_dbg_st]; dbg_tag = "y"; end
		else                 begin dbg_ev = !seen_st_d[scsi_dbg_st]; dbg_tag = "Y"; end
	end
	else if (scsi_strobe && write) begin
		dbg_val = wbyte;
		case (addr[7:4])
		4'h3: begin dbg_ev = !seen_cmd[wbyte];        dbg_tag = "C"; end
		4'h4: begin dbg_ev = !seen_selid[wbyte[3:0]]; dbg_tag = "S"; end
		4'h5: begin dbg_ev = !seen_reg[0];  dbg_tag = "T"; end   // sel timeout
		4'h6: begin dbg_ev = !seen_reg[1];  dbg_tag = "P"; end   // sync period
		4'h7: begin dbg_ev = !seen_reg[2];  dbg_tag = "O"; end   // sync offset
		4'h8: begin dbg_ev = !seen_reg[3];  dbg_tag = "1"; end   // CONFIG1
		4'h9: begin dbg_ev = !seen_reg[4];  dbg_tag = "K"; end   // clock conv
		4'hA: begin dbg_ev = !seen_reg[5];  dbg_tag = "X"; end   // test
		4'hB: begin dbg_ev = !seen_reg[6];  dbg_tag = "2"; end   // CONFIG2
		4'hC: begin dbg_ev = !seen_reg[7];  dbg_tag = "3"; end   // CONFIG3
		default: ;                                                // r0/r1/r2: noise
		endcase
	end
	else if (scsi_strobe && !write) begin
		dbg_val = ncr_rdata;
		case (addr[7:4])
		4'h5: begin dbg_ev = !seen_intr[ncr_rdata]; dbg_tag = "r"; end
		4'h4: begin dbg_ev = !seen_stat[ncr_rdata]; dbg_tag = "t"; end
		// FIFO flags and sequence step: both drivers read these to decide
		// whether a transfer actually happened, so they are the state to
		// have alongside a command byte, not high-volume noise.
		4'h7: begin dbg_ev = !seen_fifo[ncr_rdata]; dbg_tag = "f"; end
		4'h6: begin dbg_ev = !seen_step[ncr_rdata[3:0]]; dbg_tag = "s"; end
		default: ;
		endcase
	end
	else if (dbg_undec && !seen_und[addr[23:16]]) begin
		dbg_ev  = 1'b1;
		dbg_tag = write ? "U" : "u";
		dbg_val = addr[23:16];
	end
end

// mark a value as seen once its record is safely queued
always @(posedge clk) begin
	if (!nreset) begin
		seen_cmd <= 0; seen_intr <= 0; seen_stat <= 0;
		seen_selid <= 0; seen_und <= 0; seen_reg <= 0;
		seen_fifo <= 0; seen_step <= 0;
		seen_op_d <= 0; seen_op_c <= 0; seen_st_d <= 0; seen_st_c <= 0;
		seen_wd <= 0;
	end
	// End of a dedup epoch.  Cleared HERE rather than in the block that owns
	// dbg_epoch_clr, so each seen_* net keeps exactly one driver -- Verilator
	// waves a second one through under -Wno-MULTIDRIVEN, Quartus does not
	// (Error 10028).
	else if (dbg_epoch_clr) begin
		seen_cmd <= 0; seen_intr <= 0; seen_stat <= 0;
		seen_selid <= 0; seen_und <= 0; seen_reg <= 0;
		seen_fifo <= 0; seen_step <= 0;
		seen_op_d <= 0; seen_op_c <= 0; seen_st_d <= 0; seen_st_c <= 0;
		seen_wd <= 0;
	end
	else if (dbg_ev && !dbg_qfull) begin
		case (dbg_tag)
		"C": seen_cmd[dbg_val]     <= 1'b1;
		"S": seen_selid[dbg_val[3:0]] <= 1'b1;
		"r": seen_intr[dbg_val]    <= 1'b1;
		"t": seen_stat[dbg_val]    <= 1'b1;
		"f": seen_fifo[dbg_val]    <= 1'b1;
		"s": seen_step[dbg_val[3:0]] <= 1'b1;
		"U", "u": seen_und[dbg_val] <= 1'b1;
		"D": seen_op_d[dbg_val] <= 1'b1;
		"d": seen_op_c[dbg_val] <= 1'b1;
		"Y": seen_st_d[dbg_val] <= 1'b1;
		"y": seen_st_c[dbg_val] <= 1'b1;
		"W": seen_wd <= 1'b1;
		"T": seen_reg[0] <= 1'b1;
		"P": seen_reg[1] <= 1'b1;
		"O": seen_reg[2] <= 1'b1;
		"1": seen_reg[3] <= 1'b1;
		"K": seen_reg[4] <= 1'b1;
		"X": seen_reg[5] <= 1'b1;
		"2": seen_reg[6] <= 1'b1;
		"3": seen_reg[7] <= 1'b1;
		default: ;
		endcase
	end
end

// arm on a command byte only a Unix driver writes: bare $41/$42/$43/$46 select
// (the ROM always sets the DMA bit) or $1A SET ATN (the ROM never sends one)
wire dbg_arm_cmd = scsi_strobe && write && (addr[7:4] == 4'h3) && !wbyte[7] &&
                   (wbyte[6:0] == 7'h41 || wbyte[6:0] == 7'h42 ||
                    wbyte[6:0] == 7'h43 || wbyte[6:0] == 7'h46 ||
                    wbyte[6:0] == 7'h1A);
// An ILLEGAL-COMMAND interrupt: only a driver writing a command this model
// does not implement produces one, and the ROM's vocabulary is all implemented.
wire dbg_arm_ill = scsi_strobe && !write && (addr[7:4] == 4'h5) && ncr_rdata[6];
// "The driver went somewhere that is not our SCSI window."  Two ways that can
// look, and this catches both across the WHOLE $5xxxxxxx space rather than just
// the $50F page the first version looked at:
//   * an address nothing here decodes.  Those are NOT bus faults -- the beat
//     handler acks them and returns zero -- so a driver pointed at the wrong
//     base would poll a register that reads 0 for ever, entirely invisibly.
//   * a SIXTEEN-BYTE-strided access inside a window we DO decode.  VIA1/VIA2
//     registers sit at 512-byte strides and the SCC at 4, so addr[8:4] != 0
//     there means somebody is treating that window as a 53C9x register file.
wire dbg_sel_any  = sel_via1 | sel_via2 | sel_regs | sel_djmemc | sel_asc |
                    sel_scsi | sel_sdma | sel_scc | sel_id;
wire dbg_undec    = ce && (astate == A_IDLE) && sel && !ack && in_low &&
                    !sel_scsi && !sel_sdma &&
                    (!dbg_sel_any || (addr[8:4] != 5'd0));
wire dbg_arm_now  = dbg_arm_cmd || dbg_arm_ill || dbg_undec;

always @(posedge clk) begin
	if (!nreset) begin
		dbg_armed <= 0; dbg_left <= DBG_BUDGET[11:0];
		dbg_hb <= 0;
		dbg_be_d <= 0; dbg_be_last <= 16'hFFFF;
		dbg_be_p1 <= 0; dbg_be_p2 <= 0; dbg_be_v1 <= 0; dbg_be_v2 <= 0;
		dbg_lo_p <= 0; dbg_lo_v <= 0;
		dbg_wp <= 0;
		dbg_hb_cnt <= 0; dbg_epoch <= 0; dbg_epoch_clr <= 0;
		dbg_cd_hold <= 0; dbg_cd_left <= 0;
	end
	else begin


		dbg_hb <= dbg_hb + 1'b1;

		// Epoch bookkeeping.  dbg_epoch_clr is registered so the wide clear it
		// drives starts from a flop rather than from the 25-bit heartbeat
		// compare; it lands one cycle after the "E" record is queued, which
		// does not matter.
		dbg_epoch_clr <= 1'b0;
		if (dbg_hb_tick) begin
			if (dbg_cd_left == 0) begin
				dbg_cd_hold <= scsi_dbg_cd;
				dbg_cd_left <= 7;
			end
			if (dbg_hb_cnt == DBG_EPOCH_HB[3:0] - 4'd1) begin
				dbg_hb_cnt    <= 0;
				dbg_epoch     <= dbg_epoch + 1'b1;
				dbg_epoch_clr <= 1'b1;
				dbg_left      <= DBG_BUDGET[11:0];   // rolling budget: refilled every epoch
			end
			else dbg_hb_cnt <= dbg_hb_cnt + 1'b1;
		end

		dbg_be_d <= berr_active;
		stall_flt_d <= stall_flt;
		if (berr_active && !dbg_be_d && berr_addr[31:16] != dbg_be_last) begin
			dbg_be_last <= berr_addr[31:16];
			dbg_be_p1 <= 1; dbg_be_v1 <= berr_addr[31:24];
			dbg_be_p2 <= 1; dbg_be_v2 <= berr_addr[23:16];
		end

		if (dbg_be_p1 && !dbg_qfull) begin
			dbg_q[dbg_wp] <= {8'h42, dbg_be_v1};        // "B" fault addr 31:24
			dbg_wp <= dbg_wp + 1'b1;
			dbg_be_p1 <= 0;
		end
		else if (dbg_be_p2 && !dbg_qfull) begin
			dbg_q[dbg_wp] <= {8'h62, dbg_be_v2};        // "b" fault addr 23:16
			dbg_wp <= dbg_wp + 1'b1;
			dbg_be_p2 <= 0;
		end

		else if (dbg_lo_p && !dbg_qfull) begin
			dbg_q[dbg_wp] <= {8'h6E, dbg_lo_v};         // "n" probe addr 15:8
			dbg_wp <= dbg_wp + 1'b1;
			dbg_lo_p <= 0;
		end
		// No arming any more: first-sighting records are bounded, so everything
		// is traced from power-on.  dbg_lo_p is SET here, in the same block that
		// clears it -- driving it from the seen-marking block too made it a
		// multiply-driven net, which Verilator waves through under
		// -Wno-MULTIDRIVEN but Quartus rejects outright (Error 10028).
		else if (dbg_ev && dbg_left != 0 && !dbg_qfull) begin
			dbg_q[dbg_wp] <= {dbg_tag, dbg_val};
			dbg_wp <= dbg_wp + 1'b1;
			dbg_left <= dbg_left - 1'b1;
			if (dbg_tag == "U" || dbg_tag == "u") begin
				dbg_lo_p <= 1'b1;
				dbg_lo_v <= addr[15:8];
			end
		end
		// Z00 then six zXX records: probe word 0, word 1, state (MSB first).
		else if (dbg_cd_left != 0 && !dbg_qfull) begin
			dbg_q[dbg_wp] <= (dbg_cd_left == 7) ? {8'h5A, 8'h00} : {8'h7A, dbg_cd_hold[47:40]};
			dbg_wp <= dbg_wp + 1'b1;
			dbg_cd_left <= dbg_cd_left - 1'b1;
			if (dbg_cd_left != 7) dbg_cd_hold <= {dbg_cd_hold[39:0], 8'd0};
		end
		else if (dbg_hb_tick && !dbg_qfull) begin
			// The epoch boundary replaces that second's heartbeat, so "E" is
			// also a heartbeat for the decoder's timeline.  It is dropped on a
			// full queue exactly as a heartbeat is; the tables still clear.
			if (dbg_hb_cnt == DBG_EPOCH_HB[3:0] - 4'd1)
				dbg_q[dbg_wp] <= {8'h45, dbg_epoch};    // "E" epoch boundary
			else
				dbg_q[dbg_wp] <= {8'h48, 8'h00};        // "H00" heartbeat, link alive
			dbg_wp <= dbg_wp + 1'b1;
		end
		if (dbg_arm_now) dbg_armed <= 1;            // kept only as a status bit
	end
end

// 8N1 transmitter + the 4-characters-per-event formatter
function [7:0] dbg_hex(input [3:0] n);
	dbg_hex = (n < 4'd10) ? (8'h30 + {4'd0, n}) : (8'h37 + {4'd0, n});
endfunction

reg  [9:0] dbg_sr;                  // {stop, data, start}, idle all ones
reg  [3:0] dbg_nbit;
reg  [8:0] dbg_div;
reg [15:0] dbg_cur;
reg  [1:0] dbg_ph;
reg        dbg_have;
wire       dbg_tx_idle = (dbg_nbit == 4'd0);
wire       dbg_txd = dbg_sr[0];

always @(posedge clk) begin
	if (!nreset) begin
		dbg_sr <= 10'h3FF; dbg_nbit <= 0; dbg_div <= 0;
		dbg_rp <= 0; dbg_ph <= 0; dbg_have <= 0; dbg_cur <= 0;
	end
	else if (!dbg_tx_idle) begin
		if (dbg_div == 0) begin
			dbg_sr   <= {1'b1, dbg_sr[9:1]};
			dbg_nbit <= dbg_nbit - 1'b1;
			dbg_div  <= DBG_BAUD_DIV[8:0] - 9'd1;
		end
		else dbg_div <= dbg_div - 1'b1;
	end
	else if (!dbg_have) begin
		if (!dbg_qempty) begin
			dbg_cur  <= dbg_q[dbg_rp];
			dbg_rp   <= dbg_rp + 1'b1;
			dbg_have <= 1;
			dbg_ph   <= 0;
		end
	end
	else begin
		case (dbg_ph)
		2'd0: dbg_sr <= {1'b1, dbg_cur[15:8],      1'b0};
		2'd1: dbg_sr <= {1'b1, dbg_hex(dbg_cur[7:4]), 1'b0};
		2'd2: dbg_sr <= {1'b1, dbg_hex(dbg_cur[3:0]), 1'b0};
		2'd3: dbg_sr <= {1'b1, 8'h20,              1'b0};
		endcase
		dbg_nbit <= 4'd10;
		dbg_div  <= DBG_BAUD_DIV[8:0] - 9'd1;
		dbg_ph   <= dbg_ph + 1'b1;
		if (dbg_ph == 2'd3) dbg_have <= 0;
	end
end

// DEBUG BUILD: the trace owns the modem port outright, so the heartbeat is
// visible from power-on and a silent /dev/ttyS1 means a broken channel, not
// merely an un-armed one.  Nothing in this machine uses the guest's serial
// port today; drop this assign (and keep scc_txd_int) to give it back.
/* verilator lint_off UNUSEDSIGNAL */
assign scc_txd_a = dbg_txd;
/* verilator lint_on UNUSEDSIGNAL */

`else   // SCSI_TRACE

// Normal build: the guest's SCC owns the modem port, as it should.
assign scc_txd_a = scc_txd_int;

`endif  // SCSI_TRACE

//----------------------------------------------------------------------------
// EASC — stereo FIFOs with the CD-XA decoder the ROM's startup chime uses
//----------------------------------------------------------------------------
wire        asc_stb = ce && (astate == A_IDLE) && sel && !ack && sel_asc;
wire [31:0] asc_rdata;

easc #(.SYS_CLK_HZ(SYS_CLK_HZ)) easc (
	.clk(clk),
	.nreset(io_nreset),
	.ce(ce),

	.sel(asc_stb),
	.write(write),
	.a(addr[11:2]),
	.be(be),
	.wdata(wdata),
	.rdata(asc_rdata),

	.irq(easc_irq),

	.sample_l(audio_l),
	.sample_r(audio_r)
);

//----------------------------------------------------------------------------
// SCC (Zilog 85C30), channel A = modem, channel B = printer
//
// Register addressing, straight from MAME (macquadra800.cpp:97-103):
//   u16 mac_scc_r (offs)      -> (result << 8) | result   -- byte mirrored
//   void mac_scc_2_w(offs, d) -> dc_ab_w(offs, d >> 8)    -- chip on D15-D8
// The handler is 16-bit over the range, so offset = (addr - base) >> 1 and
// therefore offset[0] = A1, offset[1] = A2.  z80scc's dc_ab decode is
// bit0 = channel A/B, bit1 = data/control -- so rs = { A2, A1 }, exactly what
// the LC/IIvi cores wire as cpuAddr[2:1].
//
// On this 32-bit beat bus A1 is NOT part of `addr` (which starts at bit 2):
// it is carried by the byte enable.  Word 0 of the longword is lanes be[3:2]
// (A1=0), word 1 is lanes be[1:0] (A1=1), and the SCC byte is the UPPER byte
// of whichever word -- be[3] or be[1].  A longword access (be=1111) resolves
// to the lower address, word 0.
//
// A1 is deduced from the word, not from be[3] alone: a byte access to an odd
// address (be[2], i.e. A+1) is the D7-D0 half of word 0, which is not wired to
// the chip on real hardware.  It must still decode as word 0 -- keying on
// ~be[3] would have flipped it to the other CHANNEL, turning a stray odd-byte
// touch into an access to the wrong half of the SCC.
//----------------------------------------------------------------------------
wire       scc_word0 = be[3] | be[2];
wire       scc_a1    = ~scc_word0;
wire [1:0] scc_rs    = { addr[2], scc_a1 };
wire [7:0] scc_wbyte = scc_word0 ? wdata[31:24] : wdata[15:8];
wire [7:0] scc_rdata;
wire       _scc_irq;
wire       scc_irq   = ~_scc_irq;    // /INT is active low

// The chip is db0's 8530 (rtl/se30_scc.v + rtl/se30_scc_chan.v), written to
// Zilog's 1986 manual.  It replaced the MacLC-lineage scc.v, whose
// interrupt model left a level-4 source pending into NetBSD's kernel.
//
// Board clocks.  PCLK is C7M, 7.8336 MHz (the rate the old model ran its
// control logic at).  Both /RTxC pins carry the 3.6864 MHz clock the
// Serial Driver's baud constants assume (TC 10 = 9600 baud at x16).  /TRxC
// gets a virtual 1 MHz clock: what a MIDI interface drives onto HSKi, so a
// guest that clocks x32 from TRxC runs at 31250 baud.  The clock levels
// toggle on rate_enable ticks at twice their frequency, exact on average;
// the chip counts their edges, so the baud rates come out exact too.
wire scc_pclk, scc_rtxc_tick, scc_trxc_tick;
reg  scc_rtxc = 1'b0, scc_trxc = 1'b0;
rate_enable #(.CLK_HZ(SYS_CLK_HZ), .RATE_HZ(7_833_600)) scc_pclk_rate (
	.clk(clk), .nreset(nreset), .ce(ce), .tick(scc_pclk)
);
rate_enable #(.CLK_HZ(SYS_CLK_HZ), .RATE_HZ(2 * 3_686_400)) scc_rtxc_rate (
	.clk(clk), .nreset(nreset), .ce(ce), .tick(scc_rtxc_tick)
);
rate_enable #(.CLK_HZ(SYS_CLK_HZ), .RATE_HZ(2 * 1_000_000)) scc_trxc_rate (
	.clk(clk), .nreset(nreset), .ce(ce), .tick(scc_trxc_tick)
);
always @(posedge clk) begin
	if (scc_rtxc_tick) scc_rtxc <= ~scc_rtxc;
	if (scc_trxc_tick) scc_trxc <= ~scc_trxc;
end

// One clk per access; the chip latches its read byte on it and holds it.
reg scc_stb;

// The ports.  Channel A, the modem port, is the MiSTer UART.  HSKi
// carries the UART's flow control to RR0's CTS bit with the polarity the
// hardware trial settled (UART_CTS reaches the bit uninverted; RR0 reads
// the /CTS pin inverted, so the pin gets the complement).  The Mac's DTR
// (HSKo), which the Serial Driver asserts while the port is open, goes
// out as UART_RTS, active low.  Channel B, the printer port, has no pins:
// RxD idles at mark.  GPi (/DCD) is idle on both.  TxD idles at mark
// while the transmitter is off, so it isn't gated on /RTS.
wire scc_hsko_a;
assign scc_rts_a = ~scc_hsko_a;

se30_scc scc_inst (
	.clk     (clk),
	.pclk_en (scc_pclk),
	.rtxca   (scc_rtxc),
	.rtxcb   (scc_rtxc),
	.a_trxc  (scc_trxc),
	.b_trxc  (scc_trxc),
	.reset_n (io_nreset),     // RSTO resets the chip too (98384c8)
	.stb     (scc_stb),
	.rd      (~write),
	.a1      (scc_rs[0]),     // A/B: 1 = channel A
	.a2      (scc_rs[1]),     // D/C: 1 = data
	.wdata   (scc_wbyte),
	.rdata   (scc_rdata),
	.irq_n   (_scc_irq),
	.w_req_n (),              // W/REQ unused -- no SCC DMA on this machine
	.a_rxd   (scc_rxd_a), .a_hski(~scc_cts_a), .a_gpi(1'b0),
	.b_rxd   (scc_rxd_b), .b_hski(1'b1),       .b_gpi(1'b0),
	.a_txd   (scc_txd_int), .a_txd_en(), .a_hsko(scc_hsko_a),
	.b_txd   (scc_txd_b),   .b_txd_en(), .b_hsko(),
	.dbg     (debug_scc)
);

// write byte: highest enabled lane (VIA registers never span lanes)

assign wbyte = be[3] ? wdata[31:24] :
                   be[2] ? wdata[23:16] :
                   be[1] ? wdata[15:8]  : wdata[7:0];


reg [3:0] sdma_be;                 // byte lanes of the pseudo-DMA beat

always @(posedge clk) begin
	if (!nreset) begin
		astate    <= A_IDLE;
		ack       <= 0;
		rdata     <= 0;
		via1_ren  <= 0;
		via1_wen  <= 0;
		via1_addr <= 0;
		via1_din  <= 0;
		via2_ifr  <= 8'h00;
		via2_ier  <= 8'h00;
		vbl_d <= 0; scsi_d <= 0; drq_d <= 0; asc_d <= 0; slot_d <= 0;
		djmemc_regs_v <= 16'd0;
		iosb_regs_v <= 32'd0;
		sdma_rd <= 0; sdma_wr <= 0; sdma_left <= 0;
		sdma_shift <= 0; sdma_wbyte <= 0; sdma_be <= 0;
		sdma_watch <= 0; sdma_fault <= 0;
		scc_stb <= 0;
	end
	else if (ce) begin
		ack        <= 0;
		sdma_fault <= 0;             // one-cycle, rides with its ack

		// interrupt line edges latch into the pseudo-VIA IFR
		vbl_d <= vbl_irq; scsi_d <= scsi_irq_i; drq_d <= scsi_drq_i;
		asc_d <= asc_irq_i; slot_d <= slot_any;
		if (scsi_irq_i != scsi_d) via2_ifr[3] <= scsi_irq_i;
		if (scsi_drq_i != drq_d)  via2_ifr[0] <= scsi_drq_i;
		// The any-slot flag is a LEVEL, not an edge latch.  It used to follow changes of
		// slot_any, which is the OR of the sources: fine while DAFB's VBL was the only
		// one, fatal with the SONIC beside it.  The guest clears the flag after serving
		// one source; if the other is asserted by then the OR never changes again, the
		// flag stays 0 and NO slot interrupt is ever delivered again, the 60 Hz VBL
		// included (first Ethernet hardware run, 2026-09-18: a frozen machine with
		// PKTRX pending and unacknowledged).  MAME's pseudo-VIA re-evaluates the bit on
		// every source event and QEMU latches each slot's own edge; a level is the
		// superset of both, and both sources here are cleared at the source (DAFB's
		// interrupt status, the SONIC's ISR), so the flag cannot stick.
		via2_ifr[1] <= slot_any;
		if (asc_irq_i && !asc_d) via2_ifr[4] <= 1'b1;

		case (astate)
		A_IDLE: if (sel && !ack) begin
			if (sel_via1) begin
				via1_addr <= rsel;
				via1_din  <= wbyte;
				via1_wen  <= write;
				via1_ren  <= ~write;
				astate    <= A_VIA;
			end
			else begin
				ack <= 1;
				if (sel_via2) begin
					if (write) begin
						case (rsel)
						// bit 1 (any slot) is a live level: see above.  This
						// assignment covers all of via2_ifr[6:0] and comes after
						// the edge latches above, so it must carry what they
						// set in this very clock: bit 3 is the 53C96 INT level
						// (the chip holds INT until its ISR is read, and the
						// latch above follows the level at both edges), bit 0
						// the DRQ level likewise, bit 4 an ASC edge arriving
						// now.  Without that, the VBL dispatcher's move.b #$02
						// (which clears nothing) landing in the clock of a SCSI
						// INT edge erased it: no level-2 interrupt again for
						// that command and the Finder copy hung mid-write, one
						// copy in ten to twenty on hardware, deterministic in
						// the sim (docs/scsi-write-hang-20260928.md).
						4'd13:   via2_ifr[6:0] <= (via2_ifr[6:0] & ~(wbyte[6:0] & 7'h19) & 7'h7D)
						                          | {2'd0, asc_irq_i && !asc_d, scsi_irq_i, 1'b0, slot_any, scsi_drq_i};
						4'd14:   via2_ier[6:0] <= wbyte[7]
						             ? (via2_ier[6:0] |  (wbyte[6:0] & 7'h1b))
						             : (via2_ier[6:0] & ~(wbyte[6:0] & 7'h1b));
						default: ;              // ports B/A out: DFAC etc, ignored
						endcase
					end
					else begin
						case (rsel)
						4'd1, 4'd15: rdata <= {4{nubus_irqs}};
						4'd13:       rdata <= {4{via2_ifr_r}};
						4'd14:       rdata <= {4{via2_ier}};
						default:     rdata <= 32'h0;
						endcase
					end
				end
				else if (sel_regs) begin
					// one u16 reg per 256-byte stride; every word slot in the
					// block aliases it (MAME offset>>7), low slot written last
					if (write) begin : iosb_regs_wr
						// a byte write to a slot never written before must keep
						// the other byte's reset value: fill from the current readback
						reg [15:0] merged;
						merged = iosb_regs_q;
						if (be[1] | be[0]) begin
							if (be[1]) merged[15:8] = wdata[15:8];
							if (be[0]) merged[7:0]  = wdata[7:0];
						end
						else begin
							if (be[3]) merged[15:8] = wdata[31:24];
							if (be[2]) merged[7:0]  = wdata[23:16];
						end
						iosb_regs_hi[addr[12:8]] <= merged[15:8];
						iosb_regs_lo[addr[12:8]] <= merged[7:0];
						iosb_regs_v[addr[12:8]]  <= 1'b1;
					end
					else rdata <= {2{iosb_regs_q}};
				end
				else if (sel_djmemc) begin
					if (write) begin
						djmemc_regs[addr[5:2]]   <= wdata;
						djmemc_regs_v[addr[5:2]] <= 1'b1;
					end
					else rdata <= djmemc_regs_q;
				end
				else if (sel_asc) begin
					// the asc sample RAM reads back through a registered
					// block-RAM port: hold the ack one cycle so the read
					// lands (writes stay posted; asc_stb fired this cycle)
					if (!write) begin
						ack    <= 0;
						astate <= A_ASC;
					end
				end
				else if (sel_scc) begin
					// One strobe clk for the chip (A_SCC_ACC), then the
					// held read byte a clk later (A_SCC_REL), where the ack
					// goes.
					ack     <= 0;
					scc_stb <= 1;
					astate  <= A_SCC_ACC;
				end
`ifdef SWIM2
				// SWIM reads occupy the upper byte of each 16-bit word.
				else if (sel_swim) rdata <= {2{floppy_rdata, 8'd0}};
`endif
				else if (sel_scsi) rdata <= {4{ncr_rdata}};  // scsi_strobe fires
				else if (sel_sdma) begin
					// pseudo-DMA beat: hold off the ack until the chip has
					// moved every byte (the real IOSB holds /DTACK on !DRQ
					// and bus-errors a wedged transfer; no timeout modeled
					// yet).  Long = 4 bytes, word = 2, byte = 1; write data
					// is left-aligned so the first SCSI byte is always the
					// highest enabled lane (MAME dma16_swap order).
					ack        <= 0;
					sdma_be    <= be;
					sdma_left  <= (be == 4'b1111) ? 3'd4 :
					              (be == 4'b1100 || be == 4'b0011) ? 3'd2 : 3'd1;
					sdma_shift <= (be == 4'b1111 || be == 4'b1100 || be == 4'b1000) ? wdata :
					              (be == 4'b0100) ? {wdata[23:0], 8'h0} :
					              (be == 4'b0011 || be == 4'b0010) ? {wdata[15:0], 16'h0} :
					                                                 {wdata[7:0], 24'h0};
					sdma_wbyte <= (be == 4'b1111 || be == 4'b1100 || be == 4'b1000) ? wdata[31:24] :
					              (be == 4'b0100) ? wdata[23:16] :
					              (be == 4'b0011 || be == 4'b0010) ? wdata[15:8] :
					                                                 wdata[7:0];
					sdma_rd    <= ~write;
					sdma_wr    <= write;
					sdma_watch <= 0;
					astate     <= A_SDMA;
				end
				// $5FFFFFFC is the board ID.  The ROM ($40804BE4) wants it
				// read-only with $A55A in the high word, then matches the
				// low word exactly against its ProductInfo table; an ID with
				// no entry hangs the ROM.  Low word = $22, then family in
				// bits 7:2 (bit 2 is J118: LC 475 vs Quadra 605), then the
				// clock strap in bits 1:0 (0/1/2 = 20/25/33 MHz, which sets
				// MEMCjr refresh).  $2221 = LC/Performa 475 (Gestalt 89),
				// $2225 = Quadra 605 (94); the 33 MHz IDs ($2222, $2226,
				// $222E LC 575) belong to a 33 MHz build.  VIA1 PA does not
				// distinguish the models.
				else if (sel_id) rdata <= (addr == 26'h3FFFFFF) ?
					(32'hA55A2221 | {29'd0, board_q605, 2'b00}) : 32'hA55A2BAD;
				else rdata <= 32'h0;             // inert device space
			end
		end
		A_VIA: if (e_falling) begin
			// the 6522 samples ren/wen on this qualified edge; exactly one
			via1_ren <= 0;
			via1_wen <= 0;
			astate   <= A_CAPTURE;
		end
		A_CAPTURE: begin
			rdata  <= {4{via1_dout}};
			ack    <= 1;
			astate <= A_IDLE;
		end
		A_ASC: begin
			rdata  <= asc_rdata;
			ack    <= 1;
			astate <= A_IDLE;
		end
		// SCC access: the strobe is high for this one clk, and the chip
		// does the access (its side effects and the read-byte latch) on
		// this edge.  The 8530's recovery time is left to the guest, as on
		// the real board.
		A_SCC_ACC: begin
			scc_stb <= 0;
			astate  <= A_SCC_REL;
		end
		// The chip's read byte is now held: capture it and ack.
		A_SCC_REL: begin
			rdata  <= {4{scc_rdata}};   // MAME mirrors the byte across the word
			ack    <= 1;
			astate <= A_IDLE;
		end
		// A wedged beat used to sit here forever waiting for sdma_valid, and
		// nothing upstream could recover: no iosb_ack meant lc475.sv stayed
		// in S_IOSB, which has no path back to S_IDLE, so the machine deadlocked
		// even though the CPU escaped via its own stall watchdog.  Release the
		// beat with a fault instead -- that is what the real IOSB does (holds
		// /DTACK on !DRQ and lets the bus-error timer fire), and it turns an
		// undiagnosable freeze into a bus error the ROM handler can act on.
		A_SDMA: if (sdma_valid) begin
			sdma_watch <= 0;
			if (sdma_left == 3'd1) begin
				sdma_rd <= 0;
				sdma_wr <= 0;
				ack     <= 1;
				rdata   <= (sdma_be == 4'b1111) ? {sdma_shift[23:0], sdma_rbyte} :
				           (sdma_be == 4'b1100) ? {sdma_shift[7:0], sdma_rbyte, 16'h0} :
				           (sdma_be == 4'b0011) ? {16'h0, sdma_shift[7:0], sdma_rbyte} :
				                                  {4{sdma_rbyte}};
				astate  <= A_IDLE;
			end
			else begin
				sdma_shift <= {sdma_shift[23:0], sdma_rbyte};
				sdma_wbyte <= sdma_shift[23:16];
				sdma_left  <= sdma_left - 1'b1;
			end
		end
		else if (&sdma_watch) begin
			sdma_rd    <= 0;
			sdma_wr    <= 0;
			ack        <= 1;         // release the bus...
			sdma_fault <= 1;         // ...but tell the adapter it failed
			rdata      <= 32'h0;
			sdma_watch <= 0;
			astate     <= A_IDLE;
`ifdef SIMULATION
			$display("[NCR %0d] SDMA TIMEOUT left=%0d be=%b rd=%b wr=%b -- releasing beat as bus error",
			         iosb_dbg_cyc, sdma_left, sdma_be, sdma_rd, sdma_wr);
`endif
		end
		// Do NOT age the watchdog while a platform block transfer is in flight.
		// The beat is not wedged then -- it is legitimately waiting for the HPS
		// to hand over or accept a sector, and SD latency on a busy card runs to
		// tens of ms, far past this 7.9 ms budget. Counting through that fired
		// the escape on a perfectly healthy transfer and bus-errored the boot:
		// Sad Mac $0000000F / $00000001 on hardware 2026-08-30, i.e. DSErrCode 1
		// = vector 2 = bus error, and it moved around between boots exactly as a
		// latency-dependent fault would. Only idle waiting counts toward the
		// timeout, which is the condition the escape was actually written for.
		// The request lines drop when the acknowledge rises, so the ack itself
		// (Main's SPI transfer of the sector, tens of ms if Main is preempted
		// mid-transfer) must not age it either (docs/scsi-write-hang-20260928.md).
		else if (io_rd == 3'b000 && io_wr == 3'b000 && io_ack == 3'b000) sdma_watch <= sdma_watch + 1'b1;
		default: astate <= A_IDLE;
		endcase
	end
end

//----------------------------------------------------------------------------
// Autovector levels: SCC=4, VIA2=2, VIA1=1, Cuda NMI=7.
//
// A/UX interrupt mode: VIA1 PB6 (vAUXIntEnb) driven low as an output moves
// VIA1 from level 1 to level 6. NetBSD/mac68k turns it on for every
// MACH_CLASSQ machine (LC475, Q605) and installs via1_intr only on level 6;
// with VIA1 left on level 1 its T1 interrupt hits intr_noint, is never
// cleared, and the kernel hangs in mac68k_calibrate_delay. PB6 is an input
// (DDRB = 0) after reset, so the Mac OS ROM keeps the classic levels.
// Sound stays on VIA2 CB1; no level-5 source yet.
//----------------------------------------------------------------------------
wire aux_mode = via1_pbt[6] && !via1_pbo[6];

assign ipl_n = !cuda_nmi_n            ? 3'b000 :
               aux_mode && via1_irq   ? 3'b001 :
               scc_irq                ? 3'b011 :
               via2_active            ? 3'b101 :
               !aux_mode && via1_irq  ? 3'b110 : 3'b111;

endmodule
