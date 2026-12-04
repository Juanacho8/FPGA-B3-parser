# FPGA-B3-parser

Low-latency FPGA market-data feed handler for B3 Binary UMDF (SBE over UDP
multicast, redundant A/B feeds, Market-By-Order), emitting a venue-neutral
normalized stream. Also includes a C++ software baseline and a synthetic feed
generator for testing both.

## Make targets

Run from the repo root. Simulation uses Verilator and cocotb from `.venv`.

| Target | What it does |
|---|---|
| `make gen-data` | Generates the test feeds and answer keys into `data/` (sets `small` and `scenarios`) |
| `make sim-<module>` | cocotb unit test of one module (`rtl_parser/tb/unit/<module>/`) |
| `make sim-all` | All cocotb unit tests |
| `make e2e` | `msg_splitter -> sbe_decoder` on every generated set, feeds A and B, with 0% and 20% random stalls; records diffed byte for byte against `intent.jsonl`; one summary line per run |
| `make clean` | Removes simulation build outputs |

`sim-sbe_decoder`, `sim-eth_chain` (eth_rx -> FIFO -> msg_splitter -> sbe_decoder on every set), `sim-all` and `e2e` need `make gen-data` first.
