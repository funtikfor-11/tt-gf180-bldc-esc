# SPDX-FileCopyrightText: © 2024 Tiny Tapeout
# SPDX-License-Identifier: Apache-2.0

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles
from cocotb.triggers import ClockCycles, Edge, ReadOnly, RisingEdge


CLK_PER_US = 50      
#50 MHz clock
CLK_PER_MS = 50000
PWM_PERIOD = 2048     
#8 * 256 clocks (~24.4 kHz)


def set_ui(dut, rc=0, hall=0b101, dir_in=0, arm=0, manual=0, fault_n=1):
    val = (
        rc
        | (hall << 1)
        | (dir_in << 4)
        | (arm << 5)
        | (manual << 6)
        | (fault_n << 7)
    )
    dut.ui_in.value = val


async def reset_dut(dut):
    dut.ena.value = 1
    dut.ui_in.value = 0
    dut.uio_in.value = 0
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 5)


async def shoot_through_monitor(dut):
    #Watch uo_out edges so long 100ms delays don't slow down simulation
    while True:
        await Edge(dut.uo_out)
        await ReadOnly()
        if int(dut.rst_n.value) == 0:
            continue
        out = int(dut.uo_out.value)
        assert not ((out & 0x01) and (out & 0x02)), f"Phase A shoot-through: {out:08b}"
        assert not ((out & 0x04) and (out & 0x08)), f"Phase B shoot-through: {out:08b}"
        assert not ((out & 0x10) and (out & 0x20)), f"Phase C shoot-through: {out:08b}"


async def send_rc_pulse(dut, pulse_us, hall=0b101, dir_in=0, arm=1, fault_n=1):
    set_ui(dut, rc=1, hall=hall, dir_in=dir_in, arm=arm, manual=0, fault_n=fault_n)
    await ClockCycles(dut.clk, pulse_us * CLK_PER_US)
    set_ui(dut, rc=0, hall=hall, dir_in=dir_in, arm=arm, manual=0, fault_n=fault_n)
    await ClockCycles(dut.clk, 20 * CLK_PER_US)


async def measure_pwm_high(dut):
    counts = [0] * 6
    for _ in range(PWM_PERIOD):
        await RisingEdge(dut.clk)
        out = int(dut.uo_out.value)
        for bit in range(6):
            if (out >> bit) & 1:
                counts[bit] += 1
    return counts


@cocotb.test()
async def test_reset_and_hall_debounce(dut):
    cocotb.start_soon(Clock(dut.clk, 20, units="ns").start())
    await reset_dut(dut)
    cocotb.start_soon(shoot_through_monitor(dut))

    #Right after reset outputs should be off and fault active (fault_n=0)
    out = int(dut.uo_out.value)
    assert (out & 0x3F) == 0
    assert ((out >> 6) & 1) == 0  # run_en
    assert ((out >> 7) & 1) == 1  # any_flt
    assert int(dut.uio_oe.value) == 0xFF

    #Set valid hall and release external fault, RC is still missing -> err_code 3
    set_ui(dut, hall=0b101, arm=0, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 65)

    telemetry = int(dut.uio_out.value)
    assert ((telemetry >> 1) & 0x7) == 3
    tach_init = telemetry & 1

    #Short glitches < 50 clocks must be filtered out
    set_ui(dut, hall=0b000, arm=0, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 35)
    set_ui(dut, hall=0b101, arm=0, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 20)
    assert ((int(dut.uio_out.value) >> 1) & 0x7) == 3
    assert (int(dut.uio_out.value) & 1) == tach_init

    set_ui(dut, hall=0b100, arm=0, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 40)
    set_ui(dut, hall=0b101, arm=0, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 20)
    assert (int(dut.uio_out.value) & 1) == tach_init

    #Stable hall transition (> 50 clocks) should toggle tach_out
    set_ui(dut, hall=0b100, arm=0, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 60)
    assert (int(dut.uio_out.value) & 1) == (tach_init ^ 1)

  #Manual throttle mode switches uio to inputs
    set_ui(dut, hall=0b100, arm=0, manual=1, fault_n=1)
    await ClockCycles(dut.clk, 5)
    assert int(dut.uio_oe.value) == 0x00
    assert int(dut.uio_out.value) == 0x00


@cocotb.test()
async def test_deadtime_and_commutation(dut):
    cocotb.start_soon(Clock(dut.clk, 20, units="ns").start())
    await reset_dut(dut)
    cocotb.start_soon(shoot_through_monitor(dut))

#Run in manual mode at moderate throttle
    dut.uio_in.value = 100
    set_ui(dut, hall=0b101, dir_in=0, arm=1, manual=1, fault_n=1)
    await ClockCycles(dut.clk, 5 * CLK_PER_MS)

    out = int(dut.uo_out.value)
    assert ((out >> 6) & 1) == 1
    assert ((out >> 7) & 1) == 0

