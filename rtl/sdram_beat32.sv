//============================================================================
//  sdram_beat32 — 32-bit machine beats on the 16-bit MiSTer SDRAM controller.
//
//  Wraps rtl/sdram.sv (Sorgelig's, from NeoGeo_MiSTer) and the clk_sys <->
//  clk_ram handshake that used to live inline in the donor's MacQuadra800.sv.
//  Three things here that the plain two-access bridge did not do:
//
//  * A READ FILLS A 16-BYTE LINE.  The controller programs BURST_LENGTH=8,
//    so one READ returns four aligned longwords.  All four are retained in
//    this bridge; later reads from that line complete without another SDRAM
//    command.  This matches the AP68040 cache's four-beat refill pattern and
//    removes three serialized clk_sys/clk_ram handshakes per cache miss.
//    A write is one controller access: its two words go out as WRITEs back
//    to back, and queued longwords in an open row follow at three clk_ram
//    each (2026-12-12; NO_WRITE_BURST=1 still, no burst writes).
//
//  * THE RELATED CLOCKS USE TIMED HALF-CYCLE HANDOFFS.  clk_sys and clk_ram
//    are phase-aligned 1:3 outputs of the same PLL.  Capturing the request and
//    completion toggles on clk_ram's falling edge removes the two conservative
//    2FF synchronisers while leaving a timed half-cycle on every crossing.
//    Hardware-tested read latency: 7 -> 5 clk_sys (~212 -> ~151 ns).
//
//  * WRITES ARE POSTED, THROUGH AN EIGHT-ENTRY FIFO.  A write is acknowledged
//    as it enters the FIFO (from the beat port, or from the registered push
//    port lc475 drives straight from the store buffer), and clk_ram
//    drains the FIFO back to back.  A read starts once the FIFO is empty,
//    or at once if nothing queued is in its line (2026-12-12; not VRAM),
//    and clk_ram takes it ahead of the queue, so a read always sees every
//    earlier write to its line.  Before 2026-09-23 a posted
//    write held `busy` through its whole drain and the machine's service
//    FSM through its registered completion: ~6 clk_sys a store, which is
//    what bounded Whetstone on hardware.
//
//  * READS CAN STREAM (2026-11-29, VRAM_SDRAM).  rtl/sdram.sv can issue the
//    READ for the next 16 bytes of a row eight clocks after the last, so
//    its words follow with no gap (rd_cont / rd_more).  The scanout port
//    streams a line that way while the CPU leaves the SDRAM alone, and a
//    CPU read of VRAM (PF_EN, PF_TAG) streams the line after its own into
//    pf_data_o for rtl/vram_rcache.sv: about 8 clk_ram a line instead of
//    a separate access of about 14.
//
//  Beat contract (clk_sys):
//   - req is level-held; a read is captured on the first cycle with
//     !busy && !ack, a write on the first with the FIFO not full; req may
//     drop as soon as ack is seen.
//   - ack is a single-cycle pulse.  For a read it means "rdata is valid";
//     for a write it means "accepted", not "in the chip".
//   - busy is high while a read is in flight or a write is not yet in the
//     chip.
//   - wp_valid pushes one write per cycle with no handshake; the caller
//     decides it a cycle ahead from wq_room (two or more free slots of eight).
//
//  Byte lanes: be[3] is the byte at addr+0 = wdata[31:24] (the machine's
//  big-endian convention), so the first SDRAM word carries wdata[31:16].
//  Nothing else reads this memory, so the in-chip order only has to agree
//  with itself.
//============================================================================

