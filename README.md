# On-Chip BLDC Motor Controller - 6-Step Sensorless BLDC ESC (`tt_um_funtikfor_11_bldc_esc`)

My project for Tiny Tapeout (GF180MCU process, 1x1 tile, 50 MHz clock) — a hardware 6-step sensorless brushless DC (BLDC) motor controller written in plain Verilog-2001.

## Why I built this

I've been curious for a long time about how speed controllers actually work on the inside, not on the firmware level of some microcontroller, but directly in hardware - on flip-flops and logic gates. When I got the chance to put my own design onto real silicon through Tiny Tapeout I decided to build a full 6-step sensorless ESC from scratch. Instead of using Hall sensors, it track the rotor position by reading back-EMF zero-crossings from external comparators

The main idea going forward is to compare this custom chip against a regular off-the-shelf ESC on the exact same test bench with the same motor and power stage. I also want to run it for testing avionics and RC setups to see how hardware deadtime, active freewheeling, stall protection and receiver signal loss behave without a single line of C code or interrupts. Everything already spins in simulation, now I'm just waiting for actual chip so I can probe it with a scope

## Key Specs

| Parameters | Values |
|---|---|
| Clock frequency | 50 MHz |
| PWM carrier frequency | 24.414 kHz (50 MHz / 8 / 256), complementary PWM (Active Freewheeling) |
| Duty cycle clamp | Max 240 / 256 (93.75%) so bootstrap capacitors always get recharge time |
| Hardware deadtime | 50 cycles (1.0 us) per phase + shoot-through interlock |
| Startup sequence | Open-loop align (40 ms) + ramp (10 ms down to 1.2 ms at duty 36) into closed-loop BEMF |
| BEMF detection | PWM-synced zero-crossing sampling + demag blanking + leaky integrator filter |
| Timing advance | Automatic phase advance (0° / 7.5° / 15°) depending on speed |
| Soft start (Slew Limiter) | Smooth throttle ramp (~72 ms from min to full throttle) |
| RC PWM control | Standard 50 Hz RC pulse (1000..2000 us) with signal-loss watchdog |
| Stall protection | Trips on lost sync / no commutation (`stall_flt`), clears on disarm or zero throttle |

## Pinout

| Pin | Direction | Signal | Description |
|---|---|---|---|
| `ui_in[0]` | In | `rc_pwm_in` | Standard RC PWM signal from receiver (1000..2000 us) |
| `ui_in[3:1]` | In | `bemf_in[2:0]` | Three external BEMF comparator outputs (`{bemf_c, bemf_b, bemf_a}`) |
| `ui_in[4]` | In | `dir` | Rotation direction (0 = CW, 1 = CCW) |
| `ui_in[5]` | In | `arm_en` | Motor arm / enable |
| `ui_in[6]` | In | `manual_thr` | 0 = RC throttle + telemetry on `uio`, 1 = manual 8-bit throttle via `uio_in` |
| `ui_in[7]` | In | `fault_n` | External fault from gate driver or current comparator (active low) |
| `uo_out[5:0]` | Out | `{cl, ch, bl, bh, al, ah}` | 6 gate drive outputs for the 3-phase half-bridge |
| `uo_out[6]` | Out | `status_run` | Running indicator |
| `uo_out[7]` | Out | `status_fault` | Combined fault flag |
| `uio[7:0]` | In (`manual_thr=1`) | `thr_in[7:0]` | Direct unsigned 8-bit throttle 0..255 (`uio_oe = 8'h00`) |
|
