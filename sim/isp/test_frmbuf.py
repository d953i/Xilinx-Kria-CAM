# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""cocotb tests for d9isp_frmbuf_wr (v_frmbuf_wr register map, AXI4 128-bit writes).

Frames of random pixels go in as the pipelines send them (PPC pixels per beat; RGB / YUV 4:4:4 pixel k = {comp 2, 1,
0} from the low bits, YUV 4:2:2 / 4:2:0 pixel k = {C, Y}); an AXI4 slave model with random AW / W / B stalls writes
them into a byte memory (and checks: 16-byte beats, bursts of at most 16 beats, none across 4 KB, WLAST, B count);
every memory format is compared byte by byte with the layout the Linux driver expects (formats of
xilinx_frmbuf.c), including the bytes between the end of a line and the stride (they must stay untouched).
"""
import os
import random

import numpy as np
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

PPC = int(os.environ.get("ISP_PPC", "4"))
BPC = int(os.environ.get("ISP_BPC", "10"))
TDW = ((3 * PPC * BPC + 7) // 8) * 8
ADDR_W = int(os.environ.get("ISP_ADDR_W", "49"))     # the writer's address bits (parameter ADDR_W)
CTRL, GIE, IER, ISR, WIDTH, HEIGHT, STRIDE, FMT = 0x00, 0x04, 0x08, 0x0C, 0x10, 0x18, 0x20, 0x28
ADDR0, ADDR1, ADDR2 = 0x30, 0x3C, 0x54
RGB8, BGR8, RGBX8, BGRX8, RGBX10, YUV8, YUVX8, YUYV8, UYVY8, NV16, NV12, YUV444P = 20, 29, 10, 27, 15, 21, 11, 12, \
    28, 18, 19, 42
FORMATS = [RGB8, BGR8, RGBX8, BGRX8, RGBX10, YUV8, YUVX8, YUYV8, UYVY8, NV16, NV12, YUV444P]
TWO_COMP = (YUYV8, UYVY8, NV16, NV12)
# ISP_IN422=1 (2026-12-22): the 4:2:2-only writer (parameter IN422, TDATA_W = 2 * PPC * BPC bits). Every test runs
# with a 4:2:2 format in place of its RGB / 4:4:4 one; in422_other_formats writes the real ids of those.
IN422 = os.environ.get("ISP_IN422", "0") == "1"
OTHER_IDS = (20, 29, 10, 27, 15, 21, 11, 42, 0, 63)
if IN422:
    TDW = ((2 * PPC * BPC + 7) // 8) * 8
    RGB8 = BGR8 = YUV8 = NV12
    RGBX8 = BGRX8 = YUVX8 = YUYV8
    RGBX10 = UYVY8
    YUV444P = NV16
    FORMATS = [YUYV8, UYVY8, NV16, NV12]
FILL = 0xA5
MEM = 1 << 22


# ------------------------------------------------------------------------------------------------ expected memory
def to8(c):
    return (c >> (BPC - 8)).astype(np.uint8)


def planes_of(fmt, img):
    """expected plane contents: list of [lines][bytes] arrays"""
    if fmt in TWO_COMP:
        y, c = to8(img[0]), to8(img[1])
        if fmt == YUYV8:
            return [np.stack([y, c], -1).reshape(y.shape[0], -1)]
        if fmt == UYVY8:
            return [np.stack([c, y], -1).reshape(y.shape[0], -1)]
        return [y, c if fmt == NV16 else c[0::2]]
    c0, c1, c2 = img
    if fmt == RGBX10:
        s = 0 if BPC == 10 else 2
        w = (c2 << s) | ((c0 << s) << 10) | ((c1 << s) << 20)
        return [w.astype("<u4").view(np.uint8).reshape(c0.shape[0], -1)]
    b0, b1, b2 = to8(c0), to8(c1), to8(c2)
    z = np.zeros_like(b0)
    lay = {RGB8: [b2, b0, b1], BGR8: [b1, b0, b2], RGBX8: [b2, b0, b1, z], BGRX8: [b1, b0, b2, z],
           YUV8: [b0, b1, b2], YUVX8: [b0, b1, b2, z]}
    if fmt == YUV444P:
        return [b0, b1, b2]
    return [np.stack(lay[fmt], -1).reshape(b0.shape[0], -1)]


def rand_img(fmt, h, w, rng):
    n = 2 if fmt in TWO_COMP else 3
    return [rng.integers(0, 1 << BPC, size=(h, w)).astype(np.int64) for _ in range(n)]


def frame_beats(fmt, img, sof=True, line_beats=None):
    """beats (tdata, tuser, tlast); line_beats overrides the beats per line (longer / shorter lines)"""
    h, w = img[0].shape
    nb = (w + PPC - 1) // PPC
    two = fmt in TWO_COMP
    out = []
    for y in range(h):
        n = nb if line_beats is None else line_beats(y)
        for b in range(n):
            v = 0
            for k in range(PPC):
                x = b * PPC + k
                if x >= w:
                    continue
                if two:
                    v |= int(img[0][y, x]) << (2 * k * BPC) | int(img[1][y, x]) << ((2 * k + 1) * BPC)
                else:
                    for c in range(3):
                        v |= int(img[c][y, x]) << ((3 * k + c) * BPC)
            out.append((v, int(sof and y == 0 and b == 0), int(b == n - 1)))
    return out


# ------------------------------------------------------------------------------------------------ bench
class Bench:
    def __init__(self, dut, gap=0.1, aw_stall=0.2, w_stall=0.2, b_lat=(1, 40)):
        self.dut = dut
        self.gap, self.aw_stall, self.w_stall, self.b_lat = gap, aw_stall, w_stall, b_lat
        self.mem = bytearray([FILL]) * MEM
        self.off = 0                    # bus address of mem[0] (high_address)
        self.aw = []
        self.bq = []
        self.bursts = 0
        self.taken = 0
        self.hold = False               # AW and W not ready (memory stalled)
        self.bresp_bad = 0              # the next n write responses SLVERR

    async def start(self):
        d = self.dut
        cocotb.start_soon(Clock(d.ap_clk, 3332, unit="ps").start())
        for n in ("TVALID", "TDATA", "TUSER", "TLAST", "TKEEP", "TSTRB", "TID", "TDEST"):
            getattr(d, "s_axis_video_" + n).value = 0
        for n in ("AWVALID", "WVALID", "ARVALID"):
            getattr(d, "s_axi_CTRL_" + n).value = 0
        d.s_axi_CTRL_BREADY.value = 1
        d.s_axi_CTRL_RREADY.value = 1
        d.m_axi_mm_video_AWREADY.value = 0
        d.m_axi_mm_video_WREADY.value = 0
        d.m_axi_mm_video_BVALID.value = 0
        d.m_axi_mm_video_BRESP.value = 0
        d.m_axi_mm_video_ARREADY.value = 0
        d.m_axi_mm_video_RVALID.value = 0
        d.ap_rst_n.value = 0
        await ClockCycles(d.ap_clk, 10)
        d.ap_rst_n.value = 1
        await ClockCycles(d.ap_clk, 5)
        cocotb.start_soon(self.slave_aw())
        cocotb.start_soon(self.slave_w())
        cocotb.start_soon(self.slave_b())

    async def wr(self, addr, data):
        d = self.dut
        d.s_axi_CTRL_AWADDR.value = addr
        d.s_axi_CTRL_AWVALID.value = 1
        d.s_axi_CTRL_WDATA.value = data & 0xFFFFFFFF
        d.s_axi_CTRL_WSTRB.value = 0xF
        d.s_axi_CTRL_WVALID.value = 1
        while True:
            await ReadOnly()
            hs = int(d.s_axi_CTRL_AWREADY.value)
            await RisingEdge(d.ap_clk)
            if hs:
                break
        d.s_axi_CTRL_AWVALID.value = 0
        d.s_axi_CTRL_WVALID.value = 0
        while True:
            await ReadOnly()
            hs = int(d.s_axi_CTRL_BVALID.value)
            await RisingEdge(d.ap_clk)
            if hs:
                break

    async def rd(self, addr):
        d = self.dut
        d.s_axi_CTRL_ARADDR.value = addr
        d.s_axi_CTRL_ARVALID.value = 1
        while True:
            await ReadOnly()
            hs = int(d.s_axi_CTRL_ARREADY.value)
            await RisingEdge(d.ap_clk)
            if hs:
                break
        d.s_axi_CTRL_ARVALID.value = 0
        while True:
            await ReadOnly()
            if int(d.s_axi_CTRL_RVALID.value):
                v = int(d.s_axi_CTRL_RDATA.value)
                await RisingEdge(d.ap_clk)
                return v
            await RisingEdge(d.ap_clk)

    async def slave_aw(self):
        d = self.dut
        while True:
            rdy = int(random.random() >= self.aw_stall and not self.hold)
            d.m_axi_mm_video_AWREADY.value = rdy
            await ReadOnly()
            if rdy and int(d.m_axi_mm_video_AWVALID.value):
                a = int(d.m_axi_mm_video_AWADDR.value)
                n = int(d.m_axi_mm_video_AWLEN.value) + 1
                assert int(d.m_axi_mm_video_AWSIZE.value) == 4, "AWSIZE not 16 bytes"
                assert int(d.m_axi_mm_video_AWBURST.value) == 1, "not INCR"
                assert n <= 16, f"burst of {n} beats"
                assert a % 16 == 0, f"AWADDR {a:#x} not 16-byte aligned"
                assert a // 4096 == (a + 16 * n - 1) // 4096, f"burst {a:#x} + {n} crosses 4 KB"
                assert a >> ADDR_W == 0, f"AWADDR {a:#x}: bits from {ADDR_W} on not 0"
                assert a >= self.off, f"AWADDR {a:#x} below the memory at {self.off:#x}"
                self.aw.append((a - self.off, n))
            await RisingEdge(d.ap_clk)

    async def slave_w(self):
        """W beats are collected into bursts (WLAST) and applied with the AWs in order (W may come before its AW)"""
        d = self.dut
        cur = []
        self.wb = []
        while True:
            rdy = int(random.random() >= self.w_stall and not self.hold)
            d.m_axi_mm_video_WREADY.value = rdy
            await ReadOnly()
            if rdy and int(d.m_axi_mm_video_WVALID.value):
                cur.append((int(d.m_axi_mm_video_WDATA.value), int(d.m_axi_mm_video_WSTRB.value)))
                if int(d.m_axi_mm_video_WLAST.value):
                    self.wb.append(cur)
                    cur = []
                else:
                    assert len(cur) < 16, "more than 16 W beats without WLAST"
            while self.aw and self.wb:
                (a, n), beats = self.aw.pop(0), self.wb.pop(0)
                assert len(beats) == n, f"burst {a:#x}: AWLEN + 1 = {n}, {len(beats)} W beats up to WLAST"
                for i, (data, strb) in enumerate(beats):
                    base = a + 16 * i
                    assert base + 16 <= MEM, f"write at {base:#x} outside the memory"
                    for k in range(16):
                        if strb >> k & 1:
                            self.mem[base + k] = (data >> (8 * k)) & 0xFF
                self.bq.append(random.randint(*self.b_lat))
                self.bursts += 1
            await RisingEdge(d.ap_clk)

    async def slave_b(self):
        d = self.dut
        pend = []
        while True:
            pend += self.bq
            self.bq = []
            pend = [t - 1 for t in pend]
            due = [t for t in pend if t <= 0]
            d.m_axi_mm_video_BVALID.value = 1 if due else 0
            d.m_axi_mm_video_BRESP.value = 0
            if due:
                pend.remove(due[0])
                if self.bresp_bad:
                    d.m_axi_mm_video_BRESP.value = 2
                    self.bresp_bad -= 1
            await RisingEdge(d.ap_clk)

    async def send(self, beats, timeout=100000):
        d = self.dut
        i = 0
        while i < len(beats):
            if random.random() >= self.gap:
                d.s_axis_video_TDATA.value, d.s_axis_video_TUSER.value, d.s_axis_video_TLAST.value = beats[i]
                d.s_axis_video_TVALID.value = 1
                n = 0
                while True:
                    await ReadOnly()
                    hs = int(d.s_axis_video_TREADY.value)
                    await RisingEdge(d.ap_clk)
                    if hs:
                        break
                    n += 1
                    assert n < timeout, f"stream stalled at beat {i} of {len(beats)}; {self.state()}"
                self.taken += 1
                i += 1
            else:
                d.s_axis_video_TVALID.value = 0
                await RisingEdge(d.ap_clk)
        d.s_axis_video_TVALID.value = 0

    async def program(self, fmt, w, h, stride, addrs, auto=False, start=True):
        await self.wr(WIDTH, w)
        await self.wr(HEIGHT, h)
        await self.wr(STRIDE, stride)
        await self.wr(FMT, fmt)
        for reg, a in zip((ADDR0, ADDR1, ADDR2), addrs):
            await self.wr(reg, a & 0xFFFFFFFF)
            await self.wr(reg + 4, a >> 32)
        await self.wr(IER, 1)
        await self.wr(GIE, 1)
        if start:
            await self.wr(CTRL, 0x81 if auto else 0x01)

    async def wait_done(self, timeout=200000, cor=True):
        d = self.dut
        for _ in range(timeout // 20):
            await ClockCycles(d.ap_clk, 20)
            if int(d.interrupt.value):
                isr = await self.rd(ISR)
                assert isr & 1, f"interrupt without ISR done ({isr})"
                await self.wr(ISR, isr & 1)                  # toggle-on-write clears it
                ctrl = await self.rd(CTRL)
                assert ctrl & 2, f"ap_done not set (CTRL {ctrl:#x})"
                if cor:                                     # (auto restart: the next frame may be done already)
                    assert not (await self.rd(CTRL)) & 2, "ap_done not cleared on read"
                return
        raise AssertionError(f"no frame done interrupt; {self.state()}")

    def state(self):
        d = self.dut
        try:
            s = (f"r_start {int(d.r_start.value)} room {int(d.room.value)} r_flush {int(d.r_flush.value)} r_width {int(d.r_width.value)} r_fmt {int(d.r_fmt.value)} "
                 f"fst {int(d.fst.value)} ly {int(d.ly.value)} lx {int(d.lx.value)} l_skip {int(d.l_skip.value)} "
                 f"f_h {int(d.f_h.value)} f_nb {int(d.f_nb.value)} awv {int(d.awv.value)} wact {int(d.wact.value)} "
                 f"ob {int(d.ob.value)} wq {int(d.wq_w.value)}/{int(d.wq_r.value)} drained {int(d.drained_r.value)}")
            for p in range(3):
                try:
                    pl = getattr(d.g_pl, f"\\g_pl[{p}]") if False else d.g_pl[p].u_pl
                except Exception:                    # noqa: BLE001
                    break
                s += (f"; plane {p}: gf {int(pl.gf.value)} pend {int(pl.pend.value)} fw {int(pl.fw.value)} "
                      f"fr {int(pl.fr.value)} b_v {int(pl.b_v.value)} lw {int(pl.lw.value)} lr {int(pl.lr.value)} "
                      f"wi {int(pl.wi.value)} uw {int(pl.uw.value)} rdy {int(pl.bq_rdy.value)} idle {int(pl.idle.value)}")
            return s + f"; taken {self.taken}, bursts {self.bursts}"
        except Exception as e:                       # noqa: BLE001
            return f"(state not readable: {e})"

    def check(self, fmt, img, stride, addrs, tag, lines=None):
        exp = planes_of(fmt, img)
        for p, (e, a) in enumerate(zip(exp, addrs)):
            n_lines = e.shape[0] if lines is None else (lines if p == 0 or fmt != NV12 else (lines + 1) // 2)
            for y in range(n_lines):
                got = np.frombuffer(self.mem, dtype=np.uint8, count=e.shape[1], offset=a + y * stride)
                if not np.array_equal(got, e[y]):
                    x = int(np.argmax(got != e[y]))
                    raise AssertionError(f"{tag}: fmt {fmt} plane {p} line {y} byte {x}: got {got[x]:#x} "
                                         f"want {e[y][x]:#x}")
                pad = self.mem[a + y * stride + e.shape[1]:a + (y + 1) * stride]
                assert all(b == FILL for b in pad), f"{tag}: fmt {fmt} plane {p} line {y}: padding written"
            after = self.mem[a + n_lines * stride:a + n_lines * stride + 64]
            assert all(b == FILL for b in after), f"{tag}: fmt {fmt} plane {p}: written past the last line"

    def clear(self):
        self.mem[:] = bytearray([FILL]) * MEM


def bpp(fmt):
    return {RGB8: 3, BGR8: 3, YUV8: 3, YUYV8: 2, UYVY8: 2, NV16: 1, NV12: 1, YUV444P: 1}.get(fmt, 4)


def layout(fmt, w, h, base=0x10000, extra=0):
    stride = ((w * bpp(fmt) + 15) // 16) * 16 + extra
    plane = stride * h + 4096
    return stride, [base, base + plane, base + 2 * plane]


async def run(b, fmt, w, h, rng, tag, base=0x10000, extra=0):
    stride, addrs = layout(fmt, w, h, base, extra)
    img = rand_img(fmt, h, w, rng)
    await b.program(fmt, w, h, stride, addrs)
    await b.send(frame_beats(fmt, img))
    await b.wait_done()
    b.check(fmt, img, stride, addrs, tag)
    return img


# ------------------------------------------------------------------------------------------------ tests
@cocotb.test()
async def regs(dut):
    """register read-back, idle, flush_done"""
    b = Bench(dut)
    await b.start()
    for reg, v in ((WIDTH, 1920), (HEIGHT, 1080), (STRIDE, 7680), (FMT, 15), (ADDR0, 0x12345670), (ADDR0 + 4, 0x8),
                   (ADDR1, 0x2340), (ADDR2, 0x5550), (IER, 3), (GIE, 1)):
        await b.wr(reg, v)
        assert await b.rd(reg) == v, f"register {reg:#x}"
    assert (await b.rd(CTRL)) & 4, "ap_idle not set"
    await b.wr(CTRL, 0x20)
    await ClockCycles(dut.ap_clk, 10)
    assert (await b.rd(CTRL)) & 0x40, "flush_done not set"
    await b.wr(CTRL, 0)
    await ClockCycles(dut.ap_clk, 3)
    assert not (await b.rd(CTRL)) & 0x40, "flush_done not cleared"


@cocotb.test()
async def high_address(dut):
    """ADDR_W (2026-12-19): plane addresses near the top of the ADDR_W-bit space, the planes crossing a 4 GB
    boundary (the carry from the low into the high word); address registers read back with bits [3:0] and bits from
    ADDR_W on as 0; AWADDR stays below 2^ADDR_W (checked by the AW slave)"""
    b = Bench(dut)
    await b.start()
    top = (1 << ADDR_W) - 1
    for reg in (ADDR0, ADDR1, ADDR2):
        await b.wr(reg, 0x1234567F)
        await b.wr(reg + 4, 0xFFFFFFFF)
        assert await b.rd(reg) == 0x12345670, f"register {reg:#x}: bits [3:0] not 0"
        assert await b.rd(reg + 4) == top >> 32, f"register {reg + 4:#x}: bits from {ADDR_W} on not 0"
    # mem[0x10000] at bus address 2^ADDR_W - 2^33 + 0xFFFF0000: plane 0 starts 64 KB below a 4 GB boundary, planes
    # 1 and 2 above it
    rng = np.random.default_rng(49)
    b.off = (1 << ADDR_W) - (1 << 33) + 0xFFFF0000 - 0x10000
    for fmt, w, h in ((YUV444P, 96 * PPC, 200), (NV12, 64 * PPC, 120), (RGBX10, 40 * PPC, 60)):
        stride, addrs = layout(fmt, w, h)
        img = rand_img(fmt, h, w, rng)
        bus = [a + b.off for a in addrs]
        await b.program(fmt, w, h, stride, bus)
        for reg, a in zip((ADDR0, ADDR1, ADDR2), bus):
            assert await b.rd(reg) | (await b.rd(reg + 4)) << 32 == a, f"register {reg:#x}"
        await b.send(frame_beats(fmt, img))
        await b.wait_done()
        b.check(fmt, img, stride, addrs, f"high {fmt}")
        b.clear()


@cocotb.test()
async def isr_write_at_frame_events(dut):
    """R11 (review 2026-12-17): ISR writes (toggling no bit) in back-to-back bus cycles while short frames start and
    end (auto restart). A frame start / done in the clock of such a write must still set its ISR bit (the write used
    to win: the IRQ handler's write-back lost READY): checked in every such clock and after every frame."""
    from status_race import hammer, start_watch, v
    b = Bench(dut, gap=0.05, aw_stall=0.1, w_stall=0.1, b_lat=(1, 8))
    await b.start()
    rng = np.random.default_rng(16)
    prng = random.Random(16)
    fmt, w, h = RGBX8, 16 * PPC, 2
    stride, addrs = layout(fmt, w, h)
    await b.program(fmt, w, h, stride, addrs, auto=True)
    await b.wr(IER, 3)
    stop = [False]
    hits = [start_watch(dut.ap_clk, stop,
                        lambda bit=bit, ev=ev: v(dut.wr_en) and v(dut.wr_idx) == 3 and v(getattr(dut, ev)) and
                        v(dut.r_ier) >> bit & 1 and not v(dut.r_isr) >> bit & 1,
                        lambda bit=bit: v(dut.r_isr) >> bit & 1, f"{ev} in the clock of an ISR write lost")
            for bit, ev in ((0, "ev_done"), (1, "ev_start"))]
    for f in range(32):
        quiet = [False]
        ham = cocotb.start_soon(hammer(lambda: b.wr(ISR, 0), quiet, dut.ap_clk, prng))
        img = rand_img(fmt, h, w, rng)
        await ClockCycles(dut.ap_clk, prng.randint(1, 9))   # the SOF at a random phase of the writes
        await b.send(frame_beats(fmt, img))
        for _ in range(4000):
            await RisingEdge(dut.ap_clk)
            if v(dut.r_isr) & 1:
                break
        await ClockCycles(dut.ap_clk, 10)
        quiet[0] = True
        await ham
        assert await b.rd(ISR) == 3, f"frame {f}: ISR {await b.rd(ISR)}, want start and done"
        b.check(fmt, img, stride, addrs, f"frame {f}")
        await b.wr(ISR, 3)                                  # toggle-on-write clears both
    await b.wr(CTRL, 0)
    stop[0] = True
    n = [await t for t in hits]
    dut._log.info(f"ISR writes in the clock of: frame done {n[0]}, frame start {n[1]}")
    assert n[0] > 0 and n[1] > 0, "a frame event never met an ISR write: R11 not exercised"


@cocotb.test()
async def all_formats(dut):
    """every memory format, widths a multiple of the beat and not, line lengths not a multiple of 16 bytes"""
    b = Bench(dut)
    await b.start()
    rng = np.random.default_rng(1)
    for fmt in FORMATS:
        for w, h in ((64, 4), (8 * PPC + PPC, 5), (6 * PPC, 3)):
            if fmt in TWO_COMP and w % 2:
                continue
            b.clear()
            await run(b, fmt, w, h, rng, f"{w}x{h}")


@cocotb.test(skip=not IN422)
async def in422_other_formats(dut):
    """IN422: a VIDEO_FORMAT that is none of its four is written as YUYV8 (one plane, 2 bytes per pixel, nothing in
    the other planes' buffers) and reads back as written; NV12 after it takes the chroma of the even lines of a stream
    whose odd lines carry other chroma (rand_img: every line random)"""
    b = Bench(dut)
    await b.start()
    rng = np.random.default_rng(22)
    w, h = 12 * PPC, 5
    for fid in OTHER_IDS:
        b.clear()
        stride, addrs = layout(YUYV8, w, h)
        img = rand_img(YUYV8, h, w, rng)
        await b.program(fid, w, h, stride, addrs)
        assert await b.rd(FMT) == fid, f"VIDEO_FORMAT {fid} reads back {await b.rd(FMT)}"
        await b.send(frame_beats(YUYV8, img))
        await b.wait_done()
        b.check(YUYV8, img, stride, addrs, f"id {fid} as YUYV8")
        for a in addrs[1:]:
            assert all(x == FILL for x in b.mem[a:a + stride * h]), f"id {fid}: plane at {a:#x} written"
    b.clear()
    img = await run(b, NV12, w, 6, rng, "NV12 after")
    assert not np.array_equal(img[1][0::2], img[1][1::2]), "even and odd chroma lines equal: nothing shown"


@cocotb.test()
async def partial_last_beat(dut):
    """widths that leave a partial last beat (1366 = 341.5 beats at PPC 4, 1365 odd), every 32- and 24-bit format"""
    b = Bench(dut)
    await b.start()
    rng = np.random.default_rng(7)
    for fmt in (RGBX8, BGRX8, RGBX10, YUVX8, RGB8, BGR8, YUV8):
        for w in (1366, 1365, 10 * PPC + PPC // 2 + 1):
            b.clear()
            await run(b, fmt, w, 3, rng, f"partial {w}")


@cocotb.test()
async def strides_and_4k(dut):
    """strides above the line length, buffers that start just before a 4 KB boundary, long lines"""
    b = Bench(dut)
    await b.start()
    rng = np.random.default_rng(2)
    for fmt, w, h, base, extra in ((RGBX10, 1000, 3, 0x20FC0, 48), (RGB8, 333 * PPC // PPC * 2, 4, 0x30FF0, 16),
                                   (NV12, 512, 6, 0x41000 - 32, 32), (YUV444P, 200, 3, 0x50F80, 0),
                                   (YUYV8, 1920, 2, 0x60FE0, 0)):
        b.clear()
        await run(b, fmt, w, h, rng, f"4k {fmt}", base, extra)


@cocotb.test()
async def auto_restart_frames(dut):
    """auto restart: three frames back to back into two alternating buffers (addresses changed between frames)"""
    b = Bench(dut, gap=0.0)
    await b.start()
    rng = np.random.default_rng(3)
    fmt, w, h = NV12, 96, 6
    stride, a0 = layout(fmt, w, h, 0x10000)
    _, a1 = layout(fmt, w, h, 0x200000)
    await b.program(fmt, w, h, stride, a0, auto=True)
    for i in range(3):
        addrs = a0 if i % 2 == 0 else a1
        if i:
            for reg, a in zip((ADDR0, ADDR1), addrs):
                await b.wr(reg, a)
        img = rand_img(fmt, h, w, rng)
        await b.send(frame_beats(fmt, img))
        await b.wait_done(cor=False)
        b.check(fmt, img, stride, addrs, f"auto {i}")
    await b.wr(CTRL, 0)


@cocotb.test()
async def stream_irregular(dut):
    """beats before ap_start / before SOF are dropped; lines longer and shorter than WIDTH; a frame cut short by an
    early SOF ends it; the next frame is written whole"""
    b = Bench(dut)
    await b.start()
    rng = np.random.default_rng(4)
    fmt, w, h = RGBX8, 16 * PPC, 5
    stride, addrs = layout(fmt, w, h)
    img = rand_img(fmt, h, w, rng)
    await b.send(frame_beats(fmt, img))                     # not started: all dropped, no stall
    await b.program(fmt, w, h, stride, addrs)
    junk = frame_beats(fmt, img, sof=False)[:7]
    await b.send(junk + frame_beats(fmt, img))              # junk before the SOF: dropped
    await b.wait_done()
    b.check(fmt, img, stride, addrs, "after junk")
    # longer lines (2 extra beats: cut at WIDTH) and a shorter line 2 (half: the rest stays as it was)
    b.clear()
    nb = w // PPC
    img2 = rand_img(fmt, h, w, rng)
    beats = frame_beats(fmt, img2, line_beats=lambda y: nb // 2 if y == 2 else nb + 2)
    await b.program(fmt, w, h, stride, addrs)
    await b.send(beats)
    await b.wait_done()
    exp = planes_of(fmt, img2)[0]
    for y in range(h):
        n = (nb // 2) * PPC * bpp(fmt) if y == 2 else exp.shape[1]
        got = bytes(b.mem[addrs[0] + y * stride:addrs[0] + y * stride + n])
        assert got == exp[y][:n].tobytes(), f"line {y} (long / short lines)"
    # a frame cut short at line 3 by the next SOF, then a whole frame
    b.clear()
    img3, img4 = rand_img(fmt, h, w, rng), rand_img(fmt, h, w, rng)
    await b.program(fmt, w, h, stride, addrs, auto=True)
    cut = frame_beats(fmt, img3)[:3 * nb]
    await b.send(cut + frame_beats(fmt, img3))              # 3 lines, then an SOF: the cut frame ends there; that
    await b.wait_done(cor=False)                            # SOF beat is dropped, and so is the rest of img3
    exp = planes_of(fmt, img3)[0]
    for y in range(3):
        got = bytes(b.mem[addrs[0] + y * stride:addrs[0] + y * stride + exp.shape[1]])
        assert got == exp[y].tobytes(), f"cut frame line {y}"
    assert all(v == FILL for v in b.mem[addrs[0] + 3 * stride:addrs[0] + 4 * stride]), "cut frame: line 3 written"
    b.clear()
    await b.send(frame_beats(fmt, img4))                    # the next whole frame (auto restart)
    await b.wait_done(cor=False)
    b.check(fmt, img4, stride, addrs, "after the cut frame")
    await b.wr(CTRL, 0)


def plane_px_bytes(fmt):
    """bytes per pixel of each plane"""
    return {NV16: [1, 1], NV12: [1, 1], YUV444P: [1, 1, 1]}.get(fmt, [bpp(fmt)])


@cocotb.test()
async def early_sof_mid_line(dut):
    """R12 (review 2026-12-17): an SOF in the middle of a line ends the frame there. The cut line is written up to that
    beat (its partial last word too), ap_done comes, and the next frame is written whole (the writer used to wait for
    the cut line's end for ever: no ap_done, every later frame dropped). Random cut points, odd / even lines (NV12
    chroma), several formats; then HEIGHT = 0 (ended at line 0 after one beat: the same hang)."""
    b = Bench(dut, gap=0.05)
    await b.start()
    rng = np.random.default_rng(17)
    prng = random.Random(17)
    w, h = 40 * PPC, 6
    nb = w // PPC
    for i, fmt in enumerate((RGBX8, RGB8, NV12, YUV444P, YUYV8, RGBX10, NV12, RGB8)):
        stride, addrs = layout(fmt, w, h)
        b.clear()
        await b.program(fmt, w, h, stride, addrs, auto=True)
        cy, cb = prng.randint(1, h - 1), prng.randint(1, nb - 1)          # cut at line cy, after beat cb
        img, img2, img3 = (rand_img(fmt, h, w, rng) for _ in range(3))
        # img2's SOF cuts img: that beat and the rest of img2 are dropped (the writer waits for the next SOF)
        await b.send(frame_beats(fmt, img)[:cy * nb + cb] + frame_beats(fmt, img2))
        await b.wait_done(cor=False)
        exp = planes_of(fmt, img)
        for p, (e, a, k) in enumerate(zip(exp, addrs, plane_px_bytes(fmt))):
            c420 = fmt == NV12 and p == 1                                  # chroma of the even lines only
            full = (cy + 1) // 2 if c420 else cy                           # lines of this plane before the cut
            part = not c420 or cy % 2 == 0                                 # the cut line has a line in this plane
            for y in range(full + int(part)):
                n = cb * PPC * k if y == full else e.shape[1]
                got = bytes(b.mem[a + y * stride:a + y * stride + n])
                assert got == e[y][:n].tobytes(), f"{i}: fmt {fmt} plane {p} line {y} (cut {cy}/{cb})"
                assert all(v == FILL for v in b.mem[a + y * stride + n:a + (y + 1) * stride]), \
                    f"{i}: fmt {fmt} plane {p} line {y}: written past the cut"
            nxt = full + int(part)
            assert all(v == FILL for v in b.mem[a + nxt * stride:a + (nxt + 1) * stride]), \
                f"{i}: fmt {fmt} plane {p}: line {nxt} after the cut written"
        b.clear()
        await b.send(frame_beats(fmt, img3))
        await b.wait_done(cor=False)
        b.check(fmt, img3, stride, addrs, f"{i}: frame after the cut")
        await b.wr(CTRL, 0)
    # HEIGHT = 0: ends after the first beat; the next frame (HEIGHT 6) whole
    fmt = RGBX8
    stride, addrs = layout(fmt, w, h)
    b.clear()
    img, img2 = rand_img(fmt, h, w, rng), rand_img(fmt, h, w, rng)
    await b.program(fmt, w, 0, stride, addrs)
    await b.send(frame_beats(fmt, img))
    await b.wait_done()
    nb1 = PPC * bpp(fmt)                                    # bytes of one beat
    assert bytes(b.mem[addrs[0]:addrs[0] + nb1]) == planes_of(fmt, img)[0][0][:nb1].tobytes()
    assert all(v == FILL for v in b.mem[addrs[0] + nb1:addrs[0] + 2 * stride]), "HEIGHT 0: more than a beat"
    b.clear()
    await run(b, fmt, w, h, rng, "after HEIGHT 0")


@cocotb.test()
async def flush_at_burst_issue(dut):
    """R13 (review 2026-12-17): flush written around the clock a burst is issued. A burst issued in the clock
    of the flush write must finish before the flush resets the planes (it was reset under it: an AW without data, and
    every later burst took the next one's data). The race needs a quiet AXI side, so the frame is fed up to one beat
    short of its first burst, then that beat goes in with the flush write 0..15 clocks after it. Checked in every
    clock where the two meet; after each flush no AW / W unmatched; every 8th time the next frame whole."""
    from status_race import start_watch, v
    b = Bench(dut, gap=0.0, aw_stall=0.0, w_stall=0.0, b_lat=(1, 2))
    await b.start()
    rng = np.random.default_rng(18)
    stop = [False]
    hits = start_watch(dut.ap_clk, stop,
                       lambda: v(dut.issue) and v(dut.wr_en) and v(dut.wr_idx) == 0 and v(dut.wr_data) >> 5 & 1,
                       lambda: not (v(dut.r_flush) and v(dut.flush_ok)),
                       "planes reset by a flush under a burst issued in the clock of the flush write")
    fmt, w, h = RGBX8, 64 * PPC, 4
    stride, addrs = layout(fmt, w, h)
    n1 = 16 * 16 // (bpp(fmt) * PPC)                        # beats of the first 16-word burst
    for i in range(32):
        img = rand_img(fmt, h, w, rng)
        beats = frame_beats(fmt, img)
        await b.program(fmt, w, h, stride, addrs)
        await b.send(beats[:n1 - 1])
        await ClockCycles(dut.ap_clk, 40)
        assert not v(dut.awv) and v(dut.ob) == 0, f"{i}: a burst before the {n1}th beat"

        async def flush_after(d):
            await ClockCycles(dut.ap_clk, d)
            await b.wr(CTRL, 0x20)
        fl = cocotb.start_soon(flush_after(i % 16))
        await b.send(beats[n1 - 1:n1])                      # completes the first burst
        await fl
        snd = cocotb.start_soon(b.send(beats[n1:]))         # (taken and dropped while flushing)
        await snd
        for _ in range(2000):
            await ClockCycles(dut.ap_clk, 5)
            if (await b.rd(CTRL)) & 0x40:
                break
        else:
            raise AssertionError(f"{i}: flush_done not set; {b.state()}")
        await b.wr(CTRL, 0x00)
        await ClockCycles(dut.ap_clk, 50)
        assert not b.aw and not b.wb, f"{i}: after the flush {len(b.aw)} AW, {len(b.wb)} W bursts unmatched"
        await b.wr(ISR, await b.rd(ISR))                    # a frame may have ended before the flush
        await b.rd(CTRL)                                    # (clears ap_done)
        if i % 8 == 7:
            b.clear()
            await run(b, fmt, w, h, rng, f"{i}: after flush")
    stop[0] = True
    n = await hits
    dut._log.info(f"flush writes in the clock of a burst issue: {n}")
    assert n > 0, "R13 not exercised"


@cocotb.test()
async def flush_mid_frame(dut):
    """flush in the middle of a frame (AXI busy): flush_done comes, then the next frame is written whole"""
    b = Bench(dut, gap=0.0, w_stall=0.5)
    await b.start()
    rng = np.random.default_rng(5)
    fmt, w, h = YUV444P, 64 * PPC, 8
    stride, addrs = layout(fmt, w, h)
    await b.program(fmt, w, h, stride, addrs)
    img = rand_img(fmt, h, w, rng)
    beats = frame_beats(fmt, img)
    await b.send(beats[:len(beats) // 2])
    await b.wr(CTRL, 0x00)                                  # the driver: halt, then flush
    await b.wr(CTRL, 0x20)
    for _ in range(2000):
        await ClockCycles(dut.ap_clk, 10)
        if (await b.rd(CTRL)) & 0x40:
            break
    else:
        raise AssertionError("flush_done not set")
    await b.wr(CTRL, 0x00)
    assert not b.aw and not b.wb, f"after the flush: {len(b.aw)} AW, {len(b.wb)} W bursts unmatched"
    b.clear()
    await run(b, fmt, w, h, rng, "after flush")


STATUS, LAST, COUNT, STALL = 0x70, 0x74, 0x78, 0x7C


@cocotb.test()
async def overflow_cut(dut):
    """P5 (2026-12-20): memory stalled (AW / W never ready) in a frame. With STALL_MAX the writer cuts the frame once
    the stream has waited that long: the rest of it is taken and dropped (the stream never waits for memory again in
    that frame), ap_done once memory takes the writes; LAST / STATUS / COUNT report the cut, the lines before it are
    written, none after; the next frame is whole and clean. STALL_MAX = 0: the old behaviour (the stream waits for
    memory). Then the other status flags: write error (BRESP), short / long line, short frame (early SOF), long frame
    (a line after HEIGHT). Fails on a writer without P5 (registers read 0, no cut: the stream stalls)."""
    b = Bench(dut, gap=0.0, aw_stall=0.0, w_stall=0.0, b_lat=(1, 4))
    await b.start()
    rng = np.random.default_rng(20)
    assert await b.rd(STALL) & 0xFFFF == 8192, f"STALL_MAX after reset {await b.rd(STALL) & 0xFFFF}"
    fmt, w, h = RGBX8, 64 * PPC, 32
    nb = w // PPC
    stride, addrs = layout(fmt, w, h)
    exp_len = planes_of(fmt, rand_img(fmt, 1, w, rng))[0].shape[1]
    await b.wr(STALL, 512)
    await b.program(fmt, w, h, stride, addrs, auto=True)
    # ---- cut by overflow
    img = rand_img(fmt, h, w, rng)
    b.hold = True
    await b.send(frame_beats(fmt, img), timeout=2000)      # every beat taken: the cut frees the stream
    assert int(dut.fst.value) == 3, f"after the cut: not draining ({b.state()})"
    assert await b.rd(STATUS) & 1, "STATUS: no overflow cut"
    assert await b.rd(COUNT) & 0xFFFF == 1, f"COUNT {await b.rd(COUNT):#x}, want 1 cut"
    assert await b.rd(STALL) >> 16 >= 512, f"longest stall {await b.rd(STALL) >> 16}"
    b.hold = False
    await b.wait_done(cor=False)
    last = await b.rd(LAST)
    n = last >> 16
    assert last & 0x3F == 1, f"LAST flags {last & 0x3F:#x}, want overflow only"
    assert 0 < n < h, f"LAST lines {n}"
    e = planes_of(fmt, img)[0]
    for y in range(n):
        got = np.frombuffer(b.mem, dtype=np.uint8, count=exp_len, offset=addrs[0] + y * stride)
        assert np.array_equal(got, e[y]), f"cut frame line {y} (of {n} complete)"
    for y in range(n + 1, h):
        assert all(v == FILL for v in b.mem[addrs[0] + y * stride:addrs[0] + (y + 1) * stride]), \
            f"cut frame: line {y} written (cut after {n} lines)"
    dut._log.info(f"overflow: cut after {n} lines, longest stall {await b.rd(STALL) >> 16} clocks")
    # ---- the next frame whole
    b.clear()
    img = rand_img(fmt, h, w, rng)
    await b.send(frame_beats(fmt, img))
    await b.wait_done(cor=False)
    b.check(fmt, img, stride, addrs, "after the cut")
    assert await b.rd(LAST) == h << 16, f"LAST {await b.rd(LAST):#x} after a whole frame"
    await b.wr(STATUS, 0x3F | 1 << 31)
    assert await b.rd(STATUS) == 0, "STATUS not cleared"
    assert await b.rd(STALL) >> 16 == 0, "longest stall not cleared"
    # ---- STALL_MAX 0: the stream waits for memory, nothing cut
    await b.wr(STALL, 0)
    b.clear()
    img = rand_img(fmt, h, w, rng)
    b.hold = True
    done = [False]

    async def feed():
        await b.send(frame_beats(fmt, img), timeout=100000)
        done[0] = True
    snd = cocotb.start_soon(feed())
    await ClockCycles(dut.ap_clk, 6000)
    assert not done[0] and int(dut.fst.value) == 2, f"STALL_MAX 0: the frame did not wait ({b.state()})"
    assert await b.rd(STALL) >> 16 > 4000, f"STALL_MAX 0: longest stall {await b.rd(STALL) >> 16}"
    b.hold = False
    await snd
    await b.wait_done(cor=False)
    b.check(fmt, img, stride, addrs, "STALL_MAX 0")
    assert await b.rd(LAST) == h << 16 and await b.rd(STATUS) == 0 and await b.rd(COUNT) & 0xFFFF == 1
    await b.wr(COUNT, 0)
    assert await b.rd(COUNT) == 0, "COUNT not cleared"
    await b.wr(CTRL, 0)
    await b.wr(STALL, 8192)
    # ---- other flags, small frames
    fmt, w, h = RGBX8, 16 * PPC, 4
    nb = w // PPC
    stride, addrs = layout(fmt, w, h)

    async def frame(beats, want_last, want_status, tag):
        await b.send(beats)
        await b.wait_done(cor=False)
        last, st = await b.rd(LAST), await b.rd(STATUS)
        assert last & 0x3F == want_last, f"{tag}: LAST flags {last & 0x3F:#x}, want {want_last:#x}"
        assert st == want_status, f"{tag}: STATUS {st:#x}, want {want_status:#x}"
        await b.wr(STATUS, 0x3F)
        return last >> 16
    await b.program(fmt, w, h, stride, addrs, auto=True)
    b.bresp_bad = 1
    await frame(frame_beats(fmt, rand_img(fmt, h, w, rng)), 0x02, 0x02, "BRESP")
    await frame(frame_beats(fmt, rand_img(fmt, h, w, rng), line_beats=lambda y: nb // 2 if y == 1 else nb),
                0x10, 0x10, "short line")
    await frame(frame_beats(fmt, rand_img(fmt, h, w, rng), line_beats=lambda y: nb + 1 if y == 2 else nb),
                0x20, 0x20, "long line")
    img = rand_img(fmt, h, w, rng)
    lines = await frame(frame_beats(fmt, img)[:2 * nb + 3] + frame_beats(fmt, img), 0x04, 0x04, "short frame")
    assert lines == 2, f"short frame: LAST lines {lines}"
    assert await b.rd(COUNT) >> 16 == 1, f"COUNT {await b.rd(COUNT):#x}, want 1 short frame"
    await frame(frame_beats(fmt, rand_img(fmt, h, w, rng)), 0x00, 0x00, "after the short frame")
    img = rand_img(fmt, h + 1, w, rng)
    await b.send(frame_beats(fmt, img))                     # a line too many: done after HEIGHT, then the extra line
    await b.wait_done(cor=False)
    await ClockCycles(dut.ap_clk, 20)
    assert await b.rd(LAST) & 0x3F == 0, "long frame: LAST flags"
    assert await b.rd(STATUS) == 0x08, f"long frame: STATUS {await b.rd(STATUS):#x}, want 0x08"
    await b.wr(STATUS, 0x3F)
    await frame(frame_beats(fmt, rand_img(fmt, h, w, rng)), 0x00, 0x00, "after the long frame")
    await b.wr(CTRL, 0)


@cocotb.test()
async def throughput(dut):
    """32-bit pixels at full rate with an always-ready AXI slave: beats per clock"""
    b = Bench(dut, gap=0.0, aw_stall=0.0, w_stall=0.0, b_lat=(10, 10))
    await b.start()
    rng = np.random.default_rng(6)
    fmt, w, h = RGBX8, 512 * PPC, 4
    stride, addrs = layout(fmt, w, h)
    img = rand_img(fmt, h, w, rng)
    await b.program(fmt, w, h, stride, addrs)
    beats = frame_beats(fmt, img)
    t0 = cocotb.utils.get_sim_time("ps")
    await b.send(beats)
    cyc = (cocotb.utils.get_sim_time("ps") - t0) / 3332
    await b.wait_done()
    b.check(fmt, img, stride, addrs, "throughput")
    dut._log.info(f"{len(beats)} beats ({len(beats) * PPC * 4} bytes) in {cyc:.0f} clocks")
    assert cyc < 1.05 * len(beats), "slower than 1.05 clocks per beat"
