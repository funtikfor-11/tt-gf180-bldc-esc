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

    dut.uio_in.value = 255
    #step thru all 6 cw hall states and verify active legs + deadtime
    cw_seq = [
        (0b101, "ah", "bl"),
        (0b100, "ah", "cl"),
        (0b110, "bh", "cl"),
        (0b010, "bh", "al"),
        (0b011, "ch", "al"),
        (0b001, "ch", "bl"),
    ]

    for hall_code, hi_key, lo_key in cw_seq:
        dut.ui_in.value = make_ui(hall=hall_code, dir_in=0, arm=1, manual=1, fault_n=1)
        #wait 4ms per sector so duty ramps up all the way
        for _ in range(200):
            await ClockCycles(dut.clk, 1000)
            assert_no_shoot_through(int(dut.uo_out.value))

        #sample 1 pwm period to make sure expected FETs actually fire
        saw_hi = 0
        saw_lo = 0
        for _ in range(2048):
            await ClockCycles(dut.clk, 1)
            uo = int(dut.uo_out.value)
            assert_no_shoot_through(uo)
            s = decode_uo(uo)
            assert s["run"] == 1
            assert s["flt"] == 0
            if s[hi_key]:
                saw_hi += 1
            if s[lo_key]:
                saw_lo += 1

        assert saw_hi > 0, f"no high-side pulses on {hi_key} for hall {hall_code:03b}"
        assert saw_lo > 1900, f"low-side {lo_key} not held on for hall {hall_code:03b}"

    #duty is saturated at 255 now, check 240/256 bootstrap cap on phase C
    duty_c = await measure_pwm_duty(dut, bit_idx=4, cycles=4096)
    assert 0.90 <= duty_c <= 0.95, f"bootstrap cap broken, duty={duty_c:.3f}"

    #also check ~1us (50 clks) deadtime gap on phase C falling edge
    prev_ch = (int(dut.uo_out.value) >> 4) & 1
    dt_clks = None
    for _ in range(3000):
        await ClockCycles(dut.clk, 1)
        s = decode_uo(int(dut.uo_out.value))
        assert_no_shoot_through(int(dut.uo_out.value))
        if prev_ch == 1 and s["ch"] == 0:
            dt_clks = 0
        elif dt_clks is not None:
            if s["cl"] == 0:
                dt_clks += 1
            else:
                break
        prev_ch = s["ch"]

    assert dt_clks is not None and 48 <= dt_clks <= 52, f"bad deadtime clks: {dt_clks}"


@cocotb.test()
async def test_kickstart_boost(dut):
    await init_dut(dut)

    #rotor stopped, give small throttle=24 -> kickstart should boost to 96
    dut.uio_in.value = 24
    dut.ui_in.value = make_ui(hall=0b101, dir_in=0, arm=1, manual=1, fault_n=1)

    #4.5ms is enough for fast kickstart ramp up to 96/256
    await ClockCycles(dut.clk, 225000)
    boosted_duty = await measure_pwm_duty(dut, bit_idx=0, cycles=2048)
    assert 0.33 <= boosted_duty <= 0.42, f"kickstart didnt boost duty: {boosted_duty:.3f}"

    #simulate rotor spinning so kickstart disarms and duty settles back to 24
    dut.ui_in.value = make_ui(hall=0b100, dir_in=0, arm=1, manual=1, fault_n=1)
    await ClockCycles(dut.clk, 25000)
    dut.ui_in.value = make_ui(hall=0b110, dir_in=0, arm=1, manual=1, fault_n=1)
    await ClockCycles(dut.clk, 350000)

    settled_duty = await measure_pwm_duty(dut, bit_idx=2, cycles=2048)
    assert 0.06 <= settled_duty <= 0.13, f"duty didnt settle after kickstart: {settled_duty:.3f}"


