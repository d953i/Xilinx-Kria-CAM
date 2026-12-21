# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""cocotb tests of the raw front end as a chain (tb_raw_chain.v: d9isp_csi2rx -> d9isp_dpc -> d9isp_lsc -> d9isp_bnr ->
d9isp_demosaic) at the AR1335's real line length and timing: 4208 pixels, 4 lanes at 1104 Mb/s (byte clock 138 MHz),
10.58 us per line, video side at 400 MHz (ISP_PPC 2 or 4, as in the block design). ISP_CHAIN=rpi: the RPi pipeline's
timing instead (IMX519 4656 pixels, 29.7 us per line, video side 200 MHz).

A stall behind the demosaic (as at a stream start) makes the receiver drop lines. The demosaic, which expects HEIGHT
rows, then ends the short frame at the next SOF and holds the new frame up for two rows, about one line period. With a
receiver line buffer of 2^11 words (1.95 lines) the next line then does not fit, the new frame is short too, and so on
for the whole stream (KV260, 2026-12-15: 3118 instead of 3120 rows). With 2^12 words only the stalled frame is short.

frame_ends: d9isp_dpc and d9isp_bnr both end a frame after FLUSH idle clocks, and the DPC sends its last two rows only
after its own flush. With the same FLUSH in both, the BNR ends the frame first and drops those rows (KV260, first BNR
build, 2026-12-15: 3118 rows); a BNR FLUSH above the DPC's plus a line period keeps every frame whole, also when the
vertical blanking is shorter than both flushes (then the next SOF ends the frame). Since P1 (2026-12-20) the windows
learn the row count and end frames by it: with the same FLUSH only the first two frames lose rows.

