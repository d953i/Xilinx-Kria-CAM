#!/usr/bin/env python3
# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""Build a testbench with Verilator and run its cocotb tests.

    python run_sim.py                          # tb_d9isp (d9isp_awb + d9isp_ae), PPC=2 (4K-UHD), all tests
    ISP_PPC=1 python run_sim.py                # PPC=1 (FullHD configuration)
    python run_sim.py test_ae_digital          # one test
    ISP_TOP=tb_d9isp_ccm python run_sim.py     # d9isp_ccm (test_ccm.py), ISP_BPC=10 (default) or 8;
                                               # ISP_CCM_CAL=1: with the IAS1 reset defaults (matrix, offsets, BYPASS 0)
    ISP_TOP=d9isp_csi2rx python run_sim.py     # CSI-2 RX controller (test_csi2rx.py): ISP_DT=0x2B (RAW10, default),
                                               # 0x1E (YUV422 8-bit), 0x2A (RAW8), 0x2C (RAW12); ISP_LANES=4
    ISP_TOP=d9isp_demosaic python run_sim.py   # demosaic (test_demosaic.py): ISP_PPC=1/2/4, ISP_BPC=10 or 8
    ISP_TOP=tb_raw_chain python run_sim.py     # CSI-2 RX -> DPC -> LSC -> BNR -> demosaic (test_raw_chain.py): ISP_AW=12 or 11,
                                               # ISP_PPC=2/4, ISP_CHAIN=ias1 or rpi (line timing, video clock)
    ISP_TOP=d9isp_dpc python run_sim.py        # defect pixel correction (test_dpc.py): ISP_PPC=1/2/4
    ISP_TOP=d9isp_lsc python run_sim.py        # lens shading correction (test_lsc.py): ISP_PPC=1/2/4
    ISP_TOP=d9isp_bnr python run_sim.py        # Bayer noise reduction (test_bnr.py): ISP_PPC=1/2/4
    ISP_TOP=d9isp_sharp python run_sim.py      # sharpening (test_sharp.py): ISP_PPC=1/2/4, ISP_BPC=10 or 8
    ISP_TOP=d9isp_scaler python run_sim.py     # scaler (test_scaler.py): ISP_PPC=1/2/4, ISP_BPC=10 or 8
    ISP_TOP=d9isp_scaler ISP_IN422=1 python run_sim.py
                                               # the IAS0 scaler, YUV 4:2:2 in (test_scaler422.py): ISP_PPC=2/4;
                                               # ISP_S_TDATA_W=32 ISP_S_TDEST_W=10: its input bus in the design
    ISP_TOP=d9isp_scaler ISP_OUT422=1 python run_sim.py
                                               # RGB in, 4:2:2 / 4:2:0 out too (OUT422, the IAS1 / RPi scalers with
                                               # d9isp_top HAS_SUB_OUT; test_scaler_out422.py): ISP_PPC=2/4
    ISP_TOP=d9isp_frmbuf_wr python run_sim.py  # frame buffer writer (test_frmbuf.py): ISP_PPC=4 ISP_BPC=10 (IAS1),
                                               # 2 / 8 (IAS0); ISP_IN422=1: the 4:2:2-only writer (IAS0 without
                                               # a scaler: 32-bit stream, TDEST 10)
    ISP_TOP=d9isp_top python run_sim.py        # the whole pipeline behind one register port (test_top.py):
                                               # ISP_TOP_CFG=async (3 clocks, default), fb (2 clocks: registers,
                                               # ISP = writer), sync (1 clock), min (no
                                               # receiver / DPC / LSC / BNR / sharpening / writer); ISP_PPC=2/4

