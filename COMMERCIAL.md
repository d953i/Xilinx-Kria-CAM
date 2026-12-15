# d9ISP licensing

d9ISP (the ISP cores in `sources/isp` and their simulations in `sim/isp`) and the rest of this repository are
Copyright (C) 2023-2026 Dmitriy Ivashin and dual-licensed (SPDX `CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial`).
You choose one of the two licences:

| | CERN-OHL-S v2 ([LICENSE](LICENSE)) | Commercial licence |
|---|---|---|
| Cost | free | paid, terms agreed per licensee |
| Study, simulate, modify, evaluate on a board | yes | yes |
| Make and sell products (bitstreams, programmed FPGAs, boards, ASICs) | yes, if you publish the complete source of each product under the CERN-OHL-S v2 (licence section 4) | yes, your design stays closed |
| Your own RTL in the same design | published with the product | stays yours, not published |
| Changes to d9ISP | published under the CERN-OHL-S v2 | as agreed |

## When you need the commercial licence

You convey (sell, ship or hand over) a product that contains d9ISP, such as an FPGA bitstream, a device programmed
with one, or an ASIC, and you do not want to publish the complete source of that product under the CERN-OHL-S v2.
Research, evaluation and open hardware products (commercial ones included) need no commercial licence.

## What the licences do not cover

- AMD IP cores the block design scripts configure (Zynq UltraScale+ MPSoC, MIPI D-PHY, AXI infrastructure, video
  cores): AMD's, delivered with Vivado under AMD's terms.
- The Linux drivers for d9ISP (`d9isp-ae`, in the _build_scripts repository) are GPL-2.0, like the kernel they run
  in.
- Versions of these files published before 2026-12-08 were licensed under the LGPL-2.1 and stay available under it.

## Contact

Dmitriy Ivashin, https://github.com/d953i

## Contributions

Contributions can only be merged with a contributor licence agreement that allows the copyright holder to offer
them under both licences above.
