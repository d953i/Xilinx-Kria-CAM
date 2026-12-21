# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""cocotb tests for d9isp_bnr (Bayer noise reduction on raw Bayer video).

Frames (W x H, BPC bits, PPC pixels per beat) are driven with random input gaps and random output back-pressure;
every output pixel and the frame's CHANGED counter are compared with a numpy model of the documented arithmetic
(8 same-colour neighbours, distance x SCALE of the centre's level -> index -> WEIGHT, fixed denominator 2048; a
neighbour outside the frame is replaced by the one on the other side of the pixel). The frame handling (window,
flush, late lines, cut frames) is d9isp_win5, as in test_dpc.py.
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

STATUS, FLUSH, WEIGHT, SCALE = 0x04, 0x10, 0x20, 0x30
CHANGED, FRAME_CNT, SIZE, BYPASS, ID = 0x40, 0x48, 0x4C, 0x78, 0x7C
TEST_FLUSH = 200                # idle clocks that end a frame in these tests
WEIGHT_RESET = [228, 219, 194, 159, 120, 84, 54, 32, 18, 9, 4, 2, 1, 0, 0, 0]


# --------------------------------------------------------------------------- model
class Cfg:
    def __init__(self, weight=None, scale=None, bypass=0):
        self.weight = list(weight if weight is not None else WEIGHT_RESET)
        self.scale = list(scale if scale is not None else [16] * 16)
        self.bypass = bypass

    def __repr__(self):
        return str(self.__dict__)


def model(raw, c):
    """-> filtered frame, number of pixels the filter changes (also in bypass)"""
    v = raw.astype(np.int64)
    h, w = v.shape
    y, x = np.arange(h), np.arange(w)

    def at(i, d, n):                                            # index d away, or on the other side at the border
        return np.where((i + d < 0) | (i + d >= n), i - d, i + d)
    nb = np.stack([v[np.ix_(at(y, dy, h), at(x, dx, w))]
                   for dy, dx in ((-2, -2), (-2, 0), (-2, 2), (0, -2), (0, 2), (2, -2), (2, 0), (2, 2))])
    e = nb - v
    k = np.array(c.scale, dtype=np.int64)[v >> (BPC - 4)]
    idx = np.minimum(15, (np.abs(e) * k) >> 6)
    wt = np.array(c.weight, dtype=np.int64)[idx]
    out = v + (((wt * e).sum(axis=0) + 1024) >> 11)
    assert out.min() >= 0 and out.max() <= PMAX
    changed = int((out != v).sum())
    return (v.copy() if c.bypass else out), changed


