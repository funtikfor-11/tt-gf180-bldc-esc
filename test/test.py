import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, Timer


def pack_ui(rc=0, bemf=0, dir_in=0, arm=0, fault_n=1):
    return (
        ((fault_n & 1) << 7)
        | ((arm & 1) << 5)
        | ((dir_in & 1) << 4)
        | ((bemf & 7) << 1)
        | (rc & 1)
    )


async def send_rc_pulse(dut, pulse_us, bemf=0, dir_in=0, arm=1, fault_n=1):
    """Send a single RC PWM pulse at 50 MHz (50 clocks = 1 us)."""
    dut.ui_in.value = pack_ui(rc=1, bemf=bemf, dir_in=dir_in, arm=arm, fault_n=fault_n)
    await ClockCycles(dut.clk, pulse_us * 50)
    dut.ui_in.value = pack_ui(rc=0, bemf=bemf, dir_in=dir_in, arm=arm, fault_n=fault_n)
    await ClockCycles(dut.clk, 20)


@cocotb.test()
async def test_bldc_esc(dut):
    dut._log.info("Start BLDC ESC test")

    # 50 MHz clock (20 ns period)
    clock = Clock(dut.clk, 20, units="ns")
    cocotb.start_soon(clock.start())

    # Reset
    dut.ena.value = 1
    dut.uio_in.value = 0
    dut.ui_in.value = pack_ui(rc=0, bemf=0, dir_in=0, arm=0, fault_n=1)
    dut.rst_n.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 10)

    #1Check uio_oe is always output and initial RC-lost fault is active
    assert int(dut.uio_oe.value) == 0xFF, "uio_oe must be 0xFF"
    uo = int(dut.uo_out.value)
    uio = int(dut.uio_out.value)
    assert (uo & 0x3F) == 0, "All gate outputs must be 0 after reset"
    assert (uo >> 7) & 1 == 1, "any_flt should be 1 before first valid RC pulse"
    assert (uio >> 1) & 0x7 == 3, "err_code should be 3 (rc_flt) before first RC pulse"

    #2Safe arming with valid 1000us RC pulse and dir_in=1 (CCW)
    dut._log.info("Sending 1000us RC pulse to arm (dir=CCW)")
    await send_rc_pulse(dut, pulse_us=1000, dir_in=1, arm=1, fault_n=1)

    uo = int(dut.uo_out.value)
    uio = int(dut.uio_out.value)
    assert (uo >> 7) & 1 == 0, "any_flt should clear after valid 1000us RC pulse"
    assert (uio >> 1) & 0x7 == 0, "err_code should be 0 when armed"
    assert (uio >> 4) & 1 == 1, "dir_cur should latch dir_in=1 in IDLE"
    assert (uo >> 6) & 1 == 0, "run_en should stay 0 at zero throttle"

    #3Start motor with 1500us RC pulse -> enters ST_ALIGN and outputs PWM
    dut._log.info("Sending 1500us RC pulse to start alignment")
    await send_rc_pulse(dut, pulse_us=1500, dir_in=1, arm=1, fault_n=1)

    #Wait 10 PWM periods ~20500 clocks so slew limiter ramps duty> 0
    saw_ah = False
    saw_al = False
    saw_bl = False
    for _ in range(22000):
        await ClockCycles(dut.clk, 1)
        uo = int(dut.uo_out.value)
        ah = (uo >> 0) & 1
        al = (uo >> 1) & 1
        bh = (uo >> 2) & 1
        bl = (uo >> 3) & 1
        ch = (uo >> 4) & 1
        cl = (uo >> 5) & 1

        # Verify hardware deadtime (never shoot-through)
        assert not (ah and al), "Shoot-through on Phase A!"
        assert not (bh and bl), "Shoot-through on Phase B!"
        assert not (ch and cl), "Shoot-through on Phase C!"

        if ah:
            saw_ah = True
        if al:
            saw_al = True
        if bl:
            saw_bl = True

    uo = int(dut.uo_out.value)
    uio = int(dut.uio_out.value)
    assert (uo >> 6) & 1 == 1, "run_en should be 1 during ST_ALIGN"
    assert (uio >> 6) & 1 == 1, "ramping flag should be 1 during ST_ALIGN"
    assert saw_ah and saw_al and saw_bl, "Expected complementary PWM on A and low-side ON on B (step 0)"

    #4External fault shutdown test
    dut._log.info("Triggering external fault_n=0")
    dut.ui_in.value = pack_ui(rc=0, dir_in=1, arm=1, fault_n=0)
    await ClockCycles(dut.clk, 10)

    uo = int(dut.uo_out.value)
    uio = int(dut.uio_out.value)
    assert (uo & 0x3F) == 0, "All gates must shut off immediately on external fault"
    assert (uo >> 6) & 1 == 0, "run_en must be 0 on fault"
    assert (uo >> 7) & 1 == 1, "any_flt must be 1 on external fault"
    assert (uio >> 1) & 0x7 == 1, "err_code must be 1 (ext_flt)"

    dut._log.info("All BLDC ESC checks passed!")
