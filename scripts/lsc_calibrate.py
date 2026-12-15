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

"""Lens shading table for d9isp_lsc (docs/ISP_LSC.md) from flat-field raw frames.

Input: raw frames of an evenly lit, featureless target (diffuser or white card filling the view, out of focus is
fine, nothing near clipping), captured with the lens shading correction in BYPASS, e.g. with the KV260 script
kv_raw_cap.sh: XR30 (XBGR2101010) frames, at each pixel the component of its CFA colour is the raw value.

    lsc_calibrate.py flat.x30 4208 3120 16832 1 --black 42 -o lsc_ias1.txt
    lsc_calibrate.py flat.x30 4656 3496 18624 0 --black 64 --lx 8 --ly 7 -o lsc_rpi.txt

Arguments: file, width, height, bytes per line, Bayer phase (0 RGGB, 1 GRBG, 2 GBRG, 3 BGGR: only to pick the
component of each pixel). For each of the four pixel positions P = {row parity, column parity} the black-corrected
mean around every grid node (window of one cell, clipped to the frame) is compared with that position's level in the
frame centre: gain = centre / node. So each colour is flattened against itself; the colour balance of the centre
stays with AWB. --strength s < 1 corrects only part of the fall-off (gain ** s), which keeps corner noise lower.

Writes the table file for configure_lsc.sh / lsc_load.py and prints the flatness before and after (the hardware
arithmetic applied to the frames).
"""
import argparse
import sys

import numpy as np

ONE = 4096


