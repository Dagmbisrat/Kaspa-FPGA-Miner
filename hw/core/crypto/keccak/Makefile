MODULE = keccak_f1600
SRC    = rtl/keccak_round.sv rtl/$(MODULE).sv
TB     = tb/$(MODULE)_tb.sv
TOP    = $(MODULE)_tb
OBJDIR = /tmp/keccak_build
VECTORS = sim/expected_vectors.mem

.PHONY: all clean wave vectors help lint

help:
	@echo "Usage:"
	@echo "  make runtest     - Generate vectors, compile, and run testbench"
	@echo "  make lint        - Lint the RTL with verilator -Wall (warnings fail)"
	@echo "  make wave        - Generate vectors, compile, run, and open waveform"
	@echo "  make vectors     - Generate test vectors from Python reference"
	@echo "  make clean       - Remove generated files"

vectors:
	python3 sim/gen_vectors.py

runtest: vectors
	verilator --binary --timing --trace -j 0 -Wno-fatal --top-module $(TOP) --Mdir $(OBJDIR) $(SRC) $(TB)
	$(OBJDIR)/V$(TOP)
	@python3 ../../../tools/fpga_estimate.py keccak_f1600

wave: runtest
	gtkwave sim/$(TOP).vcd

# Lint the RTL only (no testbench). Any warning fails.
lint:
	verilator --lint-only -Wall --top-module keccak_f1600 $(SRC)

clean:
	rm -rf $(OBJDIR) sim/$(TOP).vcd $(VECTORS) obj_dir
