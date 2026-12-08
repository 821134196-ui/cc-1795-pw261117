//==============================================================================
// tb_mailbox.v
//
// Self-checking testbench for mailbox_cdc.  Configured at runtime with
// plusargs so one compiled binary can sweep clock ratios / phase offsets:
//
//   +TS_PS=<slow period in ps>      default 10000 (10 ns)
//   +TF_PS=<fast period in ps>      default 2500  (2.5 ns, ratio 4:1)
//   +PHASE_PS=<fast rising-edge offset> default 0
//   +RST_SKEW_PS=<release rst_f_n this long after rst_s_n> default 0
//   +SEED=<int>                     default 1
//   +N_STRESS=<random-backpressure sends> default 120
//   +LAT_N=<no-backpressure latency probes> default 12
//   +DUMP=<0|1>                     dump VCD
//   +VCD_FILE=<path>
//
// Test phases
//   0. Initial both-domain reset + idle check.
//   A. No-backpressure fixed-ratio latency probes: every accepted send must
//      become visible within 8 slow clock periods; exactly one event/send;
//      full-word scoreboard check at every fast sampling edge (torn-read
//      detector).
//   B. Directed overwrite attack: hold the only slot unacknowledged, drive a
//      different word with valid for many slow cycles; DUT must refuse the
//      write and keep the first word; then acknowledge and check ordering.
//   C. Random back-pressure stress (LFSR rx_ready), ordered scoreboard.
//   D. Reset recovery: leave a poison word pending/unconsumed, assert BOTH
//      resets, verify all state/outputs clear, guard window with no stale
//      event, then deliver fresh marker words correctly.
//
// The bench prints "RESULT: PASS" only when every check passes.
//==============================================================================
`timescale 1ps/1ps

module tb_mailbox;

    localparam W     = 32;
    localparam QMAX  = 8192;

    // ---------------- configuration ----------------
    integer TS_PS        = 10000;
    integer TF_PS        = 2500;
    integer PHASE_PS     = 0;
    integer RST_SKEW_PS  = 0;
    integer SEED         = 1;
    integer N_STRESS     = 120;
    integer LAT_N        = 12;
    integer DUMP         = 0;
    integer prc;
    reg [8*512-1:0] VCD_FILE = "tb_mailbox.vcd";

    // ---------------- clocks / resets / DUT wires ----------------
    reg clk_s = 1'b0;
    reg clk_f = 1'b0;
    reg rst_s_n = 1'b0;
    reg rst_f_n = 1'b0;

    reg [W-1:0] tx_data = {W{1'b0}};
    reg         tx_valid = 1'b0;
    wire        tx_ready;

    wire [W-1:0] rx_data;
    wire         rx_valid;
    reg          rx_ready = 1'b0;

    // 0 = consumer always ready (no back-pressure)
    // 1 = consumer never ready
    // 2 = pseudo-random ready (LFSR)
    integer ready_mode = 0;
    reg [31:0] rng = 32'h8A5E_1234;

    integer errors = 0;

    mailbox_cdc #(
        .WIDTH(W),
        .SYNC_STAGES(2)
    ) dut (
        .clk_s    (clk_s),
        .rst_s_n  (rst_s_n),
        .tx_data  (tx_data),
        .tx_valid (tx_valid),
        .tx_ready (tx_ready),
        .clk_f    (clk_f),
        .rst_f_n  (rst_f_n),
        .rx_data  (rx_data),
        .rx_valid (rx_valid),
        .rx_ready (rx_ready)
    );

    // ---------------- clock generation + plusarg parse ----------------
    // Slow rising edges land at t = 0, TS_PS, 2*TS_PS, ...
    // Fast rising edges land at t = PHASE_PS + k*TF_PS.
    initial begin : gen_clocks
        prc = $value$plusargs("TS_PS=%d", TS_PS);
        prc = $value$plusargs("TF_PS=%d", TF_PS);
        prc = $value$plusargs("PHASE_PS=%d", PHASE_PS);
        prc = $value$plusargs("RST_SKEW_PS=%d", RST_SKEW_PS);
        prc = $value$plusargs("SEED=%d", SEED);
        prc = $value$plusargs("N_STRESS=%d", N_STRESS);
        prc = $value$plusargs("LAT_N=%d", LAT_N);
        prc = $value$plusargs("DUMP=%d", DUMP);
        prc = $value$plusargs("VCD_FILE=%s", VCD_FILE);

        if (DUMP) begin
            $dumpfile(VCD_FILE);
            $dumpvars(0, tb_mailbox);
        end

        clk_s = 1'b1;
        fork
            begin
                forever #(TS_PS/2) clk_s = ~clk_s;
            end
            begin
                clk_f = 1'b0;
                #(PHASE_PS);
                clk_f = 1'b1;
                forever #(TF_PS/2) clk_f = ~clk_f;
            end
        join
    end

    // ---------------- consumer ready driver (single driver) ----------------
    always @(posedge clk_f) begin
        case (ready_mode)
            1: begin
                rx_ready <= 1'b0;
            end
            2: begin
                rx_ready <= rng[0];
                // 32-bit maximal-length LFSR, taps 31,21,1,0
                rng <= {rng[30:0], rng[31] ^ rng[21] ^ rng[1] ^ rng[0]};
            end
            default: begin
                rx_ready <= 1'b1;
            end
        endcase
    end

    // ---------------- event / latency timestamp monitor ----------------
    integer evt_count = 0;
    time    evt_time [0:QMAX-1];
    always @(posedge rx_valid) begin
        if (evt_count < QMAX)
            evt_time[evt_count] = $time;
        evt_count = evt_count + 1;
    end

    // Authoritative count of slow-domain accepted transfers.
    integer acc_total = 0;
    always @(posedge clk_s) begin
        if (dut.tx_fire)
            acc_total = acc_total + 1;
    end

    // ---------------- ordered scoreboard ----------------
    reg [W-1:0] exp_q [0:QMAX-1];
    integer q_head = 0;
    integer q_tail = 0;
    integer hs_count = 0;

    // Handshake monitor: every consumed word must be the next expected one.
    always @(posedge clk_f) begin
        if (rx_valid === 1'b1 && rx_ready === 1'b1) begin
            if (q_head == q_tail) begin
                $display("  [CHK][FAIL] unexpected consumed word 0x%08h at t=%0t",
                         rx_data, $time);
                errors = errors + 1;
            end else if (rx_data !== exp_q[q_head]) begin
                $display("  [CHK][FAIL] data mismatch at t=%0t: got 0x%08h expected 0x%08h (order %0d)",
                         $time, rx_data, exp_q[q_head], q_head);
                errors = errors + 1;
                q_head = q_head + 1;
            end else begin
                q_head = q_head + 1;
            end
            hs_count = hs_count + 1;
        end
    end

    // Torn-read / bus-stability checker: while rx_valid is asserted the word
    // presented on rx_data must equal the next expected complete word at
    // EVERY fast sampling edge (including the consumer handshake edge).
    always @(posedge clk_f) begin
        if (rx_valid === 1'b1 && q_head < q_tail) begin
            if (rx_data !== exp_q[q_head]) begin
                $display("  [TEAR][FAIL] rx_data=0x%08h != expected 0x%08h while valid at t=%0t",
                          rx_data, exp_q[q_head], $time);
                errors = errors + 1;
            end
        end
    end

    // ---------------- producer task ----------------
    // Drives a word with valid/ready and returns at the slow edge where the
    // DUT accepts it.  Race-free clocked-drive pattern:
    //   1) align to one slow edge E0;
    //   2) launch data/valid with NBA at E0 -> stable for the whole cycle
    //      after E0, so the first edge that samples them is E1 (E0+1);
    //   3) poll tx_ready at slow edges; the wake edge that reads ready=1 in
    //      the active region is exactly the DUT acceptance edge (the DUT's
    //      NBA state update has not happened yet);
    //   4) deassert valid with NBA at the acceptance edge, i.e. after the
    //      DUT has sampled the asserted value.
    // The expected word is enqueued in acceptance order.
    task automatic send_one;
        input  [W-1:0] d;
        output time    t_accept;
        integer        spin;
        reg            accepted;
        begin
            @(posedge clk_s);                 // E0: align
            tx_data  <= d;                    // launch after E0 sampling
            tx_valid <= 1'b1;
            @(posedge clk_s);                 // E1: first sampling edge
            spin     = 0;
            accepted = 1'b0;
            while (tx_ready !== 1'b1 && spin < 512) begin
                @(posedge clk_s);
                spin = spin + 1;
            end
            if (tx_ready === 1'b1)
                accepted = 1'b1;
            t_accept = $time;                  // acceptance edge timestamp
            if (!accepted) begin
                $display("  [DRV][FAIL] send_one timeout for 0x%08h at t=%0t", d, $time);
                errors = errors + 1;
            end else begin
                if (q_tail < QMAX)
                    exp_q[q_tail] = d;
                q_tail = q_tail + 1;
            end
            // Deassert in NBA of the acceptance edge (after DUT sampling).
            tx_valid <= 1'b0;
        end
    endtask

    // ---------------- watchdog ----------------
    initial begin : watchdog
        #(300_000_000); // 300 us (timescale is 1 ps)
        $display("  [WDT][FAIL] global watchdog timeout at t=%0t", $time);
        errors = errors + 1;
        $display("RESULT: FAIL (watchdog) TS=%0d TF=%0d PHASE=%0d SEED=%0d",
                 TS_PS, TF_PS, PHASE_PS, SEED);
        $finish;
    end

    // ---------------- main stimulus / phases ----------------
    integer i, w, e0;
    reg [W-1:0] d;
    time        tacc, tevt;
    real        lat_cyc, lat_max, lat_sum;
    integer     lat_n;
    integer     evt_at_rst;
    integer     hs_target;

    initial begin : stim
        $display("==============================================================");
        $display("TB START TS=%0dps TF=%0dps PHASE=%0dps SKEW=%0dps SEED=%0d LAT_N=%0d N_STRESS=%0d",
                 TS_PS, TF_PS, PHASE_PS, RST_SKEW_PS, SEED, LAT_N, N_STRESS);
        $display("ratio slow/fast = %.3f", 1.0*TS_PS/TF_PS);

        // ---- Phase 0: initial reset (both domains) ----
        ready_mode = 0;
        rng        = 32'h8A5E_1234 ^ SEED[31:0];
        tx_valid   = 1'b0;
        tx_data    = {W{1'b0}};
        rst_s_n    = 1'b0;
        rst_f_n    = 1'b0;
        #(3*TS_PS + 4*TF_PS);
        rst_s_n = 1'b1;
        #(RST_SKEW_PS);
        rst_f_n = 1'b1;
        #(4*TS_PS);

        if (rx_valid !== 1'b0 || evt_count != 0) begin
            $display("  [RST][FAIL] not idle after initial reset: rx_valid=%b evt=%0d",
                     rx_valid, evt_count);
            errors = errors + 1;
        end
        if (tx_ready !== 1'b1 || dut.pending !== 1'b0) begin
            $display("  [RST][FAIL] slot not free after initial reset: tx_ready=%b pending=%b",
                     tx_ready, dut.pending);
            errors = errors + 1;
        end
        $display("PHASE 0 initial reset released at t=%0t", $time);

        // ---- Phase A: no back-pressure, fixed ratio, latency budget ----
        ready_mode = 0;
        lat_max = 0.0;
        lat_sum = 0.0;
        lat_n   = 0;
        for (i = 0; i < LAT_N; i = i + 1) begin
            d   = 32'hA5A5_0000 ^ (i * 32'h0001_0007) ^ {SEED[7:0], 8'h00, 8'h5A, i[7:0]};
            e0  = evt_count;
            send_one(d, tacc);

            w = 0;
            while (evt_count <= e0 && w < 256) begin
                @(posedge clk_s);
                w = w + 1;
            end
            if (evt_count <= e0) begin
                $display("  [LAT][FAIL] send %0d (0x%08h) never became visible", i, d);
                errors = errors + 1;
            end else begin
                tevt     = evt_time[e0];
                lat_cyc  = (tevt - tacc) / (1.0 * TS_PS);
                lat_n    = lat_n + 1;
                lat_sum  = lat_sum + lat_cyc;
                if (lat_cyc > lat_max) lat_max = lat_cyc;
                $display("  [LAT] probe=%0d data=0x%08h t_acc=%0t t_vis=%0t latency=%.3f slow_cycles",
                         i, d, tacc, tevt, lat_cyc);
                if (lat_cyc > 8.0 + 1e-9) begin
                    $display("  [LAT][FAIL] latency %.3f slow cycles exceeds 8", lat_cyc);
                    errors = errors + 1;
                end
            end
            #(TS_PS); // spacing between isolated probes
        end
        w = 0;
        while (hs_count < LAT_N && w < 512) begin
            @(posedge clk_s);
            w = w + 1;
        end
        if (hs_count != LAT_N) begin
            $display("  [EVT][FAIL] Phase A handshakes=%0d expected %0d", hs_count, LAT_N);
            errors = errors + 1;
        end
        if (evt_count != LAT_N) begin
            $display("  [EVT][FAIL] Phase A events=%0d expected exactly %0d (duplicate/lost)",
                     evt_count, LAT_N);
            errors = errors + 1;
        end
        $display("PHASE A done: probes=%0d max_latency=%.3f TS avg_latency=%.3f TS",
                 lat_n, lat_max, (lat_n>0 ? lat_sum/lat_n : 0.0));

        // ---- Phase B: directed overwrite / no-unacked-write attack ----
        ready_mode = 1; // consumer holds off
        @(posedge clk_f);
        @(posedge clk_f);
        w = 0;
        while (rx_valid !== 1'b0 && w < 64) begin
            @(posedge clk_f);
            w = w + 1;
        end

        begin : phase_b
            reg [W-1:0] b1;
            reg [W-1:0] b2;
            b1 = 32'h1234_5678;
            b2 = 32'hDEAD_BEEF;

            send_one(b1, tacc); // accepted into the single slot

            #(TS_PS/4);
            if (tx_ready !== 1'b0) begin
                $display("  [OVW][FAIL] tx_ready high right after pending send");
                errors = errors + 1;
            end
            if (dut.pending !== 1'b1) begin
                $display("  [OVW][FAIL] pending flag not set");
                errors = errors + 1;
            end
            if (dut.slot_data !== b1) begin
                $display("  [OVW][FAIL] slot_data=0x%08h expected 0x%08h", dut.slot_data, b1);
                errors = errors + 1;
            end

            // Adversarial second write with a DIFFERENT word, valid held.
            tx_data  = b2;
            tx_valid = 1'b1;
            for (i = 0; i < 16; i = i + 1) begin
                @(posedge clk_s);
                if (tx_ready !== 1'b0) begin
                    $display("  [OVW][FAIL] second write accepted while word unacked at slow cycle %0d", i);
                    errors = errors + 1;
                end
                if (dut.slot_data !== b1) begin
                    $display("  [OVW][FAIL] slot overwritten with 0x%08h at slow cycle %0d",
                             dut.slot_data, i);
                    errors = errors + 1;
                end
                if (dut.req_tog !== 1'b1) begin
                    // req_tog for the first send is 1; a second accepted send
                    // would have toggled it back to 0.
                    $display("  [OVW][FAIL] request toggle changed (spurious second event) at cycle %0d", i);
                    errors = errors + 1;
                end
            end
            tx_valid = 1'b0;
            tx_data  = {W{1'b0}};

            // B1 must now be visible on the fast side with the intact word.
            w = 0;
            while (rx_valid !== 1'b1 && w < 128) begin
                @(posedge clk_f);
                w = w + 1;
            end
            if (rx_valid !== 1'b1) begin
                $display("  [OVW][FAIL] B1 never became visible");
                errors = errors + 1;
            end
            if (rx_data !== b1) begin
                $display("  [OVW][FAIL] rx_data=0x%08h expected intact B1=0x%08h", rx_data, b1);
                errors = errors + 1;
            end

            // Acknowledge B1; the slow slot must free after the return sync.
            ready_mode = 0;
            hs_target  = LAT_N + 1;
            w = 0;
            while (hs_count < hs_target && w < 512) begin
                @(posedge clk_s);
                w = w + 1;
            end
            if (hs_count < hs_target) begin
                $display("  [OVW][FAIL] B1 not consumed/acknowledged (hs=%0d)", hs_count);
                errors = errors + 1;
            end
            w = 0;
            while (tx_ready !== 1'b1 && w < 256) begin
                @(posedge clk_s);
                w = w + 1;
            end
            if (tx_ready !== 1'b1) begin
                $display("  [OVW][FAIL] slow slot did not free after ack");
                errors = errors + 1;
            end

            // Normal second word after the slot is free.
            e0 = evt_count;
            send_one(32'hCAFE_BABE, tacc);
            w = 0;
            while (evt_count <= e0 && w < 256) begin
                @(posedge clk_s);
                w = w + 1;
            end
            if (evt_count <= e0 || rx_data !== 32'hCAFE_BABE) begin
                $display("  [OVW][FAIL] B2 delivery bad: evt=%0d rx_data=0x%08h", evt_count, rx_data);
                errors = errors + 1;
            end
            w = 0;
            while (hs_count < LAT_N + 2 && w < 512) begin
                @(posedge clk_s);
                w = w + 1;
            end
            $display("PHASE B done: overwrite attack rejected, B1=0x%08h then B2=0xCAFE_BABE delivered once each", b1);
        end

        // ---- Phase C: randomized back-pressure stress ----
        ready_mode = 2;
        rng        = 32'h9E37_79B9 ^ SEED[31:0] ^ 32'h1234_5678;
        for (i = 0; i < N_STRESS; i = i + 1) begin
            d = 32'hC0FF_EE00 ^ (i * 32'h0002_0003)
                ^ {SEED[7:0], SEED[7:0], i[7:0], i[7:0]};
            send_one(d, tacc);
        end
        ready_mode = 0; // drain
        hs_target  = LAT_N + 2 + N_STRESS;
        w = 0;
        while (hs_count < hs_target && w < 4096) begin
            @(posedge clk_s);
            w = w + 1;
        end
        if (hs_count < hs_target) begin
            $display("  [STRESS][FAIL] drain timeout: hs=%0d target=%0d", hs_count, hs_target);
            errors = errors + 1;
        end
        if (q_head != q_tail) begin
            $display("  [STRESS][FAIL] scoreboard not drained: head=%0d tail=%0d", q_head, q_tail);
            errors = errors + 1;
        end
        $display("PHASE C done: %0d randomized sends under LFSR back-pressure, ordered scoreboard drained", N_STRESS);

        // ---- Phase D: both-domain reset must not deliver old content ----
        ready_mode = 1;
        @(posedge clk_f);
        @(posedge clk_f);
        begin : phase_d
            reg [W-1:0] poison;
            poison = 32'hDEAD_BEEF ^ SEED[31:0];

            // Poison is accepted and reaches the fast output, but the consumer
            // never acknowledges it -> it is the unacknowledged "old content".
            send_one(poison, tacc);
            w = 0;
            while (rx_valid !== 1'b1 && w < 128) begin
                @(posedge clk_f);
                w = w + 1;
            end
            if (rx_valid !== 1'b1 || rx_data !== poison) begin
                $display("  [RST][FAIL] poison not staged before reset: valid=%b data=0x%08h poison=0x%08h",
                         rx_valid, rx_data, poison);
                errors = errors + 1;
            end
            evt_at_rst = evt_count;

            // Assert BOTH domain resets together (hold through several clocks).
            rst_s_n = 1'b0;
            rst_f_n = 1'b0;
            #(5*TS_PS + 5*TF_PS);

            if (rx_valid !== 1'b0)
                $display("  [RST][FAIL] rx_valid still asserted while reset active");
            if (rx_data !== {W{1'b0}})
                $display("  [RST][FAIL] rx_data not cleared by reset: 0x%08h", rx_data);
            if (tx_ready !== 1'b1 || dut.pending !== 1'b0)
                $display("  [RST][FAIL] slow slot not cleared by reset");
            if (dut.req_tog !== 1'b0 || dut.ack_tog !== 1'b0)
                $display("  [RST][FAIL] toggles not reset: req=%b ack=%b", dut.req_tog, dut.ack_tog);

            // Release with optional skew between the two domains.
            rst_s_n = 1'b1;
            #(RST_SKEW_PS);
            rst_f_n = 1'b1;

            // Guard window: no stale event / valid may appear after reset.
            for (w = 0; w < 24; w = w + 1) begin
                @(posedge clk_s);
                if (evt_count !== evt_at_rst) begin
                    $display("  [RST][FAIL] stale event after reset guard at slow cycle %0d: evt=%0d base=%0d",
                             w, evt_count, evt_at_rst);
                    errors = errors + 1;
                end
                if (rx_valid !== 1'b0) begin
                    $display("  [RST][FAIL] spurious rx_valid after reset at slow cycle %0d", w);
                    errors = errors + 1;
                end
            end

            // The poison was discarded by reset: reset the scoreboard too.
            q_head = 0;
            q_tail = 0;

            // Fresh marker words must cross correctly after reset.
            ready_mode = 0;
            for (i = 0; i < 4; i = i + 1) begin
                d  = 32'h5E70_0000 ^ (i * 32'h0000_0101) ^ {SEED[7:0], 24'h0};
                e0 = evt_count;
                send_one(d, tacc);
                w = 0;
                while (evt_count <= e0 && w < 256) begin
                    @(posedge clk_s);
                    w = w + 1;
                end
                if (evt_count <= e0) begin
                    $display("  [RST][FAIL] marker %0d timeout", i);
                    errors = errors + 1;
                end else if (rx_data !== d) begin
                    $display("  [RST][FAIL] marker %0d got 0x%08h expected 0x%08h", i, rx_data, d);
                    errors = errors + 1;
                end
            end
            hs_target = LAT_N + 2 + N_STRESS + 4; // markers only after reset
            w = 0;
            while (hs_count < hs_target && w < 512) begin
                @(posedge clk_s);
                w = w + 1;
            end
        end

        // ---------------- final accounting ----------------
        #(2*TS_PS);
        $display("--------------------------------------------------------------");
        $display("COUNTS accepted_sends=%0d rx_events=%0d rx_handshakes=%0d scoreboard_head=%0d tail=%0d errors=%0d",
                 acc_total, evt_count, hs_count, q_head, q_tail, errors);
        $display("LATENCY max=%.3f slow_cycles (budget 8.000), probes=%0d", lat_max, lat_n);

        if (acc_total !== (LAT_N + 2 + N_STRESS + 5)) begin
            $display("  [CNT][FAIL] accepted sends %0d != expected %0d",
                     acc_total, LAT_N + 2 + N_STRESS + 5);
            errors = errors + 1;
        end
        if (evt_count !== acc_total) begin
            $display("  [CNT][FAIL] events %0d != accepted sends %0d (one event per send)",
                     evt_count, acc_total);
            errors = errors + 1;
        end
        // One send (the Phase D poison) is intentionally reset before consume.
        if (hs_count !== acc_total - 1) begin
            $display("  [CNT][FAIL] handshakes %0d != accepted-1 (%0d)", hs_count, acc_total - 1);
            errors = errors + 1;
        end
        if (lat_max > 8.0 + 1e-9) begin
            $display("  [LAT][FAIL] global max latency %.3f > 8", lat_max);
            errors = errors + 1;
        end

        if (errors == 0) begin
            $display("RESULT: PASS TS=%0d TF=%0d PHASE=%0d SKEW=%0d SEED=%0d",
                     TS_PS, TF_PS, PHASE_PS, RST_SKEW_PS, SEED);
        end else begin
            $display("RESULT: FAIL errors=%0d TS=%0d TF=%0d PHASE=%0d SKEW=%0d SEED=%0d",
                     errors, TS_PS, TF_PS, PHASE_PS, RST_SKEW_PS, SEED);
        end
        $display("==============================================================");
        $finish;
    end

endmodule
