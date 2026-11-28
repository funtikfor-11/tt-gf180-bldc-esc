![](../../workflows/gds/badge.svg) ![](../../workflows/docs/badge.svg) ![](../../workflows/test/badge.svg) ![](../../workflows/fpga/badge.svg)

# On-Chip BLDC Motor Controller — 6-Step Sensored BLDC ESC (`tt_um_funtikfor_11_bldc_esc`)

My project for **Tiny Tapeout (GF180MCU process, 1x1 tile, 50 MHz clock)** — a hardware 6-step sensored brushless DC (BLDC) motor controller written in plain Verilog-2001.

## Why I built this

I've been curious for a long time about how speed controllers actually work on the inside, not on the firmware level of some microcontroller, but directly in hardware — on flip-flops and logic gates. When I got the chance to put my own design onto real silicon through Tiny Tapeout I decided to build a full 6-step ESC from scratch.

The main idea going forward is to compare this custom chip against a regular off-the-shelf ESC on the exact same test bench with the same motor and power stage. I also want to run it for testing avionics and RC setups to see how hardware deadtime, stall protection and receiver signal loss behave without a single line of C code or interrupts. Everything already spins in simulation, now I'm just waiting for the actual chip so I can probe it with a scope.

## Key Specs

| Parameter | Value |
| :--- | :--- |
| Clock frequency | `50 MHz` |
| PWM carrier frequency | `24.414 kHz` (`50 MHz / 8 / 256`) |
| Duty cycle clamp | Max `240 / 256` (`93.75%`) so bootstrap capacitors always get recharge time |
| Hardware deadtime | `50` cycles (`1.0 us`) per phase + shoot-through interlock |
| Hall glitch filter | `50` cycles (`1.0 us`) debounce |
| Soft start (Slew Limiter) | `±1` step every 2nd PWM period (`~20.9 ms` ramp from 0 to 255) |
| Safe reverse | Drops throttle to `0` and waits `>= 2 ms` of coasting without Hall edges before flipping phases |
| RC PWM control | Valid pulse `800..2200 us`, throttle `1040..2060 us` -> `0..255`, `100 ms` watchdog |
| Stall protection | Trips after `128 ms` at `duty >= 16` with no rotation, clears on `!arm_en` or `thr_tgt == 0` |

## Pinout

| Pin | Direction | Signal | Description |
| :--- | :---: | :--- | :--- |
| `ui_in[0]` | In | `rc_pwm_in` | Standard RC PWM signal from receiver (`1000..2000 us`) |
| `ui_in[3:1]` | In | `{hall_c, hall_b, hall_a}` | Three 120° Hall sensors |
| `ui_in[4]` | In | `dir` | Rotation direction (`0` = CW, `1` = CCW) |
| `ui_in[5]` | In | `arm_en` | Motor arm / enable |
| `ui_in[6]` | In | `manual_thr` | `0` = RC throttle + telemetry on `uio`, `1` = manual 8-bit throttle via `uio_in` |
| `ui_in[7]` | In | `fault_n` | External fault from gate driver or current comparator (active low) |
| `uo_out[5:0]` | Out | `{cl, ch, bl, bh, al, ah}` | 6 gate drive outputs for the 3-phase half-bridge |
| `uo_out[6]` | Out | `status_run` | Running indicator (`run_en`) |
| `uo_out[7]` | Out | `status_fault` | Combined fault flag (`any_flt`) |
| `uio[7:0]` | In (`manual_thr=1`) | `thr_in[7:0]` | Direct unsigned 8-bit throttle `0..255` (`uio_oe = 8'h00`) |
| `uio[7:0]` | Out (`manual_thr=0`) | `{stall_flt, ramping, dir_pend, dir_cur, err_code[2:0], tach_out}` | Live status telemetry (`uio_oe = 8'hFF`) |

## Fault Codes (`err_code[2:0]`, highest priority first)

| Code | Reason |
| :---: | :--- |
| `1` | External fault (`fault_n == 0`) — highest priority |
| `2` | Hall sensor error (illegal states `3'b000` or `3'b111`) |
| `3` | RC signal lost (`100 ms` watchdog timeout, active only when `manual_thr == 0`) |
| `4` | Rotor stall (`stall_flt`) |
| `0` | All good, no errors |

## Running Tests

Before running make sure `PROJECT_SOURCES = project.v` is set in `test/Makefile`.

```bash
cd test
make             # RTL simulation (Icarus Verilog + cocotb)
make GATES=yes   # Gate-level simulation after synthesis
gtkwave tb.vcd   # Inspect waveforms