module sdram_beat32 #(
	parameter integer RAM_CLK_HZ = 75_000_000,
	// CPU reads whose byte address bits 26:20 are PF_TAG (VRAM, in
	// VRAM_SDRAM builds) also stream the next 16 bytes into pf_data_o
	parameter         PF_EN      = 0,
	parameter   [6:0] PF_TAG     = 7'h3F
)
(
	input             init,          // hold the controller in its power-up sequence
	input             clk_sys,
	input             clk_ram,       // 3x clk_sys, same PLL, phase aligned

	// beat port (clk_sys)
	input             req,
	input             we,
	input      [26:2] addr,
	input       [3:0] be,
	input      [31:0] wdata,
	output reg        ack   = 0,
	output reg [31:0] rdata = 0,
	output            busy,          // a read in flight, or a posted write not yet in the chip
	output            line_valid_o,
	output     [26:4] line_tag_o,
	output    [127:0] line_data_o,
	output            line_pending_o,
	output     [26:4] line_pending_tag_o,
	// For a read cache beside the bridge (rtl/vram_rcache.sv), all clk_sys:
	// rd_launch_o pulses as a read beat is launched (rd_launch_tag_o its
	// line; rd_launch_pf_o if the line after it will be streamed too);
	// line_fill_o pulses the clock after its line came in (line_tag_o,
	// line_data_o: memory as it was at the launch -- the FIFO was empty --
	// whether or not a write since has made line_valid_o drop); pf_fill_o
	// likewise for the streamed line (pf_ok_o low if it could not be
	// streamed after all).  Writes since the launch are the cache's to keep.
	output reg        rd_launch_o     = 0,
	output reg [26:4] rd_launch_tag_o = 0,
	output reg        rd_launch_pf_o  = 0,
	output reg        line_fill_o = 0,
	output reg        pf_fill_o   = 0,
	output reg        pf_ok_o     = 0,
	output reg [26:4] pf_tag_o    = 0,
	output    [127:0] pf_data_o,

	// Posted-write push (clk_sys, registered by the caller): one write into
	// the FIFO per cycle with no handshake.  The caller pushes only while
	// wq_room was high in the cycle it decided, which leaves a slot for the
	// push that decision registers.
	input             wp_valid,
	input      [26:2] wp_addr,
	input       [3:0] wp_be,
	input      [31:0] wp_data,
	output            wq_room,       // at least two free slots

	// Scanout read port (clk_ram; rtl/vram_scan.sv).  A request is a
	// 16-byte line, read as a BL8 burst like a CPU fill but into its own
	// outputs: the CPU's retained line is not touched.  sc_req is held until
	// sc_take; it goes only when no write is queued and no CPU read waits,
	// unless sc_urgent, when it goes first.  One longword a sc_wvalid pulse
	// (sc_widx its place in the line), sc_done with the last.  While the
	// scanout's burst runs, a request for the next 16 bytes in the same row
	// is streamed behind it (sc_take again, data with no gap), on the same
	// terms.
	input             sc_req,
	input      [26:4] sc_addr,
	input             sc_urgent,
	output            sc_take,       // combinational: taken at this edge
	output reg        sc_wvalid = 0,
	output reg  [1:0] sc_widx   = 0,
	output reg [31:0] sc_wdata  = 0,
	output reg        sc_done   = 0,

	// SDRAM pins
	inout      [15:0] SDRAM_DQ,
	output     [12:0] SDRAM_A,
	output            SDRAM_DQML,
	output            SDRAM_DQMH,
	output      [1:0] SDRAM_BA,
	output            SDRAM_nCS,
	output            SDRAM_nWE,
	output            SDRAM_nRAS,
	output            SDRAM_nCAS,
	output            SDRAM_CKE,
	output            SDRAM_CLK
);

// Allow sixteen clocks for an in-flight BL8 before the 7.8125 us deadline.
localparam integer REFRESH_CYCLES = RAM_CLK_HZ / 128_000 - 16;
reg        refresh = 0;
reg [$clog2(REFRESH_CYCLES)-1:0] refcnt = 0;

always @(posedge clk_ram) begin
	if (init) begin
		refcnt <= 0;
		refresh <= 0;
	end
	else if (refcnt == REFRESH_CYCLES-1) begin
		refcnt  <= 0;
		refresh <= ~refresh;
	end
	else refcnt <= refcnt + 1'b1;
