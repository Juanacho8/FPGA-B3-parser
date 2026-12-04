COCOTB_TOPLEVEL     = eth_chain_tb
COCOTB_TEST_MODULES = test_eth_chain
VERILOG_SOURCES     = $(RTL_DIR)/pkg/pkg_types.sv \
                      $(RTL_DIR)/net/eth_rx.sv \
                      $(RTL_DIR)/parser/msg_splitter.sv \
                      $(RTL_DIR)/parser/sbe_decoder.sv \
                      $(CURDIR)/axis_fifo_tb.sv \
                      $(CURDIR)/eth_chain_tb.sv

include ../common.mk

# Reference side (intent.jsonl converter, record diff)
export PYTHONPATH := $(abspath $(RTL_DIR)/../tb/ref):$(PYTHONPATH)

# Generated feeds (make gen-data)
export DATA_DIR := $(abspath $(RTL_DIR)/../..)/data
