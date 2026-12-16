# Implementation Plan: little-soc

Tasks follow the phases in design.md section "Sequencing". Tracks 2A, 2B and 2C are independent of each other, and Phase 3 needs all three. Each task names the requirements it satisfies. Every change to LittleRISC-V or LittleGPU is committed in that repo, and that repo's regression must pass before the little-soc submodule pointer moves (Requirement 1.4).

## Phase 0: Cleanup

- [x] 0.1 Run the full LittleGPU regression outside OneDrive with `-BuildRoot`
  - 12/12 PASS on 12/15/2026, `tb_gpu` 3,648 passed / 0 failed
- [x] 0.2 Commit the AXI slave, the checker, the dispatcher relaunch fix and the script changes on `feature/axil-gpu-ctrl`, and fast-forward LittleGPU `main`
- [x] 0.3 Tie off the `resp_tag`, `tag` and `req_resp_tag` ports with comments, so `tb_gpu` builds with no unconnected-port warnings
- [x] 0.4 Fast-forward LittleRISC-V `main` to `origin/main`
- [x] 0.5 Rewrite `LittleGPU-git/HANDOFF.md`
- [ ] 0.6 Owner approval: drop the two README-only stashes in LittleGPU
- [ ] 0.7 Owner approval: delete the merged local branches `feature/axil-gpu-ctrl`, `feature/gpu-module-unit-tests` and `warp-scheduler-latency-hiding`
- [ ] 0.8 Owner approval: push LittleGPU `main`, which is 4 commits ahead of origin

## Phase 1: Spec and scaffold

- [x] 1.1 Update `design.md` with decisions D1-D6, the measured synthesis numbers, the actual register map, and the pass-2 detail
- [x] 1.2 Write `requirements.md` and `tasks.md`
- [x] 1.3 Create the little-soc git repository (commit `f970e17`)
  - [x] 1.3.1 `git init`, with a `.gitignore` covering Vivado outputs, `.Xil`, `*.jou`, `*.log`, `*.pb` and `Build/`
  - [x] 1.3.2 Add `LittleRISC-V` and `LittleGPU` as submodules from their GitHub URLs, pinned to the current `main` commits (LittleRISC-V `491710a`, LittleGPU `5f5fac7`)
  - [x] 1.3.3 Create the directory layout from design.md section "Repository layout"
  - _Requirements: 1.1, 1.2, 1.6_
- [x] 1.4 Write `little-soc/run_tests.ps1` on the LittleGPU pattern, with a per-test source map that pulls RTL from both submodules, `-BuildRoot` defaulting to `$env:TEMP\little_soc_sim`, and Vivado 2025.2 path discovery. Each test copies its `instr.mem` and generated `.mem` files into its build directory
  - Verified: `--list`, `-Parallel`, bad and planned names (exit 2), `xvlog` nonzero on a syntax error, and seven status-classifier cases. `Testbenches/tb_smoke.sv` is the runner self-test and has no DUT
  - Found and fixed on the way: a positional-binding bug that sent the first test name into `-BuildRoot`. LittleGPU's own `run_tests.ps1` and `run_sim.ps1` had the same bug since `-BuildRoot` was added, so they are fixed too (LittleGPU commit not pushed, submodule pin not moved yet)
  - _Requirements: 18.1, 18.2, 18.3_
- [ ] 1.5 Write `Sw/gen_gemm_data.py`, seeded, with elements in `[-128, 127]`
  - [ ] 1.5.1 Emit `gemm_data.h` with `const int32_t A_init[1024], B_init[1024]`
  - [ ] 1.5.2 Emit per-channel data `.mem` files using the `[row | channel | byte-in-line]` mapping (16-byte lines, 4 channels), with A at `0x0000`, B at `0x1000`, C zeroed at `0x2000`
  - [ ] 1.5.3 Emit an Expected-C hex file computed with `int32` wraparound
  - [ ] 1.5.4 Accept an assembled kernel binary and emit per-channel instruction `.mem` files plus `gemm_kernel.h` with `const uint32_t gpu_kernel[]`
  - [ ] 1.5.5 Add a self-check: map every address back from the channel files and confirm the round trip is the identity
  - _Requirements: 14.1, 14.2, 14.3, 10.4_
- [ ] 1.6 Write `Sw/makefile`, `Sw/link.ld` (with `.rodata` in ROM) and `Sw/start.s` for WSL, using the flags from Requirement 14.4. Add a disassembly check that fails the build on the mnemonics in Requirement 14.5, and a rule that converts `.bin` to the `instr.mem` format `memory.sv` reads
  - _Requirements: 14.4, 14.5, 14.8_

## Phase 2A: CPU track (LittleRISC-V, then little-soc)

- [ ] 2A.1 Add RV32M `mul` to `risc_v.sv`: decode to `ALUK = 10`, ALU case arm, and a sim-only `$error` for other M-extension funct3 values
  - _Requirements: 2.1, 2.2, 2.3, 2.4_
