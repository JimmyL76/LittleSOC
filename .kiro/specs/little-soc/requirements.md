# Requirements Document: little-soc

## Introduction

`little-soc` integrates LittleRISC-V (an RV32I 5-stage CPU) and LittleGPU (a parameterized SIMT GPU) into one SoC. Its purpose is to measure a 32x32 `int32` GEMM three ways: CPU alone (#1), GPU kernel alone (#2), and integrated end to end (#3). The SoC must also explain the gap between #2 and #3. These requirements are derived from `design.md` (pass 1 plus pass 2, revised 12/15/2026) and follow its decisions log D1-D6. All simulation runs in Vivado XSim 2025.2 on Windows. Software builds in WSL Ubuntu.

## Glossary

- **SoC cycle**: one period of the single 100 MHz clock. Every cycle count in this project is in SoC cycles.
- **CPU cycle**: two SoC cycles. The CPU pipeline advances on the `clk_cpu` divide-by-two enable.
- **P0 / P1**: the first and second SoC cycle of a CPU cycle. The CPU samples load data at the edge that ends P1.
- **SYNTH_Config**: C2W2_T4, which is `NUM_CORES=2, WARPS_PER_CORE=2, THREADS_PER_WARP=4, MEM_LINE_BYTES=16`, 4 data channels, 4 instruction channels.
- **FIT_Config**: C1W2_T4, the same as SYNTH_Config except `NUM_CORES=1`.
- **Owning repository**: the repository that a module or change belongs to, either LittleRISC-V, LittleGPU or little-soc.
- **Marker**: a CPU store to `0x9108` whose commit cycle is recorded as a timestamp.
- **Expected-C**: the reference product matrix computed by `gen_gemm_data.py`.
- **`gpu_owns_mem`**: the ownership bit, equal to `axil_gpu_ctrl.busy`.
- **Region**: one entry of the SoC memory map.

## Requirements

### Requirement 1: Repository structure and change ownership

**User Story:** As the project owner, I want the SoC to consume both projects without making either depend on SoC state, so that each stays a standalone working portfolio piece.

#### Acceptance Criteria

1. THE little-soc repository SHALL include LittleRISC-V and LittleGPU as git submodules pinned to specific commits.
2. THE little-soc repository SHALL contain only SoC glue RTL, SoC testbenches, SoC assertions, benchmark software, synthesis scripts and documentation.
3. WHEN a change to LittleRISC-V or LittleGPU is needed, THE change SHALL be committed in the owning repository and SHALL be additive.
4. WHEN a submodule pointer is moved, THE owning repository's own regression SHALL pass at the new commit.
5. THE `axil_gpu_ctrl` slave and the `axil_checker` SVA module SHALL remain in LittleGPU.
6. THE little-soc repository SHALL hold no build output; every simulation and synthesis build SHALL default to a directory under `$env:TEMP`.

### Requirement 2: CPU multiply

**User Story:** As the project owner, I want the CPU to execute `mul` in hardware, so that the CPU baseline is not inflated by a software multiply routine.

#### Acceptance Criteria

1. WHEN the CPU decodes `opcode == 0110011`, `funct7 == 0000001`, `funct3 == 000`, THE CPU SHALL write the low 32 bits of `rs1 * rs2` to `rd`.
2. THE multiply result SHALL be forwarded to dependent instructions through the same paths as other ALU results.
3. WHEN the CPU decodes `funct7 == 0000001` with `funct3 != 000` in simulation, THE CPU SHALL raise a `$error` naming the PC and instruction.
4. THE existing behavior of every RV32I instruction SHALL be unchanged.
5. `tb_cpu_mul` SHALL check `mul` against a reference for zero, one, negative, maximum and minimum operands, and for an overflowing product. It SHALL also check back-to-back dependent `mul` instructions and a load feeding a `mul`.

### Requirement 3: CPU MMIO decode narrowing

**User Story:** As the integrator, I want the existing MMIO block to claim only `0x8000`-`0x8FFF`, so that new regions at `0x9000`-`0xFFFF` can exist without contention.

#### Acceptance Criteria

1. THE `mmio_controller` SHALL treat an address as in range only when `mem_addr[15:12] == 4'h8`.
2. THE LED, seven-segment, UART status and UART data registers at `0x8000`, `0x8004`, `0x8008` and `0x800C` SHALL behave exactly as before.

### Requirement 4: GPU multiply

**User Story:** As the project owner, I want the GPU to execute vector and scalar `mul`, so that the GEMM kernel can run on the GPU.

#### Acceptance Criteria

1. WHEN the GPU decodes opcode `R_V` or `R_S` with `funct7 == 0000001` and `funct3 == 000`, THE decoder SHALL select `ALUK = 10`.
2. WHEN `ALUK == 10`, THE GPU ALU SHALL output the low 32 bits of `alu_rs1 * alu_rs2` in the same cycle as other ALU operations.
3. THE assembler SHALL encode `mul rd, rs1, rs2` and `s.mul rd, rs1, rs2` as R-type with `funct3 = 0` and `funct7 = 1`.
4. `tb_common_pkg::encode_instr` SHALL support `MUL_V` and `MUL_S`.
5. `tb_alu` and `tb_decoder` SHALL cover `mul` for signed, overflowing and zero operands, and `tb_gpu` SHALL run at least one kernel that uses `mul`.
6. THE full LittleGPU regression SHALL pass after the change.

### Requirement 5: AXI4-Lite control slave

**User Story:** As the integrator, I want a verified hand-written AXI4-Lite slave that launches GPU kernels, so that the CPU controls the GPU through a standard protocol.

#### Acceptance Criteria

1. THE `axil_gpu_ctrl` slave SHALL implement the register map in design.md section "AXI4-Lite register map".
2. WHEN CTRL.START is written with `wstrb[0]` set while not busy, THE slave SHALL assert `kernel_start` for exactly one cycle, set BUSY, clear DONE and zero CYCLES.
3. WHEN CTRL.START or a config register is written while busy, THE slave SHALL respond `SLVERR`, leave `kernel_config` unchanged, generate no `kernel_start`, and set ERR.
4. WHEN `kernel_done` is high in any cycle other than the `kernel_start` cycle while busy, THE slave SHALL clear BUSY and set DONE.
5. WHILE DONE is set, THE slave SHALL keep it set until CTRL.CLEAR is written or the next START, regardless of STATUS reads.
6. WHILE busy, THE `kernel_config` outputs SHALL be stable.
7. THE slave SHALL expose an output `busy` equal to STATUS.BUSY.
8. WHEN an unmapped offset is accessed, THE slave SHALL respond `SLVERR`, return 0 on reads, and set ERR on writes.
9. `tb_axil_gpu_ctrl` SHALL run with `axil_checker` bound. It SHALL cover AW-before-W, W-before-AW, same-cycle AW and W, B and R backpressure, every register, byte strobes, and every `SLVERR` case. It SHALL report zero checker violations.

### Requirement 6: Address decode

**User Story:** As the integrator, I want one authority that classifies every CPU address, so that two drivers never contend for the data bus.

#### Acceptance Criteria

1. THE `soc_addr_decode` SHALL output a one-hot select over `imem_ro`, `dmem`, `mmio`, `axil`, `cyc`, `iap`, `dap` and `unmapped`, using the ranges in design.md section "Address decode".
2. WHEN `addr[31:16] != 0`, THE decoder SHALL select `unmapped`.
3. WHEN a read selects `unmapped`, THE SoC SHALL return `0xDEAD_C0DE` and an assertion SHALL fire.
4. WHILE `D_CS` is high, exactly one select SHALL be asserted (P3).
5. THE decoder's `dmem`, `imem_ro` and `mmio` selects SHALL agree with the range conditions inside `memory.sv` and `mmio_controller.sv`.

### Requirement 7: CPU bus timing contract

**User Story:** As the integrator, I want every new region to respond within the CPU's fixed memory timing, because the CPU has no wait-state mechanism.

#### Acceptance Criteria

1. WHEN the CPU reads a new region, THE region SHALL drive correct data on `D_Mem_Bus` by the edge ending P1 (P12).
2. WHEN the CPU writes a new region, THE region SHALL commit the write exactly once, at the edge ending P0 (P12).
3. THE new regions SHALL act only when `D_CS` is high, and never on `D_ADDR` alone.
4. WHILE no access selects a new region, THE region SHALL not drive `D_Mem_Bus`.
5. THE `soc_top` SHALL fail elaboration unless the CPU clock divider is 2.
6. WHEN any CPU read of any region is sampled, `D_Mem_Bus` SHALL contain no X or Z bits.

### Requirement 8: AXI bridge

**User Story:** As the integrator, I want CPU loads and stores at `0x9000`-`0x90FF` to become AXI4-Lite transactions, so that the CPU can drive the control slave.

#### Acceptance Criteria

1. WHEN the CPU stores to the AXI window, THE bridge SHALL issue one AW and one W handshake in P0 with `wstrb = D_WE`, and SHALL accept the B response.
2. WHEN the CPU loads from the AXI window, THE bridge SHALL issue one AR handshake in P0 and drive `RDATA` on `D_Mem_Bus` in P1.
3. THE bridge SHALL keep each VALID asserted until its handshake, as AXI4-Lite requires.
4. IF a handshake does not complete in P0, THEN an assertion SHALL fire.
5. WHEN `BRESP` or `RRESP` is `SLVERR`, THE bridge SHALL increment `err_count`.
6. `axil_checker` SHALL report zero violations on the bridge-to-slave link in `tb_soc`.

### Requirement 9: GPU memory banks

**User Story:** As the integrator, I want per-channel dual-port GPU memories, so that the GPU and the CPU each have a port without a cycle-level arbiter.

#### Acceptance Criteria

1. THE SoC SHALL provide 4 data banks of 512 x 128 bits and 4 instruction banks of 512 x 32 bits.
2. WHEN port A accepts a request, THE bank SHALL return exactly one response one cycle later, for reads and writes alike, with read-first data.
3. WHILE a response is pending and `a_resp_ready` is low, THE bank SHALL hold the response stable and SHALL deassert `a_ready`.
4. THE port A byte enables SHALL write only the enabled bytes.
5. WHEN a port A or port B row index is at or beyond the bank depth, an assertion SHALL fire.
6. WHERE `INIT_FILE` is set, THE bank SHALL preload its contents with `$readmemh`.

### Requirement 10: CPU apertures

**User Story:** As the host programmer, I want to read and write GPU memory with ordinary loads and stores, so that the CPU can stage matrices and upload kernels.

#### Acceptance Criteria

1. WHEN the CPU accesses `0xC000 + a`, THE data aperture SHALL access GPU data byte address `a`, with channel `a[5:4]`, row `a[13:6]` and word `a[3:2]`.
2. WHEN the CPU accesses `0xA000 + a`, THE instruction aperture SHALL access GPU instruction byte address `a`, with channel `a[3:2]` and row `a[12:4]`.
3. WHEN the CPU stores a byte, halfword or word, THE aperture SHALL write only the corresponding bytes of the line.
4. FOR ALL addresses in both windows, THE mapping SHALL be injective, and a write followed by a read SHALL return the written value (P1).
5. FOR ALL images, staging through the apertures and preloading with `$readmemh` SHALL produce byte-identical bank contents (P2).

### Requirement 11: Ownership gating

**User Story:** As the integrator, I want CPU access to GPU memory blocked while a kernel runs, so that the no-coherence model is enforced rather than assumed.

#### Acceptance Criteria

1. THE `gpu_owns_mem` signal SHALL be `axil_gpu_ctrl.busy`.
2. WHILE `gpu_owns_mem` is high, THE apertures SHALL drop CPU writes, return `0xDEAD_C0DE` for CPU reads, and fire an assertion naming the address and time (P4).
3. WHILE `gpu_owns_mem` is low, NO GPU port A request SHALL be valid (P13).

### Requirement 12: Reset bridge

**User Story:** As the integrator, I want the GPU and the AXI slave reset correctly from the CPU's reset, because the two projects use different reset conventions.

#### Acceptance Criteria

1. WHEN `rst` rises, `gpu_reset_n` and `axil_aresetn` SHALL go low without waiting for a clock edge.
2. WHEN `rst` falls, `gpu_reset_n` and `axil_aresetn` SHALL rise together, synchronously, `HOLD = 4` SoC cycles later.
3. THE GPU and AXI slave SHALL leave reset before the earliest cycle in which the CPU can issue a store.
4. WHILE `axil_aresetn` is low, NO AXI handshake SHALL occur, and WHILE `gpu_reset_n` is low, NO `kernel_start` SHALL occur.
5. AFTER the first `kernel_start`, `gpu.kernel_config_reg` SHALL contain no X bits.

### Requirement 13: Cycle counter and markers

**User Story:** As the analyst, I want a cycle counter with software markers, so that end-to-end time can be split into its parts.

#### Acceptance Criteria

1. THE cycle counter SHALL be 64 bits wide, reset to 0, and increment every SoC cycle.
2. WHEN COUNT_LO is read, THE counter SHALL latch the high 32 bits so that a following COUNT_HI read returns the matching high word.
3. WHEN MARK (`0x9108`) is written, THE counter SHALL store the low 32 bits of the count, as of the edge ending P0, into `SNAP[wdata[3:0]]`, and SHALL pulse `mark_valid` with the id and count.
4. THE 16 snapshots SHALL be readable at `0x9140 + 4n`.

### Requirement 14: GEMM data and software

**User Story:** As the analyst, I want one source of matrix data and identically built programs, so that all three measurements solve the same problem.

#### Acceptance Criteria

1. `gen_gemm_data.py` SHALL generate A and B from a fixed seed, with elements in `[-128, 127]`.
2. `gen_gemm_data.py` SHALL emit `gemm_data.h`, per-channel data and instruction `.mem` files, and an Expected-C file. All of them SHALL be generated from the same arrays.
3. THE generated files SHALL be checked in.
4. THE CPU programs SHALL be built with `-march=rv32im -mabi=ilp32 -O2 -nostdlib -ffreestanding -fno-tree-loop-distribute-patterns`.
5. IF a program's disassembly contains `__mulsi3`, `__muldi3`, `memset`, `memcpy`, `mulh`, `mulhsu`, `mulhu`, `div`, `divu`, `rem` or `remu`, THEN the build SHALL fail.
6. `gemm_cpu.c` and the GPU kernel SHALL use the same unblocked i-j-k formulation with no division or modulo.
7. THE GPU kernel SHALL compute one output per thread from `x1`, `x2` and `x3`, and SHALL run unmodified at SYNTH_Config and FIT_Config with 128 blocks of 2 warps.
8. THE program images SHALL place the matrix initializers and the kernel binary in `.rodata` in ROM, and SHALL copy A and B into D_MEM before marker 0.

### Requirement 15: Measurement #1, CPU baseline

**User Story:** As the analyst, I want the CPU-only GEMM cycle count, so that I have a baseline.

#### Acceptance Criteria

1. `tb_cpu_gemm` SHALL run `gemm_cpu` on the standalone `complete_risc_v` and report `M1 - M0` in SoC cycles.
2. THE result SHALL match Expected-C element by element before any cycle count is printed.
3. WHEN `gemm_cpu` runs on `soc_top` with the GPU idle, `M1 - M0` SHALL equal the standalone value exactly (P11).

### Requirement 16: Measurement #2, GPU kernel only

**User Story:** As the analyst, I want the GPU kernel's cycle count with memory already loaded, so that I can isolate compute from data movement.

#### Acceptance Criteria

1. `tb_gpu_gemm` SHALL instantiate `gpu.sv` at SYNTH_Config with `gpu_mem_bank` channels preloaded from the generated `.mem` files.
2. `tb_gpu_gemm` SHALL report the SoC cycles from `kernel_start` to `kernel_done`.
3. THE GPU result SHALL match Expected-C element by element before any cycle count is printed (P8).
4. `tb_gpu_gemm` SHALL also run at FIT_Config and report that cycle count.

### Requirement 17: Measurement #3, integrated end to end

**User Story:** As the analyst, I want the full host-driven GEMM cycle count and its breakdown, so that the headline speedup includes every real cost.

#### Acceptance Criteria

1. `tb_soc` SHALL first pass a trivial kernel through the full path: upload, stage, launch, poll, readback.
2. `tb_soc` SHALL run `gemm_host` and report `M5 - M1` in SoC cycles as measurement #3, and report kernel upload `M1 - M0` separately.
3. `tb_soc` SHALL report staging `M2 - M1`, config and doorbell `M3 - M2`, launch and poll latency `(M4 - M3) - CYCLES`, and readback `M5 - M4`.
4. THE result read back by the CPU SHALL match Expected-C and the CPU's own result before any cycle count is printed.
5. THE CYCLES register read in `tb_soc` SHALL equal measurement #2 exactly (P14).
6. Measurement #3 SHALL be greater than or equal to measurement #2 (P9).
7. IF 32x32 cannot be made to pass, THEN a 16x16 or 8x8 run SHALL be reported with the size limitation stated.

### Requirement 18: Test flow

**User Story:** As the developer, I want one command that runs every little-soc testbench outside OneDrive, so that results are countable and reproducible.

#### Acceptance Criteria

1. `little-soc/run_tests.ps1` SHALL build each test in its own directory under `-BuildRoot`, which defaults to `$env:TEMP\little_soc_sim`.
2. `run_tests.ps1` SHALL support selecting tests by name, `-Parallel` and `-List`.
3. `run_tests.ps1` SHALL classify each test as PASS, FAIL, COMPILE_FAIL, ELAB_FAIL or NO_SUMMARY from its log, and SHALL exit nonzero if any test is not PASS.
4. EVERY testbench SHALL print `ALL TESTS PASSED` or `<N> TESTS FAILED` through `tb_common_pkg`.
5. EVERY assertion failure SHALL count as a failed check.

### Requirement 19: Synthesis and reporting

**User Story:** As the project owner, I want measured resource numbers, so that the configuration choice is justified by data.

#### Acceptance Criteria

1. THE GPU-only sweep SHALL be rerun over the same 9 configs with `mul` included, reporting LUT, FF, BRAM, DSP and WNS.
2. THE full SoC SHALL be synthesized at SYNTH_Config and FIT_Config, reporting LUT, FF, BRAM, DSP and WNS against the XC7A35T.
3. THE report SHALL state by how much SYNTH_Config exceeds the part in each resource.
4. THE FIT_Config full-SoC report SHALL fit the XC7A35T, or SHALL state which resource overflows and fall back to C1W1_T4 (P10).

### Requirement 20: Writeup

**User Story:** As the project owner, I want a writeup that explains the results, so that the project shows engineering judgment and not just a speedup number.

#### Acceptance Criteria

1. THE README SHALL report measurements #1, #2 and #3 with what each includes and excludes.
2. THE README SHALL attribute the gap between #2 and #3 using the marker breakdown.
3. THE README SHALL include the protocol mapping table and the omitted-AXI-features table.
4. THE README SHALL include the utilization tables from Requirement 19.
5. THE README SHALL compare the measured numbers against the design-time expectations and explain any large difference.

### Requirement 21: RTL conventions

**User Story:** As the project owner, I want new RTL to match the existing style, so that the three repositories read as one body of work.

#### Acceptance Criteria

1. Comments in design files SHALL be lowercase, SHALL contain no standalone "a" or "the", and SHALL contain no periods or semicolons.
2. Testbench comments MAY use ordinary prose.
3. New modules SHALL use the `soc_`, `axil_` and `gpu_` prefixes from design.md section "Naming".
