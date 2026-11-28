<!---

This file is used to generate your project datasheet. Please fill in the information below and delete any unused
sections.

You can also include images in this folder and reference them in the markdown. Each image must be less than
512 kb in size, and the combined size of all images must be less than 1 MB.
-->

---

### 2. `docs/info.md`

```markdown
<!---

This file is used to generate your project datasheet. Please fill in the information below and delete any unused
sections.

You can also include images in this folder and reference them in the markdown. Each image must be less than
512 kb in size, and the combined size of all images should be less than 1 MB.
-->

## How it works

`tt_um_funtikfor_11_bldc_esc` is a digital controller for a 3-phase sensored brushless DC (BLDC) motor designed to run at 50 MHz inside a single Tiny Tapeout tile (GF180MCU). Everything is implemented purely in hardware using Verilog-2001 with no soft CPU or firmware.

### Input Conditioning & Timebase
* **Input synchronizers:** Every pin on `ui_in` and `uio_in` passes through a 2-stage flip-flop synchronizer first to prevent metastability from asynchronous Hall sensors and RC receiver edges.
* **Timebase:** A clock divider generates `tick_1us` every 50 cycles and `tick_1ms` every 1000 us, which drive the RC decoder and protection timers.
* **Hall filter & tachometer:** The `{hall_c, hall_b, hall_a}` state only updates if it stays stable for at least `1.0 us` (50 clocks). If invalid states like `000` or `111` show up (for example if the sensor cable disconnects) `hall_bad` goes high right away and all power outputs shut off immediately. Every valid Hall transition toggles `tach_out` for speed measurement.

### Throttle Modes & Telemetry
* **RC PWM mode (`manual_thr = 0`):** Measures the high pulse width on `ui_in[0]` in microseconds using a saturating 12-bit counter (capped at 4095). Pulses shorter than `800 us` or longer than `2200 us` are ignored as noise. Valid pulses map to `0..255` using bit shifts with no divider: anything `<= 1040 us` becomes `0`, `>= 2060 us` becomes `255`, and values in between compute as `(rc_us - 1040) >> 2`. After reset or if valid pulses stop for `100 ms`, `rc_lost` asserts and throttle resets to zero. In this mode `uio` acts as an output bus (`uio_oe = 8'hFF`) streaming live telemetry: `{stall_flt, ramping, dir_pend, dir_cur, err_code[2:0], tach_out}`.
* **Manual mode (`manual_thr = 1`):** Switches `uio` to input mode (`uio_oe = 8'h00`) and reads the `0..255` target throttle directly from `uio_in[7:0]`. RC timeout faults are ignored in this mode, which makes bench testing without a receiver much easier.

### PWM, Soft Start & Safe Reverse
* **PWM & bootstrap clamp:** The carrier runs at `24.414 kHz` (`50 MHz / 8 / 256`) to stay above audible whine. Maximum duty cycle is clamped at `240/256` (`93.75%`) so the low-side FET turns on every PWM period to recharge the high-side bootstrap capacitors.
* **Slew limiter:** Active `duty` changes by at most `±1` every second PWM period (a full 0 to 255 ramp takes about `20.9 ms`). Disarming (`arm_en = 0`) or any fault drops `duty` to zero immediately.
* **Safe reverse:** If `dir` toggles while the motor is running, the controller asserts `dir_pend`, forces the effective throttle target to `0`, ramps `duty` down to zero, and waits for at least `2 ms` of coasting with no Hall transitions. Only after the rotor settles does `dir_cur` flip and ramp back up in the new direction. When `arm_en = 0`, direction updates instantly.

### Commutation, Deadtime & Protections
* **Active freewheeling (Complementary PWM):** In reverse (`dir_cur = 1`) the cleaned Hall code is simply bitwise inverted (`~hall_clean`). The active phase drives both transistors complementarily (`H = pwm_hi`, `L = !pwm_hi`) while the return phase holds its low-side switch ON:

| `eff_hall` (`CBA`) | Active Phase (PWM / !PWM) | Return Phase (Low = 1) | Floating Phase |
| :---: | :---: | :---: | :---: |
| `101` | Phase A | BL | Phase C |
| `100` | Phase A | CL | Phase B |
| `110` | Phase B | CL | Phase A |
| `010` | Phase B | AL | Phase C |
| `011` | Phase C | AL | Phase B |
| `001` | Phase C | BL | Phase A |

* **Shoot-through protection (`phase_deadtime`):** Each of the three phases goes through its own deadtime submodule configured for `50` cycles (`1.0 us`). Simultaneous high and low requests are blocked, the active transistor turns off with zero delay, and the opposite transistor waits 50 clock cycles before turning on.
* **Stall protection:** While running (`run_en = 1`) with `duty >= 16` and no pending direction change, if no valid Hall transitions occur for `128 ms` straight, `stall_flt` latches high. It only clears when `arm_en = 0` or target throttle returns to zero (`thr_tgt == 0`).
* **Fault priority (`err_code[2:0]`):** `1` = external `fault_n`, `2` = Hall error (`000`/`111`), `3` = RC signal timeout, `4` = rotor stall, `0` = normal operation.

## How to test

1. **Quick bench test without an RC receiver:**
   * Set `fault_n = 1` (`ui[7]`), `manual_thr = 1` (`ui[6]`), `dir = 0` (`ui[4]`), and apply a valid Hall state like `ui[3:1] = 3'b101`.
   * Set `uio_in[7:0]` to half throttle (`8'd128`) and pull `arm_en = 1` (`ui[5]`).
   * `uo[6]` (`status_run`) should go high, `uo[7]` (`status_fault`) should stay low, `uo[0]`/`uo[1]` will output 24.4 kHz complementary PWM with `1 us` deadtime, and `uo[3]` (`bl_out`) will stay solid high.
   * Stepping Hall inputs through `101 -> 100 -> 110 -> 010 -> 011 -> 001` lets you check all 6 commutation steps.
2. **RC receiver & telemetry check:**
   * Switch `manual_thr = 0` (`ui[6]`), feed standard 50 Hz RC pulses (`1000..2000 us`) into `ui[0]`, and keep `fault_n = 1`.
   * Read `uio[7:0]` with a logic analyzer or MCU to see live fault codes, ramping/reverse flags, and the `tach_out` square wave.
3. **Automated cocotb tests:**
   * Run `cd test && make` for RTL simulation or `cd test && make GATES=yes` to test the synthesized gate-level netlist.

## External hardware

* **3-phase gate driver & power MOSFETs:** Connect `uo[5:0]` to a 3-phase half-bridge gate driver with bootstrap high-side supplies (such as DRV8300, FD6288, or three IR2101 drivers). Make sure the driver expects active-high inputs and 3.3 V logic levels (standard for GF180MCU on Tiny Tapeout).
* **Sensored BLDC motor (120° Hall sensors):** Connect the three Hall sensor outputs to `ui[3:1]`. If the motor uses open-collector Hall sensors, add pull-up resistors to 3.3 V (around 4.7k–10k).
* **External fault line (`ui[7]`):** Hook up the gate driver's `nFAULT` pin or an overcurrent comparator output here (active low, pulled up to 3.3 V during normal operation).
* **Throttle input:** Either a standard RC receiver / servo tester on `ui[0]` (`manual_thr = 0`) or an 8-bit DIP switch / MCU on `uio_in[7:0]` (`manual_thr = 1`).
