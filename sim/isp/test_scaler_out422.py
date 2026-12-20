# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
"""cocotb tests for d9isp_scaler with RGB in and YUV 4:2:2 / 4:2:0 out (CSC 1, OUT422 1: the IAS1 / RPi scalers of
d9isp_top with HAS_SUB_OUT, 2026-12-19; for NV12 / NV16 / YUYV / UYVY in memory).

RGB frames (test_scaler.py's input) go through V and H, then RGB -> YUV 4:4:4 (test_scaler.csc, BT.601 full range)
for every YUV output mode, then d9isp_scaler_fmt (test_scaler422.py's model): 4:4:4 (COLORMODEOUT 1) as is; 4:2:2
(2) chroma (c[2k-1] + 2 c[2k] + c[2k+1] + 2) >> 2 at the even pixels, Cb on pixel 2k, Cr on 2k + 1, pixel = {C, Y};
4:2:0 (3) that chroma filtered down the columns on the even lines, 0 on the odd lines. RGB out (0) unchanged.
Run: ISP_TOP=d9isp_scaler ISP_OUT422=1 python run_sim.py (ISP_PPC 2 or 4).
"""
import numpy as np
import cocotb
from cocotb.triggers import ClockCycles

import test_scaler as ts
import test_scaler422 as t4
from test_scaler import axil_write, axil_read, lanczos_table, random_table, rate_of

PPC, BPC, PMAX = ts.PPC, ts.BPC, ts.PMAX
H_BASE, V_BASE = ts.H_BASE, ts.V_BASE
RGB, YUV444, YUV422, YUV420 = 0, 1, 2, 3
MODES = (RGB, YUV444, YUV422, YUV420)


