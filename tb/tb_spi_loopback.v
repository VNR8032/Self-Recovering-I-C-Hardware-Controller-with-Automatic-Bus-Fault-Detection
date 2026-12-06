// ---------------------------------------------------------------------------
// tb_spi_loopback
//
// Master and slave wired together over four real wires. Every one of the four
// SPI modes is exercised in both bit orders, in both directions at once -
// SPI is full duplex, so each transfer checks the master's MOSI path and the
// slave's MISO path simultaneously.
//
// This catches the classic off-by-one-bit family of bugs, because a master and
// slave that are *both* wrong in the same way would still agree with each
// other on MOSI but disagree on MISO, and the CPHA=1 shift timing differs
// between the two sides.
// ---------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module tb_spi_loopback;

`define DUMP_FILE  "tb_spi_loopback.vcd"
`define DUMP_SCOPE tb_spi_loopback
`include "tb_dump.vh"

    reg        clk = 1'b0;
    reg        rst_n = 1'b0;

    reg        cpol = 1'b0;
    reg        cpha = 1'b0;
    reg        lsb  = 1'b0;

    reg  [7:0] m_tx = 8'd0;
    reg        m_start = 1'b0;
    reg        m_hold = 1'b0;
    wire [7:0] m_rx;
    wire       m_done, m_busy;

    reg  [7:0] s_tx = 8'd0;
    reg        s_load = 1'b0;
    wire [7:0] s_rx;
    wire       s_valid;

    wire sck, mosi, miso, cs_n;

    integer errors = 0;

    always #5 clk = ~clk;

    spi_master #(.DIV_W(8)) u_m (
        .clk(clk), .rst_n(rst_n),
        .cfg_cpol(cpol), .cfg_cpha(cpha), .cfg_lsb_first(lsb),
        .cfg_div(8'd7),
        .tx_data(m_tx), .start(m_start), .hold_cs(m_hold),
        .rx_data(m_rx), .done(m_done), .busy(m_busy),
        .sck(sck), .mosi(mosi), .miso(miso), .cs_n(cs_n)
    );

    spi_slave u_s (
        .clk(clk), .rst_n(rst_n),
        .cfg_cpol(cpol), .cfg_cpha(cpha), .cfg_lsb_first(lsb),
        .tx_data(s_tx), .tx_load(s_load),
        .rx_data(s_rx), .rx_valid(s_valid),
        .sck(sck), .mosi(mosi), .miso(miso), .cs_n(cs_n)
    );

    // Latch what the slave received so it can be checked after the transfer.
    reg [7:0] slave_got;
    reg       slave_saw;
    always @(posedge clk) begin
        if (s_valid) begin
            slave_got <= s_rx;
            slave_saw <= 1'b1;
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

    // Hand the slave its next outgoing byte.
    task slave_load;
        input [7:0] d;
        begin
            @(negedge clk);
            s_tx   = d;
            s_load = 1'b1;
            @(negedge clk);
            s_load = 1'b0;
        end
    endtask

    // Kick off one byte without waiting for it.
    task master_start;
        input [7:0] d;
        input       hold;
        begin
            @(negedge clk);
            m_tx    = d;
            m_hold  = hold;
            m_start = 1'b1;
            @(negedge clk);
            m_start = 1'b0;
        end
    endtask

    task master_wait;
        begin
            while (!m_done) @(negedge clk);
            @(negedge clk);
        end
    endtask

    // One full-duplex byte exchange, chip select dropping afterwards.
    task exchange;
        input [7:0] from_master;
        input [7:0] from_slave;
        input       hold;
        begin
            slave_saw = 1'b0;
            slave_load(from_slave);
            master_start(from_master, hold);
            master_wait();
        end
    endtask

    integer mode, order, k;
    reg [7:0] a, b;

    initial begin
        $display("tb_spi_loopback");

        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        @(negedge clk);

        expect_eq("cs idle high", cs_n, 1);

        for (order = 0; order < 2; order = order + 1) begin
            lsb = order[0];
            for (mode = 0; mode < 4; mode = mode + 1) begin
                cpol = mode[1];
                cpha = mode[0];
                @(negedge clk);

                // SCK must be parked at CPOL between transfers, or the slave
                // sees a spurious first edge when the master starts.
                expect_eq("sck idles at cpol", sck, cpol);

                for (k = 0; k < 4; k = k + 1) begin
                    a = (k == 0) ? 8'hA5 : (k == 1) ? 8'h00 :
                        (k == 2) ? 8'hFF : 8'h5A;
                    b = (k == 0) ? 8'h3C : (k == 1) ? 8'hFF :
                        (k == 2) ? 8'h00 : 8'hC3;

                    exchange(a, b, 1'b0);

                    if (m_rx !== b) begin
                        $display("  FAIL mode %0d lsb=%0d: master got 0x%0h, expected 0x%0h",
                                 mode, order, m_rx, b);
                        errors = errors + 1;
                    end
                    if (!slave_saw) begin
                        $display("  FAIL mode %0d lsb=%0d: slave saw no byte", mode, order);
                        errors = errors + 1;
                    end else if (slave_got !== a) begin
                        $display("  FAIL mode %0d lsb=%0d: slave got 0x%0h, expected 0x%0h",
                                 mode, order, slave_got, a);
                        errors = errors + 1;
                    end
                end
                $display("  ok   mode %0d (cpol=%0d cpha=%0d) lsb_first=%0d",
                         mode, cpol, cpha, order);
            end
        end

        // --- multi-byte transaction with chip select held ------------------
        // A register read cannot be framed by hardware chip select that drops
        // between bytes, which is why hold_cs exists.
        // Note the ordering: each byte is handed to the slave *while the
        // previous one is still in flight*. That is a requirement of the
        // protocol rather than a quirk of this core - with chip select held,
        // the shift register reloads at the byte boundary, so byte N+1 has to
        // be there before byte N has finished clocking out.
        cpol = 1'b0; cpha = 1'b0; lsb = 1'b0;
        @(negedge clk);

        slave_load(8'h11);
        master_start(8'h9F, 1'b1);
        slave_load(8'h22);              // queued during byte 1
        master_wait();
        expect_eq("held cs stays low", cs_n, 0);
        expect_eq("first byte of burst", m_rx, 8'h11);

        master_start(8'h00, 1'b1);
        slave_load(8'h33);              // queued during byte 2
        master_wait();
        expect_eq("cs still low mid-burst", cs_n, 0);
        expect_eq("second byte of burst", m_rx, 8'h22);

        master_start(8'h00, 1'b0);
        master_wait();
        expect_eq("third byte of burst", m_rx, 8'h33);
        repeat (4) @(negedge clk);
        expect_eq("cs released at end of burst", cs_n, 1);
        $display("  ok   multi-byte transaction with cs held");

        $display("tb_spi_loopback: %0d error(s)", errors);
        if (errors != 0) $fatal(1, "tb_spi_loopback FAILED");
        $finish;
    end

    initial begin
        #20_000_000;
        $fatal(1, "tb_spi_loopback TIMEOUT");
    end

endmodule

`default_nettype wire
