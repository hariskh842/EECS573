"""Analytic memory-area model for the row buffers and gamma memory.

Synthesis keeps the memories as black boxes, so their area is added here from
an SRAM macro's area per bit. Reference macro: OpenRAM's SKY130
sky130_sram_1kbyte_1rw1r_32x256_8 (one read-write + one read port, matching the
design's 1W1R use): 479.78 x 397.5 um = 190712.55 um^2 (liberty `area`) for
8192 bits -> 23.28 um^2/bit including periphery. Ideal tiling is assumed, so
small memories (e.g. per-lane gamma banks) are a lower bound.

For comparison, a flop-based memory in sky130_fd_sc_hd costs about 41 um^2/bit
(edfxtp_1 30.0 + one mux2_1 11.3 for the read tree).
"""

SRAM_UM2_PER_BIT = 190712.55 / 8192          # OpenRAM sky130 1RW1R 32x256
FLOP_UM2_PER_BIT = 30.0288 + 11.2608         # edfxtp_1 + mux2_1

DEFAULTS = {"MAX_LEN": 1024, "DATA_WIDTH": 16, "GAMMA_WIDTH": 16, "NUM_BUFS": 1, "GAMMA_EN": 1}


def memory(knobs):
    k = {**DEFAULTS, **{key: int(v) for key, v in knobs.items() if key in DEFAULTS}}
    row_bits = k["NUM_BUFS"] * k["MAX_LEN"] * k["DATA_WIDTH"]
    gamma_bits = k["GAMMA_EN"] * k["MAX_LEN"] * k["GAMMA_WIDTH"]
    return {
        "mem_bits_row": row_bits,
        "mem_bits_gamma": gamma_bits,
        "sram_area_row_um2": round(row_bits * SRAM_UM2_PER_BIT, 1),
        "sram_area_gamma_um2": round(gamma_bits * SRAM_UM2_PER_BIT, 1),
        "sram_area_um2": round((row_bits + gamma_bits) * SRAM_UM2_PER_BIT, 1),
    }
