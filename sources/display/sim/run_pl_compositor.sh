#!/bin/bash
# Verilator test of pl_compositor (Linux, Verilator 5): every output pixel against the testbench reference,
# AXI read protocol checks, commit at vertical blanking, no underruns under AXI stalls; YUV layers (2026-12-19).
# Usage: ./run_pl_compositor.sh [layers] [yuv layers]   (layers 1..8, default 8; yuv layers default = layers)
set -e
cd "${SIMDIR:-$(dirname "$0")}"
SRC=..
NL=${1:-8}
NYUV=${2:-$NL}
BUILD=${BUILD:-$HOME/sim_pl_compositor_nl${NL}_y${NYUV}}
mkdir -p "$BUILD"
VFLAGS="--binary --timing -j 8 -Wno-fatal -Wno-WIDTH -Wno-UNUSED -Wno-INITIALDLY -Wno-MULTIDRIVEN --x-initial unique"
verilator $VFLAGS --top-module tb_pl_compositor -GNL=$NL -GNYUV=$NYUV --Mdir "$BUILD/obj" -o tb \
    tb_pl_compositor.sv "$SRC/pl_compositor.v" > "$BUILD/build.log" 2>&1 \
    || { tail -40 "$BUILD/build.log"; exit 1; }
"$BUILD/obj/tb"
