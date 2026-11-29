`default_nettype none
`timescale 1ns / 1ps

/* This testbench just instantiates the module and makes some convenient wires
   that can be driven / tested by the cocotb test.py.
*/
module tb ();

  // Dump the signals to a FST file. You can view it with gtkwave or surfer.
  initial begin
    $dumpfile("tb.fst");
    $dumpvars(0, tb);
    #1;
  end

  // Wire up the inputs and outputs:
  reg clk;
  reg rst_n;
  reg ena;
  reg [7:0] ui_in;
  reg [7:0] uio_in;
  wire [7:0] uo_out;
  wire [7:0] uio_out;
  wire [7:0] uio_oe;
tt_um_funtikfor_11_bldc_esc user_project (
      .ui_in  (ui_in),
      .uo_out (uo_out),
      .uio_in (uio_in),
      .uio_out(uio_out),
      .uio_oe (uio_oe),
      .ena (ena),
      .clk (clk),
      .rst_n (rst_n)
  );

   //50 MHz clock (20ns period)
    initial clk = 1'b0;
    always #10 clk = ~clk;

    //Decode DUT outputs
    wire ah_out = uo_out[0];
    wire al_out = uo_out[1];
    wire bh_out = uo_out[2];
    wire bl_out = uo_out[3];
    wire ch_out = uo_out[4];
    wire cl_out = uo_out[5];
    wire run_en = uo_out[6];
    wire any_flt = uo_out[7];

    wire tach_out = uio_out[0];
    wire [2:0] err_c = uio_out[3:1];
    wire dir_cur  = uio_out[4];
    wire closed_loop = uio_out[5];
    wire ramping  = uio_out[6];
    wire stall_flt = uio_out[7];

    //Input signals
    reg       rc_in;
    reg [2:0] bemf_in;
    reg       dir_in;
    reg       arm_en;
    reg       fault_n;

    always @(*) begin
        ui_in = {fault_n, 1'b0, arm_en, dir_in, bemf_in, rc_in};
    end

    //shoot-through check on every clock (deadtime verification)
    always @(posedge clk) begin
        if (rst_n) begin
            if ((ah_out && al_out) || (bh_out && bl_out) || (ch_out && cl_out)) begin
                $display("[%0t us] FATAL: SHOOT-THROUGH DETECTED! A=%b%b B=%b%b C=%b%b",
                         $time/1000, ah_out, al_out, bh_out, bl_out, ch_out, cl_out);
                $finish;
            end
        end
    end

    //50 Hz RC PWM generator (pulse width in us)
    integer rc_pulse_us;
    integer rc_cnt_us;

    initial begin
        rc_pulse_us = 1000;
        rc_cnt_us = 0;
        rc_in = 1'b0;
    end

    always begin
        #1000; //1 us
        if (rc_cnt_us < rc_pulse_us)
            rc_in = 1'b1;
        else
            rc_in = 1'b0;

        if (rc_cnt_us >= 19999)
            rc_cnt_us = 0;
        else
            rc_cnt_us = rc_cnt_us + 1;
    end


    // Behavioral 1200kV 3S 12V 14pole BLDC motor model 1us physics step
    function real wrap360;
        input real a;
        real r;
        begin
            r = a;
            while (r >= 360.0) r = r - 360.0;
            while (r < 0.0) r = r + 360.0;
            wrap360 = r;
        end
    endfunction

    //Trapezoidal unit BEMF: rising ZC at 0 deg, falling ZC at 180 deg
    function real trap_bemf;
        input real a;
        real x;
        begin
            x = wrap360(a);
            if (x < 30.0)
                trap_bemf = x / 30.0;
            else if (x < 150.0)
                trap_bemf = 1.0;
            else if (x < 210.0)
                trap_bemf = (180.0 - x) / 30.0;
            else if (x < 330.0)
                trap_bemf = -1.0;
            else
                trap_bemf = (x - 360.0) / 30.0;
        end
    endfunction

    integer clk_1us;
    integer ah_acc, al_acc, bh_acc, bl_acc, ch_acc, cl_acc;

    real theta_e;     
   //electrical angle [0..360) deg
    real omega_e;     
   //electrical speed [deg/us] (0.60 deg/us ~= 14300 RPM on 14P)
    real ea, eb, ec;
    real va, vb, vc;
    real v_app, k_dir, i_ph, drag;
    integer a_drv, b_drv, c_drv;

    
   //1200kV 3S parameters: Vbus=12V, R=0.25 Ohm, Ke=20 V/(deg/us), tau_m~=15ms
    localparam real VBUS = 12.0;
    localparam real R_PH = 0.25;
    localparam real KE_ELEC = 20.0;
    localparam real GAIN_ACCEL = 8.33e-7;
    localparam real B_DRAG = 2.5;

    initial begin
        clk_1us = 0;
        ah_acc = 0; al_acc = 0;
        bh_acc = 0; bl_acc = 0;
        ch_acc = 0; cl_acc = 0;
        theta_e = 15.0;
        omega_e = 0.0;
        bemf_in = 3'b000;
    end

    always @(posedge clk) begin
        if (!rst_n) begin
            clk_1us <= 0;
            ah_acc <= 0; al_acc <= 0;
            bh_acc <= 0; bl_acc <= 0;
            ch_acc <= 0; cl_acc <= 0;
            theta_e <= 15.0;
            omega_e <= 0.0;
            bemf_in <= 3'b000;
        end else begin
            //Accumulate MOSFET on-time over 1us (50 clocks)
            ah_acc <= ah_acc + ah_out;
            al_acc <= al_acc + al_out;
            bh_acc <= bh_acc + bh_out;
            bl_acc <= bl_acc + bl_out;
            ch_acc <= ch_acc + ch_out;
            cl_acc <= cl_acc + cl_out;

           

            if (clk_1us == 49) begin
                clk_1us <= 0;

                //Phase unit BEMF matching DUT commutation table
                ea = trap_bemf(theta_e + 30.0);
                eb = trap_bemf(theta_e - 90.0);
                ec = trap_bemf(theta_e - 210.0);

                //Average phase voltages and driven flags
                a_drv = (ah_acc + al_acc) > 0;
                b_drv = (bh_acc + bl_acc) > 0;
                c_drv = (ch_acc + cl_acc) > 0;

                va = (ah_acc / 50.0) * VBUS;
                vb = (bh_acc / 50.0) * VBUS;
                vc = (ch_acc / 50.0) * VBUS;

                v_app = 0.0;
                k_dir = 0.0;

               //Active phase pair voltage and torque factor
               if (a_drv && b_drv && !c_drv) begin
                    v_app = va - vb;
                    k_dir = (ea - eb) * 0.5;
                end else if (a_drv && c_drv && !b_drv) begin
                    v_app = va - vc;
                    k_dir = (ea - ec) * 0.5;
                end else if (b_drv && c_drv && !a_drv) begin
                    v_app = vb - vc;
                    k_dir = (eb - ec) * 0.5;
                end

                //Phase current and rotor kinematics (dt = 1us)
                if (k_dir != 0.0 || v_app != 0.0)
                    i_ph = (v_app - KE_ELEC * omega_e * k_dir) / R_PH;
                else
                    i_ph = 0.0;

                drag    = B_DRAG * omega_e;
                omega_e = omega_e + (i_ph * k_dir - drag) * GAIN_ACCEL;
                theta_e = wrap360(theta_e + omega_e);

                //Comparator outputs vs virtual neutral and with small speed threshold
                if ((omega_e > 0.002) || (omega_e < -0.002)) begin
                    bemf_in[0] <= (ea >= 0.0); 
                   //Phase A
                    bemf_in[1] <= (eb >= 0.0); 
                   //Phase B
                    bemf_in[2] <= (ec >= 0.0); 
                   //Phase C
                end else begin
                    bemf_in <= 3'b000;
                end

                ah_acc <= 0; al_acc <= 0;
                bh_acc <= 0; bl_acc <= 0;
                ch_acc <= 0; cl_acc <= 0;
            end else begin
                clk_1us <= clk_1us + 1;
            end
        end
    end

    //Monitor key transitions and RPM
    reg prev_cl, prev_flt, prev_tach;
    time last_tach_t;
    integer step_us_meas, rpm_meas;

    always @(posedge clk) begin
        if (!rst_n) begin
            prev_cl <= 1'b0;
            prev_flt <= 1'b0;
            prev_tach <= 1'b0;
            last_tach_t <= 0;
        end else begin
            prev_cl <= closed_loop;
            prev_flt <= any_flt;
            prev_tach <= tach_out;

            if (closed_loop && !prev_cl)
                $display("[%0t ms] >>> CLOSED-LOOP LOCKED (ST_RAMP -> ST_RUN)!", $time/1000000);
           
            if (!closed_loop && prev_cl)
                $display("[%0t ms] <<< EXITED CLOSED-LOOP", $time/1000000);
           
            if (any_flt && !prev_flt)
                $display("[%0t ms] !!! FAULT: err_code=%0d stall=%b", $time/1000000, err_c, stall_flt);

            if (tach_out != prev_tach) begin
                if (last_tach_t != 0) begin
                    step_us_meas = ($time - last_tach_t) / 1000;
                    if (step_us_meas > 0)
                        rpm_meas = 10000000 / (step_us_meas * 7); 
                   //6 steps * 7 pole pairs
                end
                last_tach_t <= $time;
            end
        end
    end

    //Test scenario
   
    initial begin
        $dumpfile("tb_bldc_esc.vcd");
        $dumpvars(0, tb_bldc_esc);

        ena = 1'b1;
        rst_n = 1'b0;
        uio_in = 8'd0;
        dir_in = 1'b0; 
       //CW
        arm_en  = 1'b0;
        fault_n = 1'b1;

        #1000;
        rst_n = 1'b1;
        $display("[0 ms] Reset released, arming at 1000us RC...");

        //1 Safe arm (need valid 1000us RC pulse + arm_en=1)
        arm_en = 1'b1;
        rc_pulse_us = 1000;
        #45_000_000; //45 ms (2+ RC frames)

        //2 Mid throttle: align -> open-loop ramp - phase-synced handoff to ST_RUN
        $display("[%0t ms] Throttle -> 1500us (mid)", $time/1000000);
        rc_pulse_us = 1500;
        #180_000_000; 
       //180 ms
        $display("[%0t ms] Mid throttle status: closed_loop=%b, step=%0d us, ~%0d RPM",
                 $time/1000000, closed_loop, step_us_meas, rpm_meas);

        //3 High throttle: test acceleration & auto timing advance
        $display("[%0t ms] Throttle -> 1900us (high)", $time/1000000);
        rc_pulse_us = 1900;
        #80_000_000; 
       //80 ms
        $display("[%0t ms] High throttle status: closed_loop=%b, step=%0d us, ~%0d RPM",
                 $time/1000000, closed_loop, step_us_meas, rpm_meas);

        //4 Throttle cut - IDLE
        $display("[%0t ms] Throttle -> 1000us (idle)", $time/1000000);
        rc_pulse_us = 1000;
        #40_000_000;

        //5 External fault test
        $display("[%0t ms] Triggering external fault_n=0", $time/1000000);
        fault_n = 1'b0;
        #1_000_000;
        if (any_flt && !run_en && (err_c == 3'd1))
            $display("[%0t ms] External fault check PASSED", $time/1000000);
        else
            $display("[%0t ms] External fault check FAILED!", $time/1000000);

        $display("[%0t ms] Simulation complete.", $time/1000000);
        $finish;
    end

endmodule