def load_x30(path, w, h, bpl, bayer, frames=None):
    raw = np.fromfile(path, dtype="<u4")
    per = bpl // 4 * h
    n = len(raw) // per
    if n == 0:
        sys.exit(f"{path}: {len(raw) * 4} bytes, less than one {w}x{h} frame of {bpl} bytes per line")
    n = min(n, frames or n)
    raw = raw[:n * per].reshape(n, h, bpl // 4)[:, :, :w]
    y, x = np.mgrid[0:h, 0:w]
    col = (((y & 1) ^ (bayer >> 1)) << 1) | ((x & 1) ^ (bayer & 1))       # 0 R, 1/2 G, 3 B
    shift = np.array([0, 10, 10, 20], dtype=np.uint32)[col]
    return ((raw >> shift) & 1023).astype(np.int64)                        # n x h x w


def apply(raw, grids, lx, ly, black, pmax=1023):
    """d9isp_lsc's arithmetic (sim/isp/test_lsc.py model)"""
    h, w = raw.shape
    y, x = np.mgrid[0:h, 0:w]
    pos = (y & 1) * 2 + (x & 1)
    i, j = (y >> ly) & 31, (x >> lx) & 31
    fy, fx = (y << (10 - ly)) & 1023, (x << (10 - lx)) & 1023
    g = grids.astype(np.int64)

    def vcol(jj):
        g0, g1 = g[pos, i, jj], g[pos, (i + 1) & 31, jj]
        return (g0 + (((g1 - g0) * fy + 512) >> 10)) & 0xFFFF
    v0, v1 = vcol(j), vcol((j + 1) & 31)
    gain = (v0 + (((v1 - v0) * fx + 512) >> 10)) & 0xFFFF
    return np.clip(black + (((raw - black) * gain + 2048) >> 12), 0, pmax)


def flatness(img, black, cell):
    """per position: min / max and corner / centre of cell-sized block means (black-corrected), in percent"""
    h, w = img.shape
    out = []
    for p in range(4):
        pl = img[p >> 1::2, p & 1::2].astype(np.float64) - black
        b = max(4, cell // 2)
        hh, ww = pl.shape[0] // b * b, pl.shape[1] // b * b
        m = pl[:hh, :ww].reshape(hh // b, b, ww // b, b).mean(axis=(1, 3))
        c = m[m.shape[0] // 2, m.shape[1] // 2]
        corners = np.mean([m[0, 0], m[0, -1], m[-1, 0], m[-1, -1]])
        out.append((100 * m.min() / m.max(), 100 * corners / c))
    return out


def main():
    ap = argparse.ArgumentParser(description=__doc__, formatter_class=argparse.RawDescriptionHelpFormatter)
    ap.add_argument("file")
    ap.add_argument("w", type=int)
    ap.add_argument("h", type=int)
    ap.add_argument("bpl", type=int)
    ap.add_argument("bayer", type=int)
    ap.add_argument("--black", type=int, required=True, help="black level in raw codes (the AWB's)")
    ap.add_argument("--lx", type=int, help="log2 cell width (default: smallest that fits 32 nodes)")
    ap.add_argument("--ly", type=int, help="log2 cell height (default: likewise)")
    ap.add_argument("--strength", type=float, default=1.0)
    ap.add_argument("--frames", type=int)
    ap.add_argument("-o", "--out", required=True)
    a = ap.parse_args()

    def fit(n):                                 # smallest cell with nodes 0 .. ceil(n / cell) inside 32
        return next(l for l in range(5, 11) if -(-n // (1 << l)) + 1 <= 32)
    lx = a.lx or max(fit(a.w), 6)
    ly = a.ly or max(fit(a.h), 3)
    ni, nj = -(-a.h // (1 << ly)) + 1, -(-a.w // (1 << lx)) + 1
    if ni > 32 or nj > 32:
        sys.exit(f"cell 2^{lx} x 2^{ly} needs {nj} x {ni} nodes, 32 x 32 at most")

    frames = load_x30(a.file, a.w, a.h, a.bpl, a.bayer, a.frames)
    img = frames.mean(axis=0)
    hi = np.percentile(img, 99.9)
    if hi > 1000:
        print(f"warning: the brightest pixels reach {hi:.0f} of 1023 (clipped areas get gains too low)")
    grids = np.full((4, 32, 32), ONE, dtype=np.int64)
    cw, ch = 1 << lx, 1 << ly
    for p in range(4):
        pl = img[p >> 1::2, p & 1::2] - a.black                 # this position's pixels, half resolution
        ph, pw = pl.shape
        cy, cx = ph // 2, pw // 2
        centre = pl[cy - ch // 4:cy + ch // 4 + 1, cx - cw // 4:cx + cw // 4 + 1].mean()
        for i in range(ni):
            for j in range(nj):
                yc = min((i << ly) // 2, ph - 1)                # node position in the half-resolution plane
                xc = min((j << lx) // 2, pw - 1)
                win = pl[max(0, yc - ch // 4):yc + ch // 4 + 1, max(0, xc - cw // 4):xc + cw // 4 + 1]
                v = max(win.mean(), 1.0)
                grids[p, i, j] = min(0xFFFF, round(ONE * (centre / v) ** a.strength))
        # rows / columns beyond the frame repeat the last ones (only reached by rounding at the edge)
        grids[p, ni:, :] = grids[p, ni - 1:ni, :]
        grids[p, :, nj:] = grids[p, :, nj - 1:nj]

    with open(a.out, "w") as f:
        f.write(f"# d9isp_lsc table from {a.file} ({len(frames)} frames {a.w}x{a.h}), strength {a.strength}\n")
        f.write(f"d9isp-lsc {lx} {ly} {a.black}\n")
        for p in range(4):
            f.write(f"# position {p} (row parity {p >> 1}, column parity {p & 1})\n")
            for i in range(32):
                f.write(" ".join(str(int(v)) for v in grids[p, i]) + "\n")

    before = flatness(img, a.black, min(cw, ch))
    after = flatness(apply(np.round(img).astype(np.int64), grids, lx, ly, a.black), a.black, min(cw, ch))
    print(f"cell {cw} x {ch}, {nj} x {ni} nodes, gains {grids[:, :ni, :nj].min() / ONE:.3f} .. "
          f"{grids[:, :ni, :nj].max() / ONE:.3f}")
    for p in range(4):
        print(f"position {p}: min/max {before[p][0]:5.1f} % -> {after[p][0]:5.1f} %, "
              f"corners/centre {before[p][1]:5.1f} % -> {after[p][1]:5.1f} %")
    print(f"written {a.out}")


if __name__ == "__main__":
    main()
