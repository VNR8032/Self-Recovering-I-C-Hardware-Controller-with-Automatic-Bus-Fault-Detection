// ---------------------------------------------------------------------------
// i2c_slave - I2C slave, 7-bit addressing
//
// Same open-drain convention as the master: *_low means "pull this line to
// ground", and releasing is how a 1 is transmitted.
//
// The slave has no clock of its own on the bus. SCL and SDA arrive
// asynchronously, so both are synchronised and then edge-detected; SCL is
// never used as a clock. Everything below hangs off two rules that the
// protocol imposes:
//
//   sample on the rising edge of SCL     - the master guarantees SDA is stable
//   change SDA on the falling edge only  - changing it while SCL is high is
//                                          how START and STOP are defined, so
//                                          doing it accidentally corrupts the
//                                          bus rather than merely the byte
//
// cfg_stretch holds SCL low for a while after each acknowledge. Real slaves do
// this when they need thinking time, and a master that ignores it will appear
// to work against fast devices and fail against slow ones. It is here so the
// master's stretch handling is actually exercised rather than assumed.
// ---------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module i2c_slave #(
    parameter integer STRETCH_CLKS = 200
) (
    input  wire       clk,
    input  wire       rst_n,

    input  wire [6:0] cfg_addr,
    input  wire       cfg_stretch,

    input  wire [7:0] tx_data,      // byte returned on a read
    output reg  [7:0] rx_data,
    output reg        rx_valid,     // one clock pulse per byte received
    output reg        addressed,    // high while this slave owns the transfer

    input  wire       scl_i,
    input  wire       sda_i,
    output wire       scl_low,
    output wire       sda_low
);

    // The acknowledge bit gets its own state in every phase. Encoding it as
    // "bit counter == 8" instead looks tidier and is a trap: the counter is
    // also zero immediately after a START, so the first falling edge of a new
    // transfer is indistinguishable from the end of an acknowledge. That
    // ambiguity sent this slave straight back to idle on every transaction.
    localparam S_IDLE     = 3'd0;
    localparam S_ADDR     = 3'd1;
    localparam S_ADDR_ACK = 3'd2;
    localparam S_RX       = 3'd3;   // master writing, slave receiving
    localparam S_RX_ACK   = 3'd4;
    localparam S_TX       = 3'd5;   // master reading, slave transmitting
    localparam S_TX_ACK   = 3'd6;

    // --- synchronise and edge-detect --------------------------------------
    reg [2:0] scl_s;
    reg [2:0] sda_s;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            scl_s <= 3'b111;
            sda_s <= 3'b111;
        end else begin
            scl_s <= {scl_s[1:0], scl_i};
            sda_s <= {sda_s[1:0], sda_i};
        end
    end

    wire scl_sync = scl_s[1];
    wire sda_sync = sda_s[1];
    wire scl_rise = ~scl_s[2] &  scl_s[1];
    wire scl_fall =  scl_s[2] & ~scl_s[1];
    wire sda_rise = ~sda_s[2] &  sda_s[1];
    wire sda_fall =  sda_s[2] & ~sda_s[1];

    // START and STOP are defined entirely by SDA moving while SCL is high.
    wire start_det = sda_fall && scl_sync;
    wire stop_det  = sda_rise && scl_sync;

    reg [2:0] state;
    reg [3:0] bit_cnt;      // 0..7 data bits, 8 = the acknowledge bit
    reg [7:0] shifter;
    reg [7:0] tx_sr;
    reg       sda_drv;
    reg       scl_drv;
    reg       rw;           // 1 = master is reading
    reg       match;

    reg [15:0] stretch_cnt;
    // Set while SCL is high, acted on at the next falling edge. Pulling SCL
    // low the moment we decide to stretch would drive it low *while it is
    // high*, which is a bus fault rather than a stretch.
    reg        stretch_pending;

    assign sda_low = sda_drv;
    assign scl_low = scl_drv;


    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state           <= S_IDLE;
            bit_cnt         <= 4'd0;
            shifter         <= 8'd0;
            tx_sr           <= 8'd0;
            sda_drv         <= 1'b0;
            scl_drv         <= 1'b0;
            rw              <= 1'b0;
            match           <= 1'b0;
            rx_data         <= 8'd0;
            rx_valid        <= 1'b0;
            addressed       <= 1'b0;
            stretch_cnt     <= 16'd0;
            stretch_pending <= 1'b0;
        end else begin
            rx_valid <= 1'b0;

            // --- release SCL when the stretch timer expires ----------------
            // Kept outside the protocol state machine so a stretch can never
            // be lost to a state transition.
            if (stretch_cnt != 16'd0) begin
                stretch_cnt <= stretch_cnt - 16'd1;
                if (stretch_cnt == 16'd1) scl_drv <= 1'b0;
            end

            // --- START and STOP override everything -----------------------
            if (start_det) begin
                // Also covers a repeated START: the transfer restarts from the
                // address phase without the bus ever going idle.
                state           <= S_ADDR;
                bit_cnt         <= 4'd0;
                shifter         <= 8'd0;
                sda_drv         <= 1'b0;
                addressed       <= 1'b0;
                match           <= 1'b0;
                stretch_pending <= 1'b0;
            end else if (stop_det) begin
                state           <= S_IDLE;
                bit_cnt         <= 4'd0;
                sda_drv         <= 1'b0;
                addressed       <= 1'b0;
                match           <= 1'b0;
                stretch_pending <= 1'b0;
            end else begin

                // ---------------- sample on the rising edge ----------------
                if (scl_rise) begin
                    case (state)
                    S_ADDR: begin
                        shifter <= {shifter[6:0], sda_sync};
                        if (bit_cnt == 4'd7) begin
                            state   <= S_ADDR_ACK;
                            bit_cnt <= 4'd0;
                        end else begin
                            bit_cnt <= bit_cnt + 4'd1;
                        end
                    end

                    S_ADDR_ACK: begin
                        // The acknowledge bit is on the bus now; decide what
                        // the transfer becomes once SCL falls again.
                        if (match) begin
                            state <= rw ? S_TX : S_RX;
                            if (cfg_stretch) stretch_pending <= 1'b1;
                        end else begin
                            state <= S_IDLE;
                        end
                        bit_cnt <= 4'd0;
                    end

                    S_RX: begin
                        shifter <= {shifter[6:0], sda_sync};
                        if (bit_cnt == 4'd7) begin
                            rx_data  <= {shifter[6:0], sda_sync};
                            rx_valid <= 1'b1;
                            state    <= S_RX_ACK;
                            bit_cnt  <= 4'd0;
                        end else begin
                            bit_cnt <= bit_cnt + 4'd1;
                        end
                    end

                    S_RX_ACK: begin
                        state   <= S_RX;
                        bit_cnt <= 4'd0;
                        if (cfg_stretch) stretch_pending <= 1'b1;
                    end

                    S_TX: begin
                        if (bit_cnt == 4'd7) begin
                            state   <= S_TX_ACK;
                            bit_cnt <= 4'd0;
                        end else begin
                            bit_cnt <= bit_cnt + 4'd1;
                        end
                    end

                    S_TX_ACK: begin
                        // The master's acknowledge. A NACK means it wants no
                        // more bytes, so stop driving and wait for the STOP or
                        // repeated START that has to follow. A slave that kept
                        // transmitting here would hold SDA low and make the
                        // STOP impossible to generate.
                        if (sda_sync) begin
                            state     <= S_IDLE;
                            addressed <= 1'b0;
                        end else begin
                            state   <= S_TX;
                            tx_sr   <= tx_data;
                            bit_cnt <= 4'd0;
                            if (cfg_stretch) stretch_pending <= 1'b1;
                        end
                    end

                    default: ;
                    endcase
                end

                // ---------------- drive on the falling edge ----------------
                // SDA may only change while SCL is low. Changing it while SCL
                // is high is the definition of START and STOP, so doing it by
                // accident corrupts the bus rather than merely the byte.
                if (scl_fall) begin
                    if (stretch_pending) begin
                        scl_drv         <= 1'b1;
                        stretch_cnt     <= STRETCH_CLKS[15:0];
                        stretch_pending <= 1'b0;
                    end

                    case (state)
                    S_ADDR: sda_drv <= 1'b0;          // listening

                    S_ADDR_ACK: begin
                        // Eight bits are in, so the address and direction are
                        // known. Acknowledge by pulling SDA low; stay silent
                        // to NACK.
                        if (shifter[7:1] == cfg_addr) begin
                            sda_drv   <= 1'b1;
                            match     <= 1'b1;
                            addressed <= 1'b1;
                            rw        <= shifter[0];
                            if (shifter[0]) tx_sr <= tx_data;
                        end else begin
                            sda_drv <= 1'b0;
                            match   <= 1'b0;
                        end
                    end

                    S_RX:     sda_drv <= 1'b0;
                    S_RX_ACK: sda_drv <= 1'b1;        // acknowledge every byte

                    S_TX: begin
                        // Present the next bit, MSB first, and advance.
                        // sda_drv takes the old tx_sr[7] because both are
                        // non-blocking, so the bit driven here is the one that
                        // has not been sent yet.
                        sda_drv <= ~tx_sr[7];
                        tx_sr   <= {tx_sr[6:0], 1'b0};
                    end

                    S_TX_ACK: sda_drv <= 1'b0;        // release for the master

                    default:  sda_drv <= 1'b0;
                    endcase
                end
            end
        end
    end

endmodule

`default_nettype wire
