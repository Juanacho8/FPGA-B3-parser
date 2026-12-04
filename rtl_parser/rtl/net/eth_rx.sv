// eth_rx: Ethernet frame in, UDP payload (the B3 packet) out, realigned to
// lane 0, tagged with its feed (A/B) and channel.
//
// 1. Role
//    In:  one Ethernet frame per tlast (FCS removed), valid-only: there is
//         no tready, the MAC cannot be paused. s_bad on the last beat marks
//         a frame the MAC found bad.
//    Out: the UDP payload, byte 0 in lane 0, tkeep/tlast from the UDP length
//         (Ethernet padding removed). Valid-only: downstream must accept
//         every beat. m_feed / m_channel constant for the frame, m_bad on
//         the last beat (copied from s_bad).
//
// 2. Header rules (docs/DESIGN.md section 8)
//    - 0, 1 or 2 VLAN tags (TPID 0x8100 or 0x88A8), then EtherType 0x0800
//    - IPv4 (version 4, IHL 5..15, options allowed), protocol 17 (UDP),
//      not a fragment (MF = 0 and fragment offset = 0)
//    - destination IP:port in the feed table (FEED_* parameters)
//    Checksums are not verified. Anything else is dropped and counted in
//    drop_cnt by reason (DROP_* below).
//
// 3. Header window
//    Frame beat k is written into win_q[k] (12 x 64 bits = 96 bytes; the
//    payload starts at byte 14 + 4 x tags + 4 x IHL + 8 = 42..90). Checks
//    run on the beat that completes the bytes they need:
//    - beat 3 (bytes 0..31): EtherType, IP version/IHL, protocol, fragment
//    - beat hdr_beat (holds byte payload_offset - 1): destination, UDP length
//
// 4. Shift
//    payload_offset = 8 x hdr_beat + sh, sh = 1..8. Output beat k is input
//    lanes sh..7 of the previous beat followed by lanes 0..sh-1 of the
//    current one ({cur, prev} >> 8 x sh), registered: 1 clock.
//    - If the payload ends in lanes sh..7 of the frame's last beat, those
//      bytes go out one clock later as an extra last beat (flush).
//    - If the payload ends before the frame does (padding), the last
//      output beat is held until the frame's last beat, for m_bad.

