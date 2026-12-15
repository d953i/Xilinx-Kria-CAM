# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""cocotb tests for d9isp_scaler with YUV 4:2:2 in (IN422 = 1, CSC = 2: the IAS0 pipeline's scaler).

Frames of random Y, Cb, Cr (BPC bits, PPC pixels per beat, pixel k = {C, Y} from the low bits, Cb on even pixels)
go through the scaler with random input gaps and output back-pressure; every output pixel is compared with the
numpy model below, which is the arithmetic of AMD's VPSS with 4:2:2 in as fitted to hardware captures
(docs/ISP_SCALER.md):
  V:   Y, Cb, Cr (half width) scaled down the columns (as test_scaler.py: p = n * rate, taps i - 2 .. i + 3
       replicated, (sum + 2048) >> 12, clamp)
  up:  4:4:4, odd pixels (s[k] + s[k+1] + 1) >> 1 (the last pair: its own)
  H:   Y, U, V scaled along the lines
  out  RGB (COLORMODEOUT 0): R = Y + (1733 v) >> 10, G = Y - (404 u + 595 v) >> 10, B = Y + (2081 u) >> 10, clamp;
       4:4:4 (1) as is; 4:2:2 (2): chroma (c[2k-1] + 2 c[2k] + c[2k+1] + 2) >> 2 at the even pixels, Cb on pixel 2k,
       Cr on 2k + 1; 4:2:0 (3): that chroma (d[2r-1] + 2 d[2r] + d[2r+1] + 2) >> 2 down the columns (rows clamped) on
       the even lines, 0 on the odd lines.