# --------------------------------------------------------------------------- pictures
def picture(h, w, kind):
    if kind == "random":                                        # every distance, large sums
        return np.random.randint(0, PMAX + 1, size=(h, w))
    if kind == "extreme":                                       # 0 / full scale: the largest sums of both signs
        return np.random.choice([0, PMAX], size=(h, w))
    if kind == "few":                                           # few levels: ties, distances at the index steps
        return np.random.choice([0, 1, 60, 63, 64, 70, PMAX // 2, PMAX - 1, PMAX], size=(h, w))
    y, x = np.mgrid[0:h, 0:w]
    base = 60 + 2 * x + y + 90 * ((x ^ y) & 1)                  # gentle gradient, G plane brighter
    if kind == "edges":                                         # a strong vertical step
        base = base + (x >= w // 2) * 400
    img = base + np.random.randint(-8, 9, size=(h, w))          # noise
    return np.clip(img, 0, PMAX)


def random_cfg():
    kind = random.choice(("gauss", "random", "flat", "zero"))
    if kind == "gauss":
        s = random.uniform(1, 8)
        wt = [int(round(random.randint(100, 255) * np.exp(-(i / s) ** 2))) for i in range(16)]
    elif kind == "random":
        wt = [random.randint(0, 255) for _ in range(16)]
    elif kind == "flat":
        wt = [random.randint(0, 255)] * 16
    else:
        wt = [0] * 16
    sc = [random.choice((0, 1, 16, 64, 255, random.randint(0, 255))) for _ in range(16)]
    return Cfg(weight=wt, scale=sc, bypass=int(random.random() < 0.15))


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
        for j in range(4):
            await axil_write(d, WEIGHT + 4 * j, sum(c.weight[4 * j + k] << (8 * k) for k in range(4)))
            await axil_write(d, SCALE + 4 * j, sum(c.scale[4 * j + k] << (8 * k) for k in range(4)))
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
        """the next output frame against the model (framing, pixels, counter)"""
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
        want, changed = model(raw, cfg or self.cfg)
        bad = np.argwhere(got != want)
        assert len(bad) == 0, (f"{tag} {cfg or self.cfg}: {len(bad)} pixels differ, first at {tuple(bad[0])}: got "
                               f"{got[tuple(bad[0])]} want {want[tuple(bad[0])]} in {raw[tuple(bad[0])]}")
        if counters:
            await ClockCycles(self.dut.aclk, 30)
            c = await axil_read(self.dut, CHANGED)
            assert c == changed, f"{tag}: CHANGED {c}, want {changed}"
            assert await axil_read(self.dut, SIZE) == h << 16 | w, f"{tag}: SIZE"
        return want, changed



# --------------------------------------------------------------------------- tests
@cocotb.test()
async def registers(dut):
    """Reset values, read-back of both tables, ID; FRAME flag and frame counter."""
    b = Bench(dut)
    cocotb.start_soon(Clock(dut.aclk, 2500, unit="ps").start())
    await b.reset()
    cocotb.start_soon(b.monitor())
    assert await axil_read(dut, ID) == 0x424E5231
    for j in range(4):
        assert await axil_read(dut, WEIGHT + 4 * j) == sum(WEIGHT_RESET[4 * j + k] << (8 * k) for k in range(4))
        assert await axil_read(dut, SCALE + 4 * j) == 0x10101010
    assert await axil_read(dut, FLUSH) == 32768
    assert await axil_read(dut, BYPASS) == 0x101
    c = Cfg(weight=list(range(1, 17)), scale=[255 - i for i in range(16)])
    await b.configure(c)
    for j in range(4):
        assert await axil_read(dut, WEIGHT + 4 * j) == sum(c.weight[4 * j + k] << (8 * k) for k in range(4))
        assert await axil_read(dut, SCALE + 4 * j) == sum(c.scale[4 * j + k] << (8 * k) for k in range(4))
    assert await axil_read(dut, FLUSH) == TEST_FLUSH
    assert await axil_read(dut, BYPASS) == 0x100, "bypass stays in effect until a frame starts"
    assert await axil_read(dut, STATUS) == 0
    raw = picture(8, PPC * 16, "noise")
    await b.send_frame(raw)
    await b.check(raw, "frame")
    assert await axil_read(dut, BYPASS) == 0
    assert await axil_read(dut, STATUS) == 1
    assert await axil_read(dut, FRAME_CNT) == 1
    await axil_write(dut, STATUS, 1)
    assert await axil_read(dut, STATUS) == 0


@cocotb.test()
async def smoothing(dut):
    """Default tables: noise is reduced on flat areas, a strong edge is kept; zero weights = identity."""
    b = Bench(dut)
    await b.start()
    h, w = 12, PPC * 24
    raw = picture(h, w, "noise")
    await b.send_frame(raw)
    want, changed = await b.check(raw, "noise")
    y, x = np.mgrid[0:h, 0:w]
    clean = 60 + 2 * x + y + 90 * ((x ^ y) & 1)
    inner = (slice(2, h - 2), slice(2, w - 2))
    rms = lambda a: float(np.sqrt(np.mean(((a - clean)[inner]) ** 2)))
    dut._log.info(f"noise rms {rms(raw):.2f} -> {rms(want):.2f}")
    assert rms(want) < 0.8 * rms(raw), "noise not reduced"
    assert changed > h * w // 2
    raw = picture(h, w, "edges")
    await b.send_frame(raw)
    want, _ = await b.check(raw, "edge")
    left, right = want[:, w // 2 - 2:w // 2], want[:, w // 2:w // 2 + 2]
    assert right.mean() - left.mean() > 0.95 * (raw[:, w // 2:w // 2 + 2].mean() - raw[:, w // 2 - 2:w // 2].mean()), "the edge is smeared"
    await b.configure(Cfg(weight=[0] * 16))
    raw = picture(h, w, "random")
    await b.send_frame(raw)
    want, changed = await b.check(raw, "zero weights")
    assert changed == 0 and np.array_equal(want, raw)


@cocotb.test()
async def counter_past_24_bits(dut):
    """review R9: CHANGED does not wrap at 2^24 (5120 x 3277 pixels): the accumulator starts the frame just below 2^24
    (set between frames, white box), CHANGED reads the sum."""
    b = Bench(dut)
    await b.start()
    raw = picture(12, PPC * 24, "noise")
    _, changed = model(raw, b.cfg)
    assert changed > 4
    base = (1 << 24) - 3
    await ClockCycles(dut.aclk, 4)
    dut.acc_chg.value = base
    await b.send_frame(raw)
    await b.check(raw, "past 2^24", counters=False)
    await ClockCycles(dut.aclk, 8)
    c = await axil_read(dut, CHANGED)
    assert c == base + changed, f"CHANGED {c:#x}, want {base + changed:#x}"
    await b.send_frame(raw)                                     # and from 0 again with the next frame
    await b.check(raw, "next frame")


@cocotb.test()
async def tables(dut):
    """Table corners on every kind of picture: full weights, SCALE 0 (all index 0) and 255, steps, bypass."""
    b = Bench(dut)
    await b.start()
    h, w = 8, PPC * 12
    cfgs = [Cfg(weight=[255] * 16, scale=[0] * 16), Cfg(weight=[255] * 16, scale=[255] * 16),
            Cfg(weight=[255] + [0] * 15, scale=[64] * 16), Cfg(weight=list(range(255, -1, -16)), scale=[1] * 16),
            Cfg(weight=[228] * 16, scale=[16 * i for i in range(16)]), Cfg()]
    for kind in ("random", "extreme", "few", "noise", "edges"):
        for c in cfgs:
            await b.configure(c)
            raw = picture(h, w, kind)
            await b.send_frame(raw)
            await b.check(raw, f"{kind}")
    await b.configure(Cfg(weight=[255] * 16, scale=[0] * 16, bypass=1))
    raw = picture(h, w, "random")
    await b.send_frame(raw)
    want, changed = await b.check(raw, "bypass")
    assert np.array_equal(want, raw) and changed > 0, "counter runs in bypass"


@cocotb.test()
async def index_steps(dut):
    """Distances just below and at each index step, per level band (SCALE per band)."""
    b = Bench(dut, gap=0, stall=0)
    await b.start()
    h, w = 6, PPC * 8
    sc = [3 + 16 * i for i in range(16)]
    await b.configure(Cfg(weight=[16 * i + 15 for i in range(16)], scale=sc))
    for band in (0, 5, 15):
        base = (band << (BPC - 4)) + 3
        for step in (1, 7, 15):
            d0 = (step * 64 + sc[band] - 1) // sc[band]             # first distance with index >= step
            for d in (d0 - 1, d0):
                raw = np.full((h, w), base)
                raw[2, 4] = max(0, base - d)
                await b.send_frame(raw)
                await b.check(raw, f"band {band} distance {d}")


@cocotb.test()
async def settings_per_frame(dut):
    """Table writes in the middle of a frame take effect at the next one."""
    b = Bench(dut, gap=0.3)
    await b.start()
    h, w = 10, PPC * 10
    old, new = Cfg(), Cfg(weight=[255] * 16, scale=[0] * 16)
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
        raws = [picture(h, w, "noise") for _ in range(4)]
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
async def late_lines(dut):
    """A line gap longer than FLUSH ends the frame: later lines are dropped and flagged, the next frame is clean."""
    b = Bench(dut)
    await b.start()
    h, w = 12, PPC * 8
    raw = picture(h, w, "noise")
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
    raw = picture(h, w, "noise")
    await b.send_frame(raw)
    await b.check(raw, "next frame")
    assert await axil_read(dut, STATUS) == 1


@cocotb.test()
async def sizes(dut):
    """Other sizes; another TDEST; junk before the first SOF; 16 MP line length."""
    b = Bench(dut)
    await b.start()
    junk = picture(3, PPC * 8, "random")
    await b.send_beats(b.frame_beats(junk, sof=False))
    for h, w, dest in ((4, PPC * 8, 0x2B), (5, PPC * 9, 0x12A), (16, PPC * 33, 0x2B)):
        raw = picture(h, w, "noise")
        await b.send_frame(raw, dest=dest)
        await b.check(raw, f"{w}x{h}", dest=dest)
    assert await axil_read(dut, STATUS) == 1, "junk before the first frame is not flagged"
    b.gap, b.stall = 0.02, 0.05
    raw = picture(5, 4656, "random")
    await b.send_frame(raw)
    await b.check(raw, "4656 pixels")


@cocotb.test()
async def reset_mid_frame(dut):
    """aresetn in the middle of a frame, then a clean frame."""
    b = Bench(dut)
    await b.start()
    h, w = 8, PPC * 10
    raw = picture(h, w, "noise")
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
    raw = picture(h, w, "noise")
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
    """Random sizes, tables, gaps and stalls."""
    seed = int(os.environ.get("ISP_SEED", "1"))
    random.seed(seed)
    np.random.seed(seed)
    b = Bench(dut)
    await b.start()
    for n in range(int(os.environ.get("ISP_RUNS", "12"))):
        h, w = random.randint(4, 14), PPC * random.randint(8, 40)
        b.gap, b.stall, b.blank = random.random() * 0.6, random.random() * 0.6, random.choice((0, 5, 40))
        await b.configure(random_cfg())
        raw = picture(h, w, random.choice(("random", "extreme", "few", "noise", "edges")))
        await b.send_frame(raw)
        await b.check(raw, f"run {n}: {w}x{h}")
