# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""cocotb tests for d9isp_awb + d9isp_ae (tb_d9isp.v).

Frames are small Bayer images (W x H, RAW10, PPC pixels per beat) driven with
random input gaps and random output back-pressure. d9isp_ae's sensor requests are
answered by Kernel, a stand-in for the d9isp-ae Linux driver and the sensor.
"""
import os
import random

import numpy as np
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, Lock, ReadOnly, RisingEdge

PPC = int(os.environ.get("ISP_PPC", "2"))
BPC = 10
PMAX = (1 << BPC) - 1
ONE = 0x400

W, H = 64, 12

# register offsets
AWB_CTRL, AWB_STATUS, AWB_BLACK, AWB_THRESH, AWB_SPEED, AWB_GLIM = 0x00, 0x04, 0x08, 0x0C, 0x10, 0x14
AWB_MAN_R, AWB_MAN_G, AWB_MAN_B = 0x18, 0x1C, 0x20
AWB_CUR_R, AWB_CUR_G, AWB_CUR_B = 0x24, 0x28, 0x2C
AWB_MINCNT, AWB_MEAN_R, AWB_MEAN_G, AWB_MEAN_B = 0x38, 0x40, 0x44, 0x48
AWB_FRAMES, AWB_SIZE, AWB_ID = 0x58, 0x5C, 0x7C

AE_CTRL, AE_STATUS, AE_TARGET, AE_LOOP, AE_DGLIM, AE_LLIM = 0x00, 0x04, 0x08, 0x0C, 0x10, 0x14
AE_MAN_DG, AE_MAN_LINES, AE_SAT, AE_MINCNT = 0x18, 0x1C, 0x20, 0x38
AE_MEAN, AE_COUNT, AE_SATCNT, AE_CUR_DG, AE_CUR_LINES, AE_EXP = 0x40, 0x44, 0x48, 0x4C, 0x50, 0x54
AE_FRAMES, AE_REQ_STAT, AE_SIZE, AE_ID = 0x58, 0x5C, 0x60, 0x7C
AE_AGLIM, AE_MAN_AG, AE_CUR_AG = 0x3C, 0x68, 0x6C
AE_REQ, AE_REQ_AG, AE_APPLY, AE_REQ_TMO, AE_SYNC = 0x2C, 0x30, 0x34, 0x64, 0x70
AWB_BYPASS = AE_BYPASS = 0x78        # [0] requested, [8] in effect for the current frame

# AE CTRL bits
EN, AUTO, SENSOR, REQ_IRQ, IRQ, AGAIN = 0x01, 0x02, 0x04, 0x08, 0x10, 0x40
DRV = SENSOR | REQ_IRQ | IRQ         # what the driver switches on at probe (with AGAIN)


def again_of(code):
    """AR1335 global_gain analog part: 2^(c-1) * (1 + f/16); 0 = never written (1.0)."""
    c, f = (code >> 4) & 7, code & 15
    if code == 0 or c == 0:
        return 1.0
    return (1 << (c - 1)) * (1 + f / 16)


def ar1335_code(a_q10):
    """d9isp-ae, AR1335: analog gain code {coarse, fine} for a gain (Q6.10), rounded down; below 1.0 = 1.0."""
    a = a_q10
    if a >= 0x1000:
        c, f = 3, min((a - 0x1000) >> 8, 15)
    elif a >= 0x800:
        c, f = 2, (a - 0x800) >> 7
    elif a >= 0x400:
        c, f = 1, (a - 0x400) >> 6
    else:
        c, f = 1, 0
    return (c << 4) | f


def ar1335_q10(code):
    return (ONE + 64 * (code & 15)) << (((code >> 4) & 7) - 1)


def sony_again_of(code):
    """Sony / SMIA analogue gain (IMX519 0x0204): 1024 / (1024 - code)."""
    return 1024 / (1024 - code)


def sony_code(a_q10):
    """d9isp-ae, Sony: code and gain (Q6.10, rounded down) for a wanted gain (Q6.10)."""
    a = max(a_q10, ONE)
    d = min(max(-(-(1 << 20) // a), 64), 1024)          # ceil(2^20 / a) within 64..1024
    return 1024 - d, (1 << 20) // d


# --------------------------------------------------------------------------- AXI-Lite
_axil_lock = None           # the test and the Kernel model share the AXI-Lite ports


async def axil_write(dut, pfx, addr, data):
    async with _axil_lock:
        s = lambda n: getattr(dut, f"{pfx}_{n}")
        s("awaddr").value = addr
        s("awvalid").value = 1
        s("wdata").value = data & 0xFFFFFFFF
        s("wstrb").value = 0xF
        s("wvalid").value = 1
        s("bready").value = 1
        while True:
            await ReadOnly()
            hs = int(s("awready").value)
            await RisingEdge(dut.aclk)
            if hs:
                break
        s("awvalid").value = 0
        s("wvalid").value = 0
        while True:
            await ReadOnly()
            hs = int(s("bvalid").value)
            await RisingEdge(dut.aclk)
            if hs:
                break


async def axil_read(dut, pfx, addr):
    async with _axil_lock:
        s = lambda n: getattr(dut, f"{pfx}_{n}")
        s("araddr").value = addr
        s("arvalid").value = 1
        s("rready").value = 1
        while True:
            await ReadOnly()
            hs = int(s("arready").value)
            await RisingEdge(dut.aclk)
            if hs:
                break
        s("arvalid").value = 0
        while True:
            await ReadOnly()
            if int(s("rvalid").value):
                v = int(s("rdata").value)
                await RisingEdge(dut.aclk)
                return v
            await RisingEdge(dut.aclk)


# --------------------------------------------------------------------------- sensor + Linux driver model
class Kernel:
    """Stand-in for the d9isp-ae driver and the sensor behind it. On the AE interrupt it reads the request,
    clamps the lines to the sensor's exposure range [lmin, lmax], rounds the analog gain down to a sensor code,
    answers through APPLY and then 'sets' both on the sensor (lines, code). On the frame interrupt (CTRL.IRQ) it
    acknowledges it and, like the driver, writes the AE's line limits (LLIM) when the exposure range changed (mode
    change) and SYNC when the sensor's values are not the ones it last told the AE (e.g. the sensor driver clamped
    the exposure). Gain limits and the values in effect at sync() (probe)."""

    def __init__(self, dut, kind="ar1335", lmin=8, lmax=2000, lines=1000, latency=(20, 1500)):
        self.dut = dut
        self.kind = kind
        self.lmin, self.lmax = lmin, lmax
        self.lines = min(max(lines, lmin), lmax)
        self.code = 0x10 if kind == "ar1335" else 0
        self.latency = latency
        self.applies = 0
        self.syncs = 0
        self.told = None            # (lines, code) the AE last got from APPLY or SYNC
        self.llim = None
        self.task = None

    def gain_q10(self, code):
        return ar1335_q10(code) if self.kind == "ar1335" else (1 << 20) // (1024 - code)

    def code_of(self, a_q10):
        return ar1335_code(a_q10) if self.kind == "ar1335" else sony_code(a_q10)[0]

    def again(self, code=None):
        """exact analog gain of a code (image model)"""
        code = self.code if code is None else code
        return again_of(code) if self.kind == "ar1335" else sony_again_of(code)

    async def limits(self):
        llim = (self.lmax << 16) | self.lmin
        if llim != self.llim:
            await axil_write(self.dut, "ae", AE_LLIM, llim)
            self.llim = llim

    async def sync(self, gain_limits=True):
        """probe: line limits, gain limits, the sensor's values in effect (SYNC)"""
        await self.limits()
        if gain_limits:
            lo, hi = (0x10, 0x3F) if self.kind == "ar1335" else (0, 960)
            await axil_write(self.dut, "ae", AE_AGLIM, (self.gain_q10(hi) << 16) | self.gain_q10(lo))
        await axil_write(self.dut, "ae", AE_SYNC, self.lines | (self.gain_q10(self.code) << 16))
        self.told = (self.lines, self.code)

    async def run(self):
        d = self.dut
        while True:
            await RisingEdge(d.aclk)
            if not int(d.ae_irq.value):
                continue
            await ClockCycles(d.aclk, random.randint(*self.latency))
            st = await axil_read(d, "ae", AE_STATUS)
            req = await axil_read(d, "ae", AE_REQ)
            if not req >> 31 and not st & 1:
                continue
            if st & 1:
                await axil_write(d, "ae", AE_STATUS, 1)             # frame interrupt: acknowledge
            await self.limits()
            if req >> 31:
                lines = min(max(req & 0xFFFF, self.lmin), self.lmax)
                code = self.code
                if (req >> 16) & 1:
                    code = self.code_of(await axil_read(d, "ae", AE_REQ_AG) & 0xFFFF)
                await axil_write(d, "ae", AE_APPLY, lines | (self.gain_q10(code) << 16))
                self.lines, self.code = lines, code
                self.told = (lines, code)
                self.applies += 1
            elif self.told != (self.lines, self.code):
                await axil_write(d, "ae", AE_SYNC, self.lines | (self.gain_q10(self.code) << 16))
                self.told = (self.lines, self.code)
                self.syncs += 1

    def start(self):
        self.task = cocotb.start_soon(self.run())
        return self

    def stop(self):
        if self.task:
            self.task.cancel()
            self.task = None


