# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""cocotb tests for d9isp_dpc (dynamic defect pixel correction on raw Bayer video) and its window d9isp_win5.

Frames (W x H, BPC bits, PPC pixels per beat) are driven with random input gaps and random output back-pressure;
every output pixel and the frame's defect counters are compared with a numpy model of the documented arithmetic
(sort of the 8 same-colour neighbours, limits, thresholds, replacement; a neighbour outside the frame is replaced by
the one on the other side of the pixel).
"""
import os
import random

import numpy as np
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

PPC = int(os.environ.get("ISP_PPC", "2"))
BPC = int(os.environ.get("ISP_BPC", "10"))
PMAX = (1 << BPC) - 1

CTRL, STATUS, HOT_THR, COLD_THR, FLUSH = 0x00, 0x04, 0x08, 0x0C, 0x10
HOT_CNT, COLD_CNT, FRAME_CNT, SIZE, BYPASS, ID = 0x40, 0x44, 0x48, 0x4C, 0x78, 0x7C
TEST_FLUSH = 200                # idle clocks that end a frame in these tests


# --------------------------------------------------------------------------- model
class Cfg:
    def __init__(self, hot=1, cold=1, pair=0, mode=0, habs=32, hrel=32, cabs=32, crel=32, bypass=0):
        self.hot, self.cold, self.pair, self.mode = hot, cold, pair, mode
        self.habs, self.hrel, self.cabs, self.crel, self.bypass = habs, hrel, cabs, crel, bypass

    def __repr__(self):
        return str(self.__dict__)


def model(raw, c):
    """-> corrected frame, hot count, cold count"""
    v = raw.astype(np.int64)
    h, w = v.shape
    y, x = np.arange(h), np.arange(w)

    def at(i, d, n):                                            # index d away, or on the other side at the border
        return np.where((i + d < 0) | (i + d >= n), i - d, i + d)
    nb = [v[np.ix_(at(y, dy, h), at(x, dx, w))]
          for dy, dx in ((-2, -2), (-2, 0), (-2, 2), (0, -2), (0, 2), (2, -2), (2, 0), (2, 2))]
    n = np.sort(np.stack(nb), axis=0)
    hi, lo = (n[6], n[1]) if c.pair else (n[7], n[0])
    med = (n[3] + n[4] + 1) >> 1
    hot = (v - hi > c.habs + ((hi * c.hrel) >> 8)) & (v >= hi) & bool(c.hot)
    cold = (lo - v > c.cabs + ((lo * c.crel) >> 8)) & (v < lo) & bool(c.cold)
    out = v.copy()
    if not c.bypass:
        for d, lim in ((hot, hi), (cold, lo)):
            rep = med if c.mode == 0 else lim if c.mode == 1 else np.full_like(v, PMAX)
            out[d] = rep[d]
    return out, int(hot.sum()), int(cold.sum())


# --------------------------------------------------------------------------- pictures
def picture(h, w, kind):
    if kind == "random":                                        # every comparison path, many "defects"
        return np.random.randint(0, PMAX + 1, size=(h, w))
    if kind == "few":                                           # few levels: ties in the sort and at the thresholds
        return np.random.choice([0, 32, 33, 64, 65, 100, PMAX - 1, PMAX], size=(h, w))
    y, x = np.mgrid[0:h, 0:w]
    base = 80 + 6 * x + 4 * y + 120 * ((x ^ y) & 1)             # gradient, G plane brighter, noise
    img = base + np.random.randint(-6, 7, size=(h, w))
    if kind == "defects":
        for _ in range(max(2, h * w // 60)):
            yy, xx = random.randrange(h), random.randrange(w)
            img[yy, xx] = random.choice((0, PMAX, int(img[yy, xx]) + 150, int(img[yy, xx]) - 90))
    if kind == "pairs":
        for _ in range(max(1, h * w // 100)):
            yy, xx = random.randrange(h), random.randrange(w - 2)
            img[yy, xx] = img[yy, xx + 2] = PMAX
    return np.clip(img, 0, PMAX)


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
    def __init__(self, dut, gap=0.15, stall=0.25, blank=10, vblank=TEST_FLUSH + 60):
        self.dut, self.gap, self.stall, self.blank, self.vblank = dut, gap, stall, blank, vblank
        self.beats = []

    async def start(self, **cfg):
        cocotb.start_soon(Clock(self.dut.aclk, 2500, unit="ps").start())
        await self.reset()
        cocotb.start_soon(self.monitor())
        await self.configure(Cfg(**cfg))

    async def reset(self, cycles=10):
        d = self.dut
        for n in ("tvalid", "tdata", "tuser", "tlast", "tdest"):
            getattr(d, "s_axis_" + n).value = 0
        d.m_axis_tready.value = 0
        for n in ("awvalid", "wvalid", "arvalid"):
            getattr(d, "s_axi_" + n).value = 0
        d.s_axi_bready.value = 1
        d.s_axi_rready.value = 1
        d.aresetn.value = 0
        await ClockCycles(d.aclk, cycles)
        d.aresetn.value = 1
        await ClockCycles(d.aclk, 5)

    async def configure(self, c, flush=TEST_FLUSH):
        d = self.dut
        await axil_write(d, CTRL, c.hot | c.cold << 1 | c.pair << 2 | c.mode << 4)
        await axil_write(d, HOT_THR, c.habs | c.hrel << 16)
        await axil_write(d, COLD_THR, c.cabs | c.crel << 16)
        await axil_write(d, FLUSH, flush)
        await axil_write(d, BYPASS, c.bypass)
        self.cfg = c

    def frame_beats(self, raw, rows=None, sof=True, dest=0x2B):
        h, w = raw.shape
        return [(pack(raw, y, x), int(sof and y == 0 and x == 0), int(x == w - PPC), dest)
                for y in range(h if rows is None else rows) for x in range(0, w, PPC)]

    async def send_beats(self, beats, line_gap=True):
        d = self.dut
        for v, u, l, dest in beats:
            while random.random() < self.gap:
                d.s_axis_tvalid.value = 0
                await RisingEdge(d.aclk)
            d.s_axis_tdata.value = v
            d.s_axis_tuser.value = u
            d.s_axis_tlast.value = l
            d.s_axis_tdest.value = dest
            d.s_axis_tvalid.value = 1
            while True:
                await ReadOnly()
                hs = int(d.s_axis_tready.value)
                await RisingEdge(d.aclk)
                if hs:
                    break
            if l and line_gap and self.blank:
                d.s_axis_tvalid.value = 0
                await ClockCycles(d.aclk, self.blank)
        d.s_axis_tvalid.value = 0

    async def send_frame(self, raw, **kw):
        await self.send_beats(self.frame_beats(raw, **kw))
        if self.vblank:
            await ClockCycles(self.dut.aclk, self.vblank)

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

    async def wait_beats(self, n, timeout=200000):
        for _ in range(timeout):
            if len(self.beats) >= n:
                return
            await RisingEdge(self.dut.aclk)
        raise AssertionError(f"timeout: {len(self.beats)} of {n} output beats")

    async def check(self, raw, tag, cfg=None, counters=True, dest=0x2B):
        """the next output frame against the model (framing, pixels, counters)"""
        h, w = raw.shape
        n = h * w // PPC
        await self.wait_beats(n)
        beats, self.beats = self.beats[:n], self.beats[n:]
        got = np.zeros((h, w), dtype=np.int64)
        for i, (v, u, l, de) in enumerate(beats):
            y, x = divmod(i * PPC, w)
            assert (u, l, de) == (int(i == 0), int(x == w - PPC), dest), \
                f"{tag}: TUSER {u} TLAST {l} TDEST {de:#x} at row {y} col {x}"
            assert v >> (PPC * BPC) == 0, f"{tag}: padding not 0"
            for k in range(PPC):
                got[y, x + k] = (v >> (k * BPC)) & PMAX
        want, hot, cold = model(raw, cfg or self.cfg)
        bad = np.argwhere(got != want)
        assert len(bad) == 0, (f"{tag} {cfg or self.cfg}: {len(bad)} pixels differ, first at {tuple(bad[0])}: got "
                               f"{got[tuple(bad[0])]} want {want[tuple(bad[0])]} in {raw[tuple(bad[0])]}")
        if counters:
            await ClockCycles(self.dut.aclk, 30)
            c = (await axil_read(self.dut, HOT_CNT), await axil_read(self.dut, COLD_CNT))
            assert c == (hot, cold), f"{tag}: counters {c}, want {(hot, cold)}"
            assert await axil_read(self.dut, SIZE) == h << 16 | w, f"{tag}: SIZE"
        return want, hot, cold


# --------------------------------------------------------------------------- tests
@cocotb.test()
async def registers(dut):
    """Reset values, read-back, ID; FRAME flag and frame counter."""
    b = Bench(dut)
    cocotb.start_soon(Clock(dut.aclk, 2500, unit="ps").start())
    await b.reset()
    cocotb.start_soon(b.monitor())
    assert await axil_read(dut, ID) == 0x44504331
    assert await axil_read(dut, CTRL) == 0x03
    assert await axil_read(dut, HOT_THR) == 32 << 16 | 32
    assert await axil_read(dut, COLD_THR) == 32 << 16 | 32
    assert await axil_read(dut, FLUSH) == 16384
    assert await axil_read(dut, BYPASS) == 0x101
    await b.configure(Cfg(hot=0, cold=1, pair=1, mode=2, habs=5, hrel=7, cabs=300, crel=200))
    assert await axil_read(dut, CTRL) == 0x26
    assert await axil_read(dut, HOT_THR) == 7 << 16 | 5
    assert await axil_read(dut, COLD_THR) == 200 << 16 | 300
    assert await axil_read(dut, FLUSH) == TEST_FLUSH
    assert await axil_read(dut, BYPASS) == 0x100, "bypass stays in effect until a frame starts"
    assert await axil_read(dut, STATUS) == 0
    raw = picture(8, 32, "defects")
    await b.send_frame(raw)
    await b.check(raw, "frame")
    assert await axil_read(dut, BYPASS) == 0
    assert await axil_read(dut, STATUS) == 1
    assert await axil_read(dut, FRAME_CNT) == 1
    await axil_write(dut, STATUS, 1)
    assert await axil_read(dut, STATUS) == 0


@cocotb.test()
async def single_defects(dut):
    """One hot and one cold pixel at every position of a flat frame, corners and borders included."""
    b = Bench(dut, gap=0, stall=0, blank=2)
    await b.start()
    h, w = 6, PPC * 8
    for y in range(h):
        for x in (0, 1, 2, 3, w // 2, w - 4, w - 3, w - 2, w - 1):
            raw = np.full((h, w), 200)
            raw[y, x] = PMAX
            raw[(y + 3) % h, (x + 5) % w] = 0
            await b.send_frame(raw)
            want, hot, cold = await b.check(raw, f"defect at {y},{x}", counters=False)
            assert hot == 1 and cold == 1 and np.all(want == 200), f"model at {y},{x}"


@cocotb.test()
async def modes(dut):
    """All replacement modes, hot / cold / pair switches, bypass, on every kind of picture."""
    b = Bench(dut)
    await b.start()
    h, w = 8, PPC * 12
    for kind in ("random", "few", "defects", "pairs"):
        for mode in range(3):
            for pair in (0, 1):
                await b.configure(Cfg(mode=mode, pair=pair))
                raw = picture(h, w, kind)
                await b.send_frame(raw)
                await b.check(raw, f"{kind} mode {mode} pair {pair}")
    for hot, cold in ((1, 0), (0, 1), (0, 0)):
        await b.configure(Cfg(hot=hot, cold=cold))
        raw = picture(h, w, "random")
        await b.send_frame(raw)
        await b.check(raw, f"hot {hot} cold {cold}")
    await b.configure(Cfg(bypass=1, mode=2))
    raw = picture(h, w, "random")
    await b.send_frame(raw)
    want, hot, cold = await b.check(raw, "bypass")
    assert np.array_equal(want, raw) and hot + cold > 0, "counters run in bypass"


@cocotb.test()
async def counters_past_24_bits(dut):
    """review R9: the frame counters do not wrap at 2^24 (5120 x 3277 pixels): the accumulators start the frame just
    below 2^24 (set between frames, white box), HOT_CNT / COLD_CNT read the sum."""
    b = Bench(dut)
    await b.start()
    await b.configure(Cfg())
    raw = picture(12, PPC * 24, "random")                      # many "defects" of both kinds
    _, hot, cold = model(raw, b.cfg)
    assert hot > 4 and cold > 4, (hot, cold)
    base = (1 << 24) - 3
    await ClockCycles(dut.aclk, 4)
    dut.acc_hot.value = base
    dut.acc_cold.value = base
    await b.send_frame(raw)
    await b.check(raw, "past 2^24", counters=False)
    await ClockCycles(dut.aclk, 8)
    c = (await axil_read(dut, HOT_CNT), await axil_read(dut, COLD_CNT))
    assert c == (base + hot, base + cold), f"counters {[hex(v) for v in c]}, want {hex(base + hot)}, {hex(base + cold)}"
    await b.send_frame(raw)                                     # and from 0 again with the next frame
    await b.check(raw, "next frame")


@cocotb.test()
async def thresholds(dut):
    """Threshold corners: 0, full scale, and distances of exactly the threshold and one more."""
    b = Bench(dut)
    await b.start()
    h, w = 8, PPC * 10
    for habs, hrel, cabs, crel in ((0, 0, 0, 0), (PMAX, 255, PMAX, 255), (0, 255, 0, 255), (1, 1, 1, 1), (40, 0, 60, 0)):
        await b.configure(Cfg(habs=habs, hrel=hrel, cabs=cabs, crel=crel))
        for kind in ("random", "few"):
            raw = picture(h, w, kind)
            await b.send_frame(raw)
            await b.check(raw, f"thresholds {kind}")
    lim, habs, hrel = 300, 20, 50
    t = habs + (lim * hrel >> 8)
    await b.configure(Cfg(habs=habs, hrel=hrel, cabs=habs, crel=hrel))
    for d, n in ((t, 0), (t + 1, 1)):
        raw = np.full((h, w), lim)
        raw[4, 8] = lim + d
        raw[2, 3] = lim - d
        await b.send_frame(raw)
        _, hot, cold = await b.check(raw, f"distance {d}")
        assert (hot, cold) == (n, n)


@cocotb.test()
async def settings_per_frame(dut):
    """Writes in the middle of a frame take effect at the next one."""
    b = Bench(dut, gap=0.3)
    await b.start()
    h, w = 10, PPC * 10
    old, new = Cfg(), Cfg(mode=2, pair=1, habs=3, hrel=0, cabs=3, crel=0)
    r0, r1 = picture(h, w, "random"), picture(h, w, "random")
    beats = b.frame_beats(r0)
    await b.send_beats(beats[:len(beats) // 2])
    await b.configure(new)
    await b.send_beats(beats[len(beats) // 2:])
    await ClockCycles(dut.aclk, b.vblank)
    await b.check(r0, "frame with the old settings", cfg=old)
    await b.send_frame(r1)
    await b.check(r1, "frame with the new settings", cfg=new)


@cocotb.test()
async def back_to_back(dut):
    """No blanking at all: the next SOF flushes the last two rows; FLUSH = 0 (never) too."""
    b = Bench(dut, gap=0.05, stall=0.1, blank=0, vblank=0)
    await b.start()
    for flush in (TEST_FLUSH, 0):
        await b.configure(Cfg(), flush=flush)
        h, w = 7, PPC * 16
        raws = [picture(h, w, "defects") for _ in range(4)]
        for r in raws:
            await b.send_frame(r)
        for i, r in enumerate(raws[:3]):
            await b.check(r, f"flush {flush} frame {i}", counters=False)
        await ClockCycles(dut.aclk, 4 * TEST_FLUSH)
        # Off 2026-12-20 (P1): want = h if flush else h - 2  (FLUSH 0: the last two rows waited for the next SOF;
        # now frames 2 and 3 end at the row count learned from frames 0 and 1)
        want = h
        assert len(b.beats) == want * w // PPC, f"FLUSH {flush}: {len(b.beats)} beats of the last frame"
        b.beats.clear()
        await b.reset()


@cocotb.test()
async def idle_flush(dut):
    """The last two rows leave FLUSH clocks after the last line, and not before; line gaps just under FLUSH are fine."""
    b = Bench(dut, gap=0, stall=0, blank=TEST_FLUSH - 10, vblank=0)
    await b.start()
    h, w = 6, PPC * 8
    raw = picture(h, w, "defects")
    await b.send_beats(b.frame_beats(raw))                       # ends with TEST_FLUSH - 10 idle clocks
    assert len(b.beats) == (h - 2) * w // PPC
    await ClockCycles(dut.aclk, 80)
    await b.check(raw, "long line gaps")
    assert await axil_read(dut, STATUS) == 1


@cocotb.test()
async def late_lines(dut):
    """A line gap longer than FLUSH ends the frame: later lines are dropped and flagged, the next frame is clean."""
    b = Bench(dut)
    await b.start()
    h, w = 12, PPC * 8
    raw = picture(h, w, "defects")
    beats = b.frame_beats(raw)
    cut = 7 * w // PPC
    await b.send_beats(beats[:cut])
    await ClockCycles(dut.aclk, TEST_FLUSH + 60)
    await b.send_beats(beats[cut:])
    await ClockCycles(dut.aclk, TEST_FLUSH + 60)
    await b.check(raw[:7], "rows before the gap")
    assert len(b.beats) == 0
    assert await axil_read(dut, STATUS) == 3
    await axil_write(dut, STATUS, 2)
    raw = picture(h, w, "defects")
    await b.send_frame(raw)
    await b.check(raw, "next frame")
    assert await axil_read(dut, STATUS) == 1


@cocotb.test()
async def row_count_end(dut):
    """P1 (2026-12-20): frame end by the learned row count (d9isp_win5). Line gaps longer than FLUSH cut the first
    two frames after each line (late lines, R7); their row counts (late lines included) agree, so from the third frame
    on the idle timer is off: the frame comes whole. Its last two rows leave right after its last line, without FLUSH
    idle clocks or the next SOF. A longer frame ends at the count (the extra lines late, the count dropped); the next
    one ends by the idle timer again; two equal frames, the count holds again. A first line of another width drops
    the count at once (that frame ends by the idle timer, whole). Fails without P1 (the third frame cut again; the
    last rows wait FLUSH clocks)."""
    b = Bench(dut, gap=0, stall=0, blank=TEST_FLUSH + 40, vblank=0)
    await b.start()
    h, w = 6, PPC * 8
    for i in range(2):                                          # cut after every line by the idle timer
        await b.send_frame(picture(h, w, "defects"))
        await ClockCycles(dut.aclk, TEST_FLUSH + 60)
    assert await axil_read(dut, STATUS) & 2, "long line gaps did not cut the first frames (test premise)"
    b.beats.clear()
    await axil_write(dut, STATUS, 3)
    raw = picture(h, w, "defects")
    await b.send_beats(b.frame_beats(raw))                      # each line followed by TEST_FLUSH + 40 idle clocks
    await b.check(raw, "long line gaps, row count known", counters=False)
    assert await axil_read(dut, STATUS) & 2 == 0, "late lines with the row count known"
    # last rows at once: no idle wait, no next SOF
    b.blank = 4
    raw = picture(h, w, "defects")
    await b.send_beats(b.frame_beats(raw))
    await ClockCycles(dut.aclk, 60)
    assert len(b.beats) == h * w // PPC, f"{len(b.beats)} beats 60 clocks after the last line (want {h * w // PPC})"
    await b.check(raw, "last rows at once", counters=False)
    # a longer frame: ends at the count, extra lines late
    b.vblank = TEST_FLUSH + 60
    raw = picture(h + 2, w, "defects")
    await b.send_frame(raw)
    await b.check(raw[:h], "longer frame, cut at the count", counters=False)
    assert len(b.beats) == 0, "beats after the count"
    assert await axil_read(dut, STATUS) & 2, "lines after the count not flagged late"
    await axil_write(dut, STATUS, 3)
    for i in range(3):                                          # idle end, idle end, then the new count
        raw = picture(h + 2, w, "defects")
        await b.send_frame(raw)
        await b.check(raw, f"{h + 2} rows, frame {i}", counters=False)
    assert int(dut.u_win.rows_exp.value) == h + 2, f"row count {int(dut.u_win.rows_exp.value)}, want {h + 2}"
    # another width: the count is dropped at the first line, the frame (more rows than the count) comes whole
    raw = picture(h + 4, w + PPC * 2, "defects")
    await b.send_frame(raw)
    await b.check(raw, "another width", counters=False)
    assert await axil_read(dut, STATUS) & 2 == 0, "late lines after a width change"


@cocotb.test()
async def sizes(dut):
    """Other sizes; another TDEST; junk before the first SOF."""
    b = Bench(dut)
    await b.start()
    junk = picture(3, PPC * 8, "random")
    await b.send_beats(b.frame_beats(junk, sof=False))
    for h, w, dest in ((4, PPC * 8, 0x2B), (5, PPC * 9, 0x12A), (16, PPC * 33, 0x2B)):
        raw = picture(h, w, "defects")
        await b.send_frame(raw, dest=dest)
        await b.check(raw, f"{w}x{h}", dest=dest)
    assert await axil_read(dut, STATUS) == 1, "junk before the first frame is not flagged"


@cocotb.test()
async def wide_lines(dut):
    """16 MP line length (4656 pixels; MAX_COLS 5120)."""
    b = Bench(dut, gap=0.02, stall=0.05)
    await b.start()
    raw = picture(5, 4656, "random")
    await b.send_frame(raw)
    await b.check(raw, "4656 pixels")


@cocotb.test()
async def cut_frames(dut):
    """SOF in the middle of a line or after one row, then clean frames."""
    b = Bench(dut, vblank=0)
    await b.start()
    h, w = 8, PPC * 10
    raw = picture(h, w, "defects")
    beats = b.frame_beats(raw)
    await b.send_beats(beats[:3 * w // PPC + 3])
    await b.send_beats(beats[:w // PPC])
    r2 = picture(h, w, "defects")
    await b.send_frame(r2)
    await ClockCycles(dut.aclk, 2 * TEST_FLUSH)
    n = h * w // PPC
    starts = [i for i, t in enumerate(b.beats) if t[1]]
    assert len(b.beats) - starts[-1] == n, "the whole frame comes last"
    b.beats = b.beats[starts[-1]:]
    await b.check(r2, "frame after the cut ones")


@cocotb.test()
async def reset_mid_frame(dut):
    """aresetn in the middle of a frame, then a clean frame."""
    b = Bench(dut)
    await b.start()
    h, w = 8, PPC * 10
    raw = picture(h, w, "defects")
    beats = b.frame_beats(raw)
    await b.send_beats(beats[:5 * w // PPC + 2])
    await b.reset(3)
    b.beats.clear()
    await b.configure(Cfg())
    await b.send_frame(raw)
    await b.check(raw, "frame after reset")


@cocotb.test()
async def throughput(dut):
    """No gaps, no back-pressure: one beat per clock plus K slots per line (K = 1, at 1 ppc 2)."""
    b = Bench(dut, gap=0, stall=0, blank=0, vblank=0)
    await b.start()
    h, w = 8, PPC * 64
    raw = picture(h, w, "defects")
    beats = b.frame_beats(raw)
    cyc = 0

    async def count():
        nonlocal cyc
        while True:
            await RisingEdge(dut.aclk)
            cyc += 1
    t = cocotb.start_soon(count())
    await b.send_beats(beats)
    used = cyc
    t.cancel()
    ideal = len(beats) + (1 if PPC >= 2 else 2) * h
    dut._log.info(f"{len(beats)} beats in {used} cycles (ideal {ideal})")
    assert used <= ideal + 4
    await ClockCycles(dut.aclk, TEST_FLUSH + 60)
    await b.check(raw, "throughput frame")


@cocotb.test()
async def random_regression(dut):
    """Random sizes, settings, gaps and stalls."""
    seed = int(os.environ.get("ISP_SEED", "1"))
    random.seed(seed)
    np.random.seed(seed)
    b = Bench(dut)
    await b.start()
    for n in range(int(os.environ.get("ISP_RUNS", "12"))):
        h, w = random.randint(4, 14), PPC * random.randint(8, 40)
        b.gap, b.stall, b.blank = random.random() * 0.6, random.random() * 0.6, random.choice((0, 5, 40))
        await b.configure(Cfg(hot=random.random() < 0.9, cold=random.random() < 0.9, pair=random.randint(0, 1),
                              mode=random.randint(0, 2), habs=random.choice((0, 8, 32, 200)), hrel=random.randint(0, 255),
                              cabs=random.choice((0, 8, 32, 200)), crel=random.randint(0, 255),
                              bypass=random.random() < 0.15))
        raw = picture(h, w, random.choice(("random", "few", "defects", "pairs")))
        await b.send_frame(raw)
        await b.check(raw, f"run {n}: {w}x{h}")
