// ---------------------------------------------------------------------------
// spi_slave - SPI slave, modes 0 through 3
//
// A slave has a harder job than a master: SCK is an input, arriving from
// another clock domain entirely, and there is no guarantee about its phase
// relative to the local clock. Everything asynchronous therefore goes through
// a two-flop synchroniser, and the clock edges are recovered by edge detection
// on the synchronised signal rather than by using SCK as a clock.
//
// Clocking logic directly off an incoming SPI SCK works in simulation and is a
// reliable source of hold-time violations and unroutable clock nets on real
// silicon. This is the oversampled approach: it needs the local clock to be
// comfortably faster than SCK (a factor of four or more), which is the normal
// situation for an FPGA talking to a microcontroller.
// ---------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module spi_slave (
    input  wire       clk,
    input  wire       rst_n,

    input  wire       cfg_cpol,
    input  wire       cfg_cpha,
    input  wire       cfg_lsb_first,

    // Byte to send. tx_load pulses it into a holding register; the shift
    // register takes it at the next byte boundary.
    //
    // The double buffer is not decoration. With chip select held low across a
    // multi-byte transaction the shift register must reload at the boundary
    // between bytes, which is *before* the current byte has finished being
    // clocked out. A single-buffered slave therefore has to be handed byte
    // N+1 partway through byte N, and if it is not, it silently repeats byte
    // N. This is exactly why real SPI slave peripherals raise a
    // transmit-buffer-empty interrupt rather than a transfer-complete one.
    input  wire [7:0] tx_data,
    input  wire       tx_load,

    output reg  [7:0] rx_data,
    output reg        rx_valid,     // one clock pulse when a byte completes

    input  wire       sck,
    input  wire       mosi,
    output wire       miso,
    input  wire       cs_n
);

    // --- synchronisers ----------------------------------------------------
    reg [2:0] sck_s;
    reg [1:0] cs_s;
    reg [1:0] mosi_s;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            sck_s  <= {3{1'b0}};
            cs_s   <= 2'b11;
            mosi_s <= 2'b00;
        end else begin
            sck_s  <= {sck_s[1:0], sck};
            cs_s   <= {cs_s[0], cs_n};
            mosi_s <= {mosi_s[0], mosi};
        end
    end

    wire cs_active = ~cs_s[1];
    wire cs_assert = cs_s[1] & ~cs_s[0];   // falling edge of cs_n

    // Third flop gives a clean one-clock edge pulse on the synchronised SCK.
    wire sck_rise = ~sck_s[2] &  sck_s[1];
    wire sck_fall =  sck_s[2] & ~sck_s[1];

    // Leading edge means "away from the idle level", which CPOL defines.
    wire lead_edge = cfg_cpol ? sck_fall : sck_rise;
    wire trail_edge = cfg_cpol ? sck_rise : sck_fall;

    wire do_sample = cfg_cpha ? trail_edge : lead_edge;
    wire do_shift  = cfg_cpha ? lead_edge  : trail_edge;

    reg [7:0] tx_sr;
    reg [7:0] rx_sr;
    reg [3:0] bit_cnt;
    reg       first_lead;    // suppresses the CPHA=1 shift on the first edge

    // Set when a byte completes, consumed at the next shift edge to reload
    // tx_sr. Without this the slave only ever loads on chip-select assert, so
    // a master that holds CS across several bytes - which is how every
    // register read is framed - gets one real byte followed by zeroes.
    reg       reload;

    // Holding register, written by tx_load, consumed at each byte boundary.
    reg [7:0] tx_hold;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n)       tx_hold <= 8'd0;
        else if (tx_load) tx_hold <= tx_data;
    end

    // MISO is only driven while selected. On a real pin this would be a
    // tristate; kept as a plain output here so the module stays synthesisable
    // without an IO primitive, with the enable exposed by cs_active.
    assign miso = cfg_lsb_first ? tx_sr[0] : tx_sr[7];

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            tx_sr      <= 8'd0;
            rx_sr      <= 8'd0;
            bit_cnt    <= 4'd0;
            first_lead <= 1'b1;
            rx_data    <= 8'd0;
            rx_valid   <= 1'b0;
        end else begin
            rx_valid <= 1'b0;

            if (cs_assert) begin
                // Load on select, so the first bit is on MISO before the
                // master's first clock edge - the mirror of the master's
                // CPHA=0 requirement.
                tx_sr      <= tx_hold;
                rx_sr      <= 8'd0;
                bit_cnt    <= 4'd0;
                first_lead <= 1'b1;
                reload     <= 1'b0;
            end else if (cs_active) begin
                if (do_sample) begin
                    rx_sr <= cfg_lsb_first ? {mosi_s[1], rx_sr[7:1]}
                                           : {rx_sr[6:0], mosi_s[1]};
                    if (bit_cnt == 4'd7) begin
                        rx_data  <= cfg_lsb_first ? {mosi_s[1], rx_sr[7:1]}
                                                  : {rx_sr[6:0], mosi_s[1]};
                        rx_valid <= 1'b1;
                        bit_cnt  <= 4'd0;
                        reload   <= 1'b1;      // reload at the next shift edge
                    end else begin
                        bit_cnt <= bit_cnt + 4'd1;
                    end
                end

                if (do_shift) begin
                    if (reload) begin
                        // The shift edge immediately after the eighth sample
                        // starts the next byte rather than advancing the old
                        // one. For CPHA=0 that is the trailing edge of the
                        // last bit; for CPHA=1 it is the leading edge of the
                        // next. Either way it lands before the master's next
                        // sampling edge, so MISO is valid in time.
                        tx_sr  <= tx_hold;
                        reload <= 1'b0;
                    end else if (cfg_cpha && first_lead) begin
                        first_lead <= 1'b0;     // the first bit is already out
                    end else begin
                        tx_sr <= cfg_lsb_first ? {1'b0, tx_sr[7:1]}
                                               : {tx_sr[6:0], 1'b0};
                    end
                end
            end
        end
    end

endmodule

`default_nettype wire
