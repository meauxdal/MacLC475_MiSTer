// tb_lc475_swim2.v - lc475_swim2 held to the SWIM2 ERS (Rev 3.2, 7/31/96).
// Its read and write tests are se30_swim's ISM tests (the SE/30 core's
// sim/swim/tb_se30_swim.v, parts 17 and 18) with the ERS's changes: the
// fixed windows, the whole-clock write cells, the 5-clock pulse, the
// eight-register bus with R/W.
//
//    1. reset: mode 0 (reads $40), setup 0, error 0, phases $F0; the
//       handshake idle; the pins
//    2. the parameter RAM: four entries, the index reset by a mode-zeros
//       write and wrapping (p. 6)
//    3. phases: directions and levels, inputs read from the pins (p. 7)
//    4. the mode register by write-zeros and write-ones, status reading it
//       with bit 6 set; the pins Enabl1/, Enabl2/, Motoen/, Hedsel (pp. 9-10)
//    5. setup: bit 7 reads 0; 3.5sel; handshake bits 2 and 3 RDDATA and
//       SENSE (pp. 8-9); Data without ACTION reads zero (p. 4)
//    6. the MFM read windows (p. 17): 22 too short, 23 and 39 a 2-unit
//       cell, 40 and 54 a 3, 55 and 71 a 4, 72 too long, the same after a
//       3-unit cell; no error while hunting
//    7. the CSM, the field reads, CRC, the FIFO and its errors (se30_swim's
//       17, unchanged), and too short (bit 4) and too long (bit 5) once
//       locked
//    8. the MFM write path: the FIFO, the ROM-style sector write decoded
//       from WRDATA - intervals of exactly 31, 47 and 63 clocks (p. 16),
//       5-clock pulses, the marks, the data, the CRC; underrun and overrun
//       clearing ACTION; level changes without the IBM option; setup bit 0
//       inverting WRDATA; setup bit 3 halving the clock
//    9. GCR (ISM spec 5.2; the ROM's Setup $44): a GCR stream of self-sync
//       FFs, D5 AA 96, nibbles and DE AA read through the Data register
//       as the ROM's $40871E24 reads it - framed on the leading 1, the
//       drive's RD pulses (both edges transitions with setup bit 5 clear)
//       and level changes alike, 32-clock cells and 2-us cells; no errors;
//       a GCR write: every interval 31, 63 or 94 clocks (p. 16), the bits
//       back from them, WRDATA level changes
//
// The bus: one access is sel with a one-clock strobe; rw = 1 reads.
// c16_en is tied high: one clock is one Clockin (15.6672 MHz).  The flux
// is RDDATA directly: an 8-clock low pulse at each 1 (the SuperDrive's
// RD), its trailing edge the transition with the IBM option.

