"""cocotb tests for isp_awb + isp_ae (tb_isp.v).

Frames are small Bayer images (W x H, RAW10, PPC pixels per beat) driven with
random input gaps and random output back-pressure.
"""
import os
import random

import numpy as np
import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, ReadOnly, RisingEdge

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
AE_FRAMES, AE_I2C_STAT, AE_SIZE, AE_ID = 0x58, 0x5C, 0x60, 0x7C
AE_AGLIM, AE_GAIN_REG, AE_MAN_AG, AE_CUR_AG = 0x3C, 0x64, 0x68, 0x6C
AWB_BYPASS = AE_BYPASS = 0x78        # [0] requested, [8] in effect for the current frame


def again_of(code):
    """AR1335 global_gain analog part: 2^(c-1) * (1 + f/16); 0 = never written (1.0)."""
    c, f = (code >> 4) & 7, code & 15
    if code == 0 or c == 0:
        return 1.0
    return (1 << (c - 1)) * (1 + f / 16)


# --------------------------------------------------------------------------- AXI-Lite
async def axil_write(dut, pfx, addr, data):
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
        d.om_scl_low.value = 0
        d.om_sda_low.value = 0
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


async def wait_sensor_commits(dut, n, cycles=120000):
    """Wait until the sensor model has committed n grouped writes and the writer is idle."""
    for _ in range(cycles):
        await RisingEdge(dut.aclk)
        if int(dut.sens_commits.value) >= n and not int(dut.u_ae.i2c_busy.value) \
                and not int(dut.u_ae.i2c_req.value):
            return
    assert False, f"sensor commits {int(dut.sens_commits.value)} < {n}"


# --------------------------------------------------------------------------- tests
@cocotb.test()
async def test_ids_and_bypass(dut):
    """IDs read back; with both blocks disabled the stream passes unchanged."""
    b = await start(dut)
    assert await axil_read(dut, "awb", AWB_ID) == 0x41574231
    assert await axil_read(dut, "ae", AE_ID) == 0x41455F31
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
    await axil_write(dut, "ae", AE_CTRL, 0b10011)       # enable, auto, irq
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

    scale["s"] = 2.2                                     # bright scene -> gain < 1
    b.out.clear()
    await run_frames(b, gen, 20)
    mean = b.out[-1].mean()
    dg = await axil_read(dut, "ae", AE_CUR_DG) / ONE
    dut._log.info(f"bright scene: dgain {dg:.3f}, output mean {mean:.1f}")
    assert dg < 1.0
    assert abs(mean - 256) < 256 * 0.04


@cocotb.test()
async def test_ae_sensor_i2c(dut):
    """AE with sensor control: exposure written over I2C (grouped hold), sensor model with
    2-frame latency; converges with residual digital gain ~1.0."""
    b = await start(dut, gap=0.02, stall=0.02, blank=21000)    # frame > one I2C sequence
    rng = np.random.default_rng(5)
    hist = []                                                  # committed exposure at each frame start

    def gen(f):
        hist.append(int(dut.sens_exp.value) or 1000)
        lines = hist[f - 1] if f >= 1 else hist[0]             # latency: visible 2 frames after the write
        base = rng.uniform(0.6, 1.4, size=(H, W)) * 0.75 * lines   # target 256 -> ~341 lines
        return np.clip(np.round(base), 0, PMAX).astype(np.int64)

    await axil_write(dut, "awb", AWB_CTRL, 0b0110)       # AWB off
    await axil_write(dut, "ae", AE_MINCNT, 16)
    await axil_write(dut, "ae", AE_TARGET, (4 << 16) | 256)
    await axil_write(dut, "ae", AE_LOOP, (2 << 16) | (1 << 8) | 1)  # delay 2, speed 1/2
    await axil_write(dut, "ae", AE_LLIM, (2000 << 16) | 8)
    await axil_write(dut, "ae", AE_MAN_LINES, 1000)
    await axil_write(dut, "ae", AE_CTRL, 0b01111)        # enable, auto, sensor, hold
    n = 45
    await run_frames(b, gen, n)
    lines = await axil_read(dut, "ae", AE_CUR_LINES)
    dg = await axil_read(dut, "ae", AE_CUR_DG) / ONE
    st = await axil_read(dut, "ae", AE_I2C_STAT)
    mean = b.out[-1].mean()
    dut._log.info(f"sensor lines {lines} (model sees {int(dut.sens_exp.value)}), dgain {dg:.3f}, "
                  f"mean {mean:.1f}, i2c writes {st & 0xFFFF} nacks {(st >> 16) & 0xFF} arb {st >> 24}, "
                  f"commits {int(dut.sens_commits.value)}")
    assert int(dut.bus_errors.value) == 0
    assert (st >> 16) == 0, "I2C NACK / arbitration errors"
    assert int(dut.sens_exp.value) == lines
    assert int(dut.sens_hold.value) == 0, "group hold left set"
    assert 300 < lines < 390
    assert 0.99 <= dg < 1.02
    assert abs(mean - 256) < 256 * 0.05


