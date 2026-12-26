// lc475_swim2.v - Apple's SWIM2, to its External Reference Specification
// (SWIM2 ERS Rev 3.2, Steve Smith, 7/31/96; "the ERS" below).  Derived
// from the SE/30 core's se30_swim.v, whose ISM half it keeps: "The SWIM2
// retains the ISM bus interface but removes all of the sophisticated error
// correction modes of the ISM ... Unless noted the register description is
// identical to the ISM" (ERS p. 4).  The ISM documents se30_swim was built
// to (the ISM ASIC spec, the SWIM Chip User's Reference) stand behind
// everything here that the ERS does not change.
//
// WHAT IT IS (ERS pp. 3-4, 15)
//   One set of disk control logic: no IWM, so no register-set switch and
//   none of the SWIM's three extra bits (p. 11).  Eight registers on A2-A0,
//   with a R/W pin (p. 21) - not the ISM's sixteen with A3 the direction:
//     read   0 Data  1 Mark  2 Error      3 Parameter  4 Phase  5 Setup
//            6 Status (the mode)          7 Handshake
//     write  0 Data  1 Mark  2 Write CRC  3 Parameter  4 Phase  5 Setup
//            6 Mode, write zeros          7 Mode, write ones
//   Removed (p. 15): the IWM, half clocking, error correction (the
//   correction register: a Data read without ACTION reads all zeros, p. 4),
//   post-compensation, the motor timeout (setup bit 7, handshake bit 4 and
//   mode bit 6 read 0, 0 and 1).
//
// THE CLOCK (pp. 8, 12-13)
//   c16_en is Clockin, 15.6672 MHz on the LC 475 (p. 12: "All modern Macs
//   have at least 15.667 MHz clocks").  Setup bit 3 divides it by two (for
//   a 32 MHz part making 2-us cells).  Everything below counts the clock
//   after that division ("cen"); there is no half clocking.
//
// THE MFM READ PATH (pp. 4-5, 17)
//   The windows are fixed: in clocks from the last transition, 23-39 a
//   2-unit cell, 40-54 a 3, 55-71 a 4 (p. 17's 16 MHz column, 1.468-2.489,
//   2.553-3.447 and 3.510-4.532 us, are those counts of 15.6672 MHz
//   exactly; the 32 MHz column is the same counts).  Below 23 the
//   transition is too short (error bit 4); none by 71 is too long (bit 5).
//   The ISM's parameter-RAM windows and their row selection by the last
//   cell are gone (p. 6: the RAM holds only the write pre-compensation).
//   A transition is every edge of RDDATA, or a pulse's trailing (rising)
//   edge with setup bit 5 (IBM mode), as on the ISM.
//   The rest is se30_swim's ISM read path unchanged (see that file): the
//   correction state machine's hunt (64 minimum cells, the 1 that starts
//   a byte, the mark within it) and lock, the inverse trans-space machine,
//   MSB-first bytes with their mark flag and CRC-zero flag into the
//   two-byte FIFO, the CCITT CRC preset to ones at the byte's first bit.
//   "Errors on reads only function in MFM mode after the mark byte is
//   found" (p. 5): bits 4 and 5 only while locked.
//
// THE MFM WRITE PATH (pp. 6-7, 16)
//   se30_swim's ISM write path - FIFO OUTs from Data, Mark and Write CRC,
//   the IN at ACTION and at each emptied shift register, underrun and
//   overrun, ACTION cleared by any write error, the trans-space machine
//   with the mark's dropped clock - with the cell times the ERS gives.
//   Time0 is hardwired (p. 6), Time1 unused; the written cells are 31, 47
//   and 63 clocks (p. 16: 1.979, 2.999 and 4.021 us at 15.667 MHz).  OUR
//   READING: a 0 token is 16 clocks (Time0, "1 us") and a 1 token 31, so
//   that 1, 01 and 001 make exactly those three.  The write pulse is five
//   clocks (p. 16), low, or high with setup bit 0 (p. 8); without the IBM
//   option WRDATA is the level, as on the ISM.  Not built: the
//   pre-compensation (the Late/Early nibbles, one clock a count from the
//   nominal 7, p. 7) - a shift of a clock or two never changes the cell
//   count the drive records (se30_swim's reasoning, plan 5.16.3 item 8);
//   the nibbles are stored and read back.
//
// GCR (setup bits 2 and 6; pp. 3, 8, 16-17; the ISM ASIC spec 5.2)
//   The ERS gives GCR's windows and written cells; the ISM spec, whose
//   GCR mode the SWIM2's is ("an ISM like machine with windows set for GCR
//   cells", p. 3), gives the rest.  The LC 475 ROM uses it: Setup $44 for
//   a GCR disk ($40871CB8), the address field read at $40871E24 through
//   the Data register, matching D5 AA 96 byte by byte and de-nibblizing
//   each byte by value - so the bytes arrive framed as GCR nibbles.
//   Reading (setup bit 2): "the Correction State Machine is always set to
//   the 1 1 1 state ... everything will always get passed on to the Shift
//   Register", the cells resolved by the windows - in clocks 15-47 a
//   2-us cell, 48-78 a 4, 79-110 a 6 (p. 17) - and "since the Trans-Space
//   data is actually the same as the GCR data", 1, 01 and 001 straight
//   into the shift register, MSB first.  "Every time that the high bit in
//   the shift register becomes a 1, the shift register will transfer the
//   byte of data into the FIFO and will clear all its bits to zero" (5.2):
//   that is the sync to the self-sync FFs.  A transition below 15 shifts
//   nothing: so a drive's RD pulse, both of whose edges are transitions
//   with setup bit 5 clear (the ROM's $44: "transitions", User's Ref p.
//   21), reads as one transition - the trailing edge to the next leading
//   one is 8 clocks short of the interval and inside the same window.
//   OUR READING: beyond 110 clocks, 0001 (no GCR byte has three zeros
//   running; the framing drops leading zeros).  No cell errors and no
//   overrun: "Errors on reads only function in MFM mode after the mark
//   byte is found" (p. 5).  No marks, no CRC.
//   Writing (setup bit 6, "GCR data writes"; the ISM's trans-space
//   bypass): each bit of the FIFO's bytes, MSB first, is a cell; a 1
//   ends with a transition (User's Ref p. 18: "the output pulses are
//   generated directly from the data").  The cells per the ERS (p. 16),
//   with setup bit 2's GCR time base: 31, 63 and 94 clocks from one
//   transition to the next for 1, 01 and 001 (2, 4 and 6 us of 15.667
//   MHz, rounded).  OUR READING: a 1 is 31 clocks, the first 0 after a
//   transition 32 and later ones 31, which makes exactly those three.
//   The bypass alone (bit 6 without bit 2) gives the MFM time base's 31
//   and 16; bit 2 alone keeps the trans-space machine with GCR times.
//   Mark and CRC entries are sent as their bytes' bits.
//
// THE PINS (p. 21)
//   ph_out/ph_oe: Phase0-3 and their directions (p. 7: on reset, all
//   outputs at zero).  enbl1_n/enbl2_n: mode bits 1 and 2.  motoen_n: mode
//   bit 7 - "This output port only, most control is through the internal
//   register" (p. 10), so OUR READING is that it does not gate the enables
//   (the ISM's MotorOn did).  hdsel: mode bit 5, side select (p. 10).
//   sel35: setup bit 1, the general purpose output (p. 8).  rddata and
//   sense are separate inputs (the SE/30 board tied them).  dat1byte:
//   handshake bit 7 (p. 21).
//
// THE BUS
//   An access is one clk pulse of strobe with sel; rw = 1 reads.  rdata is
//   combinational; side effects (FIFO pops, the error register's clear,
//   the parameter index) land at the strobe.
//
// RESET (pp. 5, 7-9)
//   Mode, setup and error 0; the phases outputs at zero ($F0).  The
//   parameter RAM has no documented reset contents and is not cleared.

