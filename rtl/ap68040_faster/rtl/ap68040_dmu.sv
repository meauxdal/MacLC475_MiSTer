//--------------------------------------------------------------------------//
// AP68040 - pipelined MC68040                                            //
//                                                                          //
// ap68040_dmu.sv - data memory unit: D-ATC, data cache, table walker       //
//                                                                          //
// Mirrors the back end's DC1, DC2, EX and WB stages for memory uops.       //
//                                                                          //
// Data cache (MC68040UM section 4): four ways of 2**CSB sets of 16-byte   //
// lines (pkg: 8 Kbytes; the 68040's 4 with CSB 6), physically tagged      //
// (PA31-CSH+1; the set is PA[CSH:4] = LA[CSH:4]).                          //
// A valid and a dirty bit per line; replacement takes the first invalid   //
// way, else a 2-bit counter.  Copyback and write-through cachable,        //
// serialized and nonserialized cache-inhibited modes.  Read-modify-write  //
// (locked) and cache-inhibited accesses bypass the cache: a line they hit //
// is pushed if dirty and invalidated first (4.3.2, 4.6.2, 7.4.1).         //
//                                                                          //
// DC1  D-ATC and TTR lookup, tag compare of the translated page           //
// DC2  fast path: a load (or unlocked read-modify-write) that hits a      //
//      cachable line, within one line, with no older store to the line    //
//      in flight, is answered from the data RAM's registered output.      //
//      Everything else stalls DC2 and runs in the engine.                 //
// WB   a copyback store that hit writes the data RAM in its WB cycle;     //
//      other stores go through the engine.                                 //
//                                                                          //
// The engine runs one job at a time: the DC2 slow path (table walk, line  //
// fill -- the dirty victim pushed afterwards --, cache-inhibited accesses //
// with a matching line pushed and invalidated first, operands crossing a  //
// line in two parts), WB stores, WB maintenance (CINV, CPUSH, PFLUSH,     //
// PTEST) and the instruction side's table walks.  While it uses the       //
// lookup ports it holds DC1 (dm_hold1), one cycle longer than it uses     //
// them so DC1 re-reads its own address.                                   //
//                                                                          //
// Bus snooping (MC68040UM 4.4, 4.7.2, 7.9) through the sn_* port: the    //
// snooper (ap68040_snoop.sv) asks for the cache; the DMU freezes the      //
// engine, holds DC1 and blocks the WB fast store, looks the physical      //
// line up in the tags, the push buffer and a push waiting for the bus,    //
// and applies the snooper's invalidate or sink write to what it found.    //
// An invalidated line also loses its hit in the DC2/EX/WB records and     //
// the engine's current part, so no store lands in a line that left.      //
// One cycle after the port is released re-reads the lookup address of    //
// DC1 or the engine before they run again.                                //
//                                                                          //
// Table walks (MC68040UM 3.2): root, pointer and page descriptors with    //
// indirect page descriptors, 4K/8K pages, accumulated W, U/M history per  //
// table 3-1 (locked read-modify-write where the table says so: the        //
// descriptor is read again with LOCK and written back with LOCK and       //
// LOCKE).  Descriptor reads see the data cache (cachable write-through,  //
// no allocate, 3.2.5); descriptor updates are noncachable and push and    //
// invalidate a matching line.  Like the 68040 (WinUAE cpummu.cpp), a      //
// failed search still creates an ATC entry, with R clear (B set for a bus //
// error): the access that looks the ATC up again takes the fault.         //
//--------------------------------------------------------------------------//

module ap68040_dmu
	import ap68040_pkg::*;
#(
	// DC1's own ATC read port and tag compare beside xlate (65 MHz timing;
	// 0: DC1's hit and way are xlate's, the port is not built)
	parameter bit DC1_ATC = 0,
	// Platform cacheability (MacQuadra800 local change): with PA_IO_SERIAL
	// set, a physical address in neither cacheable window is treated as
	// cache-inhibited, serialized (CM 11) whatever the TTRs or the page say,
	// so a device register is never read on a path that is then discarded
	// -- the Mac ROM runs with translation off, whose default mode is
	// cacheable, and the bus's TCI comes too late to stop a speculative read.
	parameter bit          PA_IO_SERIAL = 0,
	parameter logic [31:0] PA_C0_MASK = 32'h0, PA_C0_MATCH = 32'h0,
	parameter logic [31:0] PA_C1_MASK = 32'h0, PA_C1_MATCH = 32'h0,
	// A plain store that misses the cache (or with the cache off) goes from
	// E_IDLE straight to E_BUS, deciding there what E_W_PART would decide
	// two clocks later, and its bus transfer leaves DC1's lookup good
	// (e_busq).  A store's last piece answers WB at its TA instead of
	// through E_W_DONE.  (Loads gain nothing from the first: a
	// noncachable read waits at E_S_START for the older instructions
	// anyway, dm_older.)
	parameter bit          FAST_BUS = 1,
	// A physical window whose reads have no side effects (a frame buffer
	// that PA_IO_SERIAL makes serialized): a plain read there goes from
	// E_S_START straight to E_BUS without waiting for the older
	// instructions.  Should one of them discard it, nothing was disturbed.
	// Mask 0: off.
	parameter logic [31:0] PA_NS_MASK = 32'h0, PA_NS_MATCH = 32'h0,
	// A load or copyback store across two cache lines, both hits (the fast
	// split job): E_IDLE starts its second lookup itself (no E_S_START
	// clock) and E_SP_3 answers DC2 (no E_S_DONE clock).  8 clocks a
	// split operand become 6.  0: as before.
	parameter bit          FAST_SPLIT = 1,
	// A load across two cache lines makes its second lookup in DC1 (MC68040UM
	// 4.2: two cache accesses): DC1 keeps the uop a second clock, reads the
	// next line's set, and DC2 answers from both captures like any fast
	// load.  Only inside one 2 KB block (the next line has the same tag and
	// page), with both lines hits and nothing writing either meanwhile;
	// anything else takes the engine's split job as before.  0: off.
	parameter bit          DC1_SPLIT = 1,
	// A store that misses and allocates its line (copyback) takes the two
	// shortcuts a load's miss has: the line read goes to the bus from
	// E_IDLE or E_S_ACT with victim selection in parallel (no E_FILL, E_FILLW,
	// E_FILL_W, E_BUS), and with no dirty victim the fill's own result
	// answers the lookup (no E_S_XL, E_S_XLW, E_S_XL2, E_S_ACT).  0: off.
	parameter bit          FAST_STMISS = 1,
	// A load's own line fill answers it at the beat that brings its bytes
	// (critical long word first), not at the line's last beat: MC68040UM
	// 4.6.1, the line read buffer makes the requested data "immediately
	// available to the IU".  The engine stays on the bus, installs the line
	// at the last beat and goes idle; while it waits, other accesses that
	// hit in the cache go on ("other IU accesses that hit in the cache are
	// supplied data").  0: off (the answer at the last beat).
	parameter bit          EARLY_LD = 1,
	// A slow DC2 job whose E_S_START would only copy DC2's lookup and go on
	// to E_S_ACT does that copy as it is scheduled and starts in E_S_ACT, a
	// clock sooner (a miss's line read goes to the bus a clock earlier).
	// 0: through E_S_START as before.
	parameter bit          FAST_SSTART = 1,
	// ... and the beat that answers a load (EARLY_LD) releases DC2 in its
	// own clock, its long word taken from the bus there, instead of through
	// the registered answer a clock later.  MC68040UM 10.1: a miss adds
	// "the number of clocks for the memory access (first bus cycle if the
	// operand access results in a line memory access)".  0: registered.
	parameter bit          FAST_ANS = 1,
	// ... and while that fill finishes, a later load of the same line is
	// answered from the line read buffer once the long words it needs have
	// arrived (4.6.1: the buffer's data is available to the IU as it
	// arrives), not after the install.  0: off (it waits for the install).
	parameter bit          LB_LD = 1,
	// A store's own line fill (FAST_STMISS, the miss allocating its line)
	// installs the line and releases DC2 at its last beat's TA, as a load's
	// does (no E_FILL_INS, E_S_NEXT, E_S_DONE): the store then writes the way
	// just installed in WB, two clocks after the install.  And a copyback
	// store's slow job skips E_S_START as a load's does (FAST_SSTART).
	// MC68040UM 4.4.2: the new line "is then updated with the write data".
	// 0: through E_FILL_INS as before.
	parameter bit          FAST_STDONE = 1,
	// An instruction with no memory access in DC1 does not wait there for
	// the engine (a fill, a push, a store's job): it has nothing to look up.
	// 0: it waits as a memory access does.
	parameter bit          FREE_DC1 = 1,
	// LB_LD answers a load from the beat arriving this clock as well as the
	// beats already collected (see lb_beat).  0: collected beats only.
	parameter bit          LB_BEAT = 1,
	// The dirty victim waiting in the push buffer goes to the bus from
	// E_IDLE (the request set up and raised there, as E_S_ACT does for a
	// fill) rather than through E_PUSHV_B and E_BUS: two clocks earlier.
	// MC68040UM 4.6.2: the push follows the line read.  0: as before.
	parameter bit          FAST_PUSH = 1,
	// FAST_PUSH's request is up before E_IDLE's edge: from the fill's
	// beats on (an early fill, which ends straight in E_IDLE) the BIU takes
	// it back to back at the fill's last TA (its B2B), and in E_IDLE itself
	// from the push buffer's registers, so the push's TS follows the line
	// read at once (MC68040UM 4.6.2) rather than two clocks later.  Kit 2:
	// a victim push costs silicon about what a CPUSHA push does.
	// 0: E_IDLE raises e_breq for the next clock, as before.
	// A83 (on) crashed in Speedometer's graphics tests: Unimplemented
	// Instruction at ROM 4080E71A, mid BSR.W, a return address off by 2.
	// On again on trial: that fits a lost half of a stack push across two
	// lines, the store_holds race fixed for A87 (st_holds1), which a
	// faster push could make likelier.  memsweep passes with it on and the
	// fix in.  If it crashes again, turn it off.
	parameter bit          PRE_PUSH = 1,
	// CPUSH's scan pushes a dirty line from E_M_SCAN2 itself: the scan's
	// stolen read already holds the set's data and tags, so the line goes
	// to the push buffer there (E_PUSHV_W's work) and E_PUSHV and E_PUSHVW
	// go; after the push the scan goes on at the next way, its valid and
	// dirty copy kept by the write port, not from E_M_SCAN's reread of
	// the set.  About 14 clocks a dirty line become 9 (zero-wait memory).
	// Silicon's kit 2 rows put a CPUSHA push at about a victim push's
	// cost.  0: E_PUSHV, then the set read again.
	parameter bit          FAST_CPUSH = 1,
	// An unlocked read-modify-write's miss (ADDQ #,(An) and the like) skips
	// E_S_START and is answered at its fill's last beat, as a load's is: its
	// read is a load's (MC68040UM 4.6.1) and its write in WB a hit in the way
	// just installed.  0: E_S_START, then E_FILL_INS, E_S_ACT, E_S_NEXT, E_S_DONE.
	parameter bit          FAST_RMW = 1,
	// A copyback store that misses and allocates its line (FAST_STDONE) is
	// answered at its fill's first beat, as a load is (EARLY_LD), not at the
	// last: it goes on to WB while the line comes in, and WB merges its bytes
	// into the line read buffer (bo_line, the later beats keeping out of
	// them), so the line is installed dirty at the last beat with the store
	// in it.  The instructions behind it go on meanwhile, and the next miss
	// reaches DC2 as the fill ends instead of about four clocks after.
	// Silicon's kit 2 rows have a store miss cost what a load miss does.
	// MC68040UM 4.4.2, 4.6.1.  0: answered at the last beat (FAST_STDONE).
	parameter bit          EARLY_ST = 1,
	// An unlocked read-modify-write's miss (FAST_RMW) in a copyback page is
	// answered at the beat that brings its long word, as a load is
	// (EARLY_LD), not at the fill's last beat: its write then goes into the
	// line read buffer from WB as an early store's does (wb_lbm), and the
	// line is installed dirty at the last beat.  No load is answered from
	// the buffer meanwhile (lb_ok).  Silicon's kit 2 ADDQ.L #1,(A1) miss
	// rows cost about what a load miss does.  0: answered at the last beat.
	// Off: on hardware (A81) it corrupted the Mac OS heap within a
	// Speedometer run, though every sim passed; see
	// docs/EARLY_RMW_A81_CRASH.md.
	parameter bit          EARLY_RMW = 0,
	// A cachable load that misses in a fresh DC2 lookup (one part, not
	// locked, not MOVE16, no older store to its line in WB) starts its line
	// fill from E_IDLE, as a store's miss does (FAST_STMISS), instead of
	// through E_S_ACT: the request reaches the BIU a clock sooner.  E_S_ACT's
	// other cases (a fault, a serialized or inhibited read) do not qualify.
	// 0: through E_S_ACT as before.
	parameter bit          FAST_LDMISS = 0,
	// A plain read of the no-side-effect window (PA_NS_*: the frame buffer)
	// that DC2 hands the engine fresh goes from E_IDLE straight to E_BUS,
	// E_S_START's copy and request set up as it is scheduled: the request
	// reaches the BIU a clock sooner.  QuickDraw's VRAM reads are one bus
	// transfer each; kit 2 has silicon at 5.2 clocks a read in all sizes,
	// the core at 6 a read cache hit.  0: through E_S_START as before.
	parameter bit          FAST_NSRD = 1,
	// A MOVE16 source line that hits in a fresh DC2 lookup (cachable, not
	// locked, cache on) goes from E_IDLE straight to E_S_RDW, E_S_START's
	// copy and the stolen line read set up as it is scheduled, and E_S_RD2
	// answers DC2 itself (E_S_NEXT's and E_S_DONE's work): 3 clocks less a
	// MOVE16.  Not with an older store to the line in WB (hz: its write
	// could land as the line is read) or a write to the set at this edge.
	// Kit 2: silicon's MOVE16 costs 9.39 clocks to VRAM, the core's 15.
	// 0: E_IDLE, E_S_START, E_S_RDW, E_S_RD2, E_S_NEXT, E_S_DONE as before.
	parameter bit          FAST_M16RD = 1,
	// The early MOVE16 store (m16_pre1) as its source read leaves DC2 right
	// after its stolen line read: DC1's lookup is stale then (the steal had
	// the ports), so the store would wait a clock for a fresh one.  It uses
	// instead the last good lookup it made before the steal (m16s), kept
	// while nothing could change it, and leaves DC1 at once: 1 clock less a
	// MOVE16.  0: the store waits for a fresh lookup, as before.
	parameter bit          FAST_M16ST = 1,
	// A copyback store that misses in the set an answered access's fill is
	// still filling (EARLY_LD, the victim's steps done) goes on to DC2
	// instead of waiting in DC1 for the install: the install adds only the
	// fill's line, so a miss of another line stays a miss, and its allocate
	// starts from E_IDLE at the install (or after the read's victim push).
	// A copy whose source and destination lie a multiple of 1 Kbyte apart
	// met this wait on every line.  A lookup that hits, or misses the fill's
	// own line, waits as before.  0: every lookup of that set waits.
	parameter bit          SAME_SET_ST = 1,
	// ... and that store's allocate is asked for at the fill's last TA,
	// back to back (as PRE_PUSH's push), instead of from E_IDLE a clock
	// after the install and then the BIU's request clock: 2 clocks less
	// between the read fill and the allocate.  Only with no push waiting,
	// nothing older than the store but loads, and the store's set the
	// fill's (the valid bits read there, the install laid over them).
	// E_IDLE takes the grant first.  0: the allocate starts from E_IDLE.
	parameter bit          ALLOC_PRE = 1
)
(
	input  logic        clk,
	input  logic        nreset,

	// back end
	input  logic        adv_ag,
	input  logic        dm_req,
	input  logic [31:0] dm_va,
	input  logic  [1:0] dm_mem,
	input  logic  [1:0] dm_msz,
	input  logic  [2:0] dm_fc,
	input  logic        dm_lock,
	input  logic        dm_locke,
	input  logic        dm_super,
	input  logic        dm_noalloc,
	input  logic        dm_pastc,       // read past the cache (a hit pushed and invalidated first)
	input  logic  [1:0] dm_ack,         // acknowledge cycle: 1 IACK, 2 BKPT
	input  logic  [2:0] iack_lvl,
	input  logic        dm_older,       // uops older than DC2 still in EX or WB
	input  logic        dm_s1,          // DC2's load is a second slot's: the fast path only
	input  logic        adv_dc1,
	input  logic        adv_dc2,
	input  logic        adv_ex,
	input  logic        adv_wb,
	input  logic        kill_now,
	output logic        dm_hold1,       // DC1 must hold (the engine owns its ports)
	output logic        dc2_rdy,
	output logic [31:0] ldata,
	output logic [31:0] ldata_al,       // the aligned long (or word, low half)
	output logic        ldata_alv,      // ... is the load's data
	output logic        fault,
	output logic  [7:0] fvec,
	output logic [31:0] faddr,
	output logic [15:0] fssw,
	input  logic        st_v,
	input  logic [31:0] st_data,
	output logic        st_rdy,
	output logic        st_fault,
	output logic [15:0] st_fssw,
	output logic [31:0] st_faddr,

	// WB maintenance: CINV/CPUSH/PFLUSH/PTEST
	input  logic        mt_v,
	input  logic  [2:0] mt_op,          // MT_*
	input  logic  [1:0] mt_scope,       // 1 line, 2 page, 3 all
	input  logic  [1:0] mt_caches,      // bit 0 DC, bit 1 IC
	input  logic [31:0] mt_addr,
	input  logic  [2:0] mt_fc,          // DFC (PTEST/PFLUSH)
	input  logic        mt_ng,          // PFLUSHN/PFLUSHAN: spare global entries
	input  logic        mt_wr,          // PTESTW
	output logic        mt_done,
	output logic [31:0] mt_mmusr,       // PTEST: the MMUSR
	output logic        mt_fault,       // CPUSH: a push ended in TEA (an access error),
	output logic [15:0] mt_fssw,        // ... its SSW and
	output logic [31:0] mt_faddr,       // ... the push's address

	// control registers
	input  logic [31:0] cacr,
	input  logic [31:0] tc,
	input  logic [31:0] urp,
	input  logic [31:0] srp,
	input  logic [31:0] dtt0,
	input  logic [31:0] dtt1,
	input  logic [31:0] itt0,
	input  logic [31:0] itt1,
	input  logic        cdis,           // CDIS: caches disabled (contents kept)
	input  logic        mdis,           // MDIS: no page translation (TTRs still apply)
	output logic        tw_busy,        // a table search is running (PST)

	// instruction side: table walks for the I-ATC, ATC/cache maintenance
	input  logic        iw_req,
	input  logic [31:0] iw_va,
	input  logic        iw_fc2,
	output logic        iw_done,
	output atce_t       iw_ent,
	output logic        ic_inv,         // invalidate instruction cache lines
	output logic  [1:0] ic_inv_scope,   // 1 line, 2 page, 3 all
	output logic [31:0] ic_inv_pa,
	input  logic        ic_inv_done,
	output logic        iatc_flush_all,
	output logic        iatc_flush_page,
	output logic        iatc_flush_ng,
	output logic [31:0] iatc_flush_la,
	output logic        iatc_flush_fc2,
	output logic        iatc_wr,        // table walk result into the I-ATC
	output logic [31:0] iatc_wla,
	output logic        iatc_wfc2,
	output atce_t       iatc_went,

	// BIU client
	output logic        b_req,
	output busreq_t     b_breq,
	output logic [127:0] b_wdata,
	input  logic        b_gnt,
	input  logic        b_done,
	output logic        b_drop,         // the push the BIU holds for a retry: dropped
	input  logic        b_err,
	input  logic        b_rvalid,
	input  logic [31:0] b_rdata,
	input  logic  [1:0] b_rbeat,
	input  logic        b_ravec,
	input  logic        b_rtci,

	// bus snooper
	input  logic        sn_req,         // level: the snooper wants the cache
	input  logic [31:0] sn_pa,
	output logic        sn_look,        // pulse: sn_hit/sn_dirty/sn_line valid
	output logic        sn_hit,
	output logic        sn_dirty,
	output logic [127:0] sn_line,        // with sn_look: the line found
	input  logic        sn_inv,         // pulse: invalidate what was found
	input  logic        sn_wr,          // pulse: write into what was found
	input  logic [15:0] sn_wbe,         // the bytes, of...
	input  logic [31:0] sn_wword,       // ...this long word on every long word

	// observation only, for perf counters: [2:0] engine state class (see the
	// end), [3] DC2 holds a valid uop, [4] WB holds a valid uop; one-clock
	// strobes for frame buffer accesses as the engine takes them: [5] read
	// sent straight to the bus, [6] read through the general path, [7] such
	// a read that is split, [8] store posted, [9] store through the general
	// path, [10] such a store that is split; and for the MMU and caches:
	// [11] a table walk started, [12] a PFLUSH (any scope), [13] a
	// CINV/CPUSH reaching the instruction cache, [14] a line pushed by CPUSH;
	// [15] a load in DC2 waits for an older store to its bytes (fast_wait)
	output logic [15:0] dbg_perf
);

localparam logic [2:0] MT_CINV = 3'd1, MT_CPUSH = 3'd2, MT_PFLUSH = 3'd3, MT_PTEST = 3'd4;
// the SSW of a bus error on a line push (figure 8-6): a write, SIZE line,
// TT normal, TM 0 (push)
localparam logic [15:0] SSW_PUSH = 16'h0060;

// MDIS, sampled once here: DC1's registered translation decision (m1_tp)
// is formed from the pin a clock ahead, so the two always agree
logic mdis_q = 1'b0;
always_ff @(posedge clk) mdis_q <= mdis;
wire tc_e   = tc[15] && !mdis_q;
wire tc_e_n = tc[15] && !mdis;      // (tc_e at the next clock)
wire tc_p  = tc[14];
wire dc_en = cacr[31] && !cdis;

//--------------------------------------------------------------------------
// stage records
//--------------------------------------------------------------------------
typedef struct packed {
	logic        v;
	logic [31:0] a;        // logical address
	logic  [1:0] mem;
	logic  [1:0] msz;
	logic  [2:0] fc;
	logic        lock;
	logic        locke;
	logic        smode;    // FC2
	logic        noalloc;
	logic        pastc;    // read past the cache: the level-7 vector fetch
	logic  [1:0] ack;      // acknowledge cycle (TT=3): 1 IACK, 2 BKPT
} req_t;

// translation and lookup result of one access part
typedef struct packed {
	logic        ok;       // translation known
	logic        flt;      // access fault (ATC/TTR)
	logic        walk;     // needs a table search (ATC miss or M update)
	logic [31:0] pa;
	logic  [1:0] cm;
	logic  [1:0] upa;
	logic        hit;      // the line is in the cache
	logic  [1:0] way;
} xres_t;

typedef struct packed {
	req_t        r;
	xres_t       x;        // part 0 (the only part unless split)
	logic        split;    // crosses a line: part 1 at the next line
	xres_t       x1;
	logic        fast;     // DC2 can answer from the RAM output
	logic        sfast;    // a load across a line whose first part hit:
	                       // DC2's copy holds it, one lookup for the rest
	logic        m16a;     // a MOVE16 store whose source read had nothing
	                       // older in flight (see m16_pre)
	logic        pre;      // ... whose bus write the engine started early
} mrec_t;

req_t  m1;
mrec_t m2, m3, m4;

function automatic logic [2:0] nbytes(input logic [1:0] msz);
	case (msz)
		SZ_B:    nbytes = 3'd1;
		SZ_W:    nbytes = 3'd2;
		SZ_L:    nbytes = 3'd4;
		default: nbytes = 3'd0;     // line
	endcase
endfunction

// MOVES to the instruction spaces is a data reference (MC68040UM table 3-2)
function automatic logic [1:0] fc_tt(input logic [2:0] fc);
	fc_tt = (fc == 3'd1 || fc == 3'd2 || fc == 3'd5 || fc == 3'd6) ? TT_NORMAL : TT_ALT;
