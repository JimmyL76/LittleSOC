`timescale 1ns / 1ps
//////////////////////////////////////////////////////////////////////////////////
// tb_smoke
//
// Self-test for run_tests.ps1 and the submodule setup. It has no DUT.
// It checks that:
//   - the pinned LittleGPU packages (common_pkg, tb_common_pkg) compile and import
//   - the check counters and the summary line the runner parses behave as expected
// If this fails, fix the runner or the submodule pin before debugging any real test.
//////////////////////////////////////////////////////////////////////////////////

module tb_smoke;
    import common_pkg::*;
    import tb_common_pkg::*;

    initial begin
        reset_counters();

        check_true("smoke", "common_pkg DATA_WIDTH is 32", DATA_WIDTH == 32);
        check_true("smoke", "common_pkg INSTR_WIDTH is 32", INSTR_WIDTH == 32);
        check_true("smoke", "tb_common_pkg counted both checks", test_count == 2);

        report_summary();
        $finish;
    end
endmodule
