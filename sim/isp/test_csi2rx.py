# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""cocotb tests for d9isp_csi2rx (CSI-2 RX controller on the D-PHY PPI), toplevel d9isp_csi2rx.

The PPI is driven like AMD's MIPI D-PHY IP does it (PG202): per lane a one-cycle rxsynchs, then one byte per byte
clock with rxvalidhs, D-PHY trailer bytes after the packet, rxactivehs and rxvalidhs dropping together; lanes
start up to 2 byte clocks apart. Packets come from csi2_model.py; video_out is collected with random back-pressure
and compared line by line (pixels, SOF, EOL, TDEST) with the lines sent.

Environment: ISP_PPC (1, 2, 4), ISP_DT (0x2B RAW10, 0x1E YUV422, 0x2A RAW8, 0x2C RAW12), ISP_LANES (4),
ISP_BCLK_PS (byte clock, default 7246 = 138 MHz), ISP_VCLK_PS (video clock, default 3333 = 300 MHz).
"""
import os
import random

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge, Timer

import csi2_model as m

PPC = int(os.environ.get("ISP_PPC", "2"))
DT = int(os.environ.get("ISP_DT", "0x2B"), 0)
LANES = int(os.environ.get("ISP_LANES", "4"))
BCLK_PS = int(os.environ.get("ISP_BCLK_PS", "7246")) // 2 * 2
VCLK_PS = int(os.environ.get("ISP_VCLK_PS", "3334")) // 2 * 2
PXW = m.PXW[DT]

CCR, PCR, CSR, GIER, ISR, IER, SPKTR, CLKINFR, DLINFR, VCINF = 0x00, 0x04, 0x10, 0x20, 0x24, 0x28, 0x30, 0x3C, 0x40, 0x60
ISR_FR, ISR_WCC, ISR_ILC, ISR_SPFIFONE, ISR_SLBF = 1 << 31, 1 << 22, 1 << 21, 1 << 19, 1 << 18
ISR_ECC2, ISR_ECC1, ISR_CRC, ISR_DATAID = 1 << 11, 1 << 10, 1 << 9, 1 << 8
ISR_ERRORS = 0x0000_3FFF | ISR_WCC | ISR_ILC | ISR_SLBF            # all error bits


# --------------------------------------------------------------------------- clocks
class GatedClock:
    """Byte clock that can stop (D-PHY clock lane in LP with a non-continuous clock)."""

    def __init__(self, sig, period_ps):
        self.sig, self.half, self.on = sig, period_ps // 2, True

    async def run(self):
        self.sig.value = 0
        while True:
            if self.on:
                self.sig.value = 1
                await Timer(self.half, unit="ps")
                self.sig.value = 0
            await Timer(self.half, unit="ps")


# --------------------------------------------------------------------------- AXI-Lite
async def axil_write(dut, addr, data):
    d = dut
    d.s_axi_awaddr.value = addr
    d.s_axi_awvalid.value = 1
    d.s_axi_wdata.value = data & 0xFFFFFFFF
    d.s_axi_wstrb.value = 0xF
    d.s_axi_wvalid.value = 1
    d.s_axi_bready.value = 1
    while True:
        await ReadOnly()
        hs = int(d.s_axi_awready.value)
        await RisingEdge(d.lite_aclk)
        if hs:
            break
    d.s_axi_awvalid.value = 0
    d.s_axi_wvalid.value = 0
    while True:
        await ReadOnly()
        hs = int(d.s_axi_bvalid.value)
        await RisingEdge(d.lite_aclk)
        if hs:
            break


async def axil_read(dut, addr):
    d = dut
    d.s_axi_araddr.value = addr
    d.s_axi_arvalid.value = 1
    d.s_axi_rready.value = 1
    while True:
        await ReadOnly()
        hs = int(d.s_axi_arready.value)
        await RisingEdge(d.lite_aclk)
        if hs:
            break
    d.s_axi_arvalid.value = 0
    while True:
        await ReadOnly()
        if int(d.s_axi_rvalid.value):
            v = int(d.s_axi_rdata.value)
            await RisingEdge(d.lite_aclk)
            return v
        await RisingEdge(d.lite_aclk)


# --------------------------------------------------------------------------- bench
class Bench:
    def __init__(self, dut, stall=0.2, seed=1):
        self.dut, self.stall = dut, stall
        self.rng = random.Random(seed)
        self.lines = []                       # received: (sof, pixels, tdest)
        self.cur, self.cur_sof, self.cur_dest = [], 0, None
        self.bclk = GatedClock(dut.rxbyteclkhs, BCLK_PS)
        self.active_lanes = LANES
        self.hold = False                     # keep tready low
        self.frame_no = 1

    async def start(self):
        d = self.dut
        cocotb.start_soon(self.bclk.run())
        cocotb.start_soon(Clock(d.video_aclk, VCLK_PS, unit="ps").start())
        cocotb.start_soon(Clock(d.lite_aclk, 10000, unit="ps").start())
        cocotb.start_soon(Clock(d.dphy_clk, 5000, unit="ps").start())
        d.lite_aresetn.value = 0
        d.video_aresetn.value = 0
        for n in ("s_axi_awvalid", "s_axi_wvalid", "s_axi_arvalid", "s_axi_bready", "s_axi_rready"):
            getattr(d, n).value = 0
        d.cl_stopstate.value = 0
        d.cl_rxclkactivehs.value = 1
        for l in range(4):
            self.lane(l, "rxdatahs").value = 0
            for s in ("rxvalidhs", "rxactivehs", "rxsynchs", "errsoths", "errsotsynchs"):
                self.lane(l, s).value = 0
            self.lane(l, "stopstate").value = 1
        d.video_out_tready.value = 1
        await ClockCycles(d.lite_aclk, 5)
        d.lite_aresetn.value = 1
        d.video_aresetn.value = 1
        await ClockCycles(d.lite_aclk, 5)
        cocotb.start_soon(self.monitor())

    def lane(self, l, sig):
        return getattr(self.dut, f"dl{l}_{sig}")

    async def enable(self, lanes=None):
        if lanes is not None:
            self.active_lanes = lanes
            await axil_write(self.dut, PCR, lanes - 1)
        await axil_write(self.dut, IER, 0xFFFFFFFF)
        await axil_write(self.dut, GIER, 1)
        await axil_write(self.dut, CCR, 1)
        await ClockCycles(self.dut.lite_aclk, 4)

    async def monitor(self):
        d = self.dut
        while True:
            await RisingEdge(d.video_aclk)
            d.video_out_tready.value = 0 if (self.hold or self.rng.random() < self.stall) else 1
            await ReadOnly()
            if int(d.video_out_tvalid.value) and int(d.video_out_tready.value):
                v = int(d.video_out_tdata.value)
                if not self.cur:
                    self.cur_sof = int(d.video_out_tuser.value)
                    self.cur_dest = int(d.video_out_tdest.value)
                else:
                    assert int(d.video_out_tuser.value) == 0, "SOF inside a line"
                self.cur += [(v >> (k * PXW)) & ((1 << PXW) - 1) for k in range(PPC)]
                if int(d.video_out_tlast.value):
                    self.lines.append((self.cur_sof, self.cur, self.cur_dest))
                    self.cur = []

    # ---- PPI
    async def burst(self, packet, skew=None, extra_trailer=2, sot_err=0):
        d, n = self.dut, self.active_lanes
        per = m.lanes_of(packet, n, self.rng, extra_trailer)
        skew = skew if skew is not None else [0] + [self.rng.randint(0, 2) for _ in range(n - 1)]
        if self.rng.random() < 0.5:
            self.rng.shuffle(skew)
        end = max(skew[l] + 1 + len(per[l]) for l in range(n))
        self.bclk.on = True
        for c in range(end):
            for l in range(n):
                s, b = skew[l], per[l]
                act = s <= c <= s + len(b)
                self.lane(l, "rxactivehs").value = int(act)
                self.lane(l, "rxsynchs").value = int(c == s)
                self.lane(l, "rxvalidhs").value = int(s < c <= s + len(b))
                self.lane(l, "rxdatahs").value = b[c - s - 1] if s < c <= s + len(b) else 0
                self.lane(l, "stopstate").value = int(not act)
                self.lane(l, "errsoths").value = int(c == s + 1 and bool(sot_err & (1 << l)))
            await RisingEdge(d.rxbyteclkhs)
        for l in range(n):
            for sig in ("rxactivehs", "rxsynchs", "rxvalidhs", "errsoths"):
                self.lane(l, sig).value = 0
            self.lane(l, "stopstate").value = 1

    async def gap(self, cycles=None, stop_clock=False):
        cycles = cycles if cycles is not None else self.rng.randint(16, 40)
        await ClockCycles(self.dut.rxbyteclkhs, 6)          # clock lane stays in HS a little after the data
        if stop_clock:
            self.bclk.on = False
            await Timer(cycles * BCLK_PS, unit="ps")
            self.bclk.on = True
            await ClockCycles(self.dut.rxbyteclkhs, 4)
        else:
            await ClockCycles(self.dut.rxbyteclkhs, cycles)

    async def send(self, packet, **kw):
        stop = kw.pop("stop_clock", False)
        await self.burst(packet, **kw)
        await self.gap(stop_clock=stop)

    async def frame(self, width, height, vc=0, ls_le=False, stop_clock=False, line_hook=None):
        """One frame; returns the expected lines [(sof, pixels, tdest)]."""
        fn = self.frame_no
        self.frame_no = (self.frame_no + 1) & 0xFFFF or 1
        exp = []
        await self.send(m.short_packet(m.FS, vc, fn), stop_clock=stop_clock)
        for y in range(height):
            px = m.random_line(DT, width, self.rng)
            if ls_le:
                await self.send(m.short_packet(m.LS, vc, y + 1))
            pkt = m.long_packet(DT, vc, m.pack(DT, px))
            keep = True
            if line_hook:
                pkt, keep, px = line_hook(y, pkt, px)
            await self.send(pkt, stop_clock=stop_clock)
            if keep:
                exp.append((0 if exp else 1, px, (DT << 4) | vc))     # SOF on the first line received
            if ls_le:
                await self.send(m.short_packet(m.LE, vc, y + 1))
        await self.send(m.short_packet(m.FE, vc, fn), stop_clock=stop_clock)
        return exp

    async def drain(self, n_lines, timeout_us=200):
        for _ in range(timeout_us * 10):
            if len(self.lines) >= n_lines and not self.cur:
                return
            await Timer(100, unit="ns")
        raise AssertionError(f"timeout: {len(self.lines)} of {n_lines} lines")

    def check(self, exp):
        assert len(self.lines) == len(exp), f"{len(self.lines)} lines received, {len(exp)} expected"
        for i, (got, want) in enumerate(zip(self.lines, exp)):
            assert got[0] == want[0], f"line {i}: SOF {got[0]} expected {want[0]}"
            assert got[2] == want[2], f"line {i}: TDEST {got[2]:#x} expected {want[2]:#x}"
            assert got[1] == want[1], f"line {i}: pixels differ (first {got[1][:6]} vs {want[1][:6]})"
        self.lines.clear()


def width_ok(w):
    return w - w % 4


async def setup(dut, stall=0.2, seed=1, lanes=None):
    b = Bench(dut, stall=stall, seed=seed)
    await b.start()
    await b.enable(lanes)
    return b


# --------------------------------------------------------------------------- tests
@cocotb.test()
async def test_regs_and_soft_reset(dut):
    """Reset values, the driver's soft reset sequence (RIPCD clears with SOFTRESET still set, byte clock stopped)."""
    b = Bench(dut)
    await b.start()
    assert await axil_read(dut, CCR) == 0
    pcr = await axil_read(dut, PCR)
    assert (pcr >> 3) & 3 == LANES - 1 and pcr & 3 == LANES - 1, hex(pcr)
    b.bclk.on = False
    await axil_write(dut, CCR, 2)                               # SOFTRESET
    for _ in range(100):
        if not await axil_read(dut, CSR) & 1:
            break
    else:
        raise AssertionError("RIPCD did not clear")
    await axil_write(dut, CCR, 0)
    b.bclk.on = True
    await axil_write(dut, PCR, 2)                               # 3 lanes: not supported -> ILC
    assert await axil_read(dut, ISR) & ISR_ILC
    await axil_write(dut, ISR, 0xFFFFFFFF)
    assert await axil_read(dut, ISR) == 0
    assert await axil_read(dut, CLKINFR) == 0                   # clock lane not in stop state (HS)
    assert (await axil_read(dut, DLINFR)) & (1 << 5)            # data lane 0 in stop state (LP)


