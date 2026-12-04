// axis_fifo_tb: test-only FIFO between a valid-only source and a
// backpressured sink. Tracks its maximum fill; sets `overflow` (sticky) if
// a beat arrives while full. Combinational read: the head beat is offered
// the clock after it is written.

module axis_fifo_tb #(
    parameter int DEPTH = 4096,
    parameter int AW    = $clog2(DEPTH)
) (
    input  logic        clk,
    input  logic        rst_n,

    // ---- 1. In (valid-only) ----
    input  logic [63:0] s_tdata,
    input  logic [7:0]  s_tkeep,
    input  logic        s_tvalid,
    input  logic        s_tlast,

    // ---- 2. Out ----
    output logic [63:0] m_tdata,
    output logic [7:0]  m_tkeep,
    output logic        m_tvalid,
    input  logic        m_tready,
    output logic        m_tlast,

    // ---- 3. Fill tracking ----
    input  logic        clr_max,
    output logic [AW:0] max_fill,
    output logic        overflow
);

    logic [72:0] mem [DEPTH];   // {tlast, tkeep, tdata}
    logic [AW-1:0] wr_q, rd_q;
    logic [AW:0]   fill_q;
    logic          wr, rd;

    assign rd       = m_tvalid && m_tready;
    assign wr       = s_tvalid && (fill_q != (AW+1)'(DEPTH));
    assign m_tvalid = fill_q != '0;
    assign {m_tlast, m_tkeep, m_tdata} = mem[rd_q];

    always_ff @(posedge clk) begin
        if (!rst_n) begin
            wr_q     <= '0;
            rd_q     <= '0;
            fill_q   <= '0;
            max_fill <= '0;
            overflow <= 1'b0;
        end else begin
            if (wr) begin
                mem[wr_q] <= {s_tlast, s_tkeep, s_tdata};
                wr_q      <= wr_q + 1'b1;
            end
            if (rd) begin
                rd_q <= rd_q + 1'b1;
            end
            fill_q <= fill_q + (AW+1)'(wr) - (AW+1)'(rd);
            if (clr_max) begin
                max_fill <= '0;
            end else if (fill_q > max_fill) begin
                max_fill <= fill_q;
            end
            if (s_tvalid && !wr) begin
                overflow <= 1'b1;
            end
        end
    end

endmodule
