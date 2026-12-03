#!/usr/bin/env python3
"""Build tb_isp with Verilator and run the cocotb tests in test_isp.py.

    python run_sim.py                 # PPC=2 (4K-UHD configuration), all tests
    ISP_PPC=1 python run_sim.py       # PPC=1 (FullHD configuration)
    python run_sim.py test_ae_digital # one test

Needs cocotb >= 2.0, numpy and Verilator >= 5.036 on PATH.
"""
import os
import sys
from pathlib import Path

from cocotb_tools.runner import get_runner

HERE = Path(__file__).resolve().parent
RTL = HERE.parent.parent / "sources" / "isp"


def main():
    ppc = int(os.environ.get("ISP_PPC", "2"))
    build_dir = HERE / f"sim_build_ppc{ppc}"
    runner = get_runner("verilator")
    runner.build(
        sources=sorted(RTL.glob("*.v")) + [HERE / "tb_isp.v"],
        hdl_toplevel="tb_isp",
        parameters={"PPC": ppc},
        build_args=["-Wno-fatal", "-Wno-WIDTH", "-j", "4"],
        build_dir=build_dir,
        always=True,
    )
    runner.test(
        hdl_toplevel="tb_isp",
        test_module=os.environ.get("ISP_TEST_MODULE", "test_isp"),
        test_dir=HERE,
        build_dir=build_dir,
        testcase=sys.argv[1:] or None,
        extra_env={"ISP_PPC": str(ppc)},
        results_xml=str(build_dir / "results.xml"),
    )


if __name__ == "__main__":
    main()
