# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""cocotb tests for d9isp_gamma (gamma LUT + output bit cut, v_gamma_lut registers).

Frames of random RGB pixels (IN_BPC bits per component, PPC pixels per beat, pixel k = {R, B, G} from the low bits)
go through three random tables with random input gaps and output back-pressure; every output component is compared
with LUT[in] >> (IN_BPC - OUT_BPC).
"""
import os
import random

import numpy as np
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

PPC = int(os.environ.get("ISP_PPC", "4"))
IN_BPC = int(os.environ.get("ISP_BPC", "10"))
OUT_BPC = int(os.environ.get("ISP_OBPC", "8"))
IMAX = (1 << IN_BPC) - 1
OMAX = (1 << OUT_BPC) - 1
# d9isp_gamma defaults (components 0 G, 1 B, 2 R): LUT 0 (red) -> LUT_C0 = 2, LUT 1 (green) -> 0, LUT 2 (blue) -> 1
COMP_OF_LUT = {0: 2, 1: 0, 2: 1}
LUT_BASE = [0x800, 0x1000, 0x1800]
AP_CTRL, GIE, IER, ISR, WIDTH, HEIGHT, FORMAT = 0x00, 0x04, 0x08, 0x0C, 0x10, 0x18, 0x20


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


def rand_luts(rng):
    return [rng.integers(0, IMAX + 1, size=1 << IN_BPC) for _ in range(3)]


async def load_luts(dut, luts, wait=True):
    for n, lut in enumerate(luts):
        for i in range(0, len(lut), 2):
            await axil_write(dut, LUT_BASE[n] + 2 * i, (int(lut[i + 1]) << 16) | int(lut[i]))
    if wait:                                         # P10 (2026-12-20): new tables take effect 4096 clocks after the
        await ClockCycles(dut.ap_clk, 4200)          # last table write (at the next frame start or between frames)


def model(img, luts):
    """img: H x W x 3 components (index 0 = bits [IN_BPC-1:0])."""
    out = np.zeros_like(img)
    for n in range(3):
        c = COMP_OF_LUT[n]
        out[..., c] = luts[n][img[..., c]] >> (IN_BPC - OUT_BPC)
    return out


class Bench:
    def __init__(self, dut, gap=0.15, stall=0.25):
        self.dut = dut
        self.gap = gap
        self.stall = stall
        self.beats = []
        self.accepted = 0

    async def start(self):
        cocotb.start_soon(Clock(self.dut.ap_clk, 2500, unit="ps").start())
        await self.reset()
        cocotb.start_soon(self.monitor())

    async def reset(self, cycles=10):
        d = self.dut
        for n in ("tvalid", "tdata", "tuser", "tlast", "tkeep", "tstrb", "tid", "tdest"):
            getattr(d, "s_axis_video_" + n).value = 0
        for n in ("awvalid", "wvalid", "arvalid"):
            getattr(d, "s_axi_CTRL_" + n).value = 0
        d.s_axi_CTRL_bready.value = 1
        d.s_axi_CTRL_rready.value = 1
        d.ap_rst_n.value = 0
        await ClockCycles(d.ap_clk, cycles)
        d.ap_rst_n.value = 1
        await ClockCycles(d.ap_clk, 5)

    def frame_beats(self, img, sof=True):
        h, w, _ = img.shape
        out = []
        for y in range(h):
            for x in range(0, w, PPC):
                v = 0
                for k in range(PPC):
                    for c in range(3):
                        v |= int(img[y, x + k, c]) << ((3 * k + c) * IN_BPC)
                out.append((v, int(sof and y == 0 and x == 0), int(x == w - PPC)))
        return out

    async def send_beats(self, beats):
        d = self.dut
        i = 0
        while i < len(beats):
            if random.random() >= self.gap:
                d.s_axis_video_tdata.value, d.s_axis_video_tuser.value, d.s_axis_video_tlast.value = beats[i]
                d.s_axis_video_tvalid.value = 1
                while True:
                    await ReadOnly()
                    hs = int(d.s_axis_video_tready.value)
                    await RisingEdge(d.ap_clk)
                    if hs:
                        break
                self.accepted += 1
                i += 1
            else:
                d.s_axis_video_tvalid.value = 0
                await RisingEdge(d.ap_clk)
        d.s_axis_video_tvalid.value = 0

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

    async def wait_beats(self, n, timeout=100000):
        for _ in range(timeout):
            if len(self.beats) >= n:
                return
            await RisingEdge(self.dut.ap_clk)
        raise AssertionError(f"timeout: {len(self.beats)} of {n} output beats")

    def take_frame(self, h, w):
        n = h * w // PPC
        assert len(self.beats) >= n, f"{len(self.beats)} beats, want {n}"
        beats, self.beats = self.beats[:n], self.beats[n:]
        img = np.zeros((h, w, 3), dtype=np.int64)
        for i, (v, u, l) in enumerate(beats):
            y, x = divmod(i * PPC, w)
            assert u == int(i == 0), f"TUSER {u} at beat {i}"
            assert l == int(x == w - PPC), f"TLAST {l} at beat {i}"
            for k in range(PPC):
                for c in range(3):
                    img[y, x + k, c] = (v >> ((3 * k + c) * OUT_BPC)) & OMAX
            assert v >> (3 * PPC * OUT_BPC) == 0, "padding bits not zero"
        return img


def rand_img(h, w):
    return np.random.randint(0, IMAX + 1, size=(h, w, 3))


def compare(got, want, tag):
    bad = np.argwhere(np.any(got != want, axis=-1))
    if len(bad):
        y, x = bad[0]
        raise AssertionError(f"{tag}: {len(bad)} pixels differ, first ({y},{x}): got {tuple(got[y, x])} "
                             f"want {tuple(want[y, x])}")


async def configure(dut, w, h, start=0x81):
    await axil_write(dut, WIDTH, w)
    await axil_write(dut, HEIGHT, h)
    await axil_write(dut, FORMAT, 0)
    if start is not None:
        await axil_write(dut, AP_CTRL, start)


@cocotb.test()
async def regs(dut):
    """Read-back, table reads return 0, ap_start / ap_done / ap_idle, interrupt."""
    b = Bench(dut, gap=0, stall=0)
    await b.start()
    assert (await axil_read(dut, AP_CTRL)) & 0x87 == 0x04
    await configure(dut, 32, 4, start=None)
    assert await axil_read(dut, WIDTH) == 32
    assert await axil_read(dut, HEIGHT) == 4
    assert await axil_read(dut, FORMAT) == 0
    await axil_write(dut, LUT_BASE[1], 0x12345678)
    assert await axil_read(dut, LUT_BASE[1]) == 0
    rng = np.random.default_rng(1)
    luts = rand_luts(rng)
    await load_luts(dut, luts)
    await axil_write(dut, GIE, 1)
    await axil_write(dut, IER, 1)
    await axil_write(dut, AP_CTRL, 0x01)
    img = rand_img(4, 32)
    await b.send_beats(b.frame_beats(img))
    await b.wait_beats(4 * 32 // PPC)
    compare(b.take_frame(4, 32), model(img, luts), "frame")
    assert int(dut.interrupt.value) == 1
    v = await axil_read(dut, AP_CTRL)
    assert v & 0x87 == 0x06, hex(v)
    assert (await axil_read(dut, AP_CTRL)) & 0x02 == 0
    await axil_write(dut, ISR, 1)
    await RisingEdge(dut.ap_clk)                     # the write takes effect one clock after its response is up
    assert int(dut.interrupt.value) == 0


@cocotb.test()
async def isr_write_at_frame_end(dut):
    """R11 (review 2026-12-17): ISR writes (toggling no bit) in back-to-back bus cycles while frames end. A frame end
    in the clock of such a write must still set ISR[0] (the write used to win): checked in every such clock and
    after every frame."""
    from status_race import hammer, start_watch, v
    b = Bench(dut, gap=0.1, stall=0.1)
    await b.start()
    nrng = np.random.default_rng(6)
    luts = rand_luts(nrng)
    await load_luts(dut, luts)
    w, h = 32, 4
    await configure(dut, w, h)
    await axil_write(dut, GIE, 1)
    await axil_write(dut, IER, 1)
    stop = [False]
    hits = start_watch(dut.ap_clk, stop,
                       lambda: v(dut.wr_en) and v(dut.wr_idx) == 3 and v(dut.frame_end) and v(dut.ier) & 1
                       and not v(dut.isr) & 1,
                       lambda: v(dut.isr) & 1, "frame end in the clock of an ISR write lost")
    rng = random.Random(6)
    for f in range(32):
        quiet = [False]
        ham = cocotb.start_soon(hammer(lambda: axil_write(dut, ISR, 0), quiet, dut.ap_clk, rng))
        img = rand_img(h, w)
        await b.send_beats(b.frame_beats(img))
        await b.wait_beats(h * w // PPC)
        await ClockCycles(dut.ap_clk, 10)
        quiet[0] = True
        await ham
        compare(b.take_frame(h, w), model(img, luts), f"frame {f}")
        assert await axil_read(dut, ISR) == 1, f"frame {f}: ISR[0] not set"
        await axil_write(dut, ISR, 1)
    stop[0] = True
    n = await hits
    dut._log.info(f"{n} frame ends in the clock of an ISR write")
    assert n > 0, "no frame end met an ISR write: R11 not exercised"


@cocotb.test()
async def tables_and_frames(dut):
    """Random tables, several frames with gaps and back-pressure; SOF waits for ap_start."""
    b = Bench(dut)
    await b.start()
    rng = np.random.default_rng(2)
    luts = rand_luts(rng)
    await load_luts(dut, luts)
    w, h = 64, 6
    await configure(dut, w, h, start=None)
    img = rand_img(h, w)
    sender = cocotb.start_soon(b.send_beats(b.frame_beats(img)))
    await ClockCycles(dut.ap_clk, 100)
    assert len(b.beats) == 0 and b.accepted <= 2, "frame must wait for ap_start"
    await axil_write(dut, AP_CTRL, 0x81)
    await sender
    await b.wait_beats(h * w // PPC)
    compare(b.take_frame(h, w), model(img, luts), "first frame")
    for f in range(3):
        img = rand_img(h, w)
        await b.send_beats(b.frame_beats(img))
        await b.wait_beats(h * w // PPC)
        compare(b.take_frame(h, w), model(img, luts), f"frame {f}")


@cocotb.test()
async def table_writes_while_streaming(dut):
    """Writing the tables during a frame never disturbs a pixel (writes wait for a free RAM slot)."""
    b = Bench(dut, gap=0.05, stall=0.05)
    await b.start()
    rng = np.random.default_rng(3)
    luts = rand_luts(rng)
    await load_luts(dut, luts)
    w, h = 64, 12
    await configure(dut, w, h)
    img = rand_img(h, w)
    sender = cocotb.start_soon(b.send_beats(b.frame_beats(img)))
    await load_luts(dut, luts)                       # same contents, written while the frame streams
    await sender
    await b.wait_beats(h * w // PPC)
    compare(b.take_frame(h, w), model(img, luts), "frame with table writes")
    luts2 = rand_luts(rng)
    await load_luts(dut, luts2)
    img = rand_img(h, w)
    await b.send_beats(b.frame_beats(img))
    await b.wait_beats(h * w // PPC)
    compare(b.take_frame(h, w), model(img, luts2), "frame after new tables")


TABLES = 0x7C


@cocotb.test()
async def shadow_tables(dut):
    """P10 (2026-12-20): new tables written while a frame streams do not touch it (they go to the other bank); they
    take effect together at the next frame (TABLES shows the banks). A table started (word 0) but not completed
    never takes effect. Fails without P10 (the frame mixes old and new tables; TABLES reads 0)."""
    b = Bench(dut, gap=0, stall=0.05)
    await b.start()
    rng = np.random.default_rng(10)
    A, B, C = rand_luts(rng), rand_luts(rng), rand_luts(rng)
    await load_luts(dut, A)
    v = await axil_read(dut, TABLES)
    assert v == 0x07, f"TABLES {v:#x} after the first tables, want banks 1 1 1, none waiting"
    w, h = 32 * PPC, 64
    await configure(dut, w, h)
    img = rand_img(h, w)
    b.gap = 0.85                                     # a slow frame: the table load runs inside it
    sender = cocotb.start_soon(b.send_beats(b.frame_beats(img)))
    await ClockCycles(dut.ap_clk, 1500)
    await load_luts(dut, B, wait=False)
    assert len(b.beats) < h * w // PPC - 64, "the frame ended before the table load (test premise)"
    for _ in range(20):                              # (the last word may still wait for a free RAM slot)
        v = await axil_read(dut, TABLES)
        if v == 0x77:
            break
    assert v == 0x77, f"TABLES {v:#x} with the new tables written: want all three waiting"
    assert not sender.done(), "the frame ended before the tables were complete (test premise)"
    await sender
    await b.wait_beats(h * w // PPC)
    compare(b.take_frame(h, w), model(img, A), "frame during the table load: old tables only")
    b.gap = 0.1
    await ClockCycles(dut.ap_clk, 4200)
    v = await axil_read(dut, TABLES)
    assert v == 0x00, f"TABLES {v:#x} between frames after the load: want banks 0 0 0, none waiting"
    img = rand_img(h, w)
    await b.send_beats(b.frame_beats(img))
    await b.wait_beats(h * w // PPC)
    compare(b.take_frame(h, w), model(img, B), "next frame: new tables")
    # an incomplete table: started, not finished
    await axil_write(dut, LUT_BASE[0], (int(C[0][1]) << 16) | int(C[0][0]))
    await axil_write(dut, LUT_BASE[0] + 4, (int(C[0][3]) << 16) | int(C[0][2]))
    await ClockCycles(dut.ap_clk, 4200)
    assert await axil_read(dut, TABLES) == 0x00, "an incomplete table is waiting"
    img = rand_img(h, w)
    await b.send_beats(b.frame_beats(img))
    await b.wait_beats(h * w // PPC)
    compare(b.take_frame(h, w), model(img, B), "incomplete table: still the tables in use")
    await load_luts(dut, C)
    img = rand_img(h, w)
    await b.send_beats(b.frame_beats(img))
    await b.wait_beats(h * w // PPC)
    compare(b.take_frame(h, w), model(img, C), "after the complete tables")


@cocotb.test()
async def frame_boundaries(dut):
    """Beats before SOF dropped, rows beyond HEIGHT dropped, early SOF, HEIGHT 0."""
    b = Bench(dut)
    await b.start()
    rng = np.random.default_rng(4)
    luts = rand_luts(rng)
    await load_luts(dut, luts)
    w, h = 32, 4
    await configure(dut, w, h)
    await b.send_beats(b.frame_beats(rand_img(2, w), sof=False))             # junk before the first SOF
    img = rand_img(h + 2, w)
    await b.send_beats(b.frame_beats(img))                                  # 2 rows too many
    img2 = rand_img(h - 1, w)
    await b.send_beats(b.frame_beats(img2))                                 # 1 row short
    img3 = rand_img(h, w)
    await b.send_beats(b.frame_beats(img3))
    await b.wait_beats((2 * h - 1 + h) * w // PPC)
    compare(b.take_frame(h, w), model(img[:h], luts), "frame with extra rows")
    compare(b.take_frame(h - 1, w), model(img2, luts), "short frame")
    compare(b.take_frame(h, w), model(img3, luts), "next frame")
    await axil_write(dut, HEIGHT, 0)                                       # no frame end: pass through
    for _ in range(2):
        img = rand_img(h, w)
        await b.send_beats(b.frame_beats(img))
        await b.wait_beats(h * w // PPC)
        compare(b.take_frame(h, w), model(img, luts), "HEIGHT 0")


@cocotb.test()
async def reset_mid_frame(dut):
    """ap_rst_n inside a frame, then reload and an exact frame."""
    b = Bench(dut)
    await b.start()
    rng = np.random.default_rng(5)
    luts = rand_luts(rng)
    await load_luts(dut, luts)
    w, h = 32, 6
    await configure(dut, w, h)
    beats = b.frame_beats(rand_img(h, w))
    await b.send_beats(beats[:2 * w // PPC])
    await b.reset(3)
    b.beats.clear()
    await configure(dut, w, h)
    img = rand_img(h, w)
    await b.send_beats(b.frame_beats(img))
    await b.wait_beats(h * w // PPC)
    compare(b.take_frame(h, w), model(img, luts), "frame after reset (tables kept)")


@cocotb.test()
async def throughput(dut):
    """One beat per clock without gaps or back-pressure."""
    b = Bench(dut, gap=0, stall=0)
    await b.start()
    rng = np.random.default_rng(6)
    luts = rand_luts(rng)
    await load_luts(dut, luts)
    w, h = 256, 4
    await configure(dut, w, h)
    img = rand_img(h, w)
    beats = b.frame_beats(img)
    d = dut
    i = cycles = 0
    start = None
    while i < len(beats):
        d.s_axis_video_tdata.value, d.s_axis_video_tuser.value, d.s_axis_video_tlast.value = beats[i]
        d.s_axis_video_tvalid.value = 1
        await ReadOnly()
        hs = int(d.s_axis_video_tready.value)
        await RisingEdge(d.ap_clk)
        if hs:
            start = cycles if start is None else start
            i += 1
        cycles += 1
    d.s_axis_video_tvalid.value = 0
    used = cycles - start
    dut._log.info(f"{len(beats)} beats in {used} cycles")
    assert used <= len(beats) + 2
    await b.wait_beats(h * w // PPC)
    compare(b.take_frame(h, w), model(img, luts), "throughput frame")

BYPASS = 0x78


@cocotb.test()
async def bypass(dut):
    """BYPASS: the input's OUT_BPC MSBs pass instead of the tables, taken at each SOF (writes mid-frame wait)."""
    b = Bench(dut)
    await b.start()
    assert await axil_read(dut, BYPASS) == 0, "tables in use out of reset"
    rng = np.random.default_rng(7)
    luts = rand_luts(rng)
    await load_luts(dut, luts)
    w, h = 64, 6
    await configure(dut, w, h)
    want = []
    for f, req in enumerate((1, 0, 1, 1, 0)):
        img = rand_img(h, w)
        sender = cocotb.start_soon(b.send_beats(b.frame_beats(img)))
        await ClockCycles(dut.ap_clk, 40)                     # inside the frame: this one keeps the setting before
        prev = (await axil_read(dut, BYPASS)) & 1
        await axil_write(dut, BYPASS, req)
        await sender
        await b.wait_beats(h * w // PPC)
        got = b.take_frame(h, w)
        compare(got, (img >> (IN_BPC - OUT_BPC)) if prev else model(img, luts), f"frame {f} (bypass {prev})")
        v = await axil_read(dut, BYPASS)
        assert v == ((prev << 8) | req), f"frame {f}: BYPASS reads {v:#x}"
    # the request survives ap_rst_n (the driver's stream reset), as the tables do
    await axil_write(dut, BYPASS, 1)
    await b.reset()
    assert await axil_read(dut, BYPASS) == 0x101, "BYPASS kept over ap_rst_n"
    await configure(dut, w, h)
    img = rand_img(h, w)
    await b.send_beats(b.frame_beats(img))
    await b.wait_beats(h * w // PPC)
    compare(b.take_frame(h, w), img >> (IN_BPC - OUT_BPC), "bypassed frame after ap_rst_n")