`timescale 1ns/1ps

module lc475_swim2 #(
  parameter     MFM_WRITE = 1          // the write path
) (
  input         clk,
  input         c16_en,                // Clockin
  input         reset_n,

  input         sel,                   // /DEV
  input         strobe,                // one clk per access
  input         rw,                    // R/W: 1 read
  input   [2:0] rs,                    // A2-A0
  input   [7:0] wdata,
  output  [7:0] rdata,

  output  [3:0] ph_out,
  output  [3:0] ph_oe,
  input   [3:0] ph_in,                 // the pins, for lines programmed as inputs
  output        enbl1_n,
  output        enbl2_n,
  output        motoen_n,
  output        hdsel,
  output        sel35,
  input         rddata,
  input         sense,
  output        wrdata,
  output        wrreq_n,
  output        dat1byte
);

  // the fixed windows (p. 17) and written cells (p. 16), in clocks
  localparam [7:0] R_MIN = 8'd23, R_B3 = 8'd40, R_B4 = 8'd55, R_MAX = 8'd71;
  localparam [7:0] W_T1 = 8'd31, W_T0 = 8'd16;
  localparam [7:0] G_MIN = 8'd15, G_4 = 8'd48, G_6 = 8'd79, G_MAX = 8'd110;
  localparam [2:0] W_PULSE = 3'd5;

  reg  [3:0] ph_lvl, ph_dir;
  reg  [7:0] mode;                     // bit 6 is not stored: it reads 1
  reg  [7:0] setup, error;
  reg  [7:0] param [0:3];
  reg  [1:0] pidx;

  wire       hit  = sel && strobe;
  wire       rd_a = hit && rw;
  wire       wr_a = hit && !rw;

  reg        cdiv;                     // setup bit 3's divider
  wire       cen  = c16_en && (!setup[3] || cdiv);
  wire       gcr_r = setup[2];
  wire       gcr_w = setup[6];

  // ------------------------------------------------------ the FIFO
  reg   [7:0] f_b0, f_b1;
  reg         f_m0, f_m1, f_c0, f_c1;
  reg   [1:0] f_n;
  reg  [15:0] rcrc;                                          // the read CRC
  wire [3:0]  ph_rd  = (ph_dir & ph_lvl) | (~ph_dir & ph_in);
  wire        fifo_w = mode[4];
  wire        err    = |error;
  wire  [7:0] hshake = fifo_w ? {f_n != 2'd2 || err, f_n == 2'd0 || err, err, 1'b0, sense, rddata, 2'b00}
                              : {f_n != 0, f_n == 2'd2, err, 1'b0, sense, rddata,
                                 (f_n != 0) ? !f_c0 : (rcrc != 16'h0000), (f_n != 0) && f_m0};
  reg   [7:0] q;
  always @* begin
    case (rs)
      3'd0: q = mode[3] ? f_b0 : 8'h00;                      // without ACTION: all zeros (p. 4)
      3'd1: q = f_b0;
      3'd2: q = error;
      3'd3: q = param[pidx];
      3'd4: q = {ph_dir, ph_rd};
      3'd5: q = setup;
      3'd6: q = mode | 8'h40;
      3'd7: q = hshake;
    endcase
  end
  assign rdata = q;

  // ------------------------------------------------- the MFM read path
  wire        r_mode   = !mode[4];
  wire        r_on     = r_mode && mode[3];                  // ACTION, reading
  wire        r_act    = r_on && !gcr_r;                     // ... MFM
  wire        g_act    = r_on && gcr_r;                      // ... GCR
  reg         rdd_s;                                         // RDDATA at the last clock
  wire        tr       = cen && (setup[5] ? (rddata && !rdd_s) : (rddata != rdd_s));
  reg   [7:0] tc;                                            // clocks since the last transition, less one
  reg         have_t, wide_done;
  wire  [7:0] ivl      = tc + 8'd1;                          // this clock's transition's interval
  wire  [2:0] ccls     = (ivl < R_MIN) ? 3'd0 : (ivl < R_B3) ? 3'd2 : (ivl < R_B4) ? 3'd3 : 3'd4;
  wire        cell_ok  = r_act && have_t && tr && !wide_done && ivl <= R_MAX;
  wire        wide_now = r_act && have_t && !wide_done && cen && ivl > R_MAX;

  localparam [2:0] C_IDLE = 3'd0, C_SYNC = 3'd1, C_WAIT = 3'd2, C_MARK = 3'd3, C_LOCK = 3'd4;
  reg   [2:0] csm;
  reg   [5:0] nmin;
  reg         ref_d;
  reg   [7:0] asr;
  reg   [3:0] acnt;
  reg         amark;

  wire        is_mark = (ccls == 3'd4) && !ref_d;
  wire  [1:0] dbits   = (ccls == 3'd2) ? {ref_d, 1'b0} :
                        (ccls == 3'd3) ? (ref_d ? 2'b00 : {1'b1, 1'b0}) :
                                         (ref_d ? 2'b01 : 2'b00);
  wire        dtwo    = (ccls == 3'd2) ? 1'b0 : (ccls == 3'd3) ? ref_d : 1'b1;
  wire        ref_n   = (ccls == 3'd2) ? ref_d : (ccls == 3'd3) ? !ref_d : ref_d;

  wire        rd_data  = rd_a && rs == 3'd0 && mode[3] && r_mode;
  wire        rd_mark  = rd_a && rs == 3'd1 && r_mode;
  wire        f_pop    = (rd_data || rd_mark) && f_n != 0;

  function [15:0] crc1(input [15:0] c, input d);
    crc1 = {c[14:0], 1'b0} ^ ((c[15] ^ d) ? 16'h1021 : 16'h0000);
  endfunction

  reg   [7:0] n_asr, done_b;
  reg   [3:0] n_acnt;
  reg  [15:0] n_crc;
  reg         n_amark, done, done_m, done_c;
  integer     bi;
  always @* begin
    n_asr = asr; n_acnt = acnt; n_crc = rcrc; n_amark = amark || is_mark;
    done = 1'b0; done_b = 8'h00; done_m = 1'b0; done_c = 1'b0;
    for (bi = 1; bi >= 0; bi = bi - 1)
      if (bi == 1 || dtwo) begin
        n_asr = {n_asr[6:0], dbits[bi]};
        n_crc = crc1(n_crc, dbits[bi]);
        n_acnt = n_acnt + 1'b1;
        if (n_acnt == 4'd8) begin
          done = 1'b1; done_b = n_asr; done_m = n_amark; done_c = (n_crc == 16'h0000);
          n_acnt = 4'd0; n_amark = 1'b0;
        end
      end
  end

  wire        f_push  = cell_ok && ccls != 3'd0 && done && !mode[0] &&
                        (csm == C_LOCK || (csm == C_MARK && is_mark));

  // ------------------------------------------------- the GCR read path
  // the cell's bits: 1, 01, 001 (0001 beyond the windows, ours); none
  // below 15.  MSB first; a byte when a 1 reaches bit 7, then cleared.
  reg   [7:0] gsr;
  wire  [2:0] gnb   = (ivl < G_MIN) ? 3'd0 : (ivl < G_4) ? 3'd1 : (ivl < G_6) ? 3'd2 :
                      (ivl <= G_MAX) ? 3'd3 : 3'd4;
  reg   [7:0] g_sr_n, g_byte;
  reg         g_done;
  integer     gi;
  always @* begin
    g_sr_n = gsr; g_byte = 8'h00; g_done = 1'b0;
    for (gi = 0; gi < 4; gi = gi + 1)
      if (gi < gnb) begin
        g_sr_n = {g_sr_n[6:0], gi == gnb - 1};
        if (g_sr_n[7]) begin g_done = 1'b1; g_byte = g_sr_n; g_sr_n = 8'h00; end
      end
  end
  wire        g_cell = g_act && have_t && tr;
  wire        g_push = g_cell && g_done && !mode[0];

  // ------------------------------------------------ the MFM write path
  wire        iw_on   = MFM_WRITE && mode[4] && mode[3];
  wire        w_push  = MFM_WRITE && wr_a && mode[4] && !mode[0] &&
                        (rs == 3'd0 || rs == 3'd1 || (rs == 3'd2 && mode[3]));
  wire        w_mk    = (rs == 3'd1);
  wire        w_crc   = (rs == 3'd2);
  wire        iw_go   = MFM_WRITE && wr_a && rs == 3'd7 && wdata[3] &&
                        !mode[3] && (mode[4] || wdata[4]);   // ACTION set in write mode
  reg  [15:0] wsr16;
  reg   [4:0] wn;
  reg         wisc, wmk, wpmk;
  reg  [15:0] wcrc;
  reg         wh2, wh1, wcur, wnxt, wmk_c, wmk_n;
  reg         wtok, wtok2, wtok2v;
  reg   [7:0] tcnt;                                          // clocks left of the token
  reg         wrd_m;
  reg   [2:0] wpul;
  wire  [7:0] tcnt_n  = tcnt - 8'd1;
  wire        tk_end  = iw_on && cen && tcnt_n == 8'd0;
  wire        need_b  = tk_end && !wtok2;
  wire        w_need  = (need_b && wn == 0) || iw_go;
  wire        w_in    = w_need && f_n != 0;
  wire        w_unr   = w_need && f_n == 0;
  wire        in_crc  = f_c0 && !iw_go;
  wire        wb      = (wn != 0) ? wsr16[15] : (in_crc ? wcrc[15] : f_b0[7]);
  wire        wb_mk   = (wn != 0) ? wmk : (!in_crc && f_m0);
  wire        wb_isc  = (wn != 0) ? wisc : in_crc;
  wire [15:0] crc_b0  = (wn == 0 && !in_crc && f_m0 && !wpmk) ? 16'hFFFF : wcrc;
  function [2:0] tks(input h2, input h1, input c, input n, input mk);
    if (mk && h2 && !h1 && !c && !n) tks = 3'b010;           // 00: the dropped clock
    else case ({c, n})
      2'b00:   tks = 3'b100;
      2'b01:   tks = 3'b011;
      2'b10:   tks = 3'b000;
      default: tks = 3'b100;
    endcase
  endfunction
  // setup bit 6 bypasses the trans-space machine: the bit is the token
  wire  [2:0] a_t  = gcr_w ? {iw_go ? f_b0[7] : wnxt, 2'b00} :
                     iw_go ? tks(1'b0, 1'b0, f_b0[7], f_b0[6], f_m0) : tks(wh1, wcur, wnxt, wb, wmk_n);
  // a 0 token's clocks: 16 (MFM time base), or with setup bit 2 32 for the
  // first since a transition and 31 after it
  reg         wz;                                            // a 0 token since the last 1
  wire  [7:0] t0_go  = gcr_r ? 8'd32 : W_T0;
  wire  [7:0] t0_now = gcr_r ? (wz ? 8'd31 : 8'd32) : W_T0;
  wire        w_tog = tk_end && wtok;

  wire  [7:0] rc_err  = {2'b00,
                         wide_now && csm == C_LOCK,                           // 5 too long
                         cell_ok && ccls == 3'd0 && csm == C_LOCK,            // 4 too short
                         1'b0,
                         (rd_data || rd_mark) && f_n == 0,                    // 2 read while empty
                         rd_data && f_n != 0 && f_m0,                         // 1 mark in data
                         f_push && f_n == 2'd2 && !f_pop};                    // 0 full and not read
  wire  [7:0] wc_err  = {5'b00000,
                         w_push && f_n == 2'd2 && !w_in,                      // 2 written while full
                         1'b0,
                         w_unr};                                              // 0 empty while writing
  wire  [7:0] all_err = rc_err | wc_err;
  wire        fp   = f_push || g_push || w_push;
  wire        fo   = f_pop  || w_in;
  wire  [7:0] fd_b = w_push ? wdata : g_push ? g_byte : done_b;
  wire        fd_m = w_push ? w_mk  : !g_push && done_m;
  wire        fd_c = w_push ? w_crc : !g_push && done_c;

  always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
      wsr16 <= 0; wn <= 0; wisc <= 0; wmk <= 0; wpmk <= 0; wcrc <= 16'hFFFF;
      wh2 <= 0; wh1 <= 0; wcur <= 0; wnxt <= 0; wmk_c <= 0; wmk_n <= 0;
      wtok <= 0; wtok2 <= 0; wtok2v <= 0; tcnt <= 0; wrd_m <= 0; wpul <= 0; wz <= 0;
    end else begin
      if (cen && wpul != 0) wpul <= wpul - 1'b1;
      if (w_tog) begin wrd_m <= !wrd_m; wpul <= W_PULSE; end

      if (iw_go) begin
        wh2 <= 0; wh1 <= 0; wcur <= f_b0[7]; wnxt <= f_b0[6]; wmk_c <= f_m0; wmk_n <= f_m0;
        wsr16 <= {f_b0[5:0], 10'd0}; wn <= 5'd6; wisc <= 0; wmk <= f_m0; wpmk <= f_m0;
        wcrc <= crc1(crc1((f_m0 && !wpmk) ? 16'hFFFF : wcrc, f_b0[7]), f_b0[6]);
        wtok <= a_t[2]; wtok2 <= a_t[1]; wtok2v <= a_t[0];
        tcnt <= a_t[2] ? W_T1 : t0_go; wz <= !a_t[2];
      end else if (!iw_on) begin
        wtok <= 0; wtok2 <= 0; wn <= 0;
      end else if (cen) begin
        if (!tk_end) tcnt <= tcnt_n;
        else if (wtok2) begin
          wtok <= wtok2v; wtok2 <= 0;
          tcnt <= wtok2v ? W_T1 : t0_now; wz <= !wtok2v;
        end else begin
          wh2 <= wh1; wh1 <= wcur; wcur <= wnxt; wnxt <= wb; wmk_c <= wmk_n; wmk_n <= wb_mk;
          if (!wb_isc) wcrc <= crc1(crc_b0, wb);
          if (wn != 0) begin wsr16 <= {wsr16[14:0], 1'b0}; wn <= wn - 1'b1; end
          else if (f_n != 0) begin
            wisc <= in_crc; wmk <= !in_crc && f_m0; wpmk <= !in_crc && f_m0;
            wsr16 <= in_crc ? {wcrc[14:0], 1'b0} : {f_b0[6:0], 9'd0};
            wn <= in_crc ? 5'd15 : 5'd7;
          end
          wtok <= a_t[2]; wtok2 <= a_t[1]; wtok2v <= a_t[0];
          tcnt <= a_t[2] ? W_T1 : t0_now; wz <= !a_t[2];
        end
      end
    end
  end

  always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
      gsr <= 0; cdiv <= 0; rdd_s <= 1; tc <= 8'hFE; have_t <= 0; wide_done <= 0;
      csm <= C_IDLE; nmin <= 0; ref_d <= 0; asr <= 0; acnt <= 0; amark <= 0; rcrc <= 16'hFFFF;
      f_b0 <= 0; f_b1 <= 0; f_m0 <= 0; f_m1 <= 0; f_c0 <= 0; f_c1 <= 0; f_n <= 0;
    end else begin
      if (c16_en) cdiv <= !cdiv;
      if (cen) rdd_s <= rddata;
      if (cen) tc <= tr ? 8'd0 : (tc == 8'hFE ? tc : tc + 8'd1);

      if (!g_act) gsr <= 8'h00;
      else if (g_cell) gsr <= g_sr_n;
      if (!r_on) begin
        csm <= C_IDLE; have_t <= 0; wide_done <= 0; acnt <= 0; amark <= 0;
      end else begin
        if (wide_now) begin
          wide_done <= 1;
          if (csm != C_LOCK) begin csm <= C_SYNC; nmin <= 0; end
        end
        if (tr) begin
          have_t <= 1; wide_done <= 0;
          if (csm == C_IDLE) begin csm <= C_SYNC; nmin <= 0; ref_d <= 0; end
        end
        if (cell_ok) begin
          if (ccls == 3'd0) begin
            if (csm != C_LOCK) begin csm <= C_SYNC; nmin <= 0; end
          end else case (csm)
            C_SYNC:
              if (ccls == 3'd2) begin
                if (nmin == 6'd63) csm <= C_WAIT; else nmin <= nmin + 1'b1;
              end else nmin <= 0;
            C_WAIT:
              if (ccls == 3'd3) begin
                asr <= 8'h01; acnt <= 4'd1; amark <= 0; rcrc <= crc1(16'hFFFF, 1'b1);
                ref_d <= 1; csm <= C_MARK;
              end else if (ccls != 3'd2) begin csm <= C_SYNC; nmin <= 0; end
            C_MARK: begin
              asr <= n_asr; acnt <= n_acnt; amark <= n_amark; rcrc <= n_crc; ref_d <= ref_n;
              if (is_mark) csm <= C_LOCK;
              else if (done) begin csm <= C_SYNC; nmin <= 0; end
            end
            C_LOCK: begin
              asr <= n_asr; acnt <= n_acnt; amark <= n_amark; rcrc <= n_crc; ref_d <= ref_n;
            end
            default: ;
          endcase
        end
      end

      if (mode[0]) begin
        f_n <= 0; rcrc <= 16'hFFFF;
      end else begin
        if (fo) begin f_b0 <= f_b1; f_m0 <= f_m1; f_c0 <= f_c1; end
        if (fp) begin
          if (f_n == 2'd2 && !fo) ;
          else if ((f_n == 2'd0) || (f_n == 2'd1 && fo)) begin
            f_b0 <= fd_b; f_m0 <= fd_m; f_c0 <= fd_c;
            f_n <= fo ? f_n : f_n + 1'b1;
          end else begin
            f_b1 <= fd_b; f_m1 <= fd_m; f_c1 <= fd_c;
            f_n <= fo ? f_n : f_n + 1'b1;
          end
        end else if (fo) f_n <= f_n - 1'b1;
      end
    end
  end

  // --------------------------------------------------------- the state
  always @(posedge clk or negedge reset_n) begin
    if (!reset_n) begin
      ph_lvl <= 4'h0; ph_dir <= 4'hF; mode <= 0; setup <= 0; error <= 0; pidx <= 0;
    end else begin
      if (all_err != 0 && error == 0) error <= all_err;      // the first error holds
      if (wr_a) case (rs)
        3'd3: begin param[pidx] <= wdata; pidx <= pidx + 1'b1; end
        3'd4: begin ph_dir <= wdata[7:4]; ph_lvl <= wdata[3:0]; end
        3'd5: setup <= wdata & 8'h7F;                        // bit 7 reads 0 (p. 8)
        3'd6: begin mode <= mode & ~wdata & 8'hBF; pidx <= 0; end
        3'd7: mode <= (mode | wdata) & 8'hBF;
        default: ;                                           // data, mark, CRC: the FIFO
      endcase
      if (rd_a) case (rs)
        3'd2: error <= all_err;                              // cleared on read (an error this clock stays)
        3'd3: pidx <= pidx + 1'b1;
        default: ;
      endcase
      if (wc_err != 0) mode[3] <= 1'b0;                      // ACTION "cleared by an error on write only" (p. 9)
    end
  end

  // ---------------------------------------------------------- the pins
  assign ph_out   = ph_lvl;
  assign ph_oe    = ph_dir;
  assign enbl1_n  = !mode[1];
  assign enbl2_n  = !mode[2];
  assign motoen_n = !mode[7];
  assign hdsel    = mode[5];
  assign sel35    = setup[1];
  assign wrdata   = (setup[5] ? (wpul == 0) : wrd_m) ^ setup[0];
  assign wrreq_n  = !iw_on;
  assign dat1byte = hshake[7];

endmodule