@cocotb.test()
async def test_auto_timing_advance(dut):
    await init_dut(dut)

    dut.uio_in.value = 160
    cw_seq = [0b101, 0b100, 0b110, 0b010, 0b011, 0b001]

    #spin fast at 300us per hall step (<400us => 15 deg advance = 75us early)
    idx = 0
    for _ in range(48):
        dut.ui_in.value = make_ui(hall=cw_seq[idx], dir_in=0, arm=1, manual=1, fault_n=1)
        await ClockCycles(dut.clk, 15000)
        idx = (idx + 1) % 6

    #enter 101 sector (normal: bl=1, cl=0; advanced to 100: cl=1, bl=0)
    dut.ui_in.value = make_ui(hall=0b101, dir_in=0, arm=1, manual=1, fault_n=1)
    await ClockCycles(dut.clk, 5000)
    s_early = decode_uo(int(dut.uo_out.value))
    assert s_early["bl"] == 1 and s_early["cl"] == 0, "commutated way too early"

    #at 250us into 300us step (>225us threshold) phase C low should already turn on
    await ClockCycles(dut.clk, 7500)
    s_adv = decode_uo(int(dut.uo_out.value))
    assert s_adv["cl"] == 1 and s_adv["bl"] == 0, "auto timing advance didnt trigger"


@cocotb.test()
async def test_active_brake(dut):
    await init_dut(dut)

    #spin motor at moderate speed (500us/step) with throttle=80
    dut.uio_in.value = 80
    cw_seq = [0b101, 0b100, 0b110, 0b010, 0b011, 0b001]
    idx = 0
    for _ in range(16):
        dut.ui_in.value = make_ui(hall=cw_seq[idx], dir_in=0, arm=1, manual=1, fault_n=1)
        await ClockCycles(dut.clk, 25000)
        idx = (idx + 1) % 6

    #cut throttle to 0 while keeping hall pulses going so motor_spinning stays 1
    dut.uio_in.value = 0
    for _ in range(15):
        dut.ui_in.value = make_ui(hall=cw_seq[idx], dir_in=0, arm=1, manual=1, fault_n=1)
        await ClockCycles(dut.clk, 25000)
        idx = (idx + 1) % 6

    #duty reached 0 while spinning -> all 3 low FETs should pulse at 25% brake pwm
    al_hi = 0
    bl_hi = 0
    cl_hi = 0
    for _ in range(2048):
        await ClockCycles(dut.clk, 1)
        uo = int(dut.uo_out.value)
        assert_no_shoot_through(uo)
        s = decode_uo(uo)
        assert s["run"] == 0
        assert s["ah"] == 0 and s["bh"] == 0 and s["ch"] == 0
        al_hi += s["al"]
        bl_hi += s["bl"]
        cl_hi += s["cl"]

    assert 0.20 <= (al_hi / 2048) <= 0.30, f"bad brake pwm duty: {al_hi/2048:.3f}"
    assert al_hi == bl_hi == cl_hi, "all 3 low-side brake phases must match"


@cocotb.test()
async def test_safe_reverse_and_telemetry(dut):
    await init_dut(dut)

    #use rc mode so telemetry bits are visible on uio_out
    await send_rc_pulse(dut, pulse_us=1600, hall=0b101, dir_in=0, arm=1)
    await ClockCycles(dut.clk, 250000)
    await send_rc_pulse(dut, pulse_us=1600, hall=0b101, dir_in=0, arm=1)
    await ClockCycles(dut.clk, 350000)

    telem = int(dut.uio_out.value)
    assert ((telem >> 4) & 1) == 0, "dir_cur should be 0"
    assert ((telem >> 5) & 1) == 0, "dir_pend should be 0"

    #request reverse while spinning > dir_pend goes high until duty=0 + 2ms coast
    dut.ui_in.value = make_ui(rc=0, hall=0b101, dir_in=1, arm=1, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 100)
    telem = int(dut.uio_out.value)
    assert ((telem >> 5) & 1) == 1, "dir_pend didnt assert on reverse request"

    #keep rc alive while ramping down and coasting
    await send_rc_pulse(dut, pulse_us=1600, hall=0b101, dir_in=1, arm=1)
    await ClockCycles(dut.clk, 450000)
    await send_rc_pulse(dut, pulse_us=1600, hall=0b101, dir_in=1, arm=1)
    await ClockCycles(dut.clk, 300000)

    telem = int(dut.uio_out.value)
    assert ((telem >> 4) & 1) == 1, "dir_cur didnt switch to 1 after coast"
    assert ((telem >> 5) & 1) == 0, "dir_pend should clear after direction change"

    #with dir_cur=1 and hall=101, eff_hall=010 (B->A) so al_out must be active
    s = decode_uo(int(dut.uo_out.value))
    assert s["run"] == 1 and s["al"] == 1, "wrong commutation after reverse"