@cocotb.test()
async def test_frames(dut):
    """Frames with lane skew, trailer bytes and back-pressure: pixels, SOF/EOL, TDEST, status registers."""
    b = await setup(dut)
    w, h = 64, 6
    for f in range(3):
        exp = await b.frame(w, h)
        await b.drain(len(exp))
        b.check(exp)
    isr = await axil_read(dut, ISR)
    assert isr & ISR_FR and not isr & ISR_ERRORS, hex(isr)
    assert int(dut.csirxss_csi_irq.value) == 1
    inf1, inf2 = await axil_read(dut, VCINF), await axil_read(dut, VCINF + 4)
    assert inf1 >> 16 == h and inf1 & 0xFFFF == len(m.pack(DT, [0] * w)) and inf2 == DT, (hex(inf1), hex(inf2))
    assert (await axil_read(dut, CSR)) >> 16 == 3 * h


@cocotb.test()
async def test_wide_lines(dut):
    """16 MP line length (4656 pixels, a 4656 x 3496 sensor): whole lines through the line buffer, exact."""
    b = await setup(dut, stall=0.1)
    w, h = width_ok(4656), 3
    for f in range(2):
        exp = await b.frame(w, h)
        await b.drain(len(exp), timeout_us=2000)
        b.check(exp)
    inf1 = await axil_read(dut, VCINF)
    assert inf1 >> 16 == h and inf1 & 0xFFFF == len(m.pack(DT, [0] * w)), hex(inf1)
    isr = await axil_read(dut, ISR)
    assert not isr & ISR_ERRORS, hex(isr)