#Check deadtime on phase A (both H->L and L->H transitions)
    while (int(dut.uo_out.value) & 0x3) != 0b01:
        await RisingEdge(dut.clk)
    while (int(dut.uo_out.value) & 0x3) != 0b00:
        await RisingEdge(dut.clk)

    deadtime_hl = 0
    while (int(dut.uo_out.value) & 0x3) == 0b00:
        deadtime_hl += 1
        await RisingEdge(dut.clk)
    assert (int(dut.uo_out.value) & 0x3) == 0b10

    while (int(dut.uo_out.value) & 0x3) != 0b00:
        await RisingEdge(dut.clk)

    deadtime_lh = 0
    while (int(dut.uo_out.value) & 0x3) == 0b00:
        deadtime_lh += 1
        await RisingEdge(dut.clk)
    assert (int(dut.uo_out.value) & 0x3) == 0b01

    dut._log.info(f"Measured deadtime: H->L={deadtime_hl} clk, L->H={deadtime_lh} clk")
    assert deadtime_hl >= 48
    assert deadtime_lh >= 48

    #Verify all 6 CW commutation steps
#format: hall_state, pwm_hi_idx, pwm_lo_idx, low_on_idx, float_hi_idx, float_lo_idx
    cw_table = [
        (0b101, 0, 1, 3, 4, 5), 
        (0b100, 0, 1, 5, 2, 3),
        (0b110, 2, 3, 5, 0, 1),
        (0b010, 2, 3, 1, 4, 5),
        (0b011, 4, 5, 1, 2, 3),
        (0b001, 4, 5, 3, 0, 1),
    ]

    for hall, p_hi, p_lo, lo_on, off_hi, off_lo in cw_table:
        set_ui(dut, hall=hall, dir_in=0, arm=1, manual=1, fault_n=1)
        await ClockCycles(dut.clk, 130)
        hi = await measure_pwm_high(dut)
        hi_other = lo_on - 1

        assert hi[p_hi] > 100 and hi[p_lo] > 100, f"PWM missing for hall {hall:03b}: {hi}"
        assert hi[lo_on] == PWM_PERIOD and hi[hi_other] == 0, f"Wrong low phase for hall {hall:03b}: {hi}"
        assert hi[off_hi] == 0 and hi[off_lo] == 0, f"Floating phase active for hall {hall:03b}: {hi}"


@cocotb.test()
async def test_bootstrap_limit_and_reverse(dut):
    cocotb.start_soon(Clock(dut.clk, 20, units="ns").start())
    await reset_dut(dut)
    cocotb.start_soon(shoot_through_monitor(dut))

    #Max throttle - 255 must still leave off-time for bootstrap cap recharge
    dut.uio_in.value = 255
    set_ui(dut, hall=0b101, dir_in=0, arm=1, manual=1, fault_n=1)
    await ClockCycles(dut.clk, 23 * CLK_PER_MS)

    hi = await measure_pwm_high(dut)
    dut._log.info(f"Max throttle PWM counts: AH={hi[0]}, AL={hi[1]}")
    assert 1800 <= hi[0] <= 1920
    assert hi[1] >= 50

    # Test direction change in RC mode so telemetry flags are visible
    await reset_dut(dut)
    set_ui(dut, hall=0b101, dir_in=0, arm=1, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 65)
    await send_rc_pulse(dut, 1200, hall=0b101, dir_in=0, arm=1)
    await ClockCycles(dut.clk, 4 * CLK_PER_MS)

    telem = int(dut.uio_out.value)
    assert ((telem >> 4) & 1) == 0  # dir_cur = CW
    assert ((telem >> 5) & 1) == 0  # dir_pend = 0
    assert ((telem >> 6) & 1) == 0  # ramping = 0

    # Request CCW while motor is running
    set_ui(dut, hall=0b101, dir_in=1, arm=1, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 10)
    telem = int(dut.uio_out.value)
    assert ((telem >> 4) & 1) == 0  # still CW
    assert ((telem >> 5) & 1) == 1  # dir_pend = 1
    assert ((telem >> 6) & 1) == 1  # ramping down

    # Keep toggling hall sensors -> controller should coast and delay direction flip
    for h in [0b100, 0b110, 0b010, 0b011, 0b001, 0b101, 0b100]:
        set_ui(dut, hall=h, dir_in=1, arm=1, manual=0, fault_n=1)
        await ClockCycles(dut.clk, 800 * CLK_PER_US)

    telem = int(dut.uio_out.value)
    assert ((int(dut.uo_out.value) >> 6) & 1) == 0
    assert ((telem >> 4) & 1) == 0
    assert ((telem >> 5) & 1) == 1

    # Stop hall transitions for 3ms so coast timer expires and direction flips
    set_ui(dut, hall=0b101, dir_in=1, arm=1, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 3 * CLK_PER_MS)
    telem = int(dut.uio_out.value)
    assert ((telem >> 4) & 1) == 1
    assert ((telem >> 5) & 1) == 0

    # Let it ramp back up and verify CCW commutation
    await ClockCycles(dut.clk, 3 * CLK_PER_MS)
    hi = await measure_pwm_high(dut)
    assert hi[2] > 100 and hi[3] > 100
    assert hi[1] == PWM_PERIOD and hi[0] == 0
    assert hi[4] == 0 and hi[5] == 0

    # When disarmed, direction switches immediately
    set_ui(dut, hall=0b101, dir_in=0, arm=0, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 10)
    assert ((int(dut.uio_out.value) >> 4) & 1) == 0


