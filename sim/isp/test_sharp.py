# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""cocotb tests for d9isp_sharp (unsharp mask on the brightness of RGB video).

Frames (W x H RGB, BPC bits per component, PPC pixels per beat) are driven with random input gaps and random output
back-pressure; every output pixel and the frame's CHANGED counter are compared with a numpy model of the documented
arithmetic (Y = (R + 2G + B + 2) >> 2, 5x5 Gaussian 1 4 6 4 1 with the row / column on the other side of the centre
standing in at the borders, detail, coring, x STRENGTH / 64, limit, the same amount added to R, G, B with clamp).
The frame handling is d9isp_win5 (as test_dpc.py / test_bnr.py); here also the RGB FIFO next to it.
"""
import os
import random

import numpy as np
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

PPC = int(os.environ.get("ISP_PPC", "4"))
BPC = int(os.environ.get("ISP_BPC", "10"))
PMAX = (1 << BPC) - 1
SC = max(BPC - 10, 0)

STATUS, FLUSH, STRENGTH, THRESH, LIMIT = 0x04, 0x10, 0x20, 0x24, 0x28
CHANGED, FRAME_CNT, SIZE, BYPASS, ID = 0x40, 0x48, 0x4C, 0x78, 0x7C
TEST_FLUSH = 200                # idle clocks that end a frame in these tests
K5 = np.array([1, 4, 6, 4, 1], dtype=np.int64)


# --------------------------------------------------------------------------- model
class Cfg:
    def __init__(self, strength=64, thresh=4 << SC, limit=64 << SC, bypass=0):
        self.strength, self.thresh, self.limit, self.bypass = strength, thresh, limit, bypass

    def __repr__(self):
        return str(self.__dict__)


def model(img, c):
    """img: H x W x 3 (components 0 G, 1 B, 2 R) -> output frame, number of pixels the filter changes"""
    v = img.astype(np.int64)
    h, w, _ = v.shape
    g, b, r = v[..., 0], v[..., 1], v[..., 2]
    y = (r + 2 * g + b + 2) >> 2
    yy, xx = np.arange(h), np.arange(w)

    def at(i, d, n):                                            # d away, or on the other side at the border
        return np.where((i + d < 0) | (i + d >= n), i - d, i + d)
    s = np.zeros((h, w), dtype=np.int64)
    for dy in range(-2, 3):
        for dx in range(-2, 3):
            s += K5[dy + 2] * K5[dx + 2] * y[np.ix_(at(yy, dy, h), at(xx, dx, w))]
    blur = (s + 128) >> 8
    d = y - blur
    co = np.maximum(np.abs(d) - c.thresh, 0)
    a = np.minimum((co * c.strength) >> 6, c.limit)
    dl = np.where(d < 0, -a, a)
    out = np.clip(v + dl[..., None], 0, PMAX)
    changed = int(np.any(out != v, axis=-1).sum())
    return (v.copy() if c.bypass else out), changed


# --------------------------------------------------------------------------- pictures
def picture(h, w, kind):
    if kind == "random":
        return np.random.randint(0, PMAX + 1, size=(h, w, 3))
    if kind == "extreme":                                       # 0 / full scale: largest details, clamps
        return np.random.choice([0, PMAX], size=(h, w, 3))
    if kind == "grey":                                          # equal components, black and white dots
        p = np.random.choice([0, 1, PMAX // 2, PMAX - 1, PMAX], size=(h, w))
        return np.stack([p, p, p], axis=-1)
    yy, xx = np.mgrid[0:h, 0:w]
    s = PMAX / 1023
    base = (200 + 3 * xx + 2 * yy) * s
    if kind == "edges":                                         # a vertical and a horizontal step
        base = base + ((xx >= w // 2) * 300 + (yy >= h // 2) * 150) * s
    img = np.stack([base, base * 0.8, base * 0.6], axis=-1) + np.random.randint(-6, 7, size=(h, w, 3)) * s
    return np.clip(np.round(img), 0, PMAX).astype(np.int64)


def random_cfg():
    return Cfg(strength=random.choice((0, 16, 64, 128, 255, random.randint(0, 255))),
               thresh=random.choice((0, 1, 4, 30, PMAX, random.randint(0, PMAX))),
               limit=random.choice((0, 1, 64, PMAX, random.randint(0, PMAX))),
               bypass=int(random.random() < 0.15))


def pack(img, y, x):
    v = 0
    for k in range(PPC):
        for c in range(3):
            v |= int(img[y, x + k, c]) << ((3 * k + c) * BPC)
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
        await axil_write(d, STRENGTH, c.strength)
        await axil_write(d, THRESH, c.thresh)
        await axil_write(d, LIMIT, c.limit)
        await axil_write(d, FLUSH, flush)
        await axil_write(d, BYPASS, c.bypass)
        self.cfg = c

    def frame_beats(self, img, rows=None, sof=True, dest=1):
        h, w, _ = img.shape
        return [(pack(img, y, x), int(sof and y == 0 and x == 0), int(x == w - PPC), dest)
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

    async def send_frame(self, img, **kw):
        await self.send_beats(self.frame_beats(img, **kw))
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

    async def wait_beats(self, n, timeout=400000):
        for _ in range(timeout):
            if len(self.beats) >= n:
                return
            await RisingEdge(self.dut.aclk)
        raise AssertionError(f"timeout: {len(self.beats)} of {n} output beats")

    async def check(self, img, tag, cfg=None, counters=True, dest=1):
        """the next output frame against the model (framing, pixels, counter)"""
        h, w, _ = img.shape
        n = h * w // PPC
        await self.wait_beats(n)
        beats, self.beats = self.beats[:n], self.beats[n:]
        got = np.zeros((h, w, 3), dtype=np.int64)
        for i, (v, u, l, de) in enumerate(beats):
            y, x = divmod(i * PPC, w)
            assert (u, l, de) == (int(i == 0), int(x == w - PPC), dest), \
                f"{tag}: TUSER {u} TLAST {l} TDEST {de:#x} at row {y} col {x}"
            assert v >> (3 * PPC * BPC) == 0, f"{tag}: padding not 0"
            for k in range(PPC):
                for c in range(3):
                    got[y, x + k, c] = (v >> ((3 * k + c) * BPC)) & PMAX
        want, changed = model(img, cfg or self.cfg)
        bad = np.argwhere(np.any(got != want, axis=-1))
        assert len(bad) == 0, (f"{tag} {cfg or self.cfg}: {len(bad)} pixels differ, first at {tuple(bad[0])}: got "
                               f"{got[tuple(bad[0])]} want {want[tuple(bad[0])]} in {img[tuple(bad[0])]}")
        if counters:
            await ClockCycles(self.dut.aclk, 30)
            c = await axil_read(self.dut, CHANGED)
            assert c == changed, f"{tag}: CHANGED {c}, want {changed}"
            assert await axil_read(self.dut, SIZE) == h << 16 | w, f"{tag}: SIZE"
        return want, changed


# --------------------------------------------------------------------------- tests
@cocotb.test()
async def registers(dut):
    """Reset values, read-back, ID; FRAME flag and frame counter."""
    b = Bench(dut)
    cocotb.start_soon(Clock(dut.aclk, 2500, unit="ps").start())
    await b.reset()
    cocotb.start_soon(b.monitor())
    assert await axil_read(dut, ID) == 0x53485031
    assert await axil_read(dut, STRENGTH) == 64
    assert await axil_read(dut, THRESH) == 4 << SC
    assert await axil_read(dut, LIMIT) == 64 << SC
    assert await axil_read(dut, FLUSH) == 98304
    assert await axil_read(dut, BYPASS) == 0x101
    c = Cfg(strength=200, thresh=PMAX - 3, limit=PMAX - 5)
    await b.configure(c)
    assert await axil_read(dut, STRENGTH) == 200
    assert await axil_read(dut, THRESH) == PMAX - 3
    assert await axil_read(dut, LIMIT) == PMAX - 5
    assert await axil_read(dut, FLUSH) == TEST_FLUSH
    assert await axil_read(dut, BYPASS) == 0x100, "bypass stays in effect until a frame starts"
    assert await axil_read(dut, STATUS) == 0
    await b.configure(Cfg())
    img = picture(8, PPC * 16, "noise")
    await b.send_frame(img)
    await b.check(img, "frame")
    assert await axil_read(dut, BYPASS) == 0
    assert await axil_read(dut, STATUS) == 1
    assert await axil_read(dut, FRAME_CNT) == 1
    await axil_write(dut, STATUS, 1)
    assert await axil_read(dut, STATUS) == 0


@cocotb.test()
async def sharpening(dut):
    """Defaults: an edge gets steeper (over- / undershoot within LIMIT), flat noise under THRESH stays; STRENGTH 0 and
    a THRESH above every detail are the identity."""
    b = Bench(dut)
    await b.start()
    h, w = 12, PPC * 16
    img = picture(h, w, "edges")
    await b.send_frame(img)
    want, changed = await b.check(img, "edges")
    col = w // 2
    rise_in = int(img[h // 4, col, 0]) - int(img[h // 4, col - 1, 0])
    rise_out = int(want[h // 4, col, 0]) - int(want[h // 4, col - 1, 0])
    dut._log.info(f"edge step {rise_in} -> {rise_out}, {changed} pixels changed")
    assert rise_out > rise_in, "the edge is not steeper"
    for c in (Cfg(strength=0), Cfg(thresh=PMAX)):
        await b.configure(c)
        img = picture(h, w, "random")
        await b.send_frame(img)
        want, changed = await b.check(img, f"identity {c}")
        assert changed == 0 and np.array_equal(want, img)


@cocotb.test()
async def corners(dut):
    """Every kind of picture with strong, clipped and limited settings; bypass (the counter still runs)."""
    b = Bench(dut)
    await b.start()
    h, w = 8, PPC * 12
    cfgs = [Cfg(strength=255, thresh=0, limit=PMAX), Cfg(strength=255, thresh=0, limit=1), Cfg(strength=1, thresh=0),
            Cfg(strength=128, thresh=30 << SC, limit=PMAX), Cfg(limit=0), Cfg()]
    for kind in ("random", "extreme", "grey", "noise", "edges"):
        for c in cfgs:
            await b.configure(c)
            img = picture(h, w, kind)
            await b.send_frame(img)
            await b.check(img, kind)
    await b.configure(Cfg(strength=255, thresh=0, limit=PMAX, bypass=1))
    img = picture(h, w, "random")
    await b.send_frame(img)
    want, changed = await b.check(img, "bypass")
    assert np.array_equal(want, img) and changed > 0, "counter runs in bypass"


@cocotb.test()
async def settings_per_frame(dut):
    """Writes in the middle of a frame take effect at the next one."""
    b = Bench(dut, gap=0.3)
    await b.start()
    h, w = 10, PPC * 10
    old, new = Cfg(), Cfg(strength=255, thresh=0, limit=PMAX)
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
    """No blanking: the next SOF flushes the last two rows; frames of other heights in between; FLUSH = 0 too."""
    b = Bench(dut, gap=0.05, stall=0.1, blank=0, vblank=0)
    await b.start()
    for flush in (TEST_FLUSH, 0):
        await b.configure(Cfg(strength=200, thresh=0, limit=PMAX), flush=flush)
        w = PPC * 16
        imgs = [picture(h, w, "noise") for h in (7, 4, 9, 5)]
        for im in imgs:
            await b.send_frame(im)
        for i, im in enumerate(imgs[:3]):
            await b.check(im, f"flush {flush} frame {i}", counters=False)
        await ClockCycles(dut.aclk, 4 * TEST_FLUSH)
        h = imgs[3].shape[0]
        want = h if flush else h - 2
        assert len(b.beats) == want * w // PPC, f"FLUSH {flush}: {len(b.beats)} beats of the last frame"
        b.beats.clear()
        await b.reset()


@cocotb.test()
async def late_lines(dut):
    """A line gap longer than FLUSH ends the frame: later lines are dropped and flagged, the next frame is clean."""
    b = Bench(dut)
    await b.start()
    h, w = 12, PPC * 8
    img = picture(h, w, "noise")
    beats = b.frame_beats(img)
    cut = 7 * w // PPC
    await b.send_beats(beats[:cut])
    await ClockCycles(dut.aclk, TEST_FLUSH + 60)
    await b.send_beats(beats[cut:])
    await ClockCycles(dut.aclk, TEST_FLUSH + 60)
    await b.check(img[:7], "rows before the gap")
    assert len(b.beats) == 0
    assert await axil_read(dut, STATUS) == 3
    await axil_write(dut, STATUS, 2)
    img = picture(h, w, "noise")
    await b.send_frame(img)
    await b.check(img, "next frame")
    assert await axil_read(dut, STATUS) == 1


@cocotb.test()
async def cut_frames(dut):
    """SOF in the middle of a line or after one row: the frames after them come out right (the RGB FIFO re-syncs)."""
    b = Bench(dut, vblank=0)
    await b.start(strength=200, thresh=0, limit=PMAX)
    h, w = 8, PPC * 10
    img = picture(h, w, "random")
    beats = b.frame_beats(img)
    await b.send_beats(beats[:3 * w // PPC + 3])
    await b.send_beats(beats[:w // PPC])
    await b.send_beats(beats[:5 * w // PPC + 1])
    r2, r3 = picture(h, w, "random"), picture(h, w, "noise")
    await b.send_frame(r2)
    await ClockCycles(dut.aclk, 2 * TEST_FLUSH)
    n = h * w // PPC
    starts = [i for i, t in enumerate(b.beats) if t[1]]
    assert len(b.beats) - starts[-1] == n, "the whole frame comes last"
    b.beats = b.beats[starts[-1]:]
    await b.check(r2, "frame after the cut ones", counters=False)
    b.vblank = TEST_FLUSH + 60
    await b.send_frame(r3)
    await b.check(r3, "and the next one")


@cocotb.test()
async def sizes(dut):
    """Other sizes; another TDEST; junk before the first SOF; sensor-length lines (the RGB FIFO holds two of them)."""
    b = Bench(dut)
    await b.start(strength=150, thresh=2, limit=PMAX)
    junk = picture(3, PPC * 8, "random")
    await b.send_beats(b.frame_beats(junk, sof=False))
    for h, w, dest in ((4, PPC * 8, 1), (5, PPC * 9, 0), (16, PPC * 33, 1)):
        img = picture(h, w, "noise")
        await b.send_frame(img, dest=dest)
        await b.check(img, f"{w}x{h}", dest=dest)
    assert await axil_read(dut, STATUS) == 1, "junk before the first frame is not flagged"
    b.gap, b.stall = 0.02, 0.3
    for w in (4208, 4656, 5120):
        img = picture(5, w, "random")
        await b.send_frame(img)
        await b.check(img, f"{w} pixels")


@cocotb.test()
async def reset_mid_frame(dut):
    """aresetn in the middle of a frame, then a clean frame."""
    b = Bench(dut)
    await b.start()
    h, w = 8, PPC * 10
    img = picture(h, w, "noise")
    beats = b.frame_beats(img)
    await b.send_beats(beats[:5 * w // PPC + 2])
    await b.reset(3)
    b.beats.clear()
    await b.configure(Cfg())
    await b.send_frame(img)
    await b.check(img, "frame after reset")


@cocotb.test()
async def throughput(dut):
    """No gaps, no back-pressure: one beat per clock plus K slots per line (K = 1, at 1 ppc 2)."""
    b = Bench(dut, gap=0, stall=0, blank=0, vblank=0)
    await b.start()
    h, w = 8, PPC * 64
    img = picture(h, w, "noise")
    beats = b.frame_beats(img)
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
    await b.check(img, "throughput frame")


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
        await b.configure(random_cfg())
        img = picture(h, w, random.choice(("random", "extreme", "grey", "noise", "edges")))
        await b.send_frame(img)
        await b.check(img, f"run {n}: {w}x{h}")
