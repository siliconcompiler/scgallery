#!/usr/bin/env python3
'''
Generic 64-bit datapaths -- logic synthesis and logic depth benchmarks

Two 64-bit datapaths written to stress logic synthesis and depth optimization.
Both have registered inputs and outputs and share the same control interface:
an op[5:0] opcode, a mode[3:0] modifier and four 64-bit operands (src_a, src_b,
src_c and src_acc).

    generic_64b_alu   single-cycle ALU: one deep combinational stage of operand
                      alignment, multi-operand arithmetic, carry propagation,
                      barrel shifting, priority encoding, normalization,
                      saturation and result multiplexing between the input and
                      output registers.
    generic_64b_dsp   5-stage pipelined SIMD DSP: 64-bit scalar, 2x32, 4x16 or
                      8x8 lanes, a 3-stage multiplier with MAC, saturating MAC
                      and a pre-adder FIR MAC, a 72-bit guard-bit accumulator, a
                      shared barrel shifter, SAD, leading-zero count and
                      popcount, with clk_en and valid_in/valid_out flow control.
'''

from scgallery import GalleryDesign
from siliconcompiler import ASIC
from siliconcompiler.targets import asap7_demo


class _Generic64bDesign(GalleryDesign):
    '''
    Shared setup: the RTL is src/<name>.sv and the SDCs are in
    constraints/<short>/, one per target library, each with a -fast twin.
    '''

    def __init__(self, name: str, short: str):
        super().__init__(name)
        self.set_dataroot("generic_64b", __file__)

        with self.active_dataroot("generic_64b"):
            with self.active_fileset("rtl"):
                self.set_topmodule(name)
                self.add_file(f"src/{name}.sv")

            for lib, sdc in (
                    ("asap7sc7p5t_rvt", "asap7sc7p5t_rvt"),
                    ("gt2n_stdcells_w31_svt", "gt2n_stdcells_w31_svt"),
                    ("gf180mcu_fd_sc_mcu7t5v0_5LM", "gf180mcu_fd_sc_mcu7t5v0"),
                    ("gf180mcu_fd_sc_mcu9t5v0_5LM", "gf180mcu_fd_sc_mcu9t5v0"),
                    ("ics55_stdcell_r", "ics55_stdcell_r"),
                    ("nangate45", "nangate45"),
                    ("sg13g2_stdcell_1p2", "sg13g2_stdcell"),
                    ("sky130hd", "sky130hd")):
                with self.active_fileset(f"sdc.{lib}"):
                    self.add_file(f"constraints/{short}/{sdc}.sdc")
                with self.active_fileset(f"sdc_fast.{lib}"):
                    self.add_file(f"constraints/{short}/{sdc}-fast.sdc")


class Generic64bALUDesign(_Generic64bDesign):
    '''
    The single-cycle 64-bit ALU.
    '''

    def __init__(self):
        super().__init__("generic_64b_alu", "alu")

        # verilator waivers for the operand widths the ALU mixes on purpose;
        # only verilator reads this file type
        with self.active_dataroot("generic_64b"), self.active_fileset("rtl"):
            self.add_file("src/generic_64b_alu.vlt")


class Generic64bDSPDesign(_Generic64bDesign):
    '''
    The 5-stage pipelined 64-bit SIMD DSP datapath.
    '''

    def __init__(self):
        super().__init__("generic_64b_dsp", "dsp")


if __name__ == '__main__':
    project = ASIC(Generic64bALUDesign())
    project.add_fileset("rtl")
    project.add_fileset("sdc.asap7sc7p5t_rvt")
    asap7_demo(project)

    project.run()
    project.summary()
