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
    wire [6:0] ui_used = {ui_in[7], ui_in[5:0]};
    reg [6:0] ui_d1, ui_d2;

    always @(posedge clk) begin
        if (!rst_n) begin
            ui_d1 <= 7'd0;
            ui_d2 <= 7'd0;
        end else begin
            ui_d1 <= ui_used;
            ui_d2 <= ui_d1;
        end
    end

    wire rc_in = ui_d2[0];
    wire [2:0] bemf_in = ui_d2[3:1];
    //bemf_c, bemf_b, bemf_a (comparators vs virtual neutral)
    wire dir_in = ui_d2[4];
    //0=CW, 1=CCW (latched in IDLE only)
    wire arm_en = ui_d2[5];
    wire fault_n = ui_d2[6];
    //Active low

//PWM: 50MHz /8 /256 = 24 kHz, max duty 240/256 for bootstrap
//Shared prescaler also generates exact 4us and ~1ms ticks
    reg [2:0] pwm_div;
    reg [7:0] pwm_cnt;
    reg [4:0] cnt_4us;
    reg [4:0] cnt_ms;

    wire pwm_step = (pwm_div == 3'd7);
    wire pwm_end = pwm_step && (pwm_cnt == 8'd255);
    wire tick_4us = pwm_step && (cnt_4us == 5'd24);
    wire tick_1ms = pwm_end  && (cnt_ms  == 5'd23);

    always @(posedge clk) begin
        if (!rst_n) begin
            pwm_div <= 3'd0;
            pwm_cnt <= 8'd0;
            cnt_4us <= 5'd0;
            cnt_ms <= 5'd0;
        end else begin
            pwm_div <= pwm_div + 3'd1;
            if (pwm_step) begin
                pwm_cnt <= pwm_cnt + 8'd1;
                if (cnt_4us == 5'd24)
                    cnt_4us <= 5'd0;
                else
                    cnt_4us <= cnt_4us + 5'd1;
            end
            if (pwm_end) begin
                if (cnt_ms == 5'd23)
                    cnt_ms <= 5'd0;
                else
                    cnt_ms <= cnt_ms + 5'd1;
            end
        end
    end

//RC PWM decoder (4us ticks) and 100ms watchdog
    reg rc_prev;
    reg [9:0] rc_t;
    reg [7:0] rc_thr;
    reg [6:0] rc_wd_ms;
    reg rc_lost;

    wire rc_rise = rc_in && !rc_prev;
    wire rc_fall = !rc_in && rc_prev;
    wire rc_ok = rc_fall && (rc_t >= 10'd200) && (rc_t <= 10'd550);

    wire [9:0] rc_sub = rc_t - 10'd260;
    wire [7:0] rc_val = (rc_t <= 10'd260) ? 8'd0 :
    (rc_t >= 10'd515) ? 8'd255 :
    rc_sub[7:0];

    always @(posedge clk) begin
        if (!rst_n) begin
            rc_prev <= 1'b0;
            rc_t <= 10'd0;
            rc_thr <= 8'd0;
            rc_wd_ms <= 7'd0;
            rc_lost <= 1'b1;
        end else begin
            rc_prev <= rc_in;

            if (rc_rise) begin
                rc_t <= 10'd0;
            end else if (rc_in && tick_4us && (rc_t < 10'd1023)) begin
                rc_t <= rc_t + 10'd1;
            end

            if (rc_ok) begin
                rc_thr <= rc_val;
                rc_wd_ms <= 7'd0;
                rc_lost <= 1'b0;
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

//Main state, safe arm, sensorless align/ramp/run tuned for ~1200kV (max 1500kV)
    localparam [1:0] ST_IDLE = 2'd0;
    localparam [1:0] ST_ALIGN = 2'd1;
    localparam [1:0] ST_RAMP = 2'd2;
    localparam [1:0] ST_RUN = 2'd3;

    reg [1:0] state;
    reg [2:0] step_idx;
    reg [7:0] duty;
    reg dir_cur;
    reg stall_flt;
    reg arm_safe;
    reg tach_out;

    wire ext_flt = !fault_n;
    wire rc_flt = rc_lost;
    wire any_flt = ext_flt || rc_flt || stall_flt;
    wire run_en = arm_safe && !any_flt && (state != ST_IDLE) && (duty != 8'd0);
    wire pwm_hi = (pwm_cnt < duty) && (pwm_cnt < 8'd240);

    always @(posedge clk) begin
        if (!rst_n) begin
            arm_safe <= 1'b0;
        end else if (!arm_en || any_flt) begin
            arm_safe <= 1'b0;
        end else if (rc_thr == 8'd0) begin
            arm_safe <= 1'b1;
        end
    end

    wire [7:0] run_thr = (rc_thr < 8'd8)  ? 8'd0 :
                         (rc_thr < 8'd20) ? 8'd20 : rc_thr;

    wire [7:0] duty_tgt = (state == ST_IDLE)  ? 8'd0  :
    (state == ST_ALIGN) ? 8'd24 :
    (state == ST_RAMP)  ? 8'd36 : run_thr;

    wire ramping = arm_safe && !any_flt && ((state == ST_ALIGN) || (state == ST_RAMP) || (duty != duty_tgt));

    reg [2:0] err_code;
    always @(*) begin
        if (ext_flt)
            err_code = 3'd1;
        else if (rc_flt)
            err_code = 3'd3;
        else if (stall_flt)
            err_code = 3'd4;
        else
            err_code = 3'd0;
    end

//Sensorless BEMF zero-cross detector (4us ticks), leaky filter, phase-synced handoff
    wire [2:0] next_step = !dir_cur ? ((step_idx == 3'd5) ? 3'd0 : (step_idx + 3'd1)) :
    ((step_idx == 3'd0) ? 3'd5 : (step_idx - 3'd1));

    //Floating phase comparator for current step
    reg zc_sig;
    always @(*) begin
        case (step_idx)
            3'd0, 3'd3: zc_sig = bemf_in[2]; 
            //Phase C
            3'd1, 3'd4: zc_sig = bemf_in[1]; 
            //Phase B
            default: zc_sig = bemf_in[0]; 
            //Phase A
        endcase
    end

    //Expected BEMF level after zero-crossing
    wire zc_exp = step_idx[0] ^ dir_cur;
    //Sample only during PWM ON after deadtime (1us) + ringing (0.6us)
    wire zc_sample_en = pwm_hi && (pwm_cnt >= 8'd10);

    reg [11:0] step_t;
    reg [11:0] last_step_t;
    reg [11:0] ramp_t;
    reg [11:0] zc_delay_t;
    reg [5:0] align_ms;
    reg [2:0] zc_filt;
    reg [2:0] zc_good;
    reg [2:0] ramp_fail;
    reg zc_seen;

    //Demag blanking: 25% of step period, min 16us (4 ticks)
    wire [11:0] demag_raw = (state == ST_RAMP) ? {2'b00, ramp_t[11:2]} : {2'b00, last_step_t[11:2]};
    wire [11:0] demag_t = (demag_raw < 12'd4) ? 12'd4 : demag_raw;
    wire demag_done = (step_t >= demag_t);

    //Commutation delay after ZC: 15 deg adv (<300us), 7.5 deg (<800us), 0 deg (>=800us)
    wire [11:0] comm_delay_t = (last_step_t < 12'd75)  ? {2'b00, last_step_t[11:2]} :
                               (last_step_t < 12'd200) ? ({2'b00, last_step_t[11:2]} + {3'b000, last_step_t[11:3]}) :
                                                          {1'b0, last_step_t[11:1]};

    wire [11:0] next_step_avg = last_step_t - {2'b00, last_step_t[11:2]} + {2'b00, step_t[11:2]};
    //Ramp: 10ms -> 1.2ms (tuned for 1200kV inertia)
    wire [11:0] ramp_dec = (ramp_t > 12'd300) ? (ramp_t - {4'b0000, ramp_t[11:4]}) : 12'd300;

    always @(posedge clk) begin
        if (!rst_n) begin
            state <= ST_IDLE;
            step_idx <= 3'd0;
            step_t <= 12'd0;
            last_step_t <= 12'd2500;
            ramp_t <= 12'd2500;
            zc_delay_t <= 12'd0;
            align_ms <= 6'd0;
            zc_filt <= 3'd0;
            zc_good  <= 3'd0;
            ramp_fail <= 3'd0;
            zc_seen <= 1'b0;
            tach_out <= 1'b0;
            stall_flt <= 1'b0;
        end else begin
            //Clear stall fault when disarmed or throttle zero
            if (!arm_en || (rc_thr == 8'd0))
                stall_flt <= 1'b0;

            if (!arm_safe || any_flt) begin
                state <= ST_IDLE;
                step_t <= 12'd0;
                zc_delay_t <= 12'd0;
                align_ms <= 6'd0;
                zc_filt <= 3'd0;
                zc_good <= 3'd0;
                ramp_fail <= 3'd0;
                zc_seen <= 1'b0;
            end else begin
                case (state)
                    ST_IDLE: begin
                        step_t <= 12'd0;
                        zc_delay_t <= 12'd0;
                        zc_filt <= 3'd0;
                        zc_seen <= 1'b0;
                        if (rc_thr >= 8'd8) begin
                            state <= ST_ALIGN;
                            step_idx <= 3'd0;
                            align_ms <= 6'd0;
                            zc_good <= 3'd0;
                            ramp_fail <= 3'd0;
                        end
                    end

                    ST_ALIGN: begin
                        if (rc_thr < 8'd8) begin
                            state <= ST_IDLE;
                        end else if (tick_1ms) begin
                            if (align_ms == 6'd39) begin
                                state <= ST_RAMP;
                                step_idx <= next_step;
                                step_t <= 12'd0;
                                ramp_t <= 12'd2500;
                                last_step_t <= 12'd2500;
                                zc_good <= 3'd0;
                                ramp_fail <= 3'd0;
                                zc_seen <= 1'b0;
                                zc_filt <= 3'd0;
                            end else begin
                                align_ms <= align_ms + 6'd1;
                            end
                        end
                    end

                    ST_RAMP: begin
                        if (rc_thr < 8'd8) begin
                            state <= ST_IDLE;
                        end else begin
                            if (tick_4us && (step_t != 12'hfff))
                                step_t <= step_t + 12'd1;

                            if (step_t >= ramp_t) begin
                                step_idx <= next_step;
                                tach_out <= ~tach_out;
                                step_t <= 12'd0;
                                zc_seen <= 1'b0;
                                zc_filt <= 3'd0;

                                if (zc_seen && (ramp_t < 12'd1250)) begin
                                    zc_good <= zc_good + 3'd1;
                                    ramp_t  <= ramp_dec;
                                end else begin
                                    zc_good <= 3'd0;
                                    if (ramp_t > 12'd300) begin
                                        ramp_t <= ramp_dec;
                                    end else if (ramp_fail == 3'd7) begin
                                        stall_flt <= 1'b1;
                                        state <= ST_IDLE;
                                    end else begin
                                        ramp_fail <= ramp_fail + 3'd1;
                                    end
                                end
                            end else if (demag_done && !zc_seen) begin
                                //Leaky integrator on pwm_step (160ns * 8 = 1.28us)
                                if (pwm_step && zc_sample_en) begin
                                    if (zc_sig == zc_exp) begin
                                        if (zc_filt == 3'd7) begin
                                            zc_seen <= 1'b1;
                                            zc_filt <= 3'd0;
                                            //Phase-synced handoff straight into closed loop
                                            if ((ramp_t < 12'd1250) && (zc_good >= 3'd4)) begin
                                                state <= ST_RUN;
                                                last_step_t <= ramp_t;
                                                zc_delay_t  <= 12'd0;
                                            end
                                        end else begin
                                            zc_filt <= zc_filt + 3'd1;
                                        end
                                    end else if (zc_filt != 3'd0) begin
                                        zc_filt <= zc_filt - 3'd1;
                                    end
                                end
                            end else if (!demag_done) begin
                                zc_filt <= 3'd0;
                            end
                        end
                    end

                    ST_RUN: begin
                        if ((duty < 8'd20) && (rc_thr < 8'd8)) begin
                            state <= ST_IDLE;
                        end else begin
                            if (tick_4us && (step_t != 12'hfff))
                                step_t <= step_t + 12'd1;

                            if (!zc_seen) begin
                                if (demag_done) begin
                                    if (pwm_step && zc_sample_en) begin
                                        if (zc_sig == zc_exp) begin
                                            if (zc_filt == 3'd7) begin
                                                zc_seen <= 1'b1;
                                                zc_filt <= 3'd0;
                                                zc_delay_t <= 12'd0;
                                            end else begin
                                                zc_filt <= zc_filt + 3'd1;
                                            end
                                        end else if (zc_filt != 3'd0) begin
                                            zc_filt <= zc_filt - 3'd1;
                                        end
                                    end
                                end else begin
                                    zc_filt <= 3'd0;
                                end
                            end else begin
                                if (zc_delay_t >= comm_delay_t) begin
                                    step_idx <= next_step;
                                    tach_out <= ~tach_out;
                                    //Clamp min step to 48us (safe ceiling for ~1500kV)
                                    last_step_t <= (next_step_avg < 12'd12) ? 12'd12 : next_step_avg;
                                    step_t <= 12'd0;
                                    zc_seen <= 1'b0;
                                    zc_filt <= 3'd0;
                                    zc_delay_t  <= 12'd0;
                                end else if (tick_4us) begin
                                    zc_delay_t <= zc_delay_t + 12'd1;
                                end
                            end

                            //Stall / desync timeout (16ms without commutation in closed loop)
                            if (step_t >= 12'd4000) begin
                                stall_flt <= 1'b1;
                                state <= ST_IDLE;
                            end
                        end
                    end
                endcase
            end
        end
    end

//6 step commutation (active freewheeling)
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
            case (step_idx)
                3'd0: begin ah_req = pwm_hi; al_req = !pwm_hi; bl_req = 1'b1; end
                3'd1: begin ah_req = pwm_hi; al_req = !pwm_hi; cl_req = 1'b1; end
                3'd2: begin bh_req = pwm_hi; bl_req = !pwm_hi; cl_req = 1'b1; end
                3'd3: begin bh_req = pwm_hi; bl_req = !pwm_hi; al_req = 1'b1; end
                3'd4: begin ch_req = pwm_hi; cl_req = !pwm_hi; al_req = 1'b1; end
                3'd5: begin ch_req = pwm_hi; cl_req = !pwm_hi; bl_req = 1'b1; end
                default: begin
                    ah_req = 1'b0;
                    al_req = 1'b0;
                    bh_req = 1'b0;
                    bl_req = 1'b0;
                    ch_req = 1'b0;
                    cl_req = 1'b0;
                end
            endcase
        end
    end
    //Keep linter happy XD
    wire _unused = &{ena, ui_in[6], uio_in, rc_sub[9:8], 1'b0};

//Slew limiter (+1 every 8th PWM, -1 every 2nd PWM) and IDLE direction latch
    reg [2:0] slew_cnt;

    always @(posedge clk) begin
        if (!rst_n) begin
            duty <= 8'd0;
            slew_cnt <= 3'd0;
            dir_cur  <= 1'b0;
        end else begin
            if (!arm_safe || any_flt || (state == ST_IDLE)) begin
                duty <= 8'd0;
                slew_cnt <= 3'd0;
            end else if (pwm_end) begin
                slew_cnt <= slew_cnt + 3'd1;
                if (duty < duty_tgt) begin
                    if ((slew_cnt == 3'd7) || (state != ST_RUN))
                        duty <= duty + 8'd1;
                end else if (duty > duty_tgt) begin
                    if (slew_cnt[0])
                        duty <= duty - 8'd1;
                end
            end

            if (!arm_safe || (state == ST_IDLE))
                dir_cur <= dir_in;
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
    assign uo_out  = {any_flt, run_en, cl_out, ch_out, bl_out, bh_out, al_out, ah_out};
    assign uio_oe  = 8'hff;
    assign uio_out = {stall_flt, ramping, (state == ST_RUN), dir_cur, err_code, tach_out};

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
