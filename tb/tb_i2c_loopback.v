// ---------------------------------------------------------------------------
// tb_i2c_loopback
//
// Master and slave on a modelled open-drain bus. The bus itself is the
// interesting part of the model:
//
//     wire scl = (m_scl_low | s_scl_low) ? 1'b0 : 1'b1;
//
// Nothing drives a 1. Each device either pulls the line down or releases it,
// and the pull-up decides the result - a wired-AND. Every protocol feature
// tested below falls out of that: acknowledge, clock stretching, and
// arbitration are all just "somebody else is pulling this line".
//
// A testbench that connected the two devices with ordinary wires would still
// pass the simple read and write cases and would be unable to represent any of
// the rest.
// ---------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module tb_i2c_loopback;

`define DUMP_FILE  "tb_i2c_loopback.vcd"
`define DUMP_SCOPE tb_i2c_loopback
`include "tb_dump.vh"

    localparam CMD_START = 3'd1;
    localparam CMD_STOP  = 3'd2;
    localparam CMD_WRITE = 3'd3;
    localparam CMD_READ  = 3'd4;

    localparam [6:0] SLAVE_ADDR = 7'h50;

    reg clk = 1'b0;
    reg rst_n = 1'b0;

    always #5 clk = ~clk;

    // --- master ------------------------------------------------------------
    reg  [2:0] m_cmd = 3'd0;
    reg        m_cmd_valid = 1'b0;
    wire       m_cmd_done;
    reg  [7:0] m_wr_data = 8'd0;
    reg        m_wr_ack = 1'b0;
    wire [7:0] m_rd_data;
    wire       m_rd_ack;
    wire       m_arb_lost;
    wire       m_busy;
    wire       m_scl_low, m_sda_low;

    // --- slave -------------------------------------------------------------
    reg        s_stretch = 1'b0;
    reg  [7:0] s_tx = 8'd0;
    wire [7:0] s_rx;
    wire       s_rx_valid;
    wire       s_addressed;
    wire       s_scl_low, s_sda_low;

    // --- the bus -----------------------------------------------------------
    // Wired-AND with a pull-up. A testbench-only override lets a second,
    // imaginary master pull SDA down so arbitration can be provoked.
    reg  force_sda_low = 1'b0;
    reg  force_scl_low = 1'b0;

    wire scl = (m_scl_low | s_scl_low | force_scl_low) ? 1'b0 : 1'b1;
    wire sda = (m_sda_low | s_sda_low | force_sda_low) ? 1'b0 : 1'b1;

    integer errors = 0;

    i2c_master #(.DIV_W(16)) u_m (
        .clk(clk), .rst_n(rst_n),
        .cfg_div(16'd7),
        .cmd(m_cmd), .cmd_valid(m_cmd_valid), .cmd_done(m_cmd_done),
        .wr_data(m_wr_data), .wr_ack(m_wr_ack),
        .rd_data(m_rd_data), .rd_ack(m_rd_ack),
        .arb_lost(m_arb_lost), .busy(m_busy),
        .scl_i(scl), .sda_i(sda),
        .scl_low(m_scl_low), .sda_low(m_sda_low)
    );

    i2c_slave #(.STRETCH_CLKS(40)) u_s (
        .clk(clk), .rst_n(rst_n),
        .cfg_addr(SLAVE_ADDR), .cfg_stretch(s_stretch),
        .tx_data(s_tx),
        .rx_data(s_rx), .rx_valid(s_rx_valid), .addressed(s_addressed),
        .scl_i(scl), .sda_i(sda),
        .scl_low(s_scl_low), .sda_low(s_sda_low)
    );

    // Record everything the slave receives.
    reg [7:0] slave_log [0:15];
    integer   slave_n = 0;
    always @(posedge clk) begin
        if (s_rx_valid) begin
            slave_log[slave_n[3:0]] <= s_rx;
            slave_n <= slave_n + 1;
        end
    end

    task expect_eq;
        input [255:0] what;
        input integer got;
        input integer want;
        begin
            if (got !== want) begin
                $display("  FAIL %0s: got 0x%0h, expected 0x%0h", what, got, want);
                errors = errors + 1;
            end
        end
    endtask

    // --- master command helpers -------------------------------------------
    task do_cmd;
        input [2:0] c;
        input [7:0] d;
        input       a;
        begin
            @(negedge clk);
            m_cmd       = c;
            m_wr_data   = d;
            m_wr_ack    = a;
            m_cmd_valid = 1'b1;
            @(negedge clk);
            m_cmd_valid = 1'b0;
            while (!m_cmd_done) @(negedge clk);
            @(negedge clk);
        end
    endtask

    task i2c_start;               begin do_cmd(CMD_START, 8'd0, 1'b0); end endtask
    task i2c_stop;                begin do_cmd(CMD_STOP,  8'd0, 1'b0); end endtask
    task i2c_write; input [7:0] d; begin do_cmd(CMD_WRITE, d, 1'b0);   end endtask
    task i2c_read;  input ack;     begin do_cmd(CMD_READ, 8'd0, ~ack); end endtask

    integer k;

    initial begin
        $display("tb_i2c_loopback");

        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        repeat (4) @(negedge clk);

        expect_eq("scl idles high", scl, 1);
        expect_eq("sda idles high", sda, 1);

        // --- write transaction ---------------------------------------------
        slave_n = 0;
        i2c_start();
        i2c_write({SLAVE_ADDR, 1'b0});
        expect_eq("address ACKed", m_rd_ack, 0);
        expect_eq("slave reports addressed", s_addressed, 1);

        i2c_write(8'hDE);
        expect_eq("data byte 1 ACKed", m_rd_ack, 0);
        i2c_write(8'hAD);
        expect_eq("data byte 2 ACKed", m_rd_ack, 0);
        i2c_stop();

        expect_eq("slave received two bytes", slave_n, 2);
        expect_eq("slave byte 1", slave_log[0], 8'hDE);
        expect_eq("slave byte 2", slave_log[1], 8'hAD);
        expect_eq("bus released after stop", sda, 1);
        expect_eq("scl released after stop", scl, 1);

        // The slave has to *notice* the STOP, not merely stop being clocked.
        // One that keeps waiting for more data stays selected and will happily
        // treat the next transfer's address byte as payload.
        repeat (20) @(negedge clk);
        expect_eq("slave deselected by STOP", s_addressed, 0);
        $display("  ok   write transaction");

        // --- addressing a device that is not there --------------------------
        // The absent device does not pull SDA down during the acknowledge bit,
        // so the master reads a 1. Distinguishing that from a timeout is the
        // whole point of returning the ACK bit.
        i2c_start();
        i2c_write({7'h21, 1'b0});
        expect_eq("absent device NACKs", m_rd_ack, 1);
        i2c_stop();
        $display("  ok   NACK from an absent address");

        // --- read transaction -----------------------------------------------
        // Note the ordering of s_tx: each byte is staged *before* the previous
        // one has been acknowledged. The slave latches its next outgoing byte
        // during the acknowledge bit, because it must already be driving the
        // first data bit on the falling edge immediately after. A slave cannot
        // wait to be asked - which is why real I2C slaves are written around a
        // shadow register rather than a plain output port.
        s_tx = 8'h5A;
        i2c_start();
        i2c_write({SLAVE_ADDR, 1'b1});
        expect_eq("read address ACKed", m_rd_ack, 0);

        s_tx = 8'h3C;                         // staged for the second byte
        i2c_read(1'b1);                       // ACK: another byte please
        expect_eq("read byte 1", m_rd_data, 8'h5A);

        s_tx = 8'hC3;                         // staged for the third
        i2c_read(1'b1);
        expect_eq("read byte 2", m_rd_data, 8'h3C);

        i2c_read(1'b0);                       // NACK: that was the last one
        expect_eq("read byte 3", m_rd_data, 8'hC3);

        // The NACK is the only way the master can tell a transmitting slave to
        // stop. Checked before the STOP, because a slave that missed it is
        // still driving SDA for the next byte - which is precisely what makes
        // the STOP impossible to generate.
        repeat (20) @(negedge clk);
        expect_eq("slave released on NACK", s_addressed, 0);
        expect_eq("slave stopped driving sda", s_sda_low, 0);

        i2c_stop();
        expect_eq("bus released after read", sda, 1);
        $display("  ok   read transaction with final NACK");

        // --- repeated START: the register-read pattern -----------------------
        // A STOP here would release the bus and let another master interleave
        // between the pointer write and the data read, returning data from
        // the wrong register.
        slave_n = 0;
        s_tx    = 8'h77;
        i2c_start();
        i2c_write({SLAVE_ADDR, 1'b0});
        expect_eq("pointer phase ACKed", m_rd_ack, 0);
        i2c_write(8'h0B);                     // register pointer
        expect_eq("pointer byte ACKed", m_rd_ack, 0);

        i2c_start();                          // repeated START, no STOP
        i2c_write({SLAVE_ADDR, 1'b1});
        expect_eq("repeated-start address ACKed", m_rd_ack, 0);
        i2c_read(1'b0);
        expect_eq("register value", m_rd_data, 8'h77);
        i2c_stop();

        expect_eq("slave saw only the pointer byte", slave_n, 1);
        expect_eq("pointer byte value", slave_log[0], 8'h0B);
        $display("  ok   repeated START for a register read");

        // --- clock stretching ------------------------------------------------
        // The slave now holds SCL down after each acknowledge. The master must
        // wait for SCL to actually read high rather than releasing it and
        // counting clocks. This passes only because the master polls the line.
        s_stretch = 1'b1;
        slave_n   = 0;
        s_tx      = 8'hA5;
        @(negedge clk);

        i2c_start();
        i2c_write({SLAVE_ADDR, 1'b0});
        expect_eq("stretched address ACKed", m_rd_ack, 0);
        i2c_write(8'h42);
        expect_eq("stretched data ACKed", m_rd_ack, 0);
        i2c_stop();
        expect_eq("slave got the byte despite stretching", slave_log[0], 8'h42);

        i2c_start();
        i2c_write({SLAVE_ADDR, 1'b1});
        i2c_read(1'b0);
        expect_eq("stretched read byte", m_rd_data, 8'hA5);
        i2c_stop();
        s_stretch = 1'b0;
        @(negedge clk);
        $display("  ok   survives slave clock stretching");

        // --- arbitration loss --------------------------------------------------
        // Another master pulls SDA down while this one is trying to transmit a
        // 1. Reading the line back is the only way to notice; a master that
        // assumed its own output would keep transmitting into the collision
        // and corrupt the other master's transfer as well as its own.
        i2c_start();
        force_sda_low = 1'b1;
        do_cmd(CMD_WRITE, 8'hFF, 1'b0);       // all ones: every bit releases SDA
        force_sda_low = 1'b0;
        expect_eq("arbitration loss detected", m_arb_lost, 1);
        expect_eq("master stopped driving sda", m_sda_low, 0);
        expect_eq("master stopped driving scl", m_scl_low, 0);
        @(negedge clk);
        $display("  ok   arbitration loss is detected and the master backs off");

        // A fresh START clears the flag and the bus works again.
        slave_n = 0;
        i2c_start();
        expect_eq("arb_lost cleared by a new start", m_arb_lost, 0);
        i2c_write({SLAVE_ADDR, 1'b0});
        expect_eq("recovered: address ACKed", m_rd_ack, 0);
        i2c_write(8'h99);
        i2c_stop();
        expect_eq("recovered: byte delivered", slave_log[0], 8'h99);
        $display("  ok   recovers after losing arbitration");

        // --- a longer burst ----------------------------------------------------
        slave_n = 0;
        i2c_start();
        i2c_write({SLAVE_ADDR, 1'b0});
        for (k = 0; k < 8; k = k + 1) begin
            i2c_write(8'h10 + k[7:0]);
            expect_eq("burst byte ACKed", m_rd_ack, 0);
        end
        i2c_stop();
        expect_eq("burst length", slave_n, 8);
        for (k = 0; k < 8; k = k + 1) begin
            expect_eq("burst order", slave_log[k[3:0]], 8'h10 + k[7:0]);
        end
        $display("  ok   eight-byte burst");

        $display("tb_i2c_loopback: %0d error(s)", errors);
        if (errors != 0) $fatal(1, "tb_i2c_loopback FAILED");
        $finish;
    end

    initial begin
        #50_000_000;
        $fatal(1, "tb_i2c_loopback TIMEOUT");
    end

endmodule

`default_nettype wire