# ------------------------------------------------------------------------------------------------ model
def model(img, w_out, h_out, cv, ch, mode, mat=0):
    """expected output: [h][w][3] (RGB: G, B, R; 4:4:4: Y, U, V) or [h][w][2] (Y, C); mat: CSC_MATRIX"""
    out = ts.model(img, w_out, h_out, cv, ch, yuv=mode != RGB, mat=mat)
    if mode in (RGB, YUV444):
        return out
    Yh, Uh, Vh = out[..., 0], out[..., 1], out[..., 2]
    c = np.empty((h_out, w_out), dtype=np.int64)
    c[:, 0::2] = t4.down(Uh)
    c[:, 1::2] = t4.down(Vh)
    if mode == YUV420:
        rows = 2 * np.arange((h_out + 1) // 2)
        g = lambda k: c[np.clip(k, 0, h_out - 1)]
        f = (g(rows - 1) + 2 * g(rows) + g(rows + 1) + 2) >> 2
        c = np.zeros_like(c)
        c[0::2] = f
    return np.stack([Yh, c], axis=-1)


# ------------------------------------------------------------------------------------------------ bench
async def configure(dut, w_in, h_in, w_out, h_out, mode, cv=None, ch=None, start=True, mat=0):
    """the driver's stream-on sequence for RGB in (RBG888_1X24 / RBG101010_1X30), COLORMODEOUT = mode"""
    await ts.configure(dut, w_in, h_in, w_out, h_out, cv, ch, start=False)
    await axil_write(dut, H_BASE + ts.H_CMO, mode)
    await axil_write(dut, H_BASE + ts.H_CSC_MATRIX, mat)
    if start:
        await axil_write(dut, H_BASE + ts.AP_CTRL, 0x81)
        await axil_write(dut, V_BASE + ts.AP_CTRL, 0x81)
        await axil_write(dut, ts.GPIO_BASE, 0x3)


class Bench(t4.Bench):
    frame_beats = ts.Bench.frame_beats          # RGB in; take() of test_scaler422 (2 or 3 components out)


class BurstyBench(Bench):
    monitor = ts.BurstyBench.monitor


async def run_frame(b, img, w_out, h_out, cv, ch, mode, tag="", mat=0):
    await b.send_beats(b.frame_beats(img))
    await b.wait_beats(b.nbeats(h_out, w_out))
    t4.compare(b.take(h_out, w_out, mode), model(img, w_out, h_out, cv, ch, mode, mat),
               f"{tag} mode {mode} matrix {mat}")


async def new_bench(dut, **kw):
    b = Bench(dut, **kw)
    await b.start()
    return b


# ------------------------------------------------------------------------------------------------ tests
@cocotb.test()
async def regs_and_identity(dut):
    """COLORMODEOUT reads back; 1:1 with the identity row: the conversion and subsampling alone, every mode"""
    b = await new_bench(dut)
    lz = lanczos_table()
    rng = np.random.default_rng(11)
    for mode in MODES:
        await configure(dut, 32, 8, 32, 8, mode, lz, lz)
        assert await axil_read(dut, H_BASE + ts.H_CMO) == mode
        await run_frame(b, ts.rand_img(8, 32, rng), 32, 8, lz, lz, mode, "1:1")


@cocotb.test()
async def matrices(dut):
    """CSC_MATRIX 0..4 (5..7 read back 0) in every YUV mode, random and saturated colours (U / V clamps)"""
    b = await new_bench(dut)
    lz = lanczos_table()
    rng = np.random.default_rng(17)
    # Off 2026-12-20 (limited range sets 3 / 4): for v, want in ((1, 1), (2, 2), (3, 0), (0, 0)):
    for v, want in ((1, 1), (2, 2), (3, 3), (4, 4), (5, 0), (7, 0), (0, 0)):
        await axil_write(dut, H_BASE + ts.H_CSC_MATRIX, v)
        assert await axil_read(dut, H_BASE + ts.H_CSC_MATRIX) == want, f"CSC_MATRIX {v}"
    sat = np.zeros((6, 32, 3), dtype=np.int64)          # G, B, R: primaries, secondaries, white, black
    for i, (g, bl, r) in enumerate(((0, 0, 1), (1, 0, 0), (0, 1, 0), (1, 1, 0), (0, 1, 1), (1, 0, 1))):
        sat[i, :16] = (g * PMAX, bl * PMAX, r * PMAX)
        sat[i, 16:] = PMAX if i % 2 else 0
    # Off 2026-12-20 (limited range sets 3 / 4): for mat in (0, 1, 2):
    for mat in (0, 1, 2, 3, 4):
        for mode in (YUV444, YUV422, YUV420):
            await configure(dut, 32, 6, 32, 6, mode, lz, lz, mat=mat)
            await run_frame(b, sat, 32, 6, lz, lz, mode, "saturated", mat)
            await configure(dut, 40, 12, 32, 10, mode, lz, lz, mat=mat)
            await run_frame(b, ts.rand_img(12, 40, rng), 32, 10, lz, lz, mode, "random", mat)


@cocotb.test()
async def scaled_all_modes(dut):
    """down, up and mixed ratios, random and smooth images, Lanczos and random tables, every output mode"""
    b = await new_bench(dut)
    rng = np.random.default_rng(12)
    lz = lanczos_table()
    rt = random_table(rng)
    cases = [((64, 40), (40, 24), lz, lz), ((32, 20), (56, 34), lz, lz), ((64, 16), (40, 30), lz, rt),
             ((48, 30), (64, 18), rt, lz), ((96, 24), (24, 12), lz, lz)]
    for (wi, hi), (wo, ho), cv, ch in cases:
        for mode in MODES:
            await configure(dut, wi, hi, wo, ho, mode, cv, ch)
            img = ts.rand_img(hi, wi, rng) if mode != YUV420 else ts.smooth_img(hi, wi)
            await run_frame(b, img, wo, ho, cv, ch, mode, f"{wi}x{hi}->{wo}x{ho}")
            await run_frame(b, ts.rand_img(hi, wi, rng), wo, ho, cv, ch, mode, f"{wi}x{hi}->{wo}x{ho} b")


@cocotb.test()
async def camera_sizes(dut):
    """sensor lines to the camera HAL sizes: 4208 -> 1920 (IAS1 4:3 / 16:9 modes), 1920 -> 3840 (line buffer)"""
    b = await new_bench(dut, gap=0.05, stall=0.2)
    rng = np.random.default_rng(13)
    lz = lanczos_table()
    for (wi, hi), (wo, ho), mode in (((4208, 4), (1920, 3), YUV420), ((4208, 4), (1440, 3), YUV422),
                                     ((1920, 3), (3840, 6), YUV420), ((4656, 3), (4656, 3), YUV420)):
        await configure(dut, wi, hi, wo, ho, mode, lz, lz)
        await run_frame(b, ts.rand_img(hi, wi, rng), wo, ho, lz, lz, mode, f"{wi}x{hi}->{wo}x{ho}")


@cocotb.test()
async def yuv420_lines_and_mode_changes(dut):
    """4:2:0 odd / even heights, one-line frames, frames back to back, mode changes between frames"""
    b = await new_bench(dut)
    rng = np.random.default_rng(14)
    lz = lanczos_table()
    for (wi, hi), (wo, ho) in (((24, 9), (24, 7)), ((24, 6), (20, 8)), ((24, 4), (24, 1)), ((40, 3), (36, 2))):
        await configure(dut, wi, hi, wo, ho, YUV420, lz, lz)
        await run_frame(b, ts.rand_img(hi, wi, rng), wo, ho, lz, lz, YUV420, f"{wi}x{hi}->{wo}x{ho}")
    await configure(dut, 32, 10, 28, 9, YUV420, lz, lz)
    imgs = [ts.rand_img(10, 32, rng) for _ in range(3)]
    await b.send_beats([bt for im in imgs for bt in b.frame_beats(im)])
    await b.wait_beats(3 * b.nbeats(9, 28))
    for i, im in enumerate(imgs):
        t4.compare(b.take(9, 28, YUV420), model(im, 28, 9, lz, lz, YUV420), f"back to back {i}")
    for mode in (RGB, YUV422, YUV420, YUV444, YUV420):
        await ClockCycles(dut.aclk_axis, 50)
        await axil_write(dut, H_BASE + ts.H_CMO, mode)
        await run_frame(b, ts.rand_img(10, 32, rng), 28, 9, lz, lz, mode, "mode change")


@cocotb.test()
async def output_stalls(dut):
    """output ready in long bursts (4:2:0 runs a line behind): whole frames, exact"""
    b = BurstyBench(dut, gap=0.0, stall=0.0)
    await b.start()
    rng = np.random.default_rng(15)
    lz = lanczos_table()
    for mode in (YUV420, YUV422):
        await configure(dut, 512, 6, 640, 7, mode, lz, lz)
        for _ in range(2):
            await run_frame(b, ts.rand_img(6, 512, rng), 640, 7, lz, lz, mode, "stalls")


@cocotb.test()
async def throughput(dut):
    """1:1 at full rate, no stalls: about one input beat per clock in 4:2:0 too"""
    b = await new_bench(dut, gap=0.0, stall=0.0)
    lz = lanczos_table()
    rng = np.random.default_rng(16)
    w, h = 512, 12
    for mode in (RGB, YUV420):
        await configure(dut, w, h, w, h, mode, lz, lz)
        beats = b.frame_beats(ts.rand_img(h, w, rng))
        t0 = cocotb.utils.get_sim_time("ns")
        await b.send_beats(beats)
        t1 = cocotb.utils.get_sim_time("ns")
        await b.wait_beats(b.nbeats(h, w))
        b.beats = []
        cyc = (t1 - t0) / 2.5
        dut._log.info(f"mode {mode}: {len(beats)} input beats in {cyc:.0f} cycles")
        assert cyc < 1.15 * len(beats), "input slower than 1.15 cycles per beat"
