<!---

This file is used to generate your project datasheet. Please fill in the information below and delete any unused
sections.

You can also include images in this folder and reference them in the markdown. Each image must be less than
512 kb in size, and the combined size of all images should be less than 1 MB.
-->

## How it works
This is a hardware 6-step sensorless brushless DC (BLDC) electronic speed controller (ESC) designed for ~1200 kV motors (3S–4S, max 1500 kV) running from a 50 MHz clock:

- **RC PWM decoder & watchdog:** Measures 1000–2000 µs servo pulses on `rc_in` using a 4 µs prescaler and triggers an RC loss fault (`err_code = 3`) if valid pulses stop for 100 ms.
- **Safe arming:** Requires `arm_en = 1`, no active faults, and zero throttle before enabling motor startup. Direction (`dir_in`) is latched only in `IDLE`.
- **24 kHz complementary PWM (active freewheeling):** Duty cycle is capped at 240/256 (93.75%) to keep bootstrap gate drivers charged, with a hardware slew-rate limiter.
- **Hardware deadtime:** Three independent `phase_deadtime` blocks enforce a fixed 1 µs (50 clock cycles) deadtime between high-side and low-side gate outputs to prevent shoot-through.
- **Sensorless startup & closed-loop BEMF:** Executes a 40 ms rotor alignment (`ST_ALIGN`), an open-loop acceleration ramp (`ST_RAMP`, 10 ms down to 1.2 ms), and a phase-synced handoff into closed-loop commutation (`ST_RUN`). Zero-crossings are sampled during `PWM ON` after demag blanking using a leaky integrator filter, with automatic timing advance (0° / 7.5° / 15°).
- **Telemetry (`uio_out`):** Outputs tachometer toggle, 3-bit error code (`0`=OK, `1`=external fault, `3`=RC lost, `4`=stall/desync), active direction, closed-loop flag, ramping flag, and stall fault.

## How to test

1. Set `fault_n = 1`, `arm_en = 1`, `dir_in = 0` (CW), and apply a 50 Hz RC PWM signal at 1000 µs on `rc_in`.
2. Verify `any_flt` (`uo[7]`) clears to `0` and `err_code` (`uio[3:1]`) reads `0`.
3. Increase the RC pulse width above ~1072 µs (e.g. 1500 µs). Observe `run_en` (`uo[6]`) and `ramping` (`uio[6]`) go high, and 24 kHz complementary PWM with 1 µs deadtime appear on `uo[5:0]`.
4. Feed phase BEMF comparator signals into `ui[3:1]` (or connect a BLDC power stage) to observe the transition into `closed_loop` (`uio[5] = 1`) and commutation pulses on `tach_out` (`uio[0]`).
5. Pull `fault_n` (`ui[7]`) low at any time to verify immediate gate shutdown (`uo[5:0] = 0`, `any_flt = 1`, `err_code = 1`).

## External hardware

To drive a physical BLDC motor, this ASIC requires:
- 3 half-bridge MOSFET gate drivers (e.g., IR2101 / FD6288 / DRV8300) and 6 N-channel MOSFETs
- Virtual neutral resistor network and 3 analog comparators for zero-crossing BEMF sensing (`bemf_a`, `bemf_b`, `bemf_c`)
- Optional external overcurrent/overtemperature comparator wired to active-low `fault_n`
- Standard 50 Hz RC receiver or PWM throttle generator
