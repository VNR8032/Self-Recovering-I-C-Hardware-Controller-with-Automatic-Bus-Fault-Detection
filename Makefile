# ---------------------------------------------------------------------------
# verilog-spi-i2c
#
#   make sim                run every testbench under Icarus Verilog
#   make TB=tb_i2c_loopback run one testbench
#   make wave TB=...        run it with waveform capture, writes <tb>.vcd
#   make xsim               run every testbench under Vivado xsim
#   make lint               elaborate each top with warnings, no simulation
#   make synth              out-of-context synthesis: area and Fmax
#   make clean
#
# The testbenches are plain Verilog-2001 and run unmodified on both Icarus and
# Vivado xsim. CI needs a simulator it can apt-install; a Vivado flow needs the
# same testbenches to still work.
# ---------------------------------------------------------------------------

IVERILOG ?= iverilog
VVP      ?= vvp
XVLOG    ?= xvlog
XELAB    ?= xelab
XSIM     ?= xsim
WAVEVIEW ?= gtkwave
PART     ?= xc7z020clg484-1

RTL   := $(wildcard rtl/*.v)
TBS   := $(basename $(notdir $(wildcard tb/tb_*.v)))
TOPS  := spi_master spi_slave i2c_master i2c_slave
BUILD := build

IVFLAGS := -g2012 -Wall -I tb

.PHONY: all sim lint wave xsim synth clean

all: sim

# --- Icarus ---------------------------------------------------------------
sim:
ifeq ($(TB),)
	@fail=0; \
	for t in $(TBS); do \
	    $(MAKE) --no-print-directory run-$$t || fail=1; \
	    echo ""; \
	done; \
	if [ $$fail -ne 0 ]; then echo "SOME TESTBENCHES FAILED"; exit 1; fi; \
	echo "all testbenches passed"
else
	@$(MAKE) --no-print-directory run-$(TB)
endif

run-%: $(BUILD)/%.vvp
	@$(VVP) $<

$(BUILD)/%.vvp: tb/%.v $(RTL) tb/tb_dump.vh | $(BUILD)
	@$(IVERILOG) $(IVFLAGS) -o $@ $(RTL) $<

# --- waveforms ------------------------------------------------------------
wave: $(BUILD)/$(TB).vvp
ifeq ($(TB),)
	@echo "usage: make wave TB=tb_i2c_loopback"; exit 1
endif
	@$(VVP) $(BUILD)/$(TB).vvp +dump
	@echo "wrote $(TB).vcd"
	@command -v $(WAVEVIEW) >/dev/null 2>&1 && $(WAVEVIEW) $(TB).vcd || \
	    echo "(open $(TB).vcd in GTKWave, Surfer, or Vivado to view)"

# --- Vivado xsim ----------------------------------------------------------
# Pass/fail comes from the testbench's own summary line, not from tool exit
# status: xsim reports success even when the simulation called $fatal.
xsim:
	@mkdir -p $(BUILD)/xsim
	@fail=0; \
	for t in $(TBS); do \
	    echo "=== xsim $$t ==="; \
	    ( cd $(BUILD)/xsim && \
	      $(XVLOG) --nolog $(addprefix ../../,$(RTL)) ../../tb/$$t.v -i ../../tb \
	          > xvlog.log 2>&1 && \
	      $(XELAB) --nolog -debug off -s $${t}_snap $$t > xelab.log 2>&1 && \
	      $(XSIM) --nolog $${t}_snap -runall > $$t.log 2>&1 ) ; \
	    if grep -q "0 error(s)" $(BUILD)/xsim/$$t.log 2>/dev/null; then \
	        grep -E "^(  ok|  FAIL|$$t:)" $(BUILD)/xsim/$$t.log || true; \
	    else \
	        echo "  FAILED - see $(BUILD)/xsim/"; \
	        tail -20 $(BUILD)/xsim/$$t.log 2>/dev/null || true; \
	        fail=1; \
	    fi; \
	done; \
	if [ $$fail -ne 0 ]; then echo "SOME XSIM RUNS FAILED"; exit 1; fi; \
	echo "all testbenches passed under xsim"

# --- lint -----------------------------------------------------------------
# Elaborates each top with warnings on. `default_nettype none makes an
# undeclared signal a hard error, which catches typo'd port names.
lint: | $(BUILD)
	@for t in $(TOPS); do \
	    $(IVERILOG) $(IVFLAGS) -s $$t -o $(BUILD)/lint_$$t.vvp $(RTL) || exit 1; \
	    echo "  lint clean: $$t"; \
	done

# --- synthesis ------------------------------------------------------------
synth:
	@for t in spi_master spi_slave i2c_master i2c_slave; do \
	    vivado -mode batch -nojournal -nolog -source synth/synth.tcl \
	        -tclargs $$t $(PART) | sed -n '/^=====/,/^=====/p' | grep -v '^#'; \
	done

$(BUILD):
	@mkdir -p $(BUILD)

clean:
	@rm -rf $(BUILD) *.vcd