end

// ---- clk_sys side: hand one beat over, wait for the ack toggle ----------
reg        req_tgl  = 0;
reg        rbusy    = 0;             // a read beat is in flight
reg        fill_poisoned = 0;        // a push arrived while the line fill was reading
wire       line_done_now;
reg        ack_seen = 0;
reg        posted   = 0;             // the beat in flight was acked at capture
reg [26:2] r_addr;
reg [31:0] r_wdata;
reg  [3:0] r_be;
reg        r_we;

// ---- the posted-write FIFO (2026-09-23) ----------------------------------
// A posted write used to hold `busy` through its whole drain -- the request
// toggle across, two controller WRITEs, the completion toggle back -- so
// the next beat waited ~18 clk_ram (6 clk_sys) per store, and Whetstone's
// store stream ran at the bridge's round-trip rate.  Writes now enter a
// eight-entry FIFO on clk_sys and are acknowledged there; clk_ram drains it
// back to back and returns its read pointer through the same falling-edge
// handoff as the toggles.  A read still waits until every queued write has
// reached the chip (the FIFO is empty and nothing is in flight), so ordering
// is exactly as before.  Entries are written on clk_sys and read on clk_ram
// only after the write pointer that publishes them has crossed.
reg        fill_pending = 0;
wire wq_full;
reg [3:0] wq_wp = 0;
reg [3:0] wq_rp = 0;                 // clk_ram: retired (in the chip)
reg [3:0] wq_ip = 0;                 // clk_ram: issued to the controller
wire [60:0] wq_q;
wire wq_push_bus = !init && !wp_valid && req && we && !rbusy && !ack && !fill_pending && !wq_full;
wire wq_push = !init && (wp_valid || wq_push_bus);
wire [60:0] wq_push_data = wp_valid ? {wp_addr, wp_data, wp_be} : {addr, wdata, be};
// The queue slot is only consumed after publication through wq_wp_handoff.
// Explicit asynchronous MLAB read preserves the existing capture edge.
`ifdef VERILATOR
// Behavioral counterpart for queue simulation: synchronous write, asynchronous
// read. It intentionally models settled post-write data; it does not assert a
// device-level mixed-port collision guarantee. The direct Quartus primitive
// branch below is what synthesis and the actual-primitive test exercise.
reg [60:0] wq_mem_model [0:7];
integer wq_model_i;
initial for (wq_model_i = 0; wq_model_i < 8; wq_model_i = wq_model_i + 1) wq_mem_model[wq_model_i] = 61'd0;
always @(posedge clk_sys) if (wq_push) wq_mem_model[wq_wp[2:0]] <= wq_push_data;
assign wq_q = wq_mem_model[wq_ip[2:0]];
`else
altdpram #(
    .width(61), .widthad(3), .numwords(8),
    .intended_device_family("Cyclone V"), .ram_block_type("MLAB"),
    .indata_aclr("OFF"), .wraddress_aclr("OFF"), .wrcontrol_aclr("OFF"),
    .indata_reg("INCLOCK"), .wraddress_reg("INCLOCK"),
    .wrcontrol_reg("INCLOCK"), .rdaddress_reg("UNREGISTERED"),
    .rdcontrol_reg("UNREGISTERED"), .outdata_reg("UNREGISTERED"),
    .read_during_write_mode_mixed_ports("NEW_DATA")
) wq_mem (
    .wren(wq_push), .data(wq_push_data), .wraddress(wq_wp[2:0]),
    .inclock(clk_sys), .inclocken(1'b1),
    .rden(1'b1), .rdaddress(wq_ip[2:0]),
    .wraddressstall(1'b0), .rdaddressstall(1'b0), .byteena(1'b1),
    .outclock(1'b1), .outclocken(1'b1), .aclr(1'b0), .sclr(1'b0), .q(wq_q)
);
`endif
reg   [3:0] wq_wp_handoff = 0;       // wq_wp seen on clk_ram's falling edge
reg   [3:0] wq_rp_handoff = 0;       // wq_rp seen on clk_ram's falling edge
// The read pointer crosses into clk_sys through one plain register, and
// everything clk_sys derives from it (full, empty, room) is computed from
// that register: the falling-edge handoff leaves half a clk_ram period, which
// the room decision's path into lc475's write registers did not meet
// (P186 fit, -1.369 ns).  The extra clock only overstates the fill.
reg   [3:0] wq_rp_sys = 0;
always @(posedge clk_sys) wq_rp_sys <= wq_rp_handoff;
assign wq_full = (wq_wp[2:0] == wq_rp_sys[2:0]) && (wq_wp[3] != wq_rp_sys[3]);
wire        wq_empty = (wq_wp == wq_rp_sys);
wire  [3:0] wq_used  = wq_wp - wq_rp_sys;
// two free slots: one for a push already decided, one for this decision
assign wq_room = (wq_used <= 4'd6);
assign busy = rbusy || !wq_empty;

// A read may pass queued writes to other lines (2026-12-12).  It used to wait
// for the whole queue to drain: a fill right after a CPUSHA push or a run of
// write-through stores sat behind up to eight longwords of writes.
// wq_tag keeps each slot's line beside the MLAB.  A slot counts as queued
// from its push until wq_rp_sys passes it, which is never earlier than it
// is in the chip.  A read whose line no queued slot holds needs nothing
// queued, and clk_ram takes it ahead of the queue.  VRAM reads keep
// waiting: rtl/vram_rcache.sv takes their fill (and the streamed line
// after it) as memory with no write queued.
reg  [26:4] wq_tag [0:7];
integer     wq_tag_i, wq_tag_j;
initial for (wq_tag_j = 0; wq_tag_j < 8; wq_tag_j = wq_tag_j + 1) wq_tag[wq_tag_j] = 0;
always @(posedge clk_sys) if (wq_push) wq_tag[wq_wp[2:0]] <= wp_valid ? wp_addr[26:4] : addr[26:4];
reg   [7:0] wq_hit;
reg   [2:0] wq_slot_age;
always @(*) begin
	for (wq_tag_i = 0; wq_tag_i < 8; wq_tag_i = wq_tag_i + 1) begin
		wq_slot_age     = 3'(wq_tag_i) - wq_rp_sys[2:0];
		wq_hit[wq_tag_i] = ({1'b0, wq_slot_age} < wq_used) && (wq_tag[wq_tag_i] == addr[26:4]);
	end
end
wire rd_vram  = (PF_EN != 0) && (addr[26:20] == PF_TAG);
wire rd_clear = wq_empty || (wq_hit == 8'd0 && !rd_vram);

// ---- clk_ram side: one burst read, or a longword write -----------------
reg        req_seen = 0;
reg        busy_r   = 0;
// The request fields the controller consumes, re-registered on clk_ram when
// the request is taken.  r_addr/r_wdata/r_be/r_we are clk_sys registers and
// are held for the whole beat, so this costs nothing; it turns every
// clk_sys -> clk_ram data path into a plain register-to-register hop instead
// of letting the fitter time them through the controller's page-hit compare.
reg [26:2] a_ram  = 0;
reg [31:0] d_ram  = 0;
reg  [3:0] be_ram = 0;
reg        we_ram = 0;
reg        wq_act   = 0;             // clk_ram: the access in flight is a FIFO write
reg        rd_burst = 0;
reg  [2:0] rd_word  = 0;
reg        ready_d  = 0;
reg [31:0] hold     = 0;
reg [31:0] line_hold [0:3];
reg        ack_tgl  = 0;
reg        line_done_tgl = 0;
reg        sc_act   = 0;             // clk_ram: the read in flight is the scanout's
reg [15:0] sc_hi    = 0;             // its longword's first half
reg [26:4] sc_next  = 0;             // the 16 bytes after the scanout's last request
reg  [1:0] sc_pend  = 0;             // its streamed bursts not yet begun
reg        pf_go    = 0;             // the CPU read in flight streams the next line
reg        pf_phase = 0;             // collecting that line
reg        pf_was   = 0;             // this read was to stream it

wire [15:0] dout;
wire        ready;

// clk_sys and clk_ram are 0-degree outputs of the same PLL, with an exact
// 1:3 frequency ratio.  They are related clocks, not asynchronous domains.
// The old bridge nevertheless put a two-flop synchronizer in each direction,
// which burned about 60% of a read beat after the SDRAM burst itself became
// fast.  Transfer the toggles on clk_ram's falling edge instead: it is 5 ns
// from either adjacent clk_ram rising edge and can never coincide with a
// clk_sys rising edge.  The request payload remains held for the entire beat;
// the read payload is copied alongside the completion toggle.
//
// These are deliberately separate falling-edge registers.  The controller
// remains wholly rising-edge logic, and TimeQuest can time both half-cycle
// paths because the clocks share a PLL.
reg        req_handoff  = 0;
reg        ack_handoff  = 0;
reg        line_done_handoff = 0;
reg [31:0] data_handoff = 0;
reg [31:0] line_handoff [0:3];

// One fully captured SDRAM burst, indexed as four machine longwords.  The
// tag includes the chip select.  Any accepted write invalidates it before
// the posted acknowledgement, preserving read-after-write ordering.
reg        line_valid = 0;
reg [26:4] line_tag = 0;
reg [31:0] line_data [0:3];
reg        line_done_seen = 0;
// the streamed line after a VRAM read: taken over from clk_ram like the
// fill's, with its own address (the CPU may have launched its next read)
// and whether it was streamed at all
reg        pf_done_tgl = 0, pf_done_handoff = 0, pf_done_seen = 0;
reg [31:0] pf_hold [0:3];
reg [26:4] pf_tag_ram = 0, pf_tag_handoff = 0;
reg        pf_ok_ram  = 0, pf_ok_handoff  = 0;
reg [31:0] pf_handoff [0:3];
reg [31:0] pf_data [0:3];
wire       pf_done_now = (pf_done_handoff != pf_done_seen);
assign pf_data_o = {pf_data[0], pf_data[1], pf_data[2], pf_data[3]};
wire       line_hit = line_valid && addr[26:4] == line_tag;
assign     line_done_now = (line_done_handoff != line_done_seen);
integer    line_i;

assign line_valid_o       = line_valid;
assign line_tag_o         = line_tag;
assign line_data_o        = {line_data[0], line_data[1], line_data[2], line_data[3]};
assign line_pending_o     = fill_pending;
assign line_pending_tag_o = r_addr[26:4];

always @(negedge clk_ram) begin
	wq_wp_handoff <= wq_wp;
	wq_rp_handoff <= wq_rp;
	req_handoff  <= req_tgl;
	ack_handoff  <= ack_tgl;
	line_done_handoff <= line_done_tgl;
	pf_done_handoff <= pf_done_tgl;
	pf_tag_handoff  <= pf_tag_ram;
	pf_ok_handoff   <= pf_ok_ram;
	data_handoff <= hold;
	for (line_i = 0; line_i < 4; line_i = line_i + 1) begin
		line_handoff[line_i] <= line_hold[line_i];
		pf_handoff[line_i]   <= pf_hold[line_i];
	end
end

always @(posedge clk_sys) begin
	ack <= 0;
	line_fill_o <= 0;
	pf_fill_o   <= 0;
	rd_launch_o <= 0;

	if (init) pf_done_seen <= pf_done_handoff;
	else if (pf_done_now) begin
		pf_done_seen <= pf_done_handoff;
		pf_fill_o    <= 1;
		pf_ok_o      <= pf_ok_handoff;
		pf_tag_o     <= pf_tag_handoff;
		for (line_i = 0; line_i < 4; line_i = line_i + 1)
			pf_data[line_i] <= pf_handoff[line_i];
	end

	if (init) begin
		line_valid     <= 0;
		fill_pending   <= 0;
		line_done_seen <= line_done_handoff;
	end
	else if (line_done_now) begin
		line_done_seen <= line_done_handoff;
		line_tag       <= r_addr[26:4];
		// a write pushed while this fill was reading is not in its data
		line_valid     <= !fill_poisoned && !wp_valid;
		line_fill_o    <= 1;
		fill_poisoned  <= 0;
		fill_pending   <= 0;
		for (line_i = 0; line_i < 4; line_i = line_i + 1)
			line_data[line_i] <= line_handoff[line_i];
	end

	// the push port: never refused (the caller checked wq_room); a beat
	// request waits out the clock a push takes the FIFO
	if (!init && wp_valid) begin
		if (fill_pending && !line_done_now) fill_poisoned <= 1;
		wq_wp      <= wq_wp + 4'd1;
		line_valid <= 0;
	end
	if (!init && req && !wp_valid && !rbusy && !ack && !fill_pending && !we && line_hit) begin
		// The request is still acknowledged synchronously, but needs no
		// clk_ram transaction.  Keeping rbusy low permits the next line beat
		// to be accepted as soon as the requester retires this ack.
		rdata <= line_data[addr[3:2]];
		ack   <= 1;
	end
	else if (!init && req && !wp_valid && we && !rbusy && !ack && !fill_pending && !wq_full) begin
		// posted into the FIFO: the drain is invisible from here
		wq_wp      <= wq_wp + 4'd1;
		line_valid <= 0;
		ack        <= 1;
	end
	else if (!init && req && !wp_valid && !we && !rbusy && !ack && !fill_pending && rd_clear) begin
		r_addr  <= addr;
		r_wdata <= wdata;
		r_be    <= be;
		r_we    <= we;
		req_tgl <= ~req_tgl;
		rd_launch_o     <= 1;
		rd_launch_tag_o <= addr[26:4];
		rd_launch_pf_o  <= (PF_EN != 0) && (addr[26:20] == PF_TAG) && (addr[9:4] != 6'h3F);
		rbusy    <= 1;
		posted  <= 0;
		line_valid   <= 0;
		fill_pending <= 1;
	end

	if (rbusy && (ack_handoff != ack_seen)) begin
		ack_seen <= ack_handoff;
		rbusy     <= 0;
		posted   <= 0;
		if (!posted) begin
			rdata <= data_handoff;
			ack   <= 1;
		end
	end
end

// rd/wr are held for the whole access: the controller may still be walking
// back to its idle state when a request arrives, and it samples the request
// only there.  Completion is the RISING edge of ready — ready sits low
// before the very first access and through the ~122 us power-up sequence,
// so waiting on the edge cannot false-trigger or deadlock.
//
// rd_burst drops rd as soon as the first word arrives.  The controller remains
// in RDWAIT through the BL8 tail, so a held request cannot be recaptured while
// the remaining seven words are collected.
wire rd = busy_r && !we_ram && !rd_burst;
wire wr = busy_r &&  we_ram;
wire rd_cont;                        // the controller can stream the next 16 bytes now
wire wr_done;                        // the controller issues a write's second WRITE now

wire [1:0] rd_slot = a_ram[3:2] + rd_word[2:1];

// the scanout's burst starts at this edge: the engine is free, and nothing
// of the CPU's waits or the line is running late (the branch below)
// a CPU access waits: registered, so the falling-edge handoffs do not reach
// through sc_take into vram_scan in half a clock (fit of 2026-11-29: -1.6 ns).
// The scanout sees a new CPU request a clock late, which costs at most one
// burst when the two arrive together.
reg    cpu_waits = 0;
always @(posedge clk_ram) cpu_waits <= (wq_wp_handoff != wq_ip) || (req_handoff != req_seen);
wire   sc_start  = !busy_r && sc_req && (sc_urgent || !cpu_waits);
// streamed: the scanout's next 16 bytes, on the same terms
wire   sc_cont   = rd_cont && sc_act && sc_req && (sc_addr == sc_next) && (sc_urgent || !cpu_waits);
// the CPU's VRAM read: the line after it, once (pf_go)
wire   pf_cont   = rd_cont && !sc_act && !we_ram && pf_go && !pf_phase;
assign sc_take   = sc_start || sc_cont;
wire   rd_more   = sc_cont || pf_cont;

always @(posedge clk_ram) begin
	ready_d   <= ready;
	sc_wvalid <= 0;
	sc_done   <= 0;

	if (sc_take) sc_next <= sc_addr + 1'b1;
	if (pf_cont) pf_go <= 0;

	if (rd_burst && sc_act) begin
		// the scanout's burst: a longword every second halfword; a burst
		// streamed behind it follows on the next clock
		if (!rd_word[0]) sc_hi <= dout;
		else begin
			sc_wvalid <= 1;
			sc_widx   <= rd_word[2:1];
			sc_wdata  <= {sc_hi, dout};
		end
		rd_word <= rd_word + 1'b1;
		if (rd_word == 3'd7) begin
			sc_done <= 1;
			if (sc_pend != 0 || sc_cont) sc_pend <= sc_pend + {1'b0, sc_cont} - 1'b1;
			else begin
				rd_burst <= 0;
				busy_r   <= 0;
				sc_act   <= 0;
			end
		end
		else if (sc_cont) sc_pend <= sc_pend + 1'b1;
	end
	else if (rd_burst && pf_phase) begin
		// the prefetched line, from its first longword
		if (!rd_word[0]) pf_hold[rd_word[2:1]][31:16] <= dout;
		else             pf_hold[rd_word[2:1]][15:0]  <= dout;
		rd_word <= rd_word + 1'b1;
		if (rd_word == 3'd7) begin
			rd_burst    <= 0;
			busy_r      <= 0;
			pf_phase    <= 0;
			pf_done_tgl <= ~pf_done_tgl;
		end
	end
	else if (rd_burst) begin
		if (!rd_word[0]) line_hold[rd_slot][31:16] <= dout;
		else begin
			line_hold[rd_slot][15:0] <= dout;
			if (rd_slot == a_ram[3:2]) begin
				hold    <= {line_hold[rd_slot][31:16], dout};
				// Release the requested longword immediately.  The rest of the
				// BL8 transfer continues into line_hold while fill_pending keeps
				// any following request from launching a second SDRAM command.
				ack_tgl <= ~ack_tgl;
			end
		end

		rd_word <= rd_word + 1'b1;
		if (rd_word == 3'd7) begin
			line_done_tgl <= ~line_done_tgl;
			// a streamed line (pf_go cleared when it was issued; rd_cont
			// comes before this burst's last word): its words follow.  One
			// that was to be streamed and was not is reported all the same,
			// as not ok, so the cache lets its way go.
			pf_tag_ram <= a_ram[26:4] + 1'b1;
			pf_ok_ram  <= 1'b1;
			if (pf_was && (!pf_go || pf_cont)) pf_phase <= 1;
			else begin
				rd_burst <= 0;
				busy_r   <= 0;
				pf_go    <= 0;
				if (pf_was) begin
					pf_ok_ram   <= 1'b0;
					pf_done_tgl <= ~pf_done_tgl;
				end
			end
		end
	end
	else if (!busy_r) begin
		if (sc_take) begin
			// the scanout: when nothing of the CPU's waits, or first when
			// its line is running late
			rd_word  <= 0;
			busy_r   <= 1;
			sc_act   <= 1;
			sc_pend  <= 0;
			a_ram    <= {sc_addr, 2'b00};
			we_ram   <= 0;
		end
		// a read goes ahead of queued writes: clk_sys launched it only with
		// the FIFO empty or holding nothing of its line (rd_clear), and a
		// write pushed after the launch comes after it in program order
		else if (req_handoff != req_seen) begin
			req_seen <= req_handoff;
			rd_word  <= 0;
			busy_r   <= 1;
			a_ram    <= r_addr;
			d_ram    <= r_wdata;
			be_ram   <= r_be;
			we_ram   <= r_we;
			// VRAM: stream the next line too, if it is in this row
			pf_go    <= (PF_EN != 0) && !r_we && (r_addr[26:20] == PF_TAG) && (r_addr[9:4] != 6'h3F);
			pf_was   <= (PF_EN != 0) && !r_we && (r_addr[26:20] == PF_TAG) && (r_addr[9:4] != 6'h3F);
		end
		else if (wq_wp_handoff != wq_ip) begin
			rd_word  <= 0;
			busy_r   <= 1;
			wq_act   <= 1;
			wq_ip    <= wq_ip + 4'd1;
			a_ram    <= wq_q[60:36];
			d_ram    <= wq_q[35:4];
			be_ram   <= wq_q[3:0];
			we_ram   <= 1;
		end
	end
	else if (we_ram && wr_done) begin
		// the longword's second WRITE goes out at this edge: it is in the
		// chip.  The next queued longword is handed over at once, so the
		// controller can take it in IDLE_1, unless a CPU read waits (it goes
		// first) or the scanout is late.
		if (wq_act) wq_rp <= wq_rp + 4'd1;   // the slot is free once it is in the chip
		else ack_tgl <= ~ack_tgl;
		if (wq_act && wq_wp_handoff != wq_ip && req_handoff == req_seen && !(sc_req && sc_urgent)) begin
			wq_ip  <= wq_ip + 4'd1;
			a_ram  <= wq_q[60:36];
			d_ram  <= wq_q[35:4];
			be_ram <= wq_q[3:0];
		end
		else begin
			busy_r <= 0;
			wq_act <= 0;
		end
	end
	else if (ready && !ready_d && !we_ram) begin
		if (sc_act) sc_hi <= dout;
		else line_hold[a_ram[3:2]][31:16] <= dout;
		rd_word  <= 1;
		rd_burst <= 1;
	end
end

sdram #(.CLK_HZ(RAM_CLK_HZ)) sdram
(
	.init      (init),
	.clk       (clk_ram),
	.SDRAM_EN  (1'b1),

	.SDRAM_DQ  (SDRAM_DQ),
	.SDRAM_A   (SDRAM_A),
	.SDRAM_DQML(SDRAM_DQML),
	.SDRAM_DQMH(SDRAM_DQMH),
	.SDRAM_BA  (SDRAM_BA),
	.SDRAM_nCS (SDRAM_nCS),
	.SDRAM_nWE (SDRAM_nWE),
	.SDRAM_nRAS(SDRAM_nRAS),
	.SDRAM_nCAS(SDRAM_nCAS),
	.SDRAM_CKE (SDRAM_CKE),
	.SDRAM_CLK (SDRAM_CLK),

	.sel       (1'b1),
	.addr      ({a_ram, 1'b0}),          // word address of the high word
	.dout      (dout),
	.din       (d_ram[31:16]),
	.din_lo    (d_ram[15:0]),
	.wr        (wr),
	.bs        (be_ram[3:2]),
	.bs_lo     (be_ram[1:0]),
	.wr_done   (wr_done),
	.rd        (rd),
	.ready     (ready),
	.refresh   (refresh),
	.rd_cont   (rd_cont),
	.rd_more   (rd_more),

	.cpsel     (1'b0),
	.cpaddr    (26'd0),
	.cpdin     (16'd0),
	.cprd      (),
	.cpreq     (1'b0),
	.cpbusy    ()
);

endmodule