"""
import os
import random

import numpy as np
import cocotb
from cocotb.triggers import ClockCycles, RisingEdge

import test_scaler as ts
from test_scaler import axil_write, axil_read, load_coef, lanczos_table, random_table, rate_of

PPC = ts.PPC
BPC = ts.BPC
PMAX = ts.PMAX
HALF = 1 << (BPC - 1)
H_BASE, GPIO_BASE, V_BASE = ts.H_BASE, ts.GPIO_BASE, ts.V_BASE
RGB, YUV444, YUV422, YUV420 = 0, 1, 2, 3
MODES = (RGB, YUV444, YUV422, YUV420)


# ------------------------------------------------------------------------------------------------ model
def scale_1d(a, n_out, axis, coef):
    a = np.moveaxis(a, axis, 0)
    n_in = a.shape[0]
    pos = np.arange(n_out, dtype=np.int64) * rate_of(n_in, n_out)
    idx, ph = pos >> 16, (pos >> 10) & 63
    out = np.zeros((n_out,) + a.shape[1:], dtype=np.int64)
    ex = (...,) + (None,) * (a.ndim - 1)
    for t in range(6):
        out += coef[ph, t][ex] * a[np.clip(idx + t - 2, 0, n_in - 1)]
    return np.moveaxis(np.clip((out + 2048) >> 12, 0, PMAX), 0, axis)


def up(s):
    nxt = np.concatenate([s[:, 1:], s[:, -1:]], axis=1)
    o = np.empty((s.shape[0], 2 * s.shape[1]), dtype=np.int64)
    o[:, 0::2] = s
    o[:, 1::2] = (s + nxt + 1) >> 1
    return o


def down(c):
    prv = np.concatenate([c[:, :1], c[:, :-1]], axis=1)
    nxt = np.concatenate([c[:, 1:], c[:, -1:]], axis=1)
    return ((prv + 2 * c + nxt + 2) >> 2)[:, 0::2]


def model(Y, Cb, Cr, w_out, h_out, cv, ch, mode):
    """expected output pixels: [h_out][w_out][3] (RGB: G, B, R; 4:4:4: Y, U, V) or [h_out][w_out][2] (Y, C)"""
    Yv, Bv, Rv = (scale_1d(c, h_out, 0, cv) for c in (Y, Cb, Cr))
    Yh, Uh, Vh = (scale_1d(c, w_out, 1, ch) for c in (Yv, up(Bv), up(Rv)))
    if mode == YUV444:
        return np.stack([Yh, Uh, Vh], axis=-1)
    if mode == RGB:
        u, v = Uh - HALF, Vh - HALF
        r = np.clip(Yh + ((1733 * v) >> 10), 0, PMAX)
        g = np.clip(Yh - ((404 * u + 595 * v) >> 10), 0, PMAX)
        b = np.clip(Yh + ((2081 * u) >> 10), 0, PMAX)
        return np.stack([g, b, r], axis=-1)
    c = np.empty((h_out, w_out), dtype=np.int64)
    c[:, 0::2] = down(Uh)
    c[:, 1::2] = down(Vh)
    if mode == YUV420:
        rows = 2 * np.arange((h_out + 1) // 2)
        g = lambda k: c[np.clip(k, 0, h_out - 1)]
        f = (g(rows - 1) + 2 * g(rows) + g(rows + 1) + 2) >> 2
        c = np.zeros_like(c)
        c[0::2] = f
    return np.stack([Yh, c], axis=-1)


# ------------------------------------------------------------------------------------------------ bench
async def configure(dut, w_in, h_in, w_out, h_out, mode, cv=None, ch=None, start=True):
    """the driver's stream-on sequence for UYVY8_1X16 in"""
    if cv is not None:
        await load_coef(dut, V_BASE, cv)
    await axil_write(dut, V_BASE + ts.V_HEIGHTIN, h_in)
    await axil_write(dut, V_BASE + ts.V_WIDTH, w_in)
    await axil_write(dut, V_BASE + ts.V_HEIGHTOUT, h_out)
    await axil_write(dut, V_BASE + ts.V_RATE, rate_of(h_in, h_out))
    await axil_write(dut, V_BASE + ts.V_CM, YUV422)
    await axil_write(dut, H_BASE + ts.H_HEIGHT, h_out)
    await axil_write(dut, H_BASE + ts.H_WIDTHIN, w_in)
    await axil_write(dut, H_BASE + ts.H_WIDTHOUT, w_out)
    await axil_write(dut, H_BASE + ts.H_RATE, rate_of(w_in, w_out))
    await axil_write(dut, H_BASE + ts.H_CM, YUV422)
    await axil_write(dut, H_BASE + ts.H_CMO, mode)
    if ch is not None:
        await load_coef(dut, H_BASE, ch)
    if start:
        await axil_write(dut, H_BASE + ts.AP_CTRL, 0x81)
        await axil_write(dut, V_BASE + ts.AP_CTRL, 0x81)
        await axil_write(dut, GPIO_BASE, 0x3)


