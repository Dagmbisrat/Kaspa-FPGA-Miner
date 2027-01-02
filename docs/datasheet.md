# kaspa_miner IP datasheet

Open KHeavyHash (Kaspa proof-of-work) mining core in synthesizable
SystemVerilog. MIT licensed.

---

## 1. Summary

| | |
|---|---|
| **Function** | Searches nonces for a Kaspa block header and reports those whose KHeavyHash is at or below a 256-bit target |
| **Top level** | `kaspa_miner`: one core, a register map and a UART host link |
| **Host interface** | 3-wire UART, or a 32-bit register bus if you integrate `work_controller` directly |
| **Clocking** | One clock domain, asynchronous active-high reset |
| **Hash rate** | 1 hash per clock unfolded, or 1 hash every `24/CSHAKE_STAGES + 2` clocks folded |
| **Measured** | At least 6.78 MH/s on an XC7K325T at 55.56 MHz, every found nonce checked against the Python reference |
| **Memory** | No block RAM. The matrix tables use LUT RAM |
| **Not included** | Clock generation, reset synchronization, network or pool software in hardware |

---

## 2. Which module to integrate

| Module | Use it when | Host side |
|---|---|---|
| `kaspa_miner` | You want a complete miner with four pins | UART frames |
| `work_controller` + `core` | You have your own bus (AXI, PCIe, SPI) | 32-bit register bus |
| `core` | You have your own job control | Wide parallel ports |

---

## 3. Parameters

| Parameter | Default | Legal values | Effect |
|---|:---:|---|---|
| `CSHAKE_FOLDED` | 0 | 0, 1 | 1 reuses one register stage in both cSHAKE cores: far smaller, lower hash rate |
| `CSHAKE_STAGES` | 24 | divisors of 24 | Unfolded: pipeline depth. Folded: rounds per pass = this value |
| `MATMUL_STAGES` | 8 | divisors of 64 | Matrix multiply pipeline depth |
| `CLK_FREQ_HZ` | 200,000,000 | your clock | Sets the UART bit timing. Must match `clk` |
| `BAUD_RATE` | 3,000,000 | see note | UART speed |

`FOUND_DEPTH` (default 4, a power of 2) sets the found-FIFO depth. It is a
parameter of `work_controller` and isn't forwarded by `kaspa_miner`.

The UART divides the clock by the whole number
`CLK_FREQ_HZ / (16 * BAUD_RATE)`, rounded down. Pick a pair that divides
evenly or nearly so. The defaults don't: 200 MHz gives 4.17, rounded to 4, so
the link really runs at 3.125 Mbaud, 4% fast. The FPGA board uses 115,200 baud
at 55.56 MHz (30.1, rounded to 30).

---

## 4. Ports

### `kaspa_miner`

| Port | Dir | Width | Description |
|---|:---:|:---:|---|
| `clk` | in | 1 | Clock for the whole design |
| `rst` | in | 1 | Asynchronous reset, active high. Synchronize its release to `clk` |
| `rx` | in | 1 | UART from the host, idle high |
| `tx` | out | 1 | UART to the host, idle high |

### Register bus (`work_controller`)

| Port | Dir | Width | Description |
|---|:---:|:---:|---|
| `addr` | in | 8 | Byte address |
| `wdata` | in | 32 | Write data |
| `we` | in | 1 | Write strobe, one cycle per write |
| `re` | in | 1 | Read strobe, one cycle per read |
| `rdata` | out | 32 | Valid the cycle after `re`, then held until the next read |

There are no wait states. Each cycle with `re` high is a separate read, which
matters at `0x58` because that read removes an entry from the FIFO.

For the `core` ports, see [core.md](core/core.md).

---

## 5. Register map

| Offset | Name | Access | Description |
|:---:|---|:---:|---|
| `0x00` | `CTRL` | W | Bit 0 = START. Bit 1 (STOP) is reserved and does nothing |
| `0x04` | `STATUS` | R | Bit 1 = a find is waiting. Bit 0 (busy) is reserved and reads 0 |
| `0x08`-`0x24` | `PPH[0..7]` | R/W | Pre-pow hash, 256 bits |
| `0x28`-`0x2C` | `TIMESTAMP[0..1]` | R/W | Block timestamp, 64 bits |
| `0x30`-`0x4C` | `TARGET[0..7]` | R/W | Target, 256 bits. A hash passes if `hash <= target` |
| `0x50`-`0x54` | `NONCE_BASE[0..1]` | R/W | First nonce to try, 64 bits |
| `0x58` | `FOUND_NONCE[0]` | R | Low word of the oldest find. **Reading it removes the find from the FIFO.** Reads 0 if empty |
| `0x5C` | `FOUND_NONCE[1]` | R | High word of the find last read at `0x58` |
| `0x60` | `FOUND_WORKID` | R | 8-bit job number of the find last read at `0x58` |
| `0x64` | `FOUND_COUNT` | R | Number of finds waiting |

- Word 0 of each multi-word field holds bits 31:0.
- All registers reset to 0. Unmapped and write-only addresses read 0.
- The hash is compared as a little-endian 256-bit integer, the same way
  kaspad does it.

### Running a job

1. Write `PPH`, `TIMESTAMP`, `TARGET` and `NONCE_BASE` (20 words). Only words
   that changed need rewriting.
2. Write 1 to `CTRL`. The core copies the job at that moment, so the
   registers can be changed for the next job straight away.
3. Poll `FOUND_COUNT`. When it isn't 0, read `0x58`, then `0x5C` and `0x60`.
4. To switch jobs, load the new one and write `CTRL` again. Results from the
   old job that are still in the pipeline are discarded.

