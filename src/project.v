/*
 * Copyright (c) 2024 Your Name
 * SPDX-License-Identifier: Apache-2.0
 */

`default_nettype none

module tt_um_example (
    input  wire [7:0] ui_in,    // Dedicated inputs
    output wire [7:0] uo_out,   // Dedicated outputs
    input  wire [7:0] uio_in,   // IOs: Input path
    output wire [7:0] uio_out,  // IOs: Output path
    output wire [7:0] uio_oe,   // IOs: Enable path (active high: 0=input, 1=output)
    input  wire       ena,      // always 1 when the design is powered, so you can ignore it
    input  wire       clk,      // clock
    input  wire       rst_n     // reset_n - low to reset
);

//2-stage sync for external pins\\
    reg [7:0] ui_d1, ui_d2;
    reg [7:0] uio_d1, uio_d2;

    always @(posedge clk) begin
        
        if (!rst_n) begin
            
            ui_d1 <= 8'd0;
            ui_d2 <= 8'd0;
            uio_d1 <= 8'd0;
            uio_d2 <= 8'd0;
        end else begin
            
            ui_d1 <= ui_in;
            ui_d2 <= ui_d1;
            uio_d1 <= uio_in;
            uio_d2 <= uio_d1;
        end
    end

    wire       rc_in = ui_d2[0];
    wire [2:0] hall_in = ui_d2[3:1]; 
    //hall_c, hall_b, hall_a
    wire       dir_in = ui_d2[4];   
    // 0=CW,1=CCW
    wire       arm_en = ui_d2[5];
    wire       manual_thr = ui_d2[6];   
    //0=RC+telemetry, 1=uio_in
    wire       fault_n = ui_d2[7];   
    //active low


    // 1us and 1ms ticks from 50 MHz clock
    reg [5:0] cnt_us;
    reg [9:0] cnt_ms;

    wire tick_1us = (cnt_us == 6'd49);
    wire tick_1ms = tick_1us && (cnt_ms == 10'd999);

    always @(posedge clk) begin
        
        if (!rst_n) begin
            
            cnt_us <= 6'd0;
            cnt_ms <= 10'd0;
        end else if (tick_1us) begin
            
            cnt_us <= 6'd0;
            if (cnt_ms == 10'd999)
                cnt_ms <= 10'd0;
            else
                cnt_ms <= cnt_ms + 10'd1;
        end else begin
            
            cnt_us <= cnt_us + 6'd1;
        end
    end

    
//Hall debounce filter (50 clocks = 1us) + tachmeter

    reg [2:0] hall_clean;
    reg [2:0] hall_tmp;
    reg [5:0] hall_cnt;
    reg tach_out;

    wire hall_ok_val = (hall_in != 3'b000) && (hall_in != 3'b111);
    wire hall_done = (hall_in != hall_clean) && (hall_in == hall_tmp) && (hall_cnt == 6'd49);
    wire hall_changed = hall_done && hall_ok_val;
    wire hall_bad = (hall_clean == 3'b000) || (hall_clean == 3'b111);

    always @(posedge clk) begin
        if (!rst_n) begin
            
            hall_clean <= 3'b000;
            hall_tmp <= 3'b000;
            hall_cnt <= 6'd0;
            tach_out <= 1'b0;
        end else if (hall_in == hall_clean) begin
            
            hall_tmp <= hall_clean;
            hall_cnt <= 6'd0;
        end else if (hall_in != hall_tmp) begin
            
            hall_tmp <= hall_in;
            hall_cnt <= 6'd1;
        end else if (hall_cnt == 6'd49) begin
            
            hall_clean <= hall_in;
            hall_cnt <= 6'd0;
            if (hall_ok_val)
                tach_out <= ~tach_out;
        end else begin
            
            hall_cnt <= hall_cnt + 6'd1;
        end
    end

//RC PWM decoder and also 100ms watchdog

    
    
