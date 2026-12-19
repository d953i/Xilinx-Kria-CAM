# This file is part of d9ISP.
# Copyright (C) 2026 Dmitriy Ivashin
# SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
#
# This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
# license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
# using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
# WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
# PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

"""Status register write against a status event in the same clock (D9ISP_PLAN R11).

A status bit (ISR toggle-on-write, or STATUS write-1-to-clear) must keep an event that arrives in the clock of a write
to its register. The tests write the register in back-to-back bus cycles (`hammer`) while frames run, and `watch`
checks every clock where such a write and the event meet (white box: the block's own wr_en / wr_idx / event
signals), counting them so a test can tell that it hit the case at all.
"""
import cocotb
from cocotb.triggers import ReadOnly, RisingEdge


async def hammer(write, stop, clk, rng):
    """write() over and over until stop[0], with 0-2 idle clocks in between (moves the write phase against the
    frame events)."""
    while not stop[0]:
        await write()
        for _ in range(rng.randint(0, 2)):
            await RisingEdge(clk)


async def watch(clk, stop, cond, check, what):
    """Until stop[0]: in every clock where cond() holds (sampled before the edge), check() must hold after the edge.
    Returns the number of such clocks. For a toggle-on-write ISR, cond() should include "bit still clear": a bit
    already set by an earlier clock of the same event would pass without the event."""
    hits = 0
    pend = False
    while not stop[0]:
        await RisingEdge(clk)
        await ReadOnly()
        if pend:
            assert check(), what
            hits += 1
        pend = bool(cond())
    await RisingEdge(clk)                   # (not in the read-only phase: the awaiting test may write next)
    return hits


def start_watch(clk, stop, cond, check, what):
    return cocotb.start_soon(watch(clk, stop, cond, check, what))


def v(sig):
    return int(sig.value)
