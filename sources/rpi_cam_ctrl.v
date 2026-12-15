// Copyright (C) 2023 Dmitriy Ivashin
// SPDX-License-Identifier: CERN-OHL-S-2.0 OR LicenseRef-d9ISP-Commercial
//
// This source describes Open Hardware and is licensed under the CERN-OHL-S v2 (LICENSE), or under a commercial
// license from the copyright holder (COMMERCIAL.md). You may redistribute and modify this source and make products
// using it under the terms of the CERN-OHL-S v2 (https://ohwr.org/cern_ohl_s_v2.txt). This source is distributed
// WITHOUT ANY EXPRESS OR IMPLIED WARRANTY, INCLUDING OF MERCHANTABILITY, SATISFACTORY QUALITY AND FITNESS FOR A
// PARTICULAR PURPOSE. Please see the CERN-OHL-S v2 for applicable conditions.

// KV260 camera connector enables (IAS0, IAS1, RPi camera power) and a 1 Hz blink on the RPi LED
module RPI_CAM_CTRL # 
(
    parameter CLOCK_VALUE = 300000000
)    
(
    input wire ACLOCK,
    input wire RESETN,
     
    output wire IAS0_EN,
    output wire IAS1_EN,
    output wire RPI_PWR_EN,
    output reg RPI_LED_EN
);

reg [31:0] counter;

assign RPI_PWR_EN = 1;
assign IAS0_EN = 1;
assign IAS1_EN = 1;

always @(posedge ACLOCK) begin
    if (!RESETN) begin
        RPI_LED_EN <= 0;
        counter <= 0;
    end else begin
        counter <= counter + 1;
        if (counter == CLOCK_VALUE >> 1) begin
            counter <= 0;
            RPI_LED_EN <= ~RPI_LED_EN;
        end
    end
end

endmodule                        