# --------------------------------------------------------------------------- model
def bayer_color(h, w, phase):
    y = np.arange(h)[:, None] & 1
    x = np.arange(w)[None, :] & 1
    return (((y ^ (phase >> 1)) & 1) << 1) | ((x ^ (phase & 1)) & 1)    # 0 R, 1 Gr, 2 Gb, 3 B


def model(raw, phase, black, g_r, g_g, g_b, dg):
    col = bayer_color(*raw.shape, phase)
    g = np.choose(col, [g_r, g_g, g_g, g_b]).astype(np.int64)
    p = np.maximum(raw.astype(np.int64) - black, 0)
    p = np.minimum((p * g + 512) >> 10, PMAX)
    p = np.minimum((p * dg + 512) >> 10, PMAX)
    return p


def channel_means(img, phase):
    col = bayer_color(*img.shape, phase)
    return [img[col == 0].mean(), img[(col == 1) | (col == 2)].mean(), img[col == 3].mean()]


# --------------------------------------------------------------------------- stream bench
class Bench:
    def __init__(self, dut, gap=0.1, stall=0.2, blank=200):
        self.dut = dut
        self.gap = gap
        self.stall = stall
        self.blank = blank
        self.meta = []          # per input frame: dict of gains in effect
        self.out = []           # output frames (numpy)
        self.tdest = 0x2B

    async def reset(self):
        d = self.dut
        d.s_tvalid.value = 0
        d.s_tdata.value = 0
        d.s_tuser.value = 0
        d.s_tlast.value = 0
        d.s_tdest.value = 0
        d.m_tready.value = 1
        for p in ("awb", "ae"):
            for n in ("awvalid", "wvalid", "arvalid"):
                getattr(d, f"{p}_{n}").value = 0
            getattr(d, f"{p}_bready").value = 1
            getattr(d, f"{p}_rready").value = 1
        d.aresetn.value = 0
        await ClockCycles(d.aclk, 10)
        d.aresetn.value = 1
        await ClockCycles(d.aclk, 5)

    async def meta_watch(self):
        """Record the gains each block latched for every frame (one cycle after the
        SOF beat is accepted at that block's input)."""
        d = self.dut
        awb_m, ae_m = [], []
        self.meta = []
        pend_awb = pend_ae = False
        while True:
            await ReadOnly()
            if pend_awb:
                awb_m.append(dict(g_r=int(d.u_awb.act_r.value), g_g=int(d.u_awb.act_g.value),
                                  g_b=int(d.u_awb.act_b.value), black=int(d.u_awb.act_black.value),
                                  phase=int(d.u_awb.act_bayer.value),
                                  byp_awb=int(d.u_awb.act_bypass.value)))
            if pend_ae:
                ae_m.append((int(d.u_ae.act_dg.value), int(d.u_ae.act_bypass.value)))
            n = min(len(awb_m), len(ae_m))
            while len(self.meta) < n:
                m = dict(awb_m[len(self.meta)])
                m["dg"], m["byp_ae"] = ae_m[len(self.meta)]
                self.meta.append(m)
            pend_awb = bool(int(d.u_awb.fire.value) and int(d.u_awb.in_sof.value))
            pend_ae = bool(int(d.u_ae.fire.value) and int(d.u_ae.in_sof.value))
            await RisingEdge(d.aclk)

    async def drive(self, gen, nframes):
        """gen(frame_index) -> HxW raw frame"""
        d = self.dut
        for f in range(nframes):
            raw = gen(f)
            h, w = raw.shape
            beats = []
            for y in range(h):
                for x in range(0, w, PPC):
                    v = 0
                    for k in range(PPC):
                        v |= int(raw[y, x + k]) << (k * BPC)
                    beats.append((v, int(y == 0 and x == 0), int(x == w - PPC)))
            i = 0
            while i < len(beats):
                valid = random.random() >= self.gap
                if valid:
                    v, u, l = beats[i]
                    d.s_tdata.value = v
                    d.s_tuser.value = u
                    d.s_tlast.value = l
                    d.s_tdest.value = self.tdest
                d.s_tvalid.value = int(valid)
                await ReadOnly()
                acc = valid and int(d.s_tready.value)
                await RisingEdge(d.aclk)
                if acc:
                    i += 1
            d.s_tvalid.value = 0
            await ClockCycles(d.aclk, self.blank)

    async def monitor(self, nframes, w=W, h=H):
        d = self.dut
        for _ in range(nframes):
            img = np.zeros((h, w), dtype=np.int64)
            x = y = 0
            while y < h:
                if not int(d.m_tvalid.value):
                    d.m_tready.value = 1
                    await RisingEdge(d.m_tvalid)
                d.m_tready.value = int(random.random() >= self.stall)
                await ReadOnly()
                take = int(d.m_tvalid.value) and int(d.m_tready.value)
                if take:
                    v = int(d.m_tdata.value)
                    u = int(d.m_tuser.value)
                    l = int(d.m_tlast.value)
                    assert int(d.m_tdest.value) == self.tdest, "TDEST not passed through"
                    assert u == int(x == 0 and y == 0), f"TUSER(SOF) wrong at ({x},{y})"
                    assert l == int(x == w - PPC), f"TLAST wrong at ({x},{y})"
                    for k in range(PPC):
                        img[y, x + k] = (v >> (k * BPC)) & PMAX
                    assert (v >> (PPC * BPC)) == 0, "padding bits not zero"
                    x += PPC
                    if x == w:
                        x = 0
                        y += 1
                await RisingEdge(d.aclk)
            self.out.append(img)
        d.m_tready.value = 1


async def start(dut, keep_bypass=False, **kw):
    global _axil_lock
    _axil_lock = Lock()
    cocotb.start_soon(Clock(dut.aclk, 10, unit="ns").start())
    b = Bench(dut, **kw)
    await b.reset()
    if not keep_bypass:
        # both blocks come out of reset bypassed (BYPASS_DEFAULT = 1); processing tests turn it off
        await axil_write(dut, "awb", AWB_BYPASS, 0)
        await axil_write(dut, "ae", AE_BYPASS, 0)
    return b


async def run_frames(b, gen, n):
    mon = cocotb.start_soon(b.monitor(n))
    meta = cocotb.start_soon(b.meta_watch())
    await b.drive(gen, n)
    await mon
    meta.cancel()


def rand_frame(rng, lo=0, hi=PMAX + 1):
    return rng.integers(lo, hi, size=(H, W))


def sensor_gen(rng, k, scene, hist):
    """frames of a sensor whose lines / analog gain show 2 frames after they were set"""
    def gen(f):
        hist.append((k.lines, k.code))
        lines, code = hist[-2] if len(hist) >= 2 else hist[-1]
        base = rng.uniform(0.6, 1.4, size=(H, W)) * scene["k"] * lines * k.again(code)
        return np.clip(np.round(base), 0, PMAX).astype(np.int64)
    return gen