- [ ] 2A.2 Write `LittleRISC-V/Testbenches/tb_cpu_mul.sv` with a small assembled test program and a check against reference products, using the corner cases and forwarding cases in Requirement 2.5
  - _Requirements: 2.5_
- [ ] 2A.3 Narrow `mmio_controller.sv` to `mem_addr[15:12] == 4'h8`, and rerun the existing `mmio_tb` and `risc_v_tb`
  - _Requirements: 3.1, 3.2_
- [ ] 2A.4 Change the LittleRISC-V `Test/makefile` to `-march=rv32im`. Keep `-O0` for its existing demos, and rebuild them to confirm they still run
  - _Requirements: 1.3_
- [ ] 2A.5 Commit 2A.1-2A.4 in LittleRISC-V, then move the little-soc submodule pointer
  - _Requirements: 1.3, 1.4_
- [ ] 2A.6 Write `Sw/gemm_cpu.c`: copy `A_init` and `B_init` into D_MEM, write marker 0, run the i-j-k GEMM, write marker 1, park. Build it and inspect the disassembly for `mul` in the inner loop
  - _Requirements: 14.6, 14.8_
- [ ] 2A.7 Write `Testbenches/tb_cpu_gemm.sv`: run `gemm_cpu` on `complete_risc_v` with `GO = 1`, capture the marker stores in P0, compare D_MEM C against Expected-C, then report **measurement #1**
  - _Requirements: 15.1, 15.2_

## Phase 2B: GPU track (LittleGPU, then little-soc)

- [ ] 2B.1 Add `mul` to `decoder.sv` (`ALUK = 10` for `R_V` and `R_S` with `funct7 == 1`, `funct3 == 0`) and to `alu.sv`
  - _Requirements: 4.1, 4.2_
- [ ] 2B.2 Add `mul` and `s.mul` to `gpu_assembler.cpp`, and `MUL_V` and `MUL_S` to `tb_common_pkg::encode_instr`
  - _Requirements: 4.3, 4.4_
- [ ] 2B.3 Extend `tb_alu`, `tb_decoder` and `tb_gpu` with `mul` coverage, and rerun the full LittleGPU regression
  - _Requirements: 4.5, 4.6_
- [ ] 2B.4 Add the `busy` output to `axil_gpu_ctrl`
  - _Requirements: 5.7_
- [ ] 2B.5 Write `LittleGPU/Testbenches/tb_axil_gpu_ctrl.sv` with `axil_checker` bound, add it to the `run_tests.ps1` source map, and turn checker violations into counted failures
  - [ ] 2B.5.1 Register read/write and byte-strobe merge for every RW register, and constant ID and HW_CONFIG
  - [ ] 2B.5.2 START pulse width, BUSY, DONE sticky across many STATUS reads, CLEAR, CYCLES counting and freezing, and `busy`
  - [ ] 2B.5.3 `SLVERR` for START and config writes while busy, read-only writes, unmapped offsets, and ERR latching
  - [ ] 2B.5.4 AW-before-W, W-before-AW, same-cycle AW and W, B and R backpressure, back-to-back transactions, and checker coverage counters all nonzero
  - [ ] 2B.5.5 `kernel_done` held high during the START cycle is ignored
  - _Requirements: 5.1-5.9_
- [ ] 2B.6 Commit 2B.1-2B.5 in LittleGPU, then move the little-soc submodule pointer
  - _Requirements: 1.3, 1.4_
- [ ] 2B.7 Write `Src/gpu_mem_bank.sv` with read-first behavior, response hold, `a_ready` low while a response is parked, port B byte enables, `INIT_FILE`, and range assertions
  - _Requirements: 9.1-9.6_
- [ ] 2B.8 Write `Sw/gemm_kernel.asm` for the thread mapping in design.md section "GEMM thread mapping", assemble it, and feed the binary to `gen_gemm_data.py`
  - _Requirements: 14.6, 14.7_
- [ ] 2B.9 Write `Testbenches/tb_gpu_gemm.sv`: `gpu.sv` at SYNTH_Config with 4 data and 4 instruction `gpu_mem_bank` instances preloaded, a direct launch with 128 blocks of 2 warps, a comparison of C against Expected-C, and a report of **measurement #2**. Add a FIT_Config wrapper
  - _Requirements: 16.1-16.4_
- [ ] 2B.10 Optional: add handshake assertions on the `gpu.sv` memory ports in `tb_gpu_gemm`

## Phase 2C: SoC glue track (little-soc)

- [ ] 2C.1 Write `Src/soc_reset_bridge.sv`
  - _Requirements: 12.1, 12.2, 12.3_
- [ ] 2C.2 Write `Src/soc_addr_decode.sv` and the `soc_sel_t` type
  - _Requirements: 6.1, 6.2_
- [ ] 2C.3 Write `Src/axil_bridge.sv` with P0 issue, pending registers, `bready` and `rready` tied high, and `err_count`
  - _Requirements: 8.1-8.5_