@cocotb.test()
async def test_ae_analog_gain(dut):
    """Exposure beyond the line limit goes to sensor analog gain (AR1335 steps, written in
    the same grouped hold as the lines), the remainder to digital gain; manual analog gain."""
    b = await start(dut, gap=0.02, stall=0.02, blank=30000)   # frame > hold+lines+gain+hold
    rng = np.random.default_rng(6)
    hist = []                                                  # (lines, gain code) at each frame start
    scene = {"k": 0.75}

    def gen(f):
        hist.append((int(dut.sens_exp.value) or 1000, int(dut.sens_gain.value)))
        lines, code = hist[-2] if len(hist) >= 2 else hist[-1]  # visible 2 frames after the write
                                                                # (f restarts with each run_frames)
        base = rng.uniform(0.6, 1.4, size=(H, W)) * scene["k"] * lines * again_of(code)
        return np.clip(np.round(base), 0, PMAX).astype(np.int64)

    assert await axil_read(dut, "ae", AE_CTRL) == 0x4B          # enable, auto, hold, analog gain
    assert await axil_read(dut, "ae", AE_GAIN_REG) == (0x2000 << 16) | 0x305E
    assert await axil_read(dut, "ae", AE_AGLIM) == (0x1F00 << 16) | 0x0400
    await axil_write(dut, "awb", AWB_CTRL, 0b0110)              # AWB off
    await axil_write(dut, "ae", AE_MINCNT, 16)
    await axil_write(dut, "ae", AE_TARGET, (4 << 16) | 256)
    await axil_write(dut, "ae", AE_LOOP, (2 << 16) | (1 << 8) | 1)   # delay 2, speed 1/2
    await axil_write(dut, "ae", AE_LLIM, (200 << 16) | 8)        # lines capped at 200
    await axil_write(dut, "ae", AE_MAN_LINES, 1000)
    await axil_write(dut, "ae", AE_CTRL, 0b1001111)              # enable, auto, sensor, hold, analog

    async def check(label, a_lo, a_hi, d_lo, d_hi):
        lines = await axil_read(dut, "ae", AE_CUR_LINES)
        dg = await axil_read(dut, "ae", AE_CUR_DG) / ONE
        cur = await axil_read(dut, "ae", AE_CUR_AG)
        st = await axil_read(dut, "ae", AE_I2C_STAT)
        code, ag = cur >> 16, (cur & 0xFFFF) / ONE
        mean = b.out[-1].mean()
        dut._log.info(f"{label}: lines {lines}, analog {ag:.4f} (code {code:#06x}, sensor "
                      f"{int(dut.sens_gain.value):#06x}), digital {dg:.4f}, mean {mean:.1f}, "
                      f"i2c writes {st & 0xFFFF} nacks {(st >> 16) & 0xFF} arb {st >> 24}")
        assert int(dut.bus_errors.value) == 0
        assert (st >> 16) == 0, "I2C NACK / arbitration errors"
        assert int(dut.sens_hold.value) == 0, "group hold left set"
        assert lines == 200 and int(dut.sens_exp.value) == 200
        assert int(dut.sens_gain.value) == code and (code & 0xFF80) == 0x2000
        assert abs(again_of(code) - ag) < 1e-9, "CUR_AGAIN does not match the code"
        assert a_lo <= ag <= a_hi, ag
        assert d_lo <= dg <= d_hi, dg
        assert abs(mean - 256) < 256 * 0.05

    # needs L x A = 256 / 0.75 = 341 -> 200 lines, analog ~1.7 (fine steps of 1/16), digital ~1.0
    await run_frames(b, gen, 45)
    await check("analog in range", 1.6, 1.75, 1.0, 1.0625 + 1 / ONE)

    # 6x darker: needs 2048 -> analog at its 7.75 limit, digital ~1.32 for the rest
    scene["k"] = 0.125
    b.out.clear()
    await run_frames(b, gen, 30)
    await check("analog at max", 7.75, 7.75, 1.25, 1.40)
    assert int(dut.sens_gain.value) == 0x203F

    # manual: lines 500, analog 2.75 -> coarse 2, fine 6 -> code 0x2026
    await axil_write(dut, "ae", AE_MAN_LINES, 500)
    await axil_write(dut, "ae", AE_MAN_AG, 0x0B00)
    await axil_write(dut, "ae", AE_CTRL, 0b1001101)              # enable, manual, sensor, hold, analog
    for _ in range(80000):
        await RisingEdge(dut.aclk)
        if int(dut.sens_gain.value) == 0x2026 and int(dut.sens_exp.value) == 500 \
                and not int(dut.u_ae.i2c_busy.value):
            break
    assert int(dut.sens_exp.value) == 500
    assert int(dut.sens_gain.value) == 0x2026, hex(int(dut.sens_gain.value))
    assert await axil_read(dut, "ae", AE_CUR_AG) == (0x2026 << 16) | 0x0B00
    assert int(dut.bus_errors.value) == 0


