# Design Document: little-soc

> **Pass 1 (high-level design) plus pass 2 (detailed design).** Pass 1 fixes architecture, the SoC memory map, the launch and handshake protocols, the FPGA configuration commitment, and the measurement methodology. Pass 2, in [Detailed design](#detailed-design-pass-2), adds register maps, module port lists, the CPU bus timing contract, multiplier placement, the cycle counter, the aperture and ownership logic, and the GEMM thread mapping.
>
> **Revised 12/15/2026.** The [decisions log](#decisions-log) records the open decisions that were resolved, and the sections below are updated to match. Measured synthesis numbers replace the design-time estimates where they disagree.

---

## Decisions log

| # | Decision | Resolution | Consequence in this document |
| :--- | :--- | :--- | :--- |
| D1 | GPU entry gate | **Accept the passing `tb_gpu` as the gate and defer the golden model.** All 12 LittleGPU testbenches pass, and `tb_gpu` reports 3,648 checks with 0 failures, covering a 4x4 GEMM and relaunch without reset. GEMM correctness is checked against references produced independently of the GPU: the CPU result and the expected matrix from the data generator | [Entry precondition](#entry-precondition) rewritten, golden-model reuse removed from testing |
| D2 | SYNTH_Config | **Keep C2W2_T4 (`2 x 2 x 4`) for all measurements.** The bitstream stays a stretch goal. Report that C2W2_T4 needs 32,713 LUTs against 20,800 and does not fit the XC7A35T, and that C1W2_T4 is the largest measured config that fits | [Measured synthesis results](#measured-synthesis-results) added, FIT_Config added, P10 reworded |
| D3 | AXI4-Lite slave location | **`axil_gpu_ctrl` and `axil_checker` stay in LittleGPU.** AD-7 is reworded | AD-7, component inventory and repository layout updated |
| D4 | Compiler optimization | **`-O2` for both the CPU baseline and the host program** | Methodology rule 3 and the build flow updated |
| D5 | Timeline | **No deadline.** The four-week recruiting plan is replaced by an ordered phase plan in which each phase ends in a presentable state | [Sequencing](#sequencing) replaces the four-week plan |
| D6 | OneDrive | **Simulation builds go to `$env:TEMP` through `-BuildRoot`.** Builds under OneDrive fail with "Could not remove the obj directory" | Build flow in pass 2 |

---

## Entry precondition

**Status: met on 12/15/2026, with the golden model deferred (D1).**

The original precondition required `gpu-golden-model-verification` (`little-GPU/LittleGPU-git/.kiro/specs/gpu-golden-model-verification/requirements.md`) to deliver a GPU verified against a software golden model. Its structural goals have been met by other means. `gpu.sv` elaborates and synthesizes, `tb_gpu` exists, and the regression is countable. A full run on 12/15/2026 with `-BuildRoot` outside OneDrive gave these results:

| Testbench | Result |
| :--- | :--- |
| all 12 LittleGPU testbenches (`tb_alu`, `tb_coalescer`, `tb_core`, `tb_decoder`, `tb_dispatcher`, `tb_fetcher`, `tb_gpu`, `tb_lsu`, `tb_mem_controller`, `tb_memory_scoreboard`, `tb_regs`, `tb_scalar_regs`) | PASS |
| `tb_gpu` | 3,648 passed, 0 failed. Covers multi-block, multi-warp, vector ALU, coalesced memory, loops, 10 random-stress iterations, VecAdd, SAXPY, reduction, 4x4 GEMM, and launch/relaunch without reset |

The golden model and the handshake assertions stay deferred. The reason for the precondition still holds: an unverified GPU gives every `tb_soc` failure two candidate root causes. Accepting `tb_gpu` addresses that concern, and two further checks cover what the golden model would have added:

- every GEMM result is compared element by element against the generator's expected matrix and against the CPU's result, which are independent of the GPU
- measurement #2 runs in a GPU-only harness before `tb_soc` exists, so a GPU bug surfaces before integration

Both tiers of the original gate are therefore considered met:

| Tier | What it unlocks | Evidence |
| :--- | :--- | :--- |
| **Tier 1 — elaboration** | GPU synthesis and utilization sweeps | `gpu.sv` elaborates, and the 9-config sweep in `LittleGPU/.synth/sweep_summary.txt` exists |
| **Tier 2 — functional** | Anything that runs a kernel, inside `tb_gpu` or inside `tb_soc` | `tb_gpu` 3,648 / 0 |

### What stays gated

With both tiers met, only one gate remains: **no speedup number is quoted until the GEMM result matches both references** (methodology rule 1). Measurements #1 and #2 can still be produced before integration exists, so the project keeps a defensible story if integration slips.

---

## Overview

`little-soc` composes two finished-in-isolation projects into one system: **LittleRISC-V** as the host processor and **LittleGPU** as a compute accelerator. The CPU stages data, writes a doorbell, and waits; the GPU executes a kernel across its lanes and raises done; the CPU reads results back.

The deliverable is a defensible speedup number for a 32x32 integer GEMM measured three ways — CPU alone, GPU kernel alone, and the integrated system end to end — plus the analysis of why the third number is smaller than the second.

The interesting engineering is not the accelerator. It is the three places the two designs do not naturally compose:

1. **Control path.** The GPU's launch interface is already slave-shaped (`kernel_config_t`, one-cycle `kernel_start`, `kernel_done`) but the CPU has no bus, only a memory-mapped tristate net. An AXI4-Lite slave bridges them.
2. **Memory.** The CPU has two 16 KB word-wide BRAMs. The GPU wants N-channel instruction and data memories with line-wide transactions and dense per-channel addressing. Reconciling these, and paying the cost of moving matrices across the boundary, is the hardest part of this design and gets the most space below.
3. **Capacity.** At its default parameters the GPU needs about 9x the flip-flops and 40x the LUTs the target FPGA has (measured: 381,174 FF and 833,136 LUT at C4W2_T32). Even the reduced measurement configuration exceeds the part on LUTs. The design commits to a reduced configuration, justifies it with measured numbers, and reports the overflow rather than hiding it.

---

## Architecture decisions

These are settled. Each is recorded with its justification because the justification is the portfolio artifact.

### AD-1: AXI4-Lite for the CPU-to-GPU control path

The doorbell, kernel configuration, and status/done path use a hand-written AXI4-Lite slave.

AXI4-Lite is single-beat, has no bursts, no reordering, and no ID channels, so the state machine is small and the failure modes are few. It is also on nearly every RTL job description, which makes it the highest resume-value-per-risk protocol available for a 2-3 day task. The control path is exactly the right place for it: a handful of 32-bit registers written once per kernel launch, where AXI4-Lite's limitations cost nothing.

### AD-2: the GPU keeps its native protocol on the memory/data path

The data path stays on the GPU's existing tagged split-transaction valid/ready protocol with per-channel interleaving.

Converting a 1024-bit-capable, 8-channel, tagged, out-of-order memory path to full AXI4 means AW/W/B/AR/R channels per channel, ID propagation, burst counters, and response ordering rules — and it would invalidate the 1039 passing checks `tb_mem_controller` already reports. That is a project, not a step. Full AXI4 on the data path is roadmap only.

### AD-3: document the protocol mapping instead of converting

Rather than convert, this design publishes a comparison table mapping the GPU's request/response/tag scheme onto AXI's channels, and states which AXI features were deliberately omitted and why. See [Protocol mapping](#protocol-mapping-gpu-native-versus-axi4).

The claim being built is "I designed a tagged split-transaction memory protocol, here is precisely how it maps onto AXI and here is what I left out and why" — which demonstrates more than "I instantiated Xilinx AXI IP."

### AD-4: hand-write the AXI4-Lite slave, no vendor IP

Verified with a protocol checker built from SystemVerilog assertions. Instantiating vendor IP demonstrates tool usage; writing the slave demonstrates knowing the protocol. The assertions are the part an interviewer will ask about.

### AD-5: no hardware cache coherence

Buffers are software-managed. Ownership of GPU-visible memory transfers to the GPU on the doorbell write and returns on `kernel_done`. **Between those two events the CPU must not read or write GPU-owned memory.**

This is right at this scale: there are no caches anywhere in either design, so there is nothing to keep coherent. Cost of a coherence protocol would be snoop logic, state bits per line, and an entire new class of bug, for zero benefit in a system where exactly one agent touches the buffer at a time by construction.

The assumption is not left as prose. A hardware ownership bit gates the CPU-side apertures, and an assertion fires if the CPU attempts access while the GPU owns the region. Documented assumptions rot; checked assumptions do not.

### AD-6: single clock domain initially

CPU, GPU, and memories share one clock. See [Clocking and reset](#clocking-and-reset-reconciliation) for the reset-convention mismatch, which is a real integration hazard and gets explicit treatment. A future independent GPU clock would require two-flop synchronizers or async FIFOs on every crossing — the doorbell, the done signal, each aperture, and each status read — and is roadmap only.

### AD-7: a new `little-soc` repository that pins both projects as submodules

`LittleRISC-V` and `LittleGPU` remain standalone portfolio items with their own histories, READMEs and test flows. `little-soc` consumes both as git submodules pinned to specific commits. It holds only the SoC glue RTL, the SoC testbenches, and the benchmark software.

The SoC needs some changes inside the two projects, and the rule for those is that **each change lands in its owning repository, is additive, and passes that repository's own regression before `little-soc` moves its submodule pointer.** The complete list:

| Repository | Change | Why it belongs there |
| :--- | :--- | :--- |
| LittleRISC-V | RV32M `mul` (ALUK 10) | a CPU feature, useful standalone |
| LittleRISC-V | MMIO decode narrowed from `mem_addr[15]` to `mem_addr[15:12] == 4'h8` | behavior-preserving for every existing program, which use only `0x8000`-`0x800C` |
| LittleGPU | `axil_gpu_ctrl` and `axil_checker` (already committed) | the slave is the GPU's control interface, is parameterized by the GPU's configuration, and is tested with the GPU's own flow |
| LittleGPU | `busy` output port on `axil_gpu_ctrl` | lets ownership gating reuse the slave's BUSY bit instead of duplicating the launch and completion tracking |
| LittleGPU | `mul` / `s.mul` (ALUK 10) in `alu.sv`, `decoder.sv` and `gpu_assembler.cpp` | a GPU ISA feature |

The original reason still applies. LittleRISC-V's "complete, working on hardware" claim must not depend on SoC state, and a broken integration must not break either portfolio piece. Pinning submodules preserves that guarantee, and requiring each owning repo's regression to pass before a pin moves enforces it.

---

## Architecture

### System block diagram

```mermaid
graph TD
    subgraph HOST["host side - existing LittleRISC-V, unmodified logic"]
        CPU["risc_v CPU<br/>RV32I + M<br/>5-stage, forwarding"]
        IMEM["I_MEM<br/>16 KB dual-port BRAM<br/>0x0000-0x3FFF"]
        DMEM["D_MEM<br/>16 KB dual-port BRAM<br/>0x4000-0x7FFF"]
        MMIO["mmio_controller<br/>LEDs, 7-seg, UART<br/>0x8000-0x8FFF"]
        DBG["debug_controller<br/>+ uart<br/>UART bootloader"]
    end

    subgraph NEW["new integration RTL - little-soc"]
        DEC["soc_addr_decode<br/>one-hot region select<br/>single source of decode truth"]
        AXIL["axil_gpu_ctrl - lives in LittleGPU<br/>hand-written AXI4-Lite slave<br/>doorbell, kernel_config, status"]
        APD["gpu_data_aperture<br/>word to line width adapter<br/>+ channel/row address mapper"]
        API["gpu_instr_aperture<br/>kernel code upload"]
        OWN["ownership + reset bridge<br/>gates apertures, sync-to-async-low reset"]
        CYC["cycle_counter<br/>free-running + snapshots"]
    end

    subgraph GPUSIDE["accelerator side - existing LittleGPU, unmodified logic"]
        GPU["gpu.sv<br/>SYNTH_Config<br/>2 cores x 2 warps x 4 threads"]
        GIMEM["GPU instr memory<br/>4 channels, word-wide<br/>dual-port"]
        GDMEM["GPU data memory<br/>4 channels, line-wide<br/>dual-port"]
    end

    CPU -->|"tristate data bus + addr"| DEC
    DBG -->|"debug port"| DEC
    DEC --> IMEM
    DEC --> DMEM
    DEC --> MMIO
    DEC --> AXIL
    DEC --> APD
    DEC --> API
    DEC --> CYC

    AXIL -->|"kernel_config, kernel_start"| GPU
    GPU -->|"kernel_done"| AXIL
    AXIL <--> OWN
    OWN -.->|"enable"| APD
    OWN -.->|"enable"| API
    OWN -->|"gpu_reset_n"| GPU

    APD -->|"port B"| GDMEM
    API -->|"port B"| GIMEM
    GPU <-->|"native tagged protocol, port A"| GDMEM
    GPU <-->|"native tagged protocol, port A"| GIMEM

    DBG <--> IMEM
```

Solid arrows are data or request paths. Dashed arrows are enables. Everything inside `NEW` is what this feature builds.

---

## Components and Interfaces

Interfaces are named and characterized here. Port signatures are in [Detailed design](#detailed-design-pass-2).

### Component inventory

| Component | Status | Owner | Notes |
| :--- | :--- | :--- | :--- |
| `risc_v` CPU core | exists, working on hardware | LittleRISC-V | gains RV32M `mul` |
| `Memory` (I_MEM, D_MEM) | exists | LittleRISC-V | unchanged |
| `mmio_controller` | exists | LittleRISC-V | decode narrowed from `addr[15]` to `addr[15:12] == 4'h8` |
| `debug_controller`, `uart` | exists | LittleRISC-V | unchanged |
| `io_controller`, clock dividers | exists | LittleRISC-V | unchanged |
| `gpu.sv` and submodules | exists, `tb_gpu` 3,648 / 0 | LittleGPU | gains `mul` ALUK encoding |
| `gpu_assembler.cpp` | exists | LittleGPU | gains `mul` and `s.mul` |
| `axil_gpu_ctrl` | exists, committed, no testbench yet | LittleGPU | AXI4-Lite slave, doorbell, kernel config, status. Gains a `busy` output |
| `axil_checker` | exists, committed | LittleGPU | SVA protocol checker, bound into `tb_axil_gpu_ctrl` and `tb_soc` |
| **`soc_top`** | new | little-soc | top level, replaces `complete_risc_v` as synthesis top |
| **`soc_addr_decode`** | new | little-soc | one-hot region select, single decode authority for new regions and checker for old ones |
| **`axil_bridge`** | new | little-soc | CPU memory-style access to AXI4-Lite master transactions |
| **`gpu_data_aperture`** | new | little-soc | word-to-line adapter and byte-address to channel/row mapper |
| **`gpu_instr_aperture`** | new | little-soc | kernel code upload path |
| ~~`soc_ownership`~~ | dropped in pass 2 | — | ownership is `axil_gpu_ctrl.busy` wired to the aperture gates. Its assertions live in `Assertions/soc_sva.sv` |
| **`soc_reset_bridge`** | new | little-soc | active-high sync reset to active-low async-assert/sync-deassert |
| **`cycle_counter`** | new | little-soc | free-running counter plus snapshot registers |
| **`gpu_mem_bank`** | new | little-soc | per-channel dual-port BRAM wrapper for GPU instruction and data memory |
| **`tb_soc`** | new | little-soc | integration harness, parameterized, with config wrappers |
| **GEMM software** | new | little-soc | C baseline for CPU, assembly kernel for GPU, shared reference data |

### Interface boundaries

Four interfaces cross the CPU-to-GPU boundary. Each is named with its protocol and its direction, which is what determines the verification approach for it.

| Interface | Between | Protocol | Direction | Notes |
| :--- | :--- | :--- | :--- | :--- |
| **CPU memory-style bus** | `risc_v` / `debug_controller` and `soc_addr_decode` | existing address plus tristate data net with one-hot region select | bidirectional | unchanged shape, decode centralized |
| **AXI4-Lite control** | `axil_bridge` master and `axil_gpu_ctrl` slave | AXI4-Lite, single beat, 32-bit | CPU is master | hand-written, assertion-checked (AD-1, AD-4) |
| **GPU launch** | `axil_gpu_ctrl` and `gpu.sv` | existing native contract — `kernel_config_t`, one-cycle `kernel_start`, `kernel_done` | CPU to GPU launch, GPU to CPU completion | already slave-shaped, no change to `gpu.sv` |
| **GPU memory channels** | `gpu.sv` and `gpu_mem_bank` port A | GPU native valid/ready, one response per request, in order per channel. Tags exist only between users and `mem_controller` and do not reach the `gpu.sv` memory ports | bidirectional | unchanged (AD-2), mapping documented (AD-3) |
| **CPU aperture** | `gpu_data_aperture` / `gpu_instr_aperture` and `gpu_mem_bank` port B | word-wide with byte enables, ownership-gated | CPU to GPU memory, plus readback | width adapter, not a new protocol |

---

## Data Models

### `kernel_config_t` — the launch contract

Defined in `common_pkg` and consumed unchanged. This is the payload the AXI4-Lite control window exists to deliver.

| Field | Type | Meaning for the 32x32 GEMM |
| :--- | :--- | :--- |
| `num_blocks` | `data_t` (32-bit) | number of blocks the kernel launches |
| `num_warps_per_block` | `data_t` | warps per block, at most `WARPS_PER_CORE` for one block per core |
| `base_instr_addr` | `instr_mem_addr_t` | byte address of kernel entry in GPU instruction memory |
| `base_data_addr` | `data_mem_addr_t` | byte address of the matrix region in GPU data memory |

The launch contract also requires that these fields stay stable from the cycle `kernel_start` asserts until `kernel_done`, which is property P5.

### GEMM buffer layout in GPU data memory

Row-major `int32`, three contiguous regions relative to `base_data_addr`.

| Buffer | Offset | Size | Written by |
| :--- | :--- | :--- | :--- |
| A | `base_data_addr + 0x0000` | 4,096 B | CPU staging |
| B | `base_data_addr + 0x1000` | 4,096 B | CPU staging |
| C | `base_data_addr + 0x2000` | 4,096 B | GPU kernel |

Total 12,288 B, the same 12,288 B the CPU baseline holds in its own data memory, which is what makes the two runs the identical problem.

### Ownership state

One bit of architectural state, and the entire enforcement mechanism for AD-5.

| `gpu_owns_mem` | Set by | Cleared by | CPU aperture behavior |
| :--- | :--- | :--- | :--- |
| 0 | reset, `kernel_done` | — | reads and writes proceed |
| 1 | doorbell write (`CTRL.START`) | `kernel_done` | writes dropped, reads return poison `0xDEAD_C0DE`, assertion fires |

`gpu_owns_mem` is `axil_gpu_ctrl.busy`, used directly. The two cannot disagree because there is only one register.

### GPU memory address decomposition

Byte addresses inside GPU memory decompose identically in the aperture hardware, in the GPU's `mem_controller`, and in `gen_gemm_data.py`, which writes the per-channel preload files. That shared decomposition is what makes property P2 (path equivalence) hold.

```
byte address = [ row | channel | byte-in-line ]

byte-in-line  bits [$clog2(MEM_LINE_BYTES)-1 : 0]
channel       bits [$clog2(MEM_LINE_BYTES) +: $clog2(NUM_CHANNELS)]
row           remaining upper bits, dense per channel
```

At SYNTH_Config (`MEM_LINE_BYTES=16`, `NUM_DATA_CHANNELS=4`): byte-in-line is bits [3:0], channel is bits [5:4], row is bits above.

### SoC memory map

The existing CPU map is preserved exactly. `memory.sv` decodes instruction memory on `ADDR[15:14] == 2'b00` and data memory on `2'b01`, so every new region has bit 15 set and is invisible to both BRAMs with no change to `memory.sv`.

| Range | Size | Region | Access | Notes |
| :--- | :--- | :--- | :--- | :--- |
| `0x0000_0000` - `0x0000_3FFF` | 16 KB | CPU instruction BRAM | R/W (port B for bootloader and ROM literals) | unchanged |
| `0x0000_4000` - `0x0000_7FFF` | 16 KB | CPU data BRAM | R/W | unchanged |
| `0x0000_8000` - `0x0000_8FFF` | 4 KB | legacy MMIO — LEDs `0x8000`, 7-seg `0x8004`, UART status `0x8008`, UART data `0x800C` | R/W | unchanged behavior, decode narrowed |
| `0x0000_9000` - `0x0000_90FF` | 256 B | **AXI4-Lite GPU control window** — kernel config, doorbell, status, done | R/W | register map in [pass 2](#axi4-lite-register-map) |
| `0x0000_9100` - `0x0000_91FF` | 256 B | **cycle counter window** — free-running count and snapshot registers | R/W | register map in [pass 2](#cycle-counter) |
| `0x0000_A000` - `0x0000_BFFF` | 8 KB | **GPU instruction aperture** — CPU-visible window into GPU instruction memory | W (R for readback checks) | gated by ownership |
| `0x0000_C000` - `0x0000_FFFF` | 16 KB | **GPU data aperture** — CPU-visible window into GPU data memory | R/W | gated by ownership |

The GPU data aperture is 16 KB of CPU-visible address space into a 32 KB GPU data memory. 16 KB covers the 12,288 bytes three 32x32 int32 matrices need with room to spare. Pass 2 dropped the aperture base register, because nothing in scope needs the upper 16 KB.

Only `mmio_controller` changes behavior at all, and only by narrowing: its `in_mmio_range` goes from `mem_addr[15]` to `mem_addr[15:12] == 4'h8`. Narrowing a decode can never make a previously-working access stop working, which is why the existing map survives untouched.

---

## Memory architecture

This is where the two projects genuinely do not compose, so it gets the most design effort.

The CPU sees two flat 16 KB word-wide BRAMs and a 32-bit data bus. The GPU sees N instruction channels (word-wide) and N data channels (line-wide), addressed densely per channel, where a byte address decomposes as `[ row | channel | byte-in-line ]` and the channel index comes from address bits `[$clog2(MEM_LINE_BYTES) +: $clog2(NUM_CHANNELS)]`. There is no arrangement in which the CPU's data BRAM is also the GPU's data memory.

### Decision: one central decode authority, keep the tristate net

The existing design reaches MMIO through a tristate net (`D_Mem_Bus`, `debug_data`) with each potential driver deciding independently whether it is in range. That worked, but the README records that multi-driver contention and address masking were the most painful bugs in the project. Adding four more independent drivers to that net invites the same failure.

`soc_addr_decode` becomes the single authority. It consumes the CPU address (and the debug address, through the existing debug-priority mux) and emits a one-hot region select. Every driver — including `mmio_controller`, whose range check becomes a select input rather than a locally computed condition — drives only under its own select bit. The tristate net stays, so no working RTL is restructured, but exclusivity becomes a property of one module instead of an emergent property of five.

Two assertions make it checkable:

- at most one region select is asserted in any cycle
- during an active CPU read, the tristate data net holds no X or Z

Converting the tristate net to an explicit read-data mux is the right end state and is a roadmap item, but it touches `memory.sv` and `mmio_controller.sv`, both working on hardware, and the assertion pair buys most of the safety for none of the risk.

### Decision: separate physical GPU memory, dual-ported

GPU instruction and data memory are **separate BRAM regions from the CPU's**, and each channel is a **dual-port** bank.

| Port | Client | Width | Notes |
| :--- | :--- | :--- | :--- |
| A | GPU memory controller channel | line-wide (data) or word-wide (instruction) | native tagged protocol, untouched |
| B | CPU aperture | word-wide | width-adapted, ownership-gated |

Alternatives considered:

| Option | Verdict |
| :--- | :--- |
| Single shared memory with cycle-by-cycle arbitration between CPU and GPU | **Rejected.** Puts an arbiter in the GPU's critical memory path, risks the behavior `tb_mem_controller` already verified with 1039 checks, and buys nothing — the ownership model means the two agents never want the memory in the same cycle |
| Extend the CPU's data BRAM and have the GPU address into it | **Rejected.** The GPU needs N independent channels with interleaved addressing; a two-port word-wide BRAM cannot serve four line-wide channels |
| Separate memory, dual-ported | **Chosen** |

The deciding argument is that this is the pattern LittleRISC-V already uses and already debugged: `memory.sv` is dual-port with port A serving the CPU and port B serving the UART debug controller, and the README explicitly notes the assumption that "UART will never write to mem while CPU is running program." The GPU aperture is the same shape with the same temporal-exclusivity assumption — except this time the assumption is enforced by a hardware ownership bit rather than left as a comment. Reusing a pattern the project has already paid the debugging cost for is worth more than architectural novelty here.

Because ownership is temporal, **there is no cycle-level arbiter on port B.** Arbitration is replaced by an ownership handoff:

- `gpu_owns_mem` deasserted: aperture accesses proceed normally, GPU is idle
- `gpu_owns_mem` asserted: aperture writes are dropped, aperture reads return a poison value, and an assertion fires naming the offending address and simulation time

That is the whole enforcement mechanism for AD-5, and it is why AD-5 is safe at this scale.

### Where GPU kernel instructions live and how they arrive

GPU kernel code lives in GPU instruction memory (the `0xA000` aperture), never in CPU instruction memory. Three load paths, in ascending order of ambition:

| Path | When | Status |
| :--- | :--- | :--- |
| `$readmemh` per-channel preload from files written by `gen_gemm_data.py` | simulation, measurement #2 (`tb_gpu_gemm`) | must-have |
| CPU writes the kernel through the `0xA000` aperture, with the kernel binary embedded as a `const` array in the CPU's C program | hardware, and exercised in simulation to prove the path | must-have |
| UART bootloader extended to target the GPU instruction aperture | hardware iteration without recompiling the CPU program | stretch |

The CPU-writes-it path reuses another feature the project already paid for: the README records that giving the CPU access to ROM literals and constant arrays required muxing instruction memory's port B. A `const uint32_t gpu_kernel[]` in `main.c` lands in instruction memory as ROM data, and that mux is what lets the CPU read it back out to forward into the GPU. That is a satisfying reuse of previously hard-won plumbing.

### Where the GEMM matrices live, and what moving them costs

Both A and B start in CPU data memory (they are produced or held by the C program, and the reference result must be computable on the CPU). Both must reach GPU data memory. C is produced in GPU data memory and must reach the CPU to be checked.

The mechanism is the `0xC000` aperture, one 32-bit store per word. The aperture is a width adapter: it presents a word write to a line-wide channel with only the four matching byte enables set. The GPU's channel interface already carries per-byte write enables (`data_mem_we [MEM_LINE_BYTES]`), so a narrow write into a wide line is expressible without touching the channel protocol at all.

**This cost is expected to be a headline finding, so it is quantified at design time and then measured:**

| Transfer | Words | Direction |
| :--- | :--- | :--- |
| stage A | 1,024 | CPU to GPU |
| stage B | 1,024 | CPU to GPU |
| read back C | 1,024 | GPU to CPU |
| **total** | **3,072** | |

A tight unrolled copy loop costs roughly 3-4 CPU instructions per word. The CPU advances on `clk_cpu`, a divide-by-two enable off the 100 MHz input, so a CPU cycle is two SoC clock cycles. Order-of-magnitude estimate: **20,000-30,000 SoC cycles of pure data movement**, entirely serial, entirely on the critical path of the end-to-end number.

Two consequences the design is built to expose:

1. Staging is expected to be a large single-digit-to-low-double-digit percentage of the end-to-end time, and possibly much more. That is Amdahl's law appearing in the user's own design, with a number attached.
2. Staging is O(n²) in matrix dimension while compute is O(n³). At 32x32 the ratio favors compute; at 8x8 staging would dominate outright. Stating that scaling relationship, and ideally demonstrating it with one smaller run, converts a limitation into an analysis.

A DMA engine is the obvious fix and is explicitly roadmap, justified by a measured number rather than a guess.

### BRAM budget

Committed configuration is `NUM_CORES=2, WARPS_PER_CORE=2, THREADS_PER_WARP=4, MEM_LINE_BYTES=16, NUM_DATA_CHANNELS=4, NUM_INSTR_CHANNELS=4` (justified in the next section). A 16-byte line is 128 bits per data channel.

Estimates are in RAMB36-equivalents against 50 available on the XC7A35T, assuming RAMB18 primitives in 512x36 mode. Width dominates: a 128-bit channel needs `ceil(128/36) = 4` RAMB18 regardless of how shallow the memory is, so depth beyond 512 rows is free and depth below it is wasted.

| Region | Geometry | RAMB36-equiv | Notes |
| :--- | :--- | :--- | :--- |
| CPU instruction BRAM | 4,096 x 32 | 4 | measured, existing design uses 8 total |
| CPU data BRAM | 4,096 x 32 | 4 | measured |
| GPU data memory | 4 channels x 512 x 128 | 8 | 32 KB total, 12 KB needed |
| GPU instruction memory | 4 channels x 512 x 32 | 2 | ample for a GEMM kernel |
| **total** | | **~18 of 50 (36%)** | leaves headroom for synthesis surprises |

For contrast, the default GPU configuration (`MEM_LINE_BYTES=128`, 8 data channels, 1024-bit lines) would need `ceil(1024/36) = 29` RAMB18 per channel, 232 RAMB18 across eight channels, **116 RAMB36-equivalents against 50 available.** The default configuration cannot fit on this part for BRAM reasons alone, independently of the flip-flop problem below. Two independent capacity arguments converging on the same conclusion is the strongest form this justification can take.

---

## FPGA capacity and configuration commitment

### The problem

`regs.sv` declares `data_t registers [THREADS_PER_WARP][REGS_PER_THREAD]` and bulk-resets it elementwise inside `always_ff @(posedge clk or negedge reset)`. That forces flip-flop inference for two independent reasons: BRAM cannot be bulk-reset elementwise, and a file that reads `THREADS_PER_WARP` threads in parallel cannot map to a 2-port BRAM at any thread count above 2 regardless of the reset style.

Per-warp flip-flop cost:

```
vector register file   = THREADS_PER_WARP * 32 regs * 32 bits
rs1 / rs2 output regs  = 2 * THREADS_PER_WARP * 32 bits
scalar register file    = 32 regs * 32 bits
```

| THREADS_PER_WARP | FF per warp |
| :--- | :--- |
| 32 | 35,840 |
| 16 | 18,432 |
| 8 | 9,728 |
| 4 | 5,376 |

### Configuration search against 41,600 flip-flops

Register files only. The CPU already consumes 1,910 FF (4.6%), and the GPU's 128-bit datapath, coalescers, response buffers, and memory controllers are all unaccounted for here, so anything above roughly 60% on this table is not actually viable.

| NUM_CORES | WARPS_PER_CORE | THREADS_PER_WARP | Total warps | Lanes | FF (reg files) | % of 41,600 | Verdict |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| 4 | 2 | 32 | 8 | 128 | 286,720 | **689%** | `gpu.sv` default, 6.9x over |
| 1 | 1 | 32 | 1 | 32 | 35,840 | 86% | register file alone eats the device |
| 2 | 1 | 16 | 2 | 32 | 36,864 | 89% | no room for datapath |
| 4 | 1 | 8 | 4 | 32 | 38,912 | 94% | no room for datapath |
| 2 | 1 | 8 | 2 | 16 | 19,456 | 47% | viable |
| **2** | **2** | **4** | **4** | **16** | **21,504** | **52%** | **committed** |
| 4 | 1 | 4 | 4 | 16 | 21,504 | 52% | viable |

### Measured synthesis results

The table above estimated flip-flops only. The existing GPU-only sweep (`LittleGPU/.synth/sweep_summary.txt`, out-of-context synthesis at a 100 MHz target, before multiply existed) shows that **LUTs, not flip-flops, are the binding constraint**. That sweep has no memories, so BRAM = 0, and no multiplier, so DSP = 0.

| Config | Lanes | LUT | % of 20,800 | FF | % of 41,600 | WNS at 100 MHz | Fmax estimate | Fits XC7A35T |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| C1W1_T4 | 4 | 11,905 | 57% | 8,730 | 21% | -1.699 ns | 85.5 MHz | yes |
| **C1W2_T4** | 8 | 16,405 | 79% | 14,660 | 35% | -1.640 ns | 85.9 MHz | **yes, largest that fits** |
| C1W4_T4 | 16 | 25,185 | 121% | 26,410 | 63% | -1.640 ns | 85.9 MHz | no |
| C1W1_T8 | 8 | 25,793 | 124% | 15,740 | 38% | -13.147 ns | 43.2 MHz | no |
| C1W1_T16 | 16 | 56,664 | 272% | 29,743 | 71% | -42.528 ns | 19.0 MHz | no |
| **C2W2_T4** | 16 | 32,713 | **157%** | 28,338 | 68% | -4.781 ns | 67.6 MHz | **no** |
| C2W2_T8 | 32 | 67,256 | 323% | 51,199 | 123% | -13.147 ns | 43.2 MHz | no |
| C4W2_T4 | 32 | 66,140 | 318% | 55,686 | 134% | -8.068 ns | 55.4 MHz | no |
| C4W2_T32 | 256 | 833,136 | 4,005% | 381,174 | 916% | -110.740 ns | 8.3 MHz | no |

Fmax estimate is `1000 / (10 - WNS)` MHz. No configuration meets 100 MHz.

The SoC adds logic on top of the GPU. The CPU alone is 2,148 LUT and 1,910 FF. The glue logic (bridge, apertures, decoder, counter) and the multiplier's LUT overhead are not yet measured. C1W2_T4 plus the CPU is already 18,553 LUT, which is 89% of the part, so even FIT_Config is marginal once glue is added.

**Decision (D2):** measurements use C2W2_T4 because it exercises both inter-core block dispatch and intra-core warp arbitration, and because simulation cycle counts do not depend on whether the design fits. The writeup states plainly that C2W2_T4 does not fit the XC7A35T and that C1W2_T4 is the largest config that does. A bitstream, if attempted, uses FIT_Config at a reduced clock.

### Options considered

| Option | Assessment |
| :--- | :--- |
| **Reduce THREADS_PER_WARP** for the synthesizable configuration. `MEM_LINE_BYTES = THREADS_PER_WARP * 4` keeps a warp access fully coalesced, so the line width and therefore the BRAM cost shrink with it | **Chosen.** Parameter change only, no new RTL, and it fixes flip-flops, BRAM, and DSP simultaneously |
| **Restructure the vector register file into banked BRAM** with multi-cycle or multi-bank reads | Correct long-term answer and the better engineering. Also a significant RTL change to a module with an existing passing testbench, plus new stall logic in `core.sv`. Cannot be justified inside four weeks alongside integration. **Roadmap** |
| **Target a larger FPGA part** | Sidesteps the constraint rather than confronting it, discards the existing Basys 3 flow and constraint files, and costs money. Working within a fixed budget is the more defensible engineering position, and the resource tradeoff analysis it forces is itself the artifact |

### Committed configurations

| Name | Parameters | Purpose |
| :--- | :--- | :--- |
| **SYNTH_Config** (C2W2_T4) | `NUM_CORES=2, WARPS_PER_CORE=2, THREADS_PER_WARP=4, MEM_LINE_BYTES=16, NUM_DATA_CHANNELS=4, NUM_INSTR_CHANNELS=4` | all three headline measurements, plus a post-synthesis utilization report that shows it exceeding the part |
| **FIT_Config** (C1W2_T4) | `NUM_CORES=1, WARPS_PER_CORE=2, THREADS_PER_WARP=4, MEM_LINE_BYTES=16, NUM_DATA_CHANNELS=4, NUM_INSTR_CHANNELS=4` | largest measured config that fits. Full-SoC synthesis report, and the bitstream stretch goal |
| **DEBUG_Config** | the small configuration in the existing LittleGPU unit testbenches | fast regression |
| **PROD_Config** | `gpu.sv` defaults | simulation only, never synthesized |

FIT_Config keeps the memory geometry of SYNTH_Config (four 128-bit data channels and four 32-bit instruction channels), so the apertures, `gpu_mem_bank` and the GEMM data layout are identical in both. `WARPS_PER_CORE` and `THREADS_PER_WARP` also match, so the launch shape (128 blocks of 2 warps) and the kernel binary are identical too. The only difference is that one core runs blocks instead of two, which isolates the effect of core count on measurement #2. See [GEMM thread mapping](#gemm-thread-mapping).

SYNTH_Config is chosen over the equally-sized `2 x 1 x 8` and `4 x 1 x 4` alternatives because with two cores **and** two warps per core it exercises both the block dispatcher (inter-core) and the intra-core warp arbitration for the shared thread ALUs and LSUs. The single-warp-per-core options leave the intra-core arbitration path unsynthesized, which would be a hole in the claim that the synthesized design is the real design. Sixteen lanes is the same total either way.

It also satisfies the verification spec's Requirement 12 constraints (`THREADS_PER_WARP` a power of two and no greater than `DATA_WIDTH`).

### DSP budget

A signed 32x32 multiply keeping the low 32 bits infers roughly 3-4 DSP48E1 slices on Artix-7, against 90 on the XC7A35T. Thread ALUs are shared per core across warps, so the multiplier replicates per core per thread lane, plus one per scalar ALU per warp:

| Consumer | Count | DSP each | Total |
| :--- | :--- | :--- | :--- |
| GPU thread lanes | 2 cores x 4 threads = 8 | ~3 | ~24 |
| GPU scalar ALUs | 2 cores x 2 warps = 4 | ~3 | ~12 |
| CPU multiplier | 1 | ~3 | ~3 |
| **total** | | | **~39 of 90 (43%)** |

At PROD_Config the thread lanes alone would be 4 cores x 32 threads = 128 multipliers, roughly 384 DSP against 90. **A third independent capacity argument for reducing THREADS_PER_WARP**, and the one most specific to adding multiply.

### Bitstream or simulation? Commit

**The deliverable is full simulation of the integrated SoC in XSim producing all three measurements, plus post-synthesis utilization reports for the full SoC at SYNTH_Config and FIT_Config, plus the utilization-versus-THREADS_PER_WARP table with multiply included. A Basys 3 bitstream is a stretch goal and would use FIT_Config at a reduced clock, since no measured config meets 100 MHz.**

The reasoning is where the weeks actually go. Cycle counts are identical in simulation and on hardware, so the entire measurement story — every number this project is built to produce — is fully obtainable without a bitstream. What a bitstream adds is place-and-route, timing closure on a newly-added multiplier and a 128-bit datapath, and physical bring-up debug through a 7-segment display and a UART. That is the least predictable work in the project and it adds nothing to the headline result.

Synthesis without implementation still yields the resource artifact, because utilization comes from the post-synthesis report — which is exactly the report LittleRISC-V's existing utilization table came from. The two tables will be directly comparable, which is the point.

The desired artifact is a utilization-versus-parameter sweep:

The GPU-only rows already exist without multiply (see [Measured synthesis results](#measured-synthesis-results)). The deliverable reruns the same 9 configs with `mul` included so the DSP column is real, and adds two full-SoC rows:

| Row | LUT | FF | BRAM | DSP | WNS | Fits XC7A35T |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| 9 GPU-only configs, rerun with `mul` | TBM | TBM | 0 | TBM | TBM | TBM |
| full SoC at SYNTH_Config | TBM | TBM | TBM | TBM | TBM | expected no (LUT) |
| full SoC at FIT_Config | TBM | TBM | TBM | TBM | TBM | expected marginal |

TBM = to be measured. Rows that fail to fit are as informative as rows that fit.

---

## Kernel launch data flow

```mermaid
graph LR
    A["A, B in CPU data BRAM<br/>0x4000-0x7FFF"] -->|"word stores through<br/>0xC000 aperture"| B["A, B in GPU data memory<br/>scattered across 4 channels"]
    K["kernel binary as const array<br/>in CPU instruction BRAM"] -->|"word stores through<br/>0xA000 aperture"| L["kernel in GPU instruction memory<br/>scattered across 4 channels"]
    B --> M["doorbell write<br/>0x9000 AXI4-Lite"]
    L --> M
    M -->|"one cycle kernel_start<br/>ownership transfers to GPU"| N["GPU executes<br/>16 lanes, 4 warps"]
    N -->|"kernel_done<br/>ownership returns to CPU"| O["C in GPU data memory"]
    O -->|"word loads through<br/>0xC000 aperture"| P["C in CPU data BRAM"]
    P --> Q["compare against CPU reference<br/>correctness gate"]
    Q --> R["report cycle counts"]
```

The aperture performs the same byte-address to `(channel, row, byte-in-line)` mapping that `gen_gemm_data.py` uses, so the CPU-staged image and the `$readmemh`-preloaded image are byte-identical by construction. That equivalence is a property worth asserting, not assuming — see [Correctness properties](#correctness-properties).

---

## Doorbell handshake sequence

```mermaid
sequenceDiagram
    participant SW as CPU software
    participant AXI as axil_gpu_ctrl
    participant OWN as ownership (axil busy)
    participant AP as apertures
    participant GPU as gpu.sv

    SW->>AXI: read STATUS, poll until BUSY clear
    AXI-->>SW: BUSY = 0
    SW->>AXI: write kernel config<br/>num_blocks, warps_per_block,<br/>base_instr_addr, base_data_addr
    Note over AXI: config held stable until done,<br/>required by gpu.sv launch contract

    SW->>AP: stage kernel code through 0xA000
    SW->>AP: stage A and B through 0xC000
    AP-->>SW: writes accepted, CPU owns memory

    SW->>AXI: write CTRL.START - the doorbell
    AXI->>OWN: claim ownership for GPU
    OWN->>AP: disable CPU apertures
    AXI->>GPU: kernel_start, exactly one clock cycle
    AXI->>AXI: set BUSY, clear sticky DONE, zero CYCLES

    Note over GPU: GPU executes, CPU must not touch<br/>GPU-owned memory in this window<br/>violation fires an assertion

    loop CPU polls
        SW->>AXI: read STATUS
        AXI-->>SW: BUSY = 1, DONE = 0
    end

    GPU->>AXI: kernel_done
    AXI->>AXI: latch sticky DONE, clear BUSY
    AXI->>OWN: release ownership to CPU
    OWN->>AP: re-enable CPU apertures

    SW->>AXI: read STATUS
    AXI-->>SW: BUSY = 0, DONE = 1
    SW->>AP: read C back through 0xC000
    AP-->>SW: result words
    SW->>AXI: write CTRL.CLEAR
    AXI->>AXI: clear sticky DONE and ERR
```

### Why DONE is sticky with an explicit clear

`kernel_done` from the GPU dispatcher is a level or pulse the CPU cannot be relied upon to observe. The CPU is executing a polling loop of several instructions at half the SoC clock rate, so it samples STATUS in a small fraction of cycles.

**This is exactly the bug LittleRISC-V already hit and already solved.** Its README records that UART `rx_valid` asserts for one clock cycle while the CPU takes several cycles to run its polling loop, and that the fix was a sticky `rx_data_ready` mailbox bit cleared only on a confirmed read. `axil_gpu_ctrl` uses the same pattern. DONE latches on `kernel_done` and clears only on an explicit `CTRL.CLEAR` write or on the next START.

One detail of the GPU side matters here. After a kernel finishes, the dispatcher holds `kernel_done` high until the next `kernel_start` rearms it, and it drops one cycle after the start pulse. `axil_gpu_ctrl` therefore ignores `kernel_done` during the cycle `kernel_start` is high. The `Relaunch.SecondLaunch_done_drops_after_start` check in `tb_gpu` covers this behavior.

Reapplying a lesson the project already learned the hard way, in a new context, and saying so, is a better story than the original bug.

### Why the one-cycle `kernel_start` pulse is safe

`gpu.sv` samples `kernel_config` on `kernel_start` and requires the pulse to be exactly one cycle. The CPU's store lands on a SoC clock edge, and `axil_gpu_ctrl` runs on the SoC clock, so generating a single-cycle pulse from an AXI4-Lite write-response completion is direct. No pulse stretching or synchronization is needed under AD-6. Under a future separate GPU clock it would need a handshake-based pulse crossing — noted for the roadmap.

---

## Protocol mapping: GPU native versus AXI4

This table is a deliverable, not an appendix. It is the artifact behind AD-3.

| GPU native signal or behavior | AXI4 equivalent | Correspondence |
| :--- | :--- | :--- |
| `req_valid` / `req_ready` with `req_addr`, read | `ARVALID` / `ARREADY` / `ARADDR` | direct |
| `req_valid` / `req_ready` with `req_addr`, `req_data`, `req_we`, write | `AWVALID`/`AWREADY`/`AWADDR` plus `WVALID`/`WREADY`/`WDATA` | GPU fuses address and write data into one request; AXI splits them across two independent channels |
| `req_we` per-byte mask | `WSTRB` | direct |
| `req_tag` | `AWID` / `ARID` | same purpose. GPU tag is unique per user port and sized `$clog2(MAX_OUTSTANDING_PER_CORE)`; AXI ID is master-scoped. Tags travel only between users and `mem_controller`. The per-channel memory ports at the `gpu.sv` boundary carry no tag because each channel returns responses in order |
| `resp_valid` / `resp_ready` / `resp_data` | `RVALID` / `RREADY` / `RDATA` | direct |
| `resp_tag` | `RID` | direct, on the user side of `mem_controller` |
| out-of-order completion keyed by tag | out-of-order completion keyed by ID | same mechanism, same ordering guarantee (same ID must return in order). Reordering happens across channels; each channel is in order |
| line-wide single transfer, `MEM_LINE_BYTES*8` bits | wide single-beat transfer, or a burst on a narrow bus | GPU chose bus width over burst length |
| N channels with middle-bit address interleaving | N AXI interfaces behind an interconnect, or one interface with address striping | GPU performs its own address decode instead of relying on interconnect routing |
| `RESP_BUF_DEPTH` per-user response buffers | outstanding-transaction depth negotiated by ID width and slave buffering | GPU makes the bound explicit and structural |

### AXI features deliberately omitted, and why

| Omitted | Reason |
| :--- | :--- |
| Bursts (`AWLEN`, `ARLEN`, `AWSIZE`, `WLAST`, `RLAST`) | the coalescer already collapses a full warp access into exactly one line transfer, so a burst would carry one beat. Supporting bursts would add a beat counter and a last-beat tracker to every channel for no traffic that needs them |
| Separate write response channel (`BVALID`, `BREADY`, `BRESP`) | every request, write or read, gets exactly one response on the shared `resp_valid` path, so a write completes through the same channel a read does. Writes target BRAM and cannot fail, so the response carries no status. A dedicated B channel would add a second completion path and its buffering per channel |
| `RRESP` error encoding | no faulting memory in the system, so there is no error to encode |
| `AWCACHE`, `AWPROT`, `AWQOS`, `AWREGION` | no caches, no privilege domains, one QoS class, one address region per channel |
| Exclusive access (`AWLOCK`) | the ISA has no atomic instructions |
| Narrow and unaligned transfers | the coalescer delivers sub-line accesses as byte-enabled line transfers, and the ISA expects natural alignment |

The honest summary: **the GPU data path is a tagged split-transaction protocol with the same out-of-order completion model as AXI, trading AXI's burst and error machinery for a wider single-beat bus.** That is a design choice with a stated rationale, which is what the mapping table exists to demonstrate.

---

## MUL on both cores

### Why both, non-negotiably

Neither core can multiply today. LittleRISC-V is RV32I; the GPU's `alu.sv` implements ALUK 0-9 (add, sub, xor, or, and, three shifts, SLT, LUI) with no multiply.

If only the GPU gained a multiplier, the CPU baseline would fall back to libgcc's `__mulsi3` software routine — a shift-and-add loop costing on the order of 100+ cycles per multiply. A 32x32 GEMM performs 32,768 multiplies, so the baseline would be inflated by millions of cycles and the resulting "speedup" would measure the absence of a CPU multiplier rather than the presence of a GPU. The first interviewer to ask "does your CPU have a hardware multiplier?" collapses the entire claim.

### Scope at high level

- **CPU:** enough of RV32M that `-march=rv32im` compiles the GEMM baseline with no libgcc multiply calls. Verified by inspecting the disassembly for `__mulsi3` and `__muldi3` and finding none.
- **GPU:** a new ALUK encoding. ALUK is 4 bits and encodings 10-15 are unused, so no instruction re-encoding is needed. Requires matching support in `alu.sv`, `decoder.sv`, `gpu_assembler.cpp` and the `tb_common_pkg::encode_instr` helper used by `tb_gpu`.
- **DIV is not needed.** GEMM performs no division. Excluding it is a scope decision, not an oversight.
- **Only `mul` is implemented (decided in pass 2).** GEMM on `int32` needs only the low 32 bits of each product. GCC can emit `mulh`/`mulhu` for division by a constant, so the GEMM C code avoids division and modulo, and the build rejects any disassembly containing another M-extension mnemonic. See [Multiplier placement](#multiplier-placement).

The GPU side is cheap because the ALU and decoder already dispatch on a 4-bit ALUK field. Adding an encoding means one case arm in `alu.sv`, one decode condition in `decoder.sv`, and one table entry in each of the two encoders.

### Resource note

Budgeted at roughly 39 of 90 DSP48E1 slices for SYNTH_Config; see [DSP budget](#dsp-budget). A purely combinational 32x32 multiply will not meet timing at 100 MHz. Pass 2 still chooses combinational multipliers in both cores, because no configuration meets 100 MHz even without them, and the cycle-count deliverable does not depend on timing closure. See [Multiplier placement](#multiplier-placement).

---

## Clocking and reset reconciliation

### Clocking

Single clock domain (AD-6), one 100 MHz input. Two enable rates already exist inside LittleRISC-V and are preserved:

| Consumer | Rate |
| :--- | :--- |
| CPU pipeline | advances on `clk_cpu`, a divide-by-two enable, so effectively 50 MHz |
| CPU memories, MMIO controller | full 100 MHz clock |
| GPU, AXI4-Lite slave, apertures, cycle counter | full 100 MHz clock |

These are enable rates within one clock domain, not separate domains, so no synchronizers are required. It does mean **one CPU instruction spans two SoC cycles**, which matters for the cycle-counter design and for reporting: every number must state which clock it counts. Decision: the cycle counter counts SoC clock cycles, and CPU instruction counts are reported separately.

### Reset — a real integration hazard

The two projects disagree on reset in both polarity and synchronicity:

| Project | Convention | Evidence |
| :--- | :--- | :--- |
| LittleRISC-V | **synchronous, active high** | `always_ff @(posedge CLK) begin if (RST) ...` throughout `risc_v.sv`, `mmio_controller.sv`, `debug_controller.sv`, `uart.sv` |
| LittleGPU | **asynchronous assert, active low** | `always_ff @(posedge clk or negedge reset) begin if (!reset) ...` in `regs.sv`, `gpu.sv`, and submodules |

Mismatched reset schemes across an integration boundary is a classic and expensive bug, so it is handled explicitly rather than by hoping the polarities happen to line up.

**Decision:** `soc_top` takes one active-high reset. `soc_reset_bridge` produces `gpu_reset_n` for the GPU: asserted low whenever `RST` is high or during a startup hold window, and **deasserted synchronously** to the SoC clock.

The GPU's internal style is left alone. Async-assert with synchronous deassert is the recommended FPGA reset discipline; the only thing missing is a bridge that guarantees the synchronous deassert, and that bridge is a handful of flip-flops. The alternative — rewriting reset style across twelve GPU source files — would invalidate every existing unit testbench result, including the 1039 checks in `tb_mem_controller`, for no functional gain.

Three specific hazards to guard:

1. **X propagation from a never-asserted reset.** With `negedge reset` sensitivity, if `gpu_reset_n` is never driven low the GPU's registers stay X for the entire simulation and every result is garbage. `tb_soc` must drive `gpu_reset_n` low at time zero, and an assertion must confirm it was asserted for at least the hold window before the first `kernel_start`.
2. **Empty reset branches.** `gpu.sv` contains `if (!reset) begin end` at top level, so `kernel_config_reg` holds X until the first `kernel_start`. The pass-2 review left it unchanged and added an X assertion. See [Reset](#reset).
3. **Reset ordering on the doorbell.** If CPU and GPU leave reset in different cycles, a doorbell issued in that window is lost. The bridge releases the GPU and the AXI slave together, 4 SoC cycles after `rst` falls. That is before the earliest cycle the CPU can issue any store (10 SoC cycles), so the ordering is explicit rather than incidental. Pass 2 corrected this from "hold GPU reset until after CPU reset releases", which was backwards. See [Reset](#reset).

---

## Benchmark methodology

### The problem, and why 32x32

32x32 integer GEMM, `int32` throughout, `C = A * B`.

**The size is capped by the CPU's 16 KB data memory.** Three 64x64 `int32` matrices need 49,152 bytes and do not fit. Three 32x32 `int32` matrices need 12,288 bytes and leave roughly 4 KB for stack and locals. 32x32 is the largest problem that fits, which is the right size to pick — it maximizes the compute-to-communication ratio available to this system.

Both sides run the identical problem: same matrix contents, same dimensions, same element type.

### Three measurements

| # | Name | What it measures | What it includes | What it excludes | Gated on |
| :--- | :--- | :--- | :--- | :--- | :--- |
| 1 | **CPU-only baseline** | 32x32 GEMM in C on LittleRISC-V, `-march=rv32im` | full triple loop, all loads and stores, loop overhead | matrix initialization, result printing | nothing |
| 2 | **GPU kernel-only** | 32x32 GEMM kernel in `tb_gpu_gemm` with matrices preloaded into `gpu_mem_bank` | `kernel_start` to `kernel_done` | all staging, all synchronization | correctness |
| 3 | **Integrated end-to-end** | full sequence in `tb_soc` | staging A and B, config and doorbell writes, GPU execution, poll to DONE, reading C back | kernel upload (reported separately), reference computation, correctness check | correctness |

**The headline is #1 versus #3.** It is the only comparison that includes the data movement and synchronization a real accelerator user pays for, and a standalone kernel number hides that cost entirely. #2 is reported alongside.

**The gap between #2 and #3 is the most interesting result**, and the design plans to attribute it rather than merely report it. The `cycle_counter` peripheral provides snapshot registers so the end-to-end interval can be decomposed into staging in, doorbell-to-done, and readback. Expected attribution: host staging over a word-wide bus dominates, doorbell and polling latency is small but non-zero and quantifiable.

The GPU is also expected to land well under its nominal 16x lane count, because it is memory-bound: sixteen lanes share four data channels, and the coalescer collapses only four consecutive words per line at `THREADS_PER_WARP=4`. **Explaining why the GPU underperforms its lane count is the analysis**, and it is a better answer than a large unexplained number.

Design-time order-of-magnitude expectations, recorded so the measured results can be checked against them rather than accepted uncritically:

| Quantity | Expectation | Basis |
| :--- | :--- | :--- |
| #1 CPU baseline | ~10⁵ to 10⁶ SoC cycles | 32,768 MACs, ~6 instructions per inner iteration, ~1 IPC, 2 SoC cycles per CPU cycle |
| #2 GPU kernel | ~10⁴ SoC cycles | 2,048 MAC-steps across 16 lanes, memory-bound |
| #3 minus #2 | ~2-3 x 10⁴ SoC cycles | 3,072 aperture word transfers, ~3-4 CPU instructions each |
| headline speedup | single digits | staging is a substantial fraction of #3 |

If the measured numbers depart significantly from these, that is a finding to investigate, not a number to publish.

### Methodology rules

1. **Correctness gates timing.** No cycle count is quoted for any configuration until the GEMM result has been compared element by element against a reference and matched. A fast wrong answer is not a result.
2. **Identical inputs.** The same matrix data feeds all three measurements: same generator, same seed, same values. One seeded script, `Sw/gen_gemm_data.py`, emits every form of it: `gemm_data.h` for the C programs, per-channel `.mem` preload files for the GPU-only run, and an expected-C hex file for the testbenches. The generated files are checked in and are not regenerated per run.
3. **Identical compiler configuration.** Both the baseline and the host program use the same toolchain (`riscv64-unknown-elf-gcc` 13.2.0 in WSL Ubuntu) and the same flags: `-march=rv32im -mabi=ilp32 -O2 -nostdlib -ffreestanding -fno-tree-loop-distribute-patterns -T link.ld`. `-O2` (D4) keeps the baseline from being inflated by `-O0` spills, which would flatter the GPU. `-fno-tree-loop-distribute-patterns` stops GCC from turning zeroing or copy loops into `memset`/`memcpy` calls, which `-nostdlib` cannot link. Any flag difference is stated in the report.
4. **One clock.** All cycle counts are SoC clock cycles. CPU instruction counts are reported as a separate figure, never mixed in.
5. **State what each number includes.** The table above is published with the results, not summarized away.

---

## Error Handling

The system has no exception mechanism and no fault reporting path to software beyond status bits, so every error class below resolves to one of three outcomes: a status bit the CPU can poll, an assertion failure in simulation, or a deliberately poisoned value that makes the error visible in results rather than silent.

| Error | Condition | Response | Recovery |
| :--- | :--- | :--- | :--- |
| **Kernel timeout** | `kernel_done` not asserted within a configured cycle budget after `kernel_start` | `tb_soc` records a timeout failure and dumps per-warp state, per-channel pending state, and ownership state. In hardware, a TIMEOUT status bit latches | reset the GPU through the reset bridge; ownership returns to the CPU. No partial-result recovery is attempted |
| **Ownership violation** | CPU aperture access while `gpu_owns_mem` asserted | write dropped, read returns a poison value, assertion fires naming address and simulation time | none needed; the access never reached memory. This is the AD-5 enforcement path |
| **Unmapped address** | CPU access to an address no region select claims | no driver asserts, read returns the poison value, assertion fires on the X or Z check | software bug, caught in simulation |
| **Multiple region select** | decode bug asserts two selects | exclusivity assertion fires immediately | design bug; the assertion exists so it is never debugged from a waveform |
| **AXI4-Lite protocol violation** | handshake stability, `VALID` withdrawal, or X on control signals | protocol assertion fires naming the channel, signal, and time | design bug in `axil_gpu_ctrl` or `axil_bridge` |
| **Doorbell or config write during BUSY** | `CTRL.START`, or a write to NUM_BLOCKS, NUM_WARPS, BASE_INSTR or BASE_DATA, while a kernel is in flight | `SLVERR` on `BRESP`, no second `kernel_start` pulse, config unchanged, sticky `STATUS.ERR` set. The CPU has no bus-error path, so `axil_bridge` counts `SLVERR` responses for the testbench and software reads `STATUS.ERR` | software must poll BUSY clear first; the hardware refuses rather than corrupting the launch. `CTRL.CLEAR` clears ERR |
| **Unmapped AXI offset** | read or write to an offset with no register | `SLVERR`, reads return 0, writes set ERR | software bug |
| **Missed DONE** | CPU polling loop does not sample the cycle `kernel_done` asserts | cannot occur — DONE is sticky and clears only on explicit write (P6) | the failure mode is designed out, mirroring the UART `rx_data_ready` mailbox fix |
| **GPU reset never asserted** | `gpu_reset_n` left high, GPU registers stay X through `negedge reset` sensitivity | assertion confirms reset was held for the full hold window before the first `kernel_start` | testbench bug, caught before any result is produced |
| **Unaligned GPU access** | kernel issues a load or store not aligned to its access size | not detected in hardware. The GEMM kernel issues only word-aligned `lw`/`sw`, and the result comparison catches any corruption | deferred with the golden model (D1) |
| **GPU memory access out of bank range** | port A or port B row index exceeds the bank depth (512 rows) | `gpu_mem_bank` assertion fires naming the channel, row and time | kernel or aperture bug |
| **Unimplemented M-extension op on the CPU** | `mulh`, `mulhsu`, `mulhu`, `div`, `divu`, `rem` or `remu` reaches decode | sim-only `$error` in `risc_v.sv` decode, because the existing funct3 decode would otherwise silently execute it as a shift, compare or logic op | the build step also rejects any disassembly containing these mnemonics |
| **GEMM result mismatch** | GPU result differs from CPU reference | element-by-element comparison reports the first differing index with expected and actual values, and **no cycle count is reported** | methodology rule 1: correctness gates timing |

---

## Testing Strategy

Following the style established across both existing projects: one parameterized harness plus thin configuration wrappers, a shared driver task layer, `tb_common_pkg`-style check counters, and a printed summary of `ALL TESTS PASSED` or `<N> TESTS FAILED` so the result is countable and citable.

| Testbench | Lives in | Scope |
| :--- | :--- | :--- |
| `tb_axil_gpu_ctrl` | LittleGPU `Testbenches/` | AXI4-Lite slave standalone with `axil_checker` bound. Register read/write, byte strobes, `SLVERR` cases, doorbell pulse width, sticky DONE and ERR, CYCLES, `busy`, AW-before-W and W-before-AW ordering, back-to-back transactions, B and R backpressure |
| `tb_alu`, `tb_decoder`, `tb_gpu` (extended) | LittleGPU `Testbenches/` | `mul` and `s.mul`, including signed, overflow and zero operands, plus one small kernel that uses `mul` |
| `tb_cpu_mul` | LittleRISC-V `Testbenches/` | CPU `mul` against a reference across corner operands, run through the full pipeline including forwarding into and out of `mul` |
| `tb_cpu_gemm` | little-soc `Testbenches/` | runs `gemm_cpu` on the standalone `complete_risc_v`, checks C against the expected file, and reports **measurement #1** from marker writes |
| `tb_soc_mem` | little-soc `Testbenches/` | decoder exclusivity, aperture width adaptation, address-mapping round trip (P1), aperture staging versus `$readmemh` preload (P2), ownership gating (P4), bus timing contract |
| `tb_gpu_gemm` | little-soc `Testbenches/` | `gpu.sv` at SYNTH_Config (and FIT_Config) with the real `gpu_mem_bank` channels, matrices preloaded by `$readmemh`, launch driven directly. Checks C and reports **measurement #2** |
| `tb_soc` | little-soc `Testbenches/` | full integration with `axil_checker` bound. Trivial kernel first, then `gemm_cpu` on the SoC (cross-check of #1), then `gemm_host` (**measurement #3** and gap attribution) |

`tb_gpu_gemm` uses `gpu_mem_bank` instead of the testbench `memory_model_stall`, so measurements #2 and #3 see identical memory timing. Random memory latency stays in `tb_gpu`, where it belongs as stress.

### Assertion classes

- **AXI4-Lite protocol.** Handshake stability (address and data held while `VALID` and not `READY`), `VALID` not withdrawn before `READY`, exactly one transfer per handshake, `VALID` low during reset, no X or Z on control signals out of reset. This is the protocol checker AD-4 promises in place of vendor IP.
- **Memory ownership.** No CPU aperture access while `gpu_owns_mem` is asserted. This is the mechanical enforcement of AD-5.
- **Decode exclusivity.** At most one region select asserted; no X or Z on the CPU read data net during an active read. This is the guard against reintroducing the multi-driver class of bug.
- **Reset discipline.** GPU reset asserted for the full hold window before the first `kernel_start`.

### Reuse

`tb_common_pkg` from LittleGPU (check counters, `compare_*`, `encode_instr`, clock generation, summary printing) is reused directly. The golden model and the Kernel_Image_Builder, Address_Mapper and State_Comparator components are deferred (D1). Their roles are filled as follows:

| Deferred component | Replacement |
| :--- | :--- |
| Kernel_Image_Builder | `gpu_assembler.cpp` produces the kernel binary. `gen_gemm_data.py` splits it into per-channel instruction `.mem` files and emits the `const` array for `gemm_host.c` |
| Address_Mapper | one mapping function in `gen_gemm_data.py`, mirrored in the apertures. P1 and P2 check that the two agree |
| State_Comparator / golden model | element-by-element comparison of C against the generator's expected file and against the CPU's result |

`tb_soc` differs from `tb_gpu_gemm` in that memory arrives through the CPU apertures rather than `$readmemh`, and the launch arrives through AXI4-Lite rather than direct signal drive. Everything downstream of that is shared.

### Flow

Vivado XSim 2025.2 (`C:\AMDDesignTools\2025.2\Vivado\bin`) on Windows. `little-soc/run_tests.ps1` follows the LittleGPU pattern: per-test build directories, a per-test source map, optional parallel execution, and pass/fail taken from each log's summary line. Its `-BuildRoot` defaults to `$env:TEMP\little_soc_sim`, outside OneDrive (D6). PowerShell script execution is disabled by system policy, so scripts run as `powershell -NoProfile -ExecutionPolicy Bypass -File .\run_tests.ps1`. Compile order: `common.sv`, then `tb_common.sv`, then design sources, then testbenches.

Software builds run in WSL Ubuntu (`riscv64-unknown-elf-gcc` 13.2.0, `make`, `python3`) through `Sw/makefile`. The makefile emits `.elf`, `.bin`, `.dump` and the `.mem` image, and fails if the `.dump` contains `__mulsi3`, `__muldi3`, `memset`, `memcpy`, or any M-extension mnemonic other than `mul`.

---

## Correctness properties

High-level properties this design must satisfy. These become the basis for the derived requirements document and for the property-based tests.

| # | Property |
| :--- | :--- |
| P1 | For all byte addresses in the GPU memory windows, the aperture's byte-address to `(channel, row, byte-in-line)` mapping is injective |
| P2 | For all GEMM input images, staging through the CPU aperture and preloading the same image with `$readmemh` produce byte-identical GPU memory contents (path equivalence) |
| P3 | For all kernel launches, at most one region select is asserted in any cycle |
| P4 | For all cycles in which `gpu_owns_mem` is asserted, no CPU aperture access modifies GPU memory |
| P5 | `kernel_start` is asserted for exactly one clock cycle per doorbell write, and `kernel_config` is stable from that cycle until `kernel_done` |
| P6 | Once latched, sticky DONE remains asserted until an explicit clear, regardless of how many cycles elapse or how many STATUS reads occur |
| P7 | For all AXI4-Lite transactions, the handshake rules in the assertion class above hold |
| P8 | For all 32x32 GEMM runs, the GPU result equals the CPU reference result element by element |
| P9 | Measurement #3 is greater than or equal to measurement #2 for the same problem (staging and synchronization cannot be negative) |
| P10 | Post-synthesis utilization of the full SoC at FIT_Config fits within XC7A35T resources, and the report states SYNTH_Config's overflow by resource. P10 was reworded by D2, because the measured sweep already shows SYNTH_Config exceeding LUTs |
| P11 | Measurement #1 is identical, cycle for cycle, whether `gemm_cpu` runs on the standalone `complete_risc_v` or on `soc_top` with the GPU idle. The new regions must not change CPU timing |
| P12 | For every CPU access to a new region, read data is valid on `D_Mem_Bus` at the sampling edge and a write takes effect exactly once (the [CPU bus timing contract](#cpu-bus-timing-contract)) |
| P13 | No GPU port A request is valid in any cycle in which `gpu_owns_mem` is deasserted, so ownership is never returned while the GPU still has memory traffic in flight |
| P14 | The CYCLES register read in `tb_soc` equals measurement #2 from `tb_gpu_gemm` exactly, for the same config and inputs |

---

## Repository layout

A new standalone `little-soc` git repository pins both projects as submodules (AD-7). The submodule URLs are `https://github.com/JimmyL76/LittleRISC-V.git` and `https://github.com/JimmyL76/LittleGPU.git`. Because `little-soc` lives under OneDrive, the repository holds sources only, and every build output goes to `$env:TEMP`.

```text
little-soc/
├── Src/                        # soc glue rtl only
│   ├── soc_top.sv
│   ├── soc_addr_decode.sv
│   ├── axil_bridge.sv
│   ├── gpu_data_aperture.sv
│   ├── gpu_instr_aperture.sv
│   ├── gpu_mem_bank.sv
│   ├── soc_reset_bridge.sv
│   ├── cycle_counter.sv
│   └── InitMem/                # generated per-channel preload and expected-result files
├── Testbenches/
│   ├── tb_soc.sv
│   ├── tb_soc_mem.sv
│   ├── tb_gpu_gemm.sv
│   ├── tb_cpu_gemm.sv
│   └── tb_soc_common.sv        # cpu-bus driver tasks, marker capture, result comparison
├── Assertions/
│   └── soc_sva.sv              # decode exclusivity, ownership, bus contract, reset discipline
├── Sw/
│   ├── makefile                # wsl build, disassembly checks
│   ├── link.ld                 # adds .rodata to rom
│   ├── start.s
│   ├── gen_gemm_data.py        # seeded generator, single source of matrix data
│   ├── gemm_data.h             # generated
│   ├── gemm_cpu.c              # measurement 1 baseline
│   ├── gemm_host.c             # measurement 3 host program
│   └── gemm_kernel.asm         # gpu kernel source for gpu_assembler
├── Synth/                      # synthesis scripts, outputs go to $env:TEMP
├── LittleRISC-V/               # submodule
├── LittleGPU/                  # submodule, provides axil_gpu_ctrl and axil_checker
├── run_tests.ps1
└── README.md
```

`soc_ownership.sv` from pass 1 is not a separate module. Ownership is `axil_gpu_ctrl.busy` wired directly to the aperture gates, and the ownership assertions live in `Assertions/soc_sva.sv`.

---

## Conventions

### RTL comment rules

Design files under `Src/` follow the existing strict convention. **All three rules must hold simultaneously** or the comment is non-conforming:

1. lowercase only
2. no standalone `a` or `the`
3. no period or semicolon characters

Terse. Testbenches allow ordinary prose.

| Verdict | Comment |
| :--- | :--- |
| conforming | `one cycle start pulse to gpu dispatcher` |
| conforming | `gated when gpu owns memory region` |
| non-conforming | `A one-cycle start pulse to the GPU dispatcher.` — capital, `A`, `the`, period |
| non-conforming | `drive one cycle pulse; gpu samples config` — semicolon |

New SoC RTL follows the same rules.

### Naming

`soc_` prefix for SoC infrastructure, `axil_` for AXI4-Lite components, `gpu_` for GPU-facing adapters. Existing module names are untouched.

---

## Sequencing

No deadline is set (D5). The original four-week plan was tied to a recruiting window that has passed. Work is still ordered so that stopping after any phase leaves a coherent, presentable story. Estimates are effort, not dates.

| Phase | Work | Effort | Story if it stops here |
| :--- | :--- | :--- | :--- |
| **0 — cleanup** | GPU regression outside OneDrive, AXI files and dispatcher fix committed, CPU `main` pulled, `HANDOFF.md` rewritten, unconnected-port warnings removed. **Done 12/15/2026**, except dropping the two README-only stashes, deleting three merged branches, and pushing LittleGPU `main`, all of which wait on owner approval | ~1 day | — |
| **1 — spec and scaffold** | this document, `requirements.md`, `tasks.md`, `little-soc` repo with submodules and `run_tests.ps1`, `gen_gemm_data.py` | 1-2 days | — |
| **2A — CPU** | RV32M `mul` and `tb_cpu_mul`, MMIO decode narrowed, `Sw/` build, `gemm_cpu.c`, `tb_cpu_gemm`, **measurement #1** | ~1 week | "I extended my RV32I core with a hardware multiplier and characterized a GEMM baseline on it" |
| **2B — GPU** | `mul` / `s.mul` in ALU, decoder, assembler and `encode_instr`, unit tests extended, `busy` port, `tb_axil_gpu_ctrl`, `gemm_kernel.asm`, `gpu_mem_bank`, `tb_gpu_gemm`, **measurement #2** | ~1 week | "I designed and verified a hand-written AXI4-Lite slave with a protocol checker, and ran a 32x32 GEMM on my SIMT GPU" |
| **2C — SoC glue** | `soc_reset_bridge`, `soc_addr_decode`, `axil_bridge`, both apertures, `cycle_counter`, `soc_sva`, `tb_soc_mem` | 1-1.5 weeks | "I built and verified the memory map, apertures and ownership gating for a CPU-GPU SoC" |
| **3 — integration** | `soc_top`, `tb_soc` on a trivial kernel, then `gemm_host.c`, **measurement #3**, gap attribution, P11 cross-check. Fallback to 16x16 or 8x8 if 32x32 stalls | 1-1.5 weeks | "I integrated a RISC-V host and a SIMT accelerator over AXI4-Lite and attributed the gap between kernel and end-to-end speedup" |
| **4 — synthesis and writeup** | sweep rerun with `mul`, full-SoC synthesis at SYNTH_Config and FIT_Config, protocol mapping table, results tables, README | ~1 week | full story with a defensible speedup number and an Amdahl analysis |

Tracks 2A, 2B and 2C are independent and can run in any order or interleaved. Phase 3 needs all three.

`main` stays presentable throughout in all three repositories. Each phase ends on a mergeable state and nothing is stranded on a branch. This is a stated rule because the project has already been bitten by it once.

### Must-have versus stretch

| Must-have |
| :--- |
| Measurement #1 — CPU baseline with hardware multiply |
| Measurement #2 — GPU kernel-only |
| Measurement #3 — integrated end to end. **Fallback:** if 32x32 hits a debug wall, a 16x16 or 8x8 run with the size limitation and its scaling implication stated explicitly |
| Hand-written AXI4-Lite slave with passing protocol assertions |
| SoC memory map, and the protocol mapping table with omitted-features justification |
| Utilization sweep rerun with `mul`, plus full-SoC post-synthesis reports for SYNTH_Config and FIT_Config |
| `tb_soc` reporting countable checks in the established format |
| Attribution of the #2-to-#3 gap |

| Stretch |
| :--- |
| Basys 3 bitstream with timing closure |
| UART bootloader extended to load GPU kernels |
| PROD_Config simulation of the integrated SoC |
| A second matrix size to demonstrate the O(n²) staging versus O(n³) compute scaling empirically |

---

## Detailed design (pass 2)

Each item pass 1 deferred is resolved below. The facts about existing RTL come from reading `risc_v.sv`, `memory.sv`, `mmio_controller.sv`, `complete_risc_v.sv`, `gpu.sv`, `alu.sv`, `decoder.sv`, `regs.sv` and `axil_gpu_ctrl.sv` as of 12/15/2026.

### CPU bus timing contract

This constraint was missing from pass 1, and it shapes every new module. **The CPU has no memory wait state.** `risc_v.sv` stalls only for load-use hazards. A load in the memory stage gets exactly one CPU cycle, which is two SoC cycles, and then the pipeline advances whether or not data arrived.

`clk_cpu` is the `fpga_clk_div #(.DIV(2))` enable, high every other SoC cycle. All pipeline registers update on a SoC edge where `clk_cpu` is high. Each CPU cycle therefore has two phases:

| Phase | `clk_cpu` | What happens |
| :--- | :--- | :--- |
| **P0** | 0 | memory-stage registers hold the new access. `D_ADDR`, `D_WE`, `D_CS` and store data on `D_Mem_Bus` are valid from the start of the cycle |
| **P1** | 1 | same access still presented. The CPU samples `D_Mem_Bus` into `writeback.data` at the edge that ends P1 |

The existing BRAM fits this pattern: it registers `data_out` at the edge ending P0, so data is on the bus during P1. Every new region must meet the same contract:

1. **Reads:** a region drives `D_Mem_Bus` only while `D_CS && D_WE == 0 && sel_region`, and the value is correct by the edge ending P1.
2. **Writes:** a region commits a store exactly once, at the edge ending P0. `D_WE` carries byte enables, and store data is already lane-shifted by `risc_v.sv`.
3. **Gating on `D_CS`:** `D_ADDR` is `memory.alu` for every instruction, including non-memory ones. A region that decoded on address alone would see spurious accesses. `mmio_controller` does decode on address alone today, which is harmless only because it has no read side effects other than the UART status clear. New regions always gate on `D_CS`.
4. **Phase signal:** `cpu_p0 = !clk_cpu`, which is valid only for `DIV = 2`. `soc_top` checks `DIV == 2` at elaboration.
5. **GO must be high.** With `GO = 0` (single-step mode) the memory stage holds one access for many CPU cycles and P0 repeats. All SoC testbenches run with `GO = 1`. Single-stepping through GPU launches is a known limitation.

P12 checks this contract with assertions in `soc_sva.sv`.

### Address decode

`soc_addr_decode` is combinational: `addr[31:0]` and `cs` in, a one-hot `soc_sel_t` out.

| Field | Condition (`addr[31:16] == 0` required for all except `unmapped`) | Driver of `D_Mem_Bus` on read |
| :--- | :--- | :--- |
| `imem_ro` | `addr[15:14] == 2'b00` | D_MEM's existing debug-port path from I_MEM port B (ROM literals) |
| `dmem` | `addr[15:14] == 2'b01` | D_MEM |
| `mmio` | `addr[15:12] == 4'h8` | `mmio_controller` |
| `axil` | `addr[15:8] == 8'h90` | `axil_bridge` |
| `cyc` | `addr[15:8] == 8'h91` | `cycle_counter` |
| `iap` | `addr[15:13] == 3'b101` | `gpu_instr_aperture` |
| `dap` | `addr[15:14] == 2'b11` | `gpu_data_aperture` |
| `unmapped` | anything else, including `0x9200`-`0x9FFF` and any address with `addr[31:16] != 0` | `soc_top` drives `0xDEAD_C0DE` and an assertion fires |

`memory.sv` and `mmio_controller.sv` keep their own range checks. The decoder does not replace them. It emits the select for the new regions and acts as the checker for the old ones: an assertion confirms that the old modules' internal range conditions agree with `sel.dmem`, `sel.imem_ro` and `sel.mmio`. Note that `memory.sv` ignores `addr[31:16]`, so an address like `0x0001_4000` aliases D_MEM. The decoder flags it as `unmapped`, which turns a silent aliasing bug into an assertion failure.

### AXI4-Lite register map

The map is as implemented in `LittleGPU/Src/axil_gpu_ctrl.sv` (`ADDR_WIDTH = 8`). The CPU-visible address is `0x9000 + offset`.

| Offset | Name | Access | Fields | Reset |
| :--- | :--- | :--- | :--- | :--- |
| `0x00` | CTRL | W, reads 0 | bit0 START: write 1 launches, `SLVERR` if busy. bit1 CLEAR: write 1 clears DONE and ERR. Both honored only with `wstrb[0]` | — |
| `0x04` | STATUS | R | bit0 BUSY, bit1 DONE (sticky), bit2 ERR (sticky) | 0 |
| `0x08` | NUM_BLOCKS | RW | `kernel_config.num_blocks`, byte-strobed, `SLVERR` on write if busy | 0 |
| `0x0C` | NUM_WARPS | RW | `kernel_config.num_warps_per_block`, same rules | 0 |
| `0x10` | BASE_INSTR | RW | `kernel_config.base_instr_addr`, same rules | 0 |
| `0x14` | BASE_DATA | RW | `kernel_config.base_data_addr`, same rules | 0 |
| `0x18` | CYCLES | R | SoC cycles from launch to `kernel_done`, frozen after done, zeroed on START | 0 |
| `0x1C` | ID | R | `0x4C47_5055`, ASCII "LGPU" | constant |
| `0x20` | HW_CONFIG | R | [7:0] cores, [15:8] warps per core, [23:16] threads per warp | constant |
| other | — | — | `SLVERR`, reads return 0, writes set ERR | — |

Write channel: AW and W are captured independently into hold registers in either order, and `awready = !aw_hold`, `wready = !w_hold`. A write commits once both are held and B is free, then raises `bvalid`. Read channel: one read in flight, `arready = !rvalid`, no read side effects. `irq` is high while DONE is set, and the SoC leaves it unused because the CPU has no interrupts.

**Planned change (LittleGPU):** add `output logic busy` driven by `busy_q`. That is the only change to the slave.

### `axil_bridge`

```systemverilog
module axil_bridge (
    input  logic        clk, aresetn,
    input  logic        cpu_p0,            // first soc cycle of cpu access
    input  logic        sel,               // sel.axil from decoder, already gated by d_cs
    input  logic [7:0]  addr,              // d_addr[7:0]
    input  logic [3:0]  we,                // d_we byte enables, zero for read
    input  logic [31:0] wdata,             // store data from d_mem_bus
    output logic        drive,             // bridge owns d_mem_bus this cycle
    output logic [31:0] rdata,             // value to place on d_mem_bus
    output logic [31:0] err_count,         // slverr responses seen, for testbench
    // axi4-lite master, one-to-one with axil_gpu_ctrl slave ports
    output logic m_awvalid, input logic m_awready, output logic [7:0] m_awaddr, output logic [2:0] m_awprot,
    output logic m_wvalid,  input logic m_wready,  output logic [31:0] m_wdata, output logic [3:0] m_wstrb,
    input  logic m_bvalid,  output logic m_bready, input logic [1:0] m_bresp,
    output logic m_arvalid, input logic m_arready, output logic [7:0] m_araddr, output logic [2:0] m_arprot,
    input  logic m_rvalid,  output logic m_rready, input logic [31:0] m_rdata, input logic [1:0] m_rresp
);
```

| Access | P0 | P1 | Next P0 |
| :--- | :--- | :--- | :--- |
| write | `awvalid` and `wvalid` asserted. The slave's holds are empty by contract, so both handshake at the edge ending P0 | slave commits at the edge ending P1 | `bvalid` seen, `bready` is tied high, `SLVERR` increments `err_count` |
| read | `arvalid` asserted, handshake at the edge ending P0 because `arready = !rvalid` and `rvalid` cleared in the previous P1 | `rvalid` high, `rready` tied high, bridge drives `m_rdata` onto `D_Mem_Bus`, CPU samples at the edge ending P1. `SLVERR` increments `err_count` | — |

AXI requires a VALID to stay asserted until its handshake. The bridge therefore registers `aw_pend`, `w_pend` and `ar_pend`, and keeps each VALID high after P0 until the handshake completes. Under the contract the handshake always happens in P0, so the pending registers never set. An assertion in `soc_sva.sv` fires if one ever does, because that means a read would return late data. `awprot` and `arprot` are tied to `3'b000`.

### GPU memory banks and apertures

Geometry is shared by SYNTH_Config and FIT_Config.

| Memory | Channels | Width | Depth | Total | CPU window | Channel bits | Row bits | Word-in-line |
| :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- | :--- |
| data | 4 | 128 bit (16 B) | 512 | 32 KB | `0xC000`-`0xFFFF`, GPU bytes `0x0000`-`0x3FFF` | `a[5:4]` | `a[13:6]` (CPU reaches rows 0-255) | `a[3:2]` |
| instruction | 4 | 32 bit | 512 | 8 KB | `0xA000`-`0xBFFF`, GPU bytes `0x0000`-`0x1FFF` | `a[3:2]` | `a[12:4]` | — |

`a` is the offset from the window base, and it equals the GPU byte address. No aperture base register is needed. The GEMM layout uses GPU bytes `0x0000`-`0x2FFF`, inside the 16 KB window, so the windowing scheme from pass 1 is dropped.

```systemverilog
module gpu_mem_bank #(
    parameter int    DATA_BYTES = 16,          // 16 data, 4 instruction
    parameter int    DEPTH      = 512,
    parameter int    A_ADDR_W   = 26,          // gpu per-channel addr width, upper bits must be zero
    parameter string INIT_FILE  = ""           // optional readmemh preload
)(
    input  logic clk, reset_n,
    // port a, gpu native, one response per request, in order
    input  logic                    a_valid,
    output logic                    a_ready,
    input  logic [A_ADDR_W-1:0]     a_addr,
    input  logic [DATA_BYTES*8-1:0] a_wdata,
    input  logic [DATA_BYTES-1:0]   a_we,
    output logic                    a_resp_valid,
    input  logic                    a_resp_ready,
    output logic [DATA_BYTES*8-1:0] a_resp_data,
    // port b, cpu aperture
    input  logic                    b_en,
    input  logic [DATA_BYTES-1:0]   b_we,
    input  logic [$clog2(DEPTH)-1:0] b_addr,
    input  logic [DATA_BYTES*8-1:0] b_wdata,
    output logic [DATA_BYTES*8-1:0] b_rdata
);
```

Port A follows the behavior `tb_gpu` was verified against (`memory_model`): one-cycle latency, read-first, and exactly one response per request including writes. The response is held stable while `a_resp_ready` is low. Unlike `memory_model`, `a_ready = !(a_resp_valid && !a_resp_ready)`, so a request is never accepted while a response is parked. The BRAM enable on port A is the accept condition, so the BRAM output register holds the parked response with no extra skid buffer. Port B is a plain BRAM port with one-cycle read latency and byte write enables. Vivado should infer a true dual-port block RAM with byte-write enables, which the full-SoC synthesis report confirms. An assertion fires if `a_addr` has any bit set at or above `$clog2(DEPTH)`.

`gpu_data_aperture` and `gpu_instr_aperture` have the same shape:

```systemverilog
module gpu_data_aperture (
    input  logic        clk,
    input  logic        cpu_p0, sel, gpu_owns_mem,
    input  logic [13:0] offset,                 // d_addr[13:0]
    input  logic [3:0]  we,
    input  logic [31:0] wdata,
    output logic        drive,
    output logic [31:0] rdata,
    output logic        violation,              // access attempted while gpu owns memory
    // port b of four data banks
    output logic [3:0]   b_en,
    output logic [15:0]  b_we    [4],
    output logic [8:0]   b_addr  [4],
    output logic [127:0] b_wdata [4],
    input  logic [127:0] b_rdata [4]
);
```

| Condition | P0 | P1 |
| :--- | :--- | :--- |
| `sel && !gpu_owns_mem`, write | `b_en[ch] = 1`, `b_we[ch] = we << (4 * word)`, `b_wdata[ch] = {4{wdata}}`, commit at the edge ending P0 | nothing |
| `sel && !gpu_owns_mem`, read | `b_en[ch] = 1`, BRAM reads at the edge ending P0 | `drive = 1`, `rdata = b_rdata[ch_q][word_q*32 +: 32]` |
| `sel && gpu_owns_mem` | no `b_en`, `violation = 1` | if read, `drive = 1`, `rdata = 0xDEAD_C0DE` |

`gpu_instr_aperture` is identical, except that its banks are 32 bits wide, `b_we = we` with no shifting, and `offset` is `d_addr[12:0]`.

**Ownership** is `gpu_owns_mem = axil_gpu_ctrl.busy`. It is set at the same edge that registers `kernel_start`, and cleared at the edge after `kernel_done` is observed outside the start cycle. No separate state machine exists. P4 (no CPU modification while owned) and P13 (no GPU traffic while not owned) are both assertions on this one signal.

### Reset

```systemverilog
module soc_reset_bridge #(parameter int HOLD = 4) (
    input  logic clk,
    input  logic rst,          // soc active-high reset, sw[0] or debug_reset_req
    output logic gpu_reset_n,  // async assert, sync deassert after hold cycles
    output logic axil_aresetn  // same timing, feeds axil_gpu_ctrl and axil_bridge
);
```

It is a `HOLD`-deep synchronizer: `always_ff @(posedge clk or posedge rst)` shifts 1s in after `rst` falls. Both outputs come from the same register, so the GPU and the AXI slave leave reset in the same cycle.

This corrects pass 1's hazard 3. Pass 1 proposed holding the GPU in reset until after the CPU leaves reset. That ordering opens a window in which a doorbell could reach a GPU still in reset. The correct ordering releases the GPU **no later** than the earliest possible doorbell. The CPU needs at least 5 CPU cycles (10 SoC cycles) after reset to fill its pipeline before any store reaches the memory stage, and `HOLD = 4` releases the GPU 4 SoC cycles after `rst` falls. The `soc_sva.sv` assertions require no AXI handshake while `axil_aresetn` is low and no `kernel_start` while `gpu_reset_n` is low.

Hazard 2 review (empty reset branch in `gpu.sv`): `kernel_config_reg` is X until the first `kernel_start`. **Decision: leave `gpu.sv` unchanged.** `tb_gpu` passes from a cold reset, which shows the X does not reach any result. `soc_sva.sv` adds an assertion that `kernel_config_reg` holds no X bits after the first `kernel_start`.

### Cycle counter

The window is `0x9100`-`0x91FF`. The counter is free-running and 64 bits wide, increments every SoC cycle, resets to 0 on `rst`, and never overflows in practice.

| Offset | Name | Access | Behavior |
| :--- | :--- | :--- | :--- |
| `0x00` | COUNT_LO | R | low 32 bits. Reading latches the high 32 bits into a shadow |
| `0x04` | COUNT_HI | R | shadow from the last COUNT_LO read, so a LO-then-HI read pair is atomic |
| `0x08` | MARK | W | `wdata[3:0]` is the marker id. Stores the low 32 bits of the count into `SNAP[id]` at the edge ending P0 |
| `0x40` + 4n | SNAP[n] | R | n = 0..15, 32-bit snapshot |

```systemverilog
module cycle_counter (
    input  logic        clk, rst, cpu_p0, sel,
    input  logic [7:0]  offset,
    input  logic [3:0]  we,
    input  logic [31:0] wdata,
    output logic        drive,
    output logic [31:0] rdata,
    output logic        mark_valid,           // one cycle pulse for testbench logging
    output logic [3:0]  mark_id,
    output logic [31:0] mark_count
);
```

Snapshots are 32 bits wide because every measured interval is well under 2³² cycles (43 s at 100 MHz), and differences are computed modulo 2³². A marker's timestamp is the SoC cycle at which its store commits. That definition is identical in `tb_cpu_gemm`, where there is no counter. That testbench watches for `D_CS && D_WE != 0 && D_ADDR == 0x9108` in P0 and records its own SoC-cycle count, and P11 relies on the two definitions matching.

**Marker ids:**

| Id | `gemm_cpu.c` | `gemm_host.c` |
| :--- | :--- | :--- |
| 0 | before the triple loop | start, A and B already in D_MEM |
| 1 | after the triple loop | kernel uploaded through `0xA000` |
| 2 | — | A and B staged through `0xC000` |
| 3 | — | config registers written and doorbell issued |
| 4 | — | DONE observed in STATUS |
| 5 | — | C read back into D_MEM |

**Measurement definitions:**

| # | Definition |
| :--- | :--- |
| 1 | `M1 - M0` in `gemm_cpu` |
| 2 | SoC cycles from `kernel_start` to `kernel_done` in `tb_gpu_gemm`, which equals the slave's CYCLES register |
| 3 | `M5 - M1` in `gemm_host`. Kernel upload (`M1 - M0`) is a one-time cost, reported separately and excluded, as in pass 1 |

**Gap attribution:** `#3 - #2 = (M2 - M1) staging + (M3 - M2) config and doorbell + ((M4 - M3) - CYCLES) launch latency and poll detection + (M5 - M4) readback`. P14 adds a cross-check: CYCLES read in `tb_soc` must equal #2 exactly. The GPU starts from the same reset state, sees the same memory image and timing, and the CPU is locked out of GPU memory during execution, so any difference is a bug.

### Multiplier placement

| Core | Decode | Datapath | Notes |
| :--- | :--- | :--- | :--- |
| CPU (`risc_v.sv`) | `opcode == R && funct7 == 7'h01 && funct3 == 0` gives `ALUK = 10` | `10: alu_result = alu_rs1 * alu_rs2;` in the execute stage, combinational, low 32 bits | No forwarding or hazard change, because the result leaves on `alu_result` like any ALU op. The execute registers update only on `clk_cpu`, so the multiply really has 2 SoC cycles. No multicycle constraint is added, so reported WNS stays conservative. A sim-only `$error` fires for `funct7 == 7'h01 && funct3 != 0` |
| GPU (`decoder.sv`, `alu.sv`) | `(opcode == R_V \|\| opcode == R_S) && funct7 == 7'h01 && funct3 == 0` gives `ALUK = 10` | `10: alu_out = alu_rs1 * alu_rs2;`, combinational, in every thread ALU and every scalar ALU | ALU latency stays zero cycles, so the warp state machine is unchanged |
| Assembler | `mul` and `s.mul`, R-type, funct3 0, funct7 1, following the `add` / `s.add` pattern | — | `tb_common_pkg::encode_instr` gains `MUL_V` and `MUL_S` |

**Why combinational in both cores:** pipelining the multiplier would change hazard logic in the CPU and the warp state timing in the GPU, and both are verified as-is. No measured config meets 100 MHz even without a multiplier, and cycle counts do not depend on timing closure. If the bitstream stretch goal is attempted, it runs at a reduced clock with a CPU multicycle constraint.

### GEMM thread mapping

**Data layout** (GPU byte addresses, `BASE_DATA = 0`, `BASE_INSTR = 0`): A at `0x0000`, B at `0x1000`, C at `0x2000`, all row-major `int32`. The kernel uses absolute addresses, the same convention as the existing `tb_gpu` kernels. Matrix elements are drawn from `[-128, 127]` with a fixed seed. Every partial sum then stays far inside `int32`, and negative values still exercise signed multiply.

**GPU kernel:** one thread per output element. `.blocks 128`, `.warps 2`, so `x3 = 8` threads per block and 1,024 threads in total.

```
gid  = x2 * x3 + x1          // mul, add  (block id * block size + local thread id)
i    = gid >> 5 ; j = gid & 31
pa   = 0x0000 + i * 128      // row i of A
pb   = 0x1000 + j * 4        // column j of B
acc  = 0
loop 32 times, counter in a scalar register so the branch is warp-uniform:
    acc += lw(pa) * lw(pb)   // lw, lw, mul, add
    pa  += 4 ; pb += 128
sw acc -> 0x2000 + gid * 4
halt
```

Coalescing at `THREADS_PER_WARP = 4`: a warp's 4 lanes share `i` and have consecutive `j`. Each B load is therefore one 16-byte line, each A load hits one address for all lanes and costs one transaction, and the final C store is one full-line write. Per warp, each `k` costs 2 line reads, so the kernel issues 16,384 line reads and 256 line writes across 4 channels. The same binary runs at FIT_Config because the index comes only from `x1`, `x2` and `x3`.

**CPU baseline:** `gemm_cpu.c` uses the same i-j-k formulation, one output at a time with the accumulator in a register. Neither side is tiled, so both run the same algorithm and the comparison measures hardware, not algorithm choice. The code contains no division or modulo, so GCC has no reason to emit `mulh`.

**Program images:** `gemm_data.h` holds `const int32_t A_init[1024], B_init[1024]` and the kernel as `const uint32_t gpu_kernel[]`, all in `.rodata` in ROM. `Sw/link.ld` adds `.rodata` to the `rom` region, which the original LittleRISC-V script leaves implicit. Before M0, both programs copy `A_init` and `B_init` into D_MEM arrays through the existing ROM-literal path, outside timing. ROM then holds about 8 KB of data plus code, under the 16 KB limit. D_MEM holds A, B and C (12 KB) plus a 4 KB stack. The simulation loads the program image as `instr.mem` in each test's build directory, because `memory.sv` opens that relative path.

### `soc_top`

`soc_top` has the same port list as `complete_risc_v` (`CLK`, `btnL/R/U/D`, `sw[2:0]`, `rx_external`, `tx_external`, `led[15:0]`, `sseg[6:0]`, `an[3:0]`), so `Basys3_Master.xdc` applies unchanged. It re-creates `complete_risc_v`'s wiring instead of instantiating that module, because the new regions must attach to the internal `D_Mem_Bus` net, which `complete_risc_v` does not expose. Instantiating it would require changing its ports in LittleRISC-V, which AD-7 avoids. The duplicated wiring is about 100 lines, and P11 checks that the CPU behaves identically in both tops.

### Assertions (`Assertions/soc_sva.sv`)

| Class | Assertions |
| :--- | :--- |
| decode | `$onehot(sel)` whenever `D_CS`. Old modules' range conditions agree with `sel`. No `unmapped` access |
| bus contract | no X or Z on `D_Mem_Bus` at the P1 sampling edge of a read. Bridge pending registers never set. Each write commits exactly once |
| ownership | no aperture `violation`. No GPU port A `valid` while `!gpu_owns_mem` (P13) |
| reset | no AXI handshake while `axil_aresetn` is low. No `kernel_start` while `gpu_reset_n` is low. `gpu_reset_n` low for at least `HOLD` cycles before the first `kernel_start`. `kernel_config_reg` has no X after the first `kernel_start` |
| AXI protocol | `axil_checker` from LittleGPU, bound to the bridge-to-slave interface |
| memory range | `gpu_mem_bank` row index inside `DEPTH` on both ports |

---

## Roadmap: deliberately deferred

Out of scope for `little-soc`, recorded so the boundary is a decision rather than an omission. Each entry names what would justify doing it.

| Item | Why deferred | What would justify it |
| :--- | :--- | :--- |
| **Full AXI4 on the data path** | converting a 1024-bit, N-channel, tagged, out-of-order path means AW/W/B/AR/R per channel plus ID propagation and burst machinery, and invalidates 1039 existing passing checks | connecting to real AXI infrastructure such as a DDR controller or a vendor interconnect |
| **DMA engine** | CPU-staged movement is simpler and, more importantly, **measuring how badly it hurts is a deliverable of this project** | the measured #2-to-#3 gap, which supplies the exact justification a DMA engine needs |
| **Hardware cache coherence** | there are no caches to keep coherent; software ownership plus assertions is correct and free at this scale | adding caches, or allowing concurrent CPU and GPU access to a shared region |
| **Dedicated systolic array or NPU block** | considered and deliberately declined in favor of GEMM on the existing GPU. Building a third processor would leave two unintegrated projects instead of one integrated system | a working SoC to attach it to, which is what this project produces |
| **Banked BRAM vector register file** | the correct long-term fix for the flip-flop problem, but a significant change to `regs.sv` plus new stall logic in `core.sv`, and the parameter reduction achieves the same synthesizability | wanting `THREADS_PER_WARP=32` on a part this size, or a larger GPU configuration generally |
| **Multi-clock-domain operation** | requires two-flop synchronizers or async FIFOs on the doorbell, the done signal, every aperture, and every status read | the GPU becoming the timing-critical path, or wanting to clock it independently of the CPU |
| **Tristate net to explicit read-data mux** | touches `memory.sv` and `mmio_controller.sv`, both working on hardware; the exclusivity assertions capture most of the safety | any future peripheral addition, at which point the mux becomes cheaper than the next decode bug |

---

## Open risks

| Risk | Impact | Mitigation |
| :--- | :--- | :--- |
| A GPU bug surfaces that `tb_gpu` missed, since the golden model was deferred (D1) | measurement #2 or #3 is wrong or hangs | `tb_gpu_gemm` runs the real kernel on the real memory before integration, results are checked against two independent references, and the golden-model spec remains available to pick up |
| CPU bus timing contract violated by a new region | CPU silently reads stale data | the contract is asserted at every access (P12), and `tb_soc_mem` exercises every region at P0/P1 granularity |
| FIT_Config does not fit after glue logic | no fitting full-SoC report | C1W1_T4 (11,905 LUT) is the fallback row, and the overflow is reported by resource |
| SYNTH_Config does not actually fit after synthesis | the utilization table becomes the deliverable instead of a supporting artifact | flip-flop, BRAM, and DSP budgets are all computed at design time with roughly 2x headroom; the sweep table has fallback rows at `THREADS_PER_WARP=4` with fewer cores |
| Multiply fails timing at 100 MHz | synthesis-only deliverable is unaffected; a bitstream stretch goal is | pass 2 keeps multipliers combinational, and a bitstream would run at a reduced clock with a CPU multicycle constraint. Pipelining is reconsidered only after seeing the first timing report |
| Reset or decode integration bug consumes a week | the classic failure mode for this exact project | the reset bridge, the central decoder, and the assertion classes exist specifically to make these failures loud and early rather than silent and late |
| GEMM at 32x32 does not converge in debug time | headline number is at a smaller size | 16x16 and 8x8 fallback is pre-approved, and the size limitation carries its own scaling analysis |