@cocotb.test()
async def test_lanes_1_2(dut):
    """1 and 2 active lanes (PCR)."""
    for n in (1, 2):
        if n > LANES:
            continue
        b = await setup(dut, seed=n, lanes=n) if n == 1 else b
        if n == 2:
            await axil_write(dut, PCR, 1)                       # lane change between frames, as a driver does
            await ClockCycles(dut.lite_aclk, 10)                # (it reaches the byte clock domain synchronised)
            b.active_lanes = 2
        for _ in range(2):
            exp = await b.frame(32, 3, ls_le=True)
            await b.drain(len(exp))
            b.check(exp)
    assert not await axil_read(dut, ISR) & ISR_ERRORS


@cocotb.test()
async def test_ecc(dut):
    """Single-bit header errors are corrected (ECC1), a double-bit error drops the packet (ECC2)."""
    b = await setup(dut, seed=3)
    w = 32
    bits = list(range(30))                                      # 24 data bits + ECC bits 0..5 (bits 6, 7 ignored)

    def flip1(y, pkt, px):
        pkt = list(pkt)
        bit = bits[y % len(bits)]
        pkt[bit // 8] ^= 1 << (bit % 8)
        return pkt, True, px

    for _ in range(3):
        exp = await b.frame(w, 10, line_hook=flip1)
        await b.drain(len(exp))
        b.check(exp)
    isr = await axil_read(dut, ISR)
    assert isr & ISR_ECC1 and not isr & ISR_ECC2, hex(isr)
    await axil_write(dut, ISR, 0xFFFFFFFF)

    def flip2(y, pkt, px):
        if y != 2:
            return pkt, True, px
        pkt = list(pkt)
        pkt[0] ^= 0x01
        pkt[1] ^= 0x10
        return pkt, False, px

    exp = await b.frame(w, 5, line_hook=flip2)
    await b.drain(len(exp))
    b.check(exp)
    assert await axil_read(dut, ISR) & ISR_ECC2


@cocotb.test()
async def test_crc(dut):
    """A corrupted payload byte is flagged (CRC) and passed on as received."""
    b = await setup(dut, seed=4)

    def corrupt(y, pkt, px):
        if y != 1:
            return pkt, True, px
        pkt = list(pkt)
        pkt[4 + 3] ^= 0x40                                      # payload byte 3
        return pkt, True, m.unpack(DT, pkt[4:-2])[:len(px)]

    exp = await b.frame(32, 4, line_hook=corrupt)
    await b.drain(len(exp))
    b.check(exp)
    isr = await axil_read(dut, ISR)
    assert isr & ISR_CRC and not isr & (ISR_ECC1 | ISR_ECC2), hex(isr)


@cocotb.test()
async def test_filter_and_short_packets(dut):
    """Other data types / VCs are dropped, embedded data is no error, generic short packets go to SPKTR."""
    b = await setup(dut, seed=5)
    await b.send(m.long_packet(0x12, 0, [b.rng.getrandbits(8) for _ in range(40)]))   # embedded data
    await b.send(m.long_packet(0x30, 1, [1, 2, 3, 4]))                                 # user defined
    await b.send(m.short_packet(0x08, 2, 0xBEEF))                                      # generic short packet
    exp = await b.frame(32, 3)
    await b.drain(len(exp))
    b.check(exp)
    isr = await axil_read(dut, ISR)
    assert not isr & ISR_DATAID and isr & ISR_SPFIFONE, hex(isr)
    sp = await axil_read(dut, SPKTR)
    assert sp == (0xBEEF << 8) | (2 << 6) | 0x08, hex(sp)
    assert not (await axil_read(dut, CSR)) & 4                  # FIFO empty again
    other = m.DT_RAW8 if DT != m.DT_RAW8 else m.DT_RAW10
    await b.send(m.long_packet(other, 0, [0] * 20))
    await ClockCycles(dut.lite_aclk, 20)
    assert await axil_read(dut, ISR) & ISR_DATAID
    assert len(b.lines) == 0


@cocotb.test()
async def test_truncated_line(dut):
    """A burst that ends inside the payload: word count corruption, the line is closed early."""
    b = await setup(dut, seed=6)

    def cut(y, pkt, px):
        if y != 1:
            return pkt, True, px
        return pkt[:4 + 20], False, px

    exp = await b.frame(64, 4, line_hook=cut)
    await b.drain(len(exp) + 1)
    assert await axil_read(dut, ISR) & ISR_WCC
    short = [l for l in b.lines if len(l[1]) < 64]
    assert len(short) == 1, [len(l[1]) for l in b.lines]
    b.lines.remove(short[0])
    b.check(exp)


@cocotb.test()
async def test_line_buffer_full(dut):
    """Video side stalled: whole lines are dropped (SLBF), never partial ones; reception goes on afterwards."""
    b = await setup(dut, stall=0.0, seed=7)
    w = 1024                                                    # 256 words per line: 8 lines fill the buffer
    b.hold = True
    sent = []
    for _ in range(2):
        sent += await b.frame(w, 8)
    assert await axil_read(dut, ISR) & ISR_SLBF
    assert (await axil_read(dut, CSR)) & 2
    b.hold = False
    await Timer(30, unit="us")
    got = list(b.lines)
    b.lines.clear()
    assert 0 < len(got) < len(sent)
    pixels = [s[1] for s in sent]
    pos = 0
    for g in got:                                               # complete lines, in order
        assert len(g[1]) == w
        pos = pixels.index(g[1], pos) + 1
    exp = await b.frame(w, 3)
    await b.drain(len(exp))
    b.check(exp)


@cocotb.test()
async def test_drop_first_line(dut):
    """The first line of a frame finds no room: the whole frame is dropped up to the next frame start, also its
    lines that would fit once the video side has drained; the next frame arrives whole, SOF on its first line."""
    b = await setup(dut, stall=0.0, seed=13)
    w = 1200                                                    # 300 words per line: 6 lines fill the buffer
    b.hold = True
    exp = await b.frame(w, 6)
    await b.send(m.short_packet(m.FS, 0, 0x50))
    await b.send(m.long_packet(DT, 0, m.pack(DT, m.random_line(DT, w, b.rng))))      # no room
    assert await axil_read(dut, ISR) & ISR_SLBF
    await axil_write(dut, ISR, 0xFFFFFFFF)
    b.hold = False
    await b.drain(len(exp), timeout_us=400)
    b.check(exp)
    for _ in range(3):                                          # room now: dropped all the same
        await b.send(m.long_packet(DT, 0, m.pack(DT, m.random_line(DT, w, b.rng))))
    await b.send(m.short_packet(m.FE, 0, 0x50))
    await Timer(10, unit="us")
    assert not b.lines and not b.cur, f"{len(b.lines)} lines of the dropped frame came through"
    assert not await axil_read(dut, ISR) & ISR_SLBF            # dropped on purpose: no overflow
    exp = await b.frame(w, 3)
    await b.drain(len(exp))
    b.check(exp)


@cocotb.test()
async def test_drop_keeps_row_parity(dut):
    """Lines dropped inside a frame go in pairs: after one line found no room the next one is dropped too, although
    it fits; after two lines without room none more. SOF stays on the frame's first line."""
    b = await setup(dut, stall=0.0, seed=14)
    w = 1200                                                    # 300 words per line: 6 lines fill the buffer
    tdest = DT << 4

    async def line(px):
        await b.send(m.long_packet(DT, 0, m.pack(DT, px)))

    for n_over in (1, 2):                                       # lines that find no room
        px = [m.random_line(DT, w, b.rng) for _ in range(6 + n_over + 3)]
        b.hold = True
        await b.send(m.short_packet(m.FS, 0, 0x60 + n_over))
        for p in px[:6 + n_over]:                               # 6 taken, then n_over without room
            await line(p)
        assert await axil_read(dut, ISR) & ISR_SLBF
        await axil_write(dut, ISR, 0xFFFFFFFF)
        b.hold = False
        await b.drain(6, timeout_us=400)
        for p in px[6 + n_over:]:
            await line(p)
        await b.send(m.short_packet(m.FE, 0, 0x60 + n_over))
        keep = px[:6] + px[8:]                                  # lines 6 and 7 missing either way
        exp = [(1 if i == 0 else 0, p, tdest) for i, p in enumerate(keep)]
        await b.drain(len(exp))
        await Timer(5, unit="us")
        b.check(exp)
        assert not await axil_read(dut, ISR) & ISR_SLBF        # the line paired up is no overflow


@cocotb.test()
async def test_drop_random(dut):
    """Random video-side stalls over many frames: each frame comes out not at all or from its first line on (SOF
    there), lines in order, and before every line received an even number of its frame's lines are missing."""
    seed = int(os.environ.get("ISP_SEED", "15"))
    b = await setup(dut, stall=0.1, seed=seed)
    rng = b.rng
    state = {"run": True}

    async def staller():
        while state["run"]:
            b.hold = rng.random() < 0.5
            await Timer(rng.randint(5, 80), unit="us")
        b.hold = False

    cocotb.start_soon(staller())
    where, heights = {}, []                                     # pixels -> (frame, line); lines per frame
    for f in range(int(os.environ.get("ISP_FRAMES", "24"))):
        w, h = 4 * rng.randint(150, 600), rng.randint(2, 10)  # 600-2400 pixels: 3 to 13 lines fill the buffer
        await b.send(m.short_packet(m.FS, 0, f + 1))
        for y in range(h):
            px = m.random_line(DT, w, rng)
            where[tuple(px)] = (f, y)
            await b.send(m.long_packet(DT, 0, m.pack(DT, px)))
        await b.send(m.short_packet(m.FE, 0, f + 1))
        heights.append(h)
    state["run"] = False
    await Timer(250, unit="us")                                 # stall over, line buffer drained
    assert not b.cur
    got = {}                                                    # frame -> [(line, sof)]
    order = []
    for sof, px, _ in b.lines:
        assert tuple(px) in where, "a line that was not sent (partial or mixed)"
        f, y = where[tuple(px)]
        got.setdefault(f, []).append((y, sof))
        order.append((f, y))
    assert order == sorted(order), "lines out of order"
    for f, ls in got.items():
        ys = [y for y, _ in ls]
        assert ys[0] == 0, f"frame {f}: starts at line {ys[0]}"
        assert [s for _, s in ls] == [1] + [0] * (len(ls) - 1), f"frame {f}: SOF {ls}"
        for k, y in enumerate(ys):
            assert (y - k) % 2 == 0, f"frame {f}: line {y} comes after {y - k} missing lines"
    whole = sum(1 for f in got if len(got[f]) == heights[f])
    dut._log.info(f"{len(heights)} frames: {len(heights) - len(got)} dropped, {len(got) - whole} with line pairs "
                  f"missing, {whole} whole")
    assert await axil_read(dut, ISR) & ISR_SLBF and got
    b.lines.clear()


@cocotb.test()
async def test_frame_errors(dut):
    """FE without FS -> frame level error, FE with another frame number -> frame sync error (VC 1)."""
    b = await setup(dut, seed=8)
    await b.send(m.short_packet(m.FE, 1, 5))
    isr = await axil_read(dut, ISR)
    assert isr & (1 << 2) and not isr & (1 << 3), hex(isr)    # VC1 frame level
    await axil_write(dut, ISR, 0xFFFFFFFF)
    await b.send(m.short_packet(m.FS, 1, 7))
    await b.send(m.short_packet(m.FE, 1, 8))
    isr = await axil_read(dut, ISR)
    assert isr & (1 << 3) and not isr & (1 << 2), hex(isr)    # VC1 frame sync


@cocotb.test()
async def test_lines_outside_frame(dut):
    """review R24: lines that belong to no frame are dropped: before the first frame start, after a frame end (a frame
    whose frame start has an uncorrectable header), and the rest of a frame the core was enabled in; every following
    frame arrives whole, SOF on its first line."""
    b = Bench(dut, seed=14)
    await b.start()
    w = 32

    async def lines(n, vc=0):
        for _ in range(n):
            await b.send(m.long_packet(DT, vc, m.pack(DT, m.random_line(DT, w, b.rng))))

    async def whole_frame():
        exp = await b.frame(w, 3)
        await b.drain(len(exp))
        await ClockCycles(dut.video_aclk, 50)
        b.check(exp)

    # 1. enabled in the middle of a frame: its frame start went by while the core was off
    await b.send(m.short_packet(m.FS, 0, 0x70))
    await lines(2)
    await b.enable()
    await lines(3)
    await b.send(m.short_packet(m.FE, 0, 0x70))
    await ClockCycles(dut.video_aclk, 200)
    assert not b.lines and not b.cur, f"{len(b.lines)} lines of the frame the core was enabled in"
    await whole_frame()
    # 2. lines between frames (after a frame end, before the next frame start), also on another VC with no frame
    await lines(2)
    await lines(2, vc=1)
    await ClockCycles(dut.video_aclk, 200)
    assert not b.lines and not b.cur, f"{len(b.lines)} lines outside a frame"
    await whole_frame()
    # 3. a frame start lost to a double-bit header error: the frame is not appended to the one before
    fs = list(m.short_packet(m.FS, 0, 0x71))
    fs[0] ^= 0x01
    fs[1] ^= 0x10
    await b.send(fs)
    await lines(3)
    await b.send(m.short_packet(m.FE, 0, 0x71))
    await ClockCycles(dut.video_aclk, 200)
    assert not b.lines and not b.cur, f"{len(b.lines)} lines of the frame without frame start"
    assert await axil_read(dut, ISR) & ISR_ECC2
    await whole_frame()
    # 4. disabled in a frame, enabled again before the next one: the rest of that frame stays out
    await b.send(m.short_packet(m.FS, 0, 0x72))
    await lines(1)
    await ClockCycles(dut.video_aclk, 100)
    b.lines.clear()
    await axil_write(dut, CCR, 0)
    await ClockCycles(dut.lite_aclk, 8)
    await lines(1)
    await b.enable()
    await lines(2)
    await b.send(m.short_packet(m.FE, 0, 0x72))
    await ClockCycles(dut.video_aclk, 200)
    assert not b.lines and not b.cur, f"{len(b.lines)} lines after the core was disabled in the frame"
    await whole_frame()


@cocotb.test()
async def test_noncontinuous_clock(dut):
    """The byte clock stops between packets."""
    b = await setup(dut, seed=9)
    for _ in range(2):
        exp = await b.frame(48, 4, stop_clock=True)
        await b.drain(len(exp))
        b.check(exp)
    assert not await axil_read(dut, ISR) & ISR_ERRORS


@cocotb.test()
async def test_soft_reset_clock_stopped(dut):
    """Frame, byte clock stops, the driver's soft reset, clock back, frame (three times). The line buffer must start
    empty on both sides (the read side once sent old words: its pointer reset at once, the write pointer only when the
    clock returned), and the reset must not make events (the byte side once cleared its event toggles)."""
    b = await setup(dut, seed=13)

    def corrupt(y, pkt, px):                                    # one CRC error: its toggle stays at 1
        if y != 1:
            return pkt, True, px
        pkt = list(pkt)
        pkt[4 + 3] ^= 0x40
        return pkt, True, m.unpack(DT, pkt[4:-2])[:len(px)]

    for cycle in range(3):
        exp = await b.frame(40, 3, line_hook=corrupt if cycle == 0 else None)
        await b.drain(len(exp))
        b.check(exp)
        b.bclk.on = False
        await axil_write(dut, CCR, 2)                           # SOFTRESET, sensor (byte clock) still off
        for _ in range(100):
            if not await axil_read(dut, CSR) & 1:
                break
        else:
            raise AssertionError("RIPCD did not clear")
        await axil_write(dut, CCR, 0)
        await axil_write(dut, ISR, 0xFFFFFFFF)
        await ClockCycles(dut.lite_aclk, 20)
        assert not b.lines and not b.cur, f"cycle {cycle}: old words with the byte clock stopped"
        b.bclk.on = True                                        # stream start: clock lane in HS before the data
        await ClockCycles(dut.rxbyteclkhs, 16)
        await b.enable()
        await ClockCycles(dut.lite_aclk, 20)
        assert not b.lines and not b.cur, f"cycle {cycle}: old words after the soft reset"
        isr = await axil_read(dut, ISR)
        assert not isr & ISR_ERRORS, f"cycle {cycle}: events from the reset, ISR {isr:#x}"
    exp = await b.frame(40, 3)
    await b.drain(len(exp))
    b.check(exp)
    assert not await axil_read(dut, ISR) & ISR_ERRORS


@cocotb.test()
async def test_sot_errors(dut):
    """SoT errors from the D-PHY are reported per lane."""
    b = await setup(dut, seed=10)
    await b.burst(m.short_packet(m.FS, 0, 1), sot_err=0b0010 if LANES > 1 else 1)
    await b.gap()
    await ClockCycles(dut.lite_aclk, 10)
    assert await axil_read(dut, ISR) & (1 << 13)
    lane = 1 if LANES > 1 else 0
    assert await axil_read(dut, DLINFR + 4 * lane) & 2


@cocotb.test()
async def test_random_regression(dut):
    """Many frames with everything mixed: random sizes, LS/LE, embedded data, generic short packets, packets of other
    VCs / types, correctable header errors, stopped byte clock, back-pressure. Every line must arrive intact."""
    seed = int(os.environ.get("ISP_SEED", "12"))
    b = await setup(dut, stall=0.3, seed=seed)
    rng = b.rng
    n_frames = int(os.environ.get("ISP_FRAMES", "12"))
    for f in range(n_frames):
        w = 4 * rng.randint(4, 48)
        h = rng.randint(1, 5)
        if rng.random() < 0.3:
            await b.send(m.long_packet(0x12, 0, [rng.getrandbits(8) for _ in range(rng.randint(1, 30))]))
        if rng.random() < 0.3:
            await b.send(m.short_packet(0x08 + rng.randint(0, 7), rng.randint(0, 3), rng.getrandbits(16)))
            await axil_read(dut, SPKTR)

        def hook(y, pkt, px):
            pkt = list(pkt)
            if rng.random() < 0.2:                              # correctable header error
                bit = rng.randrange(30)
                pkt[bit // 8] ^= 1 << (bit % 8)
            return pkt, True, px

        exp = await b.frame(w, h, ls_le=rng.random() < 0.3, stop_clock=rng.random() < 0.3, line_hook=hook)
        if rng.random() < 0.3:                                  # other VC / data type in between
            await b.send(m.long_packet(m.DT_RAW8 if DT != m.DT_RAW8 else m.DT_RAW10, 2, [0] * 8))
        await b.drain(len(exp))
        b.check(exp)
    isr = await axil_read(dut, ISR)
    assert not isr & (ISR_ECC2 | ISR_CRC | ISR_WCC | ISR_SLBF | 0xFF), hex(isr)


@cocotb.test()
async def test_throughput(dut):
    """Back-to-back lines at the full line rate on all lanes, no back-pressure: nothing dropped."""
    px_in = LANES * 8 / PXW / BCLK_PS                          # pixels per ps arriving
    px_out = PPC / VCLK_PS                                      # pixels per ps the video side can take
    if px_out < px_in:
        dut._log.info(f"PPC {PPC} at {1e6 / VCLK_PS:.0f} MHz is slower than {LANES} lanes: not a configuration")
        return
    b = await setup(dut, stall=0.0, seed=11)
    w, h = 1024, 12
    fn = 1
    exp = []
    await b.burst(m.short_packet(m.FS, 0, fn))
    await b.gap(8)
    for y in range(h):
        px = m.random_line(DT, w, b.rng)
        await b.burst(m.long_packet(DT, 0, m.pack(DT, px)), extra_trailer=0)
        await b.gap(8)
        exp.append((1 if y == 0 else 0, px, DT << 4))
    await b.burst(m.short_packet(m.FE, 0, fn))
    await b.drain(h)
    b.check(exp)
    assert not await axil_read(dut, ISR) & ISR_ERRORS
