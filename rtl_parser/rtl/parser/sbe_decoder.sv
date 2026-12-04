// sbe_decoder: one decoded_msg_t per Order_MBO_50 / DeleteOrder_MBO_51 /
// MassDeleteOrders_MBO_52 message.
//
// 1. Role
//    In:  msg_splitter output: one message per tlast, byte 0 in lane 0,
//         with its tags (channel, seq_version, seq_num, msg_index) and
//         s_msg_ok on the tlast beat.
//    Out: decoded_msg_t on valid/ready (docs/DESIGN.md sections 2, 6, 7).
//
// 2. Message window
//    Message beat k is written into win_q[k] (11 x 64 bits = 88 bytes; the
//    largest decoded v17 template is 84). Beats past slot 10 are ignored.
//    Message byte i is win[8*i +: 8].
//
// 3. Decode on the tlast beat
//    Fields are sliced from the window including the current beat (win_d),
//    by templateId, at v17 offsets (spec/LAYOUTS.md section 7). A field is
//    present iff body offset + size <= blockLength; otherwise, or if the
//    template doesn't carry it, absent = 1 and value = 0. The record is
//    registered, so valid rises one clock after the message's last beat.
//    Bad messages (s_msg_ok = 0) and other templates produce no record.
//
// 4. Backpressure
//    The record register is the only buffer. While a record waits with
//    m_rec_ready low, the next message keeps filling the window; the input
//    stalls only on that message's tlast beat (s_axis_tready = 0), until
//    the waiting record is taken.

module sbe_decoder
    import pkg_types::*;
