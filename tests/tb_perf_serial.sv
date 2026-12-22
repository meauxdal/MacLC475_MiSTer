// iverilog -g2012 -DVRAM_SDRAM -o sim rtl/perf_counters.sv tests/tb_perf_serial.sv
module tb_perf_serial;
reg clk = 0, clear, freeze, retire, retire2, xev_clr;
reg c_req, c_ack, c_write, c_instr, c_line, m_req, m_ack, push_read;
reg [2:0] page = 0;
reg [23:0] core;
reg [31:0] c_addr;
reg [11:0] vram_ev;
reg [5:0] shadow;
reg [255:0] trap;
reg [92:0] xev;
reg [8:0] rd_idx;
wire [31:0] expected, actual;

perf_counters reference (.*, .rd_data(expected), .row1(), .row2(), .row3(), .row4());
perf_counters #(.SERIAL(1)) dut (.*, .rd_data(actual), .row1(), .row2(), .row3(), .row4());

initial begin
	for (integer i = 0; i < 16384; i = i + 1) begin
		clear = i == 0 || i == 4095 || (i >= 8201 && i < 8290);
		freeze = i % 509 >= 430;
		xev_clr = i == 0;
		{c_req,c_ack,c_write,c_instr,c_line,m_req,m_ack,push_read,vram_ev,shadow} = $random;
		{retire,retire2} = 2'b11;
		core = $random;
		c_addr = $random;
		trap = {$random,$random,$random,$random,$random,$random,$random,$random};
		xev = {$random,$random,$random};
		if (i < 256) xev[92] = 1;
		// Read every address, collide with every RAM write, then vary the phase.
		if (i < 4096) rd_idx = i;
		else if (i < 8192) rd_idx = dut.g_serial.slot;
		else rd_idx = $random & 63;
		#2 clk = 1;
		#2;
		if (i >= 256 && (actual !== expected || ^actual === 1'bx))
			$fatal(1, "cycle %d index %d: got %h expected %h", i, rd_idx, actual, expected);
		clk = 0;
		#2;
	end
	// Read through clear and every phase of the maximum-rate counter.
	freeze = 0;
	rd_idx = 1;
	{retire,retire2} = 2'b11;
	for (integer i = 0; i <= 258; i = i + 1) begin
		clear = i == 0;
		#2 clk = 1;
		#2;
		if (actual !== 2*i) $fatal(1, "dual retire: cycle %d got %h", i, actual);
		clk = 0;
		#2;
	end
	// Seed the cycle counter after the sweep has passed slot zero.
	rd_idx = 0;
	reference.cnt[0] = 32'hFFFFFFFC;
	dut.cnt[0] = 8'hFC;
	dut.g_serial.upper[0] = 25'h1FFFFFF;
	repeat (140) begin
		#2 clk = 1;
		#2;
		if (actual !== expected) $fatal(1, "wrap: got %h expected %h", actual, expected);
		clk = 0;
		#2;
	end
	$display("PASS serial performance counters");
end
endmodule
