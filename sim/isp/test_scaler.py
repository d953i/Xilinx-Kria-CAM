# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""cocotb tests for d9isp_scaler (VPSS scaler registers: V then H 6-tap polyphase filter, RGB -> YUV 4:4:4).

Frames of random pixels (BPC bits per component, PPC pixels per beat, pixel k = {comp 2, 1, 0} from the low bits)
go through the scaler with random input gaps and output back-pressure; every output pixel is compared with the
numpy model below, which is the arithmetic of AMD's v_vscaler / v_hscaler as fitted to hardware captures
(docs/ISP_SCALER.md): output n of a direction sits at p = n * rate (16.16), i = p >> 16, phase = (p >> 10) & 63,
value = clamp((sum_t coef[phase][t] * in[clamp(i + t - 2)] + 2048) >> 12). Coefficients: own Lanczos-2 tables
(the driver's tables are not part of this repo) and random tables (signed 16 bits, any sum).
"""
import math
import os
import random

import numpy as np
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

PPC = int(os.environ.get("ISP_PPC", "4"))
BPC = int(os.environ.get("ISP_BPC", "10"))
PMAX = (1 << BPC) - 1
H_BASE, GPIO_BASE, V_BASE = 0x00000, 0x10000, 0x20000
AP_CTRL, GIE, IER, ISR = 0x00, 0x04, 0x08, 0x0C
H_HEIGHT, H_WIDTHIN, H_WIDTHOUT, H_CM, H_RATE, H_CMO = 0x10, 0x18, 0x20, 0x28, 0x30, 0x38
V_HEIGHTIN, V_WIDTH, V_HEIGHTOUT, V_RATE, V_CM = 0x10, 0x18, 0x20, 0x28, 0x30
V_DROPPED = 0x40                                            # own register: frames dropped at the input
COEF = 0x800
RGB, YUV444 = 0, 1


# ------------------------------------------------------------------------------------------------ model
def lanczos_table(a=2.0):
    """6 taps (offsets -2..3), 64 phases, Q12, each phase summing to 4096."""
    tab = []
    for p in range(64):
        f = p / 64.0
        w = []
        for t in range(6):
            x = (t - 2) - f
            w.append(1.0 if x == 0 else (0.0 if abs(x) >= a else
                     a * math.sin(math.pi * x) * math.sin(math.pi * x / a) / (math.pi * x) ** 2))
        s = sum(w)
        q = [int(round(4096 * v / s)) for v in w]
        q[2] += 4096 - sum(q)
        tab.append(q)
    return np.array(tab, dtype=np.int64)


def random_table(rng):
    return rng.integers(-3000, 6000, size=(64, 6)).astype(np.int64)


def rate_of(n_in, n_out):
    return (n_in * 65536) // n_out


def scale_1d(a, n_out, axis, coef):
    a = np.moveaxis(a, axis, 0)
    n_in = a.shape[0]
    pos = np.arange(n_out, dtype=np.int64) * rate_of(n_in, n_out)
    idx, ph = pos >> 16, (pos >> 10) & 63
    out = np.zeros((n_out,) + a.shape[1:], dtype=np.int64)
    for t in range(6):
        out += coef[ph, t][:, None, None] * a[np.clip(idx + t - 2, 0, n_in - 1)]
    return np.moveaxis(np.clip((out + 2048) >> 12, 0, PMAX), 0, axis)


# CSC_MATRIX (H 0x40, 2026-12-19): Y coefficients (R, G, B) and the U, V scales, / 1024
MATRICES = {0: (306, 601, 117, 504, 898),     # AMD VPSS (analog U / V scale), out of reset
            1: (306, 601, 117, 578, 730),     # BT.601 full range (JFIF)
            2: (218, 732, 74, 552, 650),      # BT.709 full range
            # limited range (2026-12-20): U / V scales x 224 / 255 (BPC 8) or 896 / 1023 (BPC 10), Y below
            3: (306, 601, 117) + ((506, 640) if BPC == 10 else (508, 642)),     # BT.601 limited range
            4: (218, 732, 74) + ((483, 570) if BPC == 10 else (485, 571))}      # BT.709 limited range
KYL = 3507 if BPC == 10 else 3518             # limited Y = (Y * KYL + 2048) >> 12 + 16 << (BPC - 8)
H_CSC_MATRIX = 0x40


def csc(img, mat=0):
    kr, kg, kb, ku, kv = MATRICES[mat]
    g, b, r = img[..., 0], img[..., 1], img[..., 2]
    y = (kr * r + kg * g + kb * b) >> 10
    half = 1 << (BPC - 1)
    u = np.clip(half + ((ku * (b - y)) >> 10), 0, PMAX)
    v = np.clip(half + ((kv * (r - y)) >> 10), 0, PMAX)
    if mat in (3, 4):
        y = ((y * KYL + 2048) >> 12) + (16 << (BPC - 8))
    return np.stack([y, u, v], axis=-1)


def model(img, w_out, h_out, cv, ch, yuv=False, mat=0):
    out = scale_1d(scale_1d(img, h_out, 0, cv), w_out, 1, ch)
    return csc(out, mat) if yuv else out


# ------------------------------------------------------------------------------------------------ bench
async def axil_write(dut, addr, data):
    d = dut
    d.s_axi_ctrl_awaddr.value = addr
    d.s_axi_ctrl_awvalid.value = 1
    d.s_axi_ctrl_wdata.value = data & 0xFFFFFFFF
    d.s_axi_ctrl_wstrb.value = 0xF
    d.s_axi_ctrl_wvalid.value = 1
    d.s_axi_ctrl_bready.value = 1
    while True:
        await ReadOnly()
        hs = int(d.s_axi_ctrl_awready.value)
        await RisingEdge(d.aclk_axis)
        if hs:
            break
    d.s_axi_ctrl_awvalid.value = 0
    d.s_axi_ctrl_wvalid.value = 0
    while True:
        await ReadOnly()
        hs = int(d.s_axi_ctrl_bvalid.value)
        await RisingEdge(d.aclk_axis)
        if hs:
            break


async def axil_read(dut, addr):
    d = dut
    d.s_axi_ctrl_araddr.value = addr
    d.s_axi_ctrl_arvalid.value = 1
    d.s_axi_ctrl_rready.value = 1
    while True:
        await ReadOnly()
        hs = int(d.s_axi_ctrl_arready.value)
        await RisingEdge(d.aclk_axis)
        if hs:
            break
    d.s_axi_ctrl_arvalid.value = 0
    while True:
        await ReadOnly()
        if int(d.s_axi_ctrl_rvalid.value):
            v = int(d.s_axi_ctrl_rdata.value)
            await RisingEdge(d.aclk_axis)
            return v
        await RisingEdge(d.aclk_axis)


async def load_coef(dut, base, tab):
    for i in range(64):
        for j in range(3):
            v = ((int(tab[i][2 * j + 1]) & 0xFFFF) << 16) | (int(tab[i][2 * j]) & 0xFFFF)
            await axil_write(dut, base + COEF + 4 * (3 * i + j), v)


async def configure(dut, w_in, h_in, w_out, h_out, cv=None, ch=None, yuv=False, start=True):
    """the driver's stream-on sequence"""
    if cv is not None:
        await load_coef(dut, V_BASE, cv)
    await axil_write(dut, V_BASE + V_HEIGHTIN, h_in)
    await axil_write(dut, V_BASE + V_WIDTH, w_in)
    await axil_write(dut, V_BASE + V_HEIGHTOUT, h_out)
    await axil_write(dut, V_BASE + V_RATE, rate_of(h_in, h_out))
    await axil_write(dut, V_BASE + V_CM, RGB)
    await axil_write(dut, H_BASE + H_HEIGHT, h_out)
    await axil_write(dut, H_BASE + H_WIDTHIN, w_in)
    await axil_write(dut, H_BASE + H_WIDTHOUT, w_out)
    await axil_write(dut, H_BASE + H_RATE, rate_of(w_in, w_out))
    await axil_write(dut, H_BASE + H_CM, RGB)
    await axil_write(dut, H_BASE + H_CMO, YUV444 if yuv else RGB)
    if ch is not None:
        await load_coef(dut, H_BASE, ch)
    for b in range(0, 0x80, 8):                              # a part of the phase table (ignored)
        await axil_write(dut, H_BASE + 0x4000 + b, 0xFFFFFFFF)
    if start:
        await axil_write(dut, H_BASE + AP_CTRL, 0x81)
        await axil_write(dut, V_BASE + AP_CTRL, 0x81)
        await axil_write(dut, GPIO_BASE, 0x3)


class Bench:
    def __init__(self, dut, gap=0.15, stall=0.25):
        self.dut = dut
        self.gap = gap
        self.stall = stall
        self.beats = []
        self.accepted = 0

    async def start(self):
        cocotb.start_soon(Clock(self.dut.aclk_axis, 2500, unit="ps").start())
        await self.reset()
        cocotb.start_soon(self.monitor())

    async def reset(self, cycles=10):
        d = self.dut
        d.aclk_ctrl.value = 0
        for n in ("tvalid", "tdata", "tuser", "tlast", "tkeep", "tstrb", "tid", "tdest"):
            getattr(d, "s_axis_" + n).value = 0
        for n in ("awvalid", "wvalid", "arvalid"):
            getattr(d, "s_axi_ctrl_" + n).value = 0
        d.s_axi_ctrl_bready.value = 1
        d.s_axi_ctrl_rready.value = 1
        d.aresetn_ctrl.value = 0
        await ClockCycles(d.aclk_axis, cycles)
        d.aresetn_ctrl.value = 1
        await ClockCycles(d.aclk_axis, 5)
        await axil_write(d, GPIO_BASE, 0x2)                  # the driver's probe: IP AXIS out of reset

    def frame_beats(self, img, sof=True):
        h, w, _ = img.shape
        out = []
        for y in range(h):
            for x in range(0, w, PPC):
                v = 0
                for k in range(PPC):
                    for c in range(3):
                        v |= int(img[y, x + k, c]) << ((3 * k + c) * BPC)
                out.append((v, int(sof and y == 0 and x == 0), int(x == w - PPC)))
        return out

    def state(self):
        """internal state for a hang report"""
        d = self.dut
        try:
            v, h = d.u_v, d.u_h
            return (f"V: ost {int(v.ost.value)} in_on {int(v.in_on.value)} in_line {int(v.in_line.value)} "
                    f"lines_done {int(v.lines_done.value)} lim {int(v.lim_line.value)} need {int(v.need.value)} "
                    f"oj {int(v.oj.value)} out_busy {int(v.out_busy.value)} in_done {int(v.in_done.value)}; "
                    f"H: hst {int(h.hst.value)} rem {int(h.rem.value)} lim2 {h.lim2.value.to_signed()} "
                    f"eol_seen {int(h.eol_seen.value)} R0 {int(h.R[0].value)} room {int(h.room.value)}; "
                    f"out beats {len(self.beats)}, in beats {self.accepted}")
        except Exception as e:                      # noqa: BLE001
            return f"(state not readable: {e})"

    async def send_beats(self, beats, timeout=200000):
        d = self.dut
        i = 0
        while i < len(beats):
            if random.random() >= self.gap:
                d.s_axis_tdata.value, d.s_axis_tuser.value, d.s_axis_tlast.value = beats[i]
                d.s_axis_tvalid.value = 1
                n = 0
                while True:
                    await ReadOnly()
                    hs = int(d.s_axis_tready.value)
                    await RisingEdge(d.aclk_axis)
                    if hs:
                        break
                    n += 1
                    if n > timeout:
                        raise AssertionError(f"input stalled at beat {i} of {len(beats)}: {self.state()}")
                self.accepted += 1
                i += 1
            else:
                d.s_axis_tvalid.value = 0
                await RisingEdge(d.aclk_axis)
        d.s_axis_tvalid.value = 0

    async def monitor(self):
        d = self.dut
        while True:
            rdy = int(random.random() >= self.stall)
            d.m_axis_tready.value = rdy
            await ReadOnly()
            if rdy and int(d.m_axis_tvalid.value):
                self.beats.append((int(d.m_axis_tdata.value), int(d.m_axis_tuser.value),
                                   int(d.m_axis_tlast.value)))
            await RisingEdge(d.aclk_axis)

    @staticmethod
    def nbeats(h, w):
        return h * ((w + PPC - 1) // PPC)

    async def wait_beats(self, n, timeout=200000):
        for _ in range(timeout):
            if len(self.beats) >= n:
                return
            await RisingEdge(self.dut.aclk_axis)
        raise AssertionError(f"timeout: {len(self.beats)} of {n} output beats; {self.state()}")

    def take_frame(self, h, w):
        bpl = (w + PPC - 1) // PPC
        n = h * bpl
        assert len(self.beats) >= n, f"{len(self.beats)} beats, want {n}"
        beats, self.beats = self.beats[:n], self.beats[n:]
        img = np.zeros((h, bpl * PPC, 3), dtype=np.int64)
        for i, (v, u, l) in enumerate(beats):
            y, b = divmod(i, bpl)
            assert u == int(i == 0), f"TUSER {u} at beat {i}"
            assert l == int(b == bpl - 1), f"TLAST {l} at beat {i} (line {y}, beat {b})"
            for k in range(PPC):
                for c in range(3):
                    img[y, b * PPC + k, c] = (v >> ((3 * k + c) * BPC)) & PMAX
            assert v >> (3 * PPC * BPC) == 0, "padding bits not zero"
        return img[:, :w]


def rand_img(h, w, rng=None):
    rng = rng or np.random.default_rng()
    return rng.integers(0, PMAX + 1, size=(h, w, 3)).astype(np.int64)


def smooth_img(h, w):
    """gradients and edges (exercises the coefficients more than noise around the clamp)"""
    y, x = np.mgrid[0:h, 0:w]
    img = np.stack([(x * PMAX) // max(w - 1, 1), (y * PMAX) // max(h - 1, 1),
                    np.where((x // 5 + y // 3) % 2 == 0, PMAX - 40, 40)], axis=-1)
    return img.astype(np.int64)


def compare(got, want, tag):
    bad = np.argwhere(np.any(got != want, axis=-1))
    if len(bad):
        y, x = bad[0]
        raise AssertionError(f"{tag}: {len(bad)} pixels differ, first ({y},{x}): got {tuple(got[y, x])} "
                             f"want {tuple(want[y, x])}")


async def run_frame(b, img, w_out, h_out, cv, ch, yuv=False, tag=""):
    await b.send_beats(b.frame_beats(img))
    await b.wait_beats(b.nbeats(h_out, w_out))
    compare(b.take_frame(h_out, w_out), model(img, w_out, h_out, cv, ch, yuv), tag)


# ------------------------------------------------------------------------------------------------ tests
@cocotb.test()
async def regs(dut):
    """Read-back, GPIO, coefficient reads 0, ap_start / ap_done / ap_idle."""
    b = Bench(dut, gap=0, stall=0)
    await b.start()
    assert (await axil_read(dut, H_BASE + AP_CTRL)) & 0x87 == 0x04
    assert (await axil_read(dut, V_BASE + AP_CTRL)) & 0x87 == 0x04
    lz = lanczos_table()
    await configure(dut, 32, 16, 24, 12, lz, lz, start=False)
    assert await axil_read(dut, V_BASE + V_HEIGHTIN) == 16
    assert await axil_read(dut, V_BASE + V_WIDTH) == 32
    assert await axil_read(dut, V_BASE + V_HEIGHTOUT) == 12
    assert await axil_read(dut, V_BASE + V_RATE) == rate_of(16, 12)
    assert await axil_read(dut, H_BASE + H_WIDTHOUT) == 24
    assert await axil_read(dut, H_BASE + H_RATE) == rate_of(32, 24)
    assert await axil_read(dut, H_BASE + COEF) == 0
    assert await axil_read(dut, GPIO_BASE) == 0x2
    await axil_write(dut, GPIO_BASE + 4, 0x5)
    assert await axil_read(dut, GPIO_BASE + 4) == 0x5
    await axil_write(dut, H_BASE + AP_CTRL, 0x01)
    await axil_write(dut, V_BASE + AP_CTRL, 0x01)
    await axil_write(dut, GPIO_BASE, 0x3)
    img = rand_img(16, 32)
    await run_frame(b, img, 24, 12, lz, lz, tag="frame")
    await ClockCycles(dut.aclk_axis, 4)
    v = await axil_read(dut, H_BASE + AP_CTRL)
    assert v & 0x87 == 0x06, hex(v)
    assert (await axil_read(dut, H_BASE + AP_CTRL)) & 0x02 == 0
    assert (await axil_read(dut, V_BASE + AP_CTRL)) & 0x87 == 0x06


@cocotb.test()
async def isr_write_at_frame_end(dut):
    """R11 (review 2026-12-17): writes to the H and V ISR (toggling no bit) in back-to-back bus cycles while frames
    end. A frame end in the clock of such a write must still set ISR[0] (the write used to win): checked in every
    such clock and after every frame, for both register blocks."""
    from status_race import hammer, start_watch, v
    b = Bench(dut, gap=0.1, stall=0.1)
    await b.start()
    lz = lanczos_table()
    await configure(dut, 32, 8, 24, 6, lz, lz)
    for base in (H_BASE, V_BASE):
        await axil_write(dut, base + GIE, 1)
        await axil_write(dut, base + IER, 1)
    stop = [False]
    hits = [start_watch(dut.aclk_axis, stop,
                        lambda blk=blk, ier=ier, isr=isr: v(dut.wr_en) and v(dut.wr_blk) == blk and
                        v(dut.wr_off) == 3 and v(dut.frame_end) and v(ier) & 1 and not v(isr) & 1,
                        lambda isr=isr: v(isr) & 1, f"{name}: frame end in the clock of an ISR write lost")
            for name, blk, ier, isr in (("H", 0, dut.h_ier, dut.h_isr), ("V", 2, dut.v_ier, dut.v_isr))]
    rng = random.Random(7)
    nrng = np.random.default_rng(7)
    turn = [0]

    async def write_isr():
        turn[0] ^= 1
        await axil_write(dut, (H_BASE, V_BASE)[turn[0]] + ISR, 0)
    for f in range(32):
        quiet = [False]
        ham = cocotb.start_soon(hammer(write_isr, quiet, dut.aclk_axis, rng))
        await run_frame(b, rand_img(8, 32, nrng), 24, 6, lz, lz, tag=f"frame {f}")
        await ClockCycles(dut.aclk_axis, 10)
        quiet[0] = True
        await ham
        for name, base in (("H", H_BASE), ("V", V_BASE)):
            assert await axil_read(dut, base + ISR) == 1, f"frame {f}: {name} ISR[0] not set"
            await axil_write(dut, base + ISR, 1)
    stop[0] = True
    n = [await t for t in hits]
    dut._log.info(f"frame ends in the clock of an ISR write: H {n[0]}, V {n[1]}")
    assert n[0] > 0 and n[1] > 0, "a frame end never met an ISR write: R11 not exercised"


@cocotb.test()
async def downscale(dut):
    """Down in both directions at several ratios, Lanczos and random tables."""
    b = Bench(dut)
    await b.start()
    rng = np.random.default_rng(1)
    lz = lanczos_table()
    for (w_in, h_in, w_out, h_out), tabs in [((64, 40, 28, 18), (lz, lz)),
                                             ((96, 30, 40, 13), (random_table(rng), random_table(rng))),
                                             ((128, 64, 16, 8), (lz, random_table(rng))),
                                             ((80, 48, 64, 44), (lz, lz))]:
        cv, ch = tabs
        await configure(dut, w_in, h_in, w_out, h_out, cv, ch)
        for img in (rand_img(h_in, w_in, rng), smooth_img(h_in, w_in)):
            await run_frame(b, img, w_out, h_out, cv, ch, tag=f"{w_in}x{h_in} -> {w_out}x{h_out}")


@cocotb.test()
async def upscale_and_mixed(dut):
    """Up in both directions, and up in one / down in the other."""
    b = Bench(dut)
    await b.start()
    rng = np.random.default_rng(2)
    lz = lanczos_table()
    for (w_in, h_in, w_out, h_out), rnd in [((32, 20, 72, 46), False), ((64, 16, 40, 37), False),
                                            ((24, 40, 64, 18), True)]:
        ch = random_table(rng) if rnd else lz
        await configure(dut, w_in, h_in, w_out, h_out, lz, ch)
        await run_frame(b, rand_img(h_in, w_in, rng), w_out, h_out, lz, ch, tag=f"{w_in}x{h_in} -> {w_out}x{h_out}")


@cocotb.test()
async def wide_lines(dut):
    """Sensor-length lines: 4208 -> 4800 (upscale, the board's failing size), 4208 -> 1920 and 4656 -> 4656."""
    b = Bench(dut, gap=0.05, stall=0.1)
    await b.start()
    rng = np.random.default_rng(7)
    lz = lanczos_table()
    for (w_in, h_in, w_out, h_out) in [(4208, 4, 4800, 5), (4208, 5, 1920, 3), (4656, 3, 4656, 3)]:
        await configure(dut, w_in, h_in, w_out, h_out, lz, lz)
        await run_frame(b, rand_img(h_in, w_in, rng), w_out, h_out, lz, lz, tag=f"{w_in}x{h_in} -> {w_out}x{h_out}")


class BurstyBench(Bench):
    """Output ready in bursts: ready for 20..400 clocks, then not ready for 50..600 (a busy frame buffer writer)."""

    async def monitor(self):
        d = self.dut
        rng = random.Random(11)
        while True:
            on = rng.randint(20, 400)
            off = rng.randint(50, 600)
            for rdy, n in ((1, on), (0, off)):
                for _ in range(n):
                    d.m_axis_tready.value = rdy
                    await ReadOnly()
                    if rdy and int(d.m_axis_tvalid.value):
                        self.beats.append((int(d.m_axis_tdata.value), int(d.m_axis_tuser.value),
                                           int(d.m_axis_tlast.value)))
                    await RisingEdge(d.aclk_axis)


@cocotb.test()
async def long_output_stalls(dut):
    """Long output stalls (hundreds of clocks) on wide lines: 4208 -> 4800 (H and V up), 1:1 and down."""
    b = BurstyBench(dut, gap=0.0, stall=0.0)
    await b.start()
    rng = np.random.default_rng(12)
    lz = lanczos_table()
    for (w_in, h_in, w_out, h_out) in [(4208, 6, 4800, 7), (4208, 5, 4208, 5), (4208, 6, 1920, 3)]:
        await configure(dut, w_in, h_in, w_out, h_out, lz, lz)
        for _ in range(2):
            await run_frame(b, rand_img(h_in, w_in, rng), w_out, h_out, lz, lz,
                            tag=f"stalls {w_in}x{h_in} -> {w_out}x{h_out}")


@cocotb.test()
async def v_upscale_board_ratio(dut):
    """Vertical upscale at the board's ratio (3120 -> 3600 = 0.8667), tall frames, slow output (back-pressure)."""
    rng = np.random.default_rng(8)
    lz = lanczos_table()
    b = Bench(dut, gap=0.02, stall=0.6)
    await b.start()
    for (w_in, h_in, w_out, h_out) in [(64, 78, 64, 90), (256, 39, 256, 45), (4208, 13, 4208, 15)]:
        await configure(dut, w_in, h_in, w_out, h_out, lz, lz)
        for _ in range(2):
            img = rand_img(h_in, w_in, rng)
            await run_frame(b, img, w_out, h_out, lz, lz, tag=f"{w_in}x{h_in} -> {w_out}x{h_out}")


@cocotb.test()
async def identity_and_csc(dut):
    """1:1 with the phase-0 identity row is the input itself; RGB -> YUV 4:4:4 at 1:1 and scaled."""
    b = Bench(dut)
    await b.start()
    rng = np.random.default_rng(3)
    lz = lanczos_table()
    assert list(lz[0]) == [0, 0, 4096, 0, 0, 0]
    await configure(dut, 48, 12, 48, 12, lz, lz)
    img = rand_img(12, 48, rng)
    await b.send_beats(b.frame_beats(img))
    await b.wait_beats(b.nbeats(12, 48))
    compare(b.take_frame(12, 48), img, "1:1")
    await configure(dut, 48, 12, 48, 12, yuv=True)
    await run_frame(b, img, 48, 12, lz, lz, yuv=True, tag="1:1 YUV")
    img = rand_img(24, 64, rng)
    await configure(dut, 64, 24, 40, 15, yuv=True)
    await run_frame(b, img, 40, 15, lz, lz, yuv=True, tag="scaled YUV")


@cocotb.test()
async def odd_output_width(dut):
    """WIDTHOUT not a multiple of PPC: the line's last beat is padded (zero pixels), TLAST on it."""
    b = Bench(dut)
    await b.start()
    lz = lanczos_table()
    for w_out in (30, 29, 13):
        await configure(dut, 64, 10, w_out, 7, lz, lz)
        await run_frame(b, rand_img(10, 64), w_out, 7, lz, lz, tag=f"64 -> {w_out}")


@cocotb.test()
async def frames_and_boundaries(dut):
    """Back-to-back frames; SOF waits for ap_start; junk before SOF and extra lines dropped; early SOF."""
    b = Bench(dut)
    await b.start()
    lz = lanczos_table()
    w_in, h_in, w_out, h_out = 48, 20, 36, 14
    await configure(dut, w_in, h_in, w_out, h_out, lz, lz, start=False)
    await axil_write(dut, GPIO_BASE, 0x3)
    img = rand_img(h_in, w_in)
    sender = cocotb.start_soon(b.send_beats(b.frame_beats(img)))
    await ClockCycles(dut.aclk_axis, 200)
    assert len(b.beats) == 0 and b.accepted <= 2, "frame must wait for ap_start"
    await axil_write(dut, H_BASE + AP_CTRL, 0x81)
    await axil_write(dut, V_BASE + AP_CTRL, 0x81)
    await sender
    await b.wait_beats(b.nbeats(h_out, w_out))
    compare(b.take_frame(h_out, w_out), model(img, w_out, h_out, lz, lz), "first frame")
    for f in range(2):
        await run_frame(b, rand_img(h_in, w_in), w_out, h_out, lz, lz, tag=f"frame {f}")
    await b.send_beats(b.frame_beats(rand_img(3, w_in), sof=False))           # junk before SOF
    img = rand_img(h_in + 3, w_in)
    await b.send_beats(b.frame_beats(img))                                    # 3 lines too many
    await b.wait_beats(b.nbeats(h_out, w_out))
    compare(b.take_frame(h_out, w_out), model(img[:h_in], w_out, h_out, lz, lz), "extra lines")
    assert await axil_read(dut, V_BASE + V_DROPPED) == 0
    short = rand_img(h_in - 6, w_in)                                          # cut short by the next SOF
    await b.send_beats(b.frame_beats(short))
    # the cutting frame: the short one still has more than WAIT_LINES (2) output lines to go (its 14 lines allow
    # output lines up to 7 of 14 before the cut), so this frame is dropped whole
    await b.send_beats(b.frame_beats(rand_img(h_in, w_in)))
    await b.wait_beats(b.nbeats(h_out, w_out))
    # the short frame: its lines stand for the whole frame (the clamp at its last line)
    want = scale_1d(scale_1d(np.concatenate([short, np.repeat(short[-1:], 6, axis=0)]), h_out, 0, lz),
                    w_out, 1, lz)
    compare(b.take_frame(h_out, w_out), want, "short frame")
    assert await axil_read(dut, V_BASE + V_DROPPED) == 1
    img = rand_img(h_in, w_in)
    await run_frame(b, img, w_out, h_out, lz, lz, tag="frame after the dropped one")
    await ClockCycles(dut.aclk_axis, 200)
    assert not b.beats, f"{len(b.beats)} beats of the dropped frame came out"


@cocotb.test()
async def cut_frame_drops_next(dut):
    """The board's lock-in, back to back: a frame cut short by the next SOF leaves its rest (from its last line) to
    the output side; that next frame is dropped whole at full input speed (no input stall), and the frame after it
    starts normally. Frames: F0 whole, F1 cut short, F2 dropped, F3 whole."""
    b = Bench(dut, gap=0.0, stall=0.3)
    await b.start()
    lz = lanczos_table()
    rng = np.random.default_rng(21)
    w_in, h_in, w_out, h_out = 64, 20, 72, 24                                 # up in both directions
    await configure(dut, w_in, h_in, w_out, h_out, lz, lz)
    f0, f2, f3 = (rand_img(h_in, w_in, rng) for _ in range(3))
    f1 = rand_img(h_in - 10, w_in, rng)                                       # 10 of 20 lines
    beats = []
    for img in (f0, f1, f2, f3):
        beats += b.frame_beats(img)
    t0 = b.accepted
    await b.send_beats(beats)
    await b.wait_beats(3 * b.nbeats(h_out, w_out))
    compare(b.take_frame(h_out, w_out), model(f0, w_out, h_out, lz, lz), "F0")
    want = scale_1d(scale_1d(np.concatenate([f1, np.repeat(f1[-1:], 10, axis=0)]), h_out, 0, lz), w_out, 1, lz)
    compare(b.take_frame(h_out, w_out), want, "F1 (cut short)")
    compare(b.take_frame(h_out, w_out), model(f3, w_out, h_out, lz, lz), "F3")
    await ClockCycles(dut.aclk_axis, 300)
    assert not b.beats, f"{len(b.beats)} more beats (F2 should be dropped)"
    assert b.accepted - t0 == len(beats)
    assert await axil_read(dut, V_BASE + V_DROPPED) == 1


@cocotb.test()
async def cut_frame_short_rest_waits(dut):
    """A frame cut short with at most WAIT_LINES (2) output lines left: the cutting SOF waits, nothing is dropped.
    2:1 down, 19 of 20 lines: output lines 0..7 of 10 can be made before the cut, 2 are left."""
    b = Bench(dut, gap=0.0, stall=0.0)
    await b.start()
    lz = lanczos_table()
    rng = np.random.default_rng(22)
    w_in, h_in, w_out, h_out = 48, 20, 48, 10
    await configure(dut, w_in, h_in, w_out, h_out, lz, lz)
    short = rand_img(h_in - 1, w_in, rng)
    await b.send_beats(b.frame_beats(short))
    await ClockCycles(dut.aclk_axis, 500)                                     # the output side catches up
    assert len(b.beats) == 8 * (w_out // PPC), f"{len(b.beats)} beats before the cut"
    img = rand_img(h_in, w_in, rng)
    await b.send_beats(b.frame_beats(img))
    await b.wait_beats(2 * b.nbeats(h_out, w_out))
    want = scale_1d(scale_1d(np.concatenate([short, short[-1:]]), h_out, 0, lz), w_out, 1, lz)
    compare(b.take_frame(h_out, w_out), want, "short frame")
    compare(b.take_frame(h_out, w_out), model(img, w_out, h_out, lz, lz), "the frame that cut it")
    assert await axil_read(dut, V_BASE + V_DROPPED) == 0


@cocotb.test()
async def back_pressure_keeps_whole_frames(dut):
    """Whole frames back to back under long output stalls (4208 -> 4800 up): each SOF waits for the output side,
    none is dropped."""
    b = BurstyBench(dut, gap=0.0, stall=0.0)
    await b.start()
    lz = lanczos_table()
    rng = np.random.default_rng(23)
    w_in, h_in, w_out, h_out = 4208, 6, 4800, 7
    await configure(dut, w_in, h_in, w_out, h_out, lz, lz)
    imgs = [rand_img(h_in, w_in, rng) for _ in range(3)]
    beats = []
    for img in imgs:
        beats += b.frame_beats(img)
    await b.send_beats(beats, timeout=400000)
    await b.wait_beats(3 * b.nbeats(h_out, w_out), timeout=400000)
    for i, img in enumerate(imgs):
        compare(b.take_frame(h_out, w_out), model(img, w_out, h_out, lz, lz), f"frame {i}")
    assert await axil_read(dut, V_BASE + V_DROPPED) == 0


@cocotb.test()
async def reset_paths(dut):
    """GPIO IP AXIS reset and aresetn_ctrl inside a frame, then exact frames (tables kept)."""
    b = Bench(dut)
    await b.start()
    lz = lanczos_table()
    w_in, h_in, w_out, h_out = 40, 16, 24, 10
    await configure(dut, w_in, h_in, w_out, h_out, lz, lz)
    beats = b.frame_beats(rand_img(h_in, w_in))
    await b.send_beats(beats[:5 * w_in // PPC])
    await axil_write(dut, GPIO_BASE, 0x0)                                     # stream off: blocks in reset
    await ClockCycles(dut.aclk_axis, 50)
    b.beats.clear()
    await axil_write(dut, GPIO_BASE, 0x3)
    await run_frame(b, rand_img(h_in, w_in), w_out, h_out, lz, lz, tag="after GPIO reset")
    await b.send_beats(beats[:3 * w_in // PPC])
    await b.reset(3)
    b.beats.clear()
    await configure(dut, w_in, h_in, w_out, h_out)                            # tables not reloaded
    await run_frame(b, rand_img(h_in, w_in), w_out, h_out, lz, lz, tag="after aresetn_ctrl")


@cocotb.test()
async def throughput(dut):
    """1:1 and 2:1 down without gaps or back-pressure: the input runs at one beat per clock (plus a few
    clocks per line), the output keeps up."""
    b = Bench(dut, gap=0, stall=0)
    await b.start()
    lz = lanczos_table()
    for (w_in, h_in, w_out, h_out) in [(256, 24, 256, 24), (256, 24, 128, 12)]:
        await configure(dut, w_in, h_in, w_out, h_out, lz, lz)
        img = rand_img(h_in, w_in)
        beats = b.frame_beats(img)
        d = dut
        i = cycles = 0
        start = None
        while i < len(beats):
            d.s_axis_tdata.value, d.s_axis_tuser.value, d.s_axis_tlast.value = beats[i]
            d.s_axis_tvalid.value = 1
            await ReadOnly()
            hs = int(d.s_axis_tready.value)
            await RisingEdge(d.aclk_axis)
            if hs:
                start = cycles if start is None else start
                i += 1
            cycles += 1
        d.s_axis_tvalid.value = 0
        used = cycles - start
        dut._log.info(f"{w_in}x{h_in} -> {w_out}x{h_out}: {len(beats)} input beats in {used} cycles")
        assert used <= len(beats) + 12 * h_in, used
        await b.wait_beats(b.nbeats(h_out, w_out))
        compare(b.take_frame(h_out, w_out), model(img, w_out, h_out, lz, lz), "throughput frame")

BYPASS = 0x78                                               # own register, in the V block
IDENT = np.tile(np.array([0, 0, 4096, 0, 0, 0], dtype=np.int64), (64, 1))


@cocotb.test()
async def bypass(dut):
    """BYPASS: both filters take the identity row (1:1 = the input, scaled = nearest pixel), CSC as configured;
    taken at the frame start, a write in the middle of a frame waits for the next one."""
    b = Bench(dut)
    await b.start()
    assert await axil_read(dut, V_BASE + BYPASS) == 0, "filtered out of reset"
    rng = np.random.default_rng(21)
    cv, ch = random_table(rng), random_table(rng)
    await axil_write(dut, V_BASE + BYPASS, 1)
    for (w_in, h_in, w_out, h_out), yuv in [((48, 12, 48, 12), False), ((48, 12, 48, 12), True),
                                            ((96, 30, 40, 13), False), ((32, 20, 72, 46), True)]:
        await configure(dut, w_in, h_in, w_out, h_out, cv, ch, yuv=yuv)
        img = rand_img(h_in, w_in, rng)
        await run_frame(b, img, w_out, h_out, IDENT, IDENT, yuv=yuv, tag=f"bypass {w_in}x{h_in} -> {w_out}x{h_out}")
        if (w_in, h_in) == (w_out, h_out) and not yuv:
            assert np.array_equal(model(img, w_out, h_out, IDENT, IDENT), img)
    assert await axil_read(dut, V_BASE + BYPASS) == 0x101
    # per frame: the write lands inside a frame, that frame keeps the setting before
    w_in, h_in, w_out, h_out = 64, 16, 40, 12
    await configure(dut, w_in, h_in, w_out, h_out, cv, ch)
    await axil_write(dut, V_BASE + BYPASS, 0)
    await run_frame(b, rand_img(h_in, w_in, rng), w_out, h_out, cv, ch, tag="settle")
    for f, req in enumerate((1, 0, 1, 1, 0)):
        img = rand_img(h_in, w_in, rng)
        sender = cocotb.start_soon(b.send_beats(b.frame_beats(img)))
        await ClockCycles(dut.aclk_axis, 60)
        prev = (await axil_read(dut, V_BASE + BYPASS)) & 1
        await axil_write(dut, V_BASE + BYPASS, req)
        await sender
        await b.wait_beats(b.nbeats(h_out, w_out))
        tab = (IDENT, IDENT) if prev else (cv, ch)
        compare(b.take_frame(h_out, w_out), model(img, w_out, h_out, *tab), f"frame {f} (bypass {prev})")
        v = await axil_read(dut, V_BASE + BYPASS)
        assert v == ((prev << 8) | req), f"frame {f}: BYPASS reads {v:#x}"
    # the request survives aresetn_ctrl (the driver's reset at stream off), as the coefficients do
    await axil_write(dut, V_BASE + BYPASS, 1)
    await b.reset()
    assert await axil_read(dut, V_BASE + BYPASS) == 0x101, "BYPASS kept over aresetn_ctrl"
    await configure(dut, w_in, h_in, w_out, h_out)
    await run_frame(b, rand_img(h_in, w_in, rng), w_out, h_out, IDENT, IDENT, tag="bypassed frame after the reset")
