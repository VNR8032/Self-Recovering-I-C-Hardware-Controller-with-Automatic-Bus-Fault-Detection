# Self-Recovering I²C Hardware Controller with Automatic Bus Fault Detection

SPI master and slave, I2C master and slave, in Verilog-2001. Four self-checking
testbenches that run unmodified on both Icarus Verilog and Vivado xsim.

```
$ make sim
tb_i2c_loopback:   0 error(s)
tb_spi_loopback:   0 error(s)
tb_spi_master:     0 error(s)
all testbenches passed
```

| core | LUTs | FFs | Fmax |
|---|---:|---:|---:|
| `spi_master` | 46 | 44 | 281 MHz |
| `spi_slave` | 39 | 45 | 334 MHz |
| `i2c_master` | 88 | 51 | 209 MHz |
| `i2c_slave` | 92 | 59 | 260 MHz |

*(out-of-context synthesis, Vivado 2025.2, Zynq-7020, 100 MHz constraint)*

---

## What these actually implement

**SPI** — all four modes, MSB or LSB first, runtime clock divider, software
chip-select hold for multi-byte transactions.

**I2C** — 7-bit addressing, START / repeated START / STOP, per-byte
acknowledge, **clock stretching**, and **arbitration loss detection**. The
slave can be told to stretch on demand, so the master's stretch handling is
exercised rather than assumed.

---

## The open-drain bus is the whole design

Nothing on an I2C bus ever drives a line high. A device either pulls it to
ground or releases it and lets the pull-up decide. The RTL models that
directly:

```
scl_low / sda_low    1 = pull the line to ground, 0 = release it
scl_i   / sda_i      the level actually on the bus, after every device
                     has had its say
```

The testbench models the bus as a wired-AND, which is what it physically is:

```verilog
wire scl = (m_scl_low | s_scl_low | force_scl_low) ? 1'b0 : 1'b1;
wire sda = (m_sda_low | s_sda_low | force_sda_low) ? 1'b0 : 1'b1;
```

Every interesting protocol feature falls out of that one line, because all
three are just "somebody else is pulling this down":

- **Acknowledge** — the receiver pulls SDA low during the ninth bit.
- **Clock stretching** — a slave that needs time holds SCL down *after* the
  master has released it. The master must poll SCL and wait for it to actually
  read high, not release it and count clocks. A master that skips this works
  perfectly against fast devices and fails against slow ones.
- **Arbitration** — if the master releases SDA (transmitting a 1) but reads
  back a 0, another master is driving and has won. The correct response is to
  stop driving immediately rather than transmit into a collision and corrupt
  both transfers.

On an FPGA `*_low` maps onto an `IOBUF` with `I` tied to 0 and `T` driven by
its inverse. Nothing ever assigns a 1 to an I2C line.

## Bugs this design had, and how they were found

Every one of these was caught by a testbench rather than by review.

**The I2C master waited for clock-stretch release in the wrong quarter.** Each
bit is four quarters — set up SDA, release SCL, sample, pull SCL low — and the
stretch check was written against quarter 1. But each quarter's *action* runs
at the moment that quarter ends, so throughout quarter 1 the master is still
pulling SCL low itself and the check can never fire. Quarter 2 is the first
interval in which SCL is released and another device holding it down is
observable, and it has to be observed before quarter 2 samples SDA. The
symptom was every acknowledge reading back as a NACK the instant the slave
started stretching.

**The I2C slave used `bit_cnt == 8` to mean "acknowledge bit".** Tidier than a
separate state, and wrong: the counter is also zero immediately after a START,
so the first falling edge of a new transfer was indistinguishable from the end
of an acknowledge. The slave went straight back to idle on every single
transaction. Giving the acknowledge its own state in each phase
(`S_ADDR_ACK`, `S_RX_ACK`, `S_TX_ACK`) removes the ambiguity entirely.

**The SPI master shifted one edge too early in CPHA=1.** With CPHA=1 the master
drives on the leading edge — but the first bit is already on MOSI from the load
at chip-select time, so shifting on edge 0 advances past it and sends the whole
byte one bit position out. Suppressing that first shift is the entire
difference between mode 1 working and mode 1 producing plausible garbage.

