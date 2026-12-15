# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""cocotb test of the raw front end as a chain (tb_raw_chain.v: d9isp_csi2rx -> d9isp_dpc -> d9isp_demosaic) at the AR1335's
real line length and timing: 4208 pixels, 4 lanes at 1104 Mb/s (byte clock 138 MHz), 10.58 us per line, video side 2
pixels per clock at 400 MHz.

A stall behind the demosaic (as at a stream start) makes the receiver drop lines. The demosaic, which expects HEIGHT
rows, then ends the short frame at the next SOF and holds the new frame up for two rows, about one line period. With a
receiver line buffer of 2^11 words (1.95 lines) the next line then does not fit, the new frame is short too, and so on
for the whole stream (KV260, 2026-12-15: 3118 instead of 3120 rows). With 2^12 words only the stalled frame is short.

Environment: ISP_AW (12; 11 shows the fault: the test then expects the lock-in).
"""
import os

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

import csi2_model as m
from test_csi2rx import CCR, IER, ISR, ISR_SLBF, Bench, axil_read, axil_write

AW = int(os.environ.get("ISP_AW", "12"))
W, H = 4208, 14
LINE_BCLK = 1460                # line period in byte clocks: 10.58 us
VBLANK_LINES = 5                # 53 us, longer than the 41 us after which d9isp_dpc ends a frame


class Chain(Bench):
    def __init__(self, dut):
        super().__init__(dut, stall=0.0)
        self.rows, self.n, self.stop = [], 0, False

    async def start(self):
        d = self.dut
        cocotb.start_soon(self.bclk.run())
        cocotb.start_soon(Clock(d.video_aclk, 2500, unit="ps").start())
        cocotb.start_soon(Clock(d.lite_aclk, 5000, unit="ps").start())
        cocotb.start_soon(Clock(d.dphy_clk, 5000, unit="ps").start())
        d.lite_aresetn.value = 0
        d.video_aresetn.value = 0
        for s in ("s_axi_awvalid", "s_axi_wvalid", "s_axi_arvalid", "s_axi_bready", "s_axi_rready", "dm_awvalid", "dm_wvalid"):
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
        await ClockCycles(self.dut.rxbyteclkhs, VBLANK_LINES * LINE_BCLK)


@cocotb.test()
async def recovers_after_a_stall(dut):
    b = Chain(dut)
    await b.start()
    await axil_write(dut, IER, 0)
    await axil_write(dut, CCR, 1)
    await b.dm_write(0x10, W)
    await b.dm_write(0x18, H)
    await b.dm_write(0x00, 0x81)
    pkt = m.long_packet(m.DT_RAW10, 0, m.pack(m.DT_RAW10, m.random_line(m.DT_RAW10, W, b.rng)))

    def stall(y):                                           # output stopped for rows 5..8: the receiver overflows
        dut.m_tready.value = 0 if 5 <= y < 9 else 1

    rows, full = [], []
    for k in range(7):
        await axil_write(dut, ISR, 0xFFFFFFFF)
        await b.one_frame(pkt, stall if k == 1 else None)
        rows.append(int(dut.dpc_rows.value))
        full.append(bool(await axil_read(dut, ISR) & ISR_SLBF))
    dut._log.info(f"AW {AW}: rows per frame out of d9isp_dpc {rows}, receiver line buffer full {full}")
    assert rows[0] == H and not full[0], "first frame, nothing stalled"
    assert rows[1] < H and full[1], "the stall makes the receiver drop lines"
    if AW >= 12:
        assert all(r == H for r in rows[2:]) and not any(full[2:]), "every frame after the stalled one is whole"
    else:
        assert all(r < H for r in rows[2:]) and all(full[2:]), "lock-in expected with the small line buffer"