@cocotb.test()
async def test_faults_and_stall_latch(dut):
    cocotb.start_soon(Clock(dut.clk, 20, units="ns").start())
    await reset_dut(dut)
    cocotb.start_soon(shoot_through_monitor(dut))

    set_ui(dut, hall=0b101, dir_in=0, arm=1, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 65)

    # Out-of-range RC pulses should not clear RC timeout
    await send_rc_pulse(dut, 500, hall=0b101, arm=1)
    await send_rc_pulse(dut, 2500, hall=0b101, arm=1)
    assert ((int(dut.uio_out.value) >> 1) & 0x7) == 3

    # Valid 1500us pulse starts the motor
    await send_rc_pulse(dut, 1500, hall=0b101, arm=1)
    await ClockCycles(dut.clk, 2 * CLK_PER_MS)
    assert ((int(dut.uio_out.value) >> 1) & 0x7) == 0
    assert ((int(dut.uo_out.value) >> 6) & 1) == 1

    # Lose RC signal for >100ms -> watchdog trips
    await ClockCycles(dut.clk, 50 * CLK_PER_MS)
    await send_rc_pulse(dut, 500, hall=0b101, arm=1)
    await ClockCycles(dut.clk, 52 * CLK_PER_MS)
    assert ((int(dut.uio_out.value) >> 1) & 0x7) == 3
    assert (int(dut.uo_out.value) & 0x7F) == 0
    assert ((int(dut.uo_out.value) >> 7) & 1) == 1

    # Invalid hall states (000 and 111) have higher priority than RC fault
    for bad_hall in [0b000, 0b111]:
        set_ui(dut, hall=bad_hall, arm=1, manual=0, fault_n=1)
        await ClockCycles(dut.clk, 65)
        assert ((int(dut.uio_out.value) >> 1) & 0x7) == 2

    # External fault_n=0 has top priority (err_code 1)
    set_ui(dut, hall=0b111, arm=1, manual=0, fault_n=0)
    await ClockCycles(dut.clk, 10)
    assert ((int(dut.uio_out.value) >> 1) & 0x7) == 1
    assert (int(dut.uo_out.value) & 0x3F) == 0

    # Clear external and hall faults
    set_ui(dut, hall=0b101, arm=1, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 65)

    # Keep sending RC pulses for ~160ms with locked rotor -> stall fault latches
    for _ in range(8):
        await send_rc_pulse(dut, 1500, hall=0b101, arm=1)
        await ClockCycles(dut.clk, 18500 * CLK_PER_US)

    telem = int(dut.uio_out.value)
    assert ((telem >> 7) & 1) == 1
    assert ((telem >> 1) & 0x7) == 4
    assert (int(dut.uo_out.value) & 0x7F) == 0

    # Remains latched while throttle > 0
    await send_rc_pulse(dut, 1500, hall=0b101, arm=1)
    await ClockCycles(dut.clk, 100)
    assert ((int(dut.uio_out.value) >> 7) & 1) == 1

    # Zero throttle clears the latch
    await send_rc_pulse(dut, 1000, hall=0b101, arm=1)
    await ClockCycles(dut.clk, 20)
    telem = int(dut.uio_out.value)
    assert ((telem >> 7) & 1) == 0
    assert ((telem >> 1) & 0x7) == 0

    # Trigger stall again and clear via disarming
    for _ in range(8):
        await send_rc_pulse(dut, 1500, hall=0b101, arm=1)
        await ClockCycles(dut.clk, 18500 * CLK_PER_US)
    assert ((int(dut.uio_out.value) >> 7) & 1) == 1

    set_ui(dut, hall=0b101, arm=0, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 10)
    assert ((int(dut.uio_out.value) >> 7) & 1) == 0