`timescale 1ns/1ps

module tb_lc475_swim2;

  reg clk = 0;
  always #31.9149 clk = ~clk;              // 15.6672 MHz
  reg reset_n = 0;

  reg        sel = 0, strobe = 0, rw = 1;
  reg  [2:0] rs = 0;
  reg  [7:0] wdata = 8'hA5;
  wire [7:0] rdata;
  wire [3:0] ph_out, ph_oe;
  reg  [3:0] ph_ext = 4'b1010;
  wire [3:0] ph_pin = (ph_oe & ph_out) | (~ph_oe & ph_ext);
  wire       enbl1_n, enbl2_n, motoen_n, hdsel, sel35, wrdata, wrreq_n, dat1byte;
  reg        flux_n = 1;
  reg        sense = 1;

  lc475_swim2 swim (
    .clk(clk), .c16_en(1'b1), .reset_n(reset_n),
    .sel(sel), .strobe(strobe), .rw(rw), .rs(rs), .wdata(wdata), .rdata(rdata),
    .ph_out(ph_out), .ph_oe(ph_oe), .ph_in(ph_pin),
    .enbl1_n(enbl1_n), .enbl2_n(enbl2_n), .motoen_n(motoen_n), .hdsel(hdsel), .sel35(sel35),
    .rddata(flux_n), .sense(sense), .wrdata(wrdata), .wrreq_n(wrreq_n), .dat1byte(dat1byte));

  integer checks = 0, fails = 0;
  task check(input cond, input [8*88-1:0] what, input integer got, input integer want);
    begin
      checks = checks + 1;
      if (cond) $display("pass %0s: %0h", what, got);
      else begin fails = fails + 1; $display("FAIL %0s: got %0h, want %0h", what, got, want); end
    end
  endtask

  // -------------------------------------------------------- bus access
  reg [7:0] q;
  integer cyc = 0, t_latch = 0;
  always @(posedge clk) cyc <= cyc + 1;
  task access(input r, input [2:0] a, input [7:0] d);
    begin
      @(posedge clk); #1 rs = a; rw = r; wdata = d; sel = 1;
      @(posedge clk); @(posedge clk);
      #1 strobe = 1;
      @(posedge clk);
      q = rdata; t_latch = cyc;
      #1 strobe = 0; sel = 0; rw = 1; wdata = 8'hA5;
    end
  endtask
  task rd(input [2:0] a);               begin access(1'b1, a, 8'hA5); end endtask
  task wr(input [2:0] a, input [7:0] d); begin access(1'b0, a, d); end endtask

  // ------------------------------------------------------ the MFM stream
  reg        mb [0:8191];
  reg        md [0:8191];
  integer    mn;
  task m_clear;  begin mn = 0; end endtask
  task m_byte(input [7:0] v, input mark);
    integer b;
    for (b = 7; b >= 0; b = b - 1) begin mb[mn] = v[b]; md[mn] = mark && b == 2; mn = mn + 1; end
  endtask
  task m_zeros(input integer n);
    integer b;
    for (b = 0; b < n; b = b + 1) begin mb[mn] = 0; md[mn] = 0; mn = mn + 1; end
  endtask
  // cell k of 1 us at clock floor(k x 15.6672), a 1 an 8-clock low pulse
  task m_play;
    integer i, t0, half;
    reg prev, cbit;
    begin
      prev = 0; t0 = cyc;
      for (i = 0; i < 2 * mn; i = i + 1) begin
        half = i % 2;
        cbit = half ? mb[i / 2] : (!prev && !mb[i / 2] && !md[i / 2]);
        if (half) prev = mb[i / 2];
        while (cyc < t0 + (i * 156672) / 10000) @(posedge clk);
        if (cbit) begin #1 flux_n = 0; repeat (8) @(posedge clk); #1 flux_n = 1; end
      end
    end
  endtask
  function [15:0] crc_b(input [15:0] c, input [7:0] d);
    integer k;
    reg [15:0] r;
    begin
      r = c;
      for (k = 7; k >= 0; k = k - 1) r = {r[14:0], 1'b0} ^ ((r[15] ^ d[k]) ? 16'h1021 : 16'h0000);
      crc_b = r;
    end
  endfunction
  reg  [7:0] fb [0:599];
  task m_field(input integer n, input crc_bad);
    integer k;
    reg [15:0] c;
    begin
      m_zeros(96);
      c = 16'hFFFF;
      for (k = 0; k < 3; k = k + 1) begin m_byte(8'hA1, 1); c = crc_b(c, 8'hA1); end
      for (k = 0; k < n; k = k + 1) begin m_byte(fb[k], 0); c = crc_b(c, fb[k]); end
      m_byte(c[15:8], 0); m_byte(c[7:0] ^ (crc_bad ? 8'h01 : 8'h00), 0);
    end
  endtask
  // a field read's set-up: error read, write and ACTION off, Clear FIFO
  // on and off, error read, ACTION
  task ism_arm;
    begin rd(2); wr(6, 8'h18); wr(7, 8'h01); wr(6, 8'h01); rd(2); wr(7, 8'h08); end
  endtask
  reg [7:0] hs, mv, er;
  task ism_get(input integer limit);
    integer t;
    begin
      t = cyc; hs = 8'h00;
      while (!hs[7] && cyc - t < limit) begin rd(7); hs = q; end
      rd(1); mv = q;
    end
  endtask
  reg  [2:0] last_cls = 0;
  integer    ncls = 0;
  always @(posedge clk) if (swim.cell_ok) begin last_cls <= swim.ccls; ncls <= ncls + 1; end
  task edge_now;
    begin #1 flux_n = 0; repeat (8) @(posedge clk); #1 flux_n = 1; end
  endtask
  task gap_then_edge(input integer gap);
    begin repeat (gap - 8) @(posedge clk); edge_now; end
  endtask
  task ism_band(input integer pre, input integer x, output integer cls);
    begin
      wr(6, 8'h08); rd(2); wr(7, 8'h08);
      repeat (20) @(posedge clk);
      ncls = 0;
      edge_now; gap_then_edge(pre); gap_then_edge(x);
      repeat (3) @(posedge clk);
      cls = (ncls == 2) ? last_cls : 7;
      rd(2); er = q;
      wr(6, 8'h08);
    end
  endtask

  // ------------------------------------------------------ the write side
  integer tr [0:16383];
  integer ntr = 0, pw_bad = 0, t_edge = 0, n_edges = 0, pw = 5;
  reg     tlog = 0, ibm = 1, inv = 0, wrdata_q = 0;
  always @(posedge clk) begin
    wrdata_q <= wrdata;
    if (tlog) begin
      if (wrdata !== wrdata_q) n_edges = n_edges + 1;
      if (ibm) begin
        if (wrdata_q == !inv && wrdata == inv) begin if (ntr < 16384) tr[ntr] = cyc; ntr = ntr + 1; t_edge = cyc; end
        if (wrdata_q == inv && wrdata == !inv && cyc - t_edge != pw) pw_bad = pw_bad + 1;
      end else if (wrdata !== wrdata_q) begin if (ntr < 16384) tr[ntr] = cyc; ntr = ntr + 1; end
    end
  end
  // intervals as units: exactly 31, 47, 63 clocks (p. 16)
  reg     cl [0:131071];
  integer ncl, ivbad;
  task tr_cells;
    integer k, d, u, j;
    begin
      ncl = 1; ivbad = 0; cl[0] = 1;
      for (k = 1; k < ntr; k = k + 1) begin
        d = tr[k] - tr[k-1];
        u = (d == 31) ? 2 : (d == 47) ? 3 : (d == 63) ? 4 : 0;
        if (u == 0) ivbad = ivbad + 1;
        else begin
          for (j = 1; j < u; j = j + 1) begin cl[ncl] = 0; ncl = ncl + 1; end
          cl[ncl] = 1; ncl = ncl + 1;
        end
      end
    end
  endtask
  function [15:0] cw16(input integer at);
    integer j;
    begin cw16 = 0; for (j = 0; j < 16; j = j + 1) cw16 = {cw16[14:0], (at + j < ncl) ? cl[at + j] : 1'b0}; end
  endfunction
  function [7:0] mbyte(input integer at);
    integer j;
    begin mbyte = 0; for (j = 0; j < 8; j = j + 1) mbyte = {mbyte[6:0], (at + 2*j + 1 < ncl) ? cl[at + 2*j + 1] : 1'b0}; end
  endfunction
  function integer find4489(input integer from);
    integer j;
    begin find4489 = -1; for (j = ncl - 16; j >= from; j = j - 1) if (cw16(j) == 16'h4489) find4489 = j; end
  endfunction
  task iw_byte(input [2:0] a, input [7:0] v);
    integer t;
    begin
      t = cyc; rd(7);
      while (!q[7] && cyc - t < 4000) rd(7);
      hs = q;
      repeat (10) @(posedge clk);
      wr(a, v);
    end
  endtask
  task iw_arm;
    begin
      wr(4, 8'hF5); rd(2); wr(6, 8'h18); wr(7, 8'h10);
      wr(7, 8'h01); wr(6, 8'h01); rd(2);
    end
  endtask
  // ------------------------------------------------------ GCR streams
  reg        gbit [0:1023];
  integer    gn, gcyc0;
  reg [7:0]  gnib [0:4];
  reg [63:0] gw;
  reg        gwb [0:1023];
  integer    ngw;
  reg        found, glevel;
  initial begin gnib[0] = 8'h96; gnib[1] = 8'hB5; gnib[2] = 8'hFF; gnib[3] = 8'hE7; gnib[4] = 8'h9A; end
  task g_byte(input [7:0] v);
    integer b2;
    for (b2 = 7; b2 >= 0; b2 = b2 - 1) begin gbit[gn] = v[b2]; gn = gn + 1; end
  endtask
  task g_zero(input integer n2);
    integer b2;
    for (b2 = 0; b2 < n2; b2 = b2 + 1) begin gbit[gn] = 0; gn = gn + 1; end
  endtask
  // cell k at clock floor(k x cell/10000); a 1 an 8-clock low pulse, or a level change
  task g_play(input integer cellx, input lvl);
    integer i2, t0g;
    begin
      t0g = cyc;
      for (i2 = 0; i2 < gn; i2 = i2 + 1) begin
        while (cyc < t0g + (i2 * cellx) / 10000) @(posedge clk);
        if (gbit[i2]) begin
          if (lvl) begin #1 flux_n = !flux_n; end
          else begin #1 flux_n = 0; repeat (8) @(posedge clk); #1 flux_n = 1; end
        end
      end
      #1 flux_n = 1;
    end
  endtask
  // the ROM's GCR read ($40871E24): arm, then bytes through Data; find D5
  // AA 96, then the nibbles and DE AA must follow
  reg [7:0] gr [0:255];
  integer   ngr;
  task gcr_read(input integer cellx, input lvl);
    integer j2;
    begin
      ngr = 0;
      fork
        g_play(cellx, lvl);
        begin
          rd(2); wr(6, 8'h18); wr(7, 8'h01); wr(6, 8'h01); rd(2); wr(7, 8'h08);
          j2 = cyc;
          while (cyc - j2 < (gn + 8) * cellx / 10000 && ngr < 256) begin
            rd(7);
            if (q[7]) begin rd(0); gr[ngr] = q; ngr = ngr + 1; end
          end
        end
      join
      found = 0; bad = 0;
      for (j2 = 0; j2 + 12 <= ngr && !found; j2 = j2 + 1)
        if (gr[j2] == 8'hD5 && gr[j2+1] == 8'hAA && gr[j2+2] == 8'h96) begin
          found = 1;
          for (k = 0; k < 5; k = k + 1) if (gr[j2+3+k] != gnib[k]) bad = bad + 1;
          if (gr[j2+8] != 8'hDE || gr[j2+9] != 8'hAA) bad = bad + 1;
        end
      wr(6, 8'h08);
    end
  endtask
  integer k;

  reg  [7:0] dfield [0:511];
  reg [15:0] wcrc;
  integer    m0, t_act, i, k2, b, bad, cls, n;

  initial begin
    repeat (10) @(posedge clk); #1 reset_n = 1;
    repeat (3) @(posedge clk);

    // ---- 1. reset
    $display("---- 1. reset");
    rd(6); check(q == 8'h40, "mode 0, status reads it with bit 6 set", q, 8'h40);
    rd(5); check(q == 8'h00, "setup 0", q, 8'h00);
    rd(2); check(q == 8'h00, "error 0", q, 8'h00);
    rd(4); check(q == 8'hF0, "phases: all outputs at zero ($F0)", q, 8'hF0);
    rd(7); check(q == 8'h0E, "handshake: FIFO empty, CRC not zero, SENSE and RDDATA high", q, 8'h0E);
    check(enbl1_n && enbl2_n && motoen_n && !hdsel && !sel35 && wrreq_n, "pins: enables, Motoen/ and /WRREQ high", {enbl1_n, enbl2_n, motoen_n, wrreq_n}, 4'hF);

    // ---- 2. the parameter RAM
    $display("---- 2. the parameter RAM (p. 6)");
    wr(6, 8'h00);
    wr(3, 8'h97); wr(3, 8'h11); wr(3, 8'h57); wr(3, 8'h22);
    wr(3, 8'h99);                                        // a fifth write: entry 0 again
    wr(6, 8'h00);
    rd(3); b = q; rd(3); b = {b, q}; rd(3); b = {b[15:0], q}; rd(3); b = {b[23:0], q};
    check(b == 32'h99115722, "four entries, the index reset by $6 and wrapping", b, 32'h99115722);
    check(swim.param[0][7:4] == 4'h9 && swim.param[2][7:4] == 4'h5, "  Late (0) and Early (2) nibbles", {swim.param[0][7:4], swim.param[2][7:4]}, 8'h95);

    // ---- 3. phases
    $display("---- 3. phases (p. 7)");
    wr(4, 8'hF5); rd(4);
    check(q == 8'hF5 && ph_out == 4'h5 && ph_oe == 4'hF, "all outputs: $F5", q, 8'hF5);
    wr(4, 8'h35); rd(4);
    check(q == 8'h39, "lines 2-3 inputs: read from the pins (ext 10), lines 0-1 the levels (01)", q, 8'h39);
    wr(4, 8'hF0);

    // ---- 4. the mode register
    $display("---- 4. mode, status, the pins (pp. 9-10)");
    wr(7, 8'h82); rd(6);
    check(q == 8'hC2, "write-ones $82: status $C2", q, 8'hC2);
    check(!enbl1_n && enbl2_n && !motoen_n, "  Enabl1/ and Motoen/ low", {enbl1_n, enbl2_n, motoen_n}, 3'b010);
    wr(6, 8'h80);
    check(!enbl1_n && motoen_n, "write-zeros $80: Motoen/ high, Enabl1/ not gated by it", {enbl1_n, motoen_n}, 2'b01);
    wr(7, 8'h24); rd(6);
    check(q == 8'h66 && !enbl2_n && hdsel, "$24: drive 2, side 1 on Hedsel", q, 8'h66);
    wr(6, 8'hFF); rd(6);
    check(q == 8'h40, "write-zeros $FF: all clear", q, 8'h40);

    // ---- 5. setup, the handshake's lines, Data without ACTION
    $display("---- 5. setup, handshake lines, Data without ACTION (pp. 4, 8-9)");
    wr(5, 8'hFF); rd(5);
    check(q == 8'h7F && sel35, "setup $FF reads $7F (bit 7 0), 3.5sel high", q, 8'h7F);
    wr(5, 8'h00);
    sense = 0; rd(7);
    check(q[3] == 0 && q[2] == 1, "handshake bit 3 SENSE, bit 2 RDDATA", q, 8'h06);
    sense = 1; #1 flux_n = 0; rd(7); #1 flux_n = 1;
    check(q[3] == 1 && q[2] == 0, "  RDDATA low", q, 8'h0A);
    rd(0); check(q == 8'h00, "Data without ACTION reads zero", q, 8'h00);

    // ---- 6. the windows
    $display("---- 6. the MFM read windows (p. 17), hunting");
    wr(5, 8'h20);                                        // IBM mode
    bad = 0;
    ism_band(31, 22, cls); check(cls == 0 && er == 0, "22: too short, hunting: no error", cls, 0);
    ism_band(31, 23, cls); check(cls == 2 && er == 0, "23: 2 units", cls, 2);
    ism_band(31, 39, cls); check(cls == 2, "39: 2 units", cls, 2);
    ism_band(31, 40, cls); check(cls == 3, "40: 3 units", cls, 3);
    ism_band(31, 54, cls); check(cls == 3, "54: 3 units", cls, 3);
    ism_band(31, 55, cls); check(cls == 4, "55: 4 units", cls, 4);
    ism_band(31, 71, cls); check(cls == 4 && er == 0, "71: 4 units", cls, 4);
    ism_band(31, 72, cls); check(cls == 7 && er == 0, "72: too long, hunting: no error", cls, 7);
    ism_band(47, 39, cls); check(cls == 2, "after a 3-unit cellx, the same: 39 2 units", cls, 2);
    ism_band(47, 40, cls); check(cls == 3, "  40: 3 units", cls, 3);
    ism_band(63, 55, cls); check(cls == 4, "after a 4-unit cellx: 55 4 units", cls, 4);

    // ---- 7. the CSM, the fields, the FIFO
    $display("---- 7. the CSM, field reads, CRC, the FIFO and errors");
    m_clear; m_byte(8'h4E, 0); m_zeros(64); m_byte(8'hA1, 1); m_byte(8'hA1, 1); m_byte(8'hFE, 0); m_byte(8'h4E, 0); m_byte(8'h4E, 0);
    ism_arm; m_play; repeat (40) @(posedge clk);
    rd(7);
    check(q[7] == 0, "63 minimum cells, then A1: no lock", q, 8'h00);
    m_clear; m_byte(8'h4E, 0); m_zeros(65); m_byte(8'hA1, 1); m_byte(8'hA1, 1); m_byte(8'hFE, 0); m_byte(8'h4E, 0); m_byte(8'h4E, 0);
    ism_arm; m_play; repeat (40) @(posedge clk);
    rd(7); hs = q; rd(1); mv = q;
    check(hs[7] && hs[6] && hs[0] && mv == 8'hA1 && dat1byte, "64: locked - two bytes, the head a mark, Dat1byte high", {hs, mv}, 16'hC1A1);
    m_clear; m_zeros(96); m_byte(8'h80, 0); m_byte(8'h4E, 0); m_byte(8'h4E, 0);
    m_zeros(96); m_byte(8'hA1, 1); m_byte(8'hFE, 0); m_byte(8'h4E, 0);
    ism_arm; m_play; repeat (40) @(posedge clk);
    rd(1); mv = q; rd(1);
    check(mv == 8'hA1 && q == 8'hFE, "a non-mark byte after a sync: back to hunting; then A1 FE", {mv, q}, 16'hA1FE);
    m_clear; m_byte(8'h4E, 0); m_zeros(65); m_byte(8'hA1, 1);
    ism_arm; m_play; repeat (200) @(posedge clk);
    rd(2); er = q;
    check(er == 8'h20, "locked, then a quiet line: too long (bit 5)", er, 8'h20);
    m_clear; m_byte(8'h4E, 0); m_zeros(65); m_byte(8'hA1, 1);
    ism_arm; m_play; gap_then_edge(20); repeat (20) @(posedge clk);
    rd(2); er = q;
    check(er == 8'h10, "locked, then a 20-clock interval: too short (bit 4)", er, 8'h10);
    m_clear; m_byte(8'h4E, 0); m_zeros(20);
    ism_arm; m_play; repeat (200) @(posedge clk);
    rd(2); er = q;
    check(er == 8'h00, "hunting, then a quiet line: no error", er, 8'h00);

    m_clear;
    for (k2 = 0; k2 < 4; k2 = k2 + 1) m_byte(8'h4E, 0);
    fb[0] = 8'hFE; fb[1] = 8'd37; fb[2] = 8'd1; fb[3] = 8'd11; fb[4] = 8'h02;
    m_field(5, 0);
    for (k2 = 0; k2 < 22; k2 = k2 + 1) m_byte(8'h4E, 0);
    fb[0] = 8'hFB;
    for (k2 = 1; k2 <= 512; k2 = k2 + 1) fb[k2] = (k2 * 7 + 3) & 8'hFF;
    m_field(513, 0);
    for (k2 = 0; k2 < 8; k2 = k2 + 1) m_byte(8'h4E, 0);
    bad = 0; b = 0;
    fork
      m_play;
      begin
        ism_arm;
        for (k2 = 0; k2 < 4; k2 = k2 + 1) begin
          ism_get(20000);
          if (mv != ((k2 < 3) ? 8'hA1 : 8'hFE) || hs[0] != (k2 < 3)) bad = bad + 1;
        end
        for (k2 = 1; k2 < 5; k2 = k2 + 1) begin
          ism_get(2000);
          if (mv != ((k2 == 1) ? 8'd37 : (k2 == 2) ? 8'd1 : (k2 == 3) ? 8'd11 : 8'h02) || hs[0]) bad = bad + 1;
        end
        ism_get(2000);
        ism_get(2000); b = hs;
        rd(2); er = q;
        check(bad == 0, "address field: A1 A1 A1 (marks) FE 25 01 0B 02", bad, 0);
        check((b & 8'h22) == 0 && er == 0, "  CRC zero at CRC 2, no error", b, 8'h00);
        ism_arm; bad = 0;
        for (k2 = 0; k2 < 4; k2 = k2 + 1) begin ism_get(20000); if (mv != ((k2 < 3) ? 8'hA1 : 8'hFB)) bad = bad + 1; end
        for (k2 = 1; k2 <= 512; k2 = k2 + 1) begin ism_get(2000); if (mv != fb[k2] || hs[0]) bad = bad + 1; end
        ism_get(2000); ism_get(2000); b = hs;
        rd(2); er = q;
        check(bad == 0, "data field: A1 A1 A1 FB and 512 bytes", bad, 0);
        check((b & 8'h22) == 0 && er == 0, "  CRC zero at CRC 2, no error", b, 8'h00);
      end
    join
    wr(6, 8'h18);

    m_clear; m_byte(8'h4E, 0);
    fb[0] = 8'hFE; fb[1] = 8'd2; fb[2] = 8'd0; fb[3] = 8'd5; fb[4] = 8'h02;
    m_field(5, 1); m_byte(8'h4E, 0); m_byte(8'h4E, 0);
    fork
      m_play;
      begin
        ism_arm;
        for (k2 = 0; k2 < 9; k2 = k2 + 1) ism_get(20000);
        ism_get(2000); b = hs;
        check(b[1] == 1, "a wrong CRC byte: handshake bit 1 at CRC 2", b, 8'h02);
      end
    join
    rd(2);
    m_clear; m_zeros(96); m_byte(8'hA1, 1); m_byte(8'hA1, 1); m_byte(8'hA1, 1); m_byte(8'hFE, 0); m_byte(8'h4E, 0);
    ism_arm; m_play;
    rd(7); hs = q;
    check(hs[7:6] == 2'b11 && hs[0], "unread: two bytes held, the head a mark", hs, 8'hC1);
    rd(2); er = q;
    check(er[0] == 1, "  full and not read (error bit 0)", er, 8'h01);
    rd(0); mv = q; rd(2); er = q;
    check(mv == 8'hA1 && er == 8'h02, "a mark read through Data: error bit 1", {mv, er}, 16'hA102);
    rd(1); rd(1); rd(2); er = q;
    check(er == 8'h04, "a read while empty: error bit 2", er, 8'h04);
    m_clear; m_zeros(96); m_byte(8'hA1, 1); m_byte(8'hFE, 0);
    ism_arm; m_play;
    rd(0); repeat (200) @(posedge clk);
    rd(2); er = q;
    check(er == 8'h02, "the first error holds the register", er, 8'h02);
    rd(2); er = q;
    check(er == 0, "  the read cleared it", er, 0);
    m_clear; m_zeros(96); m_byte(8'hA1, 1); m_byte(8'hFE, 0); m_byte(8'h4E, 0);
    ism_arm; m_play;
    wr(7, 8'h01); rd(7); hs = q;
    check(hs[7] == 0, "Clear FIFO set: empty", hs, 8'h00);
    wr(6, 8'h09);
    m_clear; m_zeros(96); m_byte(8'hA1, 1); m_byte(8'hFE, 0); m_byte(8'h4E, 0);
    m_play; rd(7); hs = q;
    check(hs[7] == 0, "ACTION off: nothing read", hs, 8'h00);
    rd(2);

    // ---- 8. the write path
    $display("---- 8. the MFM write path (pp. 6-9, 16)");
    wr(6, 8'h18);
    iw_arm;
    rd(7); hs = q;
    check(hs[7:6] == 2'b11 && wrreq_n, "write mode: two places, /WRREQ high before ACTION", hs, 8'hC0);
    wr(0, 8'h00); rd(7); hs = q;
    check(hs[7:6] == 2'b10, "  one byte in: one place", hs, 8'h80);
    wr(0, 8'h00); rd(7); hs = q;
    check(hs[7:6] == 2'b00, "  two bytes in: none", hs, 8'h00);
    wr(0, 8'h00); rd(2); er = q;
    check(er == 8'h04, "  a third: written while full (error bit 2)", er, 8'h04);
    wr(2, 8'h00); rd(2); er = q;
    check(er == 0, "  Write CRC with ACTION low: no entry", er, 0);
    wr(6, 8'h10);
    wr(7, 8'h08); @(posedge clk); #1;
    check(wrreq_n == 1, "ACTION in read mode: /WRREQ high", wrreq_n, 1);
    wr(6, 8'h08);

    for (k2 = 0; k2 < 512; k2 = k2 + 1) dfield[k2] = (k2 * 7 + 3) & 8'hFF;
    dfield[0] = 8'hA1; dfield[1] = 8'hC2; dfield[2] = 8'h00; dfield[3] = 8'hFF;
    wcrc = 16'hFFFF;
    for (k2 = 0; k2 < 3; k2 = k2 + 1) wcrc = crc_b(wcrc, 8'hA1);
    wcrc = crc_b(wcrc, 8'hFB);
    for (k2 = 0; k2 < 512; k2 = k2 + 1) wcrc = crc_b(wcrc, dfield[k2]);
    ibm = 1; inv = 0; pw = 5; ntr = 0; pw_bad = 0; n_edges = 0;
    iw_arm;
    wr(0, 8'h00); wr(0, 8'h00);
    #1 tlog = 1;
    wr(7, 8'h08); t_act = t_latch;
    @(posedge clk); #1;
    check(wrreq_n == 0, "ACTION in write mode: /WRREQ low", wrreq_n, 0);
    rd(7); hs = q;
    check(hs[7:6] == 2'b10, "  the first byte taken at ACTION: one place", hs, 8'h80);
    for (k2 = 0; k2 < 10; k2 = k2 + 1) iw_byte(0, 8'h00);
    for (k2 = 0; k2 < 3; k2 = k2 + 1) iw_byte(1, 8'hA1);
    iw_byte(0, 8'hFB);
    for (k2 = 0; k2 < 512; k2 = k2 + 1) iw_byte(0, dfield[k2]);
    iw_byte(2, 8'h00);
    for (k2 = 0; k2 < 4; k2 = k2 + 1) iw_byte(0, 8'h4E);
    b = hs;
    wr(6, 8'h18); @(posedge clk); #1;
    check(b[5] == 0, "  no error after the last byte", b, 0);
    check(wrreq_n == 1, "  write mode off: /WRREQ high", wrreq_n, 1);
    n = ntr; repeat (200) @(posedge clk);
    check(ntr == n, "  WRDATA quiet after it", ntr - n, 0);
    #1 tlog = 0;
    rd(2); er = q;
    check(er == 0, "  the error register 0", er, 0);
    check(pw_bad == 0 && n_edges == 2 * ntr, "  every transition a 5-clock low pulse (p. 16)", pw_bad, 0);
    check(ntr > 0 && tr[0] - t_act >= 31 && tr[0] - t_act <= 33, "  the first transition 31 clocks after ACTION", tr[0] - t_act, 32);
    tr_cells;
    check(ivbad == 0, "  every interval exactly 31, 47 or 63 clocks", ivbad, 0);
    check(ntr > 91 && tr[90] - tr[0] == 2790, "  the sync's 90 2-unit intervals: 2790 clocks", tr[90] - tr[0], 2790);
    m0 = find4489(0);
    bad = 0;
    for (k2 = m0 - 160; k2 < m0; k2 = k2 + 1) if (m0 < 160 || cl[k2] != ((k2 - m0) % 2 == 0)) bad = bad + 1;
    check(m0 > 0 && bad == 0, "  the sync: 10 x 00 before the first mark", bad, 0);
    check(cw16(m0 + 16) == 16'h4489 && cw16(m0 + 32) == 16'h4489, "  three A1s with the clock dropped ($4489)", cw16(m0 + 16), 16'h4489);
    check(mbyte(m0 + 48) == 8'hFB, "  then FB", mbyte(m0 + 48), 8'hFB);
    bad = 0;
    for (k2 = 0; k2 < 512; k2 = k2 + 1) if (mbyte(m0 + 64 + 16 * k2) != dfield[k2]) bad = bad + 1;
    check(bad == 0, "  the 512 bytes", bad, 0);
    check({mbyte(m0 + 64 + 16 * 512), mbyte(m0 + 80 + 16 * 512)} == wcrc, "  the CRC over A1 A1 A1 FB and the data",
          {mbyte(m0 + 64 + 16 * 512), mbyte(m0 + 80 + 16 * 512)}, wcrc);
    check(mbyte(m0 + 96 + 16 * 512) == 8'h4E, "  then 4E", mbyte(m0 + 96 + 16 * 512), 8'h4E);
    check(find4489(m0 + 48) == -1, "  no clock dropped after the marks", find4489(m0 + 48), -1);

    iw_arm;
    wr(0, 8'h00); wr(0, 8'h00); wr(7, 8'h08);
    iw_byte(0, 8'h4E); iw_byte(0, 8'h4E);
    repeat (6 * 251) @(posedge clk);
    rd(6); b = q; @(posedge clk); #1;
    check(b[3] == 0 && wrreq_n == 1, "an underrun clears ACTION and raises /WRREQ", {b[3], wrreq_n}, 1);
    rd(7); hs = q;
    check(hs[7:5] == 3'b111, "  the handshake: error, the FIFO shown empty", hs, 8'hE0);
    rd(2); er = q;
    check(er == 8'h01, "  error bit 0", er, 8'h01);
    wr(6, 8'h18);
    iw_arm;
    wr(0, 8'h00); wr(0, 8'h00); wr(7, 8'h08);
    wr(0, 8'h00); wr(0, 8'h00);
    rd(6); b = q;
    rd(2); er = q;
    check(er == 8'h04 && b[3] == 0 && wrreq_n == 1, "an overrun with ACTION: error bit 2, ACTION cleared", {er, b[3], wrreq_n}, 10'h011);
    wr(6, 8'h18);

    // level changes without the IBM option
    wr(5, 8'h00);
    ibm = 0; ntr = 0; n_edges = 0;
    iw_arm;
    wr(0, 8'h00); wr(0, 8'h00);
    #1 tlog = 1;
    wr(7, 8'h08);
    for (k2 = 0; k2 < 8; k2 = k2 + 1) iw_byte(0, 8'h00);
    wr(6, 8'h18);
    #1 tlog = 0;
    tr_cells;
    check(ntr > 40 && ivbad == 0 && tr[1] - tr[0] == 31, "Apple mode: WRDATA changes level, 31 clocks apart", tr[1] - tr[0], 31);

    // setup bit 0: positive pulses
    wr(5, 8'h21);
    @(posedge clk); #1;
    check(wrdata == 0, "setup bit 0: WRDATA idles low", wrdata, 0);
    ibm = 1; inv = 1; pw = 5; ntr = 0; pw_bad = 0; n_edges = 0;
    iw_arm;
    wr(0, 8'h00); wr(0, 8'h00);
    #1 tlog = 1;
    wr(7, 8'h08);
    for (k2 = 0; k2 < 8; k2 = k2 + 1) iw_byte(0, 8'h00);
    wr(6, 8'h18);
    #1 tlog = 0;
    tr_cells;
    check(ntr > 40 && ivbad == 0 && pw_bad == 0, "  5-clock high pulses, 31 clocks apart", pw_bad, 0);

    // setup bit 3: the clock halved
    wr(5, 8'h28);
    ibm = 1; inv = 0; pw = 10; ntr = 0; pw_bad = 0; n_edges = 0;
    iw_arm;
    wr(0, 8'h00); wr(0, 8'h00);
    #1 tlog = 1;
    wr(7, 8'h08);
    for (k2 = 0; k2 < 6; k2 = k2 + 1) iw_byte(0, 8'h00);
    wr(6, 8'h18);
    #1 tlog = 0;
    check(ntr > 20 && tr[1] - tr[0] == 62 && pw_bad == 0, "setup bit 3: intervals 62 clocks, pulses 10", tr[1] - tr[0], 62);
    rd(2);

    // ---- 9. GCR
    $display("---- 9. GCR (ISM spec 5.2, ERS pp. 16-17)");
    // the stream: 5 self-sync groups (FF then 00), D5 AA 96, nibbles, DE AA
    gn = 0;
    for (k2 = 0; k2 < 6; k2 = k2 + 1) begin g_byte(8'hFF); g_zero(2); end
    g_byte(8'hD5); g_byte(8'hAA); g_byte(8'h96);
    for (k2 = 0; k2 < 5; k2 = k2 + 1) g_byte(gnib[k2]);
    g_byte(8'hDE); g_byte(8'hAA); g_byte(8'hFF); g_byte(8'hFF);
    wr(5, 8'h44);                                        // the ROM's GCR setup
    gcr_read(320000, 0); check(bad == 0 && found, "32-clock cells, RD pulses: D5 AA 96, five nibbles, DE AA, framed", bad, 0);
    rd(2); er = q; check(er == 0, "  no error", er, 0);
    gcr_read(313344, 0); check(bad == 0 && found, "2-us cells (31.33 clocks), RD pulses", bad, 0);
    gcr_read(313344, 1); check(bad == 0 && found, "2-us cells, RD level changes", bad, 0);
    gcr_read(300000, 0); check(bad == 0 && found, "cells 4 % fast (30 clocks)", bad, 0);
    gcr_read(340000, 0); check(bad == 0 && found, "cells 6 % slow (34 clocks)", bad, 0);
    wr(6, 8'h18); rd(2);

    // a GCR write: the bits back from the intervals
    ibm = 0; inv = 0; ntr = 0; n_edges = 0;
    iw_arm;
    wr(0, 8'hFF); wr(0, 8'hD5);
    #1 tlog = 1;
    wr(7, 8'h08);
    iw_byte(0, 8'hAA); iw_byte(0, 8'h96); iw_byte(0, 8'hB5); iw_byte(0, 8'h9A); iw_byte(0, 8'hDE);
    iw_byte(0, 8'hAA); iw_byte(0, 8'hFF); iw_byte(0, 8'hFF); iw_byte(0, 8'hFF); iw_byte(0, 8'hFF);
    wr(6, 8'h18);
    #1 tlog = 0;
    rd(2); er = q;
    bad = 0; ngw = 0;
    for (k2 = 1; k2 < ntr; k2 = k2 + 1) begin
      b = tr[k2] - tr[k2-1];
      if (b == 31)      begin gwb[ngw] = 1; ngw = ngw + 1; end
      else if (b == 63) begin gwb[ngw] = 0; gwb[ngw+1] = 1; ngw = ngw + 2; end
      else if (b == 94) begin gwb[ngw] = 0; gwb[ngw+1] = 0; gwb[ngw+2] = 1; ngw = ngw + 3; end
      else bad = bad + 1;
    end
    gw = 0;
    for (k2 = 0; k2 < 55; k2 = k2 + 1) gw = {gw[62:0], (k2 < ngw) ? gwb[k2] : 1'b0};
    check(bad == 0 && ngw >= 55, "setup $44 writing: every interval 31, 63 or 94 clocks", bad, 0);
    // the first transition is FF's first 1; the bits after it are FF's other 7, then D5 AA 96 B5 9A DE (the
    // last bytes' bits may still be in flight when write mode ends)
    check(gw[54:0] == {7'h7F, 48'hD5AA96B59ADE}, "  the bits: FF D5 AA 96 B5 9A DE, MSB first", gw[54:0], {7'h7F, 48'hD5AA96B59ADE});
    check(er == 0 && n_edges == ntr, "  no error; WRDATA level changes (setup bit 5 clear)", er, 0);
    rd(2);
    if (fails == 0) $display("==== PASS: %0d checks", checks);
    else            $display("==== FAIL: %0d of %0d checks", fails, checks);
    $finish;
  end

  initial begin
    #2_000_000_000;
    $display("==== FAIL: bench timed out");
    $finish;
  end

endmodule