async def ae_loop_setup(dut):
    await axil_write(dut, "awb", AWB_CTRL, 0b0110)              # AWB off
    await axil_write(dut, "ae", AE_MINCNT, 16)
    await axil_write(dut, "ae", AE_TARGET, (4 << 16) | 256)
    await axil_write(dut, "ae", AE_LOOP, (2 << 16) | (1 << 8) | 1)   # delay 2, speed 1/2


async def wait_idle_request(dut, cycles=60000):
    """until no request is pending and the control FSM is idle, for 64 clocks in a row (a manual request is
    posted within a few clocks of the setting)"""
    quiet = 0
    for _ in range(cycles):
        await RisingEdge(dut.aclk)
        idle = not int(dut.u_ae.rq_pend.value) and int(dut.u_ae.fst.value) == 0
        quiet = quiet + 1 if idle else 0
        if quiet >= 64:
            return
    assert False, "sensor request still pending"


# --------------------------------------------------------------------------- tests
@cocotb.test()
async def test_ids_and_bypass(dut):
    """IDs read back; with both blocks disabled the stream passes unchanged."""
    b = await start(dut)
    assert await axil_read(dut, "awb", AWB_ID) == 0x41574231
    assert await axil_read(dut, "ae", AE_ID) == 0x41455F32
    await axil_write(dut, "awb", AWB_CTRL, 0b0110)     # disabled, auto, bayer GRBG
    await axil_write(dut, "ae", AE_CTRL, 0b0010)       # disabled, auto
    rng = np.random.default_rng(1)
    frames = [rand_frame(rng) for _ in range(3)]
    await run_frames(b, lambda f: frames[f], 3)
    for f in range(3):
        assert np.array_equal(b.out[f], frames[f]), f"frame {f} differs in bypass"
    size = await axil_read(dut, "awb", AWB_SIZE)
    assert size == (H << 16) | W, hex(size)


@cocotb.test()
async def test_manual_gains_exact(dut):
    """Manual WB gains + black level + manual digital gain match the bit-exact model,
    gain changes take effect only on frame boundaries."""
    b = await start(dut, gap=0.3, stall=0.3)
    rng = np.random.default_rng(2)
    await axil_write(dut, "awb", AWB_BLACK, 16)
    await axil_write(dut, "awb", AWB_MAN_R, 0x600)      # 1.5
    await axil_write(dut, "awb", AWB_MAN_G, 0x400)
    await axil_write(dut, "awb", AWB_MAN_B, 0x900)      # 2.25
    await axil_write(dut, "awb", AWB_CTRL, 0b0101)      # enable, manual, GRBG
    await axil_write(dut, "ae", AE_MAN_DG, 0x533)       # ~1.3
    await axil_write(dut, "ae", AE_CTRL, 0b0001)        # enable, manual

    frames = [rand_frame(rng) for _ in range(6)]

    async def changer():
        # change gains while frames stream (mid-frame writes must not tear a frame)
        for i in range(4):
            await ClockCycles(dut.aclk, 300 + 157 * i)
            await axil_write(dut, "awb", AWB_MAN_R, 0x300 + 0x123 * i)
            await axil_write(dut, "awb", AWB_CTRL, 0b0001 | ((i & 3) << 2))   # bayer phase too
            await axil_write(dut, "ae", AE_MAN_DG, 0x380 + 0x91 * i)

    ch = cocotb.start_soon(changer())
    await run_frames(b, lambda f: frames[f], 6)
    await ch
    assert len(b.meta) == 6
    for f in range(6):
        m = b.meta[f]
        exp = model(frames[f], m["phase"], m["black"], m["g_r"], m["g_g"], m["g_b"], m["dg"])
        bad = np.argwhere(exp != b.out[f])
        assert bad.size == 0, f"frame {f} meta {m}: {len(bad)} mismatches, first {bad[:3].tolist()}"


@cocotb.test()
async def test_wide_frame(dut):
    """16 MP line length (4656 pixels, a 4656 x 3496 sensor): manual gains exact, frame size registers."""
    b = await start(dut, gap=0.05, stall=0.1, blank=50)
    w, h = 4656, 3
    rng = np.random.default_rng(9)
    await axil_write(dut, "awb", AWB_BLACK, 16)
    await axil_write(dut, "awb", AWB_MAN_R, 0x600)
    await axil_write(dut, "awb", AWB_MAN_G, 0x400)
    await axil_write(dut, "awb", AWB_MAN_B, 0x900)
    await axil_write(dut, "awb", AWB_CTRL, 0b0101)      # enable, manual, GRBG
    await axil_write(dut, "ae", AE_MAN_DG, 0x533)
    await axil_write(dut, "ae", AE_CTRL, 0b0001)        # enable, manual
    frames = [rng.integers(0, PMAX + 1, size=(h, w)) for _ in range(2)]
    mon = cocotb.start_soon(b.monitor(2, w=w, h=h))
    meta = cocotb.start_soon(b.meta_watch())
    await b.drive(lambda f: frames[f], 2)
    await mon
    meta.cancel()
    for f in range(2):
        m = b.meta[f]
        exp = model(frames[f], m["phase"], m["black"], m["g_r"], m["g_g"], m["g_b"], m["dg"])
        bad = np.argwhere(exp != b.out[f])
        assert bad.size == 0, f"frame {f}: {len(bad)} mismatches, first {bad[:3].tolist()}"
    assert await axil_read(dut, "awb", AWB_SIZE) == (h << 16) | w
    assert await axil_read(dut, "ae", AE_SIZE) == (h << 16) | w


@cocotb.test()
async def test_awb_gray_world(dut):
    """Gray scene with a colour cast and a sensor pedestal: AWB converges to equal channel means."""
    b = await start(dut, gap=0.05, stall=0.05, blank=50)
    rng = np.random.default_rng(3)
    phase, ped = 1, 40
    cast = [0.55, 1.0, 1.0, 0.72]                    # R, Gr, Gb, B response
    col = bayer_color(H, W, phase)
    base = rng.uniform(80, 600, size=(H, W))
    raw = np.clip(np.round(base * np.choose(col, cast)) + ped, 0, PMAX).astype(np.int64)
    # a few saturated pixels must be excluded from the statistics
    raw[3, 5] = raw[7, 20] = raw[0, 1] = PMAX
    inc = (raw >= 8) & (raw <= PMAX - 24)
    m = [(raw - ped)[(c_mask) & inc].mean() for c_mask in (col == 0, (col == 1) | (col == 2), col == 3)]
    ideal_r, ideal_b = m[1] / m[0], m[1] / m[2]

    await axil_write(dut, "awb", AWB_BLACK, ped)
    await axil_write(dut, "awb", AWB_MINCNT, 16)
    await axil_write(dut, "awb", AWB_SPEED, 1)
    await axil_write(dut, "awb", AWB_CTRL, 0b0111)      # enable, auto, GRBG
    await axil_write(dut, "ae", AE_CTRL, 0b0010)        # AE off
    await run_frames(b, lambda f: raw, 25)
    g_r = await axil_read(dut, "awb", AWB_CUR_R) / ONE
    g_b = await axil_read(dut, "awb", AWB_CUR_B) / ONE
    dut._log.info(f"AWB gains R {g_r:.4f} B {g_b:.4f} (ideal {ideal_r:.4f} {ideal_b:.4f})")
    assert abs(g_r / ideal_r - 1) < 0.005 and abs(g_b / ideal_b - 1) < 0.005
    mg = await axil_read(dut, "awb", AWB_MEAN_G) / 256
    assert abs(mg - m[1]) < 0.01, (mg, m[1])
    # output: last frame bit-exact against the model with the gains in effect
    mt = b.meta[-1]
    exp = model(raw, mt["phase"], mt["black"], mt["g_r"], mt["g_g"], mt["g_b"], mt["dg"])
    assert np.array_equal(exp, b.out[-1])
    r, g, bl = [b.out[-1][cm & inc].mean() for cm in (col == 0, (col == 1) | (col == 2), col == 3)]
    dut._log.info(f"output means R {r:.1f} G {g:.1f} B {bl:.1f}")
    assert abs(r / g - 1) < 0.01 and abs(bl / g - 1) < 0.01


