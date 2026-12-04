# Project entry point. Targets are added phase by phase.

# ---- 1. Use the project venv's tools (cocotb-config, python) ----
export PATH := $(CURDIR)/.venv/bin:$(PATH)

# ---- 2. Unit tests: one directory per module under tb/unit ----
UNIT_DIR   := rtl_parser/tb/unit
UNIT_TESTS := $(notdir $(patsubst %/,%,$(dir $(wildcard $(UNIT_DIR)/*/Makefile))))

.PHONY: sim-all e2e clean gen-data

# ---- 2a. Generated feeds for the tests (data/ is gitignored) ----
gen-data:
	cd feed_generator && python -m b3gen build --out ../data --sets small,scenarios

sim-%:
	$(MAKE) -C $(UNIT_DIR)/$*

sim-all: $(addprefix sim-,$(UNIT_TESTS))

# ---- 2b. End to end: msg_splitter -> sbe_decoder vs intent.jsonl, every
#          generated set, feeds A and B, 0% and 20% stalls ----
e2e:
	$(MAKE) -C $(UNIT_DIR)/sbe_decoder COCOTB_TEST_FILTER=test_e2e

# ---- 3. Clean ----
clean:
	for t in $(UNIT_TESTS); do $(MAKE) -C $(UNIT_DIR)/$$t clean; rm -f $(UNIT_DIR)/$$t/results.xml; done
