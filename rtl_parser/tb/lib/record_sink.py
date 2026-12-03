# Collects decoded records from a valid/ready port (m_rec, m_rec_valid,
# m_rec_ready). Optional random ready stalls. Sampled in ReadOnly.

import random

from cocotb.triggers import ReadOnly, RisingEdge


class RecordSink:
    def __init__(self, dut, clk, stall=0.0, seed=3):
        self.dut = dut
        self.clk = clk
        self.stall = stall
        self.rng = random.Random(seed)
        self.records = []   # 644-bit ints, in arrival order

    async def run(self):
        while True:
            ready = self.rng.random() >= self.stall
            self.dut.m_rec_ready.value = int(ready)
            await ReadOnly()
            if ready and self.dut.m_rec_valid.value == 1:
                self.records.append(int(self.dut.m_rec.value))
            await RisingEdge(self.clk)