@cocotb.test()
async def test_ae_digital(dut):
    """AE without sensor control: digital gain brings the mean to TARGET for dark and bright scenes."""
    b = await start(dut, gap=0.05, stall=0.05, blank=50)
    rng = np.random.default_rng(4)
    scale = {"s": 0.25}

    def gen(f):
        base = rng.uniform(0.3, 1.7, size=(H, W)) * 240 * scale["s"]
        return np.clip(np.round(base), 0, PMAX).astype(np.int64)

    await axil_write(dut, "awb", AWB_CTRL, 0b0110)      # AWB off
    await axil_write(dut, "ae", AE_MINCNT, 16)
    await axil_write(dut, "ae", AE_TARGET, (4 << 16) | 256)
    await axil_write(dut, "ae", AE_LOOP, 1)             # speed 1/2, every frame
    await axil_write(dut, "ae", AE_CTRL, EN | AUTO | IRQ)
    await run_frames(b, gen, 20)
    mean = b.out[-1].mean()
    dg = await axil_read(dut, "ae", AE_CUR_DG) / ONE
    dut._log.info(f"dark scene: dgain {dg:.3f}, output mean {mean:.1f}")
    assert abs(mean - 256) < 256 * 0.04
    assert int(dut.ae_irq.value) == 1
    await axil_write(dut, "ae", AE_STATUS, 1)            # W1C; set again by the next frame
    await RisingEdge(dut.aclk)
    await ReadOnly()
    assert int(dut.ae_irq.value) == 0
    await RisingEdge(dut.aclk)
    assert (await axil_read(dut, "ae", AE_REQ_STAT)) == 0, "sensor request without SENSOR"

    scale["s"] = 2.2                                     # bright scene -> gain < 1
    b.out.clear()
    await run_frames(b, gen, 20)
    mean = b.out[-1].mean()
    dg = await axil_read(dut, "ae", AE_CUR_DG) / ONE
    dut._log.info(f"bright scene: dgain {dg:.3f}, output mean {mean:.1f}")
    assert dg < 1.0
    assert abs(mean - 256) < 256 * 0.04


@cocotb.test()
async def test_ae_limits(dut):
    """AE without sensor control against its gain limits (DGLIM): a scene too dark for DGMAX ends at exactly DGMAX,
    one too bright for DGMIN at exactly DGMIN (the clamps of E in F_CLO / F_CHI; without SENSOR, E is the gain),
    and the output is the model with that gain; limits changed while running take effect at the next update."""
    b = await start(dut, gap=0.05, stall=0.05, blank=50)
    rng = np.random.default_rng(14)
    scale = {"s": 0.05}

    def gen(f):
        base = rng.uniform(0.5, 1.5, size=(H, W)) * 240 * scale["s"]
        return np.clip(np.round(base), 0, PMAX).astype(np.int64)

    dgmin, dgmax = 0x300, 0x800                          # 0.75 .. 2.0
    await axil_write(dut, "awb", AWB_CTRL, 0b0110)      # AWB off
    await axil_write(dut, "ae", AE_MINCNT, 16)
    await axil_write(dut, "ae", AE_TARGET, (4 << 16) | 256)
    await axil_write(dut, "ae", AE_DGLIM, (dgmax << 16) | dgmin)
    await axil_write(dut, "ae", AE_LOOP, 1)             # speed 1/2, every frame
    await axil_write(dut, "ae", AE_CTRL, EN | AUTO)
    frames = []

    def keep(f):
        frames.append(gen(f))
        return frames[-1]

    await run_frames(b, keep, 15)                       # needs ~20x: ends at DGMAX
    dg = await axil_read(dut, "ae", AE_CUR_DG)
    dut._log.info(f"dark scene: dgain 0x{dg:X} (DGMAX 0x{dgmax:X}), output mean {b.out[-1].mean():.1f}")
    assert dg == dgmax, hex(dg)
    m = b.meta[-1]
    assert m["dg"] == dgmax
    exp = model(frames[-1], m["phase"], m["black"], m["g_r"], m["g_g"], m["g_b"], m["dg"])
    assert np.array_equal(exp, b.out[-1])

    dgmax2 = 0x600                                       # lower DGMAX while at the limit
    await axil_write(dut, "ae", AE_DGLIM, (dgmax2 << 16) | dgmin)
    b.out.clear()
    await run_frames(b, keep, 4)
    dg = await axil_read(dut, "ae", AE_CUR_DG)
    assert dg == dgmax2, hex(dg)

    scale["s"] = 3.0                                     # needs ~0.35x: ends at DGMIN
    b.out.clear()
    await run_frames(b, keep, 15)
    dg = await axil_read(dut, "ae", AE_CUR_DG)
    dut._log.info(f"bright scene: dgain 0x{dg:X} (DGMIN 0x{dgmin:X}), output mean {b.out[-1].mean():.1f}")
    assert dg == dgmin, hex(dg)
    m = b.meta[-1]
    exp = model(frames[-1], m["phase"], m["black"], m["g_r"], m["g_g"], m["g_b"], m["dg"])
    assert np.array_equal(exp, b.out[-1])


@cocotb.test()
async def test_ae_sensor_lines(dut):
    """AE with sensor integration time: requests answered by the driver model, sensor with 2-frame latency;
    converges with residual digital gain ~1.0, the lines in effect are the sensor's."""
    b = await start(dut, gap=0.02, stall=0.02, blank=3000)
    rng = np.random.default_rng(5)
    k = Kernel(dut, lines=1000)
    hist = []
    await ae_loop_setup(dut)
    await k.sync(gain_limits=False)
    k.start()
    await axil_write(dut, "ae", AE_CTRL, EN | AUTO | DRV)
    await run_frames(b, sensor_gen(rng, k, {"k": 0.75}, hist), 45)      # target 256 -> ~341 lines
    await wait_idle_request(dut)
    lines = await axil_read(dut, "ae", AE_CUR_LINES)
    dg = await axil_read(dut, "ae", AE_CUR_DG) / ONE
    st = await axil_read(dut, "ae", AE_REQ_STAT)
    mean = b.out[-1].mean()
    dut._log.info(f"sensor lines {lines} (model {k.lines}), dgain {dg:.3f}, mean {mean:.1f}, "
                  f"requests {st & 0xFFFF} answered {k.applies} lapsed {(st >> 16) & 0xFF}")
    k.stop()
    assert (st >> 16) == 0, "lapsed requests"
    assert (st & 0xFFFF) == k.applies > 0
    assert k.lines == lines
    assert 300 < lines < 390
    assert 0.99 <= dg < 1.02
    assert abs(mean - 256) < 256 * 0.05


