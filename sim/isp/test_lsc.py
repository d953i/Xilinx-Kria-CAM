# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""cocotb tests for d9isp_lsc (lens shading correction on raw Bayer video).

Frames (W x H, BPC bits, PPC pixels per beat) are driven with random input gaps and random output back-pressure;
every output pixel is compared with a numpy model of the documented arithmetic (four grids of 32 x 32 gains,
bilinear interpolation with 10-bit weights rounded half up, gain 4.12 around the black level, clamp).
"""
import os
import random

import numpy as np
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge
from cocotb.utils import get_sim_time

PPC = int(os.environ.get("ISP_PPC", "2"))
BPC = int(os.environ.get("ISP_BPC", "10"))
PMAX = (1 << BPC) - 1
LPPC = {1: 0, 2: 1, 4: 2}[PPC]
LX_MIN, LY_MIN = 4 + LPPC, 3

CELL, STATUS, BLACK, SIZE, FRAMES, BYPASS, ID = 0x00, 0x04, 0x08, 0x0C, 0x10, 0x78, 0x7C
TABLE = 0x4000
ONE = 4096


# --------------------------------------------------------------------------- model
def model(raw, grids, lx, ly, black, bypass=0):
    if bypass:
        return raw.copy()
    h, w = raw.shape
    y, x = np.mgrid[0:h, 0:w]
    pos = (y & 1) * 2 + (x & 1)
    i, j = np.minimum(y >> ly, 31), np.minimum(x >> lx, 31)     # past node 31: node 31 (review R6)
    fy = (y << (10 - ly)) & 1023
    fx = (x << (10 - lx)) & 1023
    g = grids.astype(np.int64)

    def vcol(jj):
        g0, g1 = g[pos, i, jj], g[pos, np.minimum(i + 1, 31), jj]
        return (g0 + (((g1 - g0) * fy + 512) >> 10)) & 0xFFFF
    v0, v1 = vcol(j), vcol(np.minimum(j + 1, 31))
    gain = (v0 + (((v1 - v0) * fx + 512) >> 10)) & 0xFFFF
    out = black + (((raw.astype(np.int64) - black) * gain + 2048) >> 12)
    return np.clip(out, 0, PMAX)


def shading_grids(h, w, lx, ly, kind="vignette"):
    """gains for a frame: a radial fall-off correction per position, or random"""
    g = np.full((4, 32, 32), ONE, dtype=np.int64)
    ni, nj = min(32, (h >> ly) + 2), min(32, (w >> lx) + 2)
    if kind == "random":
        g[:, :ni, :nj] = np.random.randint(ONE // 4, 4 * ONE, size=(4, ni, nj))
        return g
    if kind == "extreme":                                       # 0 .. 0xFFFF (just below 16)
        g[:, :ni, :nj] = np.random.choice([0, 1, ONE, 0xFFFE, 0xFFFF], size=(4, ni, nj))
        return g
    ii, jj = np.mgrid[0:ni, 0:nj]
    r2 = ((ii << ly) - h / 2) ** 2 + ((jj << lx) - w / 2) ** 2
    r2n = r2 / ((h / 2) ** 2 + (w / 2) ** 2)
    for p in range(4):
        g[p, :ni, :nj] = np.round(ONE * (1 + (1.2 + 0.2 * p) * r2n)).astype(np.int64)
    return g


def picture(h, w):
    return np.random.randint(0, PMAX + 1, size=(h, w))


def pack(raw, y, x):
    v = 0
    for k in range(PPC):
        v |= int(raw[y, x + k]) << (k * BPC)
    return v


# --------------------------------------------------------------------------- AXI-Lite
async def axil_write(d, addr, data):
    d.s_axi_awaddr.value = addr
    d.s_axi_awvalid.value = 1
    d.s_axi_wdata.value = data & 0xFFFFFFFF
    d.s_axi_wstrb.value = 0xF
    d.s_axi_wvalid.value = 1
    while True:
        await ReadOnly()
        hs = int(d.s_axi_awready.value)
        await RisingEdge(d.aclk)
        if hs:
            break
    d.s_axi_awvalid.value = 0
    d.s_axi_wvalid.value = 0
    while True:
        await ReadOnly()
        hs = int(d.s_axi_bvalid.value)
        await RisingEdge(d.aclk)
        if hs:
            return


async def axil_read(d, addr):
    d.s_axi_araddr.value = addr
    d.s_axi_arvalid.value = 1
    while True:
        await ReadOnly()
        hs = int(d.s_axi_arready.value)
        await RisingEdge(d.aclk)
        if hs:
            break
    d.s_axi_arvalid.value = 0
    while True:
        await ReadOnly()
        if int(d.s_axi_rvalid.value):
            v = int(d.s_axi_rdata.value)
            await RisingEdge(d.aclk)
            return v
        await RisingEdge(d.aclk)


# --------------------------------------------------------------------------- bench
class Bench:
    def __init__(self, dut, gap=0.15, stall=0.25, blank=10, vblank=40):
        self.dut, self.gap, self.stall, self.blank, self.vblank = dut, gap, stall, blank, vblank
        self.beats = []
        self.grids = np.full((4, 32, 32), ONE, dtype=np.int64)

    async def start(self):
        cocotb.start_soon(Clock(self.dut.aclk, 2500, unit="ps").start())
        d = self.dut
        for n in ("tvalid", "tdata", "tuser", "tlast", "tdest"):
            getattr(d, "s_axis_" + n).value = 0
        d.m_axis_tready.value = 0
        for n in ("awvalid", "wvalid", "arvalid"):
            getattr(d, "s_axi_" + n).value = 0
        d.s_axi_bready.value = 1
        d.s_axi_rready.value = 1
        d.aresetn.value = 0
        await ClockCycles(d.aclk, 10)
        d.aresetn.value = 1
        await ClockCycles(d.aclk, 5)
        cocotb.start_soon(self.monitor())

    async def configure(self, lx, ly, black, bypass=0):
        await axil_write(self.dut, CELL, lx | ly << 8)
        await axil_write(self.dut, BLACK, black)
        await axil_write(self.dut, BYPASS, bypass)
        self.lx, self.ly, self.black, self.bypass = lx, ly, black, bypass

    async def load(self, grids):
        """write the whole table in order, as the driver does (P10, 2026-12-20: the shadow table takes effect once its
        last node is written, at the next frame start; was: only the nodes that differ)"""
        for p in range(4):
            for i in range(32):
                for j in range(32):
                    await axil_write(self.dut, TABLE + p * 0x1000 + (i * 32 + j) * 4, int(grids[p, i, j]))
        self.grids = grids.copy()

    async def send_frame(self, raw, dest=0x2B):
        d = self.dut
        h, w = raw.shape
        for y in range(h):
            for x in range(0, w, PPC):
                while random.random() < self.gap:
                    d.s_axis_tvalid.value = 0
                    await RisingEdge(d.aclk)
                d.s_axis_tdata.value = pack(raw, y, x)
                d.s_axis_tuser.value = int(y == 0 and x == 0)
                d.s_axis_tlast.value = int(x == w - PPC)
                d.s_axis_tdest.value = dest
                d.s_axis_tvalid.value = 1
                while True:
                    await ReadOnly()
                    hs = int(d.s_axis_tready.value)
                    await RisingEdge(d.aclk)
                    if hs:
                        break
            if self.blank:
                d.s_axis_tvalid.value = 0
                await ClockCycles(d.aclk, self.blank)
        d.s_axis_tvalid.value = 0
        if self.vblank:
            await ClockCycles(d.aclk, self.vblank)

    async def monitor(self):
        d = self.dut
        while True:
            rdy = int(random.random() >= self.stall)
            d.m_axis_tready.value = rdy
            await ReadOnly()
            if rdy and int(d.m_axis_tvalid.value):
                self.beats.append((int(d.m_axis_tdata.value), int(d.m_axis_tuser.value),
                                   int(d.m_axis_tlast.value), int(d.m_axis_tdest.value)))
            await RisingEdge(d.aclk)

    async def check(self, raw, tag, dest=0x2B):
        h, w = raw.shape
        n = h * w // PPC
        for _ in range(400000):
            if len(self.beats) >= n:
                break
            await RisingEdge(self.dut.aclk)
        else:
            raise AssertionError(f"{tag}: timeout, {len(self.beats)} of {n} beats")
        beats, self.beats = self.beats[:n], self.beats[n:]
        got = np.zeros((h, w), dtype=np.int64)
        for i, (v, u, l, de) in enumerate(beats):
            y, x = divmod(i * PPC, w)
            assert (u, l, de) == (int(i == 0), int(x == w - PPC), dest), \
                f"{tag}: TUSER {u} TLAST {l} TDEST {de:#x} at row {y} col {x}"
            assert v >> (PPC * BPC) == 0, f"{tag}: padding not 0"
            for k in range(PPC):
                got[y, x + k] = (v >> (k * BPC)) & PMAX
        want = model(raw, self.grids, self.lx, self.ly, self.black, self.bypass)
        bad = np.argwhere(got != want)
        assert len(bad) == 0, (f"{tag} lx {self.lx} ly {self.ly} black {self.black}: {len(bad)} pixels differ, "
                               f"first at {tuple(bad[0])}: got {got[tuple(bad[0])]} want {want[tuple(bad[0])]} "
                               f"in {raw[tuple(bad[0])]}")


async def run_frame(b, h, w, tag):
    raw = picture(h, w)
    await b.send_frame(raw)
    await b.check(raw, tag)


# --------------------------------------------------------------------------- tests
@cocotb.test()
async def registers(dut):
    """Reset values, ID, CELL limits, BYPASS taken at the frame start, STATUS / FRAMES / SIZE."""
    b = Bench(dut)
    await b.start()
    assert await axil_read(dut, ID) == 0x4C534331
    assert await axil_read(dut, CELL) == 0x0808
    assert await axil_read(dut, BYPASS) == 0x101
    assert await axil_read(dut, BLACK) == 0
    await axil_write(dut, CELL, 0)
    assert await axil_read(dut, CELL) == LY_MIN << 8 | LX_MIN
    await axil_write(dut, CELL, 0x0F0F)
    assert await axil_read(dut, CELL) == 0x0A0A
    await b.configure(LX_MIN, 4, 64)
    assert await axil_read(dut, BLACK) == 64
    assert await axil_read(dut, BYPASS) == 0x100, "bypass stays in effect until a frame starts"
    # Off 2026-12-20 (P10): assert await axil_read(dut, TABLE) == 0, "table is write-only"
    assert await axil_read(dut, TABLE) == 4096, "table read-back: gain 1.0 after configuration"
    assert await axil_read(dut, STATUS) == 8, "STATUS bit 3 (shadow table) not set"
    await run_frame(b, 6, 8 * PPC * 4, "identity")              # gains 1.0 after configuration: out = in
    assert await axil_read(dut, BYPASS) == 0
    # Off 2026-12-20 (P10): assert await axil_read(dut, STATUS) == 1  (bit 3: shadow table)
    assert await axil_read(dut, STATUS) == 9
    assert await axil_read(dut, FRAMES) == 1
    assert await axil_read(dut, SIZE) == 6 << 16 | 8 * PPC * 4
    await axil_write(dut, STATUS, 1)
    assert await axil_read(dut, STATUS) == 8


@cocotb.test()
async def vignette(dut):
    """A radial correction on several cell sizes and black levels, gaps and back-pressure."""
    b = Bench(dut)
    await b.start()
    for n, (lx, ly, h, w) in enumerate([(LX_MIN, LY_MIN, 20, 6 << LX_MIN), (LX_MIN + 1, 4, 37, 5 << (LX_MIN + 1)),
                                        (LX_MIN, 5, 70, 3 * (1 << LX_MIN) + 2 * PPC)]):
        await b.configure(lx, ly, random.choice([0, 42, 64]))
        await b.load(shading_grids(h, w, lx, ly))
        await run_frame(b, h, w, f"vignette {n}")


@cocotb.test()
async def random_gains(dut):
    """Random and extreme gains (0 .. 0xFFFF: clamp at 0 and full scale), random black level."""
    b = Bench(dut)
    await b.start()
    for n in range(4):
        lx, ly = LX_MIN + random.randint(0, 1), random.randint(LY_MIN, 5)
        h, w = random.randint(8, 40), PPC * random.randint(4, 3 * (1 << lx) // PPC)
        await b.configure(lx, ly, random.randint(0, 200))
        await b.load(shading_grids(h, w, lx, ly, "extreme" if n % 2 else "random"))
        await run_frame(b, h, w, f"random {n}")


@cocotb.test()
async def full_rate(dut):
    """Back-to-back lines without gaps or back-pressure at the smallest cell: the fetch keeps up, every line
    start waits only for its first columns."""
    b = Bench(dut, gap=0.0, stall=0.0, blank=0, vblank=0)
    await b.start()
    lx, ly = LX_MIN, LY_MIN
    h, w = 24, 8 << lx
    await b.configure(lx, ly, 42)
    await b.load(shading_grids(h, w, lx, ly, "random"))
    t0 = get_sim_time("ns")
    raw1, raw2 = picture(h, w), picture(h, w)
    await b.send_frame(raw1)
    await b.send_frame(raw2)
    t = (get_sim_time("ns") - t0) / 2.5
    beats = 2 * h * w // PPC
    dut._log.info(f"{beats} beats in {t:.0f} clocks: {t / beats - 1:.3f} extra clock per beat, "
                  f"{(t - beats) / (2 * h):.1f} per line")
    await b.check(raw1, "full rate 1")
    await b.check(raw2, "full rate 2")
    assert (t - beats) / (2 * h) < 24


@cocotb.test()
async def grid_too_small(dut):
    """review R6: CELL too small for the frame (more than 32 node columns / rows): past node 31 the gains of node 31
    (no wrap to node 0), STATUS GRID set (write 1 to clear); a frame the grid covers leaves it clear."""
    b = Bench(dut)
    await b.start()
    for n, (lx, ly, h, w) in enumerate([(LX_MIN, LY_MIN, 6, 34 << LX_MIN),               # 34 cells across
                                        (LX_MIN, LY_MIN, (33 << LY_MIN) + 5, 2 << LX_MIN)]):  # 33+ cells down
        await b.configure(lx, ly, 16)
        await b.load(shading_grids(h, w, lx, ly, "random"))      # all 32 x 32 nodes random: a wrap shows
        await run_frame(b, h, w, f"grid {n}")
        st = await axil_read(dut, STATUS) & 7                   # (& 7: bit 3 is the shadow table flag, P10)
        assert st == 3, f"grid {n}: STATUS {st:#x}, GRID not set"
        await axil_write(dut, STATUS, 2)
        assert await axil_read(dut, STATUS) & 7 == 1, "GRID not cleared"
    for h, w in ((31 << LY_MIN, 2 << LX_MIN), (6, 31 << LX_MIN)):   # exactly covered: nodes 0 .. 31
        await run_frame(b, h, w, f"covered {h}x{w}")
        assert await axil_read(dut, STATUS) & 7 == 1, f"GRID set by a {w}x{h} frame the grid covers"
    await b.configure(LX_MIN, LY_MIN, 16, bypass=1)
    await run_frame(b, 6, 34 << LX_MIN, "bypassed")
    assert await axil_read(dut, STATUS) & 7 == 1, "GRID set while bypassed"


@cocotb.test()
async def shadow_table(dut):
    """P10 (2026-12-20): a table loaded while a frame is shaded does not touch that frame (other bank); it takes
    effect at the next frame start (STATUS bit 2 while it waits) and reads back; a table started but not completed
    never takes effect. Fails without P10 (the frame mixes both tables; the table reads 0)."""
    b = Bench(dut, gap=0.0, stall=0.0, blank=0, vblank=0)
    await b.start()
    h, w = 64, 4 << LX_MIN
    await b.configure(LX_MIN, LY_MIN, 20)
    ga = shading_grids(h, w, LX_MIN, LY_MIN, "random")
    gb = shading_grids(h, w, LX_MIN, LY_MIN, "random")
    await b.load(ga)
    await run_frame(b, h, w, "table A")
    # a slow frame with table B loaded during it
    raw = picture(h, w)
    b.gap = 0.95
    sender = cocotb.start_soon(b.send_frame(raw))
    await ClockCycles(dut.aclk, 200)
    b.grids = ga                                                # (the model: the frame keeps table A)
    for p in range(4):
        for i in range(32):
            for j in range(32):
                await axil_write(dut, TABLE + p * 0x1000 + (i * 32 + j) * 4, int(gb[p, i, j]))
    assert not sender.done(), "the frame ended before the table load (test premise)"
    assert await axil_read(dut, STATUS) & 4, "STATUS: completed table not waiting"
    for p, i, j in ((0, 0, 0), (1, 5, 7), (3, 31, 31)):
        assert await axil_read(dut, TABLE + p * 0x1000 + (i * 32 + j) * 4) == gb[p, i, j], "read-back of the new table"
    await sender
    await b.check(raw, "frame during the load: table A only")
    b.gap = 0.0
    b.grids = gb.copy()
    await run_frame(b, h, w, "next frame: table B")
    assert await axil_read(dut, STATUS) & 4 == 0, "STATUS: table still waiting"
    # started, not completed: node (0, 0) of grid 0 only
    await axil_write(dut, TABLE, 1234)
    await run_frame(b, h, w, "incomplete table: B stays")
    assert await axil_read(dut, TABLE) == gb[0, 0, 0], "read-back: the table in effect"


@cocotb.test()
async def bypass_and_settings(dut):
    """Bypass from the next frame on, settings change between frames, a table write between frames."""
    b = Bench(dut)
    await b.start()
    h, w = 16, 4 << LX_MIN
    await b.configure(LX_MIN, LY_MIN, 30)
    await b.load(shading_grids(h, w, LX_MIN, LY_MIN, "random"))
    await run_frame(b, h, w, "on")
    await b.configure(LX_MIN, LY_MIN, 30, bypass=1)
    await run_frame(b, h, w, "bypass")
    await b.configure(LX_MIN + 1, LY_MIN + 1, 0)
    await b.load(shading_grids(h, w, LX_MIN + 1, LY_MIN + 1, "random"))
    await run_frame(b, h, w, "changed")
    if PPC == 1:
        return
    await b.configure(LX_MIN, LY_MIN, 30)
    await run_frame(b, h - 1, w - PPC, "odd size")