Environment: ISP_AW (12; 11 shows the fault at ISP_PPC 2: the test then expects the lock-in; at 4 ppc the cores'
buffers absorb the two held rows and the frames recover, as with 2^12), ISP_CHAIN (ias1, rpi).
"""
import os

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

import csi2_model as m
from test_csi2rx import CCR, IER, ISR, ISR_SLBF, Bench, axil_read, axil_write

AW = int(os.environ.get("ISP_AW", "12"))
PPC = int(os.environ.get("ISP_PPC", "2"))
CHAIN = os.environ.get("ISP_CHAIN", "ias1")
H = 14
if CHAIN == "rpi":
    W, LINE_BCLK, VCLK_PS = 4656, 4100, 5000    # 29.7 us per line, 200 MHz
    VBLANK_REAL = 30                            # lines: 891 us (the sensor has 7.4 ms; enough for both flushes)
else:
    W, LINE_BCLK, VCLK_PS = 4208, 1460, 2500    # 10.58 us per line, 400 MHz
    VBLANK_REAL = 30                            # lines: 317 us, the AR1335's vertical blanking
VBLANK_LINES = 5                # 53 us (IAS1), longer than the 41 us after which d9isp_dpc ends a frame
BNR_FLUSH, BNR_BYPASS = 0x10, 0x78


class Chain(Bench):
    def __init__(self, dut):
        super().__init__(dut, stall=0.0)
        self.rows, self.n, self.stop = [], 0, False
        self.vblank = VBLANK_LINES

    async def start(self):
        d = self.dut
        cocotb.start_soon(self.bclk.run())
        cocotb.start_soon(Clock(d.video_aclk, VCLK_PS, unit="ps").start())
        cocotb.start_soon(Clock(d.lite_aclk, 5000, unit="ps").start())
        cocotb.start_soon(Clock(d.dphy_clk, 5000, unit="ps").start())
        d.lite_aresetn.value = 0
        d.video_aresetn.value = 0
        for s in ("s_axi_awvalid", "s_axi_wvalid", "s_axi_arvalid", "s_axi_bready", "s_axi_rready", "dm_awvalid", "dm_wvalid",
                  "bn_awvalid", "bn_wvalid"):
            getattr(d, s).value = 0
        d.cl_stopstate.value = 0
        d.cl_rxclkactivehs.value = 1
        for l in range(4):
            self.lane(l, "rxdatahs").value = 0
            for s in ("rxvalidhs", "rxactivehs", "rxsynchs", "errsoths", "errsotsynchs"):
                self.lane(l, s).value = 0
            self.lane(l, "stopstate").value = 1
        d.m_tready.value = 1
        await ClockCycles(d.lite_aclk, 8)
        d.lite_aresetn.value = 1
        d.video_aresetn.value = 1
        await ClockCycles(d.lite_aclk, 8)
        cocotb.start_soon(self.count_rows())

    async def dm_write(self, addr, data):
        d = self.dut
        d.dm_awaddr.value, d.dm_wdata.value, d.dm_awvalid.value, d.dm_wvalid.value = addr, data, 1, 1
        while True:
            await ReadOnly()
            hs = int(d.dm_awready.value)
            await RisingEdge(d.video_aclk)
            if hs:
                break
        d.dm_awvalid.value, d.dm_wvalid.value = 0, 0
        await ClockCycles(d.video_aclk, 4)

    async def bn_write(self, addr, data):
        d = self.dut
        d.bn_awaddr.value, d.bn_wdata.value, d.bn_awvalid.value, d.bn_wvalid.value = addr, data, 1, 1
        while True:
            await ReadOnly()
            hs = int(d.bn_awready.value) and int(d.bn_wready.value)
            await RisingEdge(d.video_aclk)
            if hs:
                break
        d.bn_awvalid.value, d.bn_wvalid.value = 0, 0
        await ClockCycles(d.video_aclk, 4)

    async def setup(self):
        """receiver on, demosaic W x H"""
        await axil_write(self.dut, IER, 0)
        await axil_write(self.dut, CCR, 1)
        await self.dm_write(0x10, W)
        await self.dm_write(0x18, H)
        await self.dm_write(0x00, 0x81)

    async def count_rows(self):
        """rows per frame behind the demosaic"""
        d = self.dut
        while True:
            await RisingEdge(d.m_tlast)                     # one pulse per row: lines are far apart
            await ReadOnly()
            self.n += 1

    async def line(self, pkt):
        """one packet, then up to the next line period"""
        t = cocotb.start_soon(self.period())
        await self.burst(pkt, skew=[0, 1, 0, 1], extra_trailer=0)
        await t

    async def period(self):
        await ClockCycles(self.dut.rxbyteclkhs, LINE_BCLK)

    async def one_frame(self, pkt, hook=None):
        fn = self.frame_no
        self.frame_no += 1
        await self.burst(m.short_packet(m.FS, 0, fn), skew=[0, 0, 0, 0], extra_trailer=0)
        await ClockCycles(self.dut.rxbyteclkhs, 60)
        for y in range(H):
            if hook:
                hook(y)
            await self.line(pkt)
        await self.burst(m.short_packet(m.FE, 0, fn), skew=[0, 0, 0, 0], extra_trailer=0)
        await ClockCycles(self.dut.rxbyteclkhs, self.vblank * LINE_BCLK)


@cocotb.test()
async def recovers_after_a_stall(dut):
    """A stall behind the demosaic: the receiver drops lines in that frame only (line buffer 2^12), the BNR follows"""
    b = Chain(dut)
    await b.start()
    await b.setup()
    pkt = m.long_packet(m.DT_RAW10, 0, m.pack(m.DT_RAW10, m.random_line(m.DT_RAW10, W, b.rng)))

    def stall(y):                                           # output stopped for rows 4..9: the receiver overflows
        dut.m_tready.value = 0 if 4 <= y < 10 else 1        # (4 rows are absorbed by the cores' buffers at 4 ppc)

    rows, brows, srows, full = [], [], [], []
    for k in range(7):
        await axil_write(dut, ISR, 0xFFFFFFFF)
        await b.one_frame(pkt, stall if k == 1 else None)
        rows.append(int(dut.dpc_rows.value))
        brows.append(int(dut.bnr_rows.value))
        srows.append(int(dut.shp_rows.value))
        full.append(bool(await axil_read(dut, ISR) & ISR_SLBF))
    dut._log.info(f"AW {AW}: rows per frame out of d9isp_dpc {rows}, d9isp_bnr {brows}, d9isp_sharp {srows}, "
                  f"receiver line buffer full {full}")
    # the blanking (5 lines, 53 us) is shorter than the BNR's FLUSH (82 us): the BNR ends each frame at the next SOF, so
    # right after a frame its SIZE is still that of the frame before
    assert brows[1:] == rows[:-1], "the BNR passes every row the DPC sends"
    assert srows == brows, "the sharpening passes every row the BNR sends"
    assert rows[0] == H and not full[0], "first frame, nothing stalled"
    assert rows[1] < H and full[1], "the stall makes the receiver drop lines"
    if AW >= 12 or PPC >= 4:
        assert all(r == H for r in rows[2:]) and not any(full[2:]), "every frame after the stalled one is whole"
    else:
        assert all(r < H for r in rows[2:]) and all(full[2:]), "lock-in expected with the small line buffer"


@cocotb.test()
async def frame_ends(dut):
    """5x5 windows in a row (DPC, BNR, sharpening): BNR FLUSH 16384 (= the DPC's) loses each frame's last two rows, 32768
    does not; the sharpening (FLUSH 98304, longer than the two before it together) keeps every frame whole"""
    if AW < 12 and PPC < 4:                             # any short frame locks the small line buffer in (see above)
        return
    b = Chain(dut)
    await b.start()
    await b.setup()
    pkt = m.long_packet(m.DT_RAW10, 0, m.pack(m.DT_RAW10, m.random_line(m.DT_RAW10, W, b.rng)))
    result = {}
    for flush, vblank in ((16384, VBLANK_REAL), (32768, VBLANK_REAL), (32768, 2)):
        await b.bn_write(BNR_FLUSH, flush)
        b.vblank = vblank
        out = []
        for k in range(4):
            n0 = b.n
            await b.one_frame(pkt)
            out.append((int(dut.dpc_rows.value), int(dut.bnr_rows.value), b.n - n0, int(dut.shp_rows.value)))
        late = (int(dut.dpc_late.value), int(dut.bnr_late.value), int(dut.shp_late.value))
        dut._log.info(f"{CHAIN}: BNR FLUSH {flush}, blanking {vblank} lines: rows DPC / BNR / out / sharp SIZE per "
                      f"frame {out}, LATE DPC / BNR / sharp {late}")
        result[(flush, vblank)] = (out, late)
        await b.bn_write(0x04, 3)                       # clear FRAME and LATE
        b.vblank = VBLANK_REAL
        await b.one_frame(pkt)                          # settle: the flush value takes effect, frames end
        await b.bn_write(0x04, 3)
    out, late = result[(16384, VBLANK_REAL)]
    # Off 2026-12-20 (P1): the board's fault stayed for every frame:
    # if CHAIN == "ias1":
    #     assert all(o[1] == H - 2 for o in out[1:]) and late[1], "the board's fault: BNR ends the frame first"
    # P1: the BNR counts the DPC's last two rows as late lines of its frame; two equal counts and it ends frames by
    # the count from the third frame on, whole: the fault lasts two frames
    if CHAIN == "ias1":
        assert out[0][1] == H - 2 and late[1], "the board's fault in the first frame (BNR ends it first)"
        assert all(o[1] == H for o in out[2:]), f"frames 2, 3 not whole with BNR FLUSH 16384 (P1): {out}"
    for key in ((32768, VBLANK_REAL), (32768, 2)):
        out, late = result[key]
        # (the sharpening's LATE, which the test cannot clear, still holds the rows it lost behind BNR FLUSH 16384)
        assert all(o[0] == H and o[1] == H for o in out[1:]) and late[:2] == (0, 0), f"whole frames with {key}"
        assert all(o[2] == H for o in out[2:]), f"H rows per frame out of the sharpening with {key}"
        assert all(o[3] == H for o in out[2:]), f"sharpening SIZE with {key}"