module eth_rx #(
    // Feed table: entry i = (destination IP, destination port) -> (feed, channel).
    // Default: the feed generator's addresses (feed_generator/config.toml).
    parameter int          N_FEEDS                = 4,
    parameter logic [31:0] FEED_IP      [N_FEEDS] = '{32'hE9FC0844,   // 233.252.8.68
                                                      32'hE9FC0846,   // 233.252.8.70
                                                      32'hE9FC0944,   // 233.252.9.68
                                                      32'hE9FC0946},  // 233.252.9.70
    parameter logic [15:0] FEED_PORT    [N_FEEDS] = '{16'd30068, 16'd30070, 16'd31068, 16'd31070},
    parameter logic        FEED_IS_B    [N_FEEDS] = '{1'b0, 1'b0, 1'b1, 1'b1},
    parameter logic [7:0]  FEED_CHANNEL [N_FEEDS] = '{8'd68, 8'd70, 8'd68, 8'd70}
)
(
    input  logic        clk,
    input  logic        rst_n,

    // ---- 1. In: Ethernet frames (valid-only) ----
    input  logic [63:0] s_axis_tdata,
    input  logic [7:0]  s_axis_tkeep,
    input  logic        s_axis_tvalid,
    input  logic        s_axis_tlast,
    input  logic        s_bad,           // on the last beat

    // ---- 2. Out: UDP payload (valid-only) ----
    output logic [63:0] m_axis_tdata,
    output logic [7:0]  m_axis_tkeep,
    output logic        m_axis_tvalid,
    output logic        m_axis_tlast,
    output logic        m_feed,          // 0 = A, 1 = B
    output logic [7:0]  m_channel,
    output logic        m_bad,           // on the last beat

    // ---- 3. Drop counters, 32 bits per reason, reason r at [32*r +: 32] ----
    output logic [32*6-1:0] drop_cnt
);

    // ---- 1. Drop reasons ----
    localparam int DROP_ETYPE = 0;   // more than 2 VLAN tags, or EtherType != IPv4
    localparam int DROP_IP    = 1;   // IP version != 4 or IHL < 5
    localparam int DROP_PROTO = 2;   // not UDP
    localparam int DROP_FRAG  = 3;   // IP fragment
    localparam int DROP_DEST  = 4;   // destination IP:port not in the feed table
    localparam int DROP_SHORT = 5;   // frame ends before the payload, or UDP length <= 8
    localparam int N_DROP     = 6;

    localparam int WIN_BEATS = 12;
    localparam int WIN_BITS  = 64 * WIN_BEATS;

    // ---- 2. State ----
    typedef enum logic [1:0] {
        S_HDR,    // collecting and checking the headers
        S_PAY,    // streaming the payload
        S_PAD,    // payload done, last beat held until the frame's last beat
        S_DROP    // discarding the rest of the frame
    } state_t;

    state_t      state_q;
    logic [63:0] win_q [WIN_BEATS];
    logic [3:0]  beat_q;      // frame beat index of the next input beat (saturates at 15)
    logic [63:0] prev_q;      // previous input beat
    logic [3:0]  sh_q;        // payload lane shift, 1..8
    logic [15:0] rem_q;       // payload bytes still to emit
    logic        feed_q;
    logic [7:0]  chan_q;
    logic        flush_q;     // a last beat from prev_q goes out this cycle
    logic [3:0]  flush_n_q;   // its byte count, 1..7
    logic        flush_bad_q;
    logic [31:0] cnt_q [N_DROP];

    // Output register
    logic [63:0] o_data_q;
    logic [7:0]  o_keep_q;
    logic        o_valid_q;
    logic        o_last_q;
    logic        o_bad_q;

    // ---- 3. Header window including the current beat ----
    logic [63:0]         win_d [WIN_BEATS];
    logic [WIN_BITS-1:0] win;   // flat: frame byte i = win[8*i +: 8]

    always_comb begin
        for (int k = 0; k < WIN_BEATS; k++) begin
            win_d[k] = win_q[k];
        end
        if (s_axis_tvalid && beat_q < 4'(WIN_BEATS)) begin
            win_d[beat_q] = s_axis_tdata;
        end
        for (int k = 0; k < WIN_BEATS; k++) begin
            win[64*k +: 64] = win_d[k];
        end
    end

    // 3a. Network byte order (big-endian) reads
    function automatic logic [7:0] b8(input logic [WIN_BITS-1:0] w, input int off);
        return w[8*off +: 8];
    endfunction

    function automatic logic [15:0] be16(input logic [WIN_BITS-1:0] w, input int off);
        return {b8(w, off), b8(w, off + 1)};
    endfunction

    function automatic logic is_vlan(input logic [15:0] tpid);
        return tpid == 16'h8100 || tpid == 16'h88A8;
    endfunction

    // ---- 4. Header fields ----
    logic [1:0]  n_vlan;
    logic [15:0] etype;
    logic [6:0]  ip_off;     // 14 + 4 x tags
    logic [3:0]  ip_ver;
    logic [3:0]  ihl;
    logic        frag;
    logic [7:0]  proto;
    logic [31:0] dst_ip;
    logic [6:0]  udp_off;    // ip_off + 4 x IHL
    logic [15:0] dst_port;
    logic [15:0] udp_len;
    logic [6:0]  pay_off;    // udp_off + 8, 42..90 for a good frame
    logic [3:0]  hdr_beat;   // beat holding byte pay_off - 1
    logic [3:0]  sh;         // pay_off - 8 x hdr_beat, 1..8

    always_comb begin
        // 4a. VLAN tags and EtherType
        if (!is_vlan(be16(win, 12)))      n_vlan = 2'd0;
        else if (!is_vlan(be16(win, 16))) n_vlan = 2'd1;
        else                              n_vlan = 2'd2;
        etype  = be16(win, 12 + 4 * int'(n_vlan));
        ip_off = 7'(14 + 4 * int'(n_vlan));

        // 4b. IPv4 header
        ip_ver = b8(win, int'(ip_off))[7:4];
        ihl    = b8(win, int'(ip_off))[3:0];
        frag   = (be16(win, int'(ip_off) + 6) & 16'h3FFF) != 16'd0;   // MF or fragment offset
        proto  = b8(win, int'(ip_off) + 9);
        dst_ip = {be16(win, int'(ip_off) + 16), be16(win, int'(ip_off) + 18)};

        // 4c. UDP header and payload position
        udp_off  = ip_off + 7'({ihl, 2'b00});
        dst_port = be16(win, int'(udp_off) + 2);
        udp_len  = be16(win, int'(udp_off) + 4);
        pay_off  = udp_off + 7'd8;
        hdr_beat = 4'((pay_off - 7'd1) >> 3);
        sh       = 4'(pay_off - {hdr_beat, 3'b000});
    end

    // 4d. Early checks (bytes 0..31, complete at beat 3)
    logic       early_bad;
    logic [2:0] early_reason;

    always_comb begin
        early_bad    = 1'b1;
        early_reason = 3'(DROP_ETYPE);
        if (etype != 16'h0800)                    early_reason = 3'(DROP_ETYPE);
        else if (ip_ver != 4'd4 || ihl < 4'd5)    early_reason = 3'(DROP_IP);
        else if (proto != 8'd17)                  early_reason = 3'(DROP_PROTO);
        else if (frag)                            early_reason = 3'(DROP_FRAG);
        else                                      early_bad = 1'b0;
    end

    // 4e. Feed table
    logic       hit;
    logic       hit_feed;
    logic [7:0] hit_chan;

    always_comb begin
        hit      = 1'b0;
        hit_feed = 1'b0;
        hit_chan = '0;
        for (int i = 0; i < N_FEEDS; i++) begin
            if (dst_ip == FEED_IP[i] && dst_port == FEED_PORT[i]) begin
                hit      = 1'b1;
                hit_feed = FEED_IS_B[i];
                hit_chan = FEED_CHANNEL[i];
            end
        end
    end

    // ---- 5. Per-cycle decisions ----
    logic [3:0]   ncur;        // bytes in the input beat
    logic [127:0] pair;        // {current beat, previous beat}
    logic [3:0]   avail;       // payload bytes this output beat can take
    logic [15:0]  n_out;       // bytes in this output beat
    logic [15:0]  rem_after;   // payload bytes left after it
    logic [15:0]  left;        // payload bytes in lanes sh..7 of the last beat (flush)
    logic [3:0]   sh_cur;      // shift in use this cycle

    state_t      state_d;
    logic        drop;         // frame dropped this cycle
    logic [2:0]  drop_reason;
    logic        start;        // header accepted this cycle
    logic        emit;         // output beat this cycle
    logic        hold;         // output beat loaded but held (S_PAD)
    logic        emit_last;
    logic        flush_d;
    logic [3:0]  flush_n_d;
    logic [15:0] rem_d;

    assign ncur   = 4'($countones(s_axis_tkeep));
    assign pair   = {s_axis_tdata, prev_q};
    assign sh_cur = (state_q == S_HDR) ? sh : sh_q;

    always_comb begin
        state_d     = state_q;
        drop        = 1'b0;
        drop_reason = '0;
        start       = 1'b0;
        emit        = 1'b0;
        hold        = 1'b0;
        emit_last   = 1'b0;
        flush_d     = 1'b0;
        flush_n_d   = '0;
        rem_d       = rem_q;

        // 5a. Payload bytes of this beat for the current output beat
        avail     = (4'd8 - sh_q) + ((ncur < sh_q) ? ncur : sh_q);
        n_out     = (rem_q < {12'd0, avail}) ? rem_q : {12'd0, avail};
        rem_after = rem_q - n_out;

        // 5b. Bytes in lanes sh..7 of a last beat
        left = (ncur > sh_cur) ? 16'(ncur - sh_cur) : 16'd0;

        if (s_axis_tvalid) begin
            case (state_q)

                // 5c. Headers
                S_HDR: begin
                    if (beat_q == 4'd3 && early_bad) begin
                        drop        = 1'b1;
                        drop_reason = early_reason;
                    end else if (beat_q == hdr_beat && beat_q > 4'd3) begin
                        if (!hit) begin
                            drop        = 1'b1;
                            drop_reason = 3'(DROP_DEST);
                        end else if (udp_len <= 16'd8) begin
                            drop        = 1'b1;
                            drop_reason = 3'(DROP_SHORT);
                        end else if (s_axis_tlast) begin
                            // Frame ends here: only the payload bytes in this beat
                            if (left == 16'd0) begin
                                drop        = 1'b1;
                                drop_reason = 3'(DROP_SHORT);
                            end else begin
                                start     = 1'b1;
                                flush_d   = 1'b1;
                                flush_n_d = 4'((left < udp_len - 16'd8) ? left : udp_len - 16'd8);
                            end
                        end else begin
                            start   = 1'b1;
                            rem_d   = udp_len - 16'd8;
                            state_d = S_PAY;
                        end
                    end else if (s_axis_tlast) begin
                        drop        = 1'b1;
                        drop_reason = 3'(DROP_SHORT);
                    end
                    if (drop && !s_axis_tlast) begin
                        state_d = S_DROP;
                    end
                end

                // 5d. Payload: one output beat per input beat
                S_PAY: begin
                    rem_d = rem_after;
                    if (rem_after == 16'd0) begin
                        if (s_axis_tlast) begin
                            emit      = 1'b1;
                            emit_last = 1'b1;
                            state_d   = S_HDR;
                        end else begin
                            hold    = 1'b1;          // padding follows
                            state_d = S_PAD;
                        end
                    end else begin
                        emit = 1'b1;
                        if (s_axis_tlast) begin
                            state_d = S_HDR;
                            if (left == 16'd0) begin
                                emit_last = 1'b1;    // frame shorter than the UDP length
                            end else begin
                                flush_d   = 1'b1;
                                flush_n_d = 4'((left < rem_after) ? left : rem_after);
                            end
                        end
                    end
                end

                // 5e. Padding: release the held last beat on the frame's last beat
                S_PAD: begin
                    if (s_axis_tlast) begin
                        state_d = S_HDR;
                    end
                end

                // 5f. Dropped frame
                S_DROP: begin
                    if (s_axis_tlast) begin
                        state_d = S_HDR;
                    end
                end

                default: ;
            endcase
        end
    end

    // ---- 6. Outputs ----
    assign m_axis_tdata  = o_data_q;
    assign m_axis_tkeep  = o_keep_q;
    assign m_axis_tvalid = o_valid_q;
    assign m_axis_tlast  = o_last_q;
    assign m_bad         = o_bad_q;
    assign m_feed        = feed_q;
    assign m_channel     = chan_q;

    always_comb begin
        for (int r = 0; r < N_DROP; r++) begin
            drop_cnt[32*r +: 32] = cnt_q[r];
        end
    end

    // ---- 7. Registers ----
    always_ff @(posedge clk) begin
        if (!rst_n) begin
            state_q   <= S_HDR;
            beat_q    <= '0;
            flush_q   <= 1'b0;
            o_valid_q <= 1'b0;
            for (int r = 0; r < N_DROP; r++) begin
                cnt_q[r] <= '0;
            end
        end else begin
            state_q <= state_d;
            win_q   <= win_d;
            rem_q   <= rem_d;
            flush_q <= flush_d;

            // 7a. Frame beat counter and previous beat
            if (s_axis_tvalid) begin
                prev_q <= s_axis_tdata;
                if (s_axis_tlast) begin
                    beat_q <= '0;
                end else if (beat_q != 4'd15) begin
                    beat_q <= beat_q + 4'd1;
                end
            end

            // 7b. Accepted header: shift and tags for the frame
            if (start) begin
                sh_q   <= sh;
                feed_q <= hit_feed;
                chan_q <= hit_chan;
            end
            if (flush_d) begin
                flush_n_q   <= flush_n_d;
                flush_bad_q <= s_bad;
            end

            // 7c. Drop counters
            if (drop) begin
                cnt_q[drop_reason] <= cnt_q[drop_reason] + 32'd1;
            end

            // 7d. Output register: payload beat, held beat released, or flush
            o_valid_q <= 1'b0;
            if (emit || hold) begin
                o_data_q  <= 64'(pair >> {sh_q, 3'b000});
                o_keep_q  <= 8'((9'd1 << n_out[3:0]) - 9'd1);
                o_valid_q <= emit;
                o_last_q  <= emit_last;
                o_bad_q   <= emit_last && s_bad;
            end else if (state_q == S_PAD && s_axis_tvalid && s_axis_tlast) begin
                o_valid_q <= 1'b1;
                o_last_q  <= 1'b1;
                o_bad_q   <= s_bad;
            end else if (flush_q) begin
                o_data_q  <= prev_q >> {sh_q, 3'b000};
                o_keep_q  <= 8'((9'd1 << flush_n_q) - 9'd1);
                o_valid_q <= 1'b1;
                o_last_q  <= 1'b1;
                o_bad_q   <= flush_bad_q;
            end
        end
    end

endmodule