Needs cocotb >= 2.0, numpy and Verilator >= 5.036 on PATH.
"""
import os
import re
import sys
from pathlib import Path

from cocotb_tools.runner import get_runner

HERE = Path(__file__).resolve().parent
RTL = HERE.parent.parent / "sources" / "isp"

TESTS = {"tb_d9isp": "test_isp", "tb_d9isp_ccm": "test_ccm", "d9isp_csi2rx": "test_csi2rx",
         "d9isp_demosaic": "test_demosaic", "d9isp_gamma": "test_gamma", "d9isp_scaler": "test_scaler",
         "d9isp_frmbuf_wr": "test_frmbuf", "d9isp_dpc": "test_dpc", "d9isp_lsc": "test_lsc", "d9isp_bnr": "test_bnr",
         "d9isp_sharp": "test_sharp", "tb_raw_chain": "test_raw_chain", "d9isp_top": "test_top"}
TOP_CFGS = {"async": {"ISP_ASYNC": 1, "MEM_ASYNC": 1, "MEM_LITE_ASYNC": 1},
            # fb (2026-12-22): ISP and writer on one clock, the register port on another (the block design with
            # ISP_CLK_MHZ = FRMBUF_CLK_MHZ / PIPE_CLK fb: registers 200 MHz, pipeline 333.333 MHz)
            "fb": {"ISP_ASYNC": 1, "MEM_ASYNC": 0, "MEM_LITE_ASYNC": 1},
            "sync": {},
            "min": {"HAS_CSI2RX": 0, "HAS_DPC": 0, "HAS_LSC": 0, "HAS_BNR": 0, "HAS_SHARP": 0, "HAS_FRMBUF": 0}}


def one_clock_wrapper():
    """d9isp_top with isp_clk and mem_clk tied to s_axi_aclk (its sync configurations). cocotb's clocks are separate
    signals: three of them with the same edges would race in Verilator (one domain's flops update before another's
    sample), which the hardware's single clock net does not do. The wrapper has d9isp_top's ports and parameters but
    those two clocks (the header is taken from d9isp_top.v)."""
    src = (RTL / "d9isp_top.v").read_text()
    src = re.sub(r"//[^\n]*", "", src)
    head = src[src.index("module d9isp_top"):src.index(");", src.index("input  wire"))]
    params = re.findall(r"parameter\s+(\w+)\s*=", head)
    head = re.sub(r"\(\*[^*]*\*\)", "", head)
    head = re.sub(r"\n\s*input\s+wire\s+(isp_clk|mem_clk),", "", head)
    head = head.replace("module d9isp_top", "module tb_d9isp_top_1clk", 1)
    inst = ", ".join(f".{p}({p})" for p in params if p not in ("RTW", "OTW"))
    return (f"{head});\nwire isp_clk = s_axi_aclk;\nwire mem_clk = s_axi_aclk;\n"
            f"d9isp_top #({inst}) u_top (.*);\nendmodule\n")


def fb_clock_wrapper():
    """d9isp_top with mem_clk tied to isp_clk (ISP_TOP_CFG fb: ISP and writer on one clock net, the register port on
    its own), for the same reason as one_clock_wrapper: the wrapper has d9isp_top's ports but mem_clk."""
    src = (RTL / "d9isp_top.v").read_text()
    src = re.sub(r"//[^\n]*", "", src)
    head = src[src.index("module d9isp_top"):src.index(");", src.index("input  wire"))]
    params = re.findall(r"parameter\s+(\w+)\s*=", head)
    head = re.sub(r"\(\*[^*]*\*\)", "", head)
    head = re.sub(r"\n\s*input\s+wire\s+mem_clk,", "", head)
    head = head.replace("module d9isp_top", "module tb_d9isp_top_fbclk", 1)
    inst = ", ".join(f".{p}({p})" for p in params if p not in ("RTW", "OTW"))
    return f"{head});\nwire mem_clk = isp_clk;\nd9isp_top #({inst}) u_top (.*);\nendmodule\n"