**The SPI slave only loaded its transmit register on chip-select assert.** With
CS held low across a multi-byte transaction, it sent one real byte followed by
zeroes. Fixing it properly meant adding a `tx_load` holding register, because
the shift register has to reload at the *boundary between bytes* — before the
current byte has finished being clocked out. A slave therefore has to be handed
byte N+1 partway through byte N. That is not a quirk of this core; it is why
real SPI peripherals raise a transmit-buffer-empty interrupt rather than a
transfer-complete one.

## Verifying the testbenches, not just the design

A green testbench proves nothing until you know it can go red. Eight realistic
bugs were injected into the I2C cores, one at a time:

| injected bug | caught? |
|---|---|
| master ignores clock stretching | ✅ 3 errors |
| master ignores arbitration loss | ✅ 2 errors |
| master always reports ACK | ✅ 1 error |
| master always ACKs on read, never NACKs | ✅ 1 error |
| slave answers to every address | ✅ 1 error |
| slave transmits shifted by one bit | ✅ 5 errors |
| slave detects START without checking SCL | ✅ 40 errors |
| slave never detects STOP | ✅ 1 error |

**Two initially survived**, and both were gaps in the tests:

- Nothing checked that the slave actually *received* the final NACK. The test
  read three bytes and NACKed the last, but only ever inspected what the master
  got. A master that always ACKed passed happily. The test now asserts the
  slave deselected — checked *before* the STOP, because a slave that missed the
  NACK is still driving SDA, which is exactly what makes the STOP impossible to
  generate in the first place.
- Nothing checked that the slave noticed the STOP. A slave that never
  deselects stays selected and will treat the *next* transfer's address byte as
  payload. The test now asserts `addressed` goes low after every STOP.

## Two independent SPI testbenches, deliberately

`tb_spi_loopback` wires the master to the slave. `tb_spi_master` ignores the
slave entirely and decodes the master's wire output against what the datasheets
say:

```
mode 0  CPOL=0 CPHA=0   sample on the rising edge
mode 1  CPOL=0 CPHA=1   sample on the falling edge
mode 2  CPOL=1 CPHA=0   sample on the falling edge
mode 3  CPOL=1 CPHA=1   sample on the rising edge
```

The reason for both is that a master and a slave written by the same person can
be wrong in the *same* way and still agree perfectly with each other. The
loopback test would pass; a real device on the far end would not. The
protocol-level testbench also counts SCK edges, since a master emitting 15 or
17 edges per byte will still work against a forgiving slave and fail against a
real one.

## Clock domains

The SPI slave and both I2C blocks receive signals driven by other devices,
asynchronous to the local clock. All of them go through two-flop synchronisers
and are then edge-detected. **No incoming SPI SCK or I2C SCL is ever used as a
clock.**

Clocking logic directly off an incoming SCK simulates perfectly and is a
reliable source of hold-time violations and unroutable clock nets on real
silicon. The oversampled approach here needs the local clock comfortably faster
than the bus clock — a factor of four or more — which is the normal situation
for an FPGA talking to a microcontroller.

## Building

```bash
make sim                      # every testbench, Icarus Verilog
make TB=tb_i2c_loopback sim   # just one
make wave TB=tb_i2c_loopback  # same, plus a VCD for GTKWave or Surfer
make xsim                     # every testbench, Vivado xsim
make lint                     # elaborate every top with warnings
make synth                    # out-of-context area and Fmax for all four cores
make synth PART=xc7a35tcpg236-1
```

`make sim` and `make lint` need only `iverilog`. `make xsim` and `make synth`
need a local Vivado install; CI runs the Icarus path, since Vivado cannot run on
a hosted runner.

CI also runs a Verilator lint pass as a third opinion, with `-Wall` and no
warning suppressions anywhere in the sources.

## Layout

```
rtl/     four synthesisable cores, Verilog-2001, `default_nettype none
tb/      four self-checking testbenches, portable across Icarus and xsim
synth/   out-of-context synthesis script and timing constraints
docs/    protocol notes and verification write-up
```