@cocotb.test()
async def test_ae_request_protocol(dut):
    """Request registers and interrupt: REQ pending with lines / gain flag, REQ_AGAIN, interrupt only with
    REQ_IRQ, APPLY answers it (values in effect = the answer, not the request); without an answer the request
    lapses after REQ_TMO frames (STATUS.TMO, REQ_STAT) and counts as applied; APPLY without a request sets the
    values in effect."""
    b = await start(dut, gap=0.02, stall=0.02, blank=500)
    rng = np.random.default_rng(10)
    await ae_loop_setup(dut)
    await axil_write(dut, "ae", AE_LLIM, (2000 << 16) | 8)
    await axil_write(dut, "ae", AE_AGLIM, (0x1F00 << 16) | ONE)
    await axil_write(dut, "ae", AE_APPLY, 1000 | (ONE << 16))
    await RisingEdge(dut.aclk)
    assert await axil_read(dut, "ae", AE_CUR_LINES) == 1000
    assert await axil_read(dut, "ae", AE_REQ_TMO) == 8                 # out of reset
    await axil_write(dut, "ae", AE_REQ_TMO, 3)

    # manual request, no REQ_IRQ: pending, no interrupt
    await axil_write(dut, "ae", AE_MAN_LINES, 600)
    await axil_write(dut, "ae", AE_MAN_AG, 0x0B40)
    await axil_write(dut, "ae", AE_CTRL, EN | SENSOR | AGAIN)
    await ClockCycles(dut.aclk, 10)
    req = await axil_read(dut, "ae", AE_REQ)
    assert req == (1 << 31) | (1 << 16) | 600, hex(req)
    assert await axil_read(dut, "ae", AE_REQ_AG) == 0x0B40
    assert (await axil_read(dut, "ae", AE_STATUS)) & 0b100
    assert int(dut.ae_irq.value) == 0
    await axil_write(dut, "ae", AE_CTRL, EN | SENSOR | AGAIN | REQ_IRQ)
    await ClockCycles(dut.aclk, 2)
    assert int(dut.ae_irq.value) == 1
    # the answer: lines clamped, gain rounded (AR1335 2.75 for 2.8125)
    await axil_write(dut, "ae", AE_APPLY, 590 | (0x0B00 << 16))
    await ClockCycles(dut.aclk, 3)
    assert int(dut.ae_irq.value) == 0
    assert (await axil_read(dut, "ae", AE_REQ)) >> 31 == 0
    assert await axil_read(dut, "ae", AE_CUR_LINES) == 590
    assert await axil_read(dut, "ae", AE_CUR_AG) == 0x0B00
    assert await axil_read(dut, "ae", AE_APPLY) == (0x0B00 << 16) | 590
    await ClockCycles(dut.aclk, 50)
    assert (await axil_read(dut, "ae", AE_REQ_STAT)) == 1, "manual values re-requested"

    # a new manual value nobody answers: lapses after 3 frame starts
    await axil_write(dut, "ae", AE_MAN_LINES, 700)
    await run_frames(b, lambda f: rand_frame(rng), 2)
    assert (await axil_read(dut, "ae", AE_REQ)) >> 31 == 1
    assert int(dut.ae_irq.value) == 1
    # SYNC (the sensor's values, set by someone else) while the request is pending: values in effect, still pending
    await axil_write(dut, "ae", AE_SYNC, 650 | (0x0A00 << 16))
    await ClockCycles(dut.aclk, 3)
    assert await axil_read(dut, "ae", AE_CUR_LINES) == 650
    assert await axil_read(dut, "ae", AE_CUR_AG) == 0x0A00
    assert (await axil_read(dut, "ae", AE_REQ)) >> 31 == 1, "SYNC answered the request"
    await run_frames(b, lambda f: rand_frame(rng), 2)
    assert (await axil_read(dut, "ae", AE_REQ)) >> 31 == 0
    st = await axil_read(dut, "ae", AE_STATUS)
    assert st & 0b1000, f"STATUS {st:#x}: no TMO"
    assert await axil_read(dut, "ae", AE_REQ_STAT) == (1 << 16) | 2
    assert await axil_read(dut, "ae", AE_CUR_LINES) == 700
    assert await axil_read(dut, "ae", AE_CUR_AG) == 0x0B40              # the requested gain
    await axil_write(dut, "ae", AE_STATUS, 0b1000)
    assert not (await axil_read(dut, "ae", AE_STATUS)) & 0b1000

    # auto mode without an answer: the loop goes on with the requested values (dark scene: lines go up)
    await axil_write(dut, "ae", AE_CTRL, EN | AUTO | SENSOR | AGAIN | REQ_IRQ)
    await run_frames(b, lambda f: rand_frame(rng, 0, 64), 16)
    st = await axil_read(dut, "ae", AE_REQ_STAT)
    lines = await axil_read(dut, "ae", AE_CUR_LINES)
    dut._log.info(f"unanswered auto: requests {st & 0xFFFF}, lapsed {(st >> 16) & 0xFF}, lines {lines}")
    assert (st >> 16) >= 2 and lines > 700


@cocotb.test()
async def test_ae_analog_gain(dut):
    """Exposure beyond the line limit goes to sensor analog gain (AR1335 steps, rounded by the driver model), the
    remainder to digital gain; manual analog gain."""
    b = await start(dut, gap=0.02, stall=0.02, blank=3000)
    rng = np.random.default_rng(6)
    k = Kernel(dut, lmax=200, lines=1000)
    hist = []
    scene = {"k": 0.75}
    assert await axil_read(dut, "ae", AE_CTRL) == EN | AUTO | AGAIN      # out of reset
    assert await axil_read(dut, "ae", AE_AGLIM) == (0x1F00 << 16) | 0x0400
    await ae_loop_setup(dut)
    await k.sync()
    k.start()
    await axil_write(dut, "ae", AE_CTRL, EN | AUTO | DRV | AGAIN)

    async def check(label, a_lo, a_hi, d_lo, d_hi):
        await wait_idle_request(dut)
        lines = await axil_read(dut, "ae", AE_CUR_LINES)
        dg = await axil_read(dut, "ae", AE_CUR_DG) / ONE
        ag = await axil_read(dut, "ae", AE_CUR_AG)
        st = await axil_read(dut, "ae", AE_REQ_STAT)
        mean = b.out[-1].mean()
        dut._log.info(f"{label}: lines {lines}, analog {ag / ONE:.4f} (sensor code {k.code:#04x}), digital {dg:.4f}, "
                      f"mean {mean:.1f}, requests {st & 0xFFFF} lapsed {(st >> 16) & 0xFF}")
        assert (st >> 16) == 0, "lapsed requests"
        assert lines == 200 and k.lines == 200
        assert ag == ar1335_q10(k.code), "CUR_AGAIN is not the gain of the sensor's code"
        assert a_lo <= ag / ONE <= a_hi, ag / ONE
        assert d_lo <= dg <= d_hi, dg
        assert abs(mean - 256) < 256 * 0.05

    # needs L x A = 256 / 0.75 = 341 -> 200 lines, analog ~1.7 (fine steps of 1/16), digital ~1.0
    await run_frames(b, sensor_gen(rng, k, scene, hist), 45)
    await check("analog in range", 1.6, 1.75, 1.0, 1.0625 + 1 / ONE)

    # 6x darker: needs 2048 -> analog at its 7.75 limit, digital ~1.32 for the rest
    scene["k"] = 0.125
    b.out.clear()
    await run_frames(b, sensor_gen(rng, k, scene, hist), 30)
    await check("analog at max", 7.75, 7.75, 1.25, 1.40)
    assert k.code == 0x3F

    # manual: lines 180, analog 2.75 -> coarse 2, fine 6 -> code 0x26
    await axil_write(dut, "ae", AE_MAN_LINES, 180)
    await axil_write(dut, "ae", AE_MAN_AG, 0x0B00)
    await axil_write(dut, "ae", AE_CTRL, EN | DRV | AGAIN)
    await wait_idle_request(dut)
    assert (k.lines, k.code) == (180, 0x26), (k.lines, hex(k.code))
    assert await axil_read(dut, "ae", AE_CUR_AG) == 0x0B00
    assert await axil_read(dut, "ae", AE_CUR_LINES) == 180
    k.stop()


