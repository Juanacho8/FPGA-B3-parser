// eth_chain_tb: test-only chain
//   eth_rx -> axis_fifo_tb -> msg_splitter -> sbe_decoder.
// In: Ethernet frames (valid-only). Out: decoded records, flattened, plus
// eth_rx's tags on its output and the FIFO's fill tracking.

module eth_chain_tb
    import pkg_types::*;
(
    input  logic        clk,
    input  logic        rst_n,

    // ---- 1. In: Ethernet frames ----
    input  logic [63:0] s_axis_tdata,
    input  logic [7:0]  s_axis_tkeep,
    input  logic        s_axis_tvalid,
    input  logic        s_axis_tlast,
    input  logic        s_bad,

    // ---- 2. Out: records ----
    output logic [$bits(decoded_msg_t)-1:0] m_rec,
    output logic                            m_rec_valid,
    input  logic                            m_rec_ready,

    // ---- 3. Observation ----
    output logic        rx_tvalid,
    output logic        rx_tlast,
    output logic        rx_feed,
    output logic [7:0]  rx_channel,
    output logic [32*6-1:0] drop_cnt,
    input  logic        clr_max,
    output logic [12:0] fifo_max_fill,
    output logic        fifo_overflow
);

    // ---- 4. eth_rx ----
    logic [63:0] rx_tdata;
    logic [7:0]  rx_tkeep;
    logic        rx_bad;

    eth_rx u_rx (
        .clk           (clk),
        .rst_n         (rst_n),
        .s_axis_tdata  (s_axis_tdata),
        .s_axis_tkeep  (s_axis_tkeep),
        .s_axis_tvalid (s_axis_tvalid),
        .s_axis_tlast  (s_axis_tlast),
        .s_bad         (s_bad),
        .m_axis_tdata  (rx_tdata),
        .m_axis_tkeep  (rx_tkeep),
        .m_axis_tvalid (rx_tvalid),
        .m_axis_tlast  (rx_tlast),
        .m_feed        (rx_feed),
        .m_channel     (rx_channel),
        .m_bad         (rx_bad),
        .drop_cnt      (drop_cnt)
    );

    // ---- 5. FIFO ----
    logic [63:0] q_tdata;
    logic [7:0]  q_tkeep;
    logic        q_tvalid;
    logic        q_tready;
    logic        q_tlast;

    /* verilator lint_off UNUSEDSIGNAL */
    logic unused_bad;
    assign unused_bad = rx_bad;
    /* verilator lint_on UNUSEDSIGNAL */

    axis_fifo_tb #(.DEPTH(4096)) u_fifo (
        .clk      (clk),
        .rst_n    (rst_n),
        .s_tdata  (rx_tdata),
        .s_tkeep  (rx_tkeep),
        .s_tvalid (rx_tvalid),
        .s_tlast  (rx_tlast),
        .m_tdata  (q_tdata),
        .m_tkeep  (q_tkeep),
        .m_tvalid (q_tvalid),
        .m_tready (q_tready),
        .m_tlast  (q_tlast),
        .clr_max  (clr_max),
        .max_fill (fifo_max_fill),
        .overflow (fifo_overflow)
    );

    // ---- 6. msg_splitter -> sbe_decoder ----
    logic [63:0] msg_tdata;
    logic [7:0]  msg_tkeep;
    logic        msg_tvalid;
    logic        msg_tready;
    logic        msg_tlast;
    logic [7:0]  msg_channel;
    logic [15:0] msg_seq_version;
    logic [31:0] msg_seq_num;
    logic [7:0]  msg_index;
    logic        msg_ok;

    msg_splitter u_split (
        .clk           (clk),
        .rst_n         (rst_n),
        .s_axis_tdata  (q_tdata),
        .s_axis_tkeep  (q_tkeep),
        .s_axis_tvalid (q_tvalid),
        .s_axis_tready (q_tready),
        .s_axis_tlast  (q_tlast),
        .m_axis_tdata  (msg_tdata),
        .m_axis_tkeep  (msg_tkeep),
        .m_axis_tvalid (msg_tvalid),
        .m_axis_tready (msg_tready),
        .m_axis_tlast  (msg_tlast),
        .m_channel     (msg_channel),
        .m_seq_version (msg_seq_version),
        .m_seq_num     (msg_seq_num),
        .m_msg_index   (msg_index),
        .m_msg_ok      (msg_ok)
    );

    decoded_msg_t rec;

    sbe_decoder u_dec (
        .clk           (clk),
        .rst_n         (rst_n),
        .s_axis_tdata  (msg_tdata),
        .s_axis_tkeep  (msg_tkeep),
        .s_axis_tvalid (msg_tvalid),
        .s_axis_tready (msg_tready),
        .s_axis_tlast  (msg_tlast),
        .s_channel     (msg_channel),
        .s_seq_version (msg_seq_version),
        .s_seq_num     (msg_seq_num),
        .s_msg_index   (msg_index),
        .s_msg_ok      (msg_ok),
        .m_rec         (rec),
        .m_rec_valid   (m_rec_valid),
        .m_rec_ready   (m_rec_ready)
    );

    assign m_rec = rec;

endmodule
