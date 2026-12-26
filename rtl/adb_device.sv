// adb_device - the keyboard and mouse on Cuda's ADB line.
//
// A thin wrapper around the SE/30 device models (rtl/se30_adb_dev.v, copied
// unchanged from MacSE30_MiSTer_db0 `iixx`): the Apple Extended Keyboard and
// the Apple Standard Mouse, each on its own bit-cell engine built to the
// Guide to the Macintosh Family Hardware chapter 8 and Table 8-14, and held
// there by db0's sim/adbdev.  Over the model this replaced they add keyboard
// handler 3 (right-hand modifiers told apart), register 2 (modifier state,
// Listen sets the LEDs), mouse handler 2, Listen register 3's handler and
// address changes for both devices, and a 16-key queue.
//
// The ports stay as they were so iosb.sv is unchanged.  host_line is the
// wired-AND line level (cuda_board.sv folds dev_line into it), which the
// engines need to see their own and each other's pulls for collisions.
// The OSD's Swap Alt/Win option rewrites ps2_key upstream (MacLC475.sv), so
// it composes with the keyboard's table: Alt = Command, Windows = Option.
//
// debug_mouse (the ADB diagnostic overlay): [63:48] the keyboard engine's
// dbg, [47:32] the mouse engine's ({state, command, SRQ enable, collided,
// driving, SRQ}), [31:0] zero.  debug_mouse_listen has no counterpart in
// these engines and reads zero.
module adb_device #(parameter integer CLK_HZ = 25_000_000) (
	input  wire        clk,
	input  wire        reset,
	input  wire        host_line,
	output wire        dev_line,
	input  wire [10:0] ps2_key,
	input  wire [24:0] ps2_mouse,
	output wire [63:0] debug_mouse,
	output wire [15:0] debug_mouse_listen
);
	localparam [15:0] CLK_KHZ = 16'(CLK_HZ / 1000);

	wire        kbd_pull, mouse_pull;
	wire [15:0] kbd_dbg, mouse_dbg;

	se30_adb_kbd #(.CLK_KHZ(CLK_KHZ)) kbd (
		.clk(clk), .reset(reset), .ps2_key(ps2_key),
		.line(host_line), .pull(kbd_pull), .dbg(kbd_dbg)
	);

	se30_adb_mouse #(.CLK_KHZ(CLK_KHZ)) mouse (
		.clk(clk), .reset(reset), .ps2_mouse(ps2_mouse),
		.line(host_line), .pull(mouse_pull), .dbg(mouse_dbg)
	);

	assign dev_line           = !(kbd_pull || mouse_pull);
	assign debug_mouse        = {kbd_dbg, mouse_dbg, 32'd0};
	assign debug_mouse_listen = 16'd0;
endmodule