@cocotb.test()
async def test_ae_again_sony(dut):
    """IMX519 (driver model with the Sony code 1024 - ceil(2^20 / G), gain 1024 / (1024 - code) up to 16.0): residual
    digital gain ~1.0; at the 16.0 limit the rest is digital; manual analog gains."""
    b = await start(dut, gap=0.02, stall=0.02, blank=3000)
    rng = np.random.default_rng(7)
    k = Kernel(dut, kind="sony", lmax=200, lines=1000)
    hist = []
    scene = {"k": 0.75}
    await ae_loop_setup(dut)
    await k.sync()
    assert await axil_read(dut, "ae", AE_AGLIM) == (0x4000 << 16) | 0x0400
    k.start()
    await axil_write(dut, "ae", AE_CTRL, EN | AUTO | DRV | AGAIN)

    async def check(label, a_lo, a_hi, d_lo, d_hi):
        await wait_idle_request(dut)
        lines = await axil_read(dut, "ae", AE_CUR_LINES)
        dg = await axil_read(dut, "ae", AE_CUR_DG) / ONE
        agq = await axil_read(dut, "ae", AE_CUR_AG)
        st = await axil_read(dut, "ae", AE_REQ_STAT)
        mean = b.out[-1].mean()
        dut._log.info(f"{label}: lines {lines}, analog {agq / ONE:.4f} (code {k.code}, exact "
                      f"{sony_again_of(k.code):.4f}), digital {dg:.4f}, mean {mean:.1f}, requests {st & 0xFFFF}")
        assert (st >> 16) == 0, "lapsed requests"
        assert lines == 200 and k.lines == 200
        assert 0 <= k.code <= 960
        assert agq == (1 << 20) // (1024 - k.code), "CUR_AGAIN is not the gain of the code"
        assert a_lo <= agq / ONE <= a_hi, agq / ONE
        assert d_lo <= dg <= d_hi, dg
        assert abs(mean - 256) < 256 * 0.05

    # needs L x A = 341 -> 200 lines, analog ~1.7 in steps of ~0.2 %, digital ~1.0
    await run_frames(b, sensor_gen(rng, k, scene, hist), 45)
    await check("analog in range", 1.6, 1.8, 1.0, 1.01)

    # needs 25.6 x 200 lines: analog at 16.0 (code 960), digital ~1.6
    scene["k"] = 0.05
    b.out.clear()
    await run_frames(b, sensor_gen(rng, k, scene, hist), 40)
    await check("analog at max", 16.0, 16.0, 1.5, 1.7)
    assert k.code == 960

    # manual: analog 2.75 -> d = ceil(2^20 / 2816) = 373, code 651, gain 2^20 / 373 = 2811 / 1024; more values
    await axil_write(dut, "ae", AE_MAN_LINES, 150)
    await axil_write(dut, "ae", AE_CTRL, EN | DRV | AGAIN)
    for ag in (0x0B00, 0x0400, 0x0401, 0x0600, 0x0E66, 0x3FFF, 0x4000):
        code, agq = sony_code(ag)
        await axil_write(dut, "ae", AE_MAN_AG, ag)
        await ClockCycles(dut.aclk, 4)
        await wait_idle_request(dut)
        assert (k.lines, k.code) == (150, code), (hex(ag), k.lines, k.code, code)
        assert await axil_read(dut, "ae", AE_CUR_AG) == agq, hex(ag)
    assert sony_code(0x0B00) == (651, 2811)
    k.stop()


@cocotb.test()
async def test_ae_mode_change(dut):
    """The AE sits at its line limit (2000) with a little digital gain when the sensor's exposure range shrinks to
    150 (a mode change) and the sensor driver clamps the exposure: nothing makes the AE request anything (its own
    values did not change), so the driver model's frame interrupt does it, as d9isp-ae: new LINES_LIMIT and SYNC
    with the clamped lines. The AE recomputes E, settles at 150 lines with digital gain ~14. When the range grows
    again (value unchanged), the new limit alone makes the AE split E again: back to 2000 lines, same brightness."""
    b = await start(dut, gap=0.02, stall=0.02, blank=3000)
    rng = np.random.default_rng(11)
    k = Kernel(dut, lines=1000)
    hist = []
    scene = {"k": 0.12}                             # 2000 lines -> mean 240: lines at the limit, digital ~1.07
    await ae_loop_setup(dut)
    await k.sync(gain_limits=False)
    k.start()
    await axil_write(dut, "ae", AE_CTRL, EN | AUTO | DRV)

    async def state(label):
        await wait_idle_request(dut)
        lines = await axil_read(dut, "ae", AE_CUR_LINES)
        llim = await axil_read(dut, "ae", AE_LLIM) >> 16
        dg = await axil_read(dut, "ae", AE_CUR_DG) / ONE
        mean = b.out[-1].mean()
        dut._log.info(f"{label}: lines {lines} (sensor {k.lines}), LINES_LIMIT {llim}, dgain {dg:.3f}, mean {mean:.1f}, "
                      f"requests {k.applies}, syncs {k.syncs}")
        return lines, llim, dg, mean

    await run_frames(b, sensor_gen(rng, k, scene, hist), 40)
    lines, llim, dg, mean = await state("line limit 2000")
    assert lines == 2000 and k.lines == 2000 and 1.0 <= dg < 1.15 and abs(mean - 256) < 256 * 0.06

    k.lmax = 150
    k.lines = min(k.lines, 150)                     # the sensor driver clamps its exposure control
    s0 = k.syncs
    b.out.clear()
    await run_frames(b, sensor_gen(rng, k, scene, hist), 36)
    lines, llim, dg, mean = await state("range 150")
    assert k.syncs > s0, "no SYNC after the sensor's value changed"
    assert lines == 150 and k.lines == 150 and llim == 150
    assert 13.0 < dg < 15.5
    assert abs(mean - 256) < 256 * 0.06

    k.lmax = 2000                                   # range back, the sensor keeps 150 lines
    b.out.clear()
    await run_frames(b, sensor_gen(rng, k, scene, hist), 24)
    lines, llim, dg, mean = await state("range 2000 again")
    k.stop()
    assert llim == 2000 and lines == 2000 and k.lines == 2000
    assert 1.0 <= dg < 1.15
    assert abs(mean - 256) < 256 * 0.06


@cocotb.test()
async def test_ae_sync_at_limit(dut):
    """Review 2026-12-17: the AE sits at its line limit (2000, digital ~2.1) when someone sets the sensor to 1500 lines
    (the driver model SYNCs it). The AE recomputes E; its next split gives 2000 lines again, equal to its last
    request: it must still request them (the sensor has 1500), not keep the synced 1500 lines with a digital gain
    computed for 2000 (the output then stayed ~25 % dark)."""
    b = await start(dut, gap=0.02, stall=0.02, blank=3000)
    rng = np.random.default_rng(12)
    k = Kernel(dut, lines=1000)
    hist = []
    # 2000 lines -> mean ~120: lines at the limit, digital ~2.1. After the SYNC (1500) E restarts at 1500 x 2.1 and
    # its first step already splits to 2000 lines, the value last requested
    scene = {"k": 0.06}
    await ae_loop_setup(dut)
    await k.sync(gain_limits=False)
    k.start()
    await axil_write(dut, "ae", AE_CTRL, EN | AUTO | DRV)
    await run_frames(b, sensor_gen(rng, k, scene, hist), 45)
    await wait_idle_request(dut)
    assert k.lines == 2000 and await axil_read(dut, "ae", AE_CUR_LINES) == 2000

    k.lines = 1500                                  # set by hand on the sensor: the frame interrupt SYNCs it
    a0, s0 = k.applies, k.syncs
    b.out.clear()
    await run_frames(b, sensor_gen(rng, k, scene, hist), 30)
    await wait_idle_request(dut)
    lines = await axil_read(dut, "ae", AE_CUR_LINES)
    dg = await axil_read(dut, "ae", AE_CUR_DG) / ONE
    mean = b.out[-1].mean()
    dut._log.info(f"after SYNC 1500: lines {lines} (sensor {k.lines}), dgain {dg:.3f}, mean {mean:.1f}, "
                  f"syncs {k.syncs - s0}, requests {k.applies - a0}")
    k.stop()
    assert k.syncs > s0, "no SYNC"
    assert k.applies > a0, "the AE did not request its lines again after the SYNC"
    assert k.lines == 2000 and lines == 2000
    assert 1.9 < dg < 2.4, dg
    assert abs(mean - 256) < 256 * 0.06


