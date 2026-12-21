# d9isp_gamma: gamma LUT + 10 -> 8 bit cut in one core

`sources/isp/d9isp_gamma.v` replaces AMD's `v_gamma_lut` and the `axis_subset_conv1` that cut its 10-bit output to
8 bits in the IAS1 AR1335 pipeline (IAS-AR1335, DUAL-AR1335). Phase 1, item 1 of docs/ISP_PLAN.md: with it the
400 MHz ISP clock reaches the gamma LUT, and the clock crossing to 200 MHz moves behind it.

| | v_gamma_lut + axis_subset_conv1 | d9isp_gamma |
|---|---|---|
| Function | three per-channel 1024-entry tables, then keep the 8 MSBs | the same, bit for bit |
| Fmax on the -2LV K26, alone | (runs at 200 MHz in the design) | 400 MHz +0.465 ns at 4 ppc, +0.486 ns at 2 ppc (placed and routed, out of context) |
| Resources, 4 ppc, 10 bit in (synthesis in the 400/200 builds) | 1153 LUT (144 LUTRAM), 1555 FF, 9 BRAM tiles (`Kria-DUAL-AR1335_400`; the subset converter is wiring only) | 353 LUT (58 LUTRAM), 727 FF, 3 BRAM tiles = 6 RAMB18 (`Kria-DUAL-AR1335_gamma`) |
| Registers | v_gamma_lut | v_gamma_lut (same Linux driver, device tree node and address) |

## Use

`create_project.tcl` setting `GAMMA` (`amd` default, `own`), or the 9th argument of `build_project.tcl`:

    vivado -mode batch -source .../build_project.tcl -tclargs DUAL-AR1335 4K-UHD _gamma 400 own own 200 4 own

