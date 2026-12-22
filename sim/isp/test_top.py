# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""cocotb tests for d9isp_top (the whole pipeline behind one register port), toplevel d9isp_top.

regs: the register map through the single AXI4-Lite port: the information registers, a register of every block (read
back or its reset value), DECERR for holes and for blocks left out, the D-PHY pass-through (a register model on
m_axi_dphy). frames: RAW10 frames over the PPI (csi2_model.py) or into s_axis_raw (ISP_TOP_CFG min), through the
receiver, the bypassed raw blocks, the demosaic, the identity CCM, the gamma LUT and the scaler in BYPASS, into memory
(an AXI4 slave model, XR30) or out of m_axis_video; every pixel is compared with the demosaic model (test_demosaic.py).

ISP_TOP_CFG (run_sim.py sets the parameters): sync (one clock), async (AXI 200, ISP 400, memory 300 MHz, the three
crossings), fb (AXI 200 MHz, ISP and memory on one 333 MHz clock: ISP_ASYNC and MEM_LITE_ASYNC 1, MEM_ASYNC 0, the
block design since 2026-12-22; run_sim.py's wrapper tb_d9isp_top_fbclk ties mem_clk to isp_clk), min (no receiver,
DPC, LSC, BNR, sharpening, writer). ISP_PPC 2 or 4. sync and min run in run_sim.py's
one-clock wrapper (tb_d9isp_top_1clk), as three cocotb clocks with the same edges would race in Verilator.
"""
import os
import random

import numpy as np
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge, Timer
from cocotb.utils import get_sim_time

import csi2_model as m
from test_csi2rx import GatedClock

PPC = int(os.environ.get("ISP_PPC", "2"))
CFG = os.environ.get("ISP_TOP_CFG", "async")
FULL = CFG != "min"
ASYNC = CFG in ("async", "fb")                      # the register port has a clock of its own
BPC = 10
PMAX = (1 << BPC) - 1
OKAY, SLVERR, DECERR = 0, 2, 3
REG_TO_W = 16                                       # d9isp_top default: pixel block decoder 2^16 isp_clk clocks
TO_LIMIT = 1 << (REG_TO_W + 3)                      # register port clocks an access may take in reg_timeout
BCLK_PS = 7246
if CFG == "async":
    AXI_PS, ISP_PS, MEM_PS = 5000, 2500, 3334
elif CFG == "fb":
    AXI_PS, ISP_PS, MEM_PS = 5000, 3000, 3000
else:
    AXI_PS = ISP_PS = MEM_PS = 5000

INFO, DPC, LSC, BNR, AWB, AE, DMSC, CCM, GAMMA, SHARP, FB, SCALER = 0x02000, 0x10000, 0x20000, 0x30000, 0x40000, \
    0x50000, 0x60000, 0x70000, 0x80000, 0x90000, 0xA0000, 0xC0000
CSI, DPHY = 0x00000, 0x01000
SC_H, SC_GPIO, SC_V = SCALER, SCALER + 0x10000, SCALER + 0x20000
BYPASS = 0x78
FILL = 0xA5
MEM = 1 << 20
RGBX10 = 15


def colour_map(h, w, bayer):
    y = np.arange(h)[:, None]
    x = np.arange(w)[None, :]
    return (((y & 1) ^ (bayer >> 1)) << 1) | ((x & 1) ^ (bayer & 1))


def demosaic(raw, bayer):
    """test_demosaic.model (10 bits in and out): H x W -> H x W x 3 (R, G, B)"""
    v = raw.astype(np.int64)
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


class Top:
    def __init__(self, dut, seed=1, stall=0.2):
        self.dut, self.stall = dut, stall
        # one clock net outside async (run_sim.py's tb_d9isp_top_1clk wrapper)
        # (fb: the tb_d9isp_top_fbclk wrapper has isp_clk, which is mem_clk too)
        self.isp_clk = dut.isp_clk if ASYNC else dut.s_axi_aclk
        self.mem_clk = dut.mem_clk if CFG == "async" else dut.isp_clk if CFG == "fb" else dut.s_axi_aclk
        self.rng = random.Random(seed)
        self.bclk = GatedClock(dut.rxbyteclkhs, BCLK_PS)
        self.dphy = {}
        self.dphy_log = []
        self.mem = bytearray([FILL]) * MEM
        self.aw, self.wb, self.bq = [], [], []
        self.bursts = 0
        self.out = []                       # m_axis_video: (tdata, tuser, tlast)
        self.frame_no = 1

    async def start(self):
        d = self.dut
        cocotb.start_soon(self.bclk.run())
        cocotb.start_soon(Clock(d.s_axi_aclk, AXI_PS, unit="ps").start())
        if ASYNC:
            cocotb.start_soon(Clock(self.isp_clk, ISP_PS, unit="ps").start())
        if CFG == "async":
            cocotb.start_soon(Clock(self.mem_clk, MEM_PS, unit="ps").start())
        cocotb.start_soon(Clock(d.dphy_clk, 5000, unit="ps").start())
        for n in ("s_axi_awvalid", "s_axi_wvalid", "s_axi_arvalid", "s_axi_bready", "s_axi_rready",
                  "m_axi_dphy_awready", "m_axi_dphy_wready", "m_axi_dphy_bvalid", "m_axi_dphy_arready",
                  "m_axi_dphy_rvalid", "m_axi_dphy_bresp", "m_axi_dphy_rresp", "m_axi_dphy_rdata",
                  "s_axis_raw_tvalid", "s_axis_raw_tdata", "s_axis_raw_tuser", "s_axis_raw_tlast", "s_axis_raw_tdest",
                  "m_axi_mm_video_awready", "m_axi_mm_video_wready", "m_axi_mm_video_bvalid", "m_axi_mm_video_bresp",
                  "m_axi_mm_video_arready", "m_axi_mm_video_rvalid", "m_axi_mm_video_rdata", "m_axi_mm_video_rresp",
                  "m_axi_mm_video_rlast"):
            getattr(d, n).value = 0
        d.m_axis_video_tready.value = 1
        d.cl_stopstate.value = 0
        d.cl_rxclkactivehs.value = 1
        for l in range(4):
            self.lane(l, "rxdatahs").value = 0
            for s in ("rxvalidhs", "rxactivehs", "rxsynchs", "errsoths", "errsotsynchs"):
                self.lane(l, s).value = 0
            self.lane(l, "stopstate").value = 1
        for n in ("s_axi_aresetn", "isp_aresetn", "mem_aresetn", "dmsc_resetn", "gamma_resetn", "scaler_resetn",
                  "fb_resetn"):
            getattr(d, n).value = 0
        await ClockCycles(d.s_axi_aclk, 10)
        for n in ("s_axi_aresetn", "isp_aresetn", "mem_aresetn", "dmsc_resetn", "gamma_resetn", "scaler_resetn",
                  "fb_resetn"):
            getattr(d, n).value = 1
        await ClockCycles(d.s_axi_aclk, 10)
        cocotb.start_soon(self.dphy_model())
        cocotb.start_soon(self.slave_aw())
        cocotb.start_soon(self.slave_w())
        cocotb.start_soon(self.slave_b())
        cocotb.start_soon(self.sink())

    def lane(self, l, sig):
        return getattr(self.dut, f"dl{l}_{sig}")

    # ---------------------------------------------------------------- register port
    async def wr(self, addr, data, limit=20000):
        """write; returns BRESP"""
        d = self.dut
        d.s_axi_awaddr.value = addr
        d.s_axi_awvalid.value = 1
        d.s_axi_wdata.value = data & 0xFFFFFFFF
        d.s_axi_wstrb.value = 0xF
        d.s_axi_wvalid.value = 1
        d.s_axi_bready.value = 1
        aw = w = False
        for _ in range(limit):
            await ReadOnly()
            aw = aw or bool(int(d.s_axi_awready.value))
            w = w or bool(int(d.s_axi_wready.value))
            await RisingEdge(d.s_axi_aclk)
            d.s_axi_awvalid.value = int(not aw)
            d.s_axi_wvalid.value = int(not w)
            if aw and w:
                break
        else:
            raise AssertionError(f"write {addr:#x}: no AWREADY / WREADY")
        for _ in range(limit):
            await ReadOnly()
            if int(d.s_axi_bvalid.value):
                resp = int(d.s_axi_bresp.value)
                await RisingEdge(d.s_axi_aclk)
                return resp
            await RisingEdge(d.s_axi_aclk)
        raise AssertionError(f"write {addr:#x}: no BVALID")

    async def rd(self, addr, resp=False, limit=20000):
        d = self.dut
        d.s_axi_araddr.value = addr
        d.s_axi_arvalid.value = 1
        d.s_axi_rready.value = 1
        for _ in range(limit):
            await ReadOnly()
            hs = int(d.s_axi_arready.value)
            await RisingEdge(d.s_axi_aclk)
            if hs:
                break
        else:
            raise AssertionError(f"read {addr:#x}: no ARREADY")
        d.s_axi_arvalid.value = 0
        for _ in range(limit):
            await ReadOnly()
            if int(d.s_axi_rvalid.value):
                v, r = int(d.s_axi_rdata.value), int(d.s_axi_rresp.value)
                await RisingEdge(d.s_axi_aclk)
                return (v, r) if resp else v
            await RisingEdge(d.s_axi_aclk)
        raise AssertionError(f"read {addr:#x}: no RVALID")

    async def wr_ok(self, addr, data):
        r = await self.wr(addr, data)
        assert r == OKAY, f"write {addr:#x}: BRESP {r}"

    # ---------------------------------------------------------------- D-PHY register model (random ready delays)
    async def dphy_model(self):
        d = self.dut
        aw = w = None
        rd = None
        bwait = rwait = 0
        while True:
            await ReadOnly()
            awv, wv, arv = int(d.m_axi_dphy_awvalid.value), int(d.m_axi_dphy_wvalid.value), \
                int(d.m_axi_dphy_arvalid.value)
            bv, rv = int(d.m_axi_dphy_bvalid.value), int(d.m_axi_dphy_rvalid.value)
            awr, wr, arr = int(d.m_axi_dphy_awready.value), int(d.m_axi_dphy_wready.value), \
                int(d.m_axi_dphy_arready.value)
            br, rr = int(d.m_axi_dphy_bready.value), int(d.m_axi_dphy_rready.value)
            a_addr, a_data, r_addr = int(d.m_axi_dphy_awaddr.value), int(d.m_axi_dphy_wdata.value), \
                int(d.m_axi_dphy_araddr.value)
            await RisingEdge(d.s_axi_aclk)
            if awv and awr:
                aw = a_addr
            if wv and wr:
                w = a_data
            if arv and arr:
                rd = r_addr
            if bv and br:
                d.m_axi_dphy_bvalid.value = 0
            if rv and rr:
                d.m_axi_dphy_rvalid.value = 0
            d.m_axi_dphy_awready.value = int(aw is None and self.rng.random() < 0.5)
            d.m_axi_dphy_wready.value = int(w is None and self.rng.random() < 0.5)
            d.m_axi_dphy_arready.value = int(rd is None and self.rng.random() < 0.5)
            if aw is not None and w is not None and not (bv and not br):
                bwait += 1
                if bwait > 2:
                    self.dphy[aw] = w
                    self.dphy_log.append(("w", aw, w))
                    d.m_axi_dphy_bvalid.value, d.m_axi_dphy_bresp.value = 1, 0
                    aw = w = None
                    bwait = 0
            if rd is not None and not (rv and not rr):
                rwait += 1
                if rwait > 3:
                    d.m_axi_dphy_rdata.value = self.dphy.get(rd, 0xD0000000 | rd)
                    d.m_axi_dphy_rresp.value, d.m_axi_dphy_rvalid.value = 0, 1
                    self.dphy_log.append(("r", rd))
                    rd = None
                    rwait = 0

    # ---------------------------------------------------------------- memory (AXI4 slave, writes only)
    async def slave_aw(self):
        d = self.dut
        while True:
            rdy = int(self.rng.random() >= self.stall)
            d.m_axi_mm_video_awready.value = rdy
            await ReadOnly()
            if rdy and int(d.m_axi_mm_video_awvalid.value):
                a = int(d.m_axi_mm_video_awaddr.value)
                n = int(d.m_axi_mm_video_awlen.value) + 1
                assert int(d.m_axi_mm_video_awsize.value) == 4 and n <= 16 and a % 16 == 0
                self.aw.append((a, n))
            await RisingEdge(self.mem_clk)

    async def slave_w(self):
        d = self.dut
        cur = []
        while True:
            rdy = int(self.rng.random() >= self.stall)
            d.m_axi_mm_video_wready.value = rdy
            await ReadOnly()
            if rdy and int(d.m_axi_mm_video_wvalid.value):
                cur.append((int(d.m_axi_mm_video_wdata.value), int(d.m_axi_mm_video_wstrb.value)))
                if int(d.m_axi_mm_video_wlast.value):
                    self.wb.append(cur)
                    cur = []
            while self.aw and self.wb:
                (a, n), beats = self.aw.pop(0), self.wb.pop(0)
                assert len(beats) == n, f"burst {a:#x}: {n} beats announced, {len(beats)} sent"
                for i, (data, strb) in enumerate(beats):
                    base = a + 16 * i
                    assert base + 16 <= MEM, f"write at {base:#x} outside the memory"
                    for k in range(16):
                        if strb >> k & 1:
                            self.mem[base + k] = (data >> (8 * k)) & 0xFF
                self.bq.append(self.rng.randint(1, 20))
                self.bursts += 1
            await RisingEdge(self.mem_clk)

    async def slave_b(self):
        d = self.dut
        pend = []
        while True:
            pend += self.bq
            self.bq = []
            pend = [t - 1 for t in pend]
            due = [t for t in pend if t <= 0]
            d.m_axi_mm_video_bvalid.value = 1 if due else 0
            if due:
                pend.remove(due[0])
            await RisingEdge(self.mem_clk)

    # ---------------------------------------------------------------- lines between the stages (diagnostics)
    async def count_lines(self):
        u = self.dut.u_top if CFG != "async" else self.dut
        taps = {"csi": ("r0_v", "r0_r", "r0_l"), "ae": ("r5_v", "r5_r", "r5_l"), "dmsc": ("d_v", "d_r", "d_l"),
                "gamma": ("g_v", "g_r", "g_l"), "sharp": ("h_v", "h_r", "h_l"), "scaler": ("s_v", "s_r", "s_l")}
        sig = {k: tuple(getattr(u, n) for n in v) for k, v in taps.items()}
        self.lines = {k: 0 for k in taps}
        while True:
            await RisingEdge(self.isp_clk)
            await ReadOnly()
            for k, (v, r, l) in sig.items():
                if int(v.value) and int(r.value) and int(l.value):
                    self.lines[k] += 1

    # ---------------------------------------------------------------- m_axis_video (min)
    async def sink(self):
        d = self.dut
        while True:
            await RisingEdge(self.isp_clk)
            d.m_axis_video_tready.value = int(self.rng.random() >= self.stall)
            await ReadOnly()
            if int(d.m_axis_video_tvalid.value) and int(d.m_axis_video_tready.value):
                self.out.append((int(d.m_axis_video_tdata.value), int(d.m_axis_video_tuser.value),
                                 int(d.m_axis_video_tlast.value)))

    # ---------------------------------------------------------------- PPI (as test_csi2rx.Bench.burst)
    async def burst(self, packet):
        d, n = self.dut, 4
        per = m.lanes_of(packet, n, self.rng, 2)
        skew = [0] + [self.rng.randint(0, 2) for _ in range(n - 1)]
        end = max(skew[l] + 1 + len(per[l]) for l in range(n))
        for c in range(end):
            for l in range(n):
                s, b = skew[l], per[l]
                act = s <= c <= s + len(b)
                self.lane(l, "rxactivehs").value = int(act)
                self.lane(l, "rxsynchs").value = int(c == s)
                self.lane(l, "rxvalidhs").value = int(s < c <= s + len(b))
                self.lane(l, "rxdatahs").value = b[c - s - 1] if s < c <= s + len(b) else 0
                self.lane(l, "stopstate").value = int(not act)
            await RisingEdge(d.rxbyteclkhs)
        for l in range(n):
            for sig in ("rxactivehs", "rxsynchs", "rxvalidhs"):
                self.lane(l, sig).value = 0
            self.lane(l, "stopstate").value = 1
        await ClockCycles(d.rxbyteclkhs, self.rng.randint(20, 40))

    async def send_ppi(self, raw):
        h, w = raw.shape
        fn = self.frame_no
        self.frame_no += 1
        await self.burst(m.short_packet(m.FS, 0, fn))
        for y in range(h):
            await self.burst(m.long_packet(m.DT_RAW10, 0, m.pack(m.DT_RAW10, [int(v) for v in raw[y]])))
            await ClockCycles(self.dut.rxbyteclkhs, 3 * w // PPC)       # line period: the pipeline keeps up
        await self.burst(m.short_packet(m.FE, 0, fn))

    async def send_raw(self, raw):
        d = self.dut
        h, w = raw.shape
        for y in range(h):
            for x in range(0, w, PPC):
                v = sum(int(raw[y, x + k]) << (10 * k) for k in range(PPC))
                d.s_axis_raw_tdata.value, d.s_axis_raw_tuser.value = v, int(y == 0 and x == 0)
                d.s_axis_raw_tlast.value, d.s_axis_raw_tdest.value = int(x + PPC >= w), (m.DT_RAW10 << 4)
                d.s_axis_raw_tvalid.value = 1
                while True:
                    await ReadOnly()
                    hs = int(d.s_axis_raw_tready.value)
                    await RisingEdge(self.isp_clk)
                    if hs:
                        break
                d.s_axis_raw_tvalid.value = 0
                if self.rng.random() < 0.2:
                    await RisingEdge(self.isp_clk)
            await ClockCycles(self.isp_clk, w // PPC)

    # ---------------------------------------------------------------- pipeline set-up (the drivers' order)
    async def setup(self, w, h, bayer, addr, stride, fmt=None, addr2=0, cmo=0):
        """fmt / addr2 / cmo (2026-12-19): writer VIDEO_FORMAT (default XR30), plane 1 address, scaler COLORMODEOUT"""
        # FLUSH (idle clocks that end a frame: the 5x5 windows send their last two rows then) short for the short test
        # lines: the defaults (98304 for the sharpening) are 0.5 ms at 200 MHz
        if FULL:
            for a, v in ((DPC + 0x10, 1024), (BNR + 0x10, 2048), (SHARP + 0x10, 4096)):
                await self.wr_ok(a, v)
        if FULL:
            await self.wr_ok(FB + 0x10, w)
            await self.wr_ok(FB + 0x18, h)
            await self.wr_ok(FB + 0x20, stride)
            await self.wr_ok(FB + 0x28, RGBX10 if fmt is None else fmt)
            await self.wr_ok(FB + 0x30, addr)
            await self.wr_ok(FB + 0x34, 0)
            await self.wr_ok(FB + 0x3C, addr2)
            await self.wr_ok(FB + 0x08, 1)
            await self.wr_ok(FB + 0x04, 1)
            await self.wr_ok(FB + 0x00, 0x81)
        await self.wr_ok(SC_V + BYPASS, 1)
        for reg, v in ((0x10, h), (0x18, w), (0x20, h), (0x28, 65536), (0x30, 0)):
            await self.wr_ok(SC_V + reg, v)
        # Off 2026-12-19 (cmo): for reg, v in ((0x10, h), (0x18, w), (0x20, w), (0x30, 65536), (0x28, 0), (0x38, 0)):
        for reg, v in ((0x10, h), (0x18, w), (0x20, w), (0x30, 65536), (0x28, 0), (0x38, cmo)):
            await self.wr_ok(SC_H + reg, v)
        await self.wr_ok(SC_H, 0x81)
        await self.wr_ok(SC_V, 0x81)
        await self.wr_ok(SC_GPIO, 3)
        await self.wr_ok(GAMMA + BYPASS, 1)
        for reg, v in ((0x10, w), (0x18, h), (0x20, 0), (0x00, 0x81)):
            await self.wr_ok(GAMMA + reg, v)
        for reg, v in ((0x10, w), (0x18, h), (0x28, bayer), (0x00, 0x81)):
            await self.wr_ok(DMSC + reg, v)
        if FULL:
            await self.wr_ok(CSI + 0x28, 0)                 # IER
            await self.wr_ok(CSI + 0x00, 1)                 # CCR: enable

    def frame_of_memory(self, w, h, addr, stride):
        img = np.zeros((h, w, 3), dtype=np.int64)
        for y in range(h):
            wd = np.frombuffer(self.mem, dtype="<u4", count=w, offset=addr + y * stride).astype(np.int64)
            img[y, :, 0] = wd & PMAX                        # XR30: R [9:0], G [19:10], B [29:20]
            img[y, :, 1] = (wd >> 10) & PMAX
            img[y, :, 2] = (wd >> 20) & PMAX
        return img

    def frame_of_stream(self, w, h):
        beats = self.out[:h * w // PPC]
        del self.out[:h * w // PPC]
        assert beats and beats[0][1] == 1, "no SOF on the first beat"
        img = np.zeros((h, w, 3), dtype=np.int64)
        for i, (v, _, last) in enumerate(beats):
            y, x = divmod(i * PPC, w)
            assert bool(last) == (x + PPC >= w), f"TLAST at beat {i}"
            for k in range(PPC):                            # pixel k = {R, B, G} from the low bits
                g = (v >> ((3 * k + 0) * BPC)) & PMAX
                b = (v >> ((3 * k + 1) * BPC)) & PMAX
                r = (v >> ((3 * k + 2) * BPC)) & PMAX
                img[y, x + k] = (r, g, b)
        return img


def compare(got, want, tag):
    bad = np.argwhere(np.any(got != want, axis=-1))
    if len(bad):
        y, x = bad[0]
        raise AssertionError(f"{tag}: {len(bad)} pixels differ, first at ({x}, {y}): got {list(got[y, x])} "
                             f"want {list(want[y, x])}")


@cocotb.test()
async def regs(dut):
    """register map: information, a register in every block, DECERR, D-PHY pass-through"""
    t = Top(dut)
    await t.start()
    assert await t.rd(INFO + 0x0) == 0x44394953, "ID"
    cfg = await t.rd(INFO + 0x8)
    dut._log.info(f"{CFG}: configuration {cfg:#010x}, MAX_COLS {await t.rd(INFO + 0xC)}")
    assert cfg & 0xF == PPC and (cfg >> 8) & 0xF == 10
    assert bool(cfg >> 16 & 1) == FULL and bool(cfg >> 21 & 1) == FULL
    assert cfg >> 23 & 1, "HAS_SUB_OUT (4:2:2 / 4:2:0 out) not reported"
    # [26] MEM_LITE_ASYNC, [25] MEM_ASYNC, [24] ISP_ASYNC
    assert (cfg >> 24) & 7 == {"async": 7, "fb": 5}.get(CFG, 0)
    assert cfg >> 27 & 1, "limited range CSC_MATRIX 3 / 4 (2026-12-20) not reported"
    v, r = await t.rd(INFO + 0x10, resp=True)
    assert (v, r) == (0, OKAY), "register port timeouts set"
    v, r = await t.rd(INFO + 0x14, resp=True)
    assert (v, r) == (0, OKAY), "the information block reads 0 above its registers"

    # read back through every block (sizes / settings registers)
    rw = [(DMSC + 0x10, 1234), (GAMMA + 0x10, 555), (SC_V + 0x18, 640), (SC_H + 0x20, 320), (CCM + 0x10, 0x123)]
    if FULL:
        rw += [(FB + 0x10, 640), (FB + 0x20, 2560)]
    for a, v in rw:
        await t.wr_ok(a, v)
    for a, v in rw:
        got, r = await t.rd(a, resp=True)
        assert r == OKAY and got == v, f"{a:#07x}: read {got:#x} resp {r}, wrote {v:#x}"
    if FULL:                                                # receiver PCR: [1:0] active lanes - 1 (upper bits RO)
        await t.wr_ok(CSI + 0x04, 1)
        assert (await t.rd(CSI + 0x04)) & 3 == 1
        await t.wr_ok(CSI + 0x04, 3)
    # bypassed out of reset (bit 0 requested, bit 8 in effect where it has one)
    blocks = [AWB, AE] + ([DPC, LSC, BNR, SHARP] if FULL else [])
    for a in blocks:
        got, r = await t.rd(a + BYPASS, resp=True)
        assert r == OKAY, f"{a:#x} BYPASS: resp {r}"
        dut._log.info(f"{a:#07x} BYPASS {got:#x}")
    # holes and absent blocks
    holes = [0x03000, 0x0F000, 0xB0000]
    if not FULL:
        holes += [CSI, DPC + BYPASS, LSC, BNR, SHARP, FB]
    for a in holes:
        assert await t.wr(a, 0x5A5A) == DECERR, f"write {a:#x}: no DECERR"
        v, r = await t.rd(a, resp=True)
        assert r == DECERR, f"read {a:#x}: resp {r}"
    # the D-PHY pass-through: offsets inside the 4 KB window, both directions
    for a, v in ((0x000, 0x1), (0x004, 0xCAFE0001), (0xFFC, 0x12345678)):
        await t.wr_ok(DPHY + a, v)
        assert t.dphy.get(a) == v, f"D-PHY {a:#x}: model has {t.dphy.get(a)}"
        assert await t.rd(DPHY + a) == v
    assert await t.rd(DPHY + 0x40) == 0xD0000040
    # interleaved: a pixel block, the D-PHY, the writer, back to back
    for i in range(20):
        a = t.rng.choice([DMSC + 0x18, DPHY + 0x10, GAMMA + 0x18] + ([FB + 0x18] if FULL else []))
        v = t.rng.randint(1, 2000)
        await t.wr_ok(a, v)
        assert await t.rd(a) == v, f"{a:#x}"


@cocotb.test()
async def frames(dut):
    """RAW10 frames through the pipeline (raw blocks bypassed, CCM identity, gamma and scaler BYPASS), compared with
    the demosaic model"""
    t = Top(dut)
    await t.start()
    w, h, bayer = 64, 10, 1
    addr, stride = 0x1000, 64 * 4 + 64
    await t.setup(w, h, bayer, addr, stride)
    cocotb.start_soon(t.count_lines())
    rng = np.random.default_rng(5)
    for k in range(3):
        raw = rng.integers(0, 1 << 10, size=(h, w)).astype(np.int64)
        if k == 1:
            raw[:, :] = np.clip(raw // 4 + np.arange(w)[None, :] * 12, 0, PMAX)      # smooth + noise
        want = demosaic(raw, bayer)
        if FULL:
            t.mem[:] = bytearray([FILL]) * MEM
            await t.send_ppi(raw)
            for _ in range(4000):
                await Timer(100, unit="ns")
                if int(dut.fb_irq.value):
                    break
            else:
                raise AssertionError(f"frame {k}: no frame buffer interrupt, {t.bursts} bursts, lines out of "
                                     f"{t.lines}")
            isr = await t.rd(FB + 0x0C)
            await t.wr_ok(FB + 0x0C, isr & 1)
            got = t.frame_of_memory(w, h, addr, stride)
            pad = t.mem[addr + w * 4:addr + stride]
            assert all(b == FILL for b in pad), "padding written"
        else:
            await t.send_raw(raw)
            for _ in range(4000):
                await Timer(100, unit="ns")
                if len(t.out) >= h * w // PPC:
                    break
            got = t.frame_of_stream(w, h)
        compare(got, want, f"{CFG} frame {k}")
        dut._log.info(f"{CFG} frame {k}: {w}x{h} bit-exact")
    if FULL:
        ccr, isr = await t.rd(CSI + 0x00), await t.rd(CSI + 0x24)
        dut._log.info(f"receiver CCR {ccr:#x} ISR {isr:#x}")
        assert isr & 0x0000_3FFF == 0, f"receiver errors: ISR {isr:#x}"


def nv12_model(rgb, h, mat=1):
    """(2026-12-19) demosaic RGB [h][w][3] (R, G, B) -> scaler 1:1 YUV, CSC_MATRIX mat (1 BT.601 full range, 3 BT.601
    limited range) -> 4:2:0 -> writer NV12 (the upper 8 bits): Y plane [h][w], UV plane [(h+1)//2][w] (U on even, V
    on odd bytes)"""
    import test_scaler as ts
    import test_scaler422 as t4
    # Off 2026-12-20 (mat): yuv = ts.csc(np.stack([rgb[..., 1], rgb[..., 2], rgb[..., 0]], axis=-1), 1)
    yuv = ts.csc(np.stack([rgb[..., 1], rgb[..., 2], rgb[..., 0]], axis=-1), mat)   # G, B, R
    Y, U, V = yuv[..., 0], yuv[..., 1], yuv[..., 2]
    w = Y.shape[1]
    c = np.empty((h, w), dtype=np.int64)
    c[:, 0::2] = t4.down(U)
    c[:, 1::2] = t4.down(V)
    rows = 2 * np.arange((h + 1) // 2)
    g = lambda k: c[np.clip(k, 0, h - 1)]
    uv = (g(rows - 1) + 2 * g(rows) + g(rows + 1) + 2) >> 2
    return Y >> (BPC - 8), uv >> (BPC - 8)


@cocotb.test()
async def nv12_frames(dut):
    """(HAS_SUB_OUT, 2026-12-19) RAW10 frames to NV12 in memory: the scaler converts to YUV and subsamples to 4:2:0
    (COLORMODEOUT 3), the writer writes NV12 (VIDEO_FORMAT 19); Y and UV planes compared byte by byte, padding and
    the bytes after each plane untouched. Only the configurations with the writer."""
    if not FULL:
        return
    t = Top(dut)
    await t.start()
    w, h, bayer = 64, 10, 1
    stride = w + 32
    addr, addr2 = 0x1000, 0x1000 + stride * h + 256
    await t.setup(w, h, bayer, addr, stride, fmt=19, addr2=addr2, cmo=3)
    await t.wr_ok(SC_H + 0x40, 1)                       # CSC_MATRIX BT.601 full range, as the driver sets it
    rng = np.random.default_rng(19)
    # Off 2026-12-20 (frame 2: CSC_MATRIX 3, BT.601 limited range, taken at its frame start): for k in range(2):
    for k in range(3):
        raw = rng.integers(0, 1 << 10, size=(h, w)).astype(np.int64)
        if k >= 1:
            raw[:, :] = np.clip(raw // 4 + np.arange(w)[None, :] * 12, 0, PMAX)
        mat = 3 if k == 2 else 1
        if k == 2:
            await t.wr_ok(SC_H + 0x40, 3)
        wy, wuv = nv12_model(demosaic(raw, bayer), h, mat)
        t.mem[:] = bytearray([FILL]) * MEM
        await t.send_ppi(raw)
        for _ in range(4000):
            await Timer(100, unit="ns")
            if int(dut.fb_irq.value):
                break
        else:
            raise AssertionError(f"NV12 frame {k}: no frame buffer interrupt, {t.bursts} bursts")
        isr = await t.rd(FB + 0x0C)
        await t.wr_ok(FB + 0x0C, isr & 1)
        for name, base, want in (("Y", addr, wy), ("UV", addr2, wuv)):
            for y in range(want.shape[0]):
                got = np.frombuffer(t.mem, dtype=np.uint8, count=w, offset=base + y * stride).astype(np.int64)
                if not np.array_equal(got, want[y]):
                    x = int(np.argmax(got != want[y]))
                    raise AssertionError(f"NV12 frame {k} {name} line {y} byte {x}: got {got[x]} want {want[y, x]}")
                assert all(b == FILL for b in t.mem[base + y * stride + w:base + (y + 1) * stride]), \
                    f"NV12 frame {k} {name} line {y}: padding written"
            end = base + want.shape[0] * stride
            assert all(b == FILL for b in t.mem[end:end + 64]), f"NV12 frame {k} {name}: written past the plane"
        dut._log.info(f"{CFG} NV12 frame {k} (CSC_MATRIX {mat}): {w}x{h} bit-exact, Y {wy.min()}..{wy.max()}")


@cocotb.test()
async def reg_timeout(dut):
    """review R22: a block that does not answer gets SLVERR and the register port keeps working: the demosaic held in
    reset (write, read), its reset-gpio pulsed at every clock of an access, the writer held in reset, and (async) the
    ISP side reset under an access that waits in the crossing"""
    t = Top(dut)
    await t.start()
    async def check_dmsc(v):
        await t.wr_ok(DMSC + 0x10, v)
        got, r = await t.rd(DMSC + 0x10, resp=True)
        assert (got, r) == (v, OKAY), f"demosaic WIDTH after the reset: {got} resp {r}"

    # 1. held in reset: no AWREADY / ARREADY from the block
    dut.dmsc_resetn.value = 0
    await ClockCycles(t.isp_clk, 8)
    t0 = get_sim_time("ns")
    r = await t.wr(DMSC + 0x10, 77, limit=TO_LIMIT)
    dut._log.info(f"write to the demosaic in reset: BRESP {r} after {get_sim_time('ns') - t0:.0f} ns")
    assert r == SLVERR, f"write to the demosaic in reset: BRESP {r}"
    v, r = await t.rd(DMSC + 0x10, resp=True, limit=TO_LIMIT)
    assert (v, r) == (0, SLVERR), f"read from the demosaic in reset: {v:#x} resp {r}"
    await t.wr_ok(GAMMA + 0x10, 555)                    # the other blocks meanwhile
    assert await t.rd(GAMMA + 0x10) == 555
    dut.dmsc_resetn.value = 1
    await ClockCycles(t.isp_clk, 8)
    await check_dmsc(1234)

    # 2. reset pulse (4 clocks) at every clock from the access to its answer (the request reaches the demosaic a few
    # clocks in; its reset goes through a synchroniser)
    async def pulse(off):
        await ClockCycles(t.isp_clk, off + 1)
        dut.dmsc_resetn.value = 0
        await ClockCycles(t.isp_clk, 4)
        dut.dmsc_resetn.value = 1

    seen = {OKAY: 0, SLVERR: 0}
    for off in range(24 if ASYNC else 12):
        for write in (True, False):
            await RisingEdge(dut.s_axi_aclk)
            p = cocotb.start_soon(pulse(off))
            if write:
                r = await t.wr(DMSC + 0x18, 100 + off, limit=TO_LIMIT)
            else:
                _, r = await t.rd(DMSC + 0x18, resp=True, limit=TO_LIMIT)
            assert r in seen, f"offset {off}: resp {r}"
            seen[r] += 1
            await p
            await ClockCycles(t.isp_clk, 16)
            await check_dmsc(300 + off)
    dut._log.info(f"reset pulses: {seen[OKAY]} answered, {seen[SLVERR]} SLVERR")
    assert seen[SLVERR] > 0, "no pulse cut an access"

    # 3. the writer held in reset (sync, min: on the register port decoder; async: in its crossing)
    if FULL:
        dut.fb_resetn.value = 0
        await ClockCycles(t.mem_clk, 8)
        r = await t.wr(FB + 0x10, 99, limit=TO_LIMIT)
        assert r == SLVERR, f"write to the writer in reset: BRESP {r}"
        dut.fb_resetn.value = 1
        await ClockCycles(t.mem_clk, 8)
        await t.wr_ok(FB + 0x10, 640)
        assert await t.rd(FB + 0x10) == 640
    to = await t.rd(INFO + 0x10)
    dut._log.info(f"register port timeouts {to:#x}")
    assert to == (8 if FULL and not ASYNC else 0), f"register port timeouts {to:#x}"

    # 4. async: an access waiting in the crossing (the demosaic in reset) cut by the ISP side's reset: answered by the
    # crossing at once, not after the pixel block decoder's timeout
    if ASYNC:
        dut.dmsc_resetn.value = 0
        await ClockCycles(t.isp_clk, 8)
        rd = cocotb.start_soon(t.rd(DMSC + 0x10, resp=True, limit=TO_LIMIT))
        await ClockCycles(dut.s_axi_aclk, 200)
        dut.isp_aresetn.value = 0
        t0 = get_sim_time("ns")
        await ClockCycles(t.isp_clk, 16)
        dut.isp_aresetn.value = 1
        v, r = await rd
        dt = get_sim_time("ns") - t0
        dut._log.info(f"read cut by the ISP reset: resp {r} after {dt:.0f} ns")
        assert (v, r) == (0, SLVERR) and dt < 2000, f"read cut by the ISP reset: {v:#x} resp {r} after {dt} ns"
        dut.dmsc_resetn.value = 1
        await ClockCycles(t.isp_clk, 8)
        await check_dmsc(4321)