@cocotb.test()
async def test_ae_answer_clamped(dut):
    """Review 2026-12-17: the driver answers fewer lines (1500) than the AE asks (2000, within the LLIM it was given;
    e.g. the sensor's range shrank and LLIM is not rewritten yet). The residual digital gain must follow the lines in
    effect (E / 1500), not the requested ones: the output reaches the target, the sensor keeps 1500."""
    b = await start(dut, gap=0.02, stall=0.02, blank=3000)
    rng = np.random.default_rng(13)
    k = Kernel(dut, lines=1000)
    hist = []
    scene = {"k": 0.12}                             # needs ~2130 lines x 1.0
    await ae_loop_setup(dut)
    await k.sync(gain_limits=False)                 # LLIM 8..2000
    k.lmax = 1500                                   # the sensor now clamps to 1500; LLIM stays 2000

    async def no_limits():
        return None
    k.limits = no_limits
    k.start()
    await axil_write(dut, "ae", AE_CTRL, EN | AUTO | DRV)
    await run_frames(b, sensor_gen(rng, k, scene, hist), 45)
    await wait_idle_request(dut)
    lines = await axil_read(dut, "ae", AE_CUR_LINES)
    dg = await axil_read(dut, "ae", AE_CUR_DG) / ONE
    mean = b.out[-1].mean()
    dut._log.info(f"answers clamped to 1500: lines {lines} (sensor {k.lines}), dgain {dg:.3f}, mean {mean:.1f}, "
                  f"requests {k.applies}")
    k.stop()
    assert k.lines == 1500 and lines == 1500
    assert 1.3 < dg < 1.6, dg                       # ~2130 / 1500
    assert abs(mean - 256) < 256 * 0.06


AE_MEAN_OUT = 0x74
ST_UPD, ST_CONV = 0x02, 0x10


def fixed_sensor_gen(pattern, k, scene, hist):
    """sensor_gen with a fixed scene pattern (no noise from frame to frame): the loop's state alone decides"""
    def gen(f):
        hist.append((k.lines, k.code))
        lines, code = hist[-2] if len(hist) >= 2 else hist[-1]
        return np.clip(np.round(pattern * scene["k"] * lines * k.again(code)), 0, PMAX).astype(np.int64)
    return gen


async def quiet_frames(dut, b, gen, n):
    """clear STATUS.UPDATED, run n frames: (UPDATED set again, CONVERGED, MEAN, MEAN_OUT)"""
    await wait_idle_request(dut)
    await axil_write(dut, "ae", AE_STATUS, ST_UPD)
    b.out.clear()
    await run_frames(b, gen, n)
    await wait_idle_request(dut)
    st = await axil_read(dut, "ae", AE_STATUS)
    return (bool(st & ST_UPD), bool(st & ST_CONV), await axil_read(dut, "ae", AE_MEAN) / 16,
            await axil_read(dut, "ae", AE_MEAN_OUT) / 16)


@cocotb.test()
async def test_ae_converged_digital(dut):
    """R1 (review 2026-12-17): the dead band is on the output's mean (MEAN_OUT, after the digital gain). A dark scene
    the digital gain brings to TARGET is CONVERGED and the loop stops updating (on the raw mean it never converged
    and nudged the gain every period)."""
    b = await start(dut, gap=0.05, stall=0.05, blank=50)
    rng = np.random.default_rng(15)
    raw = np.clip(np.round(rng.uniform(0.3, 1.7, size=(H, W)) * 60), 0, PMAX).astype(np.int64)
    await axil_write(dut, "awb", AWB_CTRL, 0b0110)                # AWB off
    await axil_write(dut, "ae", AE_MINCNT, 16)
    await axil_write(dut, "ae", AE_TARGET, (8 << 16) | 256)
    await axil_write(dut, "ae", AE_LOOP, 1)                       # speed 1/2, every frame
    await axil_write(dut, "ae", AE_CTRL, EN | AUTO)
    await run_frames(b, lambda f: raw, 20)
    dg0 = await axil_read(dut, "ae", AE_CUR_DG)
    upd, conv, mean, mean_o = await quiet_frames(dut, b, lambda f: raw, 8)
    dg = await axil_read(dut, "ae", AE_CUR_DG)
    out = b.out[-1].mean()
    dut._log.info(f"dgain {dg / ONE:.4f} (before {dg0 / ONE:.4f}), mean {mean:.2f}, MEAN_OUT {mean_o:.2f}, "
                  f"output {out:.2f}, updated {upd}, converged {conv}")
    assert abs(mean_o - out) < 1.0, (mean_o, out)
    assert abs(mean_o - mean * dg / ONE) < 0.2
    assert abs(out - 256) <= 8
    assert conv, "not CONVERGED with the output in the dead band"
    assert not upd and dg == dg0, "the loop kept updating inside the dead band"


@cocotb.test()
async def test_ae_converged_residual_gain(dut):
    """R1, the board case (IAS1: mean 231.7, digital gain 1.10, CONVERGED 0, an update every period): the driver
    answers fewer lines than the AE asks, a residual digital gain ~1.4 brings the output to TARGET. With a fixed
    scene the loop must report CONVERGED and stop updating; no further sensor requests."""
    b = await start(dut, gap=0.02, stall=0.02, blank=3000)
    rng = np.random.default_rng(16)
    pattern = rng.uniform(0.6, 1.4, size=(H, W))
    k = Kernel(dut, lines=1000)
    hist = []
    scene = {"k": 0.12}                             # needs ~2130 lines x 1.0
    await ae_loop_setup(dut)
    await axil_write(dut, "ae", AE_TARGET, (8 << 16) | 256)
    await k.sync(gain_limits=False)                 # LLIM 8..2000
    k.lmax = 1500                                   # the sensor clamps to 1500

    async def no_limits():
        return None
    k.limits = no_limits
    k.start()
    await axil_write(dut, "ae", AE_CTRL, EN | AUTO | DRV)
    gen = fixed_sensor_gen(pattern, k, scene, hist)
    await run_frames(b, gen, 45)
    a0 = k.applies
    upd, conv, mean, mean_o = await quiet_frames(dut, b, gen, 12)
    dg = await axil_read(dut, "ae", AE_CUR_DG) / ONE
    out = b.out[-1].mean()
    dut._log.info(f"lines {k.lines}, dgain {dg:.3f}, mean {mean:.2f}, MEAN_OUT {mean_o:.2f}, output {out:.2f}, "
                  f"updated {upd}, converged {conv}, requests {k.applies - a0}")
    k.stop()
    assert k.lines == 1500 and 1.3 < dg < 1.6
    assert abs(out - 256) <= 8 and abs(mean_o - out) < 1.0
    assert conv, "not CONVERGED with the output in the dead band"
    assert not upd and k.applies == a0, "the loop kept updating inside the dead band"


@cocotb.test()
async def test_ae_highlight_hysteresis(dut):
    """R3 (review 2026-12-17): a dark scene with a few graded highlights, where reaching TARGET would clip more than
    COUNT >> SAT_SHIFT pixels. With one threshold the loop alternated between backing off 7/8 and brightening again
    (a sensor request every update, brightness breathing). With the lower threshold (COUNT >> SAT_SHIFT + 1) it stops
    between the two: no requests, CONVERGED, the saturated count between the thresholds."""
    b = await start(dut, gap=0.02, stall=0.02, blank=3000)
    pattern = np.random.default_rng(17).uniform(0.8, 1.2, size=(H, W))
    hi = np.linspace(3.0, 6.0, 24)                  # 24 highlights from 3x to 6x the background
    pattern.flat[np.random.default_rng(18).permutation(H * W)[:24]] = hi
    k = Kernel(dut, lines=1000)
    hist = []
    scene = {"k": 0.153}                            # TARGET at ~1500 lines; highlights clip from 1000
    await ae_loop_setup(dut)
    await axil_write(dut, "ae", AE_SAT, (6 << 16) | 1000)    # upper 768 >> 6 = 12 pixels, lower 6
    await k.sync(gain_limits=False)
    k.start()
    await axil_write(dut, "ae", AE_CTRL, EN | AUTO | DRV)
    gen = fixed_sensor_gen(pattern, k, scene, hist)
    await run_frames(b, gen, 60)
    a0 = k.applies
    upd, conv, mean, mean_o = await quiet_frames(dut, b, gen, 24)
    sat = await axil_read(dut, "ae", AE_SATCNT)
    dut._log.info(f"lines {k.lines}, saturated {sat}, MEAN_OUT {mean_o:.1f}, updated {upd}, converged {conv}, "
                  f"requests in 24 frames {k.applies - a0} (of {k.applies})")
    k.stop()
    assert k.applies - a0 == 0, "exposure still alternating (no hysteresis)"
    assert 6 < sat <= 12, sat
    assert mean_o < 256 - 8 and conv and not upd


