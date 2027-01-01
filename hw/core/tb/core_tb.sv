`timescale 1ns / 1ps
// ===========================================================================
// core_tb — streaming kHeavyHash core testbench
// ---------------------------------------------------------------------------
// The core streams nonces (nonce_ctr increments internally from the base nonce)
// through cshake1 -> matmul -> xor -> cshake2. This TB drives NUM_PHASES blocks
// and checks every streamed hash_out against the Python reference, matching each
// result by its nonce_out tag (so it is robust to fill latency / block seams).
//
// Phases (must match sim/gen_vectors.py):
//   0: block A, fresh matrix generation
//   1: block A again (cache-hit, matrix reused, new nonce base)
//   2: block B, new matrix generation (block switch)
// ===========================================================================
module core_tb;

    parameter int CSHAKE_STAGES = 24;   // forwarded to the DUT (override via -G)
    parameter int MATMUL_STAGES = 8;
    parameter bit CSHAKE_FOLDED = 1'b0; // fold both cSHAKE instances

    localparam int NVEC       = 32;
    localparam int NUM_PHASES = 3;
    localparam int WPH        = 6 + NVEC*4 + 4;  // 64-bit words per phase (+ target)
    localparam int TOTAL_W    = NUM_PHASES*WPH;

    logic         clk = 0;
    logic         rst;
    logic         start;
    logic [255:0] pre_pow_hash;
    logic [63:0]  timestamp;
    logic [63:0]  nonce;
    logic [255:0] target;
    logic [255:0] hash_out;
    logic [63:0]  nonce_out;
    logic         valid_out;
    logic         found;
    logic [63:0]  found_nonce;
    logic [7:0]   found_work_id;

    core #(
        .CSHAKE_STAGES(CSHAKE_STAGES),
        .MATMUL_STAGES(MATMUL_STAGES),
        .CSHAKE_FOLDED(CSHAKE_FOLDED)
    ) uut (
        .clk          (clk),
        .rst          (rst),
        .start        (start),
        .pre_pow_hash (pre_pow_hash),
        .timestamp    (timestamp),
        .nonce        (nonce),
        .target       (target),
        .hash_out     (hash_out),
        .nonce_out    (nonce_out),
        .valid_out    (valid_out),
        .found        (found),
        .found_nonce  (found_nonce),
        .found_work_id(found_work_id)
    );

    always #5 clk = ~clk;







    logic [63:0] mem [0:TOTAL_W-1];

    // Parsed per-phase data.
    logic [255:0] ph_pph  [0:NUM_PHASES-1];
    logic [63:0]  ph_ts   [0:NUM_PHASES-1];
    logic [63:0]  ph_base [0:NUM_PHASES-1];
    logic [255:0] ph_exp  [0:NUM_PHASES-1][0:NVEC-1];
    logic [255:0] ph_tgt  [0:NUM_PHASES-1];

    integer pass_count = 0;
    integer fail_count = 0;

    function automatic logic [255:0] rd256(input int off);
        rd256 = {mem[off+3], mem[off+2], mem[off+1], mem[off+0]};
    endfunction

    // Pulse `start` to load phase p's block/nonce/target. Does not wait for
    // or drain anything -- factored out so run_interrupt_test can fire a
    // second start before the first phase's checking loop would return.
    task automatic start_phase(input int p);
        begin
            @(negedge clk);
            start        = 1'b1;
            pre_pow_hash = ph_pph[p];
            timestamp    = ph_ts[p];
            nonce        = ph_base[p];
            target       = ph_tgt[p];
            @(negedge clk);
            start        = 1'b0;
        end
    endtask

    task automatic check_phase(input int p, input bit quiet = 1'b0);
        logic [NVEC-1:0] got;
        logic [NVEC-1:0] fnd;
        integer nchecked;
        integer guard;
        logic [63:0] rel;
        int ri, exp_pass, got_pass;
        logic e;
        begin
            got = '0; fnd = '0; nchecked = 0; guard = 0;

            while (nchecked < NVEC && guard < 60000) begin
                @(posedge clk);
                if (valid_out) begin
                    rel = nonce_out - ph_base[p];
                    if (rel < NVEC && !got[rel[$clog2(NVEC)-1:0]]) begin
                        ri = rel[$clog2(NVEC)-1:0];
                        got[ri] = 1'b1;
                        nchecked = nchecked + 1;
                        if (hash_out === ph_exp[p][ri]) pass_count = pass_count + 1;
                        else begin
                            fail_count = fail_count + 1;
                            $display("  FAIL phase %0d nonce %0d", p, nonce_out);
                            $display("    expected: %h", ph_exp[p][ri]);
                            $display("    got:      %h", hash_out);
                        end
                    end
                end
                if (found) begin
                    rel = found_nonce - ph_base[p];
                    if (rel < NVEC) fnd[rel[$clog2(NVEC)-1:0]] = 1'b1;
                end
                guard = guard + 1;
            end

            // Drain a few cycles to catch the last 'found' pulses.
            repeat (4) begin
                @(posedge clk);
                if (found) begin
                    rel = found_nonce - ph_base[p];
                    if (rel < NVEC) fnd[rel[$clog2(NVEC)-1:0]] = 1'b1;
                end
            end

            // Verify the found set matches (hash <= target).
            exp_pass = 0; got_pass = 0;
            for (int k = 0; k < NVEC; k = k + 1) begin
                e = (ph_exp[p][k] <= ph_tgt[p]);
                if (e)      exp_pass = exp_pass + 1;
                if (fnd[k]) got_pass = got_pass + 1;
                if (e === fnd[k]) pass_count = pass_count + 1;
                else begin
                    fail_count = fail_count + 1;
                    $display("  FOUND MISMATCH phase %0d nonce %0d exp=%0b got=%0b",
                             p, ph_base[p]+k, e, fnd[k]);
                end
            end

            if (nchecked < NVEC) begin
                $display("  TIMEOUT phase %0d: only %0d/%0d results", p, nchecked, NVEC);
                fail_count = fail_count + 1;
            end else if (!quiet) begin
                $display("  phase %0d done (%0d nonces, found %0d/%0d over target)",
                         p, NVEC, got_pass, exp_pass);
            end
        end
    endtask

    task automatic run_phase(input int p);
        begin
            start_phase(p);
            check_phase(p);
        end
    endtask

    // Fires `start` for p_old, waits just long enough for at most one
    // admission, then immediately fires `start` for p_new before p_old's
    // token could possibly have drained (critical under a folded build,
    // where a fold takes many cycles) -- and checks p_new as normal. This
    // exercises core.sv's admit_ctr/tag-FIFO admission scheme: p_old's
    // abandoned in-flight token must not corrupt p_new's nonce/work_id
    // tagging (the tag FIFO is deliberately NOT reset on `start`, so
    // p_old's real, stale valid_out still drains through it and is
    // rejected by the work_out==work_id staleness check).
    task automatic run_interrupt_test(input int p_old, input int p_new);
        begin
            start_phase(p_old);
            repeat (2) @(posedge clk);
            start_phase(p_new);
            check_phase(p_new);
        end
    endtask

    // START while the matrix of an earlier START is still being built: at
    // cycle `d` the core is generating, rank checking or rebuilding the matmul
    // tables. Only the newest job may be hashed, with its own matrix.
    //   fresh=1: reset first, so neither block's matrix is loaded
    //   fresh=0: p_new's matrix is the one loaded, p_old interrupts it
    task automatic run_restart_test(input int p_old, input int p_new,
                                    input int d, input bit fresh);
        integer fails_before;
        begin
            fails_before = fail_count;
            if (fresh) begin
                @(negedge clk) rst = 1'b1;
                repeat (3) @(negedge clk);
                rst = 1'b0;
            end
            start_phase(p_old);
            repeat (d) @(posedge clk);
            start_phase(p_new);
            check_phase(p_new, 1'b1);
            if (fail_count != fails_before)
                $display("  FAIL restart: start(%0d), +%0d cycles start(%0d), fresh=%0b",
                         p_old, d, p_new, fresh);
        end
    endtask

    // An all-zero pph never gives a full-rank matrix (xoshiro stays at zero),
    // so the job never produces a hash. The next START has to recover.
    task automatic run_zero_pph_test(input int p_next, input bit fresh);
        integer hashes;
        begin
            if (fresh) begin
                @(negedge clk) rst = 1'b1;
                repeat (3) @(negedge clk);
                rst = 1'b0;
            end
            start_phase(p_next);           // only for timestamp/target
            @(negedge clk);
            if (fresh) begin
                rst = 1'b1;
                repeat (3) @(negedge clk);
                rst = 1'b0;
                @(negedge clk);
            end
            start        = 1'b1;
            pre_pow_hash = '0;
            @(negedge clk);
            start        = 1'b0;
            repeat (100) @(posedge clk);   // let the previous job's hashes drain
            hashes = 0;
            repeat (5000) @(posedge clk) if (valid_out) hashes = hashes + 1;
            if (hashes == 0) pass_count = pass_count + 1;
            else begin
                fail_count = fail_count + 1;
                $display("  FAIL zero pph: %0d hashes without a valid matrix", hashes);
            end
            run_phase(p_next);
        end
    endtask

    // Edges of the build: generate (256), rank check (~140), table rebuild (1024)
    localparam int NUM_D = 18;
    localparam int RESTART_D [NUM_D] = '{0, 1, 2, 100, 253, 254, 255, 256, 257,
                                         300, 390, 400, 410, 900, 1410, 1420, 1430, 1440};

    integer p, i, off;
    initial begin
        $dumpfile("sim/core_tb.vcd");
        $dumpvars(0, core_tb);

        $readmemh("sim/expected_vectors.mem", mem);

        for (p = 0; p < NUM_PHASES; p = p + 1) begin
            off          = p*WPH;
            ph_pph[p]    = rd256(off);
            ph_ts[p]     = mem[off+4];
            ph_base[p]   = mem[off+5];
            for (i = 0; i < NVEC; i = i + 1)
                ph_exp[p][i] = rd256(off + 6 + i*4);
            ph_tgt[p] = rd256(off + 6 + NVEC*4);
        end

        rst          = 1'b1;
        start        = 1'b0;
        pre_pow_hash = '0;
        timestamp    = '0;
        nonce        = '0;
        target       = '0;

        repeat (3) @(posedge clk);
        #1 rst = 1'b0;
        @(posedge clk);

        for (p = 0; p < NUM_PHASES; p = p + 1)
            run_phase(p);

        $display("");
        $display("=== Interrupt test: start(1) then start(2) mid-flight ===");
        run_interrupt_test(1, 2);

        $dumpoff;   // the tests below are long, keep them out of the VCD
        $display("");
        $display("=== Restart test: start mid-build, %0d offsets ===", 2*NUM_D);
        for (i = 0; i < NUM_D; i = i + 1) begin
            run_restart_test(0, 2, RESTART_D[i], 1'b1);
            run_restart_test(0, 2, RESTART_D[i], 1'b0);
        end

        $display("");
        $display("=== Zero pph test ===");
        run_zero_pph_test(0, 1'b0);
        run_zero_pph_test(2, 1'b1);

        $display("");
        $display("=================================================");
        $display(" phases = %0d,  nonces/phase = %0d", NUM_PHASES, NVEC);
        $display(" %0d PASS, %0d FAIL", pass_count, fail_count);
        $display("=================================================");

        if (fail_count > 0)
            $fatal(1, "FAIL: %0d mismatch(es)", fail_count);
        else begin
            $display(" All %0d streamed hashes match the Python reference!",
                     pass_count);
            $finish;
        end
    end

    initial begin
        #5000000;
        $fatal(1, "FAIL: global timeout");
    end

endmodule
