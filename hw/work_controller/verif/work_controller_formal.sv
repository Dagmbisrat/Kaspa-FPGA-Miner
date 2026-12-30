// Formal check for work_controller, written from docs/work_controller.md.
// Black box: only looks at the ports. The reference model below is how the
// register map is supposed to behave, and every output is checked against
// it on every cycle, for any input sequence (resets included).
//
// Found FIFO on overflow: a push while full is dropped (TODO.md #5 fix).
module work_controller_formal #(
    parameter int FOUND_DEPTH = 4
) (
    input  logic        clk,
    input  logic        rst,
    input  logic [7:0]  addr,
    input  logic [31:0] wdata,
    input  logic        we,
    input  logic        re,
    input  logic        found,
    input  logic [63:0] found_nonce,
    input  logic [7:0]  found_work_id
);

    logic [31:0]  rdata;
    logic         start;
    logic [255:0] pre_pow_hash, target;
    logic [63:0]  timestamp, nonce;

    work_controller #(.FOUND_DEPTH(FOUND_DEPTH)) dut (
        .clk, .rst, .addr, .wdata, .we, .re, .rdata,
        .start, .pre_pow_hash, .timestamp, .nonce, .target,
        .found, .found_nonce, .found_work_id
    );

    // ---- Register map (docs/work_controller.md section 3) ----
    localparam logic [7:0] A_CTRL   = 8'h00, A_STATUS = 8'h04,
                           A_PPH0   = 8'h08, A_TS0    = 8'h28,
                           A_TGT0   = 8'h30, A_NONCE0 = 8'h50,
                           A_FNONCE0 = 8'h58, A_FNONCE1 = 8'h5C,
                           A_FWORKID = 8'h60, A_FCOUNT  = 8'h64;

    // ---- Reference model ----
    logic [31:0] m_pph [0:7];
    logic [31:0] m_ts  [0:1];
    logic [31:0] m_tgt [0:7];
    logic [31:0] m_nb  [0:1];

    // Found FIFO as a plain queue, q[0] = oldest
    localparam int CW = $clog2(FOUND_DEPTH + 1);
    logic [71:0]   q [0:FOUND_DEPTH-1];   // {work_id, nonce}
    logic [CW-1:0] cnt;
    logic [31:0]   last_hi;               // FOUND_NONCE1 of the last pop
    logic [7:0]    last_wid;              // FOUND_WORKID of the last pop

    logic [31:0] exp_rdata;
    logic        check_rdata;

    // Word index of a job register address, -1 if not one
    function automatic int widx(input logic [7:0] a, input logic [7:0] base, input int n);
        if (a >= base && a < base + 8'(4*n) && a[1:0] == 2'b00) return int'((a - base) >> 2);
        return -1;
    endfunction

    logic pop, push;
    assign pop  = re && addr == A_FNONCE0 && cnt != 0;
    assign push = found && (cnt != CW'(FOUND_DEPTH) || pop);

    // Value a read of `addr` should return, from the state before this edge
    logic [31:0] read_val;
    always_comb begin
        read_val = 32'b0;
        if (widx(addr, A_PPH0, 8) >= 0)        read_val = m_pph[widx(addr, A_PPH0, 8)];
        else if (widx(addr, A_TS0, 2) >= 0)    read_val = m_ts[widx(addr, A_TS0, 2)];
        else if (widx(addr, A_TGT0, 8) >= 0)   read_val = m_tgt[widx(addr, A_TGT0, 8)];
        else if (widx(addr, A_NONCE0, 2) >= 0) read_val = m_nb[widx(addr, A_NONCE0, 2)];
        else case (addr)
            A_STATUS:  read_val = {30'b0, cnt != 0, 1'b0};
            A_FCOUNT:  read_val = 32'(cnt);
            A_FNONCE0: read_val = (cnt != 0) ? q[0][31:0] : 32'b0;
            A_FNONCE1: read_val = last_hi;
            A_FWORKID: read_val = {24'b0, last_wid};
            default:   read_val = 32'b0;
        endcase
    end

    always_ff @(posedge clk) begin
        if (rst) begin
            for (int i = 0; i < 8; i++) begin m_pph[i] <= '0; m_tgt[i] <= '0; end
            for (int i = 0; i < 2; i++) begin m_ts[i]  <= '0; m_nb[i]  <= '0; end
            cnt         <= '0;
            last_hi     <= '0;
            last_wid    <= '0;
            check_rdata <= 1'b0;
            exp_rdata   <= '0;
        end else begin
            if (we) begin
                if (widx(addr, A_PPH0, 8) >= 0)   m_pph[widx(addr, A_PPH0, 8)]   <= wdata;
                if (widx(addr, A_TS0, 2) >= 0)    m_ts[widx(addr, A_TS0, 2)]     <= wdata;
                if (widx(addr, A_TGT0, 8) >= 0)   m_tgt[widx(addr, A_TGT0, 8)]   <= wdata;
                if (widx(addr, A_NONCE0, 2) >= 0) m_nb[widx(addr, A_NONCE0, 2)]  <= wdata;
            end

            // rdata is valid the cycle after re, and holds otherwise
            check_rdata <= re || check_rdata;
            if (re) exp_rdata <= read_val;
            if (pop) begin
                last_hi  <= q[0][63:32];
                last_wid <= q[0][71:64];
            end

            // Queue: pop from the front, push to the back
            for (int i = 0; i < FOUND_DEPTH; i++) begin
                logic [CW:0] src;
                src = (CW+1)'(i) + (pop ? 1 : 0);
                if (push && src == (CW+1)'(cnt)) q[i] <= {found_work_id, found_nonce};
                else if (pop && src < (CW+1)'(FOUND_DEPTH)) q[i] <= q[src[CW-1:0]];
            end
            cnt <= cnt + CW'(push) - CW'(pop);
        end
    end

    // ---- Checks ----
    logic past_valid = 1'b0;
    always_ff @(posedge clk) past_valid <= 1'b1;

    // Start in reset
    always_comb if (!past_valid) assume (rst);

    always_ff @(posedge clk) begin
        if (past_valid && !rst) begin
            assert (start == (we && addr == A_CTRL && wdata[0]));
            assert (pre_pow_hash == {m_pph[7], m_pph[6], m_pph[5], m_pph[4],
                                     m_pph[3], m_pph[2], m_pph[1], m_pph[0]});
            assert (target == {m_tgt[7], m_tgt[6], m_tgt[5], m_tgt[4],
                               m_tgt[3], m_tgt[2], m_tgt[1], m_tgt[0]});
            assert (timestamp == {m_ts[1], m_ts[0]});
            assert (nonce == {m_nb[1], m_nb[0]});
            if (check_rdata) assert (rdata == exp_rdata);
        end
    end

endmodule
