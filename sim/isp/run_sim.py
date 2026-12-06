#!/usr/bin/env python3
"""Build a testbench with Verilator and run its cocotb tests.

    python run_sim.py                     # tb_isp (isp_awb + isp_ae), PPC=2 (4K-UHD), all tests
    ISP_PPC=1 python run_sim.py           # PPC=1 (FullHD configuration)
    python run_sim.py test_ae_digital     # one test
    ISP_TOP=tb_ccm python run_sim.py      # isp_ccm (test_ccm.py), ISP_BPC=10 (default) or 8

Needs cocotb >= 2.0, numpy and Verilator >= 5.036 on PATH.
"""
import os
import sys
from pathlib import Path

from cocotb_tools.runner import get_runner

HERE = Path(__file__).resolve().parent
RTL = HERE.parent.parent / "sources" / "isp"

TESTS = {"tb_isp": "test_isp", "tb_ccm": "test_ccm"}


def main():
    top = os.environ.get("ISP_TOP", "tb_isp")
    ppc = int(os.environ.get("ISP_PPC", "2"))
    bpc = int(os.environ.get("ISP_BPC", "10"))
    params = {"PPC": ppc}
    tag = f"ppc{ppc}"
    if top != "tb_isp":
        params["BPC"] = bpc
        tag = f"{top}_ppc{ppc}_bpc{bpc}"
    build_dir = HERE / f"sim_build_{tag}" if top != "tb_isp" else HERE / f"sim_build_ppc{ppc}"
    runner = get_runner("verilator")
    runner.build(
        sources=sorted(RTL.glob("*.v")) + [HERE / f"{top}.v"],
        hdl_toplevel=top,
        parameters=params,
        build_args=["-Wno-fatal", "-Wno-WIDTH", "-j", "4"],
        build_dir=build_dir,
        always=True,
    )
    runner.test(
        hdl_toplevel=top,
        test_module=os.environ.get("ISP_TEST_MODULE", TESTS.get(top, "test_isp")),
        test_dir=HERE,
        build_dir=build_dir,
        testcase=sys.argv[1:] or None,
        extra_env={"ISP_PPC": str(ppc), "ISP_BPC": str(bpc)},
        results_xml=str(build_dir / "results.xml"),
    )


if __name__ == "__main__":
    main()