@cocotb.test()
async def test_rc_pwm_and_watchdog(dut):
    await init_dut(dut)

    dut.ui_in.value = make_ui(rc=0, hall=0b101, dir_in=0, arm=1, manual=0, fault_n=1)
    await ClockCycles(dut.clk, 100)

#before any rc frame arrives err_code must be 3 (rc lost)
    err = (int(dut.uio_out.value) >> 1) & 0x7
    assert err == 3 and decode_uo(int(dut.uo_out.value))["flt"] == 1

    #invalid 500us pulse must be ignored
    await send_rc_pulse(dut, pulse_us=500, hall=0b101, dir_in=0, arm=1)
    err = (int(dut.uio_out.value) >> 1) & 0x7
    assert err == 3

    #valid 1560us pulse clears rc fault and starts motor
    await send_rc_pulse(dut, pulse_us=1560, hall=0b101, dir_in=0, arm=1)
    await ClockCycles(dut.clk, 150000)
    err = (int(dut.uio_out.value) >> 1) & 0x7
    assert err == 0
    assert decode_uo(int(dut.uo_out.value))["run"] == 1

    #wait >100ms with no rc pulses so watchdog shuts bridge down
    for _ in range(21):
        await ClockCycles(dut.clk, 250000)

    uo = int(dut.uo_out.value)
    err = (int(dut.uio_out.value) >> 1) & 0x7
    assert err == 3, f"watchdog didnt set err_code=3, got {err}"
    assert decode_uo(uo)["flt"] == 1 and decode_uo(uo)["run"] == 0
    assert (uo & 0x3F) == 0


@cocotb.test()
async def test_faults_and_stall_latch(dut):
    await init_dut(dut)

    dut.uio_in.value = 80
    dut.ui_in.value = make_ui(hall=0b101, dir_in=0, arm=1, manual=1, fault_n=1)
    await ClockCycles(dut.clk, 150000)
    assert decode_uo(int(dut.uo_out.value))["run"] == 1

#external fault_n=0 must kill outputs immediately
    dut.ui_in.value = make_ui(hall=0b101, dir_in=0, arm=1, manual=1, fault_n=0)
    await ClockCycles(dut.clk, 10)
    uo = int(dut.uo_out.value)
    assert decode_uo(uo)["flt"] == 1 and (uo & 0x3F) == 0

    #recover and test invalid hall 000 fault
    dut.ui_in.value = make_ui(hall=0b101, dir_in=0, arm=1, manual=1, fault_n=1)
    await ClockCycles(dut.clk, 150000)
    dut.ui_in.value = make_ui(hall=0b000, dir_in=0, arm=1, manual=1, fault_n=1)
    await ClockCycles(dut.clk, 70)
    uo = int(dut.uo_out.value)
    assert decode_uo(uo)["flt"] == 1 and (uo & 0x3F) == 0

    # check 128ms stall latch  
    dut.ui_in.value = make_ui(hall=0b101, dir_in=0, arm=1, manual=1, fault_n=1)
    await ClockCycles(dut.clk, 70)
    for _ in range(28):
        await ClockCycles(dut.clk, 250000)

    uo = int(dut.uo_out.value)
    assert decode_uo(uo)["flt"] == 1 and decode_uo(uo)["run"] == 0
    assert (uo & 0x3F) == 0

    #zeroing throttle resets stall latch
    dut.uio_in.value = 0
    await ClockCycles(dut.clk, 100)
    dut.uio_in.value = 80
    await ClockCycles(dut.clk, 150000)
    assert decode_uo(int(dut.uo_out.value))["run"] == 1