With `own` the block design gets `d9isp_gamma` as a module reference under the name `v_gamma_lut_0`, at 0xA0020000
(64K), with the same interrupt input of the PS concat and the same reset (EMIO GPIO 4, `xlslice_4`).
`axis_subset_conv1` is not created: the gamma LUT feeds the scaler (`v_proc_ss_1`) directly. With the split
clock (`ISP_CLK_MHZ` != `AXI_CLK_MHZ`) and the own demosaic it joins the ISP clock domain, so the AXI4-Stream clock
converter `isp_cdc` sits between it and the scaler (96 bits at 4 ppc instead of the CCM's 120). Nothing changes in
Linux: the xilinx-gamma-lut driver, the `xlnx,v-gamma-lut` node with `xlnx,video-width = <10>` on its ports, the
`reset-gpios` and the media pipeline stay as they are.

Parameters, set by create_project.tcl from ISP_PPC and ISP_10BIT:

| Parameter | Value (4K-UHD build) | Meaning |
|---|---|---|
| PPC | ISP_PPC: 4 (FullHD: 1) | pixels per beat (1, 2 or 4) |
| IN_BPC | 10 (8 with ISP_10BIT 0) | bits per component in; tables of 2^IN_BPC entries |
| OUT_BPC | 10 with `ISP_8BIT_AT writer` (default), 8 with `gamma` | bits per component out: the OUT_BPC MSBs of the table value (OUT_BPC <= IN_BPC); with the default the cut to 8 bits happens only in the frame buffer writer |
| LUT_C0, LUT_C1, LUT_C2 | 2, 0, 1 (defaults) | stream component served by table 0 / 1 / 2 (component 0 = G, 1 = B, 2 = R) |
| IN_TDATA_W, TDATA_W | 120, 96 at 4 ppc (64, 48 at 2 ppc) | must be set with PPC/BPC (block designs do not re-derive them) |

The table mapping is the one v_gamma_lut has. The driver calls its tables red (0x800), green (0x1000) and blue
(0x1800); with the AMD core on the KV260 (AR1335 solid-colour test pattern, CCM and AWB/AE bypassed,
`~/kv_gamma_map.sh`, 2026-12-06) each of the driver's red / green / blue controls moves only the output colour of
its name, so table 0 serves R, 1 G and 2 B.

## Streams

- Input: pixel k = {R, B, G} in `TDATA[3k*IN_BPC +: 3*IN_BPC]` (G in the low bits, as d9isp_ccm, d9isp_demosaic and
  v_demosaic put it), TUSER[0] = SOF, TLAST = EOL. TKEEP, TSTRB, TID and TDEST are ignored.
- Output: the same layout with OUT_BPC per component, zero padded to whole bytes; TKEEP/TSTRB all ones, TID/TDEST 0.
- Each component goes through its table: `out = LUT[in][IN_BPC-1 -: OUT_BPC]`. The driver loads 10-bit curves
  (out = in^(N/10)), so this is the gamma value cut to 8 bits, as `axis_subset_conv1` did.
- Frames: a frame starts at an SOF beat while ap_start is set (until then that beat waits, back-pressure, as with
  v_gamma_lut); beats outside a frame are dropped. A frame ends after HEIGHT lines (ap_done) or when the next SOF
  arrives first (HEIGHT 0: never ends). WIDTH is stored only; lines end at TLAST.

## Design

All registers run free, without a clock enable from back-pressure (the d9isp_axis_stage.v scheme of the other cores):
a registered input slice (`d9isp_axis_in`), then

1. **Table address**: the input beat registered (one address per component and pixel).
2. **Tables**: per channel ceil(PPC/2) copies of a 2^IN_BPC x IN_BPC true dual-port block RAM, each serving two
   pixels (port A pixel 2k, port B pixel 2k+1); read with the output register (2 cycles). At 4 ppc 6 RAMB18
   (1024 x 10 fits one RAMB18).
3. **Pixel register**: the OUT_BPC MSBs of each table value.
4. **Output FIFO**: `d9isp_axis_out` with a reservation per accepted beat, written 4 cycles after it was taken.

Table writes: the driver writes 32-bit words, two 16-bit entries each (entry 2i in [15:0], 2i+1 in [31:16]),
1 << (IN_BPC - 1) words per table. A word is held in a one-entry buffer and written to all copies of its table
(port A entry 2i, port B entry 2i+1) in the next clock in which no pixel is in the address stage; the AXI write
response waits while the buffer is full. So tables can be rewritten while video runs (the driver does this for
every gamma control change) without disturbing a pixel. Table reads over AXI return 0.
Off 2026-12-20 (P10): "a frame streaming during the rewrite sees old and new entries until the table is complete."
Shadow tables (P10 of `D9ISP_PLAN.md`, 2026-12-20): each table RAM holds two banks (2^(IN_BPC+1) x IN_BPC, the
bank is the top address bit). Writes go to the bank not in use; the first word of a table starts a new one there,
its last word completes it. Completed tables take effect together at the next frame start, or at once between
frames, once no table write came for 4096 clocks (so the three tables the driver writes one after the other switch
in the same frame). A frame never mixes two tables. TABLES (0x7C) shows the state. Test `shadow_tables`
(`test_gamma.py`); the RTL before P10 gives a frame with 6565 pixels on the new tables.

## Registers (AXI4-Lite, v_gamma_lut map)

| Offset | Name | Bits |
|---|---|---|
| 0x00 | AP_CTRL | [0] ap_start (set by writing 1; cleared at the end of a frame unless auto restart), [1] ap_done (end of frame, clear on read), [2] ap_idle (not started and no frame in progress), [7] auto_restart. The driver writes 0x81. |
| 0x04 | GIE | [0] global interrupt enable |
| 0x08 | IER | [0] ap_done interrupt enable |
| 0x0C | ISR | [0] ap_done interrupt status (write 1 to toggle, as HLS cores) |
| 0x10 | WIDTH | [15:0] stored only |
| 0x18 | HEIGHT | [15:0] lines per frame |
| 0x20 | VIDEO_FORMAT | [15:0] stored only (the driver writes 0, RGB) |
| 0x78 | BYPASS | own addition (the driver does not use it): [0] requested (1: no table, each component's OUT_BPC MSBs pass unchanged), [8] in effect (read only). Taken at each frame start (SOF), so a frame is never half bypassed. After configuration 0 (BYPASS_DEFAULT): the tables are used, as the driver expects. Like the tables, the request survives ap_rst_n (pulsed by the driver at stream on / off), so it can be set before streaming. |
| 0x7C | TABLES | own addition (2026-12-20, P10), read only: [2:0] bank in use per table (LUT 0..2), [6:4] a completed table waits for the frame start |
| 0x800 | LUT 0 (red) | 512 words (IN_BPC 10), write only |
| 0x1000 | LUT 1 (green) | as LUT 0 |
| 0x1800 | LUT 2 (blue) | as LUT 0 |

`ap_rst_n` (EMIO GPIO 4, pulsed by the driver at stream off) is synchronised inside and resets everything except
the table contents (the driver reloads them anyway).

## Verification

`sim/isp/test_gamma.py` (cocotb + Verilator, `ISP_TOP=d9isp_gamma python run_sim.py`, `ISP_OBPC` = OUT_BPC), every
output pixel compared bit-exactly with a numpy model (`luts[n][in] >> (IN_BPC - OUT_BPC)` on component LUT_Cn):

| Test | What |
|---|---|
| regs | read-back of the registers, table reads 0, a single frame (ap_start without auto restart): ap_done / ap_idle, clear on read, interrupt and ISR |
| tables_and_frames | random tables in all three channels; the SOF beat waits until ap_start; frames with auto restart, input gaps and output back-pressure |
| table_writes_while_streaming | all three tables rewritten word by word while a frame streams (same contents: every pixel must stay exact, i.e. a write never disturbs a read), then new tables and an exact frame with them |
| frame_boundaries | beats before the first SOF dropped, rows beyond HEIGHT dropped, a frame ended early by the next SOF, HEIGHT 0 (pass-through) |
| reset_mid_frame | ap_rst_n inside a frame (driver stream off), then an exact frame |
| throughput | one beat per clock without gaps (4 ppc: 256 beats in 256 cycles) |

All pass for PPC 4, 2, 1 with 10 -> 8 bits, PPC 4 with 10 -> 10 and PPC 2 with 8 -> 8.

Out of context (`M:\kria_isp_check\ooc450\gamma_ooc.tcl`, Vivado 2025.2, xck26-sfvc784-2LV-c, -retiming, placed and
routed, 2.5 ns): PPC 4 WNS +0.465 ns (worst: address stage -> RAM address, 1 level), PPC 2 +0.486 ns; WHS +0.011 ns.

BYPASS (2026-12-16): test `bypass` (frames alternate, a write mid-frame waits for the next SOF), 7 of 7 at PPC 1, 2, 4
and OUT_BPC 10. Out of context at 400 MHz (4 ppc, 10 -> 10 bit, `M:\kria_isp_check\bypass\gs_ooc.tcl`): WNS +0.318 ns, the
bypass registers +1.05 ns. On the KV260 2026-12-16 (`Kria-TRIPLE-CAM_byp`, WNS +0.215 ns, `M:\kria_isp_check\bypass\kv_byp_test.sh`): BYPASS 0 after
boot; IAS1 test patterns 2 / 3 at 4208 x 3120 XR30 bypassed give the same frames at driver gamma 1.0 and 2.2 (tables
not used), the tables at 2.2 change 11.5 M / 13.0 M of 13.1 M pixels; written before streaming the setting holds
through the driver's stream reset; switched on while streaming in both pipelines, the frame rates stay (30.01 / 9.00
fps). 10 min soak and 30 start/stop cycles with BYPASS on in all five cores
(`kv_p1_soak.sh 10 30`): 17998 / 5398 / 5178 frames, 0 failures, BYPASS still 0x101 everywhere afterwards.

## Board results

Build `DUAL-AR1335 4K-UHD _gamma 400 own own 200 4 own` (both CSI-2 receivers, demosaic and gamma ours, ISP clock
400 MHz, AXI clock 200 MHz, 4 ppc, cut to 8 bits in the gamma LUT as with the AMD core): WNS +0.032 ns, WHS
+0.010 ns. The clock crossing to 200 MHz sits after the gamma LUT (96 bits wide).

KV260, 2026-12-06 (kernel and device tree unchanged, 400 kHz I2C DTB):

- `~/kv_gamma_map.sh`: all six frames (AR1335 solid colour with linear gamma and with each of the red / green /
  blue controls at 0.5, fade-to-grey colour bars with gamma 0.5 / 0.5 / 0.5 and 0.3 / 0.7 / 1.5) are
  **bit-identical** to the same frames through v_gamma_lut + axis_subset_conv1 (`~/gamma_amd`, a repeat capture
  of which was identical too). Each control moves only its own colour (R 60 -> 124, G 110 -> 168, B 160 -> 202).
- Colour bars through the whole pipeline (`~/kv_dmsc_test.sh`): md5 3ac860f7, the same as the AMD gamma build;
  IAS1 30.01 fps, IAS0 9.3 fps.
- Registers while streaming: AP_CTRL 0x83, WIDTH 4208, HEIGHT 3120, VIDEO_FORMAT 0, table reads 0; after stream
  off (reset GPIO pulse) AP_CTRL 0x04, HEIGHT 0.
