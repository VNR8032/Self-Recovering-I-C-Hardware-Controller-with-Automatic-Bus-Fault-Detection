# Protocol notes

## SPI: the two bits that define everything

SPI has no standard document. What every datasheet agrees on is a pair of bits:

| | CPOL | CPHA | SCK idles | master drives on | receiver samples on |
|---|---|---|---|---|---|
| mode 0 | 0 | 0 | low | falling | **rising** |
| mode 1 | 0 | 1 | low | rising | **falling** |
| mode 2 | 1 | 0 | high | rising | **falling** |
| mode 3 | 1 | 1 | high | falling | **rising** |

Which collapses to: **sample on the rising edge when CPOL equals CPHA**, on the
falling edge otherwise. `tb_spi_master` encodes exactly that rule, taken from
the datasheets rather than from this project's own slave.

### The CPHA=0 trap

With CPHA=0 the *first* clock edge samples. There is no edge before it on which
to drive. So the first bit must already be on MOSI when chip select asserts,
which means the shift register is loaded at CS time, not on the first edge.

With CPHA=1 the first edge drives instead — but the bit it should drive is the
one already loaded at CS time. Shifting on that first edge advances past it and
sends the whole byte one position out. Both sides of this core suppress the
first shift when CPHA=1.

### Chip select is not decoration

Hardware chip select that drops between bytes cannot frame a register read: the
device needs `[command][address][data...]` as one continuous selection.
`hold_cs` keeps CS asserted across bytes, which is why essentially every real
driver manages CS in software rather than letting the peripheral do it.

There is also setup and hold time to respect. This master spends half an SCK
period after asserting CS before the first edge, and another half after the
last edge before releasing it. A master that starts clocking immediately
violates the device's CS-to-clock timing at high SCK rates.

## I2C: everything follows from open drain

Nothing drives a line high. Every device either pulls it to ground or releases
it; a pull-up resistor decides the result. The bus is a wired-AND.

### START and STOP

Both are defined by SDA *moving while SCL is high* — the one condition that
never occurs during ordinary data transfer, where SDA changes only while SCL is
low.

```
     START                          STOP
  SCL  ‾‾‾‾‾‾\____              SCL  ____/‾‾‾‾‾‾
  SDA  ‾‾\___________           SDA  ______/‾‾‾‾
```

That is also why a slave must never change SDA while SCL is high: doing it by
accident does not corrupt a byte, it fabricates a START or STOP and desynchronises
the entire bus.

A **repeated START** is a START issued without an intervening STOP. It keeps
the bus owned, which is what makes a register read atomic — a STOP in the
middle would release the bus and let another master interleave between the
pointer write and the data read, returning data from the wrong register.

### Acknowledge

Nine clocks per byte. The receiver pulls SDA low during the ninth to
acknowledge, or leaves it released to NACK.

- After an address: a NACK means nothing is at that address. This is how a bus
  scan works, and why the master exposes the ACK bit rather than swallowing it.
- After a byte the master sent: a NACK means the slave will take no more.
- After a byte the master received: the master NACKs to say *stop sending*. A
  master that always ACKs leaves the slave driving SDA for the next byte, and
  the STOP condition then cannot be generated at all — the bus wedges.

### Clock stretching

A slave that needs time holds SCL down after the master releases it. The master
must **read SCL back** and wait for it to actually be high before timing the
rest of the bit.

This is the feature most easily skipped, because a master that ignores it works
against every fast device. It fails only against slow ones — usually an EEPROM
mid-write, or a microcontroller acting as a slave — and it fails as corrupted
data rather than as an obvious error.

The bit timing here is four quarters:

```
  q0   SCL low, SDA set up
  q1   SCL released
  q2   SCL high: wait until it actually reads high, then sample SDA
  q3   SCL pulled low again
```

The wait belongs to q2, not q1. Each quarter's action runs when that quarter
*ends*, so SCL is only released by q1's action — throughout q1 the master is
still pulling it low itself and a stretch test there can never be true.

### Arbitration

Two masters can start at the same time. Both transmit; whichever first tries to
send a 1 while the other sends a 0 loses, because the 0 wins the wired-AND. The
loser sees SDA read back low when it released the line.

The losing master must stop driving immediately. The winner's transfer is
unaffected and continues — no data is lost anywhere on the bus, which is the
elegant part of the scheme and the reason it is worth implementing rather than
assuming a single master.

`i2c_master` reports this as a sticky `arb_lost`, cleared by the next START.

### Bus recovery

Not implemented here, and worth knowing about: a slave reset mid-byte can hold
SDA low forever, waiting for clock pulses it will never get. The peripheral
cannot fix it — it sees a busy bus and refuses to issue START. The cure is to
bit-bang up to nine clock pulses on SCL until the slave releases SDA, then
manufacture a STOP by hand. My
[STM32F4 driver](https://github.com/Muhammad-Sohair/stm32f4-baremetal-drivers) does this at startup; a
hardware equivalent would be a reasonable addition to this core.
