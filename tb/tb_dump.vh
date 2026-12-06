// Shared waveform-dump hook. Include inside a testbench module and pass
// +dump on the simulator command line to produce <module>.vcd.
//
// Kept behind a plusarg rather than always on: a VCD of a full UART frame at
// clock resolution is tens of megabytes, and CI has no use for it.
initial begin
    if ($test$plusargs("dump")) begin
        $dumpfile(`DUMP_FILE);
        $dumpvars(0, `DUMP_SCOPE);
    end
end
