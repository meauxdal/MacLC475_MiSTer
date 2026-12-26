// tb_lc475_floppy.v - the LC 475's floppy block (rtl/lc475_floppy.v), whole:
// an image on the SD card, loaded into SDRAM through the beat port it
// shares with the machine, turned into tracks, read and written through the
// SWIM2's registers the way the LC 475 ROM drives them, and written back to
// the card at the eject.
//
// WHAT THIS PROVES (+KIND=gcr: an 800K image; +KIND=mfm: a 1.44 MB image)
//   1. the mount: the loader reads the image and the disk counts as in
//   2. the drive's commands and status through the SWIM2's phase lines and
//      Hedsel: motor on, /READY, the step and its direction, MFM mode, /TK0
//   3. reading: the bytes from the SWIM2's FIFO over a revolution, dumped
//      for flp.py, which finds every sector of the track and checks each
//      against the image (both sides of cylinder 0, and of a later one)
//   4. writing: the ROM's way - the address field of the target sector
//      read, then write mode, the field from the FIFO under ACTION - and
//      the track read back at once (the drive's recording), and again after
//      a seek away and back (the decoder's commit to SDRAM, re-encoded)
//   5. the write-back (the SD writer's, at the commit and the eject's
//      flush): the card's image then equals the original with the one
//      sector replaced (flp.py sd).  The write ends as the ISM's does: the
//      FIFO runs dry, the underrun (error bit 0) clears ACTION
//   6. through it all, the machine's own beats on the shared port: a random
//      stream of reads and writes, each read checked against a shadow copy,
//      and the beat port's request held steady until its acknowledge
//
// THE BENCH
//   clk is clk_sys, 25 MHz.  The HPS model answers sd_rd and sd_wr as
//   hps_io does (512-byte blocks, sd_buff_addr the word, the even byte in
//   the low half).  The SDRAM model answers a beat in 3 to 8 clocks.
//   A register access is one clock of sel, as the IOSB gives it, every 12
//   clocks.  The drive's times are the real ones (600 ms spin-up), so a run
//   is long.  It runs in its output directory (run.sh), where flp.py has
//   put img.hex and wops.hex, and leaves the track dumps and sd.hex there.