@cocotb.test()
async def test_status_w1c_race(dut):
    """R11 (review 2026-12-17): STATUS write-1-to-clear of every bit, in back-to-back bus cycles on both blocks, while
    frames run with AWB and the digital AE loop on. An event (frame, update; AE lapse) in the clock of the clear must
    still set its bit (the clear used to win): checked in every such clock."""
    from status_race import hammer, start_watch, v
    b = await start(dut, gap=0.05, stall=0.05, blank=20)
    await axil_write(dut, "awb", AWB_CTRL, 0b0111)                # enabled, auto
    await axil_write(dut, "ae", AE_MINCNT, 16)
    await axil_write(dut, "ae", AE_CTRL, EN | AUTO)                # digital gain only
    stop = [False]
    watches = []
    for name, blk, bits in (("awb", dut.u_awb, ((0, "snap_pulse", "st_frame"), (1, "upd_pulse", "st_upd"))),
                            ("ae", dut.u_ae, ((0, "snap_pulse", "st_frame"), (1, "upd_pulse", "st_upd"),
                                              (3, "tmo_pulse", "st_tmo")))):
        for bit, ev, st in bits:
            watches.append((f"{name} {st}", start_watch(
                dut.aclk, stop,
                lambda blk=blk, bit=bit, ev=ev: v(blk.wr_en) and v(blk.wr_idx) == 1 and v(blk.wr_data) >> bit & 1
                and v(getattr(blk, ev)),
                lambda blk=blk, st=st: v(getattr(blk, st)),
                f"{name}: {ev} in the clock of its STATUS clear lost")))
    rng = random.Random(14)
    nrng = np.random.default_rng(14)
    turn = [0]

    async def clear():
        turn[0] ^= 1
        if turn[0]:
            await axil_write(dut, "awb", AWB_STATUS, 0x3)
        else:
            await axil_write(dut, "ae", AE_STATUS, 0xB)
    quiet = [False]
    ham = cocotb.start_soon(hammer(clear, quiet, dut.aclk, rng))
    await run_frames(b, lambda f: rand_frame(nrng, 100, 700), 40)
    quiet[0] = True
    await ham
    stop[0] = True
    hits = {n: await t for n, t in watches}
    dut._log.info(f"events in the clock of their STATUS clear: {hits}")
    assert hits["awb st_frame"] > 0 and hits["ae st_frame"] > 0, "R11 not exercised"


@cocotb.test()
async def test_bypass_video(dut):
    """Both blocks come out of reset bypassed. BYPASS (0x78) of each block passes the stream
    unmodified from the next SOF on; set and cleared mid-frame and independently per block,
    it never tears a frame."""
    b = await start(dut, keep_bypass=True, gap=0.3, stall=0.3)
    rng = np.random.default_rng(8)
    assert await axil_read(dut, "awb", AWB_BYPASS) == 0x101, "reset: requested + in effect"
    assert await axil_read(dut, "ae", AE_BYPASS) == 0x101
    await axil_write(dut, "awb", AWB_BLACK, 16)
    await axil_write(dut, "awb", AWB_MAN_R, 0x600)      # 1.5
    await axil_write(dut, "awb", AWB_MAN_B, 0x900)      # 2.25
    await axil_write(dut, "awb", AWB_CTRL, 0b0101)      # enable, manual, GRBG
    await axil_write(dut, "ae", AE_MAN_DG, 0x533)       # ~1.3
    await axil_write(dut, "ae", AE_CTRL, 0b0001)        # enable, manual
    n = 9
    frames = [rand_frame(rng) for _ in range(n)]
    # (frame in which the write lands, block, value) -> flags from the next frame on
    plan = [(1, ["awb"], 0), (2, ["ae"], 0), (3, ["awb"], 1), (4, ["ae"], 1), (6, ["awb", "ae"], 0)]
    want = [(1, 1), (1, 1), (0, 1), (0, 0), (1, 0), (1, 1), (1, 1), (0, 0), (0, 0)]

    async def changer():
        for fr, blocks, v in plan:
            while len(b.meta) < fr + 1:                 # frame fr has started in both blocks
                await RisingEdge(dut.aclk)
            await ClockCycles(dut.aclk, 150)            # somewhere inside frame fr
            for blk in blocks:
                await axil_write(dut, blk, 0x78, v)

    ch = cocotb.start_soon(changer())
    await run_frames(b, lambda f: frames[f], n)
    await ch
    got = [(b.meta[f]["byp_awb"], b.meta[f]["byp_ae"]) for f in range(n)]
    assert got == want, f"bypass per frame {got}"
    for f in range(n):
        m = b.meta[f]
        p = frames[f] if m["byp_awb"] else model(frames[f], m["phase"], m["black"],
                                                 m["g_r"], m["g_g"], m["g_b"], ONE)
        exp = p if m["byp_ae"] else np.minimum((p * m["dg"] + 512) >> 10, PMAX)
        bad = np.argwhere(exp != b.out[f])
        assert bad.size == 0, f"frame {f} bypass {got[f]}: {len(bad)} mismatches, first {bad[:3].tolist()}"
        if m["byp_awb"] and m["byp_ae"]:
            assert np.array_equal(b.out[f], frames[f])
    assert await axil_read(dut, "awb", AWB_BYPASS) == 0
    assert await axil_read(dut, "ae", AE_BYPASS) == 0


@cocotb.test()
async def test_bypass_ae_sensor(dut):
    """AE BYPASS stops every sensor request (manual and auto); clearing it resynchronises and
    requests the integration time and analog gain again, even if they did not change."""
    b = await start(dut, blank=1000)
    rng = np.random.default_rng(9)
    k = Kernel(dut, lines=1000)
    await axil_write(dut, "awb", AWB_CTRL, 0b0110)              # AWB off
    await axil_write(dut, "ae", AE_MINCNT, 16)
    await k.sync()
    k.start()
    await axil_write(dut, "ae", AE_MAN_LINES, 500)
    await axil_write(dut, "ae", AE_MAN_AG, 0x0800)              # 2.0 -> coarse 2, fine 0 -> 0x20
    await axil_write(dut, "ae", AE_CTRL, EN | DRV | AGAIN)   # manual
    await ClockCycles(dut.aclk, 4)
    await wait_idle_request(dut)
    assert (k.lines, k.code) == (500, 0x20)
    r0 = (await axil_read(dut, "ae", AE_REQ_STAT)) & 0xFFFF
    a0 = k.applies

    await axil_write(dut, "ae", AE_BYPASS, 1)
    await axil_write(dut, "ae", AE_MAN_LINES, 900)              # would be requested without BYPASS
    await axil_write(dut, "ae", AE_MAN_AG, 0x0C00)              # 3.0
    await run_frames(b, lambda f: rand_frame(rng), 2)
    await axil_write(dut, "ae", AE_CTRL, EN | AUTO | DRV | AGAIN)   # auto as well, dark scene
    await run_frames(b, lambda f: rand_frame(rng, 0, 64), 3)
    await ClockCycles(dut.aclk, 3000)
    assert (await axil_read(dut, "ae", AE_REQ_STAT)) & 0xFFFF == r0, "AE requested while bypassed"
    assert k.applies == a0 and (k.lines, k.code) == (500, 0x20)
    assert await axil_read(dut, "ae", AE_BYPASS) == 0x101

    # back to the old manual values, clear BYPASS: both are requested once more
    await axil_write(dut, "ae", AE_MAN_LINES, 500)
    await axil_write(dut, "ae", AE_MAN_AG, 0x0800)
    await axil_write(dut, "ae", AE_CTRL, EN | DRV | AGAIN)
    await axil_write(dut, "ae", AE_BYPASS, 0)
    await run_frames(b, lambda f: rand_frame(rng), 2)
    await wait_idle_request(dut)
    st = await axil_read(dut, "ae", AE_REQ_STAT)
    assert st & 0xFFFF == r0 + 1, f"requests {st & 0xFFFF}, expected {r0 + 1}"
    assert (st >> 16) == 0, hex(st)
    assert k.applies == a0 + 1 and (k.lines, k.code) == (500, 0x20)
    assert await axil_read(dut, "ae", AE_BYPASS) == 0
    k.stop()
