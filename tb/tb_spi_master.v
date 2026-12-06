// ---------------------------------------------------------------------------
// tb_spi_master
//
// Decodes the master's wire output directly, without using this project's own
// slave. That distinction matters: a master and a slave written by the same
// person can be wrong in the same way and still agree perfectly with each
// other. This testbench encodes what the *datasheets* say, independently:
//
//   mode 0  CPOL=0 CPHA=0   sample on the rising edge
//   mode 1  CPOL=0 CPHA=1   sample on the falling edge
//   mode 2  CPOL=1 CPHA=0   sample on the falling edge
//   mode 3  CPOL=1 CPHA=1   sample on the rising edge
//
// which collapses to: sample on the rising edge when CPOL == CPHA, on the
// falling edge otherwise.
// ---------------------------------------------------------------------------
`timescale 1ns / 1ps
`default_nettype none

module tb_spi_master;

`define DUMP_FILE  "tb_spi_master.vcd"
`define DUMP_SCOPE tb_spi_master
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

    reg        miso_r = 1'b1;
    wire       sck, mosi, cs_n;

    integer errors = 0;
    integer edge_count = 0;

    always #5 clk = ~clk;

    spi_master #(.DIV_W(8)) dut (
        .clk(clk), .rst_n(rst_n),
        .cfg_cpol(cpol), .cfg_cpha(cpha), .cfg_lsb_first(lsb),
        .cfg_div(8'd7),
        .tx_data(m_tx), .start(m_start), .hold_cs(m_hold),
        .rx_data(m_rx), .done(m_done), .busy(m_busy),
        .sck(sck), .mosi(mosi), .miso(miso_r), .cs_n(cs_n)
    );

    // Count every SCK transition while chip select is low. Exactly 16 are
    // required per byte: a master emitting 15 or 17 will still appear to work
    // against a forgiving slave and fail against a real device.
    always @(sck) begin
        if (!cs_n) edge_count = edge_count + 1;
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

    // Sample MOSI the way a real device would and drive MISO on the opposite
    // edge, so the master's receive path is checked against a source that
    // knows nothing about its internals.
    reg [7:0] captured;
    reg [7:0] miso_sr;

    task run_slave_model;
        input [7:0] to_send;
        integer i;
        reg     sample_on_rise;
        begin
            captured       = 8'd0;
            miso_sr        = to_send;
            sample_on_rise = (cpol == cpha);

            @(negedge cs_n);

            // CPHA=0 samples on the very first edge, so the first MISO bit
            // must be on the wire before it. CPHA=1 gets a drive edge first
            // and can wait.
            if (!cpha) miso_r = lsb ? miso_sr[0] : miso_sr[7];

            for (i = 0; i < 8; i = i + 1) begin
                if (cpha) begin
                    if (sample_on_rise) @(negedge sck); else @(posedge sck);
                    miso_r = lsb ? miso_sr[0] : miso_sr[7];
                end

                if (sample_on_rise) @(posedge sck); else @(negedge sck);
                if (lsb) captured = {mosi, captured[7:1]};
                else     captured = {captured[6:0], mosi};

                if (!cpha) begin
                    if (sample_on_rise) @(negedge sck); else @(posedge sck);
                    miso_sr = lsb ? {1'b0, miso_sr[7:1]} : {miso_sr[6:0], 1'b0};
                    miso_r  = lsb ? miso_sr[0] : miso_sr[7];
                end else begin
                    miso_sr = lsb ? {1'b0, miso_sr[7:1]} : {miso_sr[6:0], 1'b0};
                end
            end
        end
    endtask

    task master_send;
        input [7:0] d;
        begin
            @(negedge clk);
            m_tx    = d;
            m_start = 1'b1;
            @(negedge clk);
            m_start = 1'b0;
        end
    endtask

    integer mode, order, k;
    reg [7:0] a, b;

    initial begin
        $display("tb_spi_master");

        repeat (4) @(posedge clk);
        rst_n = 1'b1;
        @(negedge clk);

        expect_eq("cs idles high", cs_n, 1);
        expect_eq("busy low at reset", m_busy, 0);

        for (order = 0; order < 2; order = order + 1) begin
            lsb = order[0];
            for (mode = 0; mode < 4; mode = mode + 1) begin
                cpol = mode[1];
                cpha = mode[0];
                @(negedge clk);
                expect_eq("sck parks at cpol", sck, cpol);

                for (k = 0; k < 3; k = k + 1) begin
                    a = (k == 0) ? 8'hA5 : (k == 1) ? 8'h01 : 8'hFE;
                    b = (k == 0) ? 8'h3C : (k == 1) ? 8'h80 : 8'h7F;

                    edge_count = 0;
                    fork
                        master_send(a);
                        run_slave_model(b);
                    join
                    while (!m_done) @(negedge clk);
                    @(negedge clk);

                    if (captured !== a) begin
                        $display("  FAIL mode %0d lsb=%0d: wire carried 0x%0h, expected 0x%0h",
                                 mode, order, captured, a);
                        errors = errors + 1;
                    end
                    if (m_rx !== b) begin
                        $display("  FAIL mode %0d lsb=%0d: master read 0x%0h, expected 0x%0h",
                                 mode, order, m_rx, b);
                        errors = errors + 1;
                    end
                    if (edge_count !== 16) begin
                        $display("  FAIL mode %0d lsb=%0d: %0d sck edges, expected 16",
                                 mode, order, edge_count);
                        errors = errors + 1;
                    end
                end
                $display("  ok   mode %0d (cpol=%0d cpha=%0d) lsb_first=%0d",
                         mode, cpol, cpha, order);
            end
        end

        // Chip select must return high between transfers, and SCK must be back
        // at its idle level before it does - a CS edge while SCK is still
        // moving looks like an extra clock to the device on the far end.
        cpol = 1'b1; cpha = 1'b0; lsb = 1'b0;
        @(negedge clk);
        fork
            master_send(8'h5A);
            run_slave_model(8'hA5);
        join
        while (!m_done) @(negedge clk);
        repeat (4) @(negedge clk);
        expect_eq("cs released after transfer", cs_n, 1);
        expect_eq("sck returned to idle level", sck, cpol);
        $display("  ok   chip select and clock return to idle");

        $display("tb_spi_master: %0d error(s)", errors);
        if (errors != 0) $fatal(1, "tb_spi_master FAILED");
        $finish;
    end

    initial begin
        #20_000_000;
        $fatal(1, "tb_spi_master TIMEOUT");
    end

endmodule

`default_nettype wire
