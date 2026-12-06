# Verification notes

## What runs

| testbench | covers |
|---|---|
| `tb_spi_master` | wire-level decode of all four modes, both bit orders, SCK edge count, CS and clock idle state |
| `tb_spi_loopback` | master against slave, all four modes, both bit orders, multi-byte with CS held |
| `tb_i2c_loopback` | write, read, address NACK, repeated START, clock stretching, arbitration loss and recovery, eight-byte burst |

Every testbench is self-checking: it counts its own errors, prints a summary,
and calls `$fatal` if any check failed. Nothing needs a human to look at a
waveform to decide whether it passed.

All three run unmodified under Icarus Verilog and Vivado xsim.

## Why there are two SPI testbenches

`tb_spi_loopback` connects the master to the slave. That is a good integration
test and a bad correctness test on its own, because both were written by the
same person and can be wrong in the same way — they would agree with each other
perfectly while disagreeing with every real device.

`tb_spi_master` therefore ignores the slave and decodes the master's wire
output against the rule taken from the datasheets: sample on the rising edge
when CPOL equals CPHA, on the falling edge otherwise. It also counts SCK
transitions, requiring exactly 16 per byte, since a master emitting 15 or 17
will still work against a forgiving slave.

## Mutation testing

Eight realistic bugs were injected into the I2C cores, one at a time, and the
suite was required to fail on each:

```
  caught   master ignores clock stretching                3 error(s)
  caught   master ignores arbitration loss                2 error(s)
  caught   master always reports ACK                      1 error(s)
  caught   master always ACKs on read (never NACKs)       1 error(s)
  caught   slave answers to every address                 1 error(s)
  caught   slave transmits shifted by one bit             5 error(s)
  caught   slave detects START without checking SCL      40 error(s)
  caught   slave never detects STOP                       1 error(s)
```

Two survived the first attempt, and both were gaps in the tests:

**Nothing checked that the slave received the final NACK.** The read test
NACKed the last byte but only inspected what the *master* got, so a master that
always ACKed passed. The check now asserts the slave deselected — and does it
*before* the STOP, because a slave that missed the NACK is still driving SDA
for the next byte, which is precisely what makes the STOP impossible to
generate.

**Nothing checked that the slave noticed the STOP.** A slave that never
deselects stays selected and treats the next transfer's address byte as
payload. The test now asserts `addressed` goes low after every STOP.

## Bugs found in the RTL

All four were found by simulation, not by review.

| bug | symptom | root cause |
|---|---|---|
| I2C master waited for stretch release in quarter 1 | every ACK read as NACK once the slave stretched | each quarter's action runs when that quarter *ends*, so SCL is still master-driven throughout q1; the wait belongs to q2 |
| I2C slave encoded the ACK bit as `bit_cnt == 8` | slave never acknowledged anything at all | the counter is also 0 right after a START, making the first falling edge of a transfer indistinguishable from the end of an acknowledge |
| SPI master shifted on the first leading edge with CPHA=1 | whole byte transmitted one bit position out | the first bit is already on MOSI from the load at CS time |
| SPI slave loaded TX only on CS assert | one good byte then zeroes, with CS held | the shift register must reload at the byte boundary, before the current byte finishes clocking out |

The last one is worth dwelling on, because the fix changed the *interface*
rather than the logic. Adding a `tx_load` holding register makes explicit
something the protocol requires: a slave has to be handed byte N+1 partway
through byte N. Real SPI peripherals expose this as a transmit-buffer-empty
interrupt for exactly this reason. The I2C slave has the same property, and the
testbench stages each outgoing byte before the previous one is acknowledged.

## Synthesis

Out-of-context, so no I/O buffers are inserted and the numbers describe the
logic rather than the pin ring of whatever board it lands on.

```
top    : spi_master       slack :  6.445 ns    Fmax : 281.3 MHz   LUTs: 46   FFs: 44
top    : spi_slave        slack :  7.008 ns    Fmax : 334.2 MHz   LUTs: 39   FFs: 45
top    : i2c_master       slack :  5.204 ns    Fmax : 208.5 MHz   LUTs: 88   FFs: 51
top    : i2c_slave        slack :  6.155 ns    Fmax : 260.1 MHz   LUTs: 92   FFs: 59
```

Vivado 2025.2, Zynq-7020, 100 MHz constraint. Fmax comes from the worst setup
slack against the constrained period, so it is a post-synthesis estimate; place
and route will reduce it.

## Not covered

- **Formal properties.** No SVA, no bounded model checking. A formal proof that
  the I2C master never drives SDA while SCL is high would be genuinely stronger
  than any directed test.
- **Constrained random.** Everything is directed. Randomising transfer lengths,
  stretch durations and arbitration collision points would likely find
  something these tests miss.
- **Multi-master arbitration against a real second master.** The test provokes
  arbitration loss with a forced bus pull, not with a second `i2c_master`
  instance competing for real. That would be a better test.
- **I2C bus recovery.** A slave holding SDA low after a reset needs nine manual
  clock pulses to release it; this core has no hardware recovery sequence.
- **Hardware.** Nothing here has run on an FPGA. All four cores synthesise and
  meet timing at 100 MHz on a Zynq-7020; none has been wired to a real device.
