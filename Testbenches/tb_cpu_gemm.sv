`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// tb_cpu_gemm
//
// Measurement #1: gemm_cpu on the LittleRISC-V CPU alone.
//
// The runner copies the program image Sw/Build/gemm_cpu.mem into this test's
// directory as instr.mem, and Src/InitMem/expected_c.mem next to it.
//
// A store to 0x9108 is a timestamp marker. The CPU's address map has nothing at
// 0x9108 yet, so the store has no effect on the hardware. The testbench watches the
// memory stage and records the SoC cycle at which the store commits, which is the
// edge that ends the first phase (P0) of that CPU cycle.
//
//   measurement #1 = marker 1 - marker 0, in SoC cycles (100 MHz clock cycles)
//
// Methodology rule 1: no cycle count is printed until C matches expected_c.mem
// element by element.
//////////////////////////////////////////////////////////////////////////////////

module tb_cpu_gemm;
    localparam int N = 32;
    localparam logic [31:0] MARK_ADDR = 32'h0000_9108;
    localparam int C_RAM_INDEX = (32'h6000 - 32'h4000) / 4;     // word index of C[0] in D_MEM
    localparam longint WATCHDOG_CYCLES = 20_000_000;

    logic CLK;
    logic btnL, btnR, btnU, btnD;
    logic [2:0] sw;
    logic rx_external, tx_external;
    logic [15:0] led;
    logic [6:0] sseg;
    logic [3:0] an;

    complete_risc_v dut (.*);

    int test_count = 0, pass_count = 0, fail_count = 0;
    task automatic check(input string name, input bit cond);
        test_count++;
        if (cond) pass_count++;
        else begin
            fail_count++;
            $display("[FAIL] %s", name);
        end
    endtask

    logic [31:0] expected [N*N];

    // ---- soc cycle counter and marker capture ----
    longint soc_cycle = 0;
    longint marker_cycle [16];
    bit     marker_seen  [16];
    longint retired_at_marker [16];
    longint retired = 0;
    int     marker_stores = 0;

    always @(posedge CLK) begin
        soc_cycle <= soc_cycle + 1;
        // an instruction retires when a valid one reaches writeback on a cpu cycle edge
        // no reset term here: RST is X in this design until the debug controller drives it, and X in an if is false
        if (dut.clk_cpu && dut.CPU.writeback.valid) retired <= retired + 1;
        // memory stage: valid store to the marker address, in the first phase of the cpu cycle
        if (dut.CPU.D_CS && (|dut.CPU.D_WE) && (dut.CPU.D_ADDR == MARK_ADDR) && !dut.clk_cpu) begin
            automatic int id = int'(dut.D_Mem_Bus[3:0]);
            marker_stores++;
            if (!marker_seen[id]) begin
                marker_seen[id]          = 1'b1;
                marker_cycle[id]         = soc_cycle;
                retired_at_marker[id]    = retired;
            end
        end
    end

    initial begin CLK = 1'b0; forever #5 CLK = ~CLK; end

    initial begin
        for (int i = 0; i < 16; i++) begin marker_seen[i] = 1'b0; marker_cycle[i] = 0; retired_at_marker[i] = 0; end
        btnL = 0; btnR = 0; btnU = 0; btnD = 0;
        rx_external = 1'b1;
        sw = 3'b011;                                            // reset high, GO high
        $readmemh("expected_c.mem", expected);
        #49;
        sw = 3'b010;                                            // release reset

        // a plain loop, not fork/join_any with disable: that construct crashes xelab in Vivado 2025.2
        begin : wait_blk
            longint waited;
            waited = 0;
            while (!marker_seen[1] && waited < WATCHDOG_CYCLES) begin
                @(posedge CLK);
                waited++;
            end
            if (!marker_seen[1]) begin
                $display("[FATAL] gemm_cpu did not reach marker 1 within %0d SoC cycles (marker 0 seen: %0b)", WATCHDOG_CYCLES, marker_seen[0]);
                $display("  Result:      1 TESTS FAILED");
                $finish;
            end
            repeat (40) @(posedge CLK);                         // let the last stores of C settle
        end

        check("marker 0 was written", marker_seen[0]);
        check("marker 1 was written", marker_seen[1]);
        check("each marker was written exactly once", marker_stores == 2);
        check("marker 1 is after marker 0", marker_cycle[1] > marker_cycle[0]);

        // correctness gate: every element of C must match before any cycle count is reported
        begin
            int mismatches = 0;
            for (int idx = 0; idx < N * N; idx++) begin
                automatic logic [31:0] got = dut.D_MEM.RAM[C_RAM_INDEX + idx];
                if (got !== expected[idx]) begin
                    mismatches++;
                    if (mismatches <= 5)
                        $display("[FAIL] C[%0d][%0d]: expected 0x%08h (%0d), got 0x%08h (%0d)",
                                 idx / N, idx % N, expected[idx], $signed(expected[idx]), got, $signed(got));
                end
                check($sformatf("C[%0d][%0d] matches expected_c.mem", idx / N, idx % N), got === expected[idx]);
            end
            if (mismatches == 0) begin
                longint cycles = marker_cycle[1] - marker_cycle[0];
                longint instrs = retired_at_marker[1] - retired_at_marker[0];
                $display("");
                $display("MEASUREMENT #1  gemm_cpu (32x32 int32, -O2, hardware mul)");
                $display("  SoC cycles, marker 1 - marker 0 : %0d", cycles);
                $display("  CPU cycles (2 SoC cycles each)  : %0d", cycles / 2);
                $display("  instructions retired in between : %0d", instrs);
                $display("  CPI                             : %0d.%02d", (cycles / 2) / instrs, ((cycles / 2) * 100 / instrs) % 100);
                $display("  multiply-accumulates            : %0d  -> %0d.%01d SoC cycles per MAC", N * N * N, cycles / (N * N * N), (cycles * 10 / (N * N * N)) % 10);
                $display("  marker 0 at SoC cycle %0d, marker 1 at SoC cycle %0d", marker_cycle[0], marker_cycle[1]);
            end else begin
                $display("C does not match, so no cycle count is reported (%0d of %0d elements wrong)", mismatches, N * N);
            end
        end

        $display("========================================");
        $display("Test Summary:");
        $display("  Total Tests: %0d", test_count);
        $display("  Passed:      %0d", pass_count);
        $display("  Failed:      %0d", fail_count);
        if (fail_count == 0) $display("  Result:      ALL TESTS PASSED");
        else                 $display("  Result:      %0d TESTS FAILED", fail_count);
        $display("========================================");
        $finish;
    end
endmodule
