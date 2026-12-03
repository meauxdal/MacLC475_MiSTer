// lc475_flp_sdram.v - the floppy image's port into the LC 475's SDRAM.
//
// The SE/30 core's floppy chain (se30_flp_loader, _encoder, _decoder,
// _sdwriter, through se30_flp_dkmux) reaches its image through one 16-bit
// word port, dk_*, with a four-phase handshake: the requester holds
// dk_req, address and data until dk_ack rises; dk_ack stays up until
// dk_req falls (se30_sdram.v's dk port).  The LC 475 has one SDRAM beat
// port (32-bit, byte enables), which the machine uses; this module shares
// it between the machine and dk_*, as swim2_memory.sv shared it with the
// SWIM II stack - the same states, the same image region, the machine's
// beat passed through in the clock it is selected.
//
//   The image: dk word w at byte IMAGE_BASE + 2w, big-endian - word w's
//   high byte is the lower address.  IMAGE_BASE is above every populated
//   MEMCjr bank except the 64 MB rank of the 68 and 100 MB options, which
//   sits at 64-128 MiB (swim2_memory.sv); the SE/30 chain's words stay
//   below 2^20 (a 1.44 MB image and its tag region), so 36-38 MiB.
//   memory_ready: hps_io's sdram_sz reports a 64 or 128 MB module.  Until
//   then dk requests wait (the loader's mount waits with them).
//   Arbitration: round robin between the machine and dk_*; a beat in
//   flight always completes; init (the bridge's power-up) drains.

`timescale 1ns/1ps

module lc475_flp_sdram (
  input             clk,
  input             init,
  input      [15:0] sdram_sz,

  input             cpu_req,
  input             cpu_we,
  input      [26:2] cpu_addr,
  input       [3:0] cpu_be,
  input      [31:0] cpu_wdata,
  output            cpu_ack,
  output     [31:0] cpu_rdata,

  input             dk_req,
  input             dk_we,
  input      [23:0] dk_addr,           // word address
  input      [15:0] dk_wdata,
  output reg [15:0] dk_rdata,
  output reg        dk_ack,

  output            beat_req,
  output            beat_we,
  output     [26:2] beat_addr,
  output      [3:0] beat_be,
  output     [31:0] beat_wdata,
  input             beat_ack,
  input      [31:0] beat_rdata,
  input             beat_busy,
  input             beat_line_pending
);

  localparam [26:0] IMAGE_BASE = 27'h2400000;
  localparam [1:0]  IDLE = 2'd0, WAIT_ACK = 2'd1, TURN = 2'd2, DRAIN = 2'd3;

  reg  [1:0] state = DRAIN;
  reg        owner_dk = 0, last_dk = 0, half = 0;
  wire       memory_ready = sdram_sz[15] && (sdram_sz[1:0] == 2'd2 || sdram_sz[1:0] == 2'd3);
  wire       dk_want = dk_req && !dk_ack && memory_ready;
  // the next owner: round robin, the machine first when both want
  wire       pick_dk  = dk_want && (!cpu_req || !last_dk);
  wire       pick_cpu = cpu_req && !pick_dk;
  wire       cpu_now  = !init && state == IDLE && !beat_ack && pick_cpu;
  wire       owner_req = owner_dk ? dk_req : cpu_req;

  reg        beat_we_r = 0;
  reg [26:2] beat_addr_r = 0;
  reg  [3:0] beat_be_r = 0;
  reg [31:0] beat_wdata_r = 0;
  wire [26:0] dk_byte = IMAGE_BASE + {2'b00, dk_addr, 1'b0};

  assign beat_we    = cpu_now ? cpu_we    : beat_we_r;
  assign beat_addr  = cpu_now ? cpu_addr  : beat_addr_r;
  assign beat_be    = cpu_now ? cpu_be    : beat_be_r;
  assign beat_wdata = cpu_now ? cpu_wdata : beat_wdata_r;
  assign beat_req   = (!init && state == WAIT_ACK && !beat_ack) || cpu_now;
  assign cpu_ack    = !init && state == WAIT_ACK && beat_ack && !owner_dk;
  assign cpu_rdata  = beat_rdata;

  always @(posedge clk) begin
    if (!dk_req) dk_ack <= 1'b0;
    if (init) begin
      state <= DRAIN; dk_ack <= 1'b0;
    end else case (state)
      IDLE: if (!beat_ack && (pick_cpu || pick_dk)) begin
        owner_dk <= pick_dk; last_dk <= pick_dk;
        if (pick_cpu) begin
          beat_we_r <= cpu_we; beat_addr_r <= cpu_addr; beat_be_r <= cpu_be; beat_wdata_r <= cpu_wdata;
        end else begin
          beat_we_r <= dk_we; beat_addr_r <= dk_byte[26:2];
          beat_be_r <= !dk_we ? 4'b1111 : dk_byte[1] ? 4'b0011 : 4'b1100;
          beat_wdata_r <= {dk_wdata, dk_wdata};
          half <= dk_byte[1];
        end
        state <= WAIT_ACK;
      end
      WAIT_ACK: if (beat_ack) begin
        if (owner_dk) begin
          dk_rdata <= half ? beat_rdata[15:0] : beat_rdata[31:16];
          dk_ack <= 1'b1;
        end
        state <= TURN;
      end
      TURN: if (!owner_req || (owner_dk && dk_ack)) begin
        // the machine's next request may follow at once; dk's waits on
        // its own handshake (dk_want excludes it until dk_req falls)
        if (!beat_ack) state <= IDLE;
      end
      DRAIN: if (!beat_busy && !beat_line_pending && !beat_ack) state <= IDLE;
      default: state <= DRAIN;
    endcase
  end

endmodule
