# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""MIPI CSI-2 transmitter model at the D-PHY PPI level, for the d9isp_csi2rx tests.

Packets: header {DI, WC lo, WC hi, ECC} (CSI-2 v1.x Hamming ECC), long packet payload + CRC-16
(x^16+x^12+x^5+1, init 0xFFFF, LSB first, CRC sent low byte first). Pixel packing for RAW8, RAW10, RAW12 and
YUV422 8-bit (UYVY). Lane distribution: byte i of the packet on lane i % lanes; each lane then carries D-PHY
trailer bytes (first one all 0s or all 1s, the complement of the last bit sent, then random bytes), as PG202
describes for the D-PHY IP's PPI.

    python csi2_model.py      # self test
"""
import random

ECC_COL = [0x07, 0x0B, 0x0D, 0x0E, 0x13, 0x15, 0x16, 0x19, 0x1A, 0x1C, 0x23, 0x25,
           0x26, 0x29, 0x2A, 0x2C, 0x31, 0x32, 0x34, 0x38, 0x1F, 0x2F, 0x37, 0x3B]

DT_RAW8, DT_RAW10, DT_RAW12, DT_YUV422 = 0x2A, 0x2B, 0x2C, 0x1E
PXW = {DT_RAW8: 8, DT_RAW10: 10, DT_RAW12: 12, DT_YUV422: 16}
FS, FE, LS, LE = 0x00, 0x01, 0x02, 0x03


def ecc(d24):
    e = 0
    for i in range(24):
        if (d24 >> i) & 1:
            e ^= ECC_COL[i]
    return e


def crc16(data):
    c = 0xFFFF
    for b in data:
        c ^= b
        for _ in range(8):
            c = (c >> 1) ^ 0x8408 if c & 1 else c >> 1
    return c


def header(dt, vc, wc):
    d = ((vc & 3) << 6) | (dt & 0x3F) | ((wc & 0xFFFF) << 8)
    return [d & 0xFF, (d >> 8) & 0xFF, (d >> 16) & 0xFF, ecc(d)]


def short_packet(dt, vc, data=0):
    return header(dt, vc, data)


def long_packet(dt, vc, payload):
    c = crc16(payload)
    return header(dt, vc, len(payload)) + list(payload) + [c & 0xFF, c >> 8]


# ---------------------------------------------------------------- pixels <-> payload
def pack(dt, px):
    """Pixel list -> payload bytes. YUV422 pixels are {C, Y} 16-bit values, Cb on even pixels."""
    out = []
    if dt == DT_RAW8:
        out = [p & 0xFF for p in px]
    elif dt == DT_RAW10:
        assert len(px) % 4 == 0
        for i in range(0, len(px), 4):
            g = px[i:i + 4]
            out += [p >> 2 for p in g] + [sum((p & 3) << (2 * k) for k, p in enumerate(g))]
    elif dt == DT_RAW12:
        assert len(px) % 2 == 0
        for i in range(0, len(px), 2):
            a, b = px[i], px[i + 1]
            out += [a >> 4, b >> 4, ((b & 0xF) << 4) | (a & 0xF)]
    elif dt == DT_YUV422:
        assert len(px) % 2 == 0
        for p in px:
            out += [p >> 8, p & 0xFF]                  # C (U or V) first, then Y
    return out


def unpack(dt, data):
    px = []
    if dt == DT_RAW8:
        px = list(data)
    elif dt == DT_RAW10:
        for i in range(0, len(data) - 4, 5):
            g = data[i:i + 5]
            px += [(g[k] << 2) | ((g[4] >> (2 * k)) & 3) for k in range(4)]
    elif dt == DT_RAW12:
        for i in range(0, len(data) - 2, 3):
            a, b, l = data[i:i + 3]
            px += [(a << 4) | (l & 0xF), (b << 4) | (l >> 4)]
    elif dt == DT_YUV422:
        px = [(data[i] << 8) | data[i + 1] for i in range(0, len(data) - 1, 2)]
    return px


def random_line(dt, width, rng=random):
    return [rng.getrandbits(PXW[dt]) for _ in range(width)]


# ---------------------------------------------------------------- PPI bursts
def lanes_of(packet, lanes, rng=random, extra_trailer=2):
    """Packet bytes -> per-lane byte lists, each with D-PHY trailer bytes."""
    per = [packet[l::lanes] for l in range(lanes)]
    for l in range(lanes):
        last = per[l][-1] if per[l] else 0
        per[l] = per[l] + [0x00 if last & 0x80 else 0xFF] + \
            [rng.getrandbits(8) for _ in range(rng.randint(0, extra_trailer))]
    return per


def selftest():
    # CRC examples from the CSI-2 specification (checksum sent as F0 00 resp. 69 E5)
    p1 = [0xFF, 0x00, 0x00, 0x02, 0xB9, 0xDC, 0xF3, 0x72, 0xBB, 0xD4, 0xB8, 0x5A, 0xC8, 0x75, 0xC2, 0x7C,
          0x81, 0xF8, 0x05, 0xDF, 0xFF, 0x00, 0x00, 0x01]
    p2 = [0xFF, 0x00, 0x00, 0x00, 0x1E, 0xF0, 0x1E, 0xC7, 0x4F, 0x82, 0x78, 0xC5, 0x82, 0xE0, 0x8C, 0x70,
          0xD2, 0x3C, 0x78, 0xE9, 0xFF, 0x00, 0x00, 0x01]
    assert crc16(p1) == 0x00F0, hex(crc16(p1))
    assert crc16(p2) == 0xE569, hex(crc16(p2))
    assert ecc(0) == 0
    # ECC: every single-bit data error has a distinct syndrome
    assert len(set(ECC_COL)) == 24 and all(bin(c).count("1") >= 3 for c in ECC_COL)
    rng = random.Random(1)
    for dt in PXW:
        w = 16
        px = random_line(dt, w, rng)
        assert unpack(dt, pack(dt, px)) == px, hex(dt)
        pkt = long_packet(dt, 1, pack(dt, px))
        assert len(pkt) == 4 + len(pack(dt, px)) + 2
    print("csi2_model self test passed")


if __name__ == "__main__":
    selftest()
