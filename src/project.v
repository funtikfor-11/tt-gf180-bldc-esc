/*
- Copyright (c) 2024 Your Name
- SPDX-License-Identifier: Apache-2.0
 */

`default_nettype none

module tt_um_funtikfor_11_bldc_esc (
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

    wire rc_in = ui_d2[0];
    wire [2:0] hall_in = ui_d2[3:1]; 
    //hall_c, hall_b, hall_a
    wire       dir_in = ui_d2[4];   
    //0=CW,1=CCW
    wire arm_en = ui_d2[5];
    wire  manual_thr = ui_d2[6];   
    //0=RC+telemetry, 1=uio_in
    wire fault_n = ui_d2[7];   
    //Active low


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

    //Hall sector period meter (us between valid Hall edges)
    reg [15:0] step_us;
    reg [15:0] last_step_us;

    wire motor_spinning = (last_step_us < 16'd30000);

    always @(posedge clk) begin
        if (!rst_n) begin
            step_us <= 16'hffff;
            last_step_us <= 16'hffff;
        end else if (hall_changed) begin
            last_step_us <= step_us;
            step_us <= 16'd0;
        end else if (tick_1us) begin
            if (step_us != 16'hffff)
                step_us <= step_us + 16'd1;
            else
                last_step_us <= 16'hffff;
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
            rc_us <= 12'd0;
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
//Main state, kickstart, active brake and the faults
    reg [7:0] duty;
    reg dir_cur;
    reg stall_flt;
    reg [3:0] kick_ms;
    reg kick_armed;

    wire ext_flt = !fault_n;
    wire rc_flt = !manual_thr && rc_lost;
    wire any_flt = ext_flt || hall_bad || rc_flt || stall_flt;
    wire run_en = arm_en && !any_flt && (duty != 8'd0);

    wire  dir_pend = (dir_in != dir_cur);
    wire [7:0] thr_tgt  = manual_thr ? uio_d2 : rc_thr;

    wire kick_active = arm_en && !any_flt && !dir_pend &&
                       kick_armed && !motor_spinning &&
                       (thr_tgt >= 8'd8) && (kick_ms < 4'd12);
    wire [7:0] kick_thr = (kick_active && (thr_tgt < 8'd96)) ? 8'd96 : thr_tgt;

    wire [7:0] duty_tgt = dir_pend ? 8'd0 : kick_thr;
    wire ramping  = arm_en && !any_flt && (duty != duty_tgt);
    wire brake_en = arm_en && !any_flt && !dir_pend &&
                      (duty == 8'd0) && (thr_tgt == 8'd0) && motor_spinning;

    always @(posedge clk) begin
        if (!rst_n) begin
            kick_ms <= 4'd0;
            kick_armed <= 1'b1;
        end else if (!arm_en || (thr_tgt < 8'd8)) begin
            kick_ms <= 4'd0;
            kick_armed <= 1'b1;
        end else if (motor_spinning || (kick_ms >= 4'd12)) begin
            kick_armed <= 1'b0;
        end else if (kick_active && tick_1ms) begin
            kick_ms <= kick_ms + 4'd1;
        end
    end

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
    wire pwm_end = pwm_step && (pwm_cnt == 8'd255);
    wire pwm_hi = (pwm_cnt < duty) && (pwm_cnt < 8'd240);
    wire pwm_brake = (pwm_cnt < 8'd64); 
//25% low-side brake duty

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

    //6 step commutation (active freewheeling)
    wire [2:0] eff_hall = dir_cur ? ~hall_clean : hall_clean;
    //Auto timing advance: 15 deg (<400us/step), 7.5 deg (<1000us/step)
    wire [15:0] advance_us = (last_step_us < 16'd400)  ? {2'b00, last_step_us[15:2]} :
                             (last_step_us < 16'd1000) ? {3'b000, last_step_us[15:3]} :
                                                         16'd0;
    wire [15:0] adv_thresh = last_step_us - advance_us;
    wire adv_active = run_en && !dir_pend && !hall_bad &&
                             (last_step_us >= 16'd80) && (last_step_us < 16'd1000) &&
                             (step_us >= adv_thresh);

    reg [2:0] next_eff_hall;
    always @(*) begin
        if (!dir_cur) begin
            case (eff_hall)
                3'b101: next_eff_hall = 3'b100;
                3'b100: next_eff_hall = 3'b110;
                3'b110: next_eff_hall = 3'b010;
                3'b010: next_eff_hall = 3'b011;
                3'b011: next_eff_hall = 3'b001;
                3'b001: next_eff_hall = 3'b101;
                default: next_eff_hall = eff_hall;
            endcase
        end else begin
            case (eff_hall)
                3'b110: next_eff_hall = 3'b100;
                3'b100: next_eff_hall = 3'b101;
                3'b101: next_eff_hall = 3'b001;
                3'b001: next_eff_hall = 3'b011;
                3'b011: next_eff_hall = 3'b010;
                3'b010: next_eff_hall = 3'b110;
                default: next_eff_hall = eff_hall;
            endcase
        end
    end

    wire [2:0] comm_hall = adv_active ? next_eff_hall : eff_hall;
    reg ah_req, al_req;
    reg bh_req, bl_req;
    reg ch_req, cl_req;

    always @(*) begin
        ah_req = 1'b0;
        al_req = 1'b0;
        bh_req = 1'b0;
        bl_req = 1'b0;
        ch_req = 1'b0;
        cl_req = 1'b0;

        if (run_en) begin
            case (comm_hall)
                3'b101: begin ah_req = pwm_hi; al_req = !pwm_hi; bl_req = 1'b1; end
                3'b100: begin ah_req = pwm_hi; al_req = !pwm_hi; cl_req = 1'b1; end
                3'b110: begin bh_req = pwm_hi; bl_req = !pwm_hi; cl_req = 1'b1; end
                3'b010: begin bh_req = pwm_hi; bl_req = !pwm_hi; al_req = 1'b1; end
                3'b011: begin ch_req = pwm_hi; cl_req = !pwm_hi; al_req = 1'b1; end
                3'b001: begin ch_req = pwm_hi; cl_req = !pwm_hi; bl_req = 1'b1; end
                default: begin
                    ah_req = 1'b0;
                    al_req = 1'b0;
                    bh_req = 1'b0;
                    bl_req = 1'b0;
                    ch_req = 1'b0;
                    cl_req = 1'b0;
                end
            endcase
        end else if (brake_en) begin
            al_req = pwm_brake;
            bl_req = pwm_brake;
            cl_req = pwm_brake;
        end
    end
    //Keep linter happy XD
    wire _unused = &{ena, rc_sub[11:10], rc_sub[1:0], 1'b0};

//Slew limiter (+/-1 every 2nd PWM period) and safe reverse (2ms coast)

    reg slew_half;
    reg [1:0] coast_ms;

    always @(posedge clk) begin
        if (!rst_n) begin
            duty <= 8'd0;
            slew_half <= 1'b0;
            dir_cur <= 1'b0;
            coast_ms <= 2'd0;
        end else begin
            if (!arm_en || any_flt) begin
                duty <= 8'd0;
                slew_half <= 1'b0;
            end else if (pwm_end) begin
                slew_half <= ~slew_half;
                if (slew_half || kick_active) begin
                    if (duty < duty_tgt)
                        duty <= duty + 8'd1;
                    else if (duty > duty_tgt)
                        duty <= duty - 8'd1;
                end
            end

            if (!arm_en) begin
                dir_cur <= dir_in;
                coast_ms <= 2'd0;
            end else if (!dir_pend || (duty != 8'd0) || hall_changed) begin
                coast_ms <= 2'd0;
            end else if (coast_ms >= 2'd2) begin
                dir_cur <= dir_in;
                coast_ms <= 2'd0;
            end else if (tick_1ms) begin
                coast_ms <= coast_ms + 2'd1;
            end
        end
    end
    //Stall protection 128ms latch

            reg [7:0] stall_ms;

    always @(posedge clk) begin
        if (!rst_n) begin
            stall_ms <= 8'd0;
            stall_flt <= 1'b0;
        end else if (!arm_en || (thr_tgt == 8'd0)) begin
            stall_ms <= 8'd0;
            stall_flt <= 1'b0;
        end else if (stall_flt) begin
            stall_ms <= 8'd0;
        end else if (!run_en || (duty < 8'd16) || hall_changed || dir_pend) begin
            stall_ms <= 8'd0;
        end else if (tick_1ms) begin
            if (stall_ms == 8'd127) begin
                stall_flt <= 1'b1;
                stall_ms <= 8'd0;
            end else begin
                stall_ms <= stall_ms + 8'd1;
            end
        end
    end

    //Deadtime blocks (50 clocks = 1us per phase)
    wire ah_out, al_out;
    wire bh_out, bl_out;
    wire ch_out, cl_out;

    phase_deadtime #(.DEADTIME_CYCLES(6'd50)) dt_a (
        .clk(clk), .rst_n(rst_n),
        .req_h(ah_req), .req_l(al_req),
        .out_h(ah_out), .out_l(al_out)
    );

    phase_deadtime #(.DEADTIME_CYCLES(6'd50)) dt_b (
        .clk(clk), .rst_n(rst_n),
        .req_h(bh_req), .req_l(bl_req),
        .out_h(bh_out), .out_l(bl_out)
    );

    phase_deadtime #(.DEADTIME_CYCLES(6'd50)) dt_c (
        .clk(clk), .rst_n(rst_n),
        .req_h(ch_req), .req_l(cl_req),
        .out_h(ch_out), .out_l(cl_out)
    );

    //Output wiring
            
    assign uo_out = {any_flt, run_en, cl_out, ch_out, bl_out, bh_out, al_out, ah_out};
    assign uio_oe = manual_thr ? 8'h00 : 8'hff;
    assign uio_out = manual_thr ? 8'h00 : {stall_flt, ramping, dir_pend, dir_cur, err_code, tach_out};

endmodule

module phase_deadtime #(
    parameter [5:0] DEADTIME_CYCLES = 6'd50
) (
    input wire clk,
    input wire rst_n,
    input wire req_h,
    input wire req_l,
    output reg out_h,
    output reg out_l
);

    wire want_h = req_h && !req_l;
    wire want_l = req_l && !req_h;

    reg [5:0] dt_cnt;

    always @(posedge clk) begin
        if (!rst_n) begin
            out_h <= 1'b0;
            out_l <= 1'b0;
            dt_cnt <= 6'd0;
        end else if (out_h) begin
            out_l <= 1'b0;
            if (!want_h) begin
                out_h <= 1'b0;
                dt_cnt <= DEADTIME_CYCLES - 6'd1;
            end
            
        end else if (out_l) begin
            out_h <= 1'b0;
            if (!want_l) begin
                out_l <= 1'b0;
                dt_cnt <= DEADTIME_CYCLES - 6'd1;
            end
            
        end else if (dt_cnt != 6'd0) begin
            out_h <= 1'b0;
            out_l <= 1'b0;
            dt_cnt <= dt_cnt - 6'd1;
        end else begin
            out_h <= want_h;
            out_l <= want_l;
        end
    end

endmodule