- [ ] 2C.4 Write `Src/gpu_data_aperture.sv` and `Src/gpu_instr_aperture.sv`, with ownership gating, poison reads and the `violation` output
  - _Requirements: 10.1-10.3, 11.2_
- [ ] 2C.5 Write `Src/cycle_counter.sv`
  - _Requirements: 13.1-13.4_
- [ ] 2C.6 Write `Assertions/soc_sva.sv` with the decode, bus contract, ownership, reset and memory-range classes from design.md section "Assertions"
  - _Requirements: 6.3, 6.4, 6.5, 7.1-7.6, 8.4, 11.2, 11.3, 12.4, 12.5_
- [ ] 2C.7 Write `Testbenches/tb_soc_common.sv`: a CPU-bus driver task that reproduces P0/P1 timing with `D_CS`, `D_WE`, `D_ADDR` and `D_Mem_Bus`, plus result-comparison helpers
  - _Requirements: 7.1, 7.2_
- [ ] 2C.8 Write `Testbenches/tb_soc_mem.sv`, driving the glue modules through the bus driver
  - [ ] 2C.8.1 Decode: every region boundary, upper-bit aliasing, and one-hot over a sweep of addresses
  - [ ] 2C.8.2 Apertures: write/read round trip at every word of both windows, plus byte and halfword stores (P1)
  - [ ] 2C.8.3 Path equivalence: stage the generated GEMM image through the data aperture, then compare bank contents against banks preloaded from the `.mem` files (P2)
  - [ ] 2C.8.4 Ownership: with `gpu_owns_mem` forced high, writes are dropped, reads return poison, and `violation` fires (P4)
  - [ ] 2C.8.5 Bridge and counter: AXI reads land in P1, writes commit once, LO/HI atomic reads, and MARK snapshots
  - [ ] 2C.8.6 Reset bridge: async assert, release after `HOLD`, and both outputs released together
  - _Requirements: 6, 7, 8, 10, 11, 12, 13_

## Phase 3: Integration

- [ ] 3.1 Write `Src/soc_top.sv`: re-create `complete_risc_v`'s wiring, attach the decoder, bridge, `axil_gpu_ctrl`, apertures, banks, counter, reset bridge and `gpu.sv` at SYNTH_Config, drive the unmapped poison, and add the `DIV == 2` elaboration check
  - _Requirements: 6.3, 7.5, 11.1_
- [ ] 3.2 Write `Testbenches/tb_soc.sv` with `axil_checker` and `soc_sva` bound, `GO = 1`, and marker logging from `mark_valid`
  - _Requirements: 8.6, 18.5_
- [ ] 3.3 Bring up a trivial kernel end to end through upload, stage, launch, poll and readback
  - _Requirements: 17.1_
- [ ] 3.4 Run `gemm_cpu` on `soc_top` and check P11 against measurement #1
  - _Requirements: 15.3_
- [ ] 3.5 Write `Sw/gemm_host.c`: copy A and B into D_MEM, then write marker 0. Upload the kernel through `0xA000` and write marker 1. Stage A and B through `0xC000` and write marker 2. Write the config registers and START, then marker 3. Poll STATUS.DONE, then marker 4. Read C back, then marker 5. Read CYCLES, check STATUS.ERR is clear, and CLEAR
  - _Requirements: 14.8, 17.2_
- [ ] 3.6 Run `gemm_host` in `tb_soc`. Check C against Expected-C and the CPU result, then report **measurement #3** and the breakdown. Check P14 and P9
  - _Requirements: 17.2-17.6_
- [ ] 3.7 Fallback, only if 3.6 cannot pass: regenerate the data at 16x16 or 8x8 and report with the limitation stated
  - _Requirements: 17.7_

## Phase 4: Synthesis and writeup

- [ ] 4.1 Rerun the 9-config GPU-only sweep with `mul` included, with outputs under `$env:TEMP`
  - _Requirements: 19.1_
- [ ] 4.2 Synthesize the full SoC at SYNTH_Config and FIT_Config, and record utilization and WNS
  - _Requirements: 19.2, 19.3, 19.4_
- [ ] 4.3 Write the little-soc README: measurements with inclusions and exclusions, gap attribution, protocol mapping, omitted AXI features, utilization tables, and a comparison against design-time expectations
  - _Requirements: 20.1-20.5_
- [ ] 4.4 Update the LittleGPU and LittleRISC-V READMEs for `mul`, the AXI slave and the MMIO narrowing

## Stretch

- [ ] S.1 Basys 3 bitstream at FIT_Config with a reduced clock and a CPU multicycle constraint
- [ ] S.2 UART bootloader extended to target the GPU instruction aperture
- [ ] S.3 Second matrix size to show O(n²) staging versus O(n³) compute empirically
- [ ] S.4 PROD_Config simulation of the integrated SoC