@cocotb.test()
async def test_i2c_shared_bus(dut):
    """The writer waits while the other master (AXI IIC) owns the bus, then writes correctly."""
    b = await start(dut)
    await axil_write(dut, "awb", AWB_CTRL, 0b0110)
    await axil_write(dut, "ae", AE_MAN_LINES, 777)
    # other master: START, hold SCL low for a while
    dut.om_sda_low.value = 1
    await ClockCycles(dut.aclk, 80)
    dut.om_scl_low.value = 1
    await ClockCycles(dut.aclk, 50)
    # request a manual sensor write while the bus is busy
    await axil_write(dut, "ae", AE_CTRL, 0b01101)        # enable, manual, sensor, hold
    seen = 0
    for _ in range(6000):
        await RisingEdge(dut.aclk)
        seen |= int(dut.u_ae.ae_scl_low.value) | int(dut.u_ae.ae_sda_low.value)
    assert seen == 0, "writer drove the bus while it was busy"
    # other master: release SCL, then STOP
    dut.om_scl_low.value = 0
    await ClockCycles(dut.aclk, 80)
    dut.om_sda_low.value = 0
    for _ in range(40000):
        await RisingEdge(dut.aclk)
        if int(dut.sens_commits.value) and not int(dut.u_ae.i2c_busy.value):
            break
    assert int(dut.sens_exp.value) == 777
    assert int(dut.sens_hold.value) == 0
    assert int(dut.bus_errors.value) == 0
    # mux select (bare-metal option) + new value
    await axil_write(dut, "ae", 0x34, (0x02 << 8) | 0x74)
    await axil_write(dut, "ae", AE_CTRL, 0b101101)       # + mux
    await axil_write(dut, "ae", AE_MAN_LINES, 1234)
    for _ in range(60000):
        await RisingEdge(dut.aclk)
        if int(dut.sens_exp.value) == 1234 and not int(dut.u_ae.i2c_busy.value):
            break
    assert int(dut.sens_exp.value) == 1234
    assert int(dut.mux_reg.value) == 0x02
    st = await axil_read(dut, "ae", AE_I2C_STAT)
    assert (st >> 16) == 0, hex(st)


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
    """AE BYPASS stops every sensor write (manual and auto); clearing it resynchronises and
    writes the integration time and analog gain again, even if they did not change."""
    b = await start(dut)
    rng = np.random.default_rng(9)
    await axil_write(dut, "awb", AWB_CTRL, 0b0110)              # AWB off
    await axil_write(dut, "ae", AE_MINCNT, 16)
    await axil_write(dut, "ae", AE_MAN_LINES, 500)
    await axil_write(dut, "ae", AE_MAN_AG, 0x0800)              # 2.0 -> coarse 2, fine 0 -> 0x2020
    await axil_write(dut, "ae", AE_CTRL, 0b1001101)             # enable, manual, sensor, hold, analog
    await wait_sensor_commits(dut, 1)
    assert int(dut.sens_exp.value) == 500 and int(dut.sens_gain.value) == 0x2020
    w0 = (await axil_read(dut, "ae", AE_I2C_STAT)) & 0xFFFF
    c0 = int(dut.sens_commits.value)

    await axil_write(dut, "ae", AE_BYPASS, 1)
    await axil_write(dut, "ae", AE_MAN_LINES, 900)              # would be written without BYPASS
    await axil_write(dut, "ae", AE_MAN_AG, 0x0C00)              # 3.0
    await run_frames(b, lambda f: rand_frame(rng), 2)
    await axil_write(dut, "ae", AE_CTRL, 0b1001111)             # auto as well, dark scene
    await run_frames(b, lambda f: rand_frame(rng, 0, 64), 3)
    await ClockCycles(dut.aclk, 30000)
    assert (await axil_read(dut, "ae", AE_I2C_STAT)) & 0xFFFF == w0, "AE wrote while bypassed"
    assert int(dut.sens_commits.value) == c0
    assert int(dut.sens_exp.value) == 500 and int(dut.sens_gain.value) == 0x2020
    assert await axil_read(dut, "ae", AE_BYPASS) == 0x101

    # back to the old manual values, clear BYPASS: both are written once more
    await axil_write(dut, "ae", AE_MAN_LINES, 500)
    await axil_write(dut, "ae", AE_MAN_AG, 0x0800)
    await axil_write(dut, "ae", AE_CTRL, 0b1001101)
    await axil_write(dut, "ae", AE_BYPASS, 0)
    await run_frames(b, lambda f: rand_frame(rng), 2)
    await wait_sensor_commits(dut, c0 + 1)
    st = await axil_read(dut, "ae", AE_I2C_STAT)
    assert st & 0xFFFF == w0 + 1, f"writes {st & 0xFFFF}, expected {w0 + 1}"
    assert (st >> 16) == 0, hex(st)
    assert int(dut.sens_exp.value) == 500 and int(dut.sens_gain.value) == 0x2020
    assert await axil_read(dut, "ae", AE_BYPASS) == 0
    assert int(dut.bus_errors.value) == 0
