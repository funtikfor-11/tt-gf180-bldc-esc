<!---

This file is used to generate your project datasheet. Please fill in the information below and delete any unused
sections.

You can also include images in this folder and reference them in the markdown. Each image must be less than
512 kb in size, and the combined size of all images should be less than 1 MB.
-->

## How it works

`tt_um_funtikfor_11_bldc_esc` is a 6-step sensored brushless DC (BLDC) motor controller written in Verilog-2001 for Tiny Tapeout (GF180MCU, 1x1 tile, 50 MHz clock). I built it because I always wanted to understand how speed controllers work down at the logic gate level without any microcontroller firmware, and I plan to compare this chip side-by-side with a regular off-the-shelf ESC as well as use it for testing avionics and RC setups.

Everything runs purely in hardware across a few main blocks:

* **Input synchronizers and timebase:** All pins on `ui_in` and `uio_in` pass through 2-stage flip-flop synchronizers so asynchronous Hall sensors and RC edges do not cause metastability. A clock divider generates `1 us` (50 cycles) and `1 ms` (1000 us) ticks for the timers.
* **Hall debounce filter and tachometer:** The 3-bit Hall input `{hall_c, hall_b, hall_a}` must stay stable for `1.0 us` (50 clocks) before updating. If invalid codes `000` or `111` appear `hall_bad` triggers immediately and shuts off all power outputs. Every valid Hall step toggles `tach_out`.
* **RC PWM decoder and watchdog:** Measures high pulse width on `ui_in[0]` in microseconds using a saturating 12-bit counter (max 4095). Pulses outside `800..2200 us` are ignored as noise. Valid pulses map to `0..255` without a divider (`<= 1040 us` gives `0`, `>= 2060 us` gives `255`, and values in between use `(rc_us - 1040) >> 2`). After reset or `100 ms` without valid pulses `rc_lost` asserts and throttle resets to `0`.
* **Manual mode and telemetry:** When `manual_thr = 1`, `uio` acts as an input bus (`uio_oe = 8'h00`) for direct 8-bit throttle (`0..255`) and RC timeout is ignored. When `manual_thr = 0`, `uio` outputs live status telemetry (`uio_oe = 8'hFF`): `{stall_flt, ramping, dir_pend, dir_cur, err_code[2:0], tach_out}`.
* **PWM and bootstrap limit:** The PWM generator runs at `24.414 kHz` (`50 MHz / 8 / 256`). Maximum duty cycle is clamped at `240/256` (`93.75%`) so the low-side FET turns on every PWM period to recharge the high-side bootstrap capacitors.
* **Soft start and safe reverse:** Active `duty` ramps by `±1` every second PWM period (`~20.9 ms` from 0 to 255), or drops straight to `0` on disarm or fault. If `dir` changes while running, the controller sets `dir_pend`, ramps `duty` down to `0`, and waits at least `2 ms` of coasting with no Hall transitions before flipping `dir_cur`. When `arm_en = 0`, direction updates right away.
* **Deadtime and fault protection:** Each phase passes through a `phase_deadtime` block that prevents shoot-through and inserts `50` cycles (`1.0 us`) of deadtime between high and low transitions. If running with `duty >= 16` and no Hall edges for `128 ms`, `stall_flt` latches until `arm_en = 0` or target throttle returns to `0`. Error priority on `err_code[2:0]`: `1` = external `fault_n`, `2` = Hall error, `3` = RC timeout, `4` = stall, `0` = no fault.

For reverse (`dir_cur = 1`), the filtered Hall state is bitwise inverted (`~hall_clean`). The active phase runs complementary PWM (`H = pwm_hi`, `L = !pwm_hi`) for active freewheeling while the return phase holds its low-side switch ON:

| `eff_hall` (`CBA`) | Active Phase (PWM / !PWM) | Return Phase (Low = 1) | Floating Phase |
| :---: | :---: | :---: | :---: |
| `101` | Phase A | BL | Phase C |
| `100` | Phase A | CL | Phase B |
| `110` | Phase B | CL | Phase A |
| `010` | Phase B | AL | Phase C |
| `011` | Phase C | AL | Phase B |
| `001` | Phase C | BL | Phase A |

## How to test

1. **Manual bench test without an RC receiver:**
   * Set `fault_n = 1` (`ui[7]`), `manual_thr = 1` (`ui[6]`), `dir = 0` (`ui[4]`), and apply a valid Hall code such as `ui[3:1] = 3'b101`.
   * Set `uio_in[7:0]` to half throttle (`8'd128`) and set `arm_en = 1` (`ui[5]`).
   * Check that `uo[6]` (`status_run`) goes high, `uo[7]` (`status_fault`) stays low, `uo[0]` and `uo[1]` output 24.4 kHz complementary PWM with `1.0 us` deadtime, and `uo[3]` (`bl_out`) stays high.
   * Cycle Hall inputs through `101 -> 100 -> 110 -> 010 -> 011 -> 001` to verify all 6 commutation steps.
2. **RC receiver and telemetry test:**
   * Set `manual_thr = 0` (`ui[6]`), keep `fault_n = 1`, and feed standard 50 Hz RC pulses (`1000..2000 us`) into `ui[0]`.
   * Read `uio[7:0]` to check live `err_code`, ramping/reverse flags, and the `tach_out` signal.
3. **Simulation:**
   * Run `cd test && make` for RTL simulation or `cd test && make GATES=yes` for gate-level simulation with cocotb.

## External hardware

* **3-phase gate driver and MOSFET bridge:** Connect `uo[5:0]` to an active-high 3-phase half-bridge gate driver with bootstrap supplies (such as DRV8300, FD6288, or three IR2101 drivers) compatible with 3.3 V GF180MCU logic levels.
* **Sensored BLDC motor (120° Hall sensors):** Connect the three Hall outputs to `ui[3:1]`, adding pull-up resistors to 3.3 V if the sensors are open-collector.
* **External fault input (`ui[7]`):** Connect the gate driver `nFAULT` pin or an overcurrent comparator output (active low, pulled up to 3.3 V when healthy).
* **Throttle source:** Either a standard RC receiver / servo tester on `ui[0]` (`manual_thr = 0`) or an 8-bit switch bank / MCU on `uio_in[7:0]` (`manual_thr = 1`).
