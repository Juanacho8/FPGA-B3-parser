COCOTB_TOPLEVEL     = parser_tb
COCOTB_TEST_MODULES = test_sbe_decoder
VERILOG_SOURCES     = $(RTL_DIR)/pkg/pkg_types.sv \
                      $(RTL_DIR)/parser/msg_splitter.sv \
                      $(RTL_DIR)/parser/sbe_decoder.sv \
                      $(CURDIR)/parser_tb.sv

include ../common.mk

# Reference side (intent.jsonl converter, record diff)
export PYTHONPATH := $(abspath $(RTL_DIR)/../tb/ref):$(PYTHONPATH)

# Generated feeds (make gen-data) and B3's Message Reference section 6 sample
REPO_ROOT := $(abspath $(RTL_DIR)/../..)
export DATA_DIR   := $(REPO_ROOT)/data
export SAMPLE_DIR := $(REPO_ROOT)/feed_generator/tests/fixtures/b3_sample_packet
