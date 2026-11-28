# SPDX-FileCopyrightText: © 2024 Tiny Tapeout
# SPDX-License-Identifier: Apache-2.0

import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles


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

    # The following assersion is just an example of how to check the output values.
    # Change it to match the actual expected output of your module:
    assert dut.uo_out.value == 50

    # Keep testing the module by changing the input values, waiting for
    # one or more clock cycles, and asserting the expected output values.