(
    input  logic         clk,
    input  logic         rst_n,

    // ---- 1. In: messages from msg_splitter ----
    input  logic [63:0]  s_axis_tdata,
    /* verilator lint_off UNUSEDSIGNAL */
    input  logic [7:0]   s_axis_tkeep,   // unused: fields are read only within blockLength
    /* verilator lint_on UNUSEDSIGNAL */
    input  logic         s_axis_tvalid,
    output logic         s_axis_tready,
    input  logic         s_axis_tlast,
    input  logic [7:0]   s_channel,
    input  logic [15:0]  s_seq_version,
    input  logic [31:0]  s_seq_num,
    input  logic [7:0]   s_msg_index,
    input  logic         s_msg_ok,

    // ---- 2. Out: decoded records ----
    output decoded_msg_t m_rec,
    output logic         m_rec_valid,
    input  logic         m_rec_ready
);

    localparam int WIN_BEATS = 11;
    localparam int WIN_BITS  = 64 * WIN_BEATS;
    localparam int MSG_HDR   = 12;   // body offset 0 = message byte 12

    // ---- 1. State ----
    logic [63:0]  win_q [WIN_BEATS];
    logic [3:0]   beat_q;            // message beat index of the next input beat
    decoded_msg_t rec_q;
    logic         rec_valid_q;

    // ---- 2. Handshake ----
    logic accept;
    logic rec_waiting;   // a record is held and not taken this cycle

    assign rec_waiting   = rec_valid_q && !m_rec_ready;
    assign s_axis_tready = !(s_axis_tlast && rec_waiting);
    assign accept        = s_axis_tvalid && s_axis_tready;

    // ---- 3. Window including the current beat ----
    logic [63:0]         win_d [WIN_BEATS];
    logic [WIN_BITS-1:0] win;   // flat: message byte i = win[8*i +: 8]

    always_comb begin
        for (int k = 0; k < WIN_BEATS; k++) begin
            win_d[k] = win_q[k];
        end
        if (accept && beat_q < 4'(WIN_BEATS)) begin
            win_d[beat_q] = s_axis_tdata;
        end
        for (int k = 0; k < WIN_BEATS; k++) begin
            win[64*k +: 64] = win_d[k];
        end
    end

    // ---- 4. Message header (spec/LAYOUTS.md section 4) ----
    logic [15:0] block_len;
    logic [15:0] template_id;
    logic [15:0] version;
    assign block_len   = win[8*4  +: 16];
    assign template_id = win[8*6  +: 16];
    assign version     = win[8*10 +: 16];

    // 4a. Body field at `off`, read as 8 bytes; the caller truncates to its size
    function automatic logic [63:0] body(input logic [WIN_BITS-1:0] w, input int off);
        return w[8*(MSG_HDR + off) +: 64];
    endfunction

    // 4b. Field present iff it ends within the header's blockLength
    function automatic logic fits(input logic [15:0] bl, input int off, input int size);
        return 32'(off + size) <= {16'd0, bl};
    endfunction

    // ---- 5. Fields by template (v17 body offsets, spec/LAYOUTS.md section 7) ----
    mbo_fields_t f;
    logic [11:0] absent;
    logic        decoded;   // templateId is 50, 51 or 52

    always_comb begin
        f       = '0;
        absent  = '1;
        decoded = 1'b1;

        case (template_id)

            // 5a. Order_MBO_50, blockLength 72
            TPL_ORDER_MBO: begin
                if (fits(block_len, 0, 8))  begin f.security_id        = body(win, 0);      absent[ABS_SECURITY_ID]        = 1'b0; end
                if (fits(block_len, 8, 1))  begin f.match_event_ind    = 8'(body(win, 8));  absent[ABS_MATCH_EVENT_IND]    = 1'b0; end
                if (fits(block_len, 9, 1))  begin f.md_update_action   = 8'(body(win, 9));  absent[ABS_MD_UPDATE_ACTION]   = 1'b0; end
                if (fits(block_len, 10, 1)) begin f.md_entry_type      = 8'(body(win, 10)); absent[ABS_MD_ENTRY_TYPE]      = 1'b0; end
                if (fits(block_len, 12, 8)) begin f.md_entry_px        = body(win, 12);     absent[ABS_MD_ENTRY_PX]        = 1'b0; end
                if (fits(block_len, 20, 8)) begin f.md_entry_size      = body(win, 20);     absent[ABS_MD_ENTRY_SIZE]      = 1'b0; end
                if (fits(block_len, 32, 4)) begin f.entering_firm      = 32'(body(win, 32)); absent[ABS_ENTERING_FIRM]     = 1'b0; end
                if (fits(block_len, 36, 8)) begin f.md_insert_ts       = body(win, 36);     absent[ABS_MD_INSERT_TS]       = 1'b0; end
                if (fits(block_len, 44, 8)) begin f.secondary_order_id = body(win, 44);     absent[ABS_SECONDARY_ORDER_ID] = 1'b0; end
                if (fits(block_len, 52, 4)) begin f.rpt_seq            = 32'(body(win, 52)); absent[ABS_RPT_SEQ]           = 1'b0; end
                if (fits(block_len, 56, 8)) begin f.transact_time      = body(win, 56);     absent[ABS_TRANSACT_TIME]      = 1'b0; end
                if (fits(block_len, 64, 8)) begin f.md_entry_prev_size = body(win, 64);     absent[ABS_MD_ENTRY_PREV_SIZE] = 1'b0; end
            end

            // 5b. DeleteOrder_MBO_51, blockLength 52 (mDUpdateAction is a constant)
            TPL_DELETE_ORDER_MBO: begin
                if (fits(block_len, 0, 8))  begin f.security_id        = body(win, 0);      absent[ABS_SECURITY_ID]        = 1'b0; end
                if (fits(block_len, 8, 1))  begin f.match_event_ind    = 8'(body(win, 8));  absent[ABS_MATCH_EVENT_IND]    = 1'b0; end
                if (fits(block_len, 10, 1)) begin f.md_entry_type      = 8'(body(win, 10)); absent[ABS_MD_ENTRY_TYPE]      = 1'b0; end
                if (fits(block_len, 16, 8)) begin f.md_entry_size      = body(win, 16);     absent[ABS_MD_ENTRY_SIZE]      = 1'b0; end
                if (fits(block_len, 24, 8)) begin f.secondary_order_id = body(win, 24);     absent[ABS_SECONDARY_ORDER_ID] = 1'b0; end
                if (fits(block_len, 32, 8)) begin f.transact_time      = body(win, 32);     absent[ABS_TRANSACT_TIME]      = 1'b0; end
                if (fits(block_len, 40, 4)) begin f.rpt_seq            = 32'(body(win, 40)); absent[ABS_RPT_SEQ]           = 1'b0; end
                if (fits(block_len, 44, 8)) begin f.md_entry_px        = body(win, 44);     absent[ABS_MD_ENTRY_PX]        = 1'b0; end
            end

            // 5c. MassDeleteOrders_MBO_52, blockLength 28
            TPL_MASS_DELETE_ORDERS_MBO: begin
                if (fits(block_len, 0, 8))  begin f.security_id        = body(win, 0);      absent[ABS_SECURITY_ID]        = 1'b0; end
                if (fits(block_len, 8, 1))  begin f.match_event_ind    = 8'(body(win, 8));  absent[ABS_MATCH_EVENT_IND]    = 1'b0; end
                if (fits(block_len, 9, 1))  begin f.md_update_action   = 8'(body(win, 9));  absent[ABS_MD_UPDATE_ACTION]   = 1'b0; end
                if (fits(block_len, 10, 1)) begin f.md_entry_type      = 8'(body(win, 10)); absent[ABS_MD_ENTRY_TYPE]      = 1'b0; end
                if (fits(block_len, 16, 8)) begin f.transact_time      = body(win, 16);     absent[ABS_TRANSACT_TIME]      = 1'b0; end
                if (fits(block_len, 24, 4)) begin f.rpt_seq            = 32'(body(win, 24)); absent[ABS_RPT_SEQ]           = 1'b0; end
            end

            default: decoded = 1'b0;
        endcase
    end

    // ---- 6. Record for the message ending this cycle ----
    decoded_msg_t rec_d;
    logic         emit;

    assign emit = accept && s_axis_tlast && s_msg_ok && decoded;

    always_comb begin
        rec_d.ctx.channel        = s_channel;
        rec_d.ctx.seq_version    = s_seq_version;
        rec_d.ctx.seq_num        = s_seq_num;
        rec_d.ctx.msg_index      = s_msg_index;
        rec_d.ctx.template_id    = template_id;
        rec_d.ctx.schema_version = version;
        rec_d.absent             = absent;
        rec_d.f                  = f;
    end

    assign m_rec       = rec_q;
    assign m_rec_valid = rec_valid_q;

    // ---- 7. Registers ----
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            beat_q      <= '0;
            rec_valid_q <= 1'b0;
        end else begin
            win_q <= win_d;

            // 7a. Message beat counter (saturates past the window)
            if (accept) begin
                if (s_axis_tlast) begin
                    beat_q <= '0;
                end else if (beat_q < 4'(WIN_BEATS)) begin
                    beat_q <= beat_q + 4'd1;
                end
            end

            // 7b. Record register
            if (emit) begin
                rec_q       <= rec_d;
                rec_valid_q <= 1'b1;
            end else if (m_rec_ready) begin
                rec_valid_q <= 1'b0;
            end
        end
    end

endmodule
