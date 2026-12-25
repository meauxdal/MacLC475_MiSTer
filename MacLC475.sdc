derive_pll_clocks
derive_clock_uncertainty

# core specific constraints

# ----------------------------------------------------------------------------
# Pixel-clock domain (pll_video) — declare it asynchronous to everything else.
# ----------------------------------------------------------------------------
# The DAFB scanout runs on clk_vid (rtl/pll_video.v, 25.175 MHz for the 13"
# monitor; the 12" 512x384 option retargets the same output to 15.664 MHz at
# runtime through sys/pll_cfg, which is SLOWER than the static 25.175 MHz
# constraint derived here, so STA covers both rates). sys_top.sdc
# decouples every clock domain with set_clock_groups, but its core-PLL pattern
# matches only the MAIN pll, so a second PLL lands in NO group and every
# framework path touching CLK_VIDEO (ascal video-in, OSD, HDMI transfer) gets
# timed against unrelated domains — design-wide false violations. MacLC hit
# exactly this (MacLC.sdc:78) and the fix is the same as pll_hdmi/pll_audio.
#
# The deliberate clk_sys <-> clk_vid crossings this blesses are safe by
# construction: (a) dual-clock M10Ks (the VRAM read port in MacLC475.sv — no
# timed cross-port arc), (b) 2FF *_meta synchronizers (fb_base/stride/mode into
# the scanout, the video-domain reset, and the VBL toggle back into clk_sys),
# and (c) vid_stride into the VRAM address mapper, which BOTH ports have to
# agree on, so it stays a clk_sys signal read combinationally by the clk_vid
# port -- quasi-static, and a change means the guest is redrawing anyway.
set_clock_groups -asynchronous -group [get_clocks {emu|pllv|*|divclk}]

# Belt and braces: the synchronizer heads (redundant with the group above).
set_false_path -to [get_keepers {*fb_base_meta* *stride_meta* *mode_meta*}]
set_false_path -to [get_keepers {*vidrst_meta* *vbl_meta* *mon_meta*}]

# Fitter-only setup margin on the tightest HDMI scaler paths. Sign-off still
# checks the real PLL period.
if {$::quartus(nameofexecutable) eq "quartus_fit"} {
    set hdmi_out_clk [get_clocks -nowarn {pll_hdmi|pll_hdmi_inst|altera_pll_i|cyclonev_pll|counter[0].output_counter|divclk}]
    if {[get_collection_size $hdmi_out_clk] == 1} {
        set hdmi_target [expr {[get_clock_info -period $hdmi_out_clk] - 0.300}]
        # line end wraps the horizontal counter and enables the vertical
        # ones, frame end wraps those, horizontal accumulator feeds the
        # interpolation direction
        foreach {hdmi_src hdmi_dst} {
            {ascal:ascal|o_hcpt[*]}
            {ascal:ascal|o_hcpt[*] ascal:ascal|o_vcpt_pre3[*] ascal:ascal|o_vcpt_pre2[*] ascal:ascal|o_vcpt_pre[*] ascal:ascal|o_vcpt[*]}
            {ascal:ascal|o_vcpt_pre3[*]}
            {ascal:ascal|o_vcpt_pre3[*] ascal:ascal|o_sync ascal:ascal|o_bibu}
            {ascal:ascal|o_hacc[*]}
            {ascal:ascal|o_dir[*]}
        } {
            set_max_delay -from [get_registers $hdmi_src] -to [get_registers $hdmi_dst] $hdmi_target
        }
        post_message "HDMI scaler fitter target $hdmi_target ns"
    } else {
        post_message -type warning "HDMI output clock not found, no scaler fitter margin"
    }
}
