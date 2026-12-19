# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""cocotb tests for d9isp_ccm (tb_d9isp_ccm.v).

Frames are small RGB images (W x H, BPC bits per component, PPC pixels per beat in the Xilinx
order G, B, R from the low bits) driven with random input gaps and random output back-pressure.
Every output pixel is compared bit-exactly with a numpy model of the matrix.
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
TDATA_W = ((3 * PPC * BPC + 7) // 8) * 8
TK = TDATA_W // 8
PAD_BITS = TDATA_W - 3 * PPC * BPC
ONE = 0x400

W, H = 32, 6

CTRL, STATUS, COMMIT = 0x00, 0x04, 0x08
M_BASE, OFF_BASE = 0x10, 0x34            # M00..M22 at 0x10..0x30, OFF_R/G/B at 0x34..0x3C
CUR_M, CUR_OFF, FRAMES = 0x40, 0x64, 0x70
BYPASS, ID = 0x78, 0x7C
IDENT = [[ONE, 0, 0], [0, ONE, 0], [0, 0, ONE]]
ZERO3 = [0, 0, 0]

# reset defaults of the instance (run_sim.py ISP_CCM_CAL=1: the IAS1 set of create_project.tcl)
CAL = os.environ.get("ISP_CCM_CAL", "0") == "1"
if CAL:
    _m = [0x0A63, 0xF97A, 0x0024, 0xFE82, 0x070B, 0xFE73, 0xFE8E, 0xF9FA, 0x0B78]       # M00 .. M22
    DEF_M = [[(v - 0x10000 if v & 0x8000 else v) for v in _m[3 * r:3 * r + 3]] for r in range(3)]
    DEF_O = [-80, -80, -80]
    DEF_BYPASS = 0
else:
    DEF_M, DEF_O, DEF_BYPASS = IDENT, ZERO3, 1


# --------------------------------------------------------------------------- AXI-Lite
async def axil_write(dut, addr, data):
    d = dut
    d.ccm_awaddr.value = addr
    d.ccm_awvalid.value = 1
    d.ccm_wdata.value = data & 0xFFFFFFFF
    d.ccm_wstrb.value = 0xF
    d.ccm_wvalid.value = 1
    d.ccm_bready.value = 1
    while True:
        await ReadOnly()
        hs = int(d.ccm_awready.value)
        await RisingEdge(d.aclk)
        if hs:
            break
    d.ccm_awvalid.value = 0
    d.ccm_wvalid.value = 0
    while True:
        await ReadOnly()
        hs = int(d.ccm_bvalid.value)
        await RisingEdge(d.aclk)
        if hs:
            break


async def axil_read(dut, addr):
    d = dut
    d.ccm_araddr.value = addr
    d.ccm_arvalid.value = 1
    d.ccm_rready.value = 1
    while True:
        await ReadOnly()
        hs = int(d.ccm_arready.value)
        await RisingEdge(d.aclk)
        if hs:
            break
    d.ccm_arvalid.value = 0
    while True:
        await ReadOnly()
        if int(d.ccm_rvalid.value):
            v = int(d.ccm_rdata.value)
            await RisingEdge(d.aclk)
            return v
        await RisingEdge(d.aclk)


def sext(v, bits):
    v &= (1 << bits) - 1
    return v - (1 << bits) if v >> (bits - 1) else v


async def write_matrix(dut, m, off, commit=True):
    for r in range(3):
        for c in range(3):
            await axil_write(dut, M_BASE + 4 * (3 * r + c), m[r][c] & 0xFFFF)
    for r in range(3):
        await axil_write(dut, OFF_BASE + 4 * r, off[r] & 0xFFF)
    if commit:
        await axil_write(dut, COMMIT, 1)


# --------------------------------------------------------------------------- model
def model(img, m, off):
    """img: H x W x 3 (R, G, B); m: 3x3 coefficients (Q.10); off: 3 offsets."""
    x = img.astype(np.int64)
    out = np.zeros_like(x)
    for r in range(3):
        s = x[..., 0] * m[r][0] + x[..., 1] * m[r][1] + x[..., 2] * m[r][2] + (off[r] << 10)
        out[..., r] = np.clip((s + 512) >> 10, 0, PMAX)
    return out


def pack(img, y, x, pad):
    v = 0
    for k in range(PPC):
        r, g, b = (int(img[y, x + k, i]) for i in range(3))
        v |= g << ((3 * k + 0) * BPC)
        v |= b << ((3 * k + 1) * BPC)
        v |= r << ((3 * k + 2) * BPC)
    return v | (pad << (3 * PPC * BPC))


def unpack(v):
    px = []
    for k in range(PPC):
        g = (v >> ((3 * k + 0) * BPC)) & PMAX
        b = (v >> ((3 * k + 1) * BPC)) & PMAX
        r = (v >> ((3 * k + 2) * BPC)) & PMAX
        px.append((r, g, b))
    return px


# --------------------------------------------------------------------------- stream bench
class Bench:
    def __init__(self, dut, gap=0.15, stall=0.25, blank=60, rand_pad=False):
        self.dut = dut
        self.gap = gap
        self.stall = stall
        self.blank = blank
        self.rand_pad = rand_pad
        self.out = []            # per output frame: (H x W x 3 image, list of raw beats)
        self.sent = []           # per input frame: list of (tdata, keep, strb, user, id, dest, last)
        self.in_frame = 0        # input position, for writes timed inside a frame
        self.in_beat = 0

    async def reset(self):
        d = self.dut
        for n in ("s_tvalid", "s_tdata", "s_tuser", "s_tlast", "s_tkeep", "s_tstrb", "s_tid", "s_tdest"):
            getattr(d, n).value = 0
        d.m_tready.value = 1
        for n in ("ccm_awvalid", "ccm_wvalid", "ccm_arvalid"):
            getattr(d, n).value = 0
        d.ccm_bready.value = 1
        d.ccm_rready.value = 1
        d.aresetn.value = 0
        await ClockCycles(d.aclk, 10)
        d.aresetn.value = 1
        await ClockCycles(d.aclk, 5)

    async def drive(self, frames):
        d = self.dut
        for f, img in enumerate(frames):
            tid, tdest = random.randint(0, 1), random.randint(0, 1)
            beats = []
            for y in range(H):
                for x in range(0, W, PPC):
                    pad = random.getrandbits(PAD_BITS) if (self.rand_pad and PAD_BITS) else 0
                    beats.append((pack(img, y, x, pad), random.getrandbits(TK), random.getrandbits(TK),
                                  int(y == 0 and x == 0), tid, tdest, int(x == W - PPC)))
            self.sent.append(beats)
            self.in_frame, self.in_beat = f, 0
            i = 0
            while i < len(beats):
                valid = random.random() >= self.gap
                if valid:
                    v, kp, st, u, ti, de, l = beats[i]
                    d.s_tdata.value = v
                    d.s_tkeep.value = kp
                    d.s_tstrb.value = st
                    d.s_tuser.value = u
                    d.s_tid.value = ti
                    d.s_tdest.value = de
                    d.s_tlast.value = l
                d.s_tvalid.value = int(valid)
                await ReadOnly()
                acc = valid and int(d.s_tready.value)
                await RisingEdge(d.aclk)
                if acc:
                    i += 1
                    self.in_beat = i
            d.s_tvalid.value = 0
            self.in_frame, self.in_beat = f + 1, 0
            await ClockCycles(d.aclk, self.blank)

    async def monitor(self, nframes):
        d = self.dut
        for f in range(nframes):
            img = np.zeros((H, W, 3), dtype=np.int64)
            raw = []
            n = 0
            while n < (W // PPC) * H:
                d.m_tready.value = int(random.random() >= self.stall)
                await ReadOnly()
                take = int(d.m_tvalid.value) and int(d.m_tready.value)
                if take:
                    while len(self.sent) <= f:          # the driver has not logged this frame yet
                        await RisingEdge(d.aclk)
                        await ReadOnly()
                    v = int(d.m_tdata.value)
                    exp = self.sent[f][n]
                    got = (v, int(d.m_tkeep.value), int(d.m_tstrb.value), int(d.m_tuser.value),
                           int(d.m_tid.value), int(d.m_tdest.value), int(d.m_tlast.value))
                    assert got[1:] == exp[1:], f"frame {f} beat {n}: sideband {got[1:]} != {exp[1:]}"
                    y, x = divmod(n * PPC, W)
                    for k, px in enumerate(unpack(v)):
                        img[y, x + k] = px
                    raw.append(v)
                    n += 1
                await RisingEdge(d.aclk)
            self.out.append((img, raw))
        d.m_tready.value = 1


async def start(dut, **kw):
    cocotb.start_soon(Clock(dut.aclk, 10, unit="ns").start())
    b = Bench(dut, **kw)
    await b.reset()
    return b


async def run(b, frames):
    mon = cocotb.start_soon(b.monitor(len(frames)))
    await b.drive(frames)
    await mon


def rand_img(rng, lo=0, hi=PMAX + 1):
    return rng.integers(lo, hi, size=(H, W, 3))


def edge_img(rng):
    """Random image with many 0 and full-scale components, to hit both clamps."""
    img = rand_img(rng)
    mask = rng.random(img.shape)
    img[mask < 0.2] = 0
    img[mask > 0.8] = PMAX
    return img


def check(b, f, frames, m, off, what):
    exp = model(frames[f], m, off)
    got, raw = b.out[f]
    bad = np.argwhere(got != exp)
    assert bad.size == 0, f"{what}: frame {f}, {len(bad)} pixels differ, first {bad[0]}: " \
        f"got {got[tuple(bad[0][:2])]} exp {exp[tuple(bad[0][:2])]} in {frames[f][tuple(bad[0][:2])]}"
    for v in raw:
        assert (v >> (3 * PPC * BPC)) == 0, f"{what}: padding bits not zero"


def rand_matrix(rng, span=3.0, rows_to_one=False):
    m = (rng.uniform(-span, span, size=(3, 3)) * ONE).astype(int).tolist()
    if rows_to_one:
        for r in range(3):
            m[r][r] += ONE - sum(m[r])
    return m


# --------------------------------------------------------------------------- tests
@cocotb.test()
async def test_reset_state(dut):
    """ID, defaults: enabled, bypassed (requested and in effect), identity matrix, zero offsets (or the
    instance's M_DEFAULT / O_DEFAULT / BYPASS_DEFAULT)."""
    b = await start(dut)
    assert await axil_read(dut, ID) == 0x43434D31
    assert await axil_read(dut, CTRL) == 1
    assert await axil_read(dut, BYPASS) == 0x101 * DEF_BYPASS
    for r in range(3):
        for c in range(3):
            assert sext(await axil_read(dut, CUR_M + 4 * (3 * r + c)), 32) == DEF_M[r][c]
            assert sext(await axil_read(dut, M_BASE + 4 * (3 * r + c)), 32) == DEF_M[r][c]
        assert sext(await axil_read(dut, CUR_OFF + 4 * r), 32) == DEF_O[r]
        assert sext(await axil_read(dut, OFF_BASE + 4 * r), 32) == DEF_O[r]


@cocotb.test()
async def test_default_matrix(dut):
    """No register writes at all: the first frames already use the reset matrix and offsets (or pass raw when
    BYPASS_DEFAULT = 1)."""
    b = await start(dut)
    rng = np.random.default_rng(7)
    frames = [edge_img(rng) for _ in range(2)]
    await run(b, frames)
    for f in range(2):
        if DEF_BYPASS:
            assert b.out[f][1] == [s[0] for s in b.sent[f]], f"frame {f} not passed through"
        else:
            check(b, f, frames, DEF_M, DEF_O, "reset matrix")


@cocotb.test()
async def test_bypass_default(dut):
    """Out of reset the video passes bit-exactly, padding bits included, even with a matrix committed."""
    b = await start(dut, rand_pad=True)
    if not DEF_BYPASS:
        await axil_write(dut, BYPASS, 1)            # this instance processes out of reset: request bypass first
    rng = np.random.default_rng(1)
    await write_matrix(dut, rand_matrix(rng), [17, -9, 33])
    frames = [rand_img(rng) for _ in range(2)]
    await run(b, frames)
    for f in range(2):
        assert b.out[f][1] == [s[0] for s in b.sent[f]], f"frame {f} not passed through"
    assert await axil_read(dut, FRAMES) == 2


@cocotb.test()
async def test_status_w1c_race(dut):
    """R11 (review 2026-12-17): STATUS write-1-to-clear in back-to-back bus cycles while frames start. A frame start
    in the clock of the clear must still set STATUS[0] (the clear used to win): checked in every such clock."""
    from status_race import hammer, start_watch, v
    b = await start(dut, gap=0.05, stall=0.05, blank=6)
    blk = dut.u_ccm
    stop = [False]
    hits = start_watch(dut.aclk, stop,
                       lambda: v(blk.wr_en) and v(blk.wr_idx) == 1 and v(blk.wr_data) & 1 and v(blk.fire) and
                       v(blk.in_sof),
                       lambda: v(blk.st_frame), "frame start in the clock of the STATUS clear lost")
    rng = random.Random(15)
    nrng = np.random.default_rng(15)
    quiet = [False]
    ham = cocotb.start_soon(hammer(lambda: axil_write(dut, STATUS, 1), quiet, dut.aclk, rng))
    frames = [rand_img(nrng) for _ in range(48)]
    await run(b, frames)
    quiet[0] = True
    await ham
    stop[0] = True
    n = await hits
    dut._log.info(f"{n} frame starts in the clock of a STATUS clear")
    assert n > 0, "no frame start met a STATUS clear: R11 not exercised"
    assert await axil_read(dut, FRAMES) == 48


@cocotb.test()
async def test_identity(dut):
    """BYPASS off, identity matrix: pixels unchanged, padding bits zeroed."""
    b = await start(dut, rand_pad=True)
    await axil_write(dut, BYPASS, 0)
    if CAL:
        await write_matrix(dut, IDENT, ZERO3)       # the reset matrix is not identity here
    rng = np.random.default_rng(2)
    frames = [edge_img(rng) for _ in range(2)]
    await run(b, frames)
    for f in range(2):
        check(b, f, frames, IDENT, ZERO3, "identity")


@cocotb.test()
async def test_random_matrices(dut):
    """Random matrices (negative coefficients, offsets), committed between frames: bit-exact, both clamps."""
    b = await start(dut)
    await axil_write(dut, BYPASS, 0)
    rng = np.random.default_rng(3)
    cases = [(rand_matrix(rng, span=3.0), rng.integers(-300, 300, size=3).tolist()) for _ in range(3)]
    cases.append(([[0x7FFF, -0x8000, 0x7FFF], [-0x8000, 0x7FFF, -0x8000], [0x7FFF, 0x7FFF, 0x7FFF]],
                  [2047, -2048, 0]))                       # coefficient and offset extremes
    cases.append((rand_matrix(rng, span=1.0, rows_to_one=True), ZERO3))    # a realistic CCM
    for m, off in cases:
        await write_matrix(dut, m, off)
        frames = [edge_img(rng)]
        b.out, b.sent = [], []
        await run(b, frames)
        check(b, 0, frames, m, off, f"matrix {m} offsets {off}")
        for r in range(3):
            for c in range(3):
                assert sext(await axil_read(dut, CUR_M + 4 * (3 * r + c)), 32) == m[r][c]
            assert sext(await axil_read(dut, CUR_OFF + 4 * r), 32) == off[r]


@cocotb.test()
async def test_neutral_rows(dut):
    """Rows summing to 1.0 keep greys grey (R = G = B in, R = G = B out)."""
    b = await start(dut)
    await axil_write(dut, BYPASS, 0)
    m = [[1700, -500, -176], [-300, 1500, -176], [-60, -600, 1684]]       # rows sum to 1024
    await write_matrix(dut, m, ZERO3)
    rng = np.random.default_rng(4)
    grey = rng.integers(0, PMAX + 1, size=(H, W, 1)).repeat(3, axis=2)
    await run(b, [grey])
    got = b.out[0][0]
    assert np.array_equal(got[..., 0], got[..., 1]) and np.array_equal(got[..., 1], got[..., 2])
    check(b, 0, [grey], m, ZERO3, "neutral rows")


@cocotb.test()
async def test_commit_at_frame_start(dut):
    """A commit inside a frame takes effect with the next frame; writes without COMMIT do nothing."""
    b = await start(dut)
    await axil_write(dut, BYPASS, 0)
    rng = np.random.default_rng(5)
    ma, mb, mc = (rand_matrix(rng, span=2.0) for _ in range(3))
    oa, ob = [5, -5, 10], [-40, 20, 0]
    await write_matrix(dut, ma, oa)
    frames = [rand_img(rng) for _ in range(4)]

    async def writer():
        while not (b.in_frame == 1 and b.in_beat >= (W // PPC) * H // 2):
            await RisingEdge(dut.aclk)
        await write_matrix(dut, mb, ob)                    # middle of frame 1
        while not (b.in_frame == 3 and b.in_beat >= 3):
            await RisingEdge(dut.aclk)
        await write_matrix(dut, mc, ZERO3, commit=False)   # inside frame 3, no commit

    w = cocotb.start_soon(writer())
    await run(b, frames)
    await w
    check(b, 0, frames, ma, oa, "before the commit")
    check(b, 1, frames, ma, oa, "frame of the commit")
    check(b, 2, frames, mb, ob, "after the commit")
    check(b, 3, frames, mb, ob, "writes without commit")
    assert await axil_read(dut, COMMIT) == 0


@cocotb.test()
async def test_enable(dut):
    """ENABLE = 0 gives the identity matrix from the next frame, ENABLE = 1 the committed one again."""
    b = await start(dut)
    await axil_write(dut, BYPASS, 0)
    rng = np.random.default_rng(6)
    m, off = rand_matrix(rng, span=2.0), [30, 0, -30]
    await write_matrix(dut, m, off)
    frames = [rand_img(rng) for _ in range(3)]

    async def writer():
        while b.in_frame < 1:
            await RisingEdge(dut.aclk)
        await axil_write(dut, CTRL, 0)                     # during frame 1's blanking or start
        while b.in_frame < 2:
            await RisingEdge(dut.aclk)
        await axil_write(dut, CTRL, 1)

    w = cocotb.start_soon(writer())
    b.blank = 400
    await run(b, frames)
    await w
    check(b, 0, frames, m, off, "enabled")
    check(b, 1, frames, IDENT, ZERO3, "disabled")
    check(b, 2, frames, m, off, "enabled again")


@cocotb.test()
async def test_bypass_switch(dut):
    """BYPASS set or cleared inside a frame switches at the next frame start, never mid-frame."""
    b = await start(dut, rand_pad=True)
    await axil_write(dut, BYPASS, 0)
    rng = np.random.default_rng(7)
    m = rand_matrix(rng, span=2.0, rows_to_one=True)
    await write_matrix(dut, m, ZERO3)
    frames = [rand_img(rng) for _ in range(3)]

    async def writer():
        while not (b.in_frame == 0 and b.in_beat >= 5):
            await RisingEdge(dut.aclk)
        await axil_write(dut, BYPASS, 1)
        while not (b.in_frame == 1 and b.in_beat >= 5):
            await RisingEdge(dut.aclk)
        await axil_write(dut, BYPASS, 0)

    w = cocotb.start_soon(writer())
    await run(b, frames)
    await w
    check(b, 0, frames, m, ZERO3, "processed frame")
    assert b.out[1][1] == [s[0] for s in b.sent[1]], "frame 1 not raw"
    check(b, 2, frames, m, ZERO3, "processed again")
