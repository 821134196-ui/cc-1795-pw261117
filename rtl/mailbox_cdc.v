`timescale 1ns / 1ps
//==============================================================================
// mailbox_cdc.v
//
// Single-slot status-word mailbox crossing from a SLOW clock domain (clk_s)
// to a FAST clock domain (clk_f), with a full request/acknowledge handshake.
//
// Why this design is safe
// -----------------------
//  * The whole status word is committed into `slot_data` by the slow domain
//    in ONE clock edge, and the request toggle `req_tog` flips on the SAME
//    edge.  A receiver that sampled the data bus while a multi-bit word was
//    being rewritten could otherwise see a mix of old/new bits ("half of two
//    writes").  Here the fast domain only samples `slot_data` several fast
//    cycles after the toggle has passed through the synchronizer, and the
//    slow domain is forbidden from starting another write until the word has
//    been consumed and the acknowledgement has crossed back.  The word is
//    therefore held stable for the entire crossing.
//  * One accepted send flips `req_tog` exactly once; the fast toggle
//    synchronizer + edge detector produces exactly one rx_valid assertion.
//    There is no pulse stretcher / retry logic that could duplicate an event.
//  * `pending` makes `tx_ready = !pending`.  A second send while the slot is
//    unacknowledged is simply not accepted (valid/ready back-pressure); the
//    slot register can never be overwritten.
//  * Both domains have active-low asynchronous reset.  Every toggle and
//    synchronizer stage resets to 0, so req_tog == ack_tog == 0 and the slot
//    is empty after reset: no old content can be delivered.
//
// Handshake (toggle protocol)
// ---------------------------
//   slow: send accepted -> slot_data <= word; req_tog <= ~req_tog; pending<=1
//   fast: req toggle synchronized (SYNC_STAGES FF) + edge detect
//         -> rx_data <= slot_data; rx_valid <= 1
//   fast: consumer accepts (rx_valid & rx_ready)
//         -> rx_valid <= 0; ack_tog <= ~ack_tog (exactly once)
//   slow: ack_tog synchronized back; when ack_sync[last] == req_tog the
//         pending word has been consumed -> pending <= 0, tx_ready returns 1
//
// Latency of the forward path (send accepted at a slow edge until rx_valid
// asserts in the fast domain) is at most about 3 fast periods plus the phase
// wait to the first synchronizer capture, i.e. well under 8 slow periods for
// any fixed ratio slow:fast >= 2:1 exercised by the test matrix.
//
// The design is written in synthesizable Verilog-2001; every register has a
// clock and a reset, and all combinational logic is fully assigned, so no
// latches are inferred.
//==============================================================================

module mailbox_cdc #(
    parameter integer WIDTH       = 32, // status word width
    parameter integer SYNC_STAGES = 2   // synchronizer depth (must be >= 2)
) (
    // ---- slow (producer) clock domain ----
    input  wire             clk_s,
    input  wire             rst_s_n,    // active-low asynchronous reset
    input  wire [WIDTH-1:0] tx_data,   // status word to deliver
    input  wire             tx_valid,  // producer valid
    output wire             tx_ready,   // slot free (no unacknowledged word)

    // ---- fast (consumer) clock domain ----
    input  wire             clk_f,
    input  wire             rst_f_n,    // active-low asynchronous reset
    output reg  [WIDTH-1:0] rx_data,    // delivered status word
    output reg              rx_valid,   // one assertion per send, held until consumed
    input  wire             rx_ready    // consumer acknowledge
);

    //==========================================================================
    // Slow domain: single slot, request toggle, pending flag
    //==========================================================================
    reg [WIDTH-1:0] slot_data;  // the one mailbox slot (held until ack)
    reg             req_tog;     // request toggle, flipped once per accepted send
    reg             pending;     // 1: slot holds a word not yet acknowledged

    // Valid/ready transfer in the slow domain.  tx_ready is low while pending,
    // so an unacknowledged word can never be overwritten.
    wire tx_fire = tx_valid & tx_ready;

    // Synchronized acknowledgement from the fast domain (filled below).
    wire ack_seen;
    reg  [SYNC_STAGES-1:0] ack_sync;
    assign ack_seen = ack_sync[SYNC_STAGES-1];

    always @(posedge clk_s or negedge rst_s_n) begin
        if (!rst_s_n) begin
            slot_data <= {WIDTH{1'b0}};
            req_tog   <= 1'b0;
            pending   <= 1'b0;
        end else begin
            if (tx_fire) begin
                // Commit the complete word and the request event together.
                slot_data <= tx_data;
                req_tog   <= ~req_tog;
                pending   <= 1'b1;
            end else if (pending && (ack_seen == req_tog)) begin
                // The fast consumer consumed exactly this request: the
                // synchronized ack toggle now matches our request toggle.
                pending   <= 1'b0;
            end
        end
    end

    assign tx_ready = ~pending;

    //==========================================================================
    // Fast domain: synchronize the request toggle and detect its edge
    //==========================================================================
    reg [SYNC_STAGES-1:0] req_sync; // req_sync[0] samples the async toggle
    reg                   req_d;    // one extra delayed copy for edge detect

    always @(posedge clk_f or negedge rst_f_n) begin
        if (!rst_f_n) begin
            req_sync <= {SYNC_STAGES{1'b0}};
            req_d    <= 1'b0;
        end else begin
            req_sync <= {req_sync[SYNC_STAGES-2:0], req_tog};
            req_d    <= req_sync[SYNC_STAGES-1];
        end
    end

    // One fast-cycle pulse for every request-toggle change (one per send).
    wire req_evt = req_sync[SYNC_STAGES-1] ^ req_d;

    //==========================================================================
    // Fast domain: delivered word register + valid/ready output + ack toggle
    //==========================================================================
    reg ack_tog; // flipped once per consumed word, crosses back to slow domain

    always @(posedge clk_f or negedge rst_f_n) begin
        if (!rst_f_n) begin
            ack_tog   <= 1'b0;
            rx_data   <= {WIDTH{1'b0}};
            rx_valid  <= 1'b0;
        end else begin
            if (req_evt) begin
                // slot_data has been stable since the slow send edge and the
                // request toggle has already survived the synchronizer, so
                // sampling the whole bus here is safe (no torn word).
                rx_data  <= slot_data;
                rx_valid <= 1'b1;
            end else if (rx_valid && rx_ready) begin
                // Consumer took the word: drop valid and acknowledge once.
                rx_valid <= 1'b0;
                ack_tog  <= ~ack_tog;
            end
        end
    end

    //==========================================================================
    // Slow domain: synchronize the acknowledgement toggle back
    //==========================================================================
    always @(posedge clk_s or negedge rst_s_n) begin
        if (!rst_s_n) begin
            ack_sync <= {SYNC_STAGES{1'b0}};
        end else begin
            ack_sync <= {ack_sync[SYNC_STAGES-2:0], ack_tog};
        end
    end

endmodule
