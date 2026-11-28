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

//2-stage sync for external pins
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
    reg  rc_prev;
    reg [11:0] rc_us;
    reg [7:0] rc_thr;
    reg [6:0] rc_wd_ms;
    reg rc_lost;

    wire rc_rise = rc_in && !rc_prev;
    wire rc_fall = !rc_in &&  rc_prev;
    wire rc_ok = rc_fall && (rc_us >= 12'd800) && (rc_us <= 12'd2200);

    wire [11:0] rc_sub = rc_us - 12'd1040;
    wire [7:0] rc_val = (rc_us <= 12'd1040) ? 8'd0 :
    (rc_us >= 12'd2060) ? 8'd255 :
    rc_sub[9:2];

    always @(posedge clk) begin
        if (!rst_n) begin
            rc_prev <= 1'b0;
            rc_us  <= 12'd0;
            rc_thr <= 8'd0;
            rc_wd_ms <= 7'd0;
            rc_lost  <= 1'b1;
        end else begin
            rc_prev <= rc_in;

            if (rc_rise) begin
                rc_us <= 12'd0;
            end else if (rc_in && tick_1us && (rc_us < 12'd4095)) begin
                rc_us <= rc_us + 12'd1;
            end

            if (rc_ok) begin
                rc_thr   <= rc_val;
                rc_wd_ms <= 7'd0;
                rc_lost  <= 1'b0;
            end else if (tick_1ms && !rc_lost) begin
                if (rc_wd_ms == 7'd99) begin
                    rc_lost <= 1'b1;
                    rc_thr <= 8'd0;
                    rc_wd_ms <= 7'd0;
                end else begin
                    rc_wd_ms <= rc_wd_ms + 7'd1;
                end
            end
        end
    end

    //Main state and the faults
    reg [7:0] duty;
    reg   dir_cur;
    reg stall_flt;

    wire ext_flt = !fault_n;
    wire rc_flt = !manual_thr && rc_lost;
    wire any_flt = ext_flt || hall_bad || rc_flt || stall_flt;
    wire run_en = arm_en && !any_flt && (duty != 8'd0);

    wire  dir_pend = (dir_in != dir_cur);
    wire [7:0] thr_tgt  = manual_thr ? uio_d2 : rc_thr;
    wire [7:0] duty_tgt = dir_pend ? 8'd0 : thr_tgt;
    wire   ramping  = arm_en && !any_flt && (duty != duty_tgt);

    reg [2:0] err_code;
    always @(*) begin
        if (ext_flt)
            err_code = 3'd1;
        else if (hall_bad)
            err_code = 3'd2;
        else if (rc_flt)
            err_code = 3'd3;
        else if (stall_flt)
            err_code = 3'd4;
        else
            err_code = 3'd0;
    end
//PWM: 50MHz /8 /256 = 24 kHz, max duty 240/256 for bootstrap
    
    reg [2:0] pwm_div;
    reg [7:0] pwm_cnt;

    wire pwm_step = (pwm_div == 3'd7);
    wire pwm_end  = pwm_step && (pwm_cnt == 8'd255);
    wire pwm_hi   = (pwm_cnt < duty) && (pwm_cnt < 8'd240);

    always @(posedge clk) begin
        if (!rst_n) begin
            pwm_div <= 3'd0;
            pwm_cnt <= 8'd0;
        end else begin
            pwm_div <= pwm_div + 3'd1;
            if (pwm_step)
                pwm_cnt <= pwm_cnt + 8'd1;
        end
    end
//Slew limiter (+/-1 every 2nd PWM period) and safe reverse (2ms coast)

    reg       slew_half;
    reg [1:0] coast_ms;

    always @(posedge clk) begin
        if (!rst_n) begin
            duty <= 8'd0;
            slew_half <= 1'b0;
            dir_cur <= 1'b0;
            coast_ms  <= 2'd0;
        end else begin
            if (!arm_en || any_flt) begin
                duty <= 8'd0;
                slew_half <= 1'b0;
            end else if (pwm_end) begin
                slew_half <= ~slew_half;
                if (slew_half) begin
                    if (duty < duty_tgt)
                        duty <= duty + 8'd1;
                    else if (duty > duty_tgt)
                        duty <= duty - 8'd1;
                end
            end
//Stall protection 128ms latch





            

    
    
