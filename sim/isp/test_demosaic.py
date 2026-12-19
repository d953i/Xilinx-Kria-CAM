# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""cocotb tests for d9isp_demosaic (Bayer demosaic with input bit remap, v_demosaic registers).

Frames are random or structured Bayer images (W x H, IN_BPC = 10 bits, PPC pixels per beat, pixel k in
TDATA[10k+9:10k]) driven with random input gaps and random output back-pressure. Every output pixel is compared
bit-exactly with a numpy model of Malvar-He-Cutler with mirrored borders.
"""
import os
import random

import numpy as np
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge, Timer

PPC = int(os.environ.get("ISP_PPC", "2"))
BPC = int(os.environ.get("ISP_BPC", "10"))
IN_BPC = 10
PMAX = (1 << BPC) - 1
IN_TDATA_W = ((PPC * IN_BPC + 7) // 8) * 8
TDATA_W = ((3 * PPC * BPC + 7) // 8) * 8

AP_CTRL, GIE, IER, ISR, WIDTH, HEIGHT, BAYER = 0x00, 0x04, 0x08, 0x0C, 0x10, 0x18, 0x28
CLK_PS = 2222


# --------------------------------------------------------------------------- model
def colour_map(h, w, bayer):
    y = np.arange(h)[:, None]
    x = np.arange(w)[None, :]
    return (((y & 1) ^ (bayer >> 1)) << 1) | ((x & 1) ^ (bayer & 1))


def model(raw, bayer):
    """raw: H x W input codes (IN_BPC bits) -> H x W x 3 (R, G, B), BPC bits."""
    v = (raw.astype(np.int64) >> (IN_BPC - BPC))
    h, w = v.shape
    p = np.pad(v, 2, mode="reflect")

    def s(dy, dx):
        return p[2 + dy:2 + dy + h, 2 + dx:2 + dx + w]

    c = s(0, 0)
    n1, s1, w1, e1 = s(-1, 0), s(1, 0), s(0, -1), s(0, 1)
    n2, s2, w2, e2 = s(-2, 0), s(2, 0), s(0, -2), s(0, 2)
    d = s(-1, -1) + s(-1, 1) + s(1, -1) + s(1, 1)
    kg = 8 * c + 4 * (n1 + s1 + w1 + e1) - 2 * (n2 + s2 + w2 + e2)
    kh = 10 * c + 8 * (w1 + e1) - 2 * (w2 + e2) - 2 * d + (n2 + s2)
    kv = 10 * c + 8 * (n1 + s1) - 2 * (n2 + s2) - 2 * d + (w2 + e2)
    kd = 12 * c + 4 * d - 3 * (n2 + s2 + w2 + e2)

    def cl(k):
        return np.clip((k + 8) >> 4, 0, PMAX)

    kg, kh, kv, kd = cl(kg), cl(kh), cl(kv), cl(kd)
    col = colour_map(h, w, bayer)
    r = np.select([col == 0, col == 1, col == 2, col == 3], [c, kh, kv, kd])
    g = np.select([col == 0, col == 1, col == 2, col == 3], [kg, c, c, kg])
    b = np.select([col == 0, col == 1, col == 2, col == 3], [kd, kv, kh, c])
    return np.stack([r, g, b], axis=-1)


def pack_in(raw, y, x):
    v = 0
    for k in range(PPC):
        v |= int(raw[y, x + k]) << (k * IN_BPC)
    return v


def unpack_out(v):
    px = []
    for k in range(PPC):
        g = (v >> ((3 * k + 0) * BPC)) & PMAX
        b = (v >> ((3 * k + 1) * BPC)) & PMAX
        r = (v >> ((3 * k + 2) * BPC)) & PMAX
        px.append((r, g, b))
    return px


def rand_img(h, w, kind="random"):
    if kind == "random":
        return np.random.randint(0, 1 << IN_BPC, size=(h, w))
    if kind == "edges":       # flat areas with hard steps: drives the kernels into both clamps
        img = np.zeros((h, w), dtype=np.int64)
        img[:, w // 2:] = (1 << IN_BPC) - 1
        img[h // 2:, :] ^= (1 << IN_BPC) - 1
        return img
    if kind == "checker":     # one colour plane bright, the others dark
        img = np.zeros((h, w), dtype=np.int64)
        img[0::2, 1::2] = (1 << IN_BPC) - 1
        return img
    raise ValueError(kind)


# --------------------------------------------------------------------------- AXI-Lite
async def axil_write(dut, addr, data):
    d = dut
    d.s_axi_CTRL_awaddr.value = addr
    d.s_axi_CTRL_awvalid.value = 1
    d.s_axi_CTRL_wdata.value = data & 0xFFFFFFFF
    d.s_axi_CTRL_wstrb.value = 0xF
    d.s_axi_CTRL_wvalid.value = 1
    d.s_axi_CTRL_bready.value = 1
    while True:
        await ReadOnly()
        hs = int(d.s_axi_CTRL_awready.value)
        await RisingEdge(d.ap_clk)
        if hs:
            break
    d.s_axi_CTRL_awvalid.value = 0
    d.s_axi_CTRL_wvalid.value = 0
    while True:
        await ReadOnly()
        hs = int(d.s_axi_CTRL_bvalid.value)
        await RisingEdge(d.ap_clk)
        if hs:
            break


async def axil_read(dut, addr):
    d = dut
    d.s_axi_CTRL_araddr.value = addr
    d.s_axi_CTRL_arvalid.value = 1
    d.s_axi_CTRL_rready.value = 1
    while True:
        await ReadOnly()
        hs = int(d.s_axi_CTRL_arready.value)
        await RisingEdge(d.ap_clk)
        if hs:
            break
    d.s_axi_CTRL_arvalid.value = 0
    while True:
        await ReadOnly()
        if int(d.s_axi_CTRL_rvalid.value):
            v = int(d.s_axi_CTRL_rdata.value)
            await RisingEdge(d.ap_clk)
            return v
        await RisingEdge(d.ap_clk)


# --------------------------------------------------------------------------- bench
class Bench:
    def __init__(self, dut, gap=0.15, stall=0.25, blank=40):
        self.dut = dut
        self.gap = gap
        self.stall = stall
        self.blank = blank
        self.beats = []          # output beats: (tdata, tuser, tlast)
        self.in_cycles = 0
        self.accepted = 0
        self._mon = None

    async def start(self):
        d = self.dut
        cocotb.start_soon(Clock(d.ap_clk, CLK_PS // 2 * 2, unit="ps").start())
        await self.reset()
        self._mon = cocotb.start_soon(self.monitor())

    async def reset(self, cycles=10):
        d = self.dut
        d.s_axis_video_tvalid.value = 0
        d.s_axis_video_tdata.value = 0
        d.s_axis_video_tuser.value = 0
        d.s_axis_video_tlast.value = 0
        d.s_axis_video_tdest.value = 0
        d.m_axis_video_tready.value = 1
        for n in ("awvalid", "wvalid", "arvalid"):
            getattr(d, "s_axi_CTRL_" + n).value = 0
        d.s_axi_CTRL_bready.value = 1
        d.s_axi_CTRL_rready.value = 1
        d.ap_rst_n.value = 0
        await ClockCycles(d.ap_clk, cycles)
        d.ap_rst_n.value = 1
        await ClockCycles(d.ap_clk, 5)

    async def configure(self, w, h, bayer, start=True):
        await axil_write(self.dut, WIDTH, w)
        await axil_write(self.dut, HEIGHT, h)
        await axil_write(self.dut, BAYER, bayer)
        if start:
            await axil_write(self.dut, AP_CTRL, 0x81)

    async def send_beats(self, beats):
        """beats: list of (tdata, tuser, tlast)."""
        d = self.dut
        i = 0
        while i < len(beats):
            if random.random() >= self.gap:
                v, u, l = beats[i]
                d.s_axis_video_tdata.value = v
                d.s_axis_video_tuser.value = u
                d.s_axis_video_tlast.value = l
                d.s_axis_video_tdest.value = random.getrandbits(10)
                d.s_axis_video_tvalid.value = 1
                while True:
                    await ReadOnly()
                    hs = int(d.s_axis_video_tready.value)
                    await RisingEdge(d.ap_clk)
                    self.in_cycles += 1
                    if hs:
                        break
                self.accepted += 1
                i += 1
            else:
                d.s_axis_video_tvalid.value = 0
                await RisingEdge(d.ap_clk)
                self.in_cycles += 1
        d.s_axis_video_tvalid.value = 0

    def frame_beats(self, raw, rows=None, sof=True):
        h, w = raw.shape
        out = []
        for y in range(h if rows is None else rows):
            for x in range(0, w, PPC):
                out.append((pack_in(raw, y, x), int(sof and y == 0 and x == 0), int(x == w - PPC)))
        return out

    async def send_frame(self, raw, rows=None):
        await self.send_beats(self.frame_beats(raw, rows))
        self.dut.s_axis_video_tvalid.value = 0
        await ClockCycles(self.dut.ap_clk, self.blank)

    async def monitor(self):
        d = self.dut
        while True:
            rdy = int(random.random() >= self.stall)
            d.m_axis_video_tready.value = rdy
            await ReadOnly()
            if rdy and int(d.m_axis_video_tvalid.value):
                self.beats.append((int(d.m_axis_video_tdata.value), int(d.m_axis_video_tuser.value),
                                   int(d.m_axis_video_tlast.value)))
            await RisingEdge(d.ap_clk)

    async def wait_beats(self, n, timeout=200000):
        for _ in range(timeout):
            if len(self.beats) >= n:
                return
            await RisingEdge(self.dut.ap_clk)
        raise AssertionError(f"timeout: {len(self.beats)} of {n} output beats")

    def take_frame(self, h, w):
        """Pop one frame of output beats and check its framing; returns H x W x 3."""
        n = h * w // PPC
        assert len(self.beats) >= n, f"{len(self.beats)} beats, want {n}"
        beats, self.beats = self.beats[:n], self.beats[n:]
        img = np.zeros((h, w, 3), dtype=np.int64)
        for i, (v, u, l) in enumerate(beats):
            y, x = divmod(i * PPC, w)
            assert u == int(i == 0), f"TUSER {u} at beat {i} (row {y}, col {x})"
            assert l == int(x == w - PPC), f"TLAST {l} at beat {i} (row {y}, col {x})"
            for k, px in enumerate(unpack_out(v)):
                img[y, x + k] = px
        return img


def compare(got, want, tag):
    bad = np.argwhere(np.any(got != want, axis=-1))
    if len(bad):
        y, x = bad[0]
        raise AssertionError(f"{tag}: {len(bad)} pixels differ, first at row {y} col {x}: "
                             f"got {tuple(got[y, x])} want {tuple(want[y, x])}")


# --------------------------------------------------------------------------- tests
@cocotb.test()
async def regs(dut):
    """Register read-back, ap_start/ap_done/ap_idle, interrupt."""
    b = Bench(dut, gap=0, stall=0)
    await b.start()
    assert await axil_read(dut, BAYER) == 1, "BAYER_DEFAULT"
    assert (await axil_read(dut, AP_CTRL)) & 0x87 == 0x04, "idle after reset"
    await b.configure(32, 8, 2, start=False)
    assert await axil_read(dut, WIDTH) == 32
    assert await axil_read(dut, HEIGHT) == 8
    assert await axil_read(dut, BAYER) == 2
    await axil_write(dut, GIE, 1)
    await axil_write(dut, IER, 1)
    await axil_write(dut, AP_CTRL, 0x01)                     # single frame, no auto restart
    assert (await axil_read(dut, AP_CTRL)) & 0x87 == 0x01
    raw = rand_img(8, 32)
    await b.send_frame(raw)
    await b.wait_beats(8 * 32 // PPC)
    compare(b.take_frame(8, 32), model(raw, 2), "frame")
    assert int(dut.interrupt.value) == 1
    v = await axil_read(dut, AP_CTRL)
    assert v & 0x87 == 0x06, f"done + idle, start cleared: {v:#x}"
    assert (await axil_read(dut, AP_CTRL)) & 0x02 == 0, "ap_done clears on read"
    assert await axil_read(dut, ISR) == 1
    await axil_write(dut, ISR, 1)
    assert await axil_read(dut, ISR) == 0
    assert int(dut.interrupt.value) == 0
    # not started: the next SOF waits (the input slice holds 2 beats)
    b.accepted = 0
    raw = rand_img(8, 32)
    sender = cocotb.start_soon(b.send_beats(b.frame_beats(raw)))
    await ClockCycles(dut.ap_clk, 100)
    assert len(b.beats) == 0
    assert b.accepted <= 2, f"{b.accepted} beats taken before ap_start"
    await axil_write(dut, AP_CTRL, 0x81)
    assert (await axil_read(dut, AP_CTRL)) & 0x87 == 0x81
    await sender
    await b.wait_beats(8 * 32 // PPC)
    compare(b.take_frame(8, 32), model(raw, 2), "frame after start")


@cocotb.test()
async def isr_write_at_frame_end(dut):
    """R11 (review 2026-12-17): ISR writes (toggling no bit) in back-to-back bus cycles while frames end. A frame end
    in the clock of such a write must still set ISR[0] (the write used to win): checked in every such clock and
    after every frame."""
    from status_race import hammer, start_watch, v
    b = Bench(dut, gap=0.1, stall=0.1)
    await b.start()
    w, h = 32, 4
    await b.configure(w, h, 0)
    await axil_write(dut, GIE, 1)
    await axil_write(dut, IER, 1)
    stop = [False]
    hits = start_watch(dut.ap_clk, stop,
                       lambda: v(dut.wr_en) and v(dut.wr_idx) == 3 and v(dut.frame_end) and v(dut.ier) & 1
                       and not v(dut.isr) & 1,
                       lambda: v(dut.isr) & 1, "frame end in the clock of an ISR write lost")
    rng = random.Random(5)
    for f in range(32):
        quiet = [False]
        ham = cocotb.start_soon(hammer(lambda: axil_write(dut, ISR, 0), quiet, dut.ap_clk, rng))
        raw = rand_img(h, w)
        await b.send_frame(raw)
        await b.wait_beats(h * w // PPC)
        await ClockCycles(dut.ap_clk, 10)
        quiet[0] = True
        await ham
        compare(b.take_frame(h, w), model(raw, 0), f"frame {f}")
        assert await axil_read(dut, ISR) == 1, f"frame {f}: ISR[0] not set"
        await axil_write(dut, ISR, 1)
    stop[0] = True
    n = await hits
    dut._log.info(f"{n} frame ends in the clock of an ISR write")
    assert n > 0, "no frame end met an ISR write: R11 not exercised"


@cocotb.test()
async def bayer_phases(dut):
    """All four CFA phases, random and structured images, gaps and back-pressure."""
    b = Bench(dut)
    await b.start()
    w, h = 32, 8
    for bayer in range(4):
        await b.configure(w, h, bayer)
        for kind in ("random", "edges", "checker"):
            raw = rand_img(h, w, kind)
            await b.send_frame(raw)
            await b.wait_beats(h * w // PPC)
            compare(b.take_frame(h, w), model(raw, bayer), f"bayer {bayer} {kind}")


@cocotb.test()
async def sizes(dut):
    """Other frame sizes, back to back frames without blanking."""
    b = Bench(dut, gap=0.05, stall=0.1, blank=0)
    await b.start()
    for w, h in ((48, 4), (16, 5), (64, 7), (24, 12)):
        if w // PPC < 8:
            continue
        await b.configure(w, h, 1)
        raws = [rand_img(h, w) for _ in range(3)]
        for raw in raws:
            await b.send_frame(raw)
        await b.wait_beats(3 * h * w // PPC)
        for i, raw in enumerate(raws):
            compare(b.take_frame(h, w), model(raw, 1), f"{w}x{h} frame {i}")


@cocotb.test()
async def wide_lines(dut):
    """16 MP line length (4656 pixels, a 4656 x 3496 sensor; MAX_COLS 5120)."""
    b = Bench(dut, gap=0.05, stall=0.1, blank=20)
    await b.start()
    w, h = 4656, 5
    for bayer in (1, 2):
        await b.configure(w, h, bayer)
        raw = rand_img(h, w)
        await b.send_frame(raw)
        await b.wait_beats(h * w // PPC, timeout=400000)
        compare(b.take_frame(h, w), model(raw, bayer), f"{w}x{h} bayer {bayer}")


@cocotb.test()
async def early_sof(dut):
    """HEIGHT larger than the frame (or 0): the next SOF flushes the last two rows."""
    b = Bench(dut)
    await b.start()
    w, h = 32, 6
    for height in (0, 100):
        await b.configure(w, height, 3)
        raws = [rand_img(h, w) for _ in range(3)]
        for raw in raws:
            await b.send_frame(raw)
        await b.wait_beats(2 * h * w // PPC)
        await ClockCycles(dut.ap_clk, 200)
        assert len(b.beats) == (3 * h - 2) * w // PPC, "last two rows of the third frame wait for the next SOF"
        for i, raw in enumerate(raws[:2]):
            compare(b.take_frame(h, w), model(raw, 3), f"HEIGHT {height} frame {i}")
        # the next frame's SOF releases the third one
        nxt = rand_img(h, w)
        await b.send_frame(nxt)
        await b.wait_beats(h * w // PPC)
        compare(b.take_frame(h, w), model(raws[2], 3), f"HEIGHT {height} frame 2")
        await b.reset()
        b.beats.clear()


@cocotb.test()
async def junk_and_extra_rows(dut):
    """Beats before the first SOF and rows beyond HEIGHT are dropped."""
    b = Bench(dut)
    await b.start()
    w, h = 32, 6
    await b.configure(w, h, 0)
    junk = rand_img(3, w)
    await b.send_beats(b.frame_beats(junk, sof=False))
    raw = rand_img(h + 3, w)
    await b.send_frame(raw)                                   # 3 rows too many
    raw2 = rand_img(h, w)
    await b.send_frame(raw2)
    await b.wait_beats(2 * h * w // PPC)
    compare(b.take_frame(h, w), model(raw[:h], 0), "frame with extra rows")
    compare(b.take_frame(h, w), model(raw2, 0), "next frame")


@cocotb.test()
async def truncated_line(dut):
    """An SOF in the middle of a line or in the first rows does not hang the core."""
    b = Bench(dut)
    await b.start()
    w, h = 32, 6
    await b.configure(w, h, 1)
    raw = rand_img(h, w)
    beats = b.frame_beats(raw)
    await b.send_beats(beats[:3 * w // PPC + 3])              # 3 rows and a bit
    await b.send_beats(beats[:w // PPC])                      # SOF + 1 row only
    await ClockCycles(dut.ap_clk, 100)
    b.beats.clear()
    for _ in range(2):
        await b.send_frame(raw)
    await b.wait_beats(2 * h * w // PPC)
    for i in range(2):
        compare(b.take_frame(h, w), model(raw, 1), f"frame {i} after the cut ones")


@cocotb.test()
async def reset_mid_frame(dut):
    """ap_rst_n in the middle of a frame (what the driver does at stream off), then a clean frame."""
    b = Bench(dut)
    await b.start()
    w, h = 32, 8
    await b.configure(w, h, 2)
    raw = rand_img(h, w)
    beats = b.frame_beats(raw)
    await b.send_beats(beats[:5 * w // PPC])
    await b.reset(3)
    b.beats.clear()
    await b.configure(w, h, 2)
    await b.send_frame(raw)
    await b.wait_beats(h * w // PPC)
    compare(b.take_frame(h, w), model(raw, 2), "frame after reset")


@cocotb.test()
async def throughput(dut):
    """No gaps, no back-pressure: one input beat per clock, plus K slots per line."""
    b = Bench(dut, gap=0, stall=0, blank=0)
    await b.start()
    w, h = 128, 8
    await b.configure(w, h, 1)
    raw = rand_img(h, w)
    beats = b.frame_beats(raw)
    d = dut
    start = None
    i = 0
    cycles = 0
    while i < len(beats):
        v, u, l = beats[i]
        d.s_axis_video_tdata.value = v
        d.s_axis_video_tuser.value = u
        d.s_axis_video_tlast.value = l
        d.s_axis_video_tvalid.value = 1
        await ReadOnly()
        hs = int(d.s_axis_video_tready.value)
        await RisingEdge(d.ap_clk)
        if hs:
            if start is None:
                start = cycles
            i += 1
        cycles += 1
    d.s_axis_video_tvalid.value = 0
    used = cycles - start
    k = 1 if PPC >= 2 else 2
    ideal = len(beats) + k * h
    dut._log.info(f"{len(beats)} beats in {used} cycles (ideal {ideal})")
    assert used <= ideal + 4, f"{used} cycles for {len(beats)} beats"
    await b.wait_beats(h * w // PPC)
    compare(b.take_frame(h, w), model(raw, 1), "throughput frame")


@cocotb.test()
async def random_regression(dut):
    """Random sizes, phases, gaps and stalls."""
    seed = int(os.environ.get("ISP_SEED", "1"))
    random.seed(seed)
    np.random.seed(seed)
    b = Bench(dut)
    await b.start()
    for n in range(6):
        w = PPC * random.randint(8, 40)
        h = random.randint(4, 12)
        bayer = random.randint(0, 3)
        b.gap, b.stall, b.blank = random.random() * 0.6, random.random() * 0.6, random.choice((0, 5, 40))
        await b.configure(w, h, bayer)
        raw = rand_img(h, w)
        await b.send_frame(raw)
        await b.wait_beats(h * w // PPC)
        compare(b.take_frame(h, w), model(raw, bayer), f"run {n}: {w}x{h} bayer {bayer}")