endfunction
function automatic logic [2:0] fc_tm(input logic [2:0] fc);
	fc_tm = (fc == 3'd2) ? 3'd1 : (fc == 3'd6) ? 3'd5 : fc;
endfunction

// TTR match on A31-24 with mask, E, and the S field
function automatic logic ttr_hit(input logic [31:0] t, input logic [31:0] a,
                                 input logic s);
	ttr_hit = t[15] && (((a[31:24] ^ t[31:24]) & ~t[23:16]) == 8'd0) &&
	          (t[14] || (t[13] == s));
endfunction

// n bytes at offset o of a line, right aligned
function automatic logic [31:0] take(input logic [127:0] line, input logic [3:0] o,
                                     input logic [2:0] n);
	logic [31:0] v;
	v = '0;
	for (int i = 0; i < 4; i++)
		if (3'(i) < n) v = {v[23:0], line[127 - 8*(o + i) -: 8]};
	take = v;
endfunction

// A write of n bytes from the top of d (left aligned) at offset o of a
// line: the operand rotated onto the byte lanes, as the bus would carry
// it, is replicated over the line's four long words, and the byte enables
// pick the bytes (byte o+i is on lane (o+i) mod 4, which holds byte i).
function automatic logic [31:0] lanes32(input logic [31:0] d, input logic [1:0] o);
	case (o)
		2'd0:    lanes32 = d;
		2'd1:    lanes32 = {d[7:0], d[31:8]};
		2'd2:    lanes32 = {d[15:0], d[31:16]};
		default: lanes32 = {d[23:0], d[31:24]};
	endcase
endfunction
function automatic logic [15:0] bmask(input logic [3:0] o, input logic [2:0] n);
	logic [3:0] m;
	m = 4'b1111 << (3'd4 - n);
	bmask = {m, 12'd0} >> o;
endfunction

function automatic logic [3:0] dmask(input logic [15:0] be);
	dmask = {|be[15:12], |be[11:8], |be[7:4], |be[3:0]};
endfunction

// left-align an operand of msz
function automatic logic [31:0] lalign(input logic [31:0] d, input logic [1:0] msz);
	case (msz)
		SZ_B:    lalign = {d[7:0], 24'd0};
		SZ_W:    lalign = {d[15:0], 16'd0};
		default: lalign = d;
	endcase
endfunction

//--------------------------------------------------------------------------
// storage
//--------------------------------------------------------------------------
// line valid and dirty, per set and way: one word per set, {dirty[3:0],
// valid[3:0]}, in LUT RAMs written as flip-flops were (at the edge) and
// read without a clock.  A LUT RAM is 32 deep whatever its width up to 20,
// so the ways share a word: copies at DC1's set (valid and dirty), at the
// engine's or the snoop's (valid; a snoop freezes the engine), at the
// scan's (dirty), and at the write's set, which forms the word written
// (the ways not written keep their bits).  A clear of every line (CINVA,
// reset) sweeps the sets (E_M_CLR)
(* ramstyle = "MLAB, no_rw_check" *) logic [7:0] lsd [1<<CSB];    // DC1's set
(* ramstyle = "MLAB, no_rw_check" *) logic [7:0] lse [1<<CSB];    // lv_ra
(* ramstyle = "MLAB, no_rw_check" *) logic [7:0] lsw [1<<CSB];    // the write's set
logic [CSB-1:0] lv_ra;                // the engine copy's read: see below
wire   [3:0] lvd_q;                // DC1's set (m1)
wire   [3:0] lve_q;                // the engine's (or the snoop's) set
logic [CSB-1:0] clr_i;                // the clear sweep's set
logic        clr_rst;              // ... after reset (else CINVA: then E_M_IC)
// synthesis translate_off
logic [3:0]  lv  [1<<CSB];          // (simulation: the flip-flop model, checked)
// synthesis translate_off
initial for (int i = 0; i < (1 << CSB); i++) lv[i] = 4'd0;
// synthesis translate_on
// synthesis translate_on
// dirty [set][way] (the push writes the whole line): read at the scan's
// set, the snooped set, the walk's descriptor set, else the fill/push set
// (they never read at once: a snoop freezes the engine).  No clear: every
// read is of a valid line, and whatever makes a line valid writes its
// dirty bit
logic [CSB-1:0] ld_ra;
wire   [7:0] lsm_q = lse[lv_ra];
wire   [3:0] ld_q  = lsm_q[7:4];
// the maintenance scan's set, its valid and dirty bits: a copy the write
// port keeps current (the scan's decision reads 4 bits, not 256)
logic [CSB-1:0] sc_set;
logic  [3:0] sc_lv, sc_ld;
logic [1:0]  rrc;                  // replacement counter

// lookup ports: DC1, or the engine while it holds DC1
logic        steal, steal_q;
logic [31:0] st_la;                // engine lookup address (logical, for the ATC)
logic        st_fc2;
logic [CSB-1:0] st_set;               // engine data/tag set

// snoop port phases: A presents the snooped set, B compares, H holds the
// cache for the snooper's action, R re-reads the owner's address
typedef enum logic [2:0] { SN_IDLE, SN_A, SN_B, SN_H, SN_R } snph_t;
snph_t       sn_ph;
wire         sn_frz  = (sn_ph != SN_IDLE);
assign       b_drop  = bo_cancel && bo_ingnt && (e_st == E_BUS_W);
wire         sn_rset = (sn_ph == SN_A) || (sn_ph == SN_B);   // B: the line stays readable in H
logic  [1:0] sn_src;               // found in: 0 a cache way, 1 push buffer, 2 queued push
logic        sn_pvm, sn_bom;       // ... and (whatever sn_src says) the push buffer's
                                   // line, the queued push's line: both go with it
logic  [1:0] sn_way;
logic        bo_cancel;            // the queued push was invalidated by a snoop
logic        bo_ingnt;             // the engine's transfer is the BIU's (granted)
logic  [3:0] bo_got;               // a line read: the long words that arrived

// The lookup set: AG's address (late: register read, address adders)
// passes one LUT; the other choices are registers, merged beforehand.
// Each way's RAMs get their own copy of that LUT (fanout 18, not 72).
// DC1's second lookup (DC1_SPLIT): m1_go2 is the first lookup's clock of a
// load that will make one, m1_n the clocks of the second (the RAMs, the
// valid bits and the stale tracking then look at the next set, m1_set1)
logic        m1_go2;
logic        m1_n, m1_nq;          // second lookup; ... past its first clock
logic        sp_bad;               // something wrote or disturbed the first line since
logic        sp_ok1;               // the first lookup was a usable hit
logic        sp_dist;              // this clock disturbs the first capture
xres_t       sp_x1;                // ... its result
logic [31:0] sp_hi;                // ... its line's last long word, merges applied
logic        m2_ph2;               // DC2's uop made the second lookup
logic        m2_st2;               // ... a store, both its lines copyback hits: WB writes them
wire [CSB-1:0] m1_set1 = CSB'(m1.a[CSH:4] + 1'd1);
wire [CSB-1:0] m1_se   = m1_n ? m1_set1 : m1.a[CSH:4];
wire [CSB-1:0] la_alt = sn_rset ? sn_pa[CSH:4] : steal ? st_set :
                        (m1_go2 || m1_n) ? m1_set1 : m1.a[CSH:4];
wire        la_ag    = adv_ag && !sn_rset && !steal;

// tags: port A for lookups (DC1 or stolen), port B for engine reads/writes
logic [CTW-1:0] tq_a [4];
// the tags as the RAM read them, without the same-edge write laid over:
// DC1's compare.  Tags are written only by the engine's fill (tw_b), and a
// DC1 lookup with the engine busy is stale (m1_stale) and not used, so the
// bypass's compare and multiplexer stay off DC1's hit
logic [CTW-1:0] tq_r [4];
logic        m1_stale;          // DC1's lookup is not to be used (below)
// SAME_SET_ST: DC1's lookup is stale only because an early fill (victim
// steps done) is to install in its set: good otherwise (m1_fso); the last
// clock's such lookup was a store's usable copyback miss of another line
// (ss_q, registered: the tag compare stays off DC1's hold); DC2's store
// came so, and that fill's install leaves its miss as it is (m2_ssm)
logic        m1_fso, ss_q, m2_ssm;
logic [CTW-1:0] tq_b [4];
logic        tw_b;
logic [CSB-1:0] tset_b;
logic  [1:0] tway_b;
logic [CTW-1:0] twd_b;

// data: write port for stores and fills, read port for DC1 / engine
logic  [63:0] dqc;                 // DC1's two long words, every clock
logic  [63:0] dq2, dqh2;           // DC2's two long words (at its address and
                                   // the next), and its own, held
logic         dq_new;              // DC2 took a new uop at the last edge: dqc
xres_t        x_dc1;               // DC1's translation and lookup
logic [127:0] dq_rn [4];           // unregistered output (engine)
logic         dw;
logic [CSB-1:0] dw_set;
logic  [1:0]  dw_way;
logic [15:0]  dw_be;
logic  [1:0]  dw_src;              // 0 dw_word on every long word, 1 bo_line, 2 pv_line
logic [31:0]  dw_word;
logic [127:0] dw_wdata;
// the previous cycle's RAM write (it landed at the last edge)
logic         dwq;
logic [CSB-1:0] dwq_set;
logic  [1:0]  dwq_way, dwq_src;
logic [15:0]  dwq_be;
logic [31:0]  dwq_word;
always_ff @(posedge clk) begin
	dwq <= dw; dwq_set <= dw_set; dwq_way <= dw_way; dwq_src <= dw_src;
	dwq_be <= dw_be; dwq_word <= dw_word;
end
// bytes of a long word (on every long word of a line) merged into a line
function automatic logic [127:0] mrg(input logic [127:0] l, input logic [15:0] be,
                                     input logic [31:0] w);
	for (int i = 0; i < 16; i++) if (be[i]) l[8*i +: 8] = w[8*(i % 4) +: 8];
	mrg = l;
endfunction
// the two long words of a line from long word k (the second wraps): every
// byte DC2 reads -- the operand (at most four bytes from its address) and
// AG's aligned long word -- is in them
function automatic logic [63:0] pair(input logic [127:0] l, input logic [1:0] k);
	pair = {l[127 - 32 * k -: 32], l[127 - 32 * 2'(k + 2'd1) -: 32]};
endfunction
// a write merged into such a pair (be per byte of the line as mrg's)
function automatic logic [63:0] mrg2(input logic [63:0] p, input logic [1:0] k,
                                     input logic [15:0] be, input logic [31:0] w);
	for (int b = 0; b < 8; b++) begin
		logic [3:0] lb;
		lb = 4'(4 * k + b);                       // the byte's offset in the line
		if (be[4'd15 - lb]) p[63 - 8*b -: 8] = w[31 - 8*(b % 4) -: 8];
	end
	mrg2 = p;
endfunction

// the WB fast store of this cycle (its RAM write is dw next cycle): merged
// into DC2's copy now, so a load behind it does not wait for that write
logic         wfm;
logic [CSB-1:0] wfm_set;
logic  [1:0]  wfm_way;
logic [15:0]  wfm_be;
logic [31:0]  wfm_word;
logic         dwp;            // this cycle's dw was merged a cycle ago (wfm)

// Each way's write enable is a bit of a one-hot vector built here, not a
// `== 2'(genvar)` compare in the port list: Vivado 2023.2 synthesis
// evaluates that compare wrongly for some ways, finds their write enables
// equal (or constant 0), and merges or removes the RAMs (Synth 8-223
// decloning, 8-7257), so a write to one way lands in another.
wire [3:0] tw_b_w = tw_b ? 4'b0001 << tway_b : 4'b0000;
wire [3:0] dw_w   = dw   ? 4'b0001 << dw_way : 4'b0000;
genvar gw;
generate
	for (gw = 0; gw < 4; gw++) begin : g_way
		(* keep *) wire [CSB-1:0] la_set_n = la_ag ? dm_va[CSH:4] : la_alt;
		ap68040_tdp #(.AW(CSB), .DW(CTW), .WRITE_A(0)) tag (
			.clk(clk),
			.addr_a(la_set_n), .we_a(1'b0), .wd_a('0), .q_a(tq_a[gw]),
			.qa_raw(tq_r[gw]), .qa_bv(), .qa_bd(),
			.addr_b(tset_b), .we_b(tw_b_w[gw]), .wd_b(twd_b), .q_b(tq_b[gw])
		);
		ap68040_sdp_be #(.AW(CSB), .NB(16), .OREG(0)) dat (
			.clk(clk),
			.we(dw_w[gw]), .waddr(dw_set), .wbe(dw_be), .wdata(dw_wdata),
			.raddr(la_set_n), .oce(1'b1), .q(dq_rn[gw])
		);
	end
endgenerate

// DC2's copy of the line its lookup hit (only that way is ever read: the
// fast load, a split load's first part, AG's aligned word): byte writes to
// it are merged in (the RAM output misses the writes landing at the last
// edge and this one), so a load after a store to its line stays on the
// fast path
// (Both are captured every clock and the registered advance picks: the
// stall chain behind adv_dc1 is too late for a 128-bit enable.)
// (the line by the one-hot match, AND-OR; the merges that apply to it are
// registered beside it -- their bytes, data, and whether they hit it -- and
// laid over it in DC2, off the hit path: without a match the line is not
// used)
logic [15:0] mc_be [3];
logic [31:0] mc_w  [3];
logic  [2:0] mc_v;
always_ff @(posedge clk) begin
	logic  [63:0] l;
	logic  [63:0] h2;
	// (each way's two long words picked by the registered address, then
	// the hit way: the late match selects 64 bits, not the line)
	l = '0;
	for (int j = 0; j < 4; j++) if (d1_mj[j]) l = l | pair(dq_rn[j], m1.a[3:2]);
	dqc <= l;
	mc_v[0] <= dwq && dwq_src == 2'd0 && dwq_set == m1_se && d1_mj[dwq_way];
	mc_v[1] <= dw && dw_src == 2'd0 && dw_set == m1_se && d1_mj[dw_way];
	mc_v[2] <= wfm && wfm_set == m1_se && d1_mj[wfm_way];
	// the second lookup's first clock: dqc and the merges are still the
	// first line's; keep its last long word (the operand starts there)
	if (m1_n && !m1_nq) begin
		logic [63:0] p1;
		p1 = dqc;
		for (int k = 0; k < 3; k++) if (mc_v[k]) p1 = mrg2(p1, 2'd3, mc_be[k], mc_w[k]);
		sp_hi <= p1[63:32];
	end
	mc_be[0] <= dwq_be; mc_w[0] <= dwq_word;
	mc_be[1] <= dw_be;  mc_w[1] <= dw_word;
	mc_be[2] <= wfm_be; mc_w[2] <= wfm_word;
	h2 = dq2;
	if (dw && dw_src == 2'd0 && dw_set == m2.r.a[CSH:4] && dw_way == m2.x.way)
		h2 = mrg2(h2, m2.r.a[3:2], dw_be, dw_word);
	if (wfm && wfm_set == m2.r.a[CSH:4] && wfm_way == m2.x.way)
		h2 = mrg2(h2, m2.r.a[3:2], wfm_be, wfm_word);
	dqh2 <= h2;
	dq_new <= adv_dc1;
end
// DC2: its two long words of the captured line, with the merges (in the
// order they were made)
logic [63:0] dqc_m2;
always_comb begin
	dqc_m2 = dqc;
	for (int k = 0; k < 3; k++) if (mc_v[k]) dqc_m2 = mrg2(dqc_m2, m2.r.a[3:2], mc_be[k], mc_w[k]);
end
// (a uop that made the second lookup: the first line's last long word, then
// the next line's first -- dqc's second, long word 3's pair wraps to 0)
assign dq2 = dq_new ? (m2_ph2 ? {sp_hi, dqc_m2[31:0]} : dqc_m2) : dqh2;

//--------------------------------------------------------------------------
// D-ATC
//--------------------------------------------------------------------------
logic        atc_hit;
atce_t       atc_e;
logic  [3:0] atc_hv, atc_hvd;
logic [19:0] atc_wpa [4], atc_wpad [4];
logic  [3:0] m1_aset;            // DC1's ATC set, registered with its address
// The main ATC port's set, a flip-flop: DC1's (m1_aset) one cycle, the
// stolen address's the cycle after the engine stole the port.  The engine
// reads the port a cycle or more after it sets st_la, and DC1 is held the
// cycle after a steal ends (steal_q): neither uses the lagging cycle.
// (its fanout capped: it reaches every way's entry array, and the
// fitter duplicates it per way rather than routing one copy to all)
(* altera_attribute = "-name MAX_FANOUT 14" *) logic [3:0] atc_set_q;
// ... and the page and FC2 its tags are compared with, registered the same
// way (no multiplexer between the steal flag and the compare)
logic [31:12] atc_la_q;
logic         atc_fc2_q;
logic        atc_wr;
logic [31:0] atc_wla;
logic        atc_wfc2;
atce_t       atc_went;
logic        atc_fall, atc_fpage, atc_fng;

logic        tw_upd;              // the search updates an entry (first write: M)
logic  [3:0] tw_hw;               // ... in this way (the ATC's hit vector then)
ap68040_atc #(.SAME_SEARCH(0), .EXT_SET(1)) datc (
	.clk(clk), .nreset(nreset), .p8k(tc_p),
	.la({atc_la_q, 12'd0}), .fc2(atc_fc2_q), .set_m(atc_set_q),
	.hit(atc_hit), .ent(atc_e), .hv(atc_hv), .wpa(atc_wpa),
	.la_d(m1.a), .fc2_d(m1.smode), .set_d(m1_aset), .hv_d(atc_hvd), .wpa_d(atc_wpad),
	.wr(atc_wr), .wla(atc_wla), .wfc2(atc_wfc2), .went(atc_went),
	.wsame(tw_upd), .wsame_hv(tw_hw),
	.flush_all(atc_fall), .flush_page(atc_fpage), .flush_nonglobal(atc_fng)
);

//--------------------------------------------------------------------------
// translation and cache tag compare of a lookup
//--------------------------------------------------------------------------
function automatic xres_t xlate(input logic [31:0] la, input logic s, input logic wr,
                                input logic alt,
                                input logic hitv, input atce_t e,
                                input logic [CTW-1:0] t0, input logic [CTW-1:0] t1,
                                input logic [CTW-1:0] t2, input logic [CTW-1:0] t3,
                                input logic [3:0] valid);
	xres_t x;
	logic tt0, tt1;
	logic [CTW-1:0] tg;
	x = '0;
	tt0 = ttr_hit(dtt0, la, s);
	tt1 = ttr_hit(dtt1, la, s);
	// (MOVES to an alternate address space, SFC/DFC 0, 3, 4, 7: MC68040UM
	// 3.2.5 calls it a physical access without translation; WinUAE -- the
	// cputest oracle, and the reference this core is validated against --
	// translates every space through the root FC2 selects, and t_mmu
	// 177-180 pin that: alt is ignored here, the bus still shows TT=2, TM=FC)
	if (tt0 || tt1) begin
		x.ok  = 1'b1;
		x.pa  = la;
		x.cm  = tt0 ? dtt0[6:5] : dtt1[6:5];
		x.upa = tt0 ? dtt0[9:8] : dtt1[9:8];
		x.flt = wr && (tt0 ? dtt0[2] : dtt1[2]);
	end
	else if (!tc_e) begin
		// translation disabled, no TTR match: cachable/write-through, not
		// write protected, UPA 0 (MC68040UM 3.1.2)
		x.ok = 1'b1;
		x.pa = la;
		x.cm = 2'b00;
	end
	else if (hitv) begin
		x.pa  = {e.pa[19:1], tc_p ? la[12] : e.pa[0], la[11:0]};
		x.cm  = e.cm;
		x.upa = e.upa;
		if (!e.r || (e.s && !s) || (wr && e.w)) begin
			x.flt = 1'b1;      // nonresident, supervisor only, write protected
			x.ok  = 1'b1;
		end
		else if (wr && !e.m) x.walk = 1'b1;   // first write: set M (3.3)
		else x.ok = 1'b1;
	end
	else x.walk = 1'b1;
	if (PA_IO_SERIAL && x.ok && !x.flt &&
	    ((x.pa & PA_C0_MASK) != PA_C0_MATCH) && ((x.pa & PA_C1_MASK) != PA_C1_MATCH))
		x.cm = 2'b11;
	tg = x.pa[31:CSH+1];
	if (x.ok && !x.flt) begin
		if (valid[0] && t0 == tg) begin x.hit = 1'b1; x.way = 2'd0; end
		if (valid[1] && t1 == tg) begin x.hit = 1'b1; x.way = 2'd1; end
		if (valid[2] && t2 == tg) begin x.hit = 1'b1; x.way = 2'd2; end
		if (valid[3] && t3 == tg) begin x.hit = 1'b1; x.way = 2'd3; end
	end
	xlate = x;
endfunction

// DC1
wire        m1_wr  = (m1.mem == M_ST) || (m1.mem == M_RMW);
// DC1's cache tag compare in parallel with the translation (the timing
// path): each way's tag against the untranslated address and against the
// physical page of each of the ATC's four ways; the ATC's hit vector, not
// its selected entry, then picks.  Whether the access may use the hit (a
// translation that is valid and does not fault) still comes from xlate.
logic       d1_hit;
logic [1:0] d1_way;
xres_t      x_dc1r;            // xlate's own result for DC1
always_comb x_dc1r = xlate(m1.a, m1.smode, m1_wr, fc_tt(m1.fc) == TT_ALT, atc_hit, atc_e,
                          tq_a[0], tq_a[1], tq_a[2], tq_a[3], lvd_q);
logic [3:0] d1_mj;            // the matching way, one-hot (for the line select)
// whether DC1's address is used untranslated (alternate space, a TTR,
// translation off, CPU space): registered with the address, and again
// every clock DC1 holds, so the compare select starts from a flip-flop
logic       m1_tp;
function automatic logic transp_of(input logic [31:0] a, input logic s, input logic [2:0] fc,
                                   input logic [1:0] ack);
	transp_of = ttr_hit(dtt0, a, s) || ttr_hit(dtt1, a, s) ||
	            !tc_e_n || (ack != 2'd0);
endfunction
always_comb begin
	logic        transp;
	logic [CTW-1:0] tq [4];
	logic  [3:0] mj;
	tq[0] = tq_r[0]; tq[1] = tq_r[1]; tq[2] = tq_r[2]; tq[3] = tq_r[3];
	transp = m1_tp;
	for (int j = 0; j < 4; j++) begin
		logic ma;
		ma = 1'b0;
		for (int i = 0; i < 4; i++)
			// (the page-offset bits above the set index, LA[11:CSH+1], are
			// zero bits wide at CSB 8: written as a shift so the select
			// never reverses -- Quartus rejects [11:12], Verilator did not)
			if (atc_hvd[i] && tq[j] == ((CTW'({atc_wpad[i][19:1], tc_p ? m1.a[12] : atc_wpad[i][0]}) << (11 - CSH)) |
			                            CTW'(m1.a[11:0] >> (CSH + 1))))
				ma = 1'b1;
		mj[j] = lvd_q[j] && (transp ? (tq[j] == m1.a[31:CSH+1]) : ma);
	end
	if (!DC1_ATC) begin
		// the main port's entry (its hit and page), compared with each way's
		// tag beside the untranslated address: the registered transparency
		// selects, so the TTR compare and the translation's address select
		// stay off the tag compare
		logic [CTW-1:0] tpa;
		tpa = (CTW'({atc_e.pa[19:1], tc_p ? m1.a[12] : atc_e.pa[0]}) << (11 - CSH)) |
		      CTW'(m1.a[11:0] >> (CSH + 1));
		for (int j = 0; j < 4; j++)
			mj[j] = lvd_q[j] && (transp ? (tq[j] == m1.a[31:CSH+1]) : (atc_hit && tq[j] == tpa));
	end
	d1_hit = |mj;
	d1_way = mj[3] ? 2'd3 : mj[2] ? 2'd2 : mj[1] ? 2'd1 : 2'd0;
	d1_mj  = mj;
end
// synthesis translate_off
// (the engine's state for the bench's profile: a parameterized module's
// enum items are not reachable through the hierarchy in Verilator)
wire sim_es_s  = (e_st == E_S_START);
wire sim_es_m  = (e_st == E_M_START);
wire sim_es_tw = (e_st == E_TW_START);
wire sim_es_i  = (e_st == E_IDLE);
logic sim_kchk = 1'b0; // discarded slow-job completion (upstream 6d146df)
logic sim_xchk = 1'b0;        // (the bench fails the run on it)
always_ff @(posedge clk) begin
	xres_t xo;
	xo = xlate(m1.a, m1.smode, m1_wr, fc_tt(m1.fc) == TT_ALT, atc_hit, atc_e,
	           tq_a[0], tq_a[1], tq_a[2], tq_a[3], lvd_q);
	// (while the engine steals the ATC's main port, xlate sees its address,
	// not DC1's: DC1 waits then)
	if (nreset && !steal && m1.ack == 2'd0 && m1.v && !m1_stale &&
	    (xo.hit != x_dc1.hit || (xo.hit && xo.way != x_dc1.way)))
	begin
		$display("FAIL: DMU: the parallel tag compare says hit=%b way=%0d, xlate hit=%b way=%0d",
		         x_dc1.hit, x_dc1.way, xo.hit, xo.way);
		sim_xchk <= 1'b1;
	end
end
// synthesis translate_on

always_comb begin
	x_dc1 = x_dc1r;
	// (the same hit and way, from the parallel compare)
	x_dc1.hit = d1_hit && x_dc1.ok && !x_dc1.flt;
	x_dc1.way = d1_way;
	if (m1.ack != 2'd0) begin
		// CPU space (interrupt acknowledge) is never translated nor cached
		x_dc1     = '0;
		x_dc1.ok  = 1'b1;
		x_dc1.pa  = m1.a;
		x_dc1.cm  = 2'b10;
	end
end
wire  [4:0] m1_end   = {1'b0, m1.a[3:0]} + {2'b00, nbytes(m1.msz)};
wire        m1_split = (m1.msz != SZ_Q) && (m1_end > 5'd16);
wire  [7:0] lsd_q    = lsd[m1_se];
wire        m1_sfast = ((m1.mem == M_LD) || (m1.mem == M_ST && x_dc1.cm == 2'b01)) &&
                       m1_split && x_dc1.ok && !x_dc1.flt && x_dc1.hit && !m1.pastc &&
                       !x_dc1.cm[1] && dc_en && (m1.ack == 2'd0) && !m1.lock;
// (locked accesses -- TAS, CAS, CAS2 -- are noncachable (MC68040UM 7.4.1):
// the slow path pushes and invalidates a hit first)
wire        m1_fast  = (m1.mem == M_LD || m1.mem == M_RMW) && !m1.lock && !m1.pastc &&
                       x_dc1.ok && !x_dc1.flt && x_dc1.hit &&
                       !x_dc1.cm[1] && dc_en && (m1.ack == 2'd0) &&
                       (m1.msz != SZ_Q) && !m1_split;

//--------------------------------------------------------------------------
// DC2
//--------------------------------------------------------------------------
// a store older than the DC2 load and not yet in the data RAM (EX, WB)
wire  [27:0] m2_line = m2.x.pa[31:4];
// (by PA19-4: a store to the same offset 1 Mbyte away is taken for the line
// too -- the load waits for it, or takes the slow path; a shorter compare on
// DC2's hold than the whole address.  It was PA11-4, the offset in the page:
// a copy whose source and destination lie a multiple of 4 Kbytes apart then
// had every load wait for the store before it, MOVE.L (A0),(A1) 4 clocks
// for the manual's 1.)
function automatic logic st_line(input mrec_t m, input logic [27:0] l);
	st_line = m.r.v && (m.r.mem == M_ST || m.r.mem == M_RMW) &&
	          (m.x.pa[19:4] == l[15:0] || (m.split && m.x1.pa[19:4] == l[15:0]));
endfunction
wire hz = st_line(m3, m2_line) || st_line(m4, m2_line);
// DC2's load is a plain read of the no-side-effect window (PA_NS_*), or a
// MOVE16 source line there (it never hits): what E_S_ACT would send to the
// bus a clock later, older stores (EX, WB) gone
wire ns_rd = (PA_NS_MASK != 32'h0) && FAST_BUS && (m2.r.mem == M_LD) && !m2.split && !m2.sfast &&
             m2.x.ok && !m2.x.flt && m2.x.cm[1] && !(m2.x.hit && dc_en) &&
             !m2.r.lock && (m2.r.ack == 2'd0) && !m2.r.pastc &&
             ((m2.x.pa & PA_NS_MASK) == PA_NS_MATCH) &&
             !(m3.r.v && m3.r.mem != M_LD) && !(m4.r.v && m4.r.mem != M_LD);
// FAST_M16RD: a MOVE16 source hit E_IDLE may send straight to E_S_RDW
wire m16_hit = (m2.r.msz == SZ_Q) && (m2.r.mem == M_LD) && !m2.split && !m2.sfast &&
               m2.x.ok && !m2.x.flt && m2.x.hit && !m2.x.cm[1] && !m2.r.lock && dc_en &&
               !hz && !(dw && dw_set == m2.r.a[CSH:4]);
// FAST_SSTART: a load E_S_START would only copy into E_S_ACT -- not a split
// (its e_n and second part), not MOVE16 (its source-hit read), not the
// PA_NS read (its own bus path), a lookup that is good (else E_S_XL), and
// no line going into DC2's set at this edge (which spends the lookup).
// Cachable and unlocked only: a serialized read waits in E_S_ACT for the
// older instructions anyway, retrying through E_IDLE (and its perf strobe).
wire ss_fast = (m2.r.mem == M_LD || (FAST_STDONE && m2.r.mem == M_ST) || (FAST_RMW && m2.r.mem == M_RMW)) && !m2.split && !m2.sfast && (m2.r.msz != SZ_Q) && !ns_rd && m2.x.ok &&
               !m2.x.cm[1] && !m2.r.lock && (m2.r.ack == 2'd0) &&
               !(dw && dw_src != 2'd0 && dw_set == m2.r.a[CSH:4] && !(m2_ssm && dw_src == 2'd1));
// the fast load (never split) waits only for a store whose bytes it reads:
// a plain store within one line is compared by bytes, anything else (a
// locked RMW, split, MOVE16) by the line.  (An unlocked RMW writes in WB as
// a store does, by the same byte mask: compared by the line, a load of the
// bytes beside a counter just incremented waited 2 clocks.)
wire [15:0] m2_bm = bmask(m2.r.a[3:0], nbytes(m2.r.msz));
function automatic logic st_byte(input mrec_t m);
	st_byte = st_line(m, m2_line) &&
	          ((m.r.mem == M_RMW && m.r.lock) || m.split || m.r.msz == SZ_Q ||
	           (bmask(m.x.pa[3:0], nbytes(m.r.msz)) & m2_bm) != 16'd0);
endfunction
wire hzf = st_byte(m3) || st_byte(m4);
// any store older than the DC2 uop not yet performed: a table walk for the
// DC2 uop must see it (the program may just have written a descriptor)
wire st_older = (m3.r.v && (m3.r.mem == M_ST || m3.r.mem == M_RMW)) ||
                (m4.r.v && (m4.r.mem == M_ST || m4.r.mem == M_RMW));
// a RAM write to the load's set, or any engine activity, after its lookup
// read the RAM makes the captured line stale: the engine reads it again

// (a store that left WB is still being written this cycle: dw)
// (a load that made DC1's second lookup: no store ahead of it to either
// line, no write landing in either set -- its copy takes no merges, so it
// does not wait for them: the engine's split job reads again)
wire [CSB-1:0] m2_set1 = CSB'(m2.r.a[CSH:4] + 1'd1);
wire sf2_blk = m2_ph2 && (hz || st_line(m3, m2_line + 28'd1) || st_line(m4, m2_line + 28'd1) ||
                          (dw && (dw_set == m2.r.a[CSH:4] || dw_set == m2_set1)));
wire fast_now = m2.r.v && m2.fast && !hzf && !(dw && !dwp && dw_set == m2.r.a[CSH:4]) && !sf2_blk;
// (the operand from DC2's two long words: its bytes start at a[1:0] of the
// first; a split load's bytes past the line are masked by its user)
wire [31:0] fast_data = take({dq2, 64'd0}, {2'd0, m2.r.a[1:0]}, nbytes(m2.r.msz));

// a store with its translation known needs nothing from DC2 unless it must
// allocate (copyback miss), is split, or is a MOVE16 destination that hits
// (the engine invalidates that line; a MOVE16 store that misses, or with
// the data cache off, has nothing to do there -- E_S_ACT would trust this
// same lookup -- and a frame buffer destination never hits).  A MOVE16
// store allocates nothing, copyback or not
wire st_simple = m2.r.v && (m2.r.mem == M_ST) && m2.x.ok && !m2.x.flt && (!m2.split || m2_st2) &&
                 (m2.r.msz != SZ_Q || !m2.x.hit || !dc_en) &&
                 !(dc_en && m2.x.cm == 2'b01 && !m2.x.hit && !m2.r.noalloc && !m2.r.lock &&
                   m2.r.msz != SZ_Q);

//--------------------------------------------------------------------------
// engine
//--------------------------------------------------------------------------
typedef enum logic [5:0] {
	E_IDLE,
	E_S_START, E_S_XL, E_S_XLW, E_S_XL2, E_S_ACT, E_S_RD, E_S_RDW, E_S_RD2, E_S_BUSD,
	E_S_NEXT, E_S_DONE, E_SP_W, E_SP_2, E_SP_3,
	E_W_START, E_W_PART, E_W_DONE,
	E_M_START, E_M_PG, E_M_SCAN, E_M_SCANW, E_M_SCAN2, E_M_IC, E_M_DONE, E_M_CLR,
	E_FILL, E_FILLW, E_FILL_W, E_FILL_INS, E_PUSHV, E_PUSHVW, E_PUSHV_W, E_PUSHV_B,
	E_BUS, E_BUS_W,
	E_TW_START, E_TW_DESC, E_TW_DESCW, E_TW_DESCW2, E_TW_DLK, E_TW_DBUS, E_TW_EVAL, E_TW_UPD, E_TW_UPD_W,
	E_TW_LKW, E_TW_DONE,
	E_I_DONE
} est_t;

est_t        e_st, e_ret, e_sret, e_wret;
logic        e_dc2_done;          // DC2 has its answer (until it advances)
logic        e_wst_done;          // the WB store is done (until WB advances)
logic [31:0] e_ldata;
logic        e_flt;
logic [31:0] e_faddr;
logic [15:0] e_fssw;
logic        e_part;              // working on part 1 of a split access
xres_t       e_x;                 // translation of the current part
logic [31:0] e_va;                // logical address of the current part
logic  [2:0] e_n;                 // bytes in the current part
logic [31:0] e_acc;               // load: assembled operand; store: left aligned data
logic        e_fromline;          // the operand comes from bo_line (inhibited fill)
logic        e_fillhit;           // ... from the line a load's own fill just installed
logic        e_early;             // EARLY_LD: the fill's load was answered at its beat
logic  [1:0] e_ig;                // ... and the clocks after its install settle (below)
logic        e_est;               // EARLY_ST: ... and it was a store's fill
logic        e_estd;              // ... whose bytes WB has merged into bo_line
logic [15:0] bo_sm;               // ... those bytes (bmask order), kept from beats
// EARLY_LD: DC1 lookups go on while an answered load's fill finishes; one
// that reads the fill's set -- its own, or the next for an operand that
// crosses a line -- waits until the install's tag and data writes have
// landed (the clock after it, e_ig), then hits on the fast path as before
wire         e_fset = e_early || e_ig != 2'd0;
// LB_LD: the line being filled after its load's early answer, by that
// load's logical line and privilege (a plain data access): a later load of
// the same logical line in the same space is in the same page, so it has
// the same translation and cache mode, whatever DC1's lookup saw
logic [27:0] lb_va;
logic        lb_s, lb_ok;
// LB_BEAT: the clock after an answered load's fill installed its line; the
// line is still whole in bo_line (no bus job has started since)
logic        lb_post;
logic  [2:0] lb_fc;
logic        e_kill;              // the DC2 job's uop was discarded
logic        sp_job;              // the DC2 job is a fast split read
logic        sp_dw;               // a write to the next set while its
                                  // stolen read was in flight (E_SP_W)
logic        e_job;               // the engine owns the DC2 uop until it is done

// bus operation built by a job, run by E_BUS
typedef struct packed {
	logic        line;            // a line transfer
	logic        rd;
	logic  [1:0] tt;
	logic  [2:0] tm;
	logic  [1:0] upa;
	logic        ci;
	logic        lock;
	logic        locke;
	logic  [1:0] ack;             // acknowledge cycle (see req_t)
	logic  [1:0] tln;
} bop_t;
bop_t        bo;
// the store job E_IDLE sent straight to the bus (FAST_BUS: a miss or
// the cache off) has no line to update or push
logic        e_wq;
// ... set up as the store left EX (ex_wq): in its first E_BUS clock, the
// store's first WB clock, its data comes from st_data, not bo_wd
logic        e_exw;
// a plain operand transfer on the bus (a noncachable read, or such a
// store): the engine touches neither the cache nor its read ports
// (A line write of mv_line, the MOVE16 store E_IDLE or m16_pre sent
// straight to the bus, touches neither either: its data is in bo_line.)
wire  e_busq  = (e_st == E_BUS || e_st == E_BUS_W) && !steal &&
                ((!bo.line && (e_ret == E_S_BUSD || (e_ret == E_W_DONE && e_wq))) ||
                 (bo.line && !bo.rd && e_ret == E_W_DONE && e_wq) ||
                 // (EARLY_LD: a load's fill after its answer, the victim's
                 // steps done: the line is installed only after E_BUS_W)
                 (e_st == E_BUS_W && bo.line && bo.rd && e_ret == E_FILL_INS && e_early && fv == 2'd0));
// An early MOVE16 store (m16_pre): the engine runs its line write from
// DC2 and keeps the outcome for WB
logic        e_pre;               // the engine's job is that write
logic        pre_done;            // it ended (until its uop leaves WB)
logic        pre_err;             // ... with a bus error
logic        m16_alone;           // a MOVE16 read left DC2 alone (m16a for
                                  // the next memory uop into DC2)
// FAST_M16ST: DC1's last good lookup of its uop (m16s_x), kept while no
// tag, valid bit, line or ATC entry could change under it (m16s_v)
logic        m16s_v;
xres_t       m16s_x;
// engine states that write no data, tag or valid bit: the RAM outputs a
// lookup captured stay good (a fast split read; the RAM re-reads the held
// DC1 set after its stolen read, steal_q)
wire  e_quiet = (e_st == E_IDLE) || (e_st == E_S_START) || (e_st == E_SP_W) ||
                (e_st == E_SP_2) || (e_st == E_SP_3) || (e_st == E_S_DONE && sp_job) ||
                e_busq;
wire  e_idleq = (e_st == E_IDLE) || e_busq;
// DC1's second lookup, this clock: the first line written (not merged into
// what was kept), or the caches not left alone
// (a store keeps no data from its first lookup: only the caches' own
// activity disturbs it, not a write of the line's bytes)
assign sp_dist = (m1.mem != M_ST && ((dw && !dwp && dw_set == m1.a[CSH:4]) ||
                                     (wfm && wfm_set == m1.a[CSH:4]))) ||
                 !e_idleq || sn_frz || steal || steal_q;
logic [31:0] bo_wd;               // write data (left aligned)
logic [127:0] bo_line;            // line write data / line read result
logic        bo_err;
logic [31:0] bo_rd;               // read data (right aligned)
logic        bo_avec;
logic        bo_tci;
logic  [2:0] bo_left;             // bytes still to do
logic  [2:0] bo_pn;               // bytes in the piece on the bus
logic [31:0] bo_pa;               // address of the piece on the bus

// fill/push state
logic [CSB-1:0] f_set;
// the dirty RAM's one read: the snoop's compare, the scan's set, else the
// fill/push set
// (the dirty bits share the valid copy's read: the states that read
// one and not the other are given the other's set)
always_comb ld_ra = lv_ra;
logic  [1:0] f_way;
// a load's fill requested from E_S_ACT: its victim steps (E_FILL, E_FILLW,
// E_FILL_W's) run while the line is on the bus; 0 when done
logic  [1:0] fv;
logic [CTW-1:0] f_tag;
logic        pv_v;                // push buffer holds a dirty line
logic [127:0] pv_line;
logic [27:0] pv_lpa;              // its line address
logic        pv_dirty;
logic  [1:0] pv_tln;
logic        pv_lock;             // E_PUSHV: the push is part of a locked sequence (LOCK, 4.6.2)
logic  [1:0] pv_for;              // E_PUSHV: the push serves 0 a DC2 job, 1 a WB store, 2 CPUSH
logic        pbe_r;               // a push ended in TEA: an access error at once (7.6.1)
logic [31:0] pbe_a;               // ... the push's address
logic [127:0] mv_line;            // MOVE16 line buffer

// the RAM write data: a fill or a restored victim (the buffers hold until
// the write cycle), else a word on every long word with byte enables
assign dw_wdata = (dw_src == 2'd1) ? bo_line : (dw_src == 2'd2) ? pv_line : {4{dw_word}};

// maintenance scan
logic [CSB+1:0] ms_i;              // set*4 + way

// table walk state
typedef enum logic [1:0] { TW_ROOT, TW_PTR, TW_PAGE, TW_IND } twl_t;
twl_t        tw_lvl;
logic [31:0] tw_va;
logic        tw_s, tw_wr, tw_pt, tw_i;   // FC2, write access, PTEST, I-side
logic [31:0] tw_da;               // descriptor address
logic [31:0] tw_d;                // descriptor
logic        tw_wp;               // accumulated write protect
logic        tw_fail, tw_berr;
logic [31:0] tw_pd;               // final page descriptor
logic        tw_lkrd;             // the locked update's read is in flight (E_TW_LKW follows)

wire [6:0] tw_ri = tw_va[31:25];
wire [6:0] tw_pi = tw_va[24:18];
wire [5:0] tw_gi = tc_p ? {1'b0, tw_va[17:13]} : tw_va[17:12];

// next aligned piece of an operand
function automatic void piece(input logic [31:0] a, input logic [2:0] left,
                              output logic [1:0] bsiz, output logic [2:0] n);
	if (a[1:0] == 2'b00 && left >= 3'd4) begin bsiz = SIZ_L; n = 3'd4; end
	else if (a[0] == 1'b0 && left >= 3'd2) begin bsiz = SIZ_W; n = 3'd2; end
	else begin bsiz = SIZ_B; n = 3'd1; end
endfunction

logic [1:0] bo_siz;
logic [2:0] bo_np;
always_comb piece(bo_pa, bo_left, bo_siz, bo_np);

// bytes of a read piece from the lanes, right aligned
function automatic logic [31:0] grab(input logic [31:0] d, input logic [2:0] n,
                                     input logic [1:0] a10);
	case (n)
		3'd1:    grab = {24'd0, d[31 - 8*a10 -: 8]};
		3'd2:    grab = {16'd0, a10[1] ? d[15:0] : d[31:16]};
		default: grab = d;
	endcase
endfunction

// the victim way of a set: the first invalid way, else the counter
function automatic logic [1:0] victim(input logic [3:0] valid, input logic [1:0] rr);
	logic [1:0] v;
	v = rr;
	for (int i = 3; i >= 0; i--) if (!valid[i]) v = 2'(i);
	victim = v;
endfunction

// a line targeted by a store still in EX/WB is never evicted -- either line
// of a store across two: WB's two-part fast store (wb_fs) writes the second
// (x1) a clock after the first (wfs_p1), as a fill started in E_IDLE beside
// it reads its victim (that write would land in the line being replaced,
// and the push buffer would take the line without it)
function automatic logic st_holds1(input logic [CSB-1:0] set, input logic [1:0] way,
                                   input mrec_t a);
	st_holds1 = a.r.v && (a.r.mem == M_ST || a.r.mem == M_RMW) &&
	            ((a.x.hit && a.x.pa[CSH:4] == set && a.x.way == way) ||
	             (a.split && a.x1.hit && a.x1.pa[CSH:4] == set && a.x1.way == way));
endfunction
function automatic logic store_holds(input logic [CSB-1:0] set, input logic [1:0] way,
                                     input mrec_t a, input mrec_t b);
	store_holds = st_holds1(set, way, a) || st_holds1(set, way, b);
endfunction

// SSW of an access error (MC68040UM figure 8-6): ATC (an ATC fault, clear
// for a bus error), LK, RW, SIZE (the original access size), TT and TM as
// the access drives them (MOVES: table 3-2; a MOVE16 line operand reports
// TT = 01).  MA is set by the caller for an ATC fault of the second page.
function automatic logic [15:0] mk_ssw(input logic atc, input logic lk, input logic rd,
                                       input logic [1:0] msz, input logic [2:0] fc);
	logic [1:0] sz;
	case (msz)
		SZ_B: sz = 2'b01;
		SZ_W: sz = 2'b10;
		SZ_L: sz = 2'b00;
		default: sz = 2'b11;
	endcase
	mk_ssw = {4'b0000, 1'b0, atc, lk, rd, 1'b0, sz,
	          (msz == SZ_Q) ? TT_MOVE16 : fc_tt(fc), fc_tm(fc)};
endfunction

//--------------------------------------------------------------------------
// WB fast store: a copyback store that hit, within one line
//--------------------------------------------------------------------------
wire wb_st   = m4.r.v && st_v && (m4.r.mem == M_ST || m4.r.mem == M_RMW);
// A write-through store that hit, within one line (FAST_BUS): its bus write
// is the plain one a miss makes (ex_wq, or E_IDLE's FAST_BUS branch), and
// its bytes go into the data RAM through the fast store's port in the first
// WB clock in which the engine leaves that port alone -- E_IDLE, or that bus
// write itself -- merged into DC2's copy like the fast store's (wfm).  A load of
// those bytes behind it then stays on the fast path; through E_W_PART the
// engine's job spoiled the load's copy (m2.fast), and the load took a slow
// job of its own after the store, 16 clocks a load/ADDQ/store loop where a
// real LC 475 takes 9.  MC68040UM 4.4.1: a write-through hit updates the
// line and writes the bus.
logic wt_done;                    // ... its RAM write made (until WB moves)
wire wb_wt = FAST_BUS && wb_st && !m4.split && m4.x.ok && !m4.x.flt && m4.x.hit &&
             m4.x.cm == 2'b00 && dc_en && !m4.r.lock && (m4.r.msz != SZ_Q) &&
             !wt_done && !e_wst_done &&
             ((e_st == E_IDLE) ||
              ((e_st == E_BUS || e_st == E_BUS_W) && e_wq && !bo.line && e_ret == E_W_DONE));
always_ff @(posedge clk)
	if (!nreset || adv_wb) wt_done <= 1'b0;
	else if (wb_wt && !sn_frz) wt_done <= 1'b1;

wire wb_fast = wb_st && !m4.split && m4.x.ok && !m4.x.flt && m4.x.hit &&
               m4.x.cm == 2'b01 && dc_en && !m4.r.lock && (m4.r.msz != SZ_Q) &&
               (e_st == E_IDLE) && !e_wst_done;
wire  [31:0] wbf_word = lanes32(lalign(st_data, m4.r.msz), m4.r.a[1:0]);
wire  [15:0] wbf_be   = bmask(m4.r.a[3:0], nbytes(m4.r.msz));
assign wfm      = (wb_fast || wb_wt) && !sn_frz;
assign wfm_set  = m4.x.pa[CSH:4];
assign wfm_way  = m4.x.way;
assign wfm_be   = wbf_be;
assign wfm_word = wbf_word;
always_ff @(posedge clk) dwp <= nreset && wfm;
// a copyback store across a line, both parts hits: the first part this
// cycle, the second the next (wfs_p1), without the engine
logic        wfs_p1;
wire wb_fs = wb_st && m4.split && m4.x.ok && !m4.x.flt && m4.x.hit && m4.x.cm == 2'b01 &&
             m4.x1.ok && !m4.x1.flt && m4.x1.hit && m4.x1.cm == 2'b01 && dc_en &&
             !m4.r.lock && (m4.r.msz != SZ_Q) && (e_st == E_IDLE) && !e_wst_done && !wfs_p1;
wire   [2:0] wfs_n0  = 3'(5'd16 - {1'b0, m4.r.a[3:0]});
wire  [31:0] wfs_acc = lalign(st_data, m4.r.msz);

// a fast load behind an older store to its line waits for it (merged into
// its copy) instead of taking the engine
wire fast_wait = m2.r.v && m2.fast && !m2_ph2 && (hzf || (dw && !dwp && dw_set == m2.r.a[CSH:4]));
// (not while an older store is in EX: it reaches WB, which has the engine
// first, before DC2's job -- the bus sees a store before a younger load's
// access, whatever the timing)
wire ex_st    = m3.r.v && (m3.r.mem != M_LD);
// LB_BEAT: a load of that line whose lookup was spent (it passed DC1 on
// lb_adv1 and reached DC2 as the fill ended, too late for the buffer's answer
// in E_BUS_W) is answered from bo_line in the clock after the install,
// instead of a job that looks the line up again (E_S_XL, 9 clocks more).
// Not with an older store in EX or WB (WB writes the cache, not bo_line).
wire lb_post_ans = LB_BEAT && lb_post && lb_ok && (e_st == E_IDLE) && !sn_frz &&
                   m2.r.v && !m2.x.ok && m2.r.mem == M_LD && m2.r.msz != SZ_Q && !m2.split && !m2_ph2 &&
                   !e_job && !e_dc2_done && !kill_now &&
                   m2.r.fc == lb_fc && m2.r.ack == 2'd0 && !m2.r.lock && !m2.r.pastc &&
                   m2.r.smode == lb_s && m2.r.a[31:4] == lb_va &&
                   !(m3.r.v && m3.r.mem != M_LD) && !(m4.r.v && m4.r.mem != M_LD);
wire dc2_slow = m2.r.v && !fast_now && !fast_wait && !(st_simple && !e_job) && !e_dc2_done && !e_job &&
                !ex_st && !lb_post_ans;
wire wb_slow  = wb_st && !wb_fast && !wb_fs && !wfs_p1 && !e_wst_done && !m4.pre &&
                !(e_est && e_early);   // (EARLY_ST: wb_lbm, or wb_fast after the install)
// A store leaving EX whose WB job would be E_IDLE's plain bus write (a
// miss or the cache off, one part, not locked, not MOVE16): its job is
// set up as it leaves, so the clock it enters WB is E_BUS's request
// clock, one clock sooner.  Its data is st_data, valid in WB only: the
// BIU samples a single write's data with the request (b_wdata takes
// st_data in that clock, bo_wd takes it for the pieces after).  Whether
// the store reaches WB is not decided here: E_BUS asks only with the
// store in WB and st_v (no exception, not suppressed); otherwise -- an
// exception, a kill as it moved -- the job is dropped (e_exw) before it
// asked.  A store in WB with st_v is not discarded (an interrupt or
// trace waits for WB to commit), as for the job E_IDLE starts in WB.
// No DC2 job races it: none starts while a store is in EX (ex_st), and
// the engine is idle.
wire ex_wq    = FAST_BUS && m3.r.v && (m3.r.mem == M_ST || m3.r.mem == M_RMW) &&
                !m3.pre && !m3.split && !m3.r.lock && (m3.r.msz != SZ_Q) &&
                !(m3.x.hit && dc_en && m3.x.cm != 2'b00);
wire exw_ok   = m4.r.v && st_v;          // the store arrived, valid
wire [31:0] bo_wdx = e_exw ? lalign(st_data, m4.r.msz) : bo_wd;
// synthesis translate_off
// (the bench's profile: a WB store job starts)
wire sim_es_w = (e_st == E_IDLE) && !sn_frz && !wfs_p1 && !(mt_v && !mt_done) &&
                (wb_slow || (ex_wq && adv_ex));
// synthesis translate_on
// An early MOVE16 store: a MOVE16's store half to the side-effect-free
// frame buffer window (PA_NS), or to cachable memory that the data cache
// does not hold, starts its line write while still in DC2, rather than
// from WB, which it would reach 2-3 clocks later (a cachable miss also
// skips E_S_START's empty job: a MOVE16 store allocates nothing).  The
// cache cannot take that line before the write ends: nothing older is in
// flight, and a newer access to it misses and waits for the engine.
// Allowed only when its own source read left DC2 with nothing older in EX
// or WB and without a fault (m16a): then nothing can discard the store -- the
// read cannot fault any more, a MOVE16 uop neither serializes nor
// redirects, and an interrupt or trace waits for the instruction's end.
// Its data is mv_line, which that read filled.  WB takes the outcome
// from pre_done/pre_err (wb_pre), a bus error included.
wire m16_pre = (PA_NS_MASK != 32'h0) && FAST_BUS && m2.r.v && m2.m16a && !m2.pre &&
               (m2.r.mem == M_ST) && (m2.r.msz == SZ_Q) && !m2.split &&
               m2.x.ok && !m2.x.flt && !(m2.x.hit && dc_en) &&
               (!m2.x.cm[1] || ((m2.x.pa & PA_NS_MASK) == PA_NS_MATCH)) &&
               !m2.r.lock && (m2.r.ack == 2'd0) && !e_pre && !pre_done;
wire wb_pre  = wb_st && m4.pre && pre_done && !e_wst_done;
// a MOVE16 source read leaving DC2 answered, without a fault, with
// nothing older in EX or WB (the next memory uop is its store half)
wire m16_ld_out = adv_dc2 && m2.r.v && (m2.r.mem == M_LD) && (m2.r.msz == SZ_Q) &&
                  e_dc2_done && !e_flt && !dm_older && !kill_now;
// ... the same decided a clock sooner, as the store moves from DC1 into
// DC2 with its lookup (x_dc1) good: what m16_pre would see there
wire m16_pre1 = (PA_NS_MASK != 32'h0) && FAST_BUS && adv_dc1 && m1.v && !m1_stale &&
                (m16_alone || m16_ld_out) &&
                (m1.mem == M_ST) && (m1.msz == SZ_Q) &&
                x_dc1.ok && !x_dc1.flt && !(x_dc1.hit && dc_en) &&
                (!x_dc1.cm[1] || ((x_dc1.pa & PA_NS_MASK) == PA_NS_MATCH)) &&
                !m1.lock && (m1.ack == 2'd0) && !e_pre && !pre_done;
// FAST_M16ST: the same with DC1's lookup stale only because the source
// read's steal just ended (steal_q), from the kept lookup (m16s_x).  It
// lets DC1 go (dm_hold1) without adv_dc2: should the source read not
// leave DC2, stall_dc2 holds DC1 anyway, so m16_pre2 (with adv_dc1) has
// m16_ld_out
wire m16s_ok = FAST_M16ST && (PA_NS_MASK != 32'h0) && FAST_BUS && m16s_v && m1.v &&
               (m1.mem == M_ST) && (m1.msz == SZ_Q) && !m1.lock && (m1.ack == 2'd0) &&
               m16s_x.ok && !m16s_x.flt && !(m16s_x.hit && dc_en) &&
               (!m16s_x.cm[1] || ((m16s_x.pa & PA_NS_MASK) == PA_NS_MATCH)) &&
               (e_st == E_IDLE) && !steal && !sn_frz && !sn_rset &&
               m2.r.v && (m2.r.mem == M_LD) && (m2.r.msz == SZ_Q) &&
               e_dc2_done && !e_flt && !dm_older && !kill_now &&
               !e_pre && !pre_done;
wire m16_pre2 = m16s_ok && adv_dc1;
always_ff @(posedge clk)
	if (!nreset || !FAST_M16ST) m16s_v <= 1'b0;
	else if (adv_ag || adv_dc1 || kill_now || !m1.v ||
	         tw_b || atc_wr || (dw && dw_src != 2'd0) || sn_frz || sn_rset ||
	         !(e_st == E_IDLE || e_st == E_S_RDW || e_st == E_S_RD2 || e_busq))
		m16s_v <= 1'b0;   // a new uop, or a lookup that may have changed
	else if (!m1_stale && !steal && !steal_q) begin
		m16s_v <= 1'b1;   // DC1's lookup this clock is good
		m16s_x <= x_dc1;
	end
// A second slot's load is answered by the fast path or not at all: what
// would take the engine -- a miss, a noncachable or split access, a table
// search, a fault -- ends it with a fault at once, which the back end
// takes as the signal to run it again alone (no bus or ATC activity, so
// nothing the 68040 would not have done)
logic s1_rep;
always_ff @(posedge clk)
	if (!nreset || adv_dc2 || kill_now) s1_rep <= 1'b0;
	else if (dm_s1 && dc2_slow) s1_rep <= 1'b1;

// EARLY_ST: the store answered at its fill's first beat, in WB while the
// fill goes on: its bytes go into bo_line (the way it was answered with is
// the fill's, the line not installed yet)
wire wb_lbm = (EARLY_ST || EARLY_RMW) && wb_st && e_est && e_early && (e_st == E_BUS_W) && !sn_frz &&
              !m4.split && m4.x.ok && !m4.x.flt && m4.x.hit && m4.x.cm == 2'b01 &&
              !m4.r.lock && (m4.r.msz != SZ_Q) && !e_wst_done && !bo_err &&
              m4.x.pa[CSH:4] == f_set && m4.x.way == f_way;
// store ready: the fast store answers in its own WB cycle (the engine's
// stores through the registered pulse)
logic st_rdy_r, st_fault_r;
assign st_rdy   = st_rdy_r || (wb_fast && !sn_frz) || (wfs_p1 && m4.x1.hit && !sn_frz) ||
                  (wb_pre && !pre_err) || wb_lbm;
assign st_fault = st_rdy_r && st_fault_r;

// a failed line fill: the long words of the line the access needs (this
// part's bytes e_va[3:0] .. +e_n-1) all arrived -- a load can complete
// from them; a store needs none from memory, only that the fill started
wire  [3:0] fill_last  = {1'b0, e_va[3:0]} + {1'b0, e_n} - 4'd1;
wire  [3:0] fill_need  = ((4'b1111 << e_va[3:2]) & (4'b1111 >> (2'd3 - fill_last[3:2])));
// EARLY_LD: this clock's beat completes a load's bytes (in E_BUS_W, its
// own fill, not split, cachable so far, the victim's steps done -- or, with
// FAST_ANS, in their last clock: that step reads only what the stolen read
// already registered (dq_w, the valid and dirty copies at f_set) and writes
// the way's valid bit, so the read ports go back at its edge as well, and
// f_way was settled by the first step)
// (EARLY_RMW: or an unlocked read-modify-write's, copyback: its write goes
// into bo_line from WB, wb_lbm)
wire ea_rmw = EARLY_RMW && FAST_RMW && m2.r.mem == M_RMW && !m2.r.lock && e_x.cm == 2'b01;
wire ea_now = EARLY_LD && b_rvalid && bo.line && bo.rd && e_ret == E_FILL_INS && !e_early && !e_kill &&
              m2.r.v && (m2.r.mem == M_LD || ea_rmw) && m2.r.msz != SZ_Q && e_sret == E_S_XL && !m2.split &&
              (fv == 2'd0 || (FAST_ANS && fv == 2'd3 && !sn_frz)) &&
              !bo_err && !bo_tci && !b_rtci && !(pbe_r && pv_for == 2'd0) &&
              ((fill_need & ~(bo_got | (4'b0001 << b_rbeat))) == 4'd0);
// FAST_ANS: ... with all its bytes in this beat (no earlier beat to merge),
// the engine not frozen: DC2 takes the operand from the bus now
wire ans_now = FAST_ANS && ea_now && (e_st == E_BUS_W) && !sn_frz &&
               (fill_need == (4'b0001 << b_rbeat));
wire [31:0] ans_op = take({b_rdata, 96'd0}, {2'b00, e_va[1:0]}, e_n);
// EARLY_ST: this clock's beat is the first of a store's own fill (the one
// the store's address is in, which it needs none of: it takes only the
// line), on the conditions FAST_STDONE answers it on at the last beat.
// ALLOC_PRE: also in the clock of the victim's last step (fv 3, not
// frozen): the victim goes into the push buffer, its way invalid, at the
// edge the store is answered (a hit in that way), as when the steps end a
// clock sooner; the early allocate's steps start in E_IDLE, its TS clock.
wire est_now = EARLY_ST && FAST_STDONE && FAST_STMISS && (e_st == E_BUS_W) &&
               b_rvalid && bo.line && bo.rd && e_ret == E_FILL_INS && !e_early && !e_kill &&
               m2.r.v && m2.r.mem == M_ST && m2.r.msz != SZ_Q && !m2.r.lock &&
               e_sret == E_S_XL && !m2.split &&
               (fv == 2'd0 || (ALLOC_PRE && fv == 2'd3 && !sn_frz)) &&
               !bo_err && !bo_tci && !b_rtci && !(pbe_r && pv_for == 2'd0) &&
               b_rbeat == bo_pa[3:2];
// FAST_ANS: ... DC2 released in that clock, as a load's beat does (ans_now)
wire est_ans = FAST_ANS && est_now && !sn_frz;
wire        fill_late_ok = (m2.r.mem == M_ST) ? (bo_got != 4'd0)
                                              : ((fill_need & ~bo_got) == 4'd0);
// LB_LD: the long words DC2's load needs (one line: not split)
wire  [3:0] lb_last = m2.r.a[3:0] + {1'b0, nbytes(m2.r.msz)} - 4'd1;
// LB_BEAT: ... and from the beat arriving this clock: the line's last beat
// (its TA ends the fill, the engine installing the line and going idle)
// otherwise never answers, and a load needing it took the engine's full
// lookup again (E_S_XL) after the install.  A 4-byte scan after a miss
// needs the last beat at its third load.  0: collected beats only.
wire  [3:0] lb_beat = (LB_BEAT && b_rvalid && bo.line && bo.rd) ? (4'b0001 << b_rbeat) : 4'd0;
wire  [3:0] lb_need = ((4'b1111 << m2.r.a[3:2]) & (4'b1111 >> (2'd3 - lb_last[3:2])));

//--------------------------------------------------------------------------
// BIU request from the engine's bus step
//--------------------------------------------------------------------------
logic e_breq;
// PRE_PUSH: the push of the victim in the push buffer, asked for from
// registers only.  pp_pre while an early fill is on the bus (its last TA
// goes to E_IDLE: the EARLY_LD install below), pp_idle in E_IDLE, both
// exactly where E_IDLE's FAST_PUSH branch will take (or takes) the push.
// wfs_p1 cannot rise at pp_pre's edge (wb_fs needs E_IDLE), nor e_exw
// (set in E_IDLE).  Not a locked push: the BIU starts no B2B with one.
wire pp_ok   = PRE_PUSH && FAST_PUSH && pv_v && !pv_lock && !e_exw && !bo_cancel &&
               !sn_frz && !wfs_p1;
wire pp_pre  = pp_ok && (e_st == E_BUS_W) && bo_ingnt && bo.line && bo.rd &&
               (e_ret == E_FILL_INS) && e_early && (fv == 2'd0) && !bo_err && !bo_tci;
wire pp_idle = pp_ok && (e_st == E_IDLE);
wire pp_req  = pp_pre || pp_idle;
// ALLOC_PRE: a SAME_SET_ST store's allocate, asked for from registers
// only while the early fill whose set it misses in is on the bus (its last
// TA goes to E_IDLE through the EARLY_LD install), where E_IDLE takes it
// (ap_take) before anything else.  With no push (pv_v) and nothing older
// than the store but loads in EX and WB (m3 and m4 can become only each
// other or a bubble while DC2 holds the store), no other E_IDLE branch
// comes before the store's: wb_slow, ex_wq, mt_v and the MOVE16 stores
// cannot rise at that edge, nor e_exw or wfs_p1 (set in E_IDLE).  A kill
// at that edge or in E_IDLE does not drop the granted fill: the job runs
// killed (e_kill), as one killed on the bus does.  ap_tln: the way E_IDLE
// will choose, from the set's valid bits with the install laid over them
// (registered; the bits do not change while the fill is on the bus).
logic       ap_q;                  // ap_pre was asked for last clock
logic [1:0] ap_tln;
wire ap_pre  = ALLOC_PRE && SAME_SET_ST && FAST_SSTART && FAST_STMISS && FAST_STDONE &&
               (e_st == E_BUS_W) && bo_ingnt && bo.line && bo.rd &&
               (e_ret == E_FILL_INS) && e_early && (fv == 2'd0) && !bo_err && !bo_tci &&
               !pv_v && !e_exw && !bo_cancel && !sn_frz && !wfs_p1 && !mt_v &&
               m2.r.v && m2_ssm && (m2.r.mem == M_ST) && m2.x.ok && !e_job && !e_dc2_done &&
               dc_en && (m2.r.a[CSH:4] == f_set) &&
               !(m3.r.v && m3.r.mem != M_LD) && !(m4.r.v && m4.r.mem != M_LD);
wire ap_take = ap_q && b_gnt && (e_st == E_IDLE) && !sn_frz;
logic [5:0] pe_vram;               // perf strobes, dbg_perf[10:5]
logic [3:0] pe_mmu;                 // perf strobes, dbg_perf[14:11]
always_comb begin
	// Request fields are registered before E_BUS; hold until grant.  A line
	// transfer (a MOVE16's, a fill) asks in E_BUS too, its bo_line loaded
	// with the rest; a push waits for e_breq (a snoop may cancel it there)
	b_req  = e_breq || ((e_st == E_BUS) && !sn_frz && !bo_cancel && (!e_exw || exw_ok) &&
	                    !(bo.line && bo.tm == TM_PUSH) && !bo.lock && bo.ack == 2'd0 &&
	                    (bo.tt == TT_NORMAL || bo.tt == TT_MOVE16));
	b_breq = '0;
	// acknowledge cycles (TT=3): IACK at $FFFFFFFF, a byte, TM = the level
	// (7.5.1); the breakpoint acknowledge a byte read at 0, TM = 0 (7.5.2)
	b_breq.addr  = (bo.ack == 2'd1) ? 32'hFFFF_FFFF : bo_pa;
	b_breq.siz   = (bo.ack == 2'd1) ? SIZ_B : bo.line ? SIZ_LINE : bo_siz;
	b_breq.rd    = bo.rd;
	b_breq.tt    = (bo.ack != 2'd0) ? TT_ACK : bo.tt;
	b_breq.tm    = (bo.ack == 2'd1) ? iack_lvl : (bo.ack != 2'd0) ? 3'd0 : bo.tm;
	b_breq.tln   = bo.tln;
	b_breq.upa   = bo.upa;
	b_breq.ci    = bo.ci;
	b_breq.lock  = bo.lock;
	b_breq.locke = bo.locke && !bo.rd && (bo.line || bo_left == bo_np);
	b_wdata      = bo.line ? bo_line :
	               {96'd0, (bo_np == 3'd1) ? {4{bo_wdx[31:24]}} :
	                       (bo_np == 3'd2) ? {2{bo_wdx[31:16]}} : bo_wdx};
	// PRE_PUSH: the push as E_IDLE's FAST_PUSH branch sets it up, from the
	// push buffer (the fill on the bus is latched in the BIU and, a read,
	// takes no data; E_IDLE copies pv_line to bo_line for the later beats)
	if (pp_req) begin
		b_req        = 1'b1;
		b_breq       = '0;
		b_breq.addr  = {pv_lpa, 4'd0};
		b_breq.siz   = SIZ_LINE;
		b_breq.rd    = 1'b0;
		b_breq.tt    = TT_NORMAL;
		b_breq.tm    = TM_PUSH;
		b_breq.tln   = pv_tln;
		b_wdata      = pv_line;
	end
	// ALLOC_PRE: the allocate as start_fill sets it up (a read: no data)
	if (ap_pre) begin
		b_req        = 1'b1;
		b_breq       = '0;
		b_breq.addr  = {m2.x.pa[31:CSH+1], m2.r.a[CSH:4], m2.r.a[3:2], 2'b00};
		b_breq.siz   = SIZ_LINE;
		b_breq.rd    = 1'b1;
		b_breq.tt    = TT_NORMAL;
		b_breq.tm    = m2.r.smode ? TM_SDATA : TM_UDATA;
		b_breq.tln   = ap_tln;
		b_breq.upa   = m2.x.upa;
	end
end

// (a stale lookup waits the clock its set is read again, rather than
// sending its uop to the engine's general path: after a miss the loads
// behind it would otherwise each take that path, every one keeping the
// engine busy for the next)
assign m1_go2 = DC1_SPLIT && m1.v && (m1.mem == M_LD || m1.mem == M_ST) && m1_split && !m1.lock && !m1.pastc &&
                (m1.ack == 2'd0) && (m1.a[CSH:4] != '1) && dc_en && !m1_n &&
                !m1_stale && !steal && !steal_q && !sn_frz && e_idleq;
// LB_LD: a load of the line being filled goes on to DC2 although its
// lookup is stale (the install is still to come): DC2 answers it from the
// line buffer.  Its lookup is marked spent there (x.ok 0), so should the
// buffer not answer it, its engine job looks again (E_S_XL) after the
// install, as for a lookup an install overtook.
wire lb_adv1 = LB_LD && e_early && lb_ok && m1.v && m1.mem == M_LD && m1.msz != SZ_Q && !m1_split &&
               m1.fc == lb_fc && m1.ack == 2'd0 && !m1.lock && !m1.pastc &&
               m1.smode == lb_s && m1.a[31:4] == lb_va;
// FREE_DC1: DC1 holds only a memory access; an instruction with none (m1.v
// clear) has no lookup to make or keep and goes on to DC2 whatever the
// engine is doing.  0: any instruction waits for the engine.
wire   dm_h1e   = sn_frz || steal || steal_q ||
                  (e_st != E_IDLE && e_st != E_W_START &&
                   e_st != E_W_PART && e_st != E_W_DONE && !e_busq);
// SAME_SET_ST: a store whose lookup is stale only for an early fill's set
// and was a copyback miss of another line goes on to DC2 (both flags
// registered; not in the clock after an install, e_ig, whose valid bits
// are new and tags old)
wire ss_rel = SAME_SET_ST && ss_q && m1_fso && (e_ig == 2'd0);
assign dm_hold1 = m1_go2 || (m1.v && m1_stale && !lb_adv1 && !m16s_ok && !ss_rel) ||
                  ((m1.v || !FREE_DC1) && dm_h1e && !m16s_ok);

// the table walk's descriptor line in the cache: the hit and its way, from
// the tags and valid bits read at the walk's set (tw_busy: the valid copy
// reads that set throughout the walk, its bus cycles included), registered
// every cycle (tw_hhq, tw_hwq; tw_hvq says the cycle before read that
// set, unfrozen).  E_TW_DLK reads the descriptor by the registered way,
// E_TW_UPD pushes or invalidates by it (waiting a cycle after a snoop
// froze the engine): the compare is off the data and bookkeeping paths
logic        tw_hw_h;
logic  [1:0] tw_hw_w;
logic        tw_hhq, tw_hvq;
logic  [1:0] tw_hwq;
always_comb begin
	tw_hw_h = 1'b0; tw_hw_w = 2'd0;
	for (int i = 0; i < 4; i++)
		if (lve_q[i] && tq_b[i] == tw_da[31:CSH+1]) begin tw_hw_h = 1'b1; tw_hw_w = 2'(i); end
end
// the data RAM's way for the engine's line readers, one select (and one
// line multiplexer) for them, every input a flip-flop: the snooper's way
// while it has the cache (the engine is frozen then), the walk's
// descriptor way, else f_way -- the fill's or push's victim way, or the
// hit way an operand or MOVE16 read (E_S_RD, E_SP_2) set
wire  [1:0]  dq_wsel = sn_frz ? sn_way : (e_st == E_TW_DLK) ? tw_hwq : f_way;
wire [127:0] dq_w    = dq_rn[dq_wsel];
// the engine's operand bytes, one extractor for its states: E_SP_3 the
// rest of a split load from the stolen read, E_S_ACT from the line a fill
// delivered (bo_line), E_S_RD2 from the read way (through the shared line
// multiplexer: f_way holds the hit way then)
wire  [2:0]  sp_n0    = 3'(5'd16 - {1'b0, m2.r.a[3:0]});
wire         etk_sp   = (e_st == E_SP_3);
wire [127:0] etk_line = (e_st == E_S_ACT) ? bo_line : dq_w;   // (f_way: e_x.way)
wire  [3:0]  etk_o    = etk_sp ? 4'd0 : e_va[3:0];
wire  [2:0]  etk_n    = etk_sp ? 3'(nbytes(m2.r.msz) - sp_n0) : e_n;
wire [31:0]  etk      = take(etk_line, etk_o, etk_n);

// Collect the line in bo_line while fv selects and saves the victim.
task automatic start_fill(input xres_t x, input logic [31:0] va);
	fv       <= 2'd1;
	bo.line  <= 1'b1;
	bo.rd    <= 1'b1;
	bo.tt    <= TT_NORMAL;
	bo.tm    <= m2.r.smode ? TM_SDATA : TM_UDATA;
	bo.upa   <= x.upa;
	bo.ci    <= 1'b0;
	bo.lock  <= 1'b0;
	bo.locke <= 1'b0;
	bo.ack   <= 2'd0;
	bo.tln   <= victim(lve_q, rrc);
	bo_pa    <= {x.pa[31:CSH+1], va[CSH:4], va[3:2], 2'b00};
	bo_left  <= 3'd4;
	bo_err   <= 1'b0;
	bo_got   <= 4'd0;
	bo_tci   <= 1'b0;
	bo_avec  <= 1'b0;
	bo_rd    <= '0;
	bo_ingnt <= 1'b0;
	e_ret    <= E_FILL_INS;
	e_breq   <= 1'b1;
	e_st     <= E_BUS_W;
endtask

always_ff @(posedge clk) begin
	// a store's answer is kept until WB takes it (WB can be held in the
	// cycle it comes), and e_wst_done keeps the engine from doing the store
	// again -- a pulse there was lost and WB waited for it forever
	if (adv_wb || !wb_st) st_rdy_r <= 1'b0;
	mt_done   <= 1'b0;
	iw_done   <= 1'b0;
	atc_wr    <= 1'b0;
	atc_fall  <= 1'b0;
	atc_fpage <= 1'b0;
	iatc_flush_all  <= 1'b0;
	iatc_flush_page <= 1'b0;
	iatc_wr   <= 1'b0;
	tw_b      <= 1'b0;
	dw        <= 1'b0;
	pe_vram   <= '0;
	pe_mmu    <= '0;
	steal_q   <= steal;
	atc_la_q  <= steal  ? st_la[31:12] : adv_ag ? dm_va[31:12] : m1.a[31:12];
	atc_fc2_q <= steal  ? st_fc2 : adv_ag ? dm_super : m1.smode;
	atc_set_q <= steal  ? (tc_p ? st_la[16:13] : st_la[15:12]) :
	             adv_ag ? (tc_p ? dm_va[16:13] : dm_va[15:12]) :
	                      (tc_p ? m1.a[16:13]  : m1.a[15:12]);

	if (!nreset) begin
		m1 <= '0; m2 <= '0; m3 <= '0; m4 <= '0;
		// (reset leaves the cache alone -- tags, state and data, MC68040UM
		// 4.3: "reset does not invalidate the cache lines"; the valid and
		// dirty bits have their power-up values from their initial blocks,
		// and CINVA clears them when the software asks)
		e_st <= E_IDLE; e_ret <= E_IDLE; e_sret <= E_IDLE; e_wret <= E_IDLE;
		e_dc2_done <= 1'b0; e_wst_done <= 1'b0; e_wq <= 1'b0; e_exw <= 1'b0;
		e_ldata <= '0; e_flt <= 1'b0; e_faddr <= '0; e_fssw <= '0;
		e_part <= 1'b0; e_x <= '0; e_va <= '0; e_n <= '0; e_acc <= '0; e_fromline <= 1'b0; e_fillhit <= 1'b0;
		e_early <= 1'b0; e_ig <= 2'd0; lb_post <= 1'b0; ap_q <= 1'b0;
		e_est <= 1'b0; e_estd <= 1'b0; bo_sm <= 16'd0;
		e_breq <= 1'b0;
		bo <= '0; bo_wd <= '0; bo_line <= '0; bo_err <= 1'b0; bo_rd <= '0;
		bo_avec <= 1'b0; bo_tci <= 1'b0; bo_left <= '0; bo_pn <= '0; bo_pa <= '0;
		steal <= 1'b0; st_la <= '0; st_fc2 <= 1'b0; st_set <= '0;
		m1_n <= 1'b0; m1_nq <= 1'b0; sp_bad <= 1'b0; sp_ok1 <= 1'b0; sp_x1 <= '0; m2_ph2 <= 1'b0; m2_st2 <= 1'b0;
		f_set <= '0; f_way <= '0; f_tag <= '0; fv <= 2'd0;
		pv_v <= 1'b0; pv_line <= '0; pv_lpa <= '0; pv_dirty <= 1'b0; pv_tln <= '0; pv_lock <= 1'b0;
		pv_for <= 2'd0; pbe_r <= 1'b0; pbe_a <= '0;
		mv_line <= '0;
		ms_i <= '0;
		sc_set <= '0; sc_lv <= '0; sc_ld <= '0;
		tw_lvl <= TW_ROOT; tw_va <= '0; tw_s <= 1'b0; tw_wr <= 1'b0; tw_pt <= 1'b0;
		tw_i <= 1'b0; tw_da <= '0; tw_d <= '0; tw_wp <= 1'b0; tw_fail <= 1'b0;
		tw_berr <= 1'b0; tw_pd <= '0; tw_upd <= 1'b0; tw_hw <= 4'd0; tw_lkrd <= 1'b0; tw_hhq <= 1'b0; tw_hwq <= '0; tw_hvq <= 1'b0;
		tset_b <= '0; tway_b <= '0; twd_b <= '0;
		dw_set <= '0; dw_way <= '0; dw_be <= '0; dw_src <= '0; dw_word <= '0;
		ic_inv <= 1'b0; ic_inv_scope <= '0; ic_inv_pa <= '0;
		rrc <= 2'd0;
		st_fault_r <= 1'b0; st_fssw <= '0; st_faddr <= '0;
		mt_mmusr <= '0; mt_fault <= 1'b0; mt_fssw <= '0; mt_faddr <= '0;
		atc_wla <= '0; atc_wfc2 <= 1'b0; atc_went <= '0; atc_fng <= 1'b0;
		iatc_flush_ng <= 1'b0; iatc_flush_la <= '0; iatc_flush_fc2 <= 1'b0;
		iatc_wla <= '0; iatc_wfc2 <= 1'b0; iatc_went <= '0;
		iw_ent <= '0;
		e_kill <= 1'b0;
		e_pre <= 1'b0; pre_done <= 1'b0; pre_err <= 1'b0; m16_alone <= 1'b0;
		sp_dw  <= 1'b0;
		sp_job <= 1'b0;
		wfs_p1 <= 1'b0;
		e_job <= 1'b0;
		m1_stale <= 1'b0; m1_fso <= 1'b0; ss_q <= 1'b0; m2_ssm <= 1'b0;
		sn_ph <= SN_IDLE; sn_src <= '0; sn_way <= '0; bo_cancel <= 1'b0;
		bo_ingnt <= 1'b0; sn_pvm <= 1'b0; sn_bom <= 1'b0;
		sn_look <= 1'b0; sn_hit <= 1'b0; sn_dirty <= 1'b0;
		clr_i   <= '0;
		clr_rst <= 1'b0;
	end
	else begin
		// the valid/dirty write port: at most one writer per cycle (the
		// WB fast store runs only with the engine idle, the snoop port
		// only with it frozen), applied at the end of this block
		logic [CSB-1:0] vp_set;
		logic [3:0] vp_wm;               // ways written
		logic       vp_lwe, vp_lv;       // valid: write, value
		logic       vp_dwe, vp_dv;       // dirty: write, value
		vp_set = '0; vp_wm = '0; vp_lwe = 1'b0; vp_lv = 1'b0;
		vp_dwe = 1'b0; vp_dv = 1'b0;

		//--------------------------------------------------------------
		// stage records
		//--------------------------------------------------------------
		if (adv_ag) begin
			m1.v       <= dm_req;
			m1.a       <= dm_va;
			m1.mem     <= dm_mem;
			m1.msz     <= dm_msz;
			m1.fc      <= dm_fc;
			m1.lock    <= dm_lock;
			m1.locke   <= dm_locke;
			m1.smode   <= dm_super;
			m1.noalloc <= dm_noalloc;
			m1.pastc   <= dm_pastc;
			m1.ack     <= dm_ack;
			m1_tp      <= transp_of(dm_va, dm_super, dm_fc, dm_ack);
			m1_aset    <= tc_p ? dm_va[16:13] : dm_va[15:12];
			m1_stale   <= (dw && dw_src != 2'd0 && dw_set == dm_va[CSH:4]) || !e_quiet ||
			              (e_fset && (dm_va[CSH:4] == f_set || CSB'(dm_va[CSH:4] + 1'd1) == f_set));
			m1_fso     <= SAME_SET_ST && e_early && e_busq && !sn_rset &&
			              !(dw && dw_src != 2'd0 && dw_set == dm_va[CSH:4]);
		end
		else begin
			if (adv_dc1) m1.v <= 1'b0;
			m1_tp <= transp_of(m1.a, m1.smode, m1.fc, m1.ack);
			m1_aset <= tc_p ? m1.a[16:13] : m1.a[15:12];
			// (EARLY_LD: a lookup of the set a fill is about to install in
			// waits for the install, then hits on the fast path, as before;
			// lookups of other sets go on during the fill)
			if ((dw && dw_src != 2'd0 && dw_set == m1_se) || !e_quiet ||
			    (e_fset && (m1.a[CSH:4] == f_set || m1_set1 == f_set)))
				m1_stale <= 1'b1;
			// held, the RAMs and the ATC read DC1's own set again every
			// clock (la_alt): a clock with the engine quiet and no write to
			// that set makes the lookup good again from the next one
			else if (!steal && !sn_rset) m1_stale <= 1'b0;
			m1_fso <= SAME_SET_ST && e_early && e_busq && !sn_rset &&
			          !(dw && dw_src != 2'd0 && dw_set == m1_se);
		end
		// SAME_SET_ST: this clock's lookup (m1_fso, not just after an
		// install) a store's copyback miss, not of the line being filled.
		// A hit waits as before; so does a miss of the fill's own line.
		if (adv_ag || adv_dc1) ss_q <= 1'b0;
		else ss_q <= SAME_SET_ST && m1_fso && (e_ig == 2'd0) && m1.v && (m1.mem == M_ST) &&
		             (m1.msz != SZ_Q) && !m1_split && !m1_n && !m1.lock && !m1.pastc &&
		             !m1.noalloc && (m1.ack == 2'd0) && dc_en && x_dc1.ok && !x_dc1.flt &&
		             !x_dc1.walk && (x_dc1.cm == 2'b01) && !x_dc1.hit &&
		             !(m1.a[CSH:4] == f_set && x_dc1.pa[31:CSH+1] == f_tag);
		if (adv_dc1) m2_ssm <= m1.v && m1_stale && ss_rel;

		// DC1's second lookup
		if (adv_ag || adv_dc1) begin
			m1_n <= 1'b0;
		end
		else if (m1_go2) begin
			// the first lookup's clock ends: its result kept, the RAMs
			// read the next set from here on
			m1_n   <= 1'b1;
			m1_nq  <= 1'b0;
			sp_x1  <= x_dc1;
			sp_ok1 <= m1_sfast && !(dw && dw_src != 2'd0 && dw_set == m1.a[CSH:4]);
			sp_bad <= 1'b0;
		end
		else if (m1_n) begin
			m1_nq <= 1'b1;
			// disturbed: start over with the first lookup, once its set
			// has been read again in a quiet clock (m1_stale)
			if (sp_dist) begin
				m1_n     <= 1'b0;
				m1_stale <= 1'b1;
			end
		end
		if (adv_dc1) m2_ph2 <= m1.v && m1_n;
		// (a store across two lines with both lookups made: nothing is left
		// for DC2 when both are copyback hits -- WB's two-part fast store
		// writes them, wb_fs; anything else takes the engine as before)
		if (adv_dc1) m2_st2 <= m1.v && m1_n && (m1.mem == M_ST) && sp_ok1 && !sp_bad && !sp_dist &&
		                       !m1_stale && x_dc1.ok && !x_dc1.flt && x_dc1.hit && (x_dc1.cm == 2'b01) &&
		                       !(dw && dw_src != 2'd0 && dw_set == m1_set1);

		if (adv_dc1) begin
			m2.r     <= m1;
			m2.x     <= m16s_ok ? m16s_x : x_dc1;
			m2.split <= m1_split;
			m2.x1    <= '0;
			m2.pre   <= 1'b0;
			m2.m16a  <= m1.v && (m16_alone || m16_ld_out) && (m1.mem == M_ST) && (m1.msz == SZ_Q);
			if (lb_adv1 && m1_stale) m2.x.ok <= 1'b0;
			m2.fast  <= m1_fast && !m1_stale && !(dw && dw_src != 2'd0 && dw_set == m1.a[CSH:4]) &&
			            e_idleq;
			// (a store reads nothing: the copy's state does not matter; its
			// first part's lookup is trusted as the general path does)
			m2.sfast <= m1_sfast && (m1.mem == M_ST ||
			            (!m1_stale && !(dw && dw_src != 2'd0 && dw_set == m1.a[CSH:4]) &&
			             e_idleq));
			if (m1_n) begin
				// both lookups made: the first part's result, the second's
				// hit and way (same page, same tag: only the line differs).
				// fast: DC2 answers from the two captures; sfast: the
				// engine's split job may still use the first capture
				m2.x     <= sp_x1;
				m2.x1    <= x_dc1;
				m2.x1.pa <= {sp_x1.pa[31:4] + 28'd1, 4'd0};
				m2.fast  <= (m1.mem == M_LD) && sp_ok1 && !sp_bad && !sp_dist && !m1_stale && x_dc1.hit &&
				            !(dw && dw_src != 2'd0 && dw_set == m1_set1);
				m2.sfast <= sp_ok1 && !sp_bad && !sp_dist;
				if (m1.mem == M_ST) begin
					// (the second part's result counts only when it is a
					// clean copyback hit, m2_st2: the engine's job, should it
					// run, makes its own)
					if (!(sp_ok1 && !sp_bad && !sp_dist && !m1_stale && x_dc1.ok && !x_dc1.flt &&
					      x_dc1.hit && x_dc1.cm == 2'b01 &&
					      !(dw && dw_src != 2'd0 && dw_set == m1_set1)))
						m2.x1 <= '0;
				end
			end
		end
		else begin
			if (adv_dc2) m2.r.v <= 1'b0;
			if ((dw && dw_src != 2'd0 && dw_set == m2.r.a[CSH:4]) || !e_idleq) m2.fast <= 1'b0;
			// a line installed in DC2's set (a fill's, or a restored victim)
			// after its lookup: the lookup is spent, and the engine's job
			// makes its own (E_S_XL), not a second fill of a line now there
			// (EARLY_LD lets lookups run while a fill finishes).  Not an
			// access whose own job runs or ran: the job keeps its result.
			// (SAME_SET_ST: not the install of the fill whose set its miss
			// was looked up in, the line another: a miss it stays)
			if (dw && dw_src != 2'd0 && dw_set == m2.r.a[CSH:4] && !adv_dc2 && !e_job && !e_dc2_done &&
			    !(m2_ssm && dw_src == 2'd1))
				m2.x.ok <= 1'b0;
			// (a second-lookup load's copy takes no merges for its second
			// line, and one for its first would spoil that half)
			if (m2_ph2 && ((dw && (dw_set == m2.r.a[CSH:4] || dw_set == m2_set1)) ||
			               (wfm && (wfm_set == m2.r.a[CSH:4] || wfm_set == m2_set1))))
				m2.fast <= 1'b0;
			// its own split lookup (a read) leaves the copy as it was
			if (((dw && dw_src != 2'd0 && dw_set == m2.r.a[CSH:4]) || !e_quiet) && m2.r.mem != M_ST)
				m2.sfast <= 1'b0;
		end

		if (adv_dc2) begin
			m3 <= m2;
			e_dc2_done <= 1'b0;
		end
		else if (adv_ex) m3.r.v <= 1'b0;

		if (adv_ex) m4 <= m3;
		else if (adv_wb) m4.r.v <= 1'b0;

		if (adv_wb) e_wst_done <= 1'b0;

		// the early MOVE16 store (m16_pre): its source read's mark is for
		// the next memory uop into DC2 only; WB answers from the outcome
		if (kill_now || (adv_dc1 && m1.v)) m16_alone <= 1'b0;
		else if (m16_ld_out) m16_alone <= 1'b1;
		if (wb_pre) begin
			if (pre_err) begin
				st_rdy_r   <= 1'b1;
				st_fault_r <= 1'b1;
				st_fssw    <= mk_ssw(1'b0, m4.r.lock, 1'b0, m4.r.msz, m4.r.fc);
				st_faddr   <= m4.r.a;
				e_wst_done <= 1'b1;
			end
			else begin
				// answered this cycle (st_rdy): kept only if WB does not move
				st_rdy_r   <= !adv_wb;
				st_fault_r <= 1'b0;
				e_wst_done <= !adv_wb;
			end
		end
		if (adv_wb && m4.r.v && m4.pre) begin
			pre_done <= 1'b0;
			pre_err  <= 1'b0;
		end
		// synthesis translate_off
		if (kill_now && ((m2.r.v && m2.pre) || (m3.r.v && m3.pre))) begin
			$display("FAIL: DMU: an early MOVE16 store was discarded");
			sim_kchk <= 1'b1;
		end
		// synthesis translate_on

		//--------------------------------------------------------------
		// the WB fast store
		//--------------------------------------------------------------
		if (wb_fast && !sn_frz) begin
			dw      <= 1'b1;
			dw_set  <= m4.x.pa[CSH:4];
			dw_way  <= m4.x.way;
			dw_be   <= wbf_be;
			dw_src  <= 2'd0;
			dw_word <= wbf_word;
			vp_set = m4.x.pa[CSH:4]; vp_wm[m4.x.way] = 1'b1; vp_dwe = 1'b1; vp_dv = 1'b1;
			// answered this cycle: kept only if WB does not move
			st_rdy_r   <= !adv_wb;
			st_fault_r <= 1'b0;
			e_wst_done <= !adv_wb;
		end
		if (wb_fs && !sn_frz) begin
			dw      <= 1'b1;
			dw_set  <= m4.x.pa[CSH:4];
			dw_way  <= m4.x.way;
			dw_be   <= bmask(m4.r.a[3:0], wfs_n0);
			dw_src  <= 2'd0;
			dw_word <= lanes32(wfs_acc, m4.r.a[1:0]);
			vp_set = m4.x.pa[CSH:4]; vp_wm[m4.x.way] = 1'b1; vp_dwe = 1'b1; vp_dv = 1'b1;
			wfs_p1  <= 1'b1;
		end
		if (wb_wt && !sn_frz) begin
			// (write-through: the line stays clean)
			dw      <= 1'b1;
			dw_set  <= m4.x.pa[CSH:4];
			dw_way  <= m4.x.way;
			dw_be   <= wbf_be;
			dw_src  <= 2'd0;
			dw_word <= wbf_word;
		end
		if (wfs_p1 && !sn_frz) begin
			wfs_p1 <= 1'b0;
			if (m4.x1.hit) begin
				dw      <= 1'b1;
				dw_set  <= m4.x1.pa[CSH:4];
				dw_way  <= m4.x1.way;
				dw_be   <= bmask(4'd0, nbytes(m4.r.msz) - wfs_n0);
				dw_src  <= 2'd0;
				dw_word <= lanes32(wfs_acc << (8 * wfs_n0), 2'd0);
				vp_set = m4.x1.pa[CSH:4]; vp_wm[m4.x1.way] = 1'b1; vp_dwe = 1'b1; vp_dv = 1'b1;
				st_rdy_r   <= !adv_wb;
				st_fault_r <= 1'b0;
				e_wst_done <= !adv_wb;
			end
			else begin
				// a snoop took the second line in between: the engine
				// writes the second part (as its own access would)
				e_part <= 1'b1;
				e_va   <= {m4.r.a[31:4] + 28'd1, 4'd0};
				e_x    <= m4.x1;
				e_n    <= nbytes(m4.r.msz) - wfs_n0;
				e_acc  <= wfs_acc << (8 * wfs_n0);
				bo_err <= 1'b0;
				e_st   <= E_W_PART;
			end
		end

		// the walk's line compare, registered (see tw_hhq)
		tw_hhq <= tw_hw_h;
		tw_hwq <= tw_hw_w;
		tw_hvq <= tw_busy && !sn_frz && (f_set == tw_da[CSH:4]);
		if (tw_busy) f_set <= tw_da[CSH:4];   // (lv_ra: the walk's set)

		if (e_ig != 2'd0) e_ig <= e_ig - 2'd1;   // (EARLY_LD: set below at an install)
		ap_q   <= ap_pre;
		ap_tln <= victim(lve_q | (4'b0001 << f_way), rrc + 2'd1);   // (lv_ra: f_set)
		lb_post <= 1'b0;                          // (LB_BEAT: set below at an install)
		if (lb_post_ans) begin
			e_ldata    <= take(bo_line, m2.r.a[3:0], nbytes(m2.r.msz));
			e_flt      <= 1'b0;
			e_dc2_done <= 1'b1;
		end

		//--------------------------------------------------------------
		// engine (frozen while the snooper has the cache)
		//--------------------------------------------------------------
		// synthesis translate_off
		// (PRE_PUSH: a grant in E_IDLE is pp_pre's, for the push taken there)
		if (b_gnt && e_st == E_IDLE && !ap_q &&
		    (sn_frz || wfs_p1 || !pv_v || !FAST_PUSH || bo_cancel || e_exw)) begin
			$display("FAIL: dmu: a grant in E_IDLE with no push to take it");
			$finish;
		end
		// (ALLOC_PRE: ... or ap_pre's, for the allocate taken there, with
		// nothing before it and the store's own branch the one E_IDLE would
		// have taken, a kill aside)
		if (b_gnt && e_st == E_IDLE && ap_q &&
		    (sn_frz || wfs_p1 || pv_v || e_exw || (mt_v && !mt_done) || wb_slow ||
		     (ex_wq && adv_ex) || m16_pre || m16_pre1 || m16_pre2 ||
		     f_set != m2.r.a[CSH:4] || ap_tln != victim(lve_q, rrc) ||
		     (m2.r.v && !kill_now && !((dc2_slow && !dm_s1) && ss_fast && !e_job &&
		                               m2.r.mem == M_ST && m2.x.ok && !m2.x.flt &&
		                               m2.x.cm == 2'b01 && !m2.x.hit && !m2.r.noalloc)))) begin
			$display("FAIL: dmu: the early allocate's grant where E_IDLE would not take it");
			$finish;
		end
		// synthesis translate_on
		if (!sn_frz)
		case (e_st)
		E_IDLE: begin
			steal <= 1'b0;
			e_wq  <= 1'b0;
			// a fetch's walk: its registers loaded whatever the engine takes
			// up (they are free while it is idle, and every other walk loads
			// its own), so the job choice -- the kill late in it -- is not
			// their enable
			if (iw_req && !iw_done) begin
				tw_va <= iw_va; tw_s <= iw_fc2; tw_wr <= 1'b0; tw_pt <= 1'b0; tw_i <= 1'b1;
			end
			if (wfs_p1)
				;                       // a split WB store's second part next
			else if (pv_v) begin
				// the victim of the fill just used: pushed before any other
				// job (a later access to its address must find it in memory)
				e_sret <= E_IDLE;
				if (FAST_PUSH && !bo_cancel && !e_exw) begin
					// E_PUSHV_B's and E_BUS's work here (the snooper finds
					// the line in the push buffer this clock, in the queued
					// push from the next, as through those states)
					bo.line  <= 1'b1; bo.rd <= 1'b0; bo.tt <= TT_NORMAL; bo.tm <= TM_PUSH;
					bo.upa   <= 2'd0; bo.ci <= 1'b0; bo.lock <= pv_lock; bo.locke <= 1'b0;
					bo.ack   <= 2'd0; bo.tln <= pv_tln;
					bo_pa    <= {pv_lpa, 4'd0};
					bo_left  <= 3'd4;
					bo_line  <= pv_line;
					pv_v     <= 1'b0;
					bo_err   <= 1'b0;
					bo_got   <= 4'd0;
					bo_tci   <= 1'b0;
					bo_avec  <= 1'b0;
					bo_rd    <= '0;
					bo_ingnt <= 1'b0;
					e_ret    <= E_IDLE;
					e_breq   <= 1'b1;
					e_st     <= E_BUS_W;
					if (b_gnt) begin
						// PRE_PUSH: the BIU took it at the fill's last TA
						// (pp_pre); a grant from this clock's pp_idle
						// comes in E_BUS_W
						bo_pn    <= 3'd4;
						bo_ingnt <= 1'b1;
						e_breq   <= 1'b0;
					end
				end
				else e_st <= E_PUSHV_B;
			end
			else if (ap_take) begin
				// ALLOC_PRE: the store's allocate, which the BIU took at the
				// fill's last TA: the FAST_SSTART / FAST_STMISS branch below,
				// already granted.  Killed at that edge (m2 gone, its fields
				// kept: DC1 could not advance into a held DC2) or now, the
				// fill runs as a killed job's
				e_kill <= !m2.r.v;
				e_job  <= 1'b1;
				e_part <= 1'b0;
				e_va   <= m2.r.a;
				e_x    <= m2.x;
				e_acc  <= '0;
				e_flt  <= 1'b0;
				e_fromline <= 1'b0;
				e_fillhit  <= 1'b0;
				e_n    <= nbytes(m2.r.msz);
				sp_dw  <= 1'b0;
				sp_job <= 1'b0;
				f_set  <= m2.r.a[CSH:4];
				f_tag  <= m2.x.pa[31:CSH+1];
				f_way  <= victim(lve_q, rrc);
				e_sret <= E_S_XL;
				start_fill(m2.x, m2.r.a);
				bo.tln   <= ap_tln;
				bo_pn    <= 3'd4;
				bo_ingnt <= 1'b1;
				e_breq   <= 1'b0;
			end
			else if (mt_v && !mt_done)
				e_st <= E_M_START;
			else if (wb_slow) begin
				// the WB store job's setup, here rather than a clock later in
				// a state of its own (the store waits in WB, m4 and st_data
				// held): a plain bus write goes straight to E_BUS, the rest
				// to E_W_PART
				e_part <= 1'b0;
				e_acc  <= lalign(st_data, m4.r.msz);
				e_va   <= m4.r.a;
				e_x    <= m4.x;
				e_n    <= m4.split ? 3'(5'd16 - {1'b0, m4.r.a[3:0]}) : nbytes(m4.r.msz);
				bo_err <= 1'b0;
				if (FAST_BUS && !m4.split && !m4.r.lock &&
				    !(m4.x.hit && dc_en && (m4.x.cm != 2'b00 || m4.r.msz == SZ_Q))) begin
					// E_W_PART's plain bus write, decided two clocks early: a
					// miss (or the cache off) has no line to push or update,
					// and a write-through hit's update is wb_wt's.
					// A MOVE16 store (SZ_Q) goes the same way as a line write
					// of mv_line, which its source read filled before the
					// store reached WB.
					bo.line  <= (m4.r.msz == SZ_Q);
					bo.rd    <= 1'b0;
					bo.tt    <= (m4.r.msz == SZ_Q) ? TT_MOVE16 : fc_tt(m4.r.fc);
					bo.tm    <= fc_tm(m4.r.fc);
					bo.upa   <= m4.x.upa;
					bo.ci    <= m4.x.cm[1];
					bo.lock  <= 1'b0;
					bo.locke <= m4.r.locke;     // (as E_W_PART: not split)
					bo.ack   <= m4.r.ack;
					bo.tln   <= 2'd0;
					bo_pa    <= (m4.r.msz == SZ_Q) ? {m4.x.pa[31:4], 4'd0} : m4.x.pa;
					bo_left  <= (m4.r.msz == SZ_Q) ? 3'd4 : nbytes(m4.r.msz);
					bo_wd    <= lalign(st_data, m4.r.msz);
					bo_line  <= mv_line;
					e_wq     <= 1'b1;
					e_ret    <= E_W_DONE;
					e_st     <= E_BUS;
				end
				else
					e_st   <= E_W_PART;
				if (m4.x.ok && !m4.x.flt && m4.x.pa[31:21] == 11'b1111_1001_000)
					pe_vram[5:4] <= {m4.split, 1'b1};
			end
			else if (ex_wq && adv_ex) begin
				// the same plain bus write, set up as the store leaves EX
				// (see ex_wq); E_BUS takes its data in WB
				e_part   <= 1'b0;
				e_va     <= m3.r.a;
				e_x      <= m3.x;
				e_n      <= nbytes(m3.r.msz);
				bo_err   <= 1'b0;
				bo.line  <= 1'b0;
				bo.rd    <= 1'b0;
				bo.tt    <= fc_tt(m3.r.fc);
				bo.tm    <= fc_tm(m3.r.fc);
				bo.upa   <= m3.x.upa;
				bo.ci    <= m3.x.cm[1];
				bo.lock  <= 1'b0;
				bo.locke <= m3.r.locke;
				bo.ack   <= m3.r.ack;
				bo.tln   <= 2'd0;
				bo_pa    <= m3.x.pa;
				bo_left  <= nbytes(m3.r.msz);
				e_wq     <= 1'b1;
				e_exw    <= 1'b1;
				e_ret    <= E_W_DONE;
				e_st     <= E_BUS;
				// (its perf count: in E_BUS, once the store is in WB)
			end
			else if ((m16_pre || m16_pre1 || m16_pre2) && !kill_now) begin
				// the early MOVE16 store: E_W_START's line write, from DC2
				// (or from DC1 as the store enters DC2)
				logic [2:0] pfc; xres_t px;
				pfc = m16_pre ? m2.r.fc : m1.fc;
				px  = m16_pre ? m2.x : m16_pre2 ? m16s_x : x_dc1;
				bo.line  <= 1'b1;
				bo.rd    <= 1'b0;
				bo.tt    <= TT_MOVE16;
				bo.tm    <= fc_tm(pfc);
				bo.upa   <= px.upa;
				bo.ci    <= px.cm[1];
				bo.lock  <= 1'b0;
				bo.locke <= 1'b0;
				bo.ack   <= 2'd0;
				bo.tln   <= 2'd0;
				bo_pa    <= {px.pa[31:4], 4'd0};
				bo_left  <= 3'd4;
				bo_line  <= mv_line;
				bo_err   <= 1'b0;
				e_wq     <= 1'b1;
				e_pre    <= 1'b1;
				e_ret    <= E_W_DONE;
				e_st     <= E_BUS;
				if (!m16_pre)     m2.pre <= 1'b1;   // entering DC2 now
				else if (adv_dc2) m3.pre <= 1'b1;
				else              m2.pre <= 1'b1;
				if (px.pa[31:21] == 11'b1111_1001_000)
					pe_vram[5:4] <= 2'b01;
			end
			else if (((dc2_slow && !dm_s1) || (e_job && m2.r.v && !e_dc2_done)) && !kill_now) begin
				// Clear at scheduling; a snoop may freeze E_S_START through a kill.
				e_kill <= 1'b0;
				e_st   <= E_S_START;
				if (FAST_SPLIT && m2.sfast && !e_job) begin
					// E_S_START's work for the fast split job, now: the next
					// line's lookup through the stolen ports
					e_job  <= 1'b1;
					e_part <= 1'b0;
					e_va   <= m2.r.a;
					e_x    <= m2.x;
					e_acc  <= '0;
					e_flt  <= 1'b0;
					e_fromline <= 1'b0;
					e_fillhit  <= 1'b0;
					e_n    <= 3'(5'd16 - {1'b0, m2.r.a[3:0]});
					sp_dw  <= 1'b0;
					sp_job <= 1'b1;
					steal  <= 1'b1;
					st_la  <= {m2.r.a[31:4] + 28'd1, 4'd0};
					st_fc2 <= m2.r.smode;
					st_set <= m2.r.a[CSH:4] + 1'd1;
					e_st   <= E_SP_W;
				end
				else if (FAST_M16RD && m16_hit && !e_job) begin
					// E_S_START's copy and its MOVE16 source-hit line read,
					// now (a clock sooner than E_S_START would)
					e_job  <= 1'b1;
					e_part <= 1'b0;
					e_va   <= m2.r.a;
					e_x    <= m2.x;
					e_acc  <= '0;
					e_flt  <= 1'b0;
					e_fromline <= 1'b0;
					e_fillhit  <= 1'b0;
					e_n    <= nbytes(m2.r.msz);
					sp_dw  <= 1'b0;
					sp_job <= 1'b0;
					steal  <= 1'b1;
					st_set <= m2.r.a[CSH:4];
					f_way  <= m2.x.way;
					e_st   <= E_S_RDW;
				end
				else if (FAST_SSTART && ss_fast) begin
					// E_S_START's copy, now (the lookup cannot change at
					// this edge: no line goes into its set, ss_fast)
					e_job  <= 1'b1;
					e_part <= 1'b0;
					e_va   <= m2.r.a;
					e_x    <= m2.x;
					e_acc  <= '0;
					e_flt  <= 1'b0;
					e_fromline <= 1'b0;
					e_fillhit  <= 1'b0;
					e_n    <= nbytes(m2.r.msz);
					sp_dw  <= 1'b0;
					sp_job <= 1'b0;
					e_st   <= E_S_ACT;
					// A fresh DC2 lookup already has the store's translation and miss.
					if (FAST_STMISS && !e_job && m2.r.mem == M_ST && !m2.x.flt &&
					    dc_en && !m2.r.pastc && !m2.r.noalloc && !bo_cancel &&
					    m2.x.cm == 2'b01 && !m2.x.hit) begin
						f_set  <= m2.r.a[CSH:4];
						f_tag  <= m2.x.pa[31:CSH+1];
						f_way  <= victim(lve_q, rrc);
						e_sret <= E_S_XL;
						start_fill(m2.x, m2.r.a);
					end
					// FAST_LDMISS: E_S_ACT's allocating read miss, now (a
					// store in EX holds dc2_slow; hz covers one in WB)
					if (FAST_LDMISS && !e_job && m2.r.mem == M_LD && m2.x.ok && !m2.x.flt &&
					    !m2.x.hit && dc_en && !m2.x.cm[1] && !m2.r.lock && (m2.r.ack == 2'd0) &&
					    (m2.r.msz != SZ_Q) && !m2.r.pastc && !m2.r.noalloc && !m2.split &&
					    !hz && !bo_cancel) begin
						f_set  <= m2.r.a[CSH:4];
						f_tag  <= m2.x.pa[31:CSH+1];
						f_way  <= victim(lve_q, rrc);
						e_sret <= E_S_XL;
						start_fill(m2.x, m2.r.a);
					end
				end
				else if (FAST_NSRD && ns_rd && !e_job) begin
					// E_S_START's copy and its PA_NS bus read, now (the
					// lookup is a cache-inhibited miss: no line going into
					// the set changes it)
					logic m16;
					m16 = (m2.r.msz == SZ_Q);
					e_job  <= 1'b1;
					e_part <= 1'b0;
					e_va   <= m2.r.a;
					e_x    <= m2.x;
					e_acc  <= '0;
					e_flt  <= 1'b0;
					e_fromline <= 1'b0;
					e_fillhit  <= 1'b0;
					e_n    <= nbytes(m2.r.msz);
					sp_dw  <= 1'b0;
					sp_job <= 1'b0;
					bo.line  <= m16;
					bo.rd    <= 1'b1;
					bo.tt    <= m16 ? TT_MOVE16 : fc_tt(m2.r.fc);
					bo.tm    <= fc_tm(m2.r.fc);
					bo.upa   <= m2.x.upa;
					bo.ci    <= 1'b1;
					bo.lock  <= 1'b0;
					bo.locke <= 1'b0;
					bo.ack   <= 2'd0;
					bo.tln   <= 2'd0;
					bo_pa    <= m16 ? {m2.x.pa[31:4], 4'd0} : m2.x.pa;
					bo_left  <= m16 ? 3'd4 : nbytes(m2.r.msz);
					e_ret    <= E_S_BUSD;
					e_st     <= E_BUS;
				end
				if ((m2.r.mem == M_LD || m2.r.mem == M_RMW) && m2.x.ok && !m2.x.flt &&
				    m2.x.pa[31:21] == 11'b1111_1001_000)
					pe_vram[2:1] <= {m2.split, 1'b1};
			end
			else if (iw_req && !iw_done) begin
				e_ret <= E_I_DONE;
				e_st  <= E_TW_START;
			end
		end

		//==============================================================
		// DC2 slow path
		//==============================================================
		E_S_START: begin
			// e_kill was cleared when this live job was scheduled.
			e_job  <= 1'b1;
			e_part <= 1'b0;
			e_va   <= m2.r.a;
			e_x    <= m2.x;
			e_acc  <= '0;
			e_flt  <= 1'b0;
			e_fromline <= 1'b0;
			e_fillhit  <= 1'b0;
			e_n    <= m2.split ? 3'(5'd16 - {1'b0, m2.r.a[3:0]}) : nbytes(m2.r.msz);
			sp_dw  <= 1'b0;
			sp_job <= m2.sfast;
			if (m2.sfast) begin
				// a load across a line, its first part a hit held in DC2's
				// copy: look the next line up (translation, tags and data
				// at once through the stolen ports)
				steal  <= 1'b1;
				st_la  <= {m2.r.a[31:4] + 28'd1, 4'd0};
				st_fc2 <= m2.r.smode;
				st_set <= m2.r.a[CSH:4] + 1'd1;
				e_st   <= E_SP_W;
			end
			else if (m2.r.msz == SZ_Q && m2.r.mem == M_LD && m2.x.ok && !m2.x.flt &&
			         m2.x.hit && !m2.x.cm[1] && !m2.r.lock && dc_en) begin
				// a MOVE16 source hit: E_S_ACT would take E_S_RD's line
				// read with this same lookup; start it now (E_S_RD's work,
				// two clocks sooner)
				steal  <= 1'b1;
				st_set <= m2.r.a[CSH:4];
				f_way  <= m2.x.way;
				e_st   <= E_S_RDW;
			end
			else if (ns_rd) begin
				// E_S_ACT's bus read, a clock sooner (PA_NS_*); a MOVE16's
				// line read as E_S_ACT sets it up
				logic m16;
				m16 = (m2.r.msz == SZ_Q);
				bo.line  <= m16;
				bo.rd    <= 1'b1;
				bo.tt    <= m16 ? TT_MOVE16 : fc_tt(m2.r.fc);
				bo.tm    <= fc_tm(m2.r.fc);
				bo.upa   <= m2.x.upa;
				bo.ci    <= 1'b1;
				bo.lock  <= 1'b0;
				bo.locke <= 1'b0;
				bo.ack   <= 2'd0;
				bo.tln   <= 2'd0;
				bo_pa    <= m16 ? {m2.x.pa[31:4], 4'd0} : m2.x.pa;
				bo_left  <= m16 ? 3'd4 : nbytes(m2.r.msz);
				e_ret    <= E_S_BUSD;
				e_st     <= E_BUS;
			end
			else
				e_st   <= m2.x.ok ? E_S_ACT : E_S_XL;
		end
		E_SP_W: e_st <= E_SP_2;        // the RAMs register the stolen address
		E_SP_3: begin
			logic [2:0] n0;
			n0 = 3'(5'd16 - {1'b0, m2.r.a[3:0]});
			if (!e_kill && m2.sfast && m2.r.mem == M_ST && e_x.ok && !e_x.flt && !e_x.walk &&
			    e_x.hit && e_x.cm == 2'b01) begin
				// a copyback store across a line: both parts hit, nothing
				// to read; WB writes them
				m2.x1 <= e_x;
				e_st  <= E_S_DONE;
				if (FAST_SPLIT && !(pbe_r && pv_for == 2'd0)) begin
					// what E_S_DONE would do, a clock sooner
					e_job      <= 1'b0;
					e_dc2_done <= 1'b1;
					e_ldata    <= e_acc;
					steal      <= 1'b0;
					e_st       <= E_IDLE;
				end
			end
			else if (!e_kill && m2.sfast && m2.r.mem == M_LD && e_x.ok && !e_x.flt && !e_x.walk &&
			    e_x.hit && !e_x.cm[1] &&
			    !hz && !st_line(m3, e_x.pa[31:4]) && !st_line(m4, e_x.pa[31:4]) &&
			    !sp_dw && !(dw && (dw_set == m2.r.a[CSH:4] || dw_set == st_set))) begin
				// the first part from DC2's copy, the rest from the stolen read
				// (DC2's bytes are fast_data's: its low bytes, past the
				// line, give way to the stolen read's)
				e_acc <= (fast_data & ~((32'd1 << (8 * (nbytes(m2.r.msz) - n0))) - 32'd1)) |
				         etk;
				m2.x1 <= e_x;
				e_st  <= E_S_DONE;
				if (FAST_SPLIT && !(pbe_r && pv_for == 2'd0)) begin
					// what E_S_DONE would do, a clock sooner
					e_job      <= 1'b0;
					e_dc2_done <= 1'b1;
					e_ldata    <= (fast_data & ~((32'd1 << (8 * (nbytes(m2.r.msz) - n0))) - 32'd1)) |
					              etk;
					steal      <= 1'b0;
					e_st       <= E_IDLE;
				end
			end
			else begin
				steal  <= 1'b0;
				sp_job <= 1'b0;
				e_x    <= m2.x;
				e_st   <= m2.x.ok ? E_S_ACT : E_S_XL;
			end
		end
		E_SP_2: begin
			xres_t x;
			x  = xlate({m2.r.a[31:4] + 28'd1, 4'd0}, m2.r.smode, (m2.r.mem != M_LD),
			           fc_tt(m2.r.fc) == TT_ALT, atc_hit, atc_e,
			           tq_a[0], tq_a[1], tq_a[2], tq_a[3], lve_q);
			// the second part's translation and lookup, registered (the
			// decision and the data next cycle; the RAM keeps reading the
			// stolen set, the line multiplexer its way)
			e_x  <= x;
			f_way <= x.way;
			e_st <= E_SP_3;
		end
		E_S_XL: begin
			// look the current part up (translation and tags) via the
			// stolen ports; one cycle for the RAM and ATC reads
			steal  <= 1'b1;
			st_la  <= e_va;
			st_fc2 <= m2.r.smode;
			st_set <= e_va[CSH:4];
			e_st   <= E_S_XLW;
		end
		E_S_XLW: e_st <= E_S_XL2;      // the RAMs register the stolen address
		E_S_XL2: begin
			xres_t x;
			// (after a search: the ATC holds its result, a nonresident
			// entry for a failed one)
			x = xlate(e_va, m2.r.smode, (m2.r.mem != M_LD), fc_tt(m2.r.fc) == TT_ALT,
			          atc_hit, atc_e, tq_a[0], tq_a[1], tq_a[2], tq_a[3], lve_q);
			if (m2.r.ack != 2'd0) begin
				x    = '0;
				x.ok = 1'b1;
				x.pa = e_va;
				x.cm = 2'b10;
			end
			if (x.walk && e_kill) begin
				// the uop was discarded: no search for it
				steal  <= 1'b0;
				e_job  <= 1'b0;
				e_st   <= E_IDLE;
			end
			else if (x.walk && (st_older || dm_older)) begin
				// a table search only for the oldest instruction: older
				// stores first (they need the engine at WB), and nothing
				// older may discard the access after its search has set
				// history bits or met a bus error: retry
				steal <= 1'b0;
				e_st  <= E_IDLE;
			end
			else if (x.walk) begin
				tw_va <= e_va; tw_s <= m2.r.smode; tw_wr <= (m2.r.mem != M_LD);
				tw_pt <= 1'b0; tw_i <= 1'b0;
				tw_upd <= atc_hit;          // a first write: the entry's M
				tw_hw  <= atc_hv;           // (its way: the install rewrites it)
				e_ret <= E_S_XL;            // look up again after the walk
				e_st  <= E_TW_START;
			end
			else begin
				e_x  <= x;
				e_st <= E_S_ACT;
			end
		end
		E_S_ACT: if (e_kill) begin
			// the uop was discarded (no bus operation is in flight here)
			steal <= 1'b0;
			e_job <= 1'b0;
			e_st  <= E_IDLE;
		end
		else begin
			logic cach, alloc, rd, move16;
			move16 = (m2.r.msz == SZ_Q);
			cach   = dc_en && !e_x.cm[1] && !m2.r.lock && (m2.r.ack == 2'd0) && !move16 &&
			         !m2.r.pastc;
			alloc  = cach && !m2.r.noalloc;
			rd     = (m2.r.mem == M_LD) || (m2.r.mem == M_RMW);
			if (e_x.flt) begin
				e_flt   <= 1'b1;
				// FA is the operand's first byte even when a later part
				// faulted; MA marks an ATC fault on the second page
				e_faddr <= m2.r.a;
				e_fssw  <= mk_ssw(1'b1, m2.r.lock, m2.r.mem == M_LD, m2.r.msz, m2.r.fc) |
				           (e_part ? 16'h0800 : 16'h0000);
				e_st    <= E_S_DONE;
			end
			else if (e_fillhit) begin
				// the fill installed the line (f_way) and it is in bo_line:
				// the operand from it, the part now a hit in that way
				e_acc     <= (e_acc << (8 * e_n)) | etk;
				e_fillhit <= 1'b0;
				e_x.hit   <= 1'b1;
				e_x.way   <= f_way;
				e_st      <= E_S_NEXT;
			end
			else if (e_fromline) begin
				// an inhibited fill delivered the line: the operand from it
				e_acc <= (e_acc << (8 * e_n)) | etk;
				e_fromline <= 1'b0;
				e_x.hit <= 1'b0;
				e_x.cm  <= 2'b11;
				e_st    <= E_S_NEXT;
			end
			else if (rd && !e_part && (m2.r.ack == 2'd0) && (e_x.cm[1] || m2.r.lock) && dm_older) begin
				// a serialized read (a noncachable serialized page, or a
				// locked access) waits until every earlier instruction has
				// completed: pending writes are on the bus first, and
				// nothing older can abort the instruction after the read
				// (MC68040UM 4.3.2, 7.7).  So does any cache-inhibited
				// read: the 68040 never reads a device on a path an older
				// instruction then discards (a mispredicted branch, a
				// serializing MOVEC) -- such a read cannot be taken back.
				// Retry from the start.
				steal <= 1'b0;
				e_st  <= E_IDLE;
			end
			else if (move16 && m2.r.mem == M_LD && e_x.hit && dc_en) begin
				// MOVE16 source hit: read from the cache, no allocation
				e_st <= E_S_RD;
			end
			else if (move16 && m2.r.mem == M_ST) begin
				// MOVE16 destination: a write hit invalidates the line (the
				// write replaces all of it, 4.3.2) -- unless the data cache
				// is disabled, which leaves its contents alone
				if (e_x.hit && dc_en) begin
					vp_set = e_va[CSH:4]; vp_wm[e_x.way] = 1'b1;
					vp_lwe = 1'b1; vp_lv = 1'b0; vp_dwe = 1'b1; vp_dv = 1'b0;
					e_x.hit <= 1'b0;
				end
				e_st <= E_S_NEXT;
			end
			else if (m2.r.mem == M_ST) begin
				// a store: a copyback miss allocates the line for WB
				if (alloc && e_x.cm == 2'b01 && !e_x.hit) begin
					f_set  <= e_va[CSH:4];
					f_tag  <= e_x.pa[31:CSH+1];
					f_way  <= victim(lve_q, rrc);
					e_sret <= E_S_XL;
					e_st   <= E_FILL;
					if (FAST_STMISS && !bo_cancel) begin
						start_fill(e_x, e_va);
					end
				end
				else e_st <= E_S_NEXT;
			end
			else if (cach && e_x.hit && rd) begin
				// older stores to this line must reach the RAM first: give
				// the engine back to them and retry (the line of the part
				// being read: a split's second part has its own)
				if (e_part ? (st_line(m3, e_x.pa[31:4]) || st_line(m4, e_x.pa[31:4])) : hz) begin
					steal <= 1'b0; e_st <= E_IDLE;
				end
				else e_st <= E_S_RD;
			end
			else if (alloc && rd && !e_x.hit &&
			         (e_part ? (st_line(m3, e_x.pa[31:4]) || st_line(m4, e_x.pa[31:4])) : hz)) begin
				// an older store to this line has not reached memory yet
				steal <= 1'b0;
				e_st  <= E_IDLE;
			end
			else if (alloc && rd && !e_x.hit) begin
				f_set  <= e_va[CSH:4];
				f_tag  <= e_x.pa[31:CSH+1];
				f_way  <= victim(lve_q, rrc);
				e_sret <= E_S_XL;
				if (!bo_cancel) begin
					start_fill(e_x, e_va);
				end
				else e_st <= E_FILL;
			end
			else if (rd) begin
				// cache inhibited, no-allocate miss, locked, MOVE16 miss,
				// IACK: a matching line is pushed (if dirty) and invalidated
				// first (4.3.2, 4.6.2; with LOCK for a locked access); the
				// bus access goes in program order.  With the data cache
				// disabled (CACR.DE clear, CDIS) the cache's contents are
				// left alone.  So is a read past the cache (the level-7
				// vector fetch: a system may answer it from elsewhere, an
				// NMI monitor's override; a dirty vector is pushed first)
				if (e_x.hit && dc_en && (m2.r.lock || e_x.cm[1] || move16 || m2.r.pastc)) begin
					f_set  <= e_va[CSH:4];
					f_way  <= e_x.way;
					pv_lock <= m2.r.lock;
					pv_for  <= 2'd0;
					e_sret <= E_S_ACT;
					e_x.hit <= 1'b0;
					e_st   <= E_PUSHV;
				end
				else if ((m3.r.v && m3.r.mem != M_LD) || (m4.r.v && m4.r.mem != M_LD)) begin
					// older stores go to the bus first (program order): the
					// engine is theirs until they are done, then retry
					steal <= 1'b0;
					e_st  <= E_IDLE;
				end
				else begin
					bo.line  <= move16;
					bo.rd    <= 1'b1;
					bo.tt    <= move16 ? TT_MOVE16 : fc_tt(m2.r.fc);
					bo.tm    <= fc_tm(m2.r.fc);
					bo.upa   <= e_x.upa;
					bo.ci    <= e_x.cm[1] || m2.r.pastc;
					bo.lock  <= m2.r.lock;
					bo.locke <= 1'b0;
					bo.ack   <= m2.r.ack;
					bo.tln   <= 2'd0;
					bo_pa    <= move16 ? {e_x.pa[31:4], 4'd0} : e_x.pa;
					bo_left  <= move16 ? 3'd4 : e_n;
					e_ret    <= E_S_BUSD;
					e_st     <= E_BUS;
				end
			end
			else e_st <= E_S_NEXT;
		end
		E_S_RD: begin
			// read the line through the stolen data port (the shared line
			// multiplexer selects f_way: the hit way's, for the operand
			// and for a MOVE16 source)
			steal  <= 1'b1;
			st_set <= e_va[CSH:4];
			f_way  <= e_x.way;
			e_st   <= E_S_RDW;
		end
		E_S_RDW: e_st <= E_S_RD2;
		E_S_RD2: if (e_kill) begin
			// the uop was discarded during the read (E_S_START's MOVE16
			// source read skips E_S_ACT's check): DC2 may hold a newer uop
			steal <= 1'b0;
			e_job <= 1'b0;
			e_st  <= E_IDLE;
		end
		else begin
			if (m2.r.msz == SZ_Q) mv_line <= dq_w;
			else e_acc <= (e_acc << (8 * e_n)) | etk;
			if (FAST_M16RD && m2.r.msz == SZ_Q && !m2.split && !(pbe_r && pv_for == 2'd0)) begin
				// a MOVE16 source line read: what E_S_NEXT and E_S_DONE
				// would do, two clocks sooner (nothing for e_ldata)
				m2.x       <= e_x;
				e_job      <= 1'b0;
				e_dc2_done <= 1'b1;
				steal      <= 1'b0;
				e_st       <= E_IDLE;
			end
			else e_st <= E_S_NEXT;
		end
		E_S_BUSD: begin
			// the bus read finished
			// (an acknowledge cycle's TEA is no access error: IACK takes the
			// spurious vector, BKPT the illegal instruction exception)
			if (e_kill) begin
				// the uop was discarded while its read was on the bus (a
				// PA_NS_* read goes before the older instructions are
				// done): DC2 may hold a newer uop by now, so leave m2 alone
				steal <= 1'b0;
				e_job <= 1'b0;
				e_st  <= E_IDLE;
			end
			else if (bo_err && (m2.r.ack == 2'd0)) begin
				// FA is the operand's first byte even when a later part
				// faulted (MA marks an ATC fault only, 8.4.6.2)
				e_flt   <= 1'b1;
				e_faddr <= m2.r.a;
				e_fssw  <= mk_ssw(1'b0, m2.r.lock, 1'b1, m2.r.msz, m2.r.fc);
				e_st    <= E_S_DONE;
			end
			else begin
				if (m2.r.ack == 2'd1)
					// IACK: [7:0] vector, [8] AVEC, [9] TEA = spurious
					e_acc <= {22'd0, bo_err, bo_avec && !bo_err, bo_rd[7:0]};
				else if (m2.r.msz == SZ_Q)
					mv_line <= bo_line;
				else
					e_acc <= (e_acc << (8 * e_n)) | bo_rd;
				e_st <= E_S_NEXT;
			end
		end
		E_S_NEXT: begin
			// synthesis translate_off
			if (e_kill && m2.r.v) begin
				$display("FAIL: DMU: a discarded job wrote a newer uop's translation");
				sim_kchk <= 1'b1;
			end
			// synthesis translate_on
			if (m2.split && !e_part) begin
				m2.x   <= e_x;                 // part 0, for WB
				e_part <= 1'b1;
				e_va   <= {m2.r.a[31:4] + 28'd1, 4'd0};
				e_n    <= nbytes(m2.r.msz) - e_n;
				e_st   <= E_S_XL;
			end
			else begin
				if (m2.split) m2.x1 <= e_x; else m2.x <= e_x;
				e_st <= E_S_DONE;
			end
		end
		E_S_DONE: begin
			e_job      <= 1'b0;
			e_dc2_done <= !e_kill;
			// synthesis translate_off
			if (!e_kill && !m2.r.v) begin
				$display("FAIL: DMU: a discarded job completed without its kill mark");
				sim_kchk <= 1'b1;
			end
			// synthesis translate_on
			e_ldata    <= e_acc;
			steal      <= 1'b0;
			e_st       <= E_IDLE;
			// a push this job made ended in TEA: the processor takes an
			// access error at once (7.6.1); the frame reports the push
			if (pbe_r && pv_for == 2'd0) begin
				e_flt   <= 1'b1;
				e_faddr <= pbe_a;
				e_fssw  <= SSW_PUSH | (pv_lock ? 16'h0200 : 16'h0000);
				pbe_r   <= 1'b0;
			end
		end

		//==============================================================
		// WB store through the engine (write-through, cache-inhibited,
		// locked, split, MOVE16)
		//==============================================================
		// (E_W_START is no longer entered: E_IDLE sets up the WB store job)
		E_W_PART: begin
			logic [15:0] be; logic upd;
			be  = bmask(e_va[3:0], e_n);
			upd = e_x.hit && dc_en && !e_x.cm[1] && !m4.r.lock && (m4.r.msz != SZ_Q);
			if (e_x.hit && dc_en && (m4.r.lock || e_x.cm[1])) begin
				// a locked write (TAS, CAS: noncachable, 7.4.1) and a
				// cache-inhibited write bypass the cache: a line they hit is
				// pushed if dirty and invalidated before the bus write
				// (4.3.2, 4.6.2) -- unless the data cache is disabled, which
				// leaves its contents alone
				f_set   <= e_va[CSH:4];
				f_way   <= e_x.way;
				pv_lock <= m4.r.lock;
				pv_for  <= 2'd1;
				e_x.hit <= 1'b0;
				e_sret  <= E_W_PART;
				e_st    <= E_PUSHV;
			end
			else begin
			if (upd) begin
				dw      <= 1'b1;
				dw_set  <= e_va[CSH:4];
				dw_way  <= e_x.way;
				dw_be   <= be;
				dw_src  <= 2'd0;
				dw_word <= lanes32(e_acc, e_va[1:0]);
				if (e_x.cm == 2'b01)
					if (be != 16'd0) begin
						vp_set = e_va[CSH:4]; vp_wm[e_x.way] = 1'b1; vp_dwe = 1'b1; vp_dv = 1'b1;
					end
			end
			if (upd && e_x.cm == 2'b01) begin
				e_st <= E_W_DONE;            // copyback: no bus write
			end
			else begin
				bo.line  <= (m4.r.msz == SZ_Q);
				bo.rd    <= 1'b0;
				bo.tt    <= (m4.r.msz == SZ_Q) ? TT_MOVE16 : fc_tt(m4.r.fc);
				bo.tm    <= fc_tm(m4.r.fc);
				bo.upa   <= e_x.upa;
				bo.ci    <= e_x.cm[1];
				bo.lock  <= m4.r.lock;
				bo.locke <= m4.r.locke && (!m4.split || e_part);
				bo.ack   <= m4.r.ack;
				bo.tln   <= 2'd0;
				bo_pa    <= (m4.r.msz == SZ_Q) ? {e_x.pa[31:4], 4'd0} : e_x.pa;
				bo_left  <= (m4.r.msz == SZ_Q) ? 3'd4 : e_n;
				bo_wd    <= e_acc;
				bo_line  <= mv_line;
				e_ret    <= E_W_DONE;
				e_st     <= E_BUS;
			end
			end
		end
		E_W_DONE: begin
			// a bus error on the write, or on a push the write made (7.6.1):
			// an access error (an early MOVE16 store's makes no push; WB
			// takes its outcome)
			if (e_pre) begin
				e_pre    <= 1'b0;
				pre_done <= 1'b1;
				pre_err  <= bo_err;
				e_st     <= E_IDLE;
			end
			else if (bo_err || (pbe_r && pv_for == 2'd1)) begin
				st_rdy_r     <= 1'b1;
				st_fault_r   <= 1'b1;
				st_fssw    <= bo_err ? mk_ssw(1'b0, m4.r.lock, 1'b0, m4.r.msz, m4.r.fc)
				                     : (SSW_PUSH | (pv_lock ? 16'h0200 : 16'h0000));
				st_faddr   <= bo_err ? m4.r.a : pbe_a;
				if (!bo_err) pbe_r <= 1'b0;
				e_wst_done <= 1'b1;
				e_st       <= E_IDLE;
			end
			else if (m4.split && !e_part) begin
				e_part <= 1'b1;
				e_acc  <= e_acc << (8 * e_n);
				e_va   <= {m4.r.a[31:4] + 28'd1, 4'd0};
				e_x    <= m4.x1;
				e_n    <= nbytes(m4.r.msz) - e_n;
				e_st   <= E_W_PART;
			end
			else begin
				st_rdy_r     <= 1'b1;
				st_fault_r   <= 1'b0;
				e_wst_done <= 1'b1;
				e_st       <= E_IDLE;
			end
		end

		//==============================================================
		// maintenance at WB
		//==============================================================
		E_M_START: begin
			mt_fault <= 1'b0;
			// perf (diag): CINV/CPUSH of the whole data cache (CINVA/CPUSHA
			// DC or BC), not PFLUSH, which the Mac OS never issues
			pe_mmu[1] <= (mt_op == MT_CINV || mt_op == MT_CPUSH) &&
			             mt_scope == 2'd3 && mt_caches[0];
			case (mt_op)
				MT_PFLUSH, MT_PTEST: begin
					// both ATCs; by page, or all (N: spare global entries).
					// PTEST first discards the page's entry in both ATCs.
					atc_fng       <= (mt_op == MT_PFLUSH) && mt_ng;
					iatc_flush_ng <= (mt_op == MT_PFLUSH) && mt_ng;
					if (mt_op == MT_PFLUSH && mt_scope == 2'd3) begin
						atc_fall       <= 1'b1;
						iatc_flush_all <= 1'b1;
						e_st <= E_M_DONE;
					end
					else begin
						steal  <= 1'b1;
						st_la  <= mt_addr;
						st_fc2 <= mt_fc[2];
						iatc_flush_la  <= mt_addr;
						iatc_flush_fc2 <= mt_fc[2];
						e_st <= E_M_PG;
					end
				end
				default: begin
					// CINV / CPUSH
					if (!mt_caches[0]) e_st <= E_M_IC;
					else if (mt_op == MT_CINV && mt_scope == 2'd3) begin
						clr_i <= '0;
						e_st  <= E_M_CLR;
					end
					else begin
						// scan one set (line), or every set (page, all)
						ms_i <= (mt_scope == 2'd1) ? {mt_addr[CSH:4], 2'b00} : '0;
						e_st <= E_M_SCAN;
					end
				end
			endcase
		end
		E_M_CLR: begin
			// every line invalid, a set a cycle (CINVA; and after reset)
			vp_set = clr_i; vp_wm = 4'hF;
			vp_lwe = 1'b1; vp_lv = 1'b0;
			clr_i <= clr_i + 1'd1;
			if (&clr_i) begin
				clr_rst <= 1'b0;
				e_st    <= clr_rst ? E_IDLE : E_M_IC;
			end
		end
		E_M_PG: begin
			// the stolen ATC read of the page is valid now: flush it.  The
			// flush pulse compares the lookup port in the NEXT cycle, so the
			// port stays stolen (E_M_DONE / the walk's end release it)
			atc_fpage       <= 1'b1;
			iatc_flush_page <= 1'b1;
			if (mt_op == MT_PTEST) begin
				// a transparent translation answers without a search
				logic t0, t1, it0, it1, hitt, wpt, isp;
				isp = (mt_fc[1:0] == 2'b10);
				t0  = ttr_hit(dtt0, mt_addr, mt_fc[2]);
				t1  = ttr_hit(dtt1, mt_addr, mt_fc[2]);
				it0 = ttr_hit(itt0, mt_addr, mt_fc[2]);
				it1 = ttr_hit(itt1, mt_addr, mt_fc[2]);
				hitt = isp ? (it0 || it1) : (t0 || t1);
				wpt  = isp ? (it0 ? itt0[2] : itt1[2]) : (t0 ? dtt0[2] : dtt1[2]);
				if (hitt) begin
					mt_mmusr <= (mt_wr && wpt) ? 32'h0000_0800 : 32'h0000_0003;
					e_st <= E_M_DONE;
				end
				else begin
					tw_va <= mt_addr; tw_s <= mt_fc[2]; tw_wr <= mt_wr;
					tw_pt <= 1'b1; tw_i <= isp;
					tw_upd <= 1'b0;              // (the page's entry was just discarded)
					e_ret <= E_M_DONE;
					e_st  <= E_TW_START;
				end
			end
			else e_st <= E_M_DONE;
		end
		E_M_SCAN: begin
			tset_b <= ms_i[CSB+1:2];
			steal  <= 1'b1;
			st_set <= ms_i[CSB+1:2];
			sc_set <= ms_i[CSB+1:2];
			e_st   <= E_M_SCANW;
		end
		E_M_SCANW: begin
			// (a write this cycle reaches the copy at the write port)
			sc_lv <= lve_q;
			sc_ld <= ld_q;                 // (ld_ra: sc_set)
			// FAST_CPUSH: dq_w is the way E_M_SCAN2 looks at
			if (FAST_CPUSH) f_way <= ms_i[1:0];
			e_st <= E_M_SCAN2;
		end
		E_M_SCAN2: begin
			logic [CSB-1:0] s; logic [1:0] w; logic m;
			s = ms_i[CSB+1:2]; w = ms_i[1:0];
			m = sc_lv[w] && ((mt_scope == 2'd3) ||
			                 (mt_scope == 2'd1 && tq_b[w] == mt_addr[31:CSH+1]) ||
			                 (mt_scope == 2'd2 && (tc_p ? tq_b[w][CTW-1:12-CSH] == mt_addr[31:13]
			                                            : tq_b[w][CTW-1:11-CSH] == mt_addr[31:12])));
			if (m && mt_op == MT_CPUSH && sc_ld[w] && FAST_CPUSH) begin
				// push it from here: the set's data (dq_w, f_way == w) and
				// tags (tq_b) are read since E_M_SCAN, as E_PUSHV_W reads
				// them after E_PUSHV; invalidated as there
				est_t nxt;
				pe_mmu[3] <= 1'b1;
				f_set    <= s;
				pv_lock  <= 1'b0;
				pv_for   <= 2'd2;
				vp_set = s; vp_wm[w] = 1'b1;
				vp_lwe = 1'b1; vp_lv = 1'b0; vp_dwe = 1'b1; vp_dv = 1'b0;
				// then where the scan goes next (the steal keeps the set
				// read through the push)
				if ((mt_scope == 2'd1 && w == 2'd3) || &ms_i) nxt = E_M_IC;
				else begin
					ms_i  <= ms_i + 1'd1;
					f_way <= w + 2'd1;
					nxt   = (w == 2'd3) ? E_M_SCAN : E_M_SCAN2;
				end
				if (!bo_cancel && !e_exw) begin
					// E_PUSHV_B's and E_BUS's work here too, as FAST_PUSH
					// does from E_IDLE (the snooper finds the line in the
					// cache this clock, in the queued push from the next)
					bo.line  <= 1'b1; bo.rd <= 1'b0; bo.tt <= TT_NORMAL; bo.tm <= TM_PUSH;
					bo.upa   <= 2'd0; bo.ci <= 1'b0; bo.lock <= 1'b0; bo.locke <= 1'b0;
					bo.ack   <= 2'd0; bo.tln <= w;
					bo_pa    <= {tq_b[w], s, 4'd0};
					bo_left  <= 3'd4;
					bo_line  <= dq_w;
					bo_err   <= 1'b0;
					bo_got   <= 4'd0;
					bo_tci   <= 1'b0;
					bo_avec  <= 1'b0;
					bo_rd    <= '0;
					bo_ingnt <= 1'b0;
					e_ret    <= nxt;
					e_sret   <= nxt;
					e_breq   <= 1'b1;
					e_st     <= E_BUS_W;
				end
				else begin
					pv_v     <= 1'b1;
					pv_line  <= dq_w;
					pv_lpa   <= {tq_b[w], s};
					pv_dirty <= 1'b1;
					pv_tln   <= w;
					e_sret   <= nxt;
					e_st     <= E_PUSHV_B;
				end
			end
			else if (m && mt_op == MT_CPUSH && sc_ld[w]) begin
				// push (it is invalidated with the push)
				pe_mmu[3] <= 1'b1;
				f_set   <= s;
				f_way   <= w;
				pv_lock <= 1'b0;
				pv_for  <= 2'd2;
				e_sret  <= E_M_SCAN;         // reread the set's tags after
				e_st    <= E_PUSHV;
			end
			else begin
				if (m) begin
					vp_set = s; vp_wm[w] = 1'b1;
					vp_lwe = 1'b1; vp_lv = 1'b0; vp_dwe = 1'b1; vp_dv = 1'b0;
				end
				if ((mt_scope == 2'd1 && w == 2'd3) || &ms_i) e_st <= E_M_IC;
				else begin
					ms_i <= ms_i + 1'd1;
					if (FAST_CPUSH) f_way <= w + 2'd1;
					e_st <= (w == 2'd3) ? E_M_SCAN : E_M_SCAN2;
				end
			end
		end
		E_M_IC: begin
			// the instruction cache part of CINV/CPUSH
			steal <= 1'b0;
			if (mt_caches[1]) begin
				ic_inv       <= 1'b1;
				ic_inv_scope <= mt_scope;
				ic_inv_pa    <= mt_addr;
				if (ic_inv_done) begin
					pe_mmu[2] <= 1'b1;
					ic_inv <= 1'b0;
					e_st   <= E_M_DONE;
				end
			end
			else e_st <= E_M_DONE;
		end
		E_M_DONE: begin
			mt_done <= 1'b1;
			steal   <= 1'b0;
			e_st    <= E_IDLE;
			// a push of CPUSH's ended in TEA: an access error (7.6.1)
			if (pbe_r && pv_for == 2'd2) begin
				mt_fault <= 1'b1;
				mt_fssw  <= SSW_PUSH;
				mt_faddr <= pbe_a;
				pbe_r    <= 1'b0;
			end
		end

		//==============================================================
		// sub-step: line fill of (f_set, f_way) with tag f_tag, critical
		// long word first.  The victim goes to the push buffer if dirty
		// and is pushed after the fill (4.6.2).  Returns to e_sret.
		//==============================================================
		E_FILL: begin
			if (store_holds(f_set, f_way, m3, m4))
				f_way <= f_way + 2'd1;      // that line belongs to a store
			else begin
				steal  <= 1'b1;
				st_set <= f_set;
				tset_b <= f_set;
				e_st   <= E_FILLW;
			end
		end
		E_FILLW: e_st <= E_FILL_W;
		E_FILL_W: begin
			// synthesis translate_off
			if (pv_v) begin $display("FAIL: dmu: a fill with the push buffer full"); $finish; end
			// synthesis translate_on
			if (lve_q[f_way] && ld_q[f_way]) begin     // (ld_ra, lv_ra: f_set)
				pv_v     <= 1'b1;
				pv_line  <= dq_w;
				pv_lpa   <= {tq_b[f_way], f_set};
				pv_dirty <= 1'b1;
				pv_tln   <= f_way;
				pv_lock  <= 1'b0;
				pv_for   <= 2'd0;
			end
			vp_set = f_set; vp_wm[f_way] = 1'b1;
			vp_lwe = 1'b1; vp_lv = 1'b0; vp_dwe = 1'b1; vp_dv = 1'b0;
			bo.line <= 1'b1; bo.rd <= 1'b1; bo.tt <= TT_NORMAL;
			bo.tm <= m2.r.smode ? TM_SDATA : TM_UDATA;
			bo.upa <= e_x.upa; bo.ci <= 1'b0; bo.lock <= 1'b0; bo.locke <= 1'b0;
			bo.ack <= 2'd0; bo.tln <= f_way;
			bo_pa   <= {f_tag, f_set, e_va[3:2], 2'b00};
			bo_left <= 3'd4;
			e_ret   <= E_FILL_INS;
			e_st    <= E_BUS;
		end
		E_FILL_INS: if (fv == 2'd0) begin   // (the victim's steps done)
			if (!bo_err && !bo_tci) begin
				dw      <= 1'b1;
				dw_set  <= f_set;
				dw_way  <= f_way;
				dw_be   <= 16'hFFFF;
				dw_src  <= 2'd1;
				tw_b    <= 1'b1;
				tset_b  <= f_set;
				tway_b  <= f_way;
				twd_b   <= f_tag;
				vp_set = f_set; vp_wm[f_way] = 1'b1;
				vp_lwe = 1'b1; vp_lv = 1'b1; vp_dwe = 1'b1;
				vp_dv = e_early && e_est && e_estd;   // (EARLY_ST: its store merged)
				rrc <= rrc + 2'd1;
			end
			else if (pv_v) begin
				// failed or inhibited fill: the dirty victim is restored
				dw      <= 1'b1;
				dw_set  <= f_set;
				dw_way  <= f_way;
				dw_be   <= 16'hFFFF;
				dw_src  <= 2'd2;
				vp_set = f_set; vp_wm[f_way] = 1'b1;
				vp_lwe = 1'b1; vp_lv = 1'b1; vp_dwe = 1'b1; vp_dv = pv_dirty;
				pv_v <= 1'b0;
			end
			if (e_early) begin
				// EARLY_LD: the load was answered at its beat; a later beat's
				// bus error (no exception: what it needed arrived, MC68040UM
				// 7.6.1) or TCI leaves the line unallocated, as above
				e_early <= 1'b0; e_ig <= 2'd1;
				e_est   <= 1'b0;
				lb_post <= !bo_err && !bo_tci && !e_est;
				e_st    <= E_IDLE;
				// synthesis translate_off
				// (EARLY_ST: a store answered at its first beat is lost with
				// a line that is not installed; RAM never ends a fill so)
				if (e_est && (bo_err || bo_tci)) begin
					$display("FAIL: DMU: an early store's fill failed or was inhibited");
					sim_kchk <= 1'b1;
				end
				// synthesis translate_on
			end
			else if (bo_err && fill_late_ok) begin
				// a later beat of the line failed, but what the access needs
				// arrived (MC68040UM 7.6.1, 4.6.1): no exception, the line not
				// allocated; a load takes its operand from what was read, a
				// store goes to memory (as for TCI)
				e_fromline <= (m2.r.mem != M_ST);
				e_x.cm     <= 2'b11;
				e_st       <= (m2.r.mem != M_ST) ? E_S_ACT : E_S_NEXT;
			end
			else if (bo_err) begin
				// the operand's long word did not arrive: an access fault
				e_flt   <= 1'b1;
				e_faddr <= m2.r.a;
				e_fssw  <= mk_ssw(1'b0, 1'b0, m2.r.mem == M_LD, m2.r.msz, m2.r.fc);
				e_st    <= E_S_DONE;
			end
			else if (bo_tci) begin
				// not cachable after all: the operand from the line read,
				// a store of this page writes through
				e_fromline <= (m2.r.mem != M_ST);
				e_x.cm     <= 2'b11;
				e_st       <= (m2.r.mem != M_ST) ? E_S_ACT : E_S_NEXT;
			end
			// (A dirty victim waits in the push buffer while the access the
			// fill was for completes, and is pushed from E_IDLE before the
			// engine takes anything else: MC68040UM 4.6.2 has the push after
			// the line read, and the access does not wait for it.  Before,
			// the push came first, took bo_line, and the access looked its
			// own line up again: about 20 clocks after the fill with ideal
			// memory.  Not for a split access, whose second part may fill
			// and need the push buffer itself.)
			else if ((m2.r.mem == M_LD || (m2.r.mem == M_RMW && !m2.r.lock && !m2.split)) &&
			         e_sret == E_S_XL && !(pv_v && m2.split)) begin
				// a load's own fill: its operand from the line just read
				// (still in bo_line), not a second lookup of that line.  An
				// unlocked read-modify-write the same: its read is a load's,
				// and its write in WB finds the way just installed.
				e_fillhit <= 1'b1;
				if (m2.r.mem == M_RMW) begin
					e_x.hit <= 1'b1;
					e_x.way <= f_way;
				end
				e_st      <= E_S_ACT;
			end
			else if (pv_v && !(FAST_STMISS && m2.r.mem == M_ST && e_sret == E_S_XL && !m2.split))
				e_st <= E_PUSHV_B;
			else if (FAST_STMISS && m2.r.mem == M_ST && e_sret == E_S_XL) begin
				// a store's own fill: the part is a hit in the way just
				// installed, which is all the second lookup would say
				e_x.hit <= 1'b1;
				e_x.way <= f_way;
				e_st    <= E_S_NEXT;
			end
			else e_st <= e_sret;
		end

		//==============================================================
		// sub-step: push (f_set, f_way) if dirty and invalidate it
		// (E_PUSHV), or push the buffered victim (E_PUSHV_B).  Returns
		// to e_sret.
		//==============================================================
		E_PUSHV: begin
			steal  <= 1'b1;
			st_set <= f_set;
			tset_b <= f_set;
			e_st   <= E_PUSHVW;
		end
		E_PUSHVW: e_st <= E_PUSHV_W;
		E_PUSHV_W: begin
			if (lve_q[f_way] && ld_q[f_way]) begin     // (ld_ra, lv_ra: f_set)
				pv_v     <= 1'b1;
				pv_line  <= dq_w;
				pv_lpa   <= {tq_b[f_way], f_set};
				pv_dirty <= 1'b1;
				pv_tln   <= f_way;
				e_st     <= E_PUSHV_B;
			end
			else e_st <= e_sret;
			vp_set = f_set; vp_wm[f_way] = 1'b1;
			vp_lwe = 1'b1; vp_lv = 1'b0; vp_dwe = 1'b1; vp_dv = 1'b0;
		end
		E_PUSHV_B: begin
			// (LOCK on a push inside a locked sequence, 4.6.2)
			bo.line <= 1'b1; bo.rd <= 1'b0; bo.tt <= TT_NORMAL; bo.tm <= TM_PUSH;
			bo.upa <= 2'd0; bo.ci <= 1'b0; bo.lock <= pv_lock; bo.locke <= 1'b0;
			bo.ack <= 2'd0; bo.tln <= pv_tln;
			bo_pa   <= {pv_lpa, 4'd0};
			bo_left <= 3'd4;
			bo_line <= pv_line;
			pv_v    <= 1'b0;
			e_ret   <= e_sret;
			e_st    <= E_BUS;
		end

		//==============================================================
		// sub-step: bus operation (pieces / line / IACK); returns to e_ret
		//==============================================================
		E_BUS: begin
			bo_err <= 1'b0;
			bo_got <= 4'd0;
			bo_tci <= 1'b0;
			bo_avec <= 1'b0;
			bo_rd  <= '0;
			bo_ingnt <= 1'b0;
			if (bo_cancel) begin
				// a snoop invalidated the line this push carries
				bo_cancel <= 1'b0;
				e_st      <= e_ret;
			end
			else begin
				if (e_exw) begin
					// a job set up in EX: the store is in WB now (else
					// dropped below), its data with it
					bo_wd <= bo_wdx;
					e_acc <= bo_wdx;
					e_exw <= 1'b0;
					if (exw_ok && e_x.ok && !e_x.flt && e_x.pa[31:21] == 11'b1111_1001_000)
						pe_vram[5:4] <= 2'b01;
				end
				e_breq <= 1'b1;
				e_st   <= E_BUS_W;
			end
		end
		E_BUS_W: begin
			// LB_LD: a load in DC2 of the line still being filled after its
			// first load's early answer is answered from the beats already
			// in the line buffer (bo_line, bo_got).  Not with a store older
			// than it in EX or WB (those wait for the engine and are not in
			// the buffer), a fill that has met an error or TCI so far, a
			// victim still to push, or a snoop in progress.
			if (LB_LD && e_early && lb_ok && fv == 2'd0 && !bo_err && !bo_tci && !sn_frz &&
			    m2.r.v && m2.r.mem == M_LD && m2.r.msz != SZ_Q && !m2.split && !m2_ph2 &&
			    !e_job && !e_dc2_done && !kill_now &&
			    m2.r.fc == lb_fc && m2.r.ack == 2'd0 && !m2.r.lock && !m2.r.pastc &&
			    m2.r.smode == lb_s && m2.r.a[31:4] == lb_va &&
			    !(m3.r.v && m3.r.mem != M_LD) && !(m4.r.v && m4.r.mem != M_LD) &&
			    ((lb_need & ~(bo_got | lb_beat)) == 4'd0)) begin
				logic [127:0] ln;
				ln = bo_line;
				if (lb_beat != 4'd0) ln[127 - 32*b_rbeat -: 32] = b_rdata;
				e_ldata    <= take(ln, m2.r.a[3:0], nbytes(m2.r.msz));
				e_flt      <= 1'b0;
				e_dc2_done <= 1'b1;
			end
			if (bo_cancel && !b_gnt && !bo_ingnt) begin
				// not on the bus yet (the snooped master has it): dropped
				bo_cancel <= 1'b0;
				e_breq    <= 1'b0;
				e_st      <= e_ret;
			end
			else if (b_gnt) begin
				e_breq <= 1'b0;
				bo_pn  <= bo_np;
				bo_ingnt <= 1'b1;
			end
			// (granted, then retried with the bus given up: the BIU drops
			// it on bi_drop and reports it done)
			if ((b_err || b_done) && bo_ingnt) begin
				bo_ingnt  <= 1'b0;
				bo_cancel <= 1'b0;
			end
			if (b_rvalid) begin
				if (bo.line) begin
					// (EARLY_ST: not over the bytes its store merged)
					for (int j = 0; j < 4; j++)
						if (!(e_est && bo_sm[4*(3 - b_rbeat) + j]))
							bo_line[32*(3 - b_rbeat) + 8*j +: 8] <= b_rdata[8*j +: 8];
					bo_got[b_rbeat] <= 1'b1;
					if (b_rbeat == bo_pa[3:2]) bo_tci <= b_rtci;
				end
				// EARLY_LD: the beat that completes a load's bytes answers it
				// (its own fill, not split, cachable so far, the victim's steps
				// done); the line itself is installed at the last beat
				if (ea_now) begin
					logic [127:0] ln;
					logic  [31:0] op;
					xres_t        xf;
					ln = bo_line;
					ln[127 - 32*b_rbeat -: 32] = b_rdata;
					op = (e_acc << (8 * e_n)) | take(ln, e_va[3:0], e_n);
					xf = e_x;
					xf.hit = 1'b1;
					xf.way = f_way;
					e_acc      <= op;
					e_ldata    <= op;
					e_x        <= xf;
					// (FAST_ANS: DC2 may have moved on with it in this clock;
					// then the answer is spent and the lookup goes with it)
					if (ans_now && adv_dc2) m3.x <= xf;
					else                    m2.x <= xf;
					e_job      <= 1'b0;
					e_dc2_done <= !(ans_now && adv_dc2);
					e_early    <= 1'b1;
					lb_va      <= e_va[31:4];
					lb_s       <= m2.r.smode;
					lb_fc      <= m2.r.fc;
					lb_ok      <= (fc_tt(m2.r.fc) == TT_NORMAL) && (m2.r.ack == 2'd0) && !m2.r.lock && !m2.r.pastc;
					// EARLY_RMW: its write comes from WB, as an early
					// store's does (EARLY_ST below): no load from the buffer
					if (m2.r.mem == M_RMW) begin
						e_est  <= 1'b1;
						e_estd <= 1'b0;
						bo_sm  <= 16'd0;
						lb_ok  <= 1'b0;
					end
					// the victim has been read (fv done, or before the bus on
					// E_FILL's path): the engine gives the cache's read ports
					// back, so DC1 is not held for the rest of the line
					steal      <= 1'b0;
				end
				else begin
					bo_rd   <= (bo_rd << (8 * bo_pn)) | grab(b_rdata, bo_pn, bo_pa[1:0]);
					bo_avec <= b_ravec;
				end
				// EARLY_ST: a store's own fill answers it at its first beat,
				// a hit in the way being filled; WB merges its bytes (wb_lbm)
				// and the line is installed at the last beat, as a load's.
				// No load is answered from the buffer (lb_ok): it would not
				// have the store's bytes until WB.
				if (est_now) begin
					xres_t xf;
					xf = e_x;
					xf.hit = 1'b1;
					xf.way = f_way;
					e_x        <= xf;
					// (FAST_ANS: DC2 may have moved on with it in this clock)
					if (est_ans && adv_dc2) m3.x <= xf;
					else                    m2.x <= xf;
					e_ldata    <= e_acc;
					e_job      <= 1'b0;
					e_dc2_done <= !(est_ans && adv_dc2);
					e_early    <= 1'b1;
					e_est      <= 1'b1;
					e_estd     <= 1'b0;
					bo_sm      <= 16'd0;
					lb_ok      <= 1'b0;
					steal      <= 1'b0;
				end
			end
			// EARLY_ST: the store in WB, its bytes into the line buffer (after
			// the beat above: its bytes win in a clock that has both)
			if (wb_lbm) begin
				for (int j = 0; j < 16; j++)
					if (wbf_be[j]) bo_line[8*j +: 8] <= wbf_word[8*(j % 4) +: 8];
				bo_sm      <= bo_sm | wbf_be;
				e_estd     <= 1'b1;
				st_rdy_r   <= !adv_wb;
				st_fault_r <= 1'b0;
				e_wst_done <= !adv_wb;
			end
			if (b_err && bo_ingnt) begin
				// a push that ends in TEA: recorded for the access error the
				// job it served takes (7.6.1); the line is gone.  A walk's
				// (a descriptor line pushed before its update) fails the
				// search as a bus error.
				if (bo.line && !bo.rd && bo.tm == TM_PUSH) begin
					if (pv_for == 2'd3) begin tw_fail <= 1'b1; tw_berr <= 1'b1; end
					else begin pbe_r <= 1'b1; pbe_a <= bo_pa; end
				end
				else bo_err <= 1'b1;
				e_st   <= e_ret;
			end
			else if (b_done && bo_ingnt) begin
				if (bo.line && bo.rd && e_ret == E_S_BUSD && !e_kill &&
				    m2.r.msz == SZ_Q && !(pbe_r && pv_for == 2'd0)) begin
					// a MOVE16 source line read from the bus answers DC2
					// at its last beat's TA (that beat comes with done),
					// like the single read below: what E_S_BUSD, E_S_NEXT
					// and E_S_DONE would do, 3 clocks sooner
					logic [127:0] ln;
					ln = bo_line;
					if (b_rvalid) ln[127 - 32*b_rbeat -: 32] = b_rdata;
					mv_line    <= ln;
					m2.x       <= e_x;
					e_job      <= 1'b0;
					e_dc2_done <= !e_kill;
					steal      <= 1'b0;
					e_st       <= E_IDLE;
				end
				else if (e_early && fv == 2'd0 && !bo_err && !bo_tci &&
				         !(b_rvalid && b_rbeat == bo_pa[3:2] && b_rtci)) begin
					// EARLY_LD: the line of a load answered at its beat is
					// installed at the last beat's TA, as below (no answer:
					// DC2 holds another access by now), and the engine is idle
					dw      <= 1'b1;
					dw_set  <= f_set;
					dw_way  <= f_way;
					dw_be   <= 16'hFFFF;
					dw_src  <= 2'd1;
					tw_b    <= 1'b1;
					tset_b  <= f_set;
					tway_b  <= f_way;
					twd_b   <= f_tag;
					// (EARLY_ST: dirty with its store's bytes, merged before
					// or in this clock; else the store writes it from WB)
					vp_set = f_set; vp_wm[f_way] = 1'b1;
					vp_lwe = 1'b1; vp_lv = 1'b1; vp_dwe = 1'b1;
					vp_dv = e_est && (e_estd || wb_lbm);
					rrc     <= rrc + 2'd1;
					e_early <= 1'b0; e_ig <= 2'd1;
					e_est   <= 1'b0;
					lb_post <= !e_est;
					steal   <= 1'b0;
					e_st    <= E_IDLE;
				end
				else if (bo.line && bo.rd && e_ret == E_FILL_INS && !e_kill && !e_early &&
				         (m2.r.mem == M_LD || (FAST_RMW && m2.r.mem == M_RMW && !m2.r.lock)) &&
				         e_sret == E_S_XL && !m2.split &&
				         fv == 2'd0 && !bo_err && !bo_tci &&
				         !(b_rvalid && b_rbeat == bo_pa[3:2] && b_rtci) &&
				         !(pbe_r && pv_for == 2'd0)) begin
					// a load's own fill with no dirty victim installs the
					// line and answers DC2 at its last beat's TA, the
					// operand from the line just read: what E_FILL_INS,
					// E_S_ACT (e_fillhit), E_S_NEXT and E_S_DONE would do,
					// 4 clocks sooner.  The install (dw from bo_line, which
					// takes this beat now) lands as the engine goes idle;
					// DC1's stale check on dw covers a lookup of that set.
					logic [127:0] ln;
					logic  [31:0] op;
					xres_t        xf;
					ln = bo_line;
					if (b_rvalid) ln[127 - 32*b_rbeat -: 32] = b_rdata;
					op = (e_acc << (8 * e_n)) | take(ln, e_va[3:0], e_n);
					xf = e_x;
					xf.hit = 1'b1;
					xf.way = f_way;
					dw      <= 1'b1;
					dw_set  <= f_set;
					dw_way  <= f_way;
					dw_be   <= 16'hFFFF;
					dw_src  <= 2'd1;
					tw_b    <= 1'b1;
					tset_b  <= f_set;
					tway_b  <= f_way;
					twd_b   <= f_tag;
					vp_set = f_set; vp_wm[f_way] = 1'b1;
					vp_lwe = 1'b1; vp_lv = 1'b1; vp_dwe = 1'b1; vp_dv = 1'b0;
					rrc        <= rrc + 2'd1;
					e_acc      <= op;
					e_ldata    <= op;
					e_x        <= xf;
					m2.x       <= xf;
					e_job      <= 1'b0;
					e_dc2_done <= 1'b1;
					steal      <= 1'b0;
					e_st       <= E_IDLE;
					// synthesis translate_off
					if (!m2.r.v) begin
						$display("FAIL: DMU: a discarded job completed without its kill mark");
						sim_kchk <= 1'b1;
					end
					// synthesis translate_on
				end
				else if (FAST_STDONE && FAST_STMISS && bo.line && bo.rd && e_ret == E_FILL_INS && !e_kill &&
				         !e_early && m2.r.mem == M_ST && e_sret == E_S_XL && !m2.split &&
				         fv == 2'd0 && !bo_err && !bo_tci &&
				         !(b_rvalid && b_rbeat == bo_pa[3:2] && b_rtci) &&
				         !(pbe_r && pv_for == 2'd0)) begin
					// a store's own fill: the line installed and DC2 answered at
					// the last beat's TA, the store a hit in the way just
					// installed (what E_FILL_INS, E_S_NEXT and E_S_DONE would
					// do, 3 clocks sooner).  The install lands as the engine
					// goes idle, before the store reaches WB; a dirty victim
					// waits in the push buffer for E_IDLE, as before.
					xres_t xf;
					xf = e_x;
					xf.hit = 1'b1;
					xf.way = f_way;
					dw      <= 1'b1;
					dw_set  <= f_set;
					dw_way  <= f_way;
					dw_be   <= 16'hFFFF;
					dw_src  <= 2'd1;
					tw_b    <= 1'b1;
					tset_b  <= f_set;
					tway_b  <= f_way;
					twd_b   <= f_tag;
					vp_set = f_set; vp_wm[f_way] = 1'b1;
					vp_lwe = 1'b1; vp_lv = 1'b1; vp_dwe = 1'b1; vp_dv = 1'b0;
					rrc        <= rrc + 2'd1;
					e_x        <= xf;
					m2.x       <= xf;
					e_ldata    <= e_acc;
					e_job      <= 1'b0;
					e_dc2_done <= 1'b1;
					steal      <= 1'b0;
					e_st       <= E_IDLE;
					// synthesis translate_off
					if (!m2.r.v) begin
						$display("FAIL: DMU: a discarded job completed without its kill mark");
						sim_kchk <= 1'b1;
					end
					// synthesis translate_on
				end
				else if (FAST_BUS && bo.line && !bo.rd && e_ret == E_W_DONE && e_wq &&
				         !(pbe_r && pv_for == 2'd1)) begin
					// a MOVE16 store's line write, without error: what
					// E_W_DONE would do, a clock sooner (an early store
					// keeps its outcome for WB instead)
					if (e_pre) begin
						e_pre    <= 1'b0;
						pre_done <= 1'b1;
						pre_err  <= 1'b0;
					end
					else begin
						st_rdy_r   <= 1'b1;
						st_fault_r <= 1'b0;
						e_wst_done <= 1'b1;
					end
					e_st <= E_IDLE;
				end
				else if (bo.line || bo.ack != 2'd0) e_st <= e_ret;
				else begin
					if (!bo.rd) bo_wd <= bo_wd << (8 * bo_pn);
					bo_pa   <= bo_pa + {29'd0, bo_pn};
					bo_left <= bo_left - bo_pn;
					if (bo_left == bo_pn && bo.rd && e_ret == E_S_BUSD && !e_kill &&
					    m2.r.ack == 2'd0 && m2.r.msz != SZ_Q && !m2.split &&
					    !(pbe_r && pv_for == 2'd0)) begin
						// a plain single-part read (the uncached VRAM and
						// device case) answers DC2 at its last piece's TA
						// (the data comes with done) instead of through
						// E_S_BUSD, E_S_NEXT and E_S_DONE: 3 clocks less a
						// load.  A push's TEA (pbe_r) still takes E_S_DONE.
						logic [31:0] rd_fin;
						rd_fin = (bo_rd << (8 * bo_pn)) |
						         grab(b_rdata, bo_pn, bo_pa[1:0]);
						bo_rd      <= rd_fin;
						e_acc      <= (e_acc << (8 * e_n)) | rd_fin;
						e_ldata    <= (e_acc << (8 * e_n)) | rd_fin;
						m2.x       <= e_x;
						e_job      <= 1'b0;
						e_dc2_done <= !e_kill;
						steal      <= 1'b0;
						e_st       <= E_IDLE;
						// synthesis translate_off
						if (!e_kill && !m2.r.v) begin
							$display("FAIL: DMU: a discarded job completed without its kill mark");
							sim_kchk <= 1'b1;
						end
						if (!b_rvalid) begin
							$display("FAIL: DMU: a read piece done without its data");
							sim_kchk <= 1'b1;
						end
						// synthesis translate_on
					end
					else if (FAST_BUS && bo_left == bo_pn && !bo.rd &&
					         e_ret == E_W_DONE && !m4.split &&
					         !(pbe_r && pv_for == 2'd1)) begin
						// a store's last piece, without error: what
						// E_W_DONE would do, a clock sooner (a split
						// store, or a push's TEA, still goes there)
						st_rdy_r   <= 1'b1;
						st_fault_r <= 1'b0;
						e_wst_done <= 1'b1;
						e_st       <= E_IDLE;
					end
					else if (bo_left == bo_pn) e_st <= e_ret;
					else e_breq <= 1'b1;
				end
			end
		end

		//==============================================================
		// table walk (MC68040UM 3.2); the entry goes into the ATC that
		// tw_i selects; returns to e_ret
		//==============================================================
		E_TW_START: begin
			pe_mmu[0] <= 1'b1;
			tw_lvl  <= TW_ROOT;
			tw_wp   <= 1'b0;
			tw_fail <= 1'b0;
			tw_berr <= 1'b0;
			tw_lkrd <= 1'b0;
			tw_da   <= {(tw_s ? srp[31:9] : urp[31:9]), 9'd0} + {23'd0, tw_ri, 2'b00};
			e_st    <= E_TW_DESC;
		end
		E_TW_DESC: begin
			// descriptor read: from the data cache if the line is there
			// (cachable write-through, no allocate, 3.2.5), else from the bus
			steal  <= 1'b1;
			st_set <= tw_da[CSH:4];
			tset_b <= tw_da[CSH:4];
			e_st   <= E_TW_DESCW;
		end
		// (the set's tags arrive a cycle after tset_b, port B's address,
		// and the compare registers a cycle after that: an earlier compare
		// laid the walk's new valid bits over the previous set's tags)
		E_TW_DESCW:  e_st <= E_TW_DESCW2;
		E_TW_DESCW2: e_st <= E_TW_DLK;
		E_TW_DLK: begin
			if (!tw_hvq) ;                    // (a snoop had the set: the compare registers now)
			else if (tw_hhq && dc_en) begin
				tw_d <= take(dq_w, tw_da[3:0], 3'd4);
				e_st <= E_TW_EVAL;
			end
			else begin
				bo.line <= 1'b0; bo.rd <= 1'b1; bo.tt <= TT_NORMAL;
				bo.tm   <= tw_i ? TM_TBL_CODE : TM_TBL_DATA;
				bo.upa  <= 2'd0; bo.ci <= 1'b0; bo.lock <= 1'b0; bo.locke <= 1'b0;
				bo.ack  <= 2'd0; bo.tln <= 2'd0;
				bo_pa   <= tw_da;
				bo_left <= 3'd4;
				e_wret  <= e_ret;
				e_ret   <= E_TW_DBUS;
				e_st    <= E_BUS;
			end
		end
		E_TW_DBUS: begin
			e_ret <= e_wret;
			if (bo_err) begin
				tw_fail <= 1'b1;
				tw_berr <= 1'b1;
				e_st    <= E_TW_DONE;
			end
			else begin
				tw_d <= bo_rd;
				e_st <= E_TW_EVAL;
			end
		end
		E_TW_EVAL: begin
			case (tw_lvl)
				TW_ROOT, TW_PTR: begin
					if (!tw_d[1]) begin
						tw_fail <= 1'b1;           // invalid table descriptor
						e_st    <= E_TW_DONE;
					end
					else begin
						tw_wp <= tw_wp | tw_d[2];
						if (!tw_d[3]) e_st <= E_TW_UPD;   // set U
						else begin
							if (tw_lvl == TW_ROOT) begin
								tw_lvl <= TW_PTR;
								tw_da  <= {tw_d[31:9], 9'd0} + {23'd0, tw_pi, 2'b00};
							end
							else begin
								tw_lvl <= TW_PAGE;
								tw_da  <= (tc_p ? {tw_d[31:7], 7'd0} : {tw_d[31:8], 8'd0}) +
								          {24'd0, tw_gi, 2'b00};
							end
							e_st <= E_TW_DESC;
						end
					end
				end
				default: begin
					// page descriptor (or the one an indirect points to)
					if (tw_d[1:0] == 2'b00 || (tw_lvl == TW_IND && tw_d[1:0] == 2'b10)) begin
						tw_fail <= 1'b1;
						e_st    <= E_TW_DONE;
					end
					else if (tw_d[1:0] == 2'b10) begin
						tw_lvl <= TW_IND;
						tw_da  <= {tw_d[31:2], 2'b00};
						e_st   <= E_TW_DESC;
					end
					else begin
						logic wp, sv, setm;
						wp   = tw_wp | tw_d[2];
						sv   = tw_d[7] && !tw_s;
						// PTESTW: a probe sets M only if the write is permitted
						setm = tw_wr && !wp && !sv && !tw_d[4];
						tw_pd <= tw_d;
						tw_wp <= wp;
						if (!tw_d[3] || setm) e_st <= E_TW_UPD;
						else e_st <= E_TW_DONE;
					end
				end
			endcase
		end
		E_TW_UPD: begin
			// descriptor update, MC68040UM table 3-1: with U clear a locked
			// read-modify-write sets U (the descriptor read again with LOCK,
			// E_TW_LKW, and written back with LOCK and LOCKE), except a
			// permitted write to a clean page (U and M clear), which is a
			// plain write of U and M; U set and M to set: a plain write.
			// The update is noncachable (3.2.5): a cached copy of the
			// descriptor's line is pushed if dirty (with LOCK for a locked
			// update, 4.6.2) and invalidated first.
			logic page, sv, setm, needu, lk, h;
			logic [1:0] w;
			logic [31:0] nd;
			est_t caller;
			page  = (tw_lvl == TW_PAGE || tw_lvl == TW_IND);
			sv    = page && tw_d[7] && !tw_s;
			setm  = page && tw_wr && !tw_wp && !sv && !tw_d[4];
			needu = !tw_d[3];
			lk    = needu && !setm;
			nd    = tw_d | 32'h8 | (setm ? 32'h10 : 32'h0);
			// (back from the push: e_ret is this state, the caller in e_wret)
			caller = (e_ret == E_TW_UPD) ? e_wret : e_ret;
			h = tw_hhq; w = tw_hwq;           // (registered the cycle before, lv_ra: tw_da)
			if (!tw_hvq) ;                    // (a snoop had the set: the compare registers now)
			else begin
			e_wret <= caller;
			if (h && ld_q[w]) begin
				// a dirty copy: pushed (E_PUSHV invalidates it), then back here
				f_set   <= tw_da[CSH:4];
				f_way   <= w;
				pv_lock <= lk;
				pv_for  <= 2'd3;
				e_sret  <= E_TW_UPD;
				e_st    <= E_PUSHV;
			end
			else begin
				if (h) begin
					vp_set = tw_da[CSH:4]; vp_wm[w] = 1'b1;
					vp_lwe = 1'b1; vp_lv = 1'b0; vp_dwe = 1'b1; vp_dv = 1'b0;
				end
				bo.line <= 1'b0; bo.tt <= TT_NORMAL;
				bo.tm   <= tw_i ? TM_TBL_CODE : TM_TBL_DATA;
				bo.upa  <= 2'd0; bo.ci <= 1'b1;
				bo.ack  <= 2'd0; bo.tln <= 2'd0;
				bo_pa   <= tw_da;
				bo_left <= 3'd4;
				e_st    <= E_BUS;
				if (lk) begin
					bo.rd   <= 1'b1;
					bo.lock <= 1'b1; bo.locke <= 1'b0;
					e_ret   <= E_TW_LKW;
				end
				else begin
					tw_d  <= nd;
					if (page) tw_pd <= nd;
					bo.rd   <= 1'b0;
					bo.lock <= 1'b0; bo.locke <= 1'b0;
					bo_wd   <= nd;
					e_ret   <= E_TW_UPD_W;
				end
			end
			end
		end
		E_TW_LKW: begin
			// the locked read is in: U into it, the locked write ends it
			logic [31:0] nd;
			nd = bo_rd | 32'h8;
			if (bo_err) begin
				e_ret   <= e_wret;
				tw_fail <= 1'b1;
				tw_berr <= 1'b1;
				e_st    <= E_TW_DONE;
			end
			else begin
				tw_d <= nd;
				if (tw_lvl == TW_PAGE || tw_lvl == TW_IND) tw_pd <= nd;
				bo.rd   <= 1'b0;
				bo.lock <= 1'b1; bo.locke <= 1'b1;
				bo_pa   <= tw_da;
				bo_left <= 3'd4;
				bo_wd   <= nd;
				e_ret   <= E_TW_UPD_W;
				e_st    <= E_BUS;
			end
		end
		E_TW_UPD_W: begin
			e_ret <= e_wret;
			if (bo_err) begin
				tw_fail <= 1'b1;
				tw_berr <= 1'b1;
				e_st    <= E_TW_DONE;
			end
			else if (tw_lvl == TW_ROOT) begin
				tw_lvl <= TW_PTR;
				tw_da  <= {tw_d[31:9], 9'd0} + {23'd0, tw_pi, 2'b00};
				e_st   <= E_TW_DESC;
			end
			else if (tw_lvl == TW_PTR) begin
				tw_lvl <= TW_PAGE;
				tw_da  <= (tc_p ? {tw_d[31:7], 7'd0} : {tw_d[31:8], 8'd0}) +
				          {24'd0, tw_gi, 2'b00};
				e_st   <= E_TW_DESC;
			end
			else e_st <= E_TW_DONE;
		end
		E_TW_DONE: begin
			atce_t e;
			e = '0;
			if (!tw_fail) begin
				e.pa  = tc_p ? {tw_pd[31:13], 1'b0} : tw_pd[31:12];
				e.g   = tw_pd[10];
				e.upa = tw_pd[9:8];
				e.s   = tw_pd[7];
				e.cm  = tw_pd[6:5];
				e.m   = tw_pd[4];
				e.w   = tw_wp;
				e.r   = 1'b1;
			end
			e.b = tw_berr;
			// install (failed searches too, as the 68040 does: a nonresident
			// entry, R clear, B for a bus error)
			if (tw_i) begin
				iatc_wr   <= 1'b1;
				iatc_wla  <= tw_va;
				iatc_wfc2 <= tw_s;
				iatc_went <= e;
			end
			else begin
				atc_wr   <= 1'b1;
				atc_wla  <= tw_va;
				atc_wfc2 <= tw_s;
				atc_went <= e;
			end
			iw_ent <= e;
			if (tw_pt) begin
				// MMUSR: page frame (8K: bit 12 clear), B G U1 U0 S CM M - W T R
				mt_mmusr <= tw_berr ? 32'h0000_0800 :
				            tw_fail ? 32'h0000_0000 :
				            ((tc_p ? {tw_pd[31:13], 13'd0} : {tw_pd[31:12], 12'd0}) |
				             {21'd0, tw_pd[10], tw_pd[9:8], tw_pd[7], tw_pd[6:5],
				              tw_pd[4], 1'b0, tw_wp, 1'b0, 1'b1});
			end
			steal <= 1'b0;
			e_st  <= e_ret;
		end
		E_I_DONE: begin
			iw_done <= 1'b1;
			e_st    <= E_IDLE;
		end

		default: e_st <= E_IDLE;
		endcase

		// the victim's steps of a fill requested from E_IDLE or E_S_ACT, beside the
		// engine's bus wait: E_FILL's (skip a way a store still holds,
		// then read the set through the stolen ports), E_FILLW's (the RAMs
		// register it) and E_FILL_W's (a dirty victim into the push buffer,
		// the way invalidated).  The engine writes no valid bits, tags or
		// steal meanwhile (E_BUS_W; E_FILL_INS waits for fv), and DC1 is
		// held (dm_hold1: the engine is busy on a line).
		if (!sn_frz && fv != 2'd0) begin
			case (fv)
			2'd1:
				if (store_holds(f_set, f_way, m3, m4))
					f_way <= f_way + 2'd1;  // that line belongs to a store
				else begin
					steal  <= 1'b1;
					st_set <= f_set;
					tset_b <= f_set;
					fv     <= 2'd2;
				end
			2'd2: fv <= 2'd3;
			default: begin
				if (lve_q[f_way] && ld_q[f_way]) begin  // (ld_ra, lv_ra: f_set)
					pv_v     <= 1'b1;
					pv_line  <= dq_w;
					pv_lpa   <= {tq_b[f_way], f_set};
					pv_dirty <= 1'b1;
					pv_tln   <= f_way;
					pv_lock  <= 1'b0;
					pv_for   <= 2'd0;
				end
				vp_set = f_set; vp_wm[f_way] = 1'b1;
				vp_lwe = 1'b1; vp_lv = 1'b0; vp_dwe = 1'b1; vp_dv = 1'b0;
				fv <= 2'd0;
			end
			endcase
		end

		if ((e_st == E_SP_W || e_st == E_SP_2) && dw && dw_set == st_set) sp_dw <= 1'b1;

		// a job set up in EX whose store did not arrive in WB valid (an
		// exception, suppressed, killed as it moved): dropped unasked,
		// frozen or not (the store leaves WB at once then)
		if (e_exw && !exw_ok) begin
			e_exw  <= 1'b0;
			e_breq <= 1'b0;
			e_wq   <= 1'b0;
			e_st   <= E_IDLE;
		end

		if (kill_now) begin
			// a kill comes with the WB uop leaving (or WB empty): every
			// record goes, including one EX moved into WB this cycle
			m1.v   <= 1'b0;
			m2.r.v <= 1'b0;
			m3.r.v <= 1'b0;
			m4.r.v <= 1'b0;
			e_dc2_done <= 1'b0;
			m1_n   <= 1'b0;
			if (e_st != E_IDLE || ap_take) e_kill <= 1'b1;
			if (e_st == E_IDLE && !ap_take) e_job <= 1'b0;
		end

		//--------------------------------------------------------------
		// snoop port
		//--------------------------------------------------------------
		sn_look <= 1'b0;
		case (sn_ph)
		SN_IDLE: if (sn_req) sn_ph <= SN_A;
		// the RAMs register the snooped set; a data or tag write issued
		// just before the freeze lands in this cycle, and a read of the
		// same set would miss it: present the set once more
		SN_A:    if (!dw && !tw_b) sn_ph <= SN_B;
		SN_B: begin
			logic [CSB-1:0] s;
			logic h; logic [1:0] w;
			s = sn_pa[CSH:4];
			h = 1'b0; w = 2'd0;
			for (int i = 0; i < 4; i++)
				if (lve_q[i] && tq_a[i] == sn_pa[31:CSH+1]) begin h = 1'b1; w = 2'(i); end
			sn_way <= w;
			sn_look <= 1'b1;
			sn_pvm <= pv_v && pv_lpa == sn_pa[31:4];
			sn_bom <= (e_st == E_BUS || e_st == E_BUS_W) && bo.line && !bo.rd &&
			          bo.tm == TM_PUSH && !bo_cancel && bo_pa[31:4] == sn_pa[31:4];
			if (h) begin
				sn_src   <= 2'd0;
				sn_hit   <= 1'b1;
				sn_dirty <= ld_q[w];          // (ld_ra: the snooped set)
			end
			else if (pv_v && pv_lpa == sn_pa[31:4]) begin
				// the dirty victim waiting for its push (4.7.2)
				sn_src   <= 2'd1;
				sn_hit   <= 1'b1;
				sn_dirty <= 1'b1;
			end
			else if ((e_st == E_BUS || e_st == E_BUS_W) && bo.line && !bo.rd &&
			         bo.tm == TM_PUSH && !bo_cancel && bo_pa[31:4] == sn_pa[31:4]) begin
				// a push queued for the bus
				sn_src   <= 2'd2;
				sn_hit   <= 1'b1;
				sn_dirty <= 1'b1;
			end
			else begin
				sn_hit   <= 1'b0;
				sn_dirty <= 1'b0;
			end
			sn_ph <= SN_H;
		end
		SN_H: begin
			logic [CSB-1:0] s;
			s = sn_pa[CSH:4];
			// (a line found in a way is invalidated below)
			if (sn_inv && sn_pvm) pv_v <= 1'b0;
			if (sn_inv && sn_bom) bo_cancel <= 1'b1;
			if (sn_wr) begin
				case (sn_src)
				2'd0: begin
					dw      <= 1'b1;
					dw_set  <= s;
					dw_way  <= sn_way;
					dw_be   <= sn_wbe;
					dw_src  <= 2'd0;
					dw_word <= sn_wword;
					vp_set = s; vp_wm[sn_way] = 1'b1; vp_dwe = 1'b1; vp_dv = 1'b1;
				end
				2'd1: for (int i = 0; i < 16; i++)
					if (sn_wbe[i]) pv_line[8*i +: 8] <= sn_wword[8*(i % 4) +: 8];
				default: for (int i = 0; i < 16; i++)
					if (sn_wbe[i]) bo_line[8*i +: 8] <= sn_wword[8*(i % 4) +: 8];
				endcase
			end
			if (!sn_req) sn_ph <= SN_R;
		end
		default: sn_ph <= SN_IDLE;   // SN_R: the owner's address is read again
		endcase
		// a snooped line leaves the cache (found in a way: invalidated)
		if (sn_ph == SN_H && sn_inv && sn_src == 2'd0) begin
			vp_set = sn_pa[CSH:4]; vp_wm[sn_way] = 1'b1;
			vp_lwe = 1'b1; vp_lv = 1'b0; vp_dwe = 1'b1; vp_dv = 1'b0;
			// (the records' hits on it: at the valid/dirty write port)
		end

		//--------------------------------------------------------------
		// a line leaving the cache -- whoever invalidates it: a snoop, an
		// inhibited or locked access's push, CINV/CPUSH -- leaves no record
		// with a hit on it: the stage records, those loaded this clock from
		// the stage before (DC1's lookup read the valid bits before this
		// write lands), both parts of a split, and the engine's own
		//--------------------------------------------------------------
		// (the record DC1 loads now loses its hit on any invalidation in its
		// set, whatever the way: its way and translation come late, and its
		// set is the untranslated page offset; a lost hit sends the access
		// to the engine, which looks the line up again)
		if (vp_lwe && !vp_lv && (|vp_wm) && adv_dc1 && m1.a[CSH:4] == vp_set) m2.x.hit <= 1'b0;
		if (vp_lwe && (|vp_wm) && m1_n && (vp_set == m1.a[CSH:4] || vp_set == m1_set1)) sp_bad <= 1'b1;
		if (vp_lwe && (|vp_wm) && m1_n && adv_dc1 && (vp_set == m1.a[CSH:4] || vp_set == m1_set1)) begin
			m2.fast <= 1'b0; m2.sfast <= 1'b0; m2_st2 <= 1'b0;
			m2.x.hit <= 1'b0; m2.x1.hit <= 1'b0;
		end
		if (vp_lwe && !vp_lv) begin
			for (int j = 0; j < 4; j++) if (vp_wm[j]) begin
				if (!adv_dc1) begin
					if (m2.x.hit && m2.x.pa[CSH:4] == vp_set && m2.x.way == 2'(j)) m2.x.hit <= 1'b0;
					if (m2.x1.hit && m2.x1.pa[CSH:4] == vp_set && m2.x1.way == 2'(j)) m2.x1.hit <= 1'b0;
				end
				if (adv_dc2) begin
					if (m2.x.hit && m2.x.pa[CSH:4] == vp_set && m2.x.way == 2'(j)) m3.x.hit <= 1'b0;
					if (m2.x1.hit && m2.x1.pa[CSH:4] == vp_set && m2.x1.way == 2'(j)) m3.x1.hit <= 1'b0;
				end
				else begin
					if (m3.x.hit && m3.x.pa[CSH:4] == vp_set && m3.x.way == 2'(j)) m3.x.hit <= 1'b0;
					if (m3.x1.hit && m3.x1.pa[CSH:4] == vp_set && m3.x1.way == 2'(j)) m3.x1.hit <= 1'b0;
				end
				if (adv_ex) begin
					if (m3.x.hit && m3.x.pa[CSH:4] == vp_set && m3.x.way == 2'(j)) m4.x.hit <= 1'b0;
					if (m3.x1.hit && m3.x1.pa[CSH:4] == vp_set && m3.x1.way == 2'(j)) m4.x1.hit <= 1'b0;
				end
				else begin
					if (m4.x.hit && m4.x.pa[CSH:4] == vp_set && m4.x.way == 2'(j)) m4.x.hit <= 1'b0;
					if (m4.x1.hit && m4.x1.pa[CSH:4] == vp_set && m4.x1.way == 2'(j)) m4.x1.hit <= 1'b0;
				end
				if (e_x.hit && e_x.pa[CSH:4] == vp_set && e_x.way == 2'(j)) e_x.hit <= 1'b0;
			end
		end

		//--------------------------------------------------------------
		// the valid/dirty write port
		//--------------------------------------------------------------
		begin
			if ((vp_dwe || vp_lwe) && vp_wm != 4'd0) begin
				logic [7:0] wo, wn;
				wo = lsw[vp_set];
				wn[7:4] = vp_dwe ? ((wo[7:4] & ~vp_wm) | (vp_wm & {4{vp_dv}})) : wo[7:4];
				wn[3:0] = vp_lwe ? ((wo[3:0] & ~vp_wm) | (vp_wm & {4{vp_lv}})) : wo[3:0];
				lsd[vp_set] <= wn;
				lse[vp_set] <= wn;
				lsw[vp_set] <= wn;
			end
			for (int j = 0; j < 4; j++)
				if (vp_wm[j]) begin
					// synthesis translate_off
					if (vp_lwe) lv[vp_set][j] <= vp_lv;
					// synthesis translate_on
					if (vp_lwe && vp_set == sc_set) sc_lv[j] <= vp_lv;
					if (vp_dwe && vp_set == sc_set) sc_ld[j] <= vp_dv;
				end
		end
	end
end

// synthesis translate_off
always_ff @(posedge clk)
	if (nreset && e_st == E_M_SCAN2 &&
	    (sc_lv != lv[sc_set] || (!sn_frz && (sc_lv & sc_ld) != (sc_lv & ld_q)))) begin
		$display("FAIL: the scan's valid/dirty copy %b %b, the set's %b", sc_lv, sc_ld, lv[sc_set]);
		$finish;
	end
// synthesis translate_on

// snoop: the line found, valid with sn_look (the RAM still reads the
// snooped set in the first H cycle)
assign sn_line = (sn_src == 2'd0) ? dq_w : (sn_src == 2'd1) ? pv_line : bo_line;

assign tw_busy = (e_st == E_TW_START) || (e_st == E_TW_DESC) || (e_st == E_TW_DESCW) ||
                 (e_st == E_TW_DESCW2) ||
                 (e_st == E_TW_DLK) || (e_st == E_TW_DBUS) || (e_st == E_TW_EVAL) ||
                 (e_st == E_TW_UPD) || (e_st == E_TW_LKW) || (e_st == E_TW_UPD_W) ||
                 (e_st == E_TW_DONE) ||
                 ((e_st == E_BUS || e_st == E_BUS_W) &&
                  (e_ret == E_TW_DBUS || e_ret == E_TW_LKW || e_ret == E_TW_UPD_W));

// DC2 answer
// once the engine has taken the DC2 uop, only its completion releases it
assign dc2_rdy = !m2.r.v || e_dc2_done || ans_now || est_ans || s1_rep || (!e_job && (fast_now || st_simple));
assign ldata   = e_dc2_done ? e_ldata : ans_now ? ans_op : fast_data;
// for AG's capture of a load into a base or index (a short path): the long
// word of the line the address points at -- the operand itself for an
// aligned long or an even word (in the low half), else not offered
wire [31:0] al_word = dq2[63:32];
assign ldata_al  = e_dc2_done ? e_ldata : ans_now ? ans_op :
                   (m2.r.msz == SZ_W) ? {16'd0, m2.r.a[1] ? al_word[15:0] : al_word[31:16]} : al_word;
assign ldata_alv = e_dc2_done || ans_now ||
                   (m2.r.msz == SZ_L && m2.r.a[1:0] == 2'd0) ||
                   (m2.r.msz == SZ_W && !m2.r.a[0]);
assign fault   = (e_dc2_done && e_flt) || s1_rep;
assign fvec    = 8'd2;
assign faddr   = e_faddr;
assign fssw    = e_fssw;

// the valid copies' reads: DC1's lookup; the engine state's set (a
// split's next line, the slow path's, the scan's, else the fill/push set), or the snooped set while the engine is frozen
assign lvd_q = lsd_q[3:0];
wire  [7:0] lse_q = lse[lv_ra];
assign lve_q = lse_q[3:0];
always_comb
	lv_ra = (sn_ph == SN_B)                            ? sn_pa[CSH:4] :
	        (FAST_SSTART && FAST_STMISS && e_st == E_IDLE) ? m2.r.a[CSH:4] :
	        (e_st == E_SP_2)                           ? CSB'(m2.r.a[CSH:4] + 1'd1) :
	        (e_st == E_S_XL2 || e_st == E_S_ACT ||
	         e_st == E_W_PART)                         ? e_va[CSH:4] :
	        (e_st == E_M_SCANW || e_st == E_M_SCAN2)   ? sc_set : f_set;
	// (a walk's set through f_set, which follows tw_da a cycle late while
	// the walk runs: the walk's decode stays off this read address)
initial for (int i = 0; i < (1 << CSB); i++) begin
	lsd[i] = 8'd0; lse[i] = 8'd0; lsw[i] = 8'd0;
end
// synthesis translate_off
// the copies against the flip-flop model (after reset's sweep)
always_ff @(posedge clk)
	if (nreset && !clr_rst && (lvd_q != lv[m1_se] || lve_q != lv[lv_ra])) begin
		$display("FAIL: dmu: valid RAM %b/%b, model %b/%b (sets %0d %0d)",
		         lvd_q, lve_q, lv[m1.a[CSH:4]], lv[lv_ra], m1.a[CSH:4], lv_ra);
		$finish;
	end
// synthesis translate_on

// Perf counter classes of the engine state: 0 idle, 1 lookup/load (E_S_*),
// 2 store (E_SP_*, E_W_*), 3 line fill, 4 dirty push, 5 single bus transfer,
// 6 table walk, 7 maintenance and the done states.
logic [2:0] dbg_ecls;
always_comb begin
	case (e_st)
	E_IDLE:                                         dbg_ecls = 3'd0;
	E_S_START, E_S_XL, E_S_XLW, E_S_XL2, E_S_ACT, E_S_RD, E_S_RDW, E_S_RD2,
	E_S_BUSD, E_S_NEXT, E_S_DONE:                   dbg_ecls = 3'd1;
	E_SP_W, E_SP_2, E_SP_3, E_W_START, E_W_PART, E_W_DONE:
	                                                dbg_ecls = 3'd2;
	E_FILL, E_FILLW, E_FILL_W, E_FILL_INS:          dbg_ecls = 3'd3;
	E_PUSHV, E_PUSHVW, E_PUSHV_W, E_PUSHV_B:        dbg_ecls = 3'd4;
	E_BUS, E_BUS_W:                                 dbg_ecls = 3'd5;
	E_TW_START, E_TW_DESC, E_TW_DESCW, E_TW_DESCW2, E_TW_DLK, E_TW_DBUS,
	E_TW_EVAL, E_TW_UPD, E_TW_UPD_W, E_TW_LKW, E_TW_DONE:
	                                                dbg_ecls = 3'd6;
	default:                                        dbg_ecls = 3'd7;
	endcase
end
assign dbg_perf = {fast_wait, pe_mmu, pe_vram, m4.r.v && !adv_wb, m2.r.v && !adv_dc2, dbg_ecls};

endmodule