The job number goes up by 1 on every START and wraps at 256. It can't be read
directly, only seen in `FOUND_WORKID`, so the host has to count its STARTs.
The first job after reset is number 1.

The core keeps searching upward from `NONCE_BASE` until the next START or a
reset.

---

## 6. UART protocol

8N1, no flow control. Every request and response is 8 bytes and moves one
32-bit register:

| Byte | 0 | 1 | 2 | 3-6 | 7 |
|---|:---:|:---:|:---:|:---:|:---:|
| **Field** | `0xAA` | command | address | data, low byte first | XOR of bytes 1-6 |

| Command | Direction | Meaning |
|:---:|---|---|
| `0x00` | host to miner | Read |
| `0x01` | host to miner | Write |
| `0x80` | miner to host | Read response, with data |
| `0x81` | miner to host | Write acknowledged, echoes the data |
| `0x82` | miner to host | Checksum error, nothing was read or written |

Example, START: `AA 01 00 01 00 00 00 00`, answered by
`AA 81 00 01 00 00 00 80`.

Send one request at a time and wait for its response. There is no timeout
inside a frame: if a byte is lost, the receiver waits for the rest of the
frame, so after a host-side timeout send up to 8 filler bytes that aren't
`0xAA` (for example `0x00`) and discard whatever comes back.

More detail is in [uart_if.md](io/uart_if.md).

---

## 7. Area and timing

### Hash rate

```
hashes per second = clock / N
N = 1                          CSHAKE_FOLDED = 0
N = 24 / CSHAKE_STAGES + 2     CSHAKE_FOLDED = 1
```

Simulated on the RTL, 200 hashes per measurement:

| `CSHAKE_FOLDED` | `CSHAKE_STAGES` | `MATMUL_STAGES` | Clocks per hash | START to first hash, same `PPH` | START to first hash, new `PPH` |
|:---:|:---:|:---:|:---:|:---:|:---:|
| 0 | 24 | 8 | 1 | 61 clocks | 1,477 and 1,481 clocks |
| 1 | 4 | 32 | 8 | 57 clocks | 1,465 and 1,469 clocks |

A new `PPH` takes longer because the 64x64 matrix is generated and loaded
first. The two values are for two different hashes. The time isn't fixed: a
matrix that isn't full rank is thrown away and generated again.

### XC7K325T, placed and routed

Whole board design (`kaspa_miner` plus clocking, LEDs and a diagnostics UART)
on `xc7k325tffg900-1`, Vivado 2026.1:

| Parameters | Clock | LUT | FF | BRAM | Worst setup slack | Hash rate |
|---|:---:|:---:|:---:|:---:|:---:|:---:|
| `CSHAKE_FOLDED=1, CSHAKE_STAGES=4, MATMUL_STAGES=32` | 55.56 MHz | 129,474 (63.5%) | 70,396 (17.3%) | 0 | +0.262 ns | at least 6.78 MH/s measured, 6.94 MH/s from the formula |

Routing congestion limits the clock on this part, so the design needs the
floorplan and the place and route directives in the
[board README](../fpga/boards/k325t_ffg900/README.md).

These numbers are from commit `1e3098f`, built on 2027-01-01. The measured rate
is a lower bound: the nonces covered by 25 finds (140.6 million) divided by the
host's wall-clock time (20.7 s). All 25 finds matched the Python reference.

---

## 8. Verification

| Check | Covers | In CI |
|---|---|:---:|
| Lint (`verilator -Wall`, no unwaived warnings) | Every module | yes |
| Simulation against the Python reference | Keccak, cSHAKE256, `xoshiro256pp`, matrix generator, matrix multiply, `core` | yes |
| Simulation on their own | `work_controller`, `uart_if` | no, run by hand |
| End to end over UART | `kaspa_miner`: load a job, read the finds back | yes |
| Formal proof (SymbiYosys) | `work_controller`: every output matches a model of the register map and found FIFO, for any input sequence | yes |
| Hardware | XC7K325T, found nonces re-hashed with the Python reference | no |

CI simulates `core` and `kaspa_miner` in three configurations: unfolded with
24 stages, folded with 1 and folded with 4, all with `MATMUL_STAGES=8`. The
matrix multiply is also tested alone with 1, 8 and 64 stages.

Not done yet: code coverage, randomized test vectors, and formal proofs for
`core` and `uart_if`.

---

## 9. Known limitations

| Limitation | Effect | What to do |
|---|---|---|
| The found FIFO drops finds when full | Very easy targets lose finds. The ones already queued stay correct | Poll often enough, or raise `FOUND_DEPTH` |
| An all-zero `PPH` never finishes | The matrix generator can't produce a full-rank matrix from a zero seed, and a new START doesn't interrupt it | Don't send it. Reset recovers the core |
| No STOP | The core runs until the next START or reset | Load a target of 0 to stop finds |
| One cSHAKE setting for both cores | Mixed folded and unfolded isn't supported | `CSHAKE_FOLDED` sets both |
| No side-channel or fault protection | The IP is for mining, not for protecting secrets | |

---

## 10. Related documents

- [KHeavyhash.md](KHeavyhash.md): the algorithm
- [kaspa_miner.md](kaspa_miner.md), [work_controller.md](work_controller.md),
  [uart_if.md](io/uart_if.md), [core.md](core/core.md): design notes
- [XC7K325T board](../fpga/boards/k325t_ffg900/README.md): build, pins and programming
- [pool_bridge](../software/pool_bridge/README.md): mining on a pool from a PC