class Bench(ts.Bench):
    def frame_beats(self, img, sof=True):
        Y, Cb, Cr = img
        h, w = Y.shape
        out = []
        for y in range(h):
            for x in range(0, w, PPC):
                v = 0
                for k in range(PPC):
                    p = x + k
                    c = Cb[y, p // 2] if p % 2 == 0 else Cr[y, p // 2]
                    v |= (int(Y[y, p]) << (2 * k * BPC)) | (int(c) << ((2 * k + 1) * BPC))
                out.append((v, int(sof and y == 0 and x == 0), int(x == w - PPC)))
        return out

    def take(self, h, w, mode):
        bpl = (w + PPC - 1) // PPC
        n = h * bpl
        assert len(self.beats) >= n, f"{len(self.beats)} beats, want {n}"
        beats, self.beats = self.beats[:n], self.beats[n:]
        nc = 3 if mode in (RGB, YUV444) else 2
        img = np.zeros((h, bpl * PPC, nc), dtype=np.int64)
        for i, (v, u, l) in enumerate(beats):
            y, b = divmod(i, bpl)
            assert u == int(i == 0), f"TUSER {u} at beat {i}"
            assert l == int(b == bpl - 1), f"TLAST {l} at beat {i} (line {y}, beat {b})"
            for k in range(PPC):
                for c in range(nc):
                    img[y, b * PPC + k, c] = (v >> ((nc * k + c) * BPC)) & PMAX
            assert v >> (nc * PPC * BPC) == 0, f"bits above the pixels not zero at beat {i}"
        return img[:, :w]


class BurstyBench(Bench):
    monitor = ts.BurstyBench.monitor           # output ready in bursts of 20..400 clocks, then 50..600 not ready


def rand_yuv(h, w, rng):
    return (rng.integers(0, PMAX + 1, size=(h, w)).astype(np.int64),
            rng.integers(0, PMAX + 1, size=(h, w // 2)).astype(np.int64),
            rng.integers(0, PMAX + 1, size=(h, w // 2)).astype(np.int64))


def smooth_yuv(h, w):
    y, x = np.mgrid[0:h, 0:w]
    Y = ((x * PMAX) // max(w - 1, 1) + np.where((x // 7 + y // 3) % 2 == 0, 0, 30)) % (PMAX + 1)
    Cb = ((y * PMAX) // max(h - 1, 1))[:, 0::2]
    Cr = np.where(((x // 5) % 2 == 0), PMAX - 20, 20)[:, 0::2]
    return Y.astype(np.int64), Cb.astype(np.int64), Cr.astype(np.int64)


def compare(got, want, tag):
    bad = np.argwhere(np.any(got != want, axis=-1))
    if len(bad):
        y, x = bad[0]
        raise AssertionError(f"{tag}: {len(bad)} pixels differ, first ({y},{x}): got {tuple(got[y, x])} "
                             f"want {tuple(want[y, x])}")


async def run_frame(b, img, w_out, h_out, cv, ch, mode, tag=""):
    await b.send_beats(b.frame_beats(img))
    await b.wait_beats(b.nbeats(h_out, w_out))
    compare(b.take(h_out, w_out, mode), model(*img, w_out, h_out, cv, ch, mode), f"{tag} mode {mode}")


async def new_bench(dut, **kw):
    b = Bench(dut, **kw)
    await b.start()
    return b


# ------------------------------------------------------------------------------------------------ tests
@cocotb.test()
async def regs_and_identity(dut):
    """colour modes read back; 1:1 with the phase-0 identity row: Y and the chroma conversions alone"""
    b = await new_bench(dut)
    lz = lanczos_table()
    rng = np.random.default_rng(1)
    for mode in MODES:
        await configure(dut, 32, 8, 32, 8, mode, lz, lz)
        assert await axil_read(dut, V_BASE + ts.V_CM) == YUV422
        assert await axil_read(dut, H_BASE + ts.H_CMO) == mode
        await run_frame(b, rand_yuv(8, 32, rng), 32, 8, lz, lz, mode, "1:1")


@cocotb.test()
async def scaled_all_modes(dut):
    """down, up and mixed ratios, random and smooth images, Lanczos and random tables, every output mode"""
    b = await new_bench(dut)
    rng = np.random.default_rng(2)
    lz = lanczos_table()
    rt = random_table(rng)
    cases = [((64, 40), (40, 24), lz, lz), ((32, 20), (56, 34), lz, lz), ((64, 16), (40, 30), lz, rt),
             ((48, 30), (64, 18), rt, lz), ((96, 24), (24, 12), lz, lz)]
    for (wi, hi), (wo, ho), cv, ch in cases:
        for mode in MODES:
            await configure(dut, wi, hi, wo, ho, mode, cv, ch)
            img = rand_yuv(hi, wi, rng) if mode != YUV420 else smooth_yuv(hi, wi)
            await run_frame(b, img, wo, ho, cv, ch, mode, f"{wi}x{hi}->{wo}x{ho}")
            await run_frame(b, rand_yuv(hi, wi, rng), wo, ho, cv, ch, mode, f"{wi}x{hi}->{wo}x{ho} b")


@cocotb.test()
async def ias0_sizes(dut):
    """IAS0 line lengths: 4096-pixel AP1302 lines down to 1920, 1920 up to 3840 (4:2:0 line buffer)"""
    b = await new_bench(dut, gap=0.05, stall=0.2)
    rng = np.random.default_rng(3)
    lz = lanczos_table()
    for (wi, hi), (wo, ho), mode in (((4096, 4), (1920, 3), RGB), ((4096, 4), (1920, 3), YUV420),
                                     ((1920, 3), (3840, 6), YUV420), ((1920, 3), (3840, 5), YUV422)):
        await configure(dut, wi, hi, wo, ho, mode, lz, lz)
        await run_frame(b, rand_yuv(hi, wi, rng), wo, ho, lz, lz, mode, f"{wi}x{hi}->{wo}x{ho}")


@cocotb.test()
async def yuv420_lines(dut):
    """4:2:0: odd and even heights (the last line flushed), one-line frames, frames back to back, mode changes"""
    b = await new_bench(dut)
    rng = np.random.default_rng(4)
    lz = lanczos_table()
    for (wi, hi), (wo, ho) in (((24, 9), (24, 7)), ((24, 6), (20, 8)), ((16, 4), (16, 1)), ((40, 3), (36, 2))):
        await configure(dut, wi, hi, wo, ho, YUV420, lz, lz)
        await run_frame(b, rand_yuv(hi, wi, rng), wo, ho, lz, lz, YUV420, f"{wi}x{hi}->{wo}x{ho}")
    # back to back without waiting: three 4:2:0 frames, then a change of mode between frames
    await configure(dut, 32, 10, 28, 9, YUV420, lz, lz)
    imgs = [rand_yuv(10, 32, rng) for _ in range(3)]
    beats = [bt for im in imgs for bt in b.frame_beats(im)]
    await b.send_beats(beats)
    await b.wait_beats(3 * b.nbeats(9, 28))
    for i, im in enumerate(imgs):
        compare(b.take(9, 28, YUV420), model(*im, 28, 9, lz, lz, YUV420), f"back to back {i}")
    for mode in (RGB, YUV422, YUV420, YUV444):
        await ClockCycles(dut.aclk_axis, 50)
        await axil_write(dut, H_BASE + ts.H_CMO, mode)
        await run_frame(b, rand_yuv(10, 32, rng), 28, 9, lz, lz, mode, "mode change")


@cocotb.test()
async def output_stalls(dut):
    """output ready in long bursts (4:2:0 output runs a line behind): whole frames, exact"""
    b = BurstyBench(dut, gap=0.0, stall=0.0)
    await b.start()
    rng = np.random.default_rng(5)
    lz = lanczos_table()
    for mode in (YUV420, RGB):
        await configure(dut, 512, 6, 640, 7, mode, lz, lz)
        for _ in range(2):
            await run_frame(b, rand_yuv(6, 512, rng), 640, 7, lz, lz, mode, "stalls")


@cocotb.test()
async def throughput(dut):
    """1:1 at full rate, no stalls: input beats per clock"""
    b = await new_bench(dut, gap=0.0, stall=0.0)
    lz = lanczos_table()
    rng = np.random.default_rng(6)
    w, h = 512, 12
    for mode in (RGB, YUV420):
        await configure(dut, w, h, w, h, mode, lz, lz)
        beats = b.frame_beats(rand_yuv(h, w, rng))
        t0 = cocotb.utils.get_sim_time("ns")
        await b.send_beats(beats)
        t1 = cocotb.utils.get_sim_time("ns")
        await b.wait_beats(b.nbeats(h, w))
        b.beats = []
        cyc = (t1 - t0) / 2.5
        dut._log.info(f"mode {mode}: {len(beats)} input beats in {cyc:.0f} cycles")
        assert cyc < 1.15 * len(beats), "input slower than 1.15 cycles per beat"
