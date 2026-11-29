import cocotb
from cocotb.clock import Clock
from cocotb.triggers import ClockCycles, Timer


# main helper for ui_in bits
def make_ui(rc=0, hall=0b101, dir_in=0, arm=0, manual=1, fault_n=1):
    val = (rc & 1)
    val |= (hall & 0x7) << 1
    val |= (dir_in & 1) << 4
    val |= (arm & 1) << 5
    val |= (manual & 1) << 6
    val |= (fault_n & 1) << 7
    return val


def decode_uo(uo_val):
    return {
        "ah": (uo_val >> 0) & 1,
        "al": (uo_val >> 1) & 1,
        "bh": (uo_val >> 2) & 1,
        "bl": (uo_val >> 3) & 1,
        "ch": (uo_val >> 4) & 1,
        "cl": (uo_val >> 5) & 1,
        "run": (uo_val >> 6) & 1,
        "flt": (uo_val >> 7) & 1,
    }


def assert_no_shoot_through(uo_val):
    s = decode_uo(uo_val)
    assert not (s["ah"] and s["al"]), f"phase A shoot thru! uo={uo_val:#04x}"
    assert not (s["bh"] and s["bl"]), f"phase B shoot thru! uo={uo_val:#04x}"
    assert not (s["ch"] and s["cl"]), f"phase C shoot thru! uo={uo_val:#04x}"


async def init_dut(dut):
    clock = Clock(dut.clk, 20, unit="ns")
    cocotb.start_soon(clock.start())
    dut.ena.value = 1
    dut.rst_n.value = 0
    dut.ui_in.value = 0
    dut.uio_in.value = 0
    await ClockCycles(dut.clk, 10)
    dut.rst_n.value = 1
    await ClockCycles(dut.clk, 5)


async def send_rc_pulse(dut, pulse_us, hall=0b101, dir_in=0, arm=1):
    #send one rc pwm pulse in microseconds (50mhz = 50 clks per us)
    dut.ui_in.value = make_ui(rc=1, hall=hall, dir_in=dir_in, arm=arm, manual=0, fault_n=1)
    await ClockCycles(dut.clk, pulse_us * 50)
    dut.ui_in.value = make_ui(rc=0, hall=hall, dir_in=dir_in, arm=arm, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 10)


# measure high side duty over 1 pwm period
async def measure_pwm_duty(dut, bit_idx, cycles=2048):
    hi = 0
    for _ in range(cycles):
        await ClockCycles(dut.clk, 1)
        uo = int(dut.uo_out.value)
        assert_no_shoot_through(uo)
        if (uo >> bit_idx) & 1:
            hi += 1
    return hi / cycles


@cocotb.test()
async def test_reset_and_disarm(dut):
    await init_dut(dut)

    #after reset fault_n=0 and rc_lost=1 so any_flt must be high
    uo = int(dut.uo_out.value)
    s = decode_uo(uo)
    assert s["flt"] == 1
    assert s["run"] == 0
    assert (uo & 0x3F) == 0

    #arm=0 with full manual throttle still keeps bridge off
    dut.uio_in.value = 255
    dut.ui_in.value = make_ui(hall=0b101, arm=0, manual=1, fault_n=1)
    await ClockCycles(dut.clk, 5000)

    assert int(dut.uio_oe.value) == 0x00
    uo = int(dut.uo_out.value)
    assert uo == 0x00, f"expected all outputs zero when disarmed, got {uo:#04x}"


@cocotb.test()
async def test_hall_debounce_and_tach(dut):
    await init_dut(dut)

    #telemetry mode so we can watch tach_out on uio_out[0]
    dut.ui_in.value = make_ui(hall=0b101, arm=0, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 70)
    assert int(dut.uio_oe.value) == 0xFF

    tach0 = int(dut.uio_out.value) & 1

    #short 400ns glitch on hall lines must be filtered out
    dut.ui_in.value = make_ui(hall=0b100, arm=0, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 20)
    dut.ui_in.value = make_ui(hall=0b101, arm=0, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 50)

    tach_after_glitch = int(dut.uio_out.value) & 1
    assert tach_after_glitch == tach0, "tach toggled on short hall noise"

    #real hall transition (>1us) should update state and flip tach
    dut.ui_in.value = make_ui(hall=0b100, arm=0, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 70)
    tach1 = int(dut.uio_out.value) & 1
    assert tach1 != tach0, "tach didnt toggle on valid hall edge"


@cocotb.test()
async def test_commutation_deadtime_and_bootstrap_cap(dut):
    await init_dut(dut)