`timescale 1ns/1ps

module tb_lc475_floppy;

  reg clk = 0;
  always #20 clk = ~clk;
  integer cyc = 0;
  always @(posedge clk) cyc <= cyc + 1;

  reg  pll_locked = 0;
  reg  sel = 0, write = 0;
  reg  [2:0] addr = 0;
  reg  [7:0] wdata = 0;
  wire [7:0] rdata;

  reg         img_mounted = 0;
  reg         write_en = 0;             // the OSD's Floppy Write
  reg  [63:0] img_size = 0;
  wire [31:0] sd_lba;
  wire        sd_rd, sd_wr;
  reg         sd_ack = 0;
  reg   [7:0] sd_buff_addr = 0;
  reg  [15:0] sd_buff_dout = 0;
  reg         sd_buff_wr = 0;
  wire [15:0] sd_buff_din;

  reg         cpu_req = 0, cpu_we = 0;
  reg  [26:2] cpu_addr = 0;
  reg   [3:0] cpu_be = 0;
  reg  [31:0] cpu_wdata = 0;
  wire        cpu_ack;
  wire [31:0] cpu_rdata;
  wire        beat_req, beat_we;
  wire [26:2] beat_addr;
  wire  [3:0] beat_be;
  wire [31:0] beat_wdata;
  reg         beat_ack = 0;
  reg  [31:0] beat_rdata = 0;
  reg         pend = 0;

  lc475_floppy dut (
    .clk(clk), .pll_locked(pll_locked), .mac_reset_n(1'b1),
    .sel(sel), .write(write), .addr(addr), .wdata(wdata), .rdata(rdata),
    .img_mounted(img_mounted), .img_size(img_size), .img_readonly(1'b0), .write_en(write_en),
    .sd_lba(sd_lba), .sd_rd(sd_rd), .sd_wr(sd_wr), .sd_ack(sd_ack),
    .sd_buff_addr(sd_buff_addr), .sd_buff_dout(sd_buff_dout), .sd_buff_wr(sd_buff_wr), .sd_buff_din(sd_buff_din),
    .sdram_sz(16'h8002), .init(!pll_locked),
    .cpu_req(cpu_req), .cpu_we(cpu_we), .cpu_addr(cpu_addr), .cpu_be(cpu_be), .cpu_wdata(cpu_wdata),
    .cpu_ack(cpu_ack), .cpu_rdata(cpu_rdata),
    .beat_req(beat_req), .beat_we(beat_we), .beat_addr(beat_addr), .beat_be(beat_be), .beat_wdata(beat_wdata),
    .beat_ack(beat_ack), .beat_rdata(beat_rdata), .beat_busy(pend), .beat_line_pending(1'b0));

  integer checks = 0, fails = 0;
  task check(input cond, input [8*72-1:0] what, input integer got);
    begin
      checks = checks + 1;
      if (cond) $display("pass %0s: %0d", what, got);
      else begin fails = fails + 1; $display("FAIL %0s: %0d", what, got); end
    end
  endtask

  // ------------------------------------------------------------ the SD card
  localparam integer MAXB = 1474560;
  reg  [7:0] card [0:MAXB-1];
  integer    size, k, w, sd_rd_n = 0, sd_wr_n = 0;
  initial begin : hps
    integer base, j;
    forever begin
      @(posedge clk);
      if (sd_rd || sd_wr) begin
        repeat (40) @(posedge clk);                       // Main's poll
        base = sd_lba * 512;
        if (sd_wr) begin
          sd_wr_n = sd_wr_n + 1;
          #1 sd_ack = 1;
          for (j = 0; j < 256; j = j + 1) begin
            @(posedge clk); #1 sd_buff_addr = j;
            @(posedge clk); @(posedge clk);
            if (base + 2 * j + 1 < size) begin
              card[base + 2 * j] = sd_buff_din[7:0]; card[base + 2 * j + 1] = sd_buff_din[15:8];
            end
          end
          @(posedge clk); #1 sd_ack = 0;
        end else begin
          sd_rd_n = sd_rd_n + 1;
          #1 sd_ack = 1;
          for (j = 0; j < 256; j = j + 1) begin
            @(posedge clk); #1 sd_buff_addr = j;
            sd_buff_dout = (base + 2 * j + 1 < size) ? {card[base + 2 * j + 1], card[base + 2 * j]} : 16'hEEEE;
            sd_buff_wr = 1;
            @(posedge clk); #1 sd_buff_wr = 0;
          end
          @(posedge clk); #1 sd_ack = 0;
        end
        repeat (4) @(posedge clk);
      end
    end
  end

  // ------------------------------------------------------------ the SDRAM
  localparam [26:2] IMG_W = 25'h0900000;                // byte 0x2400000
  reg  [31:0] img_mem [0:524287];
  reg  [31:0] cpu_mem [0:4095];
  reg  [31:0] shadow  [0:4095];
  integer     lat = 0, beat_err = 0, beats_dk = 0, beats_cpu = 0;
  reg         p_we;
  reg  [26:2] p_addr;
  reg   [3:0] p_be;
  reg  [31:0] p_wdata, old;
  initial for (k = 0; k < 4096; k = k + 1) begin cpu_mem[k] = 0; shadow[k] = 0; end
  always @(posedge clk) begin
    beat_ack <= 0;
    if (!pend && beat_req && !beat_ack) begin
      pend <= 1; p_we <= beat_we; p_addr <= beat_addr; p_be <= beat_be; p_wdata <= beat_wdata;
      lat <= 3 + ($random & 32'h7) % 6;
    end else if (pend) begin
      if (!beat_req || beat_addr != p_addr || beat_we != p_we) beat_err = beat_err + 1;
      if (lat > 1) lat <= lat - 1;
      else begin
        pend <= 0; beat_ack <= 1;
        if (p_addr >= IMG_W) begin
          beats_dk = beats_dk + 1;
          old = img_mem[p_addr - IMG_W];
        end else begin
          beats_cpu = beats_cpu + 1;
          old = cpu_mem[p_addr[13:2]];
        end
        beat_rdata <= old;
        if (p_we) begin
          if (p_be[3]) old[31:24] = p_wdata[31:24];
          if (p_be[2]) old[23:16] = p_wdata[23:16];
          if (p_be[1]) old[15:8]  = p_wdata[15:8];
          if (p_be[0]) old[7:0]   = p_wdata[7:0];
          if (p_addr >= IMG_W) img_mem[p_addr - IMG_W] = old; else cpu_mem[p_addr[13:2]] = old;
        end
      end
    end
  end

  // the machine's traffic on the same port
  integer cpu_bad = 0, cpu_n = 0, gap = 0;
  reg     cpu_on = 0;
  always @(posedge clk) begin
    if (cpu_req) begin
      if (cpu_ack) begin
        cpu_req <= 0; cpu_n = cpu_n + 1;
        if (!cpu_we && cpu_rdata !== shadow[cpu_addr[13:2]]) cpu_bad = cpu_bad + 1;
        gap <= ($random & 32'h1F);
      end
    end else if (gap > 0) gap <= gap - 1;
    else if (cpu_on) begin
      cpu_req <= 1; cpu_we <= $random; cpu_addr <= {13'd0, 10'd0, $random} & 25'h0FFF;
      cpu_be <= 4'hF; cpu_wdata <= $random;
    end
  end
  // the shadow takes a write when it is acknowledged
  always @(posedge clk) if (cpu_req && cpu_ack && cpu_we) shadow[cpu_addr[13:2]] <= cpu_wdata;

  // ------------------------------------------------------------ register access
  reg [7:0] q, hs;
  reg [7:0] mode_img = 0;
  task acc(input r, input [2:0] a, input [7:0] d);
    begin
      @(posedge clk); #1 sel = 1; write = !r; addr = a; wdata = d;
      @(posedge clk); q = rdata;
      #1 sel = 0; write = 0;
      repeat (10) @(posedge clk);
    end
  endtask
  task rd(input [2:0] a); acc(1'b1, a, 8'h00); endtask
  task wr(input [2:0] a, input [7:0] d); acc(1'b0, a, d); endtask

  // the drive: {SEL, CA2, CA1, CA0}; SEL is the SWIM2's Hedsel (mode bit 5)
  reg cur_sel = 0;
  task set_sel(input s);
    begin if (s) wr(7, 8'h20); else wr(6, 8'h20); cur_sel = s; end
  endtask
  task lines(input s, input ca2, input ca1, input ca0);
    begin set_sel(s); wr(4, {4'hF, 1'b0, ca2, ca1, ca0}); end
  endtask
  task cmd(input s, input ca1, input ca0, input ca2);
    begin
      lines(s, ca2, ca1, ca0);
      wr(4, {4'hF, 1'b1, ca2, ca1, ca0});
      wr(4, {4'hF, 1'b0, ca2, ca1, ca0});
    end
  endtask
  task status(input s, input ca2, input ca1, input ca0, output b);
    begin lines(s, ca2, ca1, ca0); rd(7); b = q[3]; end
  endtask
  task wait_ready(input integer limit_ms, output integer took_ms);
    reg b; integer t;
    begin
      t = cyc; b = 1;
      while (b && cyc - t < limit_ms * 25000) begin
        status(1'b1, 1'b1, 1'b1, 1'b0, b);              // $B /READY
        repeat (200) @(posedge clk);
      end
      took_ms = (cyc - t) / 25000;
      if (b) took_ms = -1;
    end
  endtask
  task step_to(input integer from, input integer to);
    integer i; reg b;
    begin
      cmd(1'b0, 1'b0, 1'b0, (to < from));               // $0/$1 direction (CA2 1 = outward)
      for (i = 0; i < ((to > from) ? to - from : from - to); i = i + 1) begin
        cmd(1'b0, 1'b0, 1'b1, 1'b0);                    // $4 step
        repeat (2500) @(posedge clk);                   // the step's 72 us
      end
    end
  endtask

  // ------------------------------------------------------------ the read
  integer fd;
  // a field read's set-up, as the ROM's: write and ACTION off, the FIFO
  // cleared, ACTION
  task arm; begin wr(6, 8'h18); wr(7, 8'h01); wr(6, 8'h01); rd(2); wr(7, 8'h08); end endtask
  reg mfm;
  reg [7:0] werr, wmid;
  task get(output [7:0] v, output m);
    integer t;
    begin
      t = cyc; hs = 0;
      while (!hs[7] && cyc - t < 200000) begin rd(7); hs = q; end
      m = hs[0];
      rd(mfm ? 3'd1 : 3'd0); v = q;
    end
  endtask
  // MFM: as the ROM reads, the chip is armed again after each address
  // field (its CRC), so the data field is found by a fresh search for its
  // mark - across a write's splice too, where a continuous read's byte
  // framing would slip
  task read_track(input s, input string name, input integer n);
    integer i, left; reg [7:0] v; reg m; reg [31:0] last;
    begin
      lines(s, 1'b1, 1'b0, 1'b0);                       // $1 / $3: RDDATA of side s
      fd = $fopen(name, "w");
      arm;
      last = 0; left = -1;
      for (i = 0; i < n; i = i + 1) begin
        get(v, m); $fdisplay(fd, "%02x %0d", v, m);
        last = {last[23:0], v};
        if (left > 0) left = left - 1;
        if (mfm && last == 32'hA1A1A1FE) left = 6;      // C H R N and the CRC
        if (left == 0) begin arm; left = -1; end
      end
      $fclose(fd);
      wr(6, 8'h08);
    end
  endtask

  // ------------------------------------------------------------ the write
  reg  [11:0] wops [0:2047];
  integer     nops;
  integer     wcyl, wside, wsec, wcode;
  // find the target's address field, then write the field from the FIFO
  task write_sector(output integer found);
    integer i, t; reg [7:0] v, h0, h1, h2, h3; reg m;
    begin
      lines(wside, 1'b1, 1'b0, 1'b0);
      arm;
      found = 0; t = cyc; h0 = 0; h1 = 0; h2 = 0; h3 = 0;
      while (!found && cyc - t < 25000 * 400) begin
        get(v, m);
        h0 = h1; h1 = h2; h2 = h3; h3 = v;
        if (!mfm && {h0, h1, h2} == 24'hD5AA96) begin        // D5 AA 96 track sector
          get(v, m);
          if (v == wcode) begin found = 1; for (i = 0; i < 5; i = i + 1) get(v, m); end   // side fmt ck DE AA
        end
        if (mfm && {h0, h1, h2, h3} == 32'hA1A1A1FE) begin    // A1 A1 A1 FE C H R N
          get(v, m); get(v, m); get(v, m);
          if (v == wcode) begin found = 1; for (i = 0; i < 3; i = i + 1) get(v, m); end    // N, the CRC
        end
      end
      if (found) begin
        wr(6, 8'h18); wr(7, 8'h10); wr(7, 8'h01); wr(6, 8'h01); rd(2);   // write mode, FIFO cleared
        wr(wops[0][10:8], wops[0][7:0]); wr(wops[1][10:8], wops[1][7:0]);
        wr(7, 8'h08);                                                   // ACTION
        for (i = 2; i < nops; i = i + 1) begin
          rd(7); while (!q[7]) rd(7);
          wr(wops[i][10:8], wops[i][7:0]);
        end
        rd(7); while (!q[6]) rd(7);                                     // the FIFO empty
        rd(2); wmid = q;                                                // (the read clears it)
        repeat (mfm ? 400 : 900) @(posedge clk);                         // the last byte out:
        rd(2); werr = q;                                                // the underrun ends it
        wr(6, 8'h18);
      end
    end
  endtask

  // ------------------------------------------------------------ the run
  reg [8*8-1:0] kind;
  integer took, found, i0, b;
  integer trk_we_n = 0;                 // cells recorded
  always @(posedge clk) if (dut.trk_we) trk_we_n <= trk_we_n + 1;
  reg bit_;
  initial begin
    mfm = $test$plusargs("MFM");
    if ($value$plusargs("WCYL=%d", wcyl)) ;
    if ($value$plusargs("WSIDE=%d", wside)) ;
    if ($value$plusargs("WSEC=%d", wsec)) ;
    if ($value$plusargs("WCODE=%d", wcode)) ;
    size = mfm ? 1474560 : 819200;
    $readmemh("img.hex", card, 0, size - 1);
    begin : load_ops
      integer f2, r; reg [15:0] x;
      f2 = $fopen("wops.hex", "r");
      r = $fscanf(f2, "%h\n", x); nops = x;
      for (i0 = 0; i0 < nops; i0 = i0 + 1) begin r = $fscanf(f2, "%h\n", x); wops[i0] = x[11:0]; end
      $fclose(f2);
    end
    $display("---- %0s: %0d bytes, write cyl %0d side %0d sector %0d, %0d register writes",
             mfm ? "1.44 MB MFM" : "800K GCR", size, wcyl, wside, wsec, nops);

    repeat (20) @(posedge clk); pll_locked = 1;
    repeat (20) @(posedge clk); cpu_on = 1;

    // 1. the mount
    img_size = size;
    #1 img_mounted = 1; @(posedge clk); #1 img_mounted = 0;
    i0 = cyc;
    while (!dut.disk_in && cyc - i0 < 30_000_000) @(posedge clk);
    check(dut.disk_in, "1. the disk in after the load (ms)", (cyc - i0) / 25000);
    check(sd_rd_n == size / 512, "   every block read once", sd_rd_n);
    check(dut.img_mfm == mfm && dut.img_hd == mfm, "   the medium (MFM, HD)", {dut.img_mfm, dut.img_hd});

    // 2. the drive
    wr(6, 8'hFF);
    wr(5, mfm ? 8'h20 : 8'h44);                         // the ROM's Setup
    wr(7, 8'h02);                                       // Enabl1/
    status(1'b0, 1'b1, 1'b1, 1'b1, bit_);               // $D /DRVIN
    check(bit_ == 0, "2. /DRVIN: a drive", bit_);
    status(1'b1, 1'b0, 1'b0, 1'b0, bit_);               // $2 /CSTIN
    check(bit_ == 0, "   /CSTIN: a disk", bit_);
    status(1'b1, 1'b0, 1'b1, 1'b0, bit_);               // $A /TK0
    check(bit_ == 0, "   /TK0: at track 0", bit_);
    status(1'b1, 1'b1, 1'b1, 1'b1, bit_);               // $F
    check(bit_ == !mfm, "   $F: the medium's density", bit_);
    if (mfm) cmd(1'b1, 1'b0, 1'b1, 1'b0);               // $6 MFM mode
    cmd(1'b0, 1'b1, 1'b0, 1'b0);                        // $8 motor on
    status(1'b0, 1'b0, 1'b1, 1'b0, bit_);               // $8 /MOTORON
    check(bit_ == 0, "   /MOTORON: on", bit_);
    if (mfm) begin status(1'b1, 1'b1, 1'b0, 1'b1, bit_); check(bit_ == 1, "   $7: MFM mode", bit_); end
    wait_ready(1000, took);
    check(took >= 590 && took <= 620, "   /READY after the spin-up (ms)", took);

    // 3. reading
    read_track(1'b0, "c0s0.txt", mfm ? 14000 : 11000);
    read_track(1'b1, "c0s1.txt", mfm ? 14000 : 11000);
    step_to(0, wcyl);
    wait_ready(400, took);
    check(took >= 0, "   /READY after the seek (ms)", took);
    status(1'b1, 1'b0, 1'b1, 1'b0, bit_);
    check(bit_ == 1, "   /TK0: away from track 0", bit_);
    read_track(1'b0, "cws0.txt", mfm ? 14000 : 11000);
    read_track(1'b1, "cws1.txt", mfm ? 14000 : 11000);

    // 4. writing: first with Floppy Write off
    status(1'b1, 1'b0, 1'b0, 1'b1, bit_);               // $6 /WRTPRT
    check(bit_ == 0, "4. /WRTPRT: protected with Floppy Write off", bit_);
    write_sector(found);
    check(found && trk_we_n == 0, "   a write then records nothing (cells)", trk_we_n);
    write_en = 1; repeat (4) @(posedge clk);
    status(1'b1, 1'b0, 1'b0, 1'b1, bit_);
    check(bit_ == 1, "   /WRTPRT: writable at once, with Floppy Write on", bit_);
    // ... then on, and turned off while the drive is recording
    fork
      begin wait (trk_we_n > 100); write_en = 0; end
      write_sector(found);
    join
    check(trk_we_n > 1000, "   recorded in full, turned off part way (cells)", trk_we_n);
    status(1'b1, 1'b0, 1'b0, 1'b1, bit_);
    check(bit_ == 1, "   /WRTPRT: still writable just after the write", bit_);
    check(found, "   the target's address field found", found);
    check(wmid == 0, "   no error up to the last byte", wmid);
    check(werr == 8'h01 && !dut.swim.mode[3], "   then the underrun (bit 0 alone), ACTION cleared", werr);
    read_track(wside[0], "after.txt", mfm ? 14000 : 11000);
    step_to(wcyl, wcyl - 1); wait_ready(400, took);
    step_to(wcyl - 1, wcyl); wait_ready(400, took);
    check(took >= 0, "   /READY back on the cylinder (ms)", took);
    read_track(wside[0], "reenc.txt", mfm ? 14000 : 11000);

    while (!(&dut.flp_quiet)) @(posedge clk);
    repeat (4) @(posedge clk);
    status(1'b1, 1'b0, 1'b0, 1'b1, bit_);
    check(bit_ == 0, "   /WRTPRT: protected 0.67 s after the write", bit_);

    // 5. the eject and the write-back
    i0 = sd_wr_n;
    cmd(1'b0, 1'b1, 1'b1, 1'b1);                        // $D eject
    b = cyc;
    while ((dut.disk_in || dut.sdwriter.busy || sd_wr || sd_ack || cyc - b < 250000) && cyc - b < 50_000_000) @(posedge clk);
    check(!dut.disk_in, "5. the disk out after the eject", dut.disk_in);
    check(sd_wr_n > 0, "   blocks written back (since the mount)", sd_wr_n);
    $writememh("sd.hex", card, 0, size - 1);

    // 6. the machine's traffic
    cpu_on = 0; repeat (100) @(posedge clk);
    check(cpu_n > 1000 && cpu_bad == 0, "6. the machine's beats, all reads right (count)", cpu_n);
    check(cpu_bad == 0, "   machine reads wrong", cpu_bad);
    check(beat_err == 0, "   the beat request held to its acknowledge (errors)", beat_err);
    check(beats_dk > size / 4, "   the image's beats", beats_dk);

    if (fails == 0) $display("==== PASS: %0d checks", checks);
    else            $display("==== FAIL: %0d of %0d checks", fails, checks);
    $finish;
  end

endmodule