def main():
    top = os.environ.get("ISP_TOP", "tb_d9isp")
    ppc = int(os.environ.get("ISP_PPC", "2"))
    bpc = int(os.environ.get("ISP_BPC", "10"))
    dt = int(os.environ.get("ISP_DT", "0x2B"), 0)
    lanes = int(os.environ.get("ISP_LANES", "4"))
    params = {"PPC": ppc}
    tag = f"ppc{ppc}"
    obpc = int(os.environ.get("ISP_OBPC", "8"))
    if top == "d9isp_csi2rx":
        params.update({"DT": dt, "LANES": lanes})
        tag = f"{top}_ppc{ppc}_dt{dt:02x}_l{lanes}"
    elif top == "d9isp_gamma":
        params.update({"IN_BPC": bpc, "OUT_BPC": obpc})
        tag = f"{top}_ppc{ppc}_in{bpc}_out{obpc}"
    elif top == "tb_raw_chain":
        params["AW"] = int(os.environ.get("ISP_AW", "12"))
        tag = f"{top}_ppc{ppc}_aw{params['AW']}"
    elif top == "d9isp_top":
        cfg = os.environ.get("ISP_TOP_CFG", "async")
        params.update({"MAX_COLS": 1024, "BAYER_DEFAULT": 1, **TOP_CFGS[cfg]})
        tag = f"{top}_ppc{ppc}_{cfg}"
        if cfg == "fb":
            top = "tb_d9isp_top_fbclk"          # two clock nets: s_axi_aclk, and isp_clk also as mem_clk
        elif cfg != "async":
            top = "tb_d9isp_top_1clk"           # one clock net: s_axi_aclk also as isp_clk and mem_clk
    elif top != "tb_d9isp":
        params["BPC"] = bpc
        tag = f"{top}_ppc{ppc}_bpc{bpc}"
        if top == "d9isp_frmbuf_wr" and os.environ.get("ISP_ADDR_W"):    # writer address bits (default 49)
            params["ADDR_W"] = int(os.environ["ISP_ADDR_W"])
            tag += f"_aw{params['ADDR_W']}"
        if top == "d9isp_frmbuf_wr" and os.environ.get("ISP_IN422", "0") == "1":
            # the 4:2:2-only writer behind a CSI-2 receiver (IAS0 without a scaler, 2026-12-22)
            params.update({"IN422": 1, "TDATA_W": ((2 * ppc * bpc + 7) // 8) * 8, "TDEST_W": 10})
            tag += "_422"
    if top == "tb_d9isp_ccm" and os.environ.get("ISP_CCM_CAL", "0") == "1":
        # a calibrated set with offsets, processing on (create_project.tcl passes the IAS1 matrix the same way)
        params.update({"BYPASS_DEFAULT": 0, "M_DEFAULT": "144'h0B78F9FAFE8EFE73070BFE820024F97A0A63",
                       "O_DEFAULT": "36'hFB0FB0FB0"})
        tag += "_cal"
    in422 = top == "d9isp_scaler" and os.environ.get("ISP_IN422", "0") == "1"
    if in422:
        params.update({"IN422": 1, "CSC": 2})
        tag += "_422"
    out422 = top == "d9isp_scaler" and not in422 and os.environ.get("ISP_OUT422", "0") == "1"
    if out422:                                  # RGB in, 4:2:2 / 4:2:0 out as well (the IAS1 / RPi scalers)
        params["OUT422"] = 1
        tag += "_o422"
    if top == "d9isp_scaler" and os.environ.get("ISP_S_TDATA_W"):       # input bus as in the block design
        params.update({"S_TDATA_W": int(os.environ["ISP_S_TDATA_W"]),
                       "S_TDEST_W": int(os.environ.get("ISP_S_TDEST_W", "1"))})
        tag += f"_s{params['S_TDATA_W']}"
    build_dir = HERE / f"sim_build_{tag}" if top != "tb_d9isp" else HERE / f"sim_build_ppc{ppc}"
    tb = HERE / f"{top}.v"
    if top in ("tb_d9isp_top_1clk", "tb_d9isp_top_fbclk"):
        build_dir.mkdir(exist_ok=True)
        tb = build_dir / f"{top}.sv"
        tb.write_text(one_clock_wrapper() if top == "tb_d9isp_top_1clk" else fb_clock_wrapper())
    runner = get_runner("verilator")
    runner.build(
        sources=sorted(RTL.glob("*.v")) + ([tb] if tb.exists() else []),
        hdl_toplevel=top,
        parameters=params,
        build_args=["-Wno-fatal", "-Wno-WIDTH", "-j", "4"],
        build_dir=build_dir,
        always=True,
    )
    runner.test(
        hdl_toplevel=top,
        # Off 2026-12-19 (ISP_OUT422): test_module=os.environ.get("ISP_TEST_MODULE", "test_scaler422" if in422 else
        #                            TESTS.get(top, "test_top" if top == "tb_d9isp_top_1clk" else "test_isp")),
        test_module=os.environ.get("ISP_TEST_MODULE", "test_scaler422" if in422 else
                                   "test_scaler_out422" if out422 else
                                   TESTS.get(top, "test_top" if top.startswith("tb_d9isp_top_") else "test_isp")),
        test_dir=HERE,
        build_dir=build_dir,
        testcase=sys.argv[1:] or None,
        extra_env={"ISP_PPC": str(ppc), "ISP_BPC": str(bpc), "ISP_DT": hex(dt), "ISP_LANES": str(lanes),
                   "ISP_OBPC": str(obpc), "ISP_CHAIN": os.environ.get("ISP_CHAIN", "ias1"),
                   "ISP_TOP_CFG": os.environ.get("ISP_TOP_CFG", "async"),
                   "ISP_CCM_CAL": os.environ.get("ISP_CCM_CAL", "0"),
                   "ISP_IN422": os.environ.get("ISP_IN422", "0")},
        results_xml=str(build_dir / "results.xml"),
    )


if __name__ == "__main__":
    main()
