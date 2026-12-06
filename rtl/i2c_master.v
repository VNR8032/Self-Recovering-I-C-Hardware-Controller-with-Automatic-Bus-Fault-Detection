// ---------------------------------------------------------------------------
// i2c_master - I2C master, 7-bit addressing
//
// I2C is an open-drain bus: nothing ever drives a line high. A device either
// pulls a line to ground or releases it and lets the pull-up resistor take it
// up. That single fact produces every interesting property of the protocol,
// and this module models it directly:
//
//   scl_low / sda_low   1 = pull the line to ground, 0 = release it
//   scl_i   / sda_i     the actual level on the bus, after the pull-up and
//                       after every other device has had its say
//
// On an FPGA these map onto an IOBUF with I tied to 0 and T driven by the
// inverse of *_low. Never assign a 1 to an I2C line.
//
// Reading the line back rather than assuming it followed is what makes two
// features possible, and both are implemented here:
//
//   Clock stretching - a slave that needs time holds SCL down after the
//       master releases it. The master must wait for SCL to actually read
//       high before timing the rest of the bit, not merely release it and
//       count clocks. A master that ignores this works perfectly against
//       fast devices and fails against slow ones.
//
//   Arbitration      - if the master releases SDA (writing a 1) but reads
//       back a 0, another master is driving the bus and won. The correct
//       response is to stop driving immediately, not to keep transmitting
//       into a collision.
//
// Every bit is four quarters of an SCL period:
//
//   q0  SCL low, SDA set up
//   q1  SCL released; wait here until it actually reads high (stretching)
//   q2  SCL high; sample SDA, check arbitration
//   q3  SCL pulled low again
// ---------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module i2c_master #(
    parameter integer DIV_W = 16
) (
    input  wire              clk,
    input  wire              rst_n,

    // Quarter of an SCL period, in clocks, minus one.
    // SCL frequency = f_clk / (4 * (cfg_div + 1)).
    input  wire [DIV_W-1:0]  cfg_div,

    input  wire [2:0]        cmd,
    input  wire              cmd_valid,
    output reg               cmd_done,      // one clock pulse

    input  wire [7:0]        wr_data,       // byte to send on CMD_WRITE
    input  wire              wr_ack,        // on CMD_READ: 0 = ACK, 1 = NACK

    output reg  [7:0]        rd_data,       // byte received on CMD_READ
    output reg               rd_ack,        // on CMD_WRITE: slave's ACK, 0 = ACKed

    output reg               arb_lost,      // sticky until the next START
    output wire              busy,

    input  wire              scl_i,
    input  wire              sda_i,
    output wire              scl_low,
    output wire              sda_low
);

    // Command 0 is "no command" and is simply never issued; it falls through
    // to the default branch below.
    localparam CMD_START = 3'd1;   // START or repeated START
    localparam CMD_STOP  = 3'd2;
    localparam CMD_WRITE = 3'd3;   // 8 bits out, then read the slave's ACK
    localparam CMD_READ  = 3'd4;   // 8 bits in, then send wr_ack

    localparam ST_IDLE  = 3'd0;
    localparam ST_START = 3'd1;
    localparam ST_STOP  = 3'd2;
    localparam ST_WRITE = 3'd3;
    localparam ST_READ  = 3'd4;
    localparam ST_WACK  = 3'd5;    // read the slave's acknowledge
    localparam ST_RACK  = 3'd6;    // drive our own acknowledge

    reg [2:0]       state;
    reg [1:0]       quarter;
    reg [DIV_W-1:0] divcnt;
    reg [3:0]       bit_idx;
    reg [7:0]       shifter;
    reg             cur_bit;       // the SDA level this bit is driving
    reg             scl_drv;       // 1 = pull SCL low
    reg             sda_drv;       // 1 = pull SDA low

    assign scl_low = scl_drv;
    assign sda_low = sda_drv;
    assign busy    = (state != ST_IDLE);

    // --- input synchronisers ----------------------------------------------
    // SCL and SDA are driven by other devices and are asynchronous to clk.
    reg [1:0] scl_s, sda_s;
    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            scl_s <= 2'b11;
            sda_s <= 2'b11;
        end else begin
            scl_s <= {scl_s[0], scl_i};
            sda_s <= {sda_s[0], sda_i};
        end
    end
    wire scl_sync = scl_s[1];
    wire sda_sync = sda_s[1];

    // A quarter elapses when the divider expires - except while waiting for a
    // stretching slave to let SCL go.
    //
    // The wait belongs to quarter *2*, not quarter 1. Each quarter's action
    // runs at the moment that quarter ends, so SCL is only released by the q1
    // action; throughout quarter 1 the master is still pulling it low itself,
    // and a stretch test there can never be true. Quarter 2 is the first
    // interval in which SCL is released and therefore the first in which
    // another device holding it down is observable - and it has to be
    // observed before q2's action samples SDA.
    wire div_done  = (divcnt == {DIV_W{1'b0}});
    wire stretched = (quarter == 2'd2) && !scl_drv && !scl_sync;
    wire q_done    = div_done && !stretched;

    always @(posedge clk or negedge rst_n) begin
        if (!rst_n) begin
            state    <= ST_IDLE;
            quarter  <= 2'd0;
            divcnt   <= {DIV_W{1'b0}};
            bit_idx  <= 4'd0;
            shifter  <= 8'd0;
            cur_bit  <= 1'b1;
            scl_drv  <= 1'b0;      // released: the bus idles high
            sda_drv  <= 1'b0;
            rd_data  <= 8'd0;
            rd_ack   <= 1'b1;
            arb_lost <= 1'b0;
            cmd_done <= 1'b0;
        end else begin
            cmd_done <= 1'b0;

            if (state == ST_IDLE) begin
                quarter <= 2'd0;
                divcnt  <= cfg_div;
                if (cmd_valid) begin
                    case (cmd)
                    CMD_START: begin
                        arb_lost <= 1'b0;    // a new transaction starts clean
                        state    <= ST_START;
                    end
                    CMD_STOP:  state <= ST_STOP;
                    CMD_WRITE: begin
                        shifter <= wr_data;
                        bit_idx <= 4'd0;
                        state   <= ST_WRITE;
                    end
                    CMD_READ: begin
                        shifter <= 8'd0;
                        bit_idx <= 4'd0;
                        state   <= ST_READ;
                    end
                    default: state <= ST_IDLE;
                    endcase
                end
            end else if (!q_done) begin
                if (div_done) begin
                    // Held in q1 waiting for a stretching slave to let SCL go.
                    // divcnt stays at zero; nothing else advances.
                    divcnt <= {DIV_W{1'b0}};
                end else begin
                    divcnt <= divcnt - {{(DIV_W-1){1'b0}}, 1'b1};
                end
            end else begin
                divcnt  <= cfg_div;
                quarter <= quarter + 2'd1;

                case (state)
                // START: release SDA, release SCL, then pull SDA low while
                // SCL is high. A repeated START uses the same sequence; the
                // initial release of SDA is what makes it work from either
                // a bus-idle or a mid-transaction state.
                ST_START: begin
                    case (quarter)
                    2'd0: begin sda_drv <= 1'b0; scl_drv <= 1'b1; end
                    2'd1: begin scl_drv <= 1'b0;                  end
                    2'd2: begin sda_drv <= 1'b1;                  end
                    2'd3: begin
                        scl_drv  <= 1'b1;
                        state    <= ST_IDLE;
                        cmd_done <= 1'b1;
                    end
                    endcase
                end

                // STOP: SDA low, release SCL, then release SDA while SCL is
                // high. Afterwards both lines are released and the bus is idle.
                ST_STOP: begin
                    case (quarter)
                    2'd0: begin sda_drv <= 1'b1; scl_drv <= 1'b1; end
                    2'd1: begin scl_drv <= 1'b0;                  end
                    2'd2: begin sda_drv <= 1'b0;                  end
                    2'd3: begin
                        state    <= ST_IDLE;
                        cmd_done <= 1'b1;
                    end
                    endcase
                end

                ST_WRITE: begin
                    case (quarter)
                    2'd0: begin
                        // MSB first. Driving a 1 means *releasing* the line.
                        cur_bit <= shifter[7];
                        sda_drv <= ~shifter[7];
                        scl_drv <= 1'b1;
                    end
                    2'd1: scl_drv <= 1'b0;
                    2'd2: begin
                        // Arbitration: we released SDA expecting a 1, but the
                        // bus reads 0, so another master is pulling it down
                        // and has won. Stop driving at once.
                        if (cur_bit && !sda_sync) begin
                            arb_lost <= 1'b1;
                            sda_drv  <= 1'b0;
                            scl_drv  <= 1'b0;
                            state    <= ST_IDLE;
                            cmd_done <= 1'b1;
                        end
                    end
                    2'd3: begin
                        scl_drv <= 1'b1;
                        shifter <= {shifter[6:0], 1'b0};
                        if (bit_idx == 4'd7) state <= ST_WACK;
                        else                 bit_idx <= bit_idx + 4'd1;
                    end
                    endcase
                end

                // Release SDA and read what the slave does with it. A low is
                // an acknowledge.
                ST_WACK: begin
                    case (quarter)
                    2'd0: begin sda_drv <= 1'b0; scl_drv <= 1'b1; end
                    2'd1: scl_drv <= 1'b0;
                    2'd2: rd_ack  <= sda_sync;
                    2'd3: begin
                        scl_drv  <= 1'b1;
                        state    <= ST_IDLE;
                        cmd_done <= 1'b1;
                    end
                    endcase
                end

                ST_READ: begin
                    case (quarter)
                    2'd0: begin sda_drv <= 1'b0; scl_drv <= 1'b1; end
                    2'd1: scl_drv <= 1'b0;
                    2'd2: shifter <= {shifter[6:0], sda_sync};
                    2'd3: begin
                        scl_drv <= 1'b1;
                        if (bit_idx == 4'd7) begin
                            rd_data <= shifter;   // updated at q2 above
                            state   <= ST_RACK;
                        end else begin
                            bit_idx <= bit_idx + 4'd1;
                        end
                    end
                    endcase
                end

                // Drive our own acknowledge. NACK on the final byte of a read
                // is how the master tells the slave to stop sending; a master
                // that always ACKs leaves the slave holding SDA and the next
                // STOP cannot be generated.
                ST_RACK: begin
                    case (quarter)
                    2'd0: begin sda_drv <= ~wr_ack; scl_drv <= 1'b1; end
                    2'd1: scl_drv <= 1'b0;
                    2'd2: ;
                    2'd3: begin
                        scl_drv  <= 1'b1;
                        sda_drv  <= 1'b0;
                        state    <= ST_IDLE;
                        cmd_done <= 1'b1;
                    end
                    endcase
                end

                default: state <= ST_IDLE;
                endcase
            end
        end
    end

endmodule

`default_nettype wire
