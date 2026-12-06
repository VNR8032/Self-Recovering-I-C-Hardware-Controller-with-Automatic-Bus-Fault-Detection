// ---------------------------------------------------------------------------
// spi_master - configurable SPI master, modes 0 through 3
//
// SPI has no standard. What every datasheet agrees on is the pair of bits that
// define when data is driven and when it is sampled:
//
//   CPOL  the idle level of SCK
//   CPHA  0 = sample on the leading edge, drive on the trailing
//         1 = drive on the leading edge, sample on the trailing
//
// mode = {CPOL, CPHA}, which is the numbering used in every device datasheet.
//
// The subtle case is CPHA=0. The first bit must already be on MOSI *before*
// the first clock edge, because that edge samples it. So the transmit shift
// register is loaded and MOSI driven when chip select asserts, not on the
// first edge. Getting this wrong shifts every byte by one bit position and is
// the single most common SPI master bug.
// ---------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module spi_master #(
    parameter integer DIV_W = 8
) (
    input  wire              clk,
    input  wire              rst_n,

    input  wire              cfg_cpol,
    input  wire              cfg_cpha,
    input  wire              cfg_lsb_first,
    // SCK period is 2 x (cfg_div + 1) clocks, so cfg_div = 0 gives clk/2.
    input  wire [DIV_W-1:0]  cfg_div,

    input  wire [7:0]        tx_data,
    input  wire              start,      // pulse to begin one byte
    // Hold chip select asserted after this byte, for multi-byte transactions.
    // Hardware chip select that drops between bytes cannot frame a register
    // read, which is why almost every real driver manages CS in software.
    input  wire              hold_cs,

    output reg  [7:0]        rx_data,
    output reg               done,       // one clock pulse when a byte finishes
    output wire              busy,

    output reg               sck,
    output wire              mosi,
    input  wire              miso,
    output reg               cs_n
);

    localparam ST_IDLE = 2'd0;
    localparam ST_LEAD = 2'd1;   // CS asserted, waiting out the setup time
    localparam ST_RUN  = 2'd2;
    localparam ST_TAIL = 2'd3;   // last edge done, waiting out the hold time

    reg [1:0]        state;
    reg [DIV_W-1:0]  divcnt;
    reg [4:0]        edge_cnt;    // 0..15, two edges per bit
    reg [7:0]        tx_sr;
    reg [7:0]        rx_sr;

    wire tick = (divcnt == {DIV_W{1'b0}});

    // MOSI is always the outgoing MSB or LSB of the transmit shift register,
    // depending on bit order. It is driven continuously rather than gated, so
    // it is stable well before any sampling edge.
    assign mosi = cfg_lsb_first ? tx_sr[0] : tx_sr[7];
    assign busy = (state != ST_IDLE);

    // An even edge count is the leading edge of a bit, odd is the trailing.
    wire leading = ~edge_cnt[0];
    wire do_sample = cfg_cpha ? ~leading : leading;

    // With CPHA=1 the master drives on the leading edge - but the first bit is
    // already on MOSI from the load at chip-select time, so shifting on edge 0
    // would advance past it and send the whole byte one bit position out.
    // Suppressing that first shift is the entire difference between mode 1
    // working and mode 1 producing plausible-looking garbage.
    wire do_shift  = cfg_cpha ? (leading && (edge_cnt != 5'd0)) : ~leading;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state    <= ST_IDLE;
            divcnt   <= {DIV_W{1'b0}};
            edge_cnt <= 5'd0;
            tx_sr    <= 8'd0;
            rx_sr    <= 8'd0;
            rx_data  <= 8'd0;
            done     <= 1'b0;
            sck      <= 1'b0;
            cs_n     <= 1'b1;
        end else begin
            done <= 1'b0;

            if (state == ST_IDLE) begin
                sck    <= cfg_cpol;          // park at the idle level
                divcnt <= cfg_div;
                if (start) begin
                    tx_sr    <= tx_data;     // MOSI is valid from here on
                    rx_sr    <= 8'd0;
                    edge_cnt <= 5'd0;
                    cs_n     <= 1'b0;
                    state    <= ST_LEAD;
                end else if (!hold_cs) begin
                    cs_n <= 1'b1;
                end
            end else begin
                if (!tick) begin
                    divcnt <= divcnt - {{(DIV_W-1){1'b0}}, 1'b1};
                end else begin
                    divcnt <= cfg_div;

                    case (state)
                    // One half-period of chip-select setup before the first
                    // edge. Devices specify a minimum CS-to-first-clock time
                    // and a master that starts clocking immediately violates
                    // it at high SCK rates.
                    ST_LEAD: state <= ST_RUN;

                    ST_RUN: begin
                        sck      <= ~sck;
                        edge_cnt <= edge_cnt + 5'd1;

                        if (do_sample) begin
                            rx_sr <= cfg_lsb_first ? {miso, rx_sr[7:1]}
                                                   : {rx_sr[6:0], miso};
                        end
                        if (do_shift) begin
                            tx_sr <= cfg_lsb_first ? {1'b0, tx_sr[7:1]}
                                                   : {tx_sr[6:0], 1'b0};
                        end

                        if (edge_cnt == 5'd15) begin
                            state <= ST_TAIL;
                        end
                    end

                    // Half a period of hold time before CS may rise, for the
                    // same reason as ST_LEAD.
                    ST_TAIL: begin
                        // All eight samples are already in rx_sr: the last one
                        // landed on edge 15 (CPHA=1) or edge 14 (CPHA=0).
                        // Sampling MISO again here would shift in a ninth bit.
                        rx_data <= rx_sr;
                        done    <= 1'b1;
                        state   <= ST_IDLE;
                        if (!hold_cs) cs_n <= 1'b1;
                    end

                    default: state <= ST_IDLE;
                    endcase
                end
            end
        end
    end

endmodule

`default_nettype wire
