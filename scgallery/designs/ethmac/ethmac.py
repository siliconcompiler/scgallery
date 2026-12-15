#!/usr/bin/env python3

from scgallery import GalleryDesign
from siliconcompiler import ASIC, Lint
from siliconcompiler.targets import asap7_demo
from lambdalib.ramlib import Spram
from siliconcompiler.tools.slang.lint import Lint as SlangLint
from siliconcompiler.tools.openroad.macro_placement import MacroPlacementTask


class EthmacDesign(GalleryDesign):
    def __init__(self):
        super().__init__("ethmac")
        self.set_dataroot("ethmac", __file__)

        with self.active_dataroot("ethmac"):
            with self.active_fileset("rtl"):
                self.set_topmodule("ethmac")
                self.add_file([
                    'src/ethmac.v',
                    'src/ethmac_defines.v',
                    'src/eth_clockgen.v',
                    'src/eth_cop.v',
                    'src/eth_crc.v',
                    'src/eth_fifo.v',
                    'src/eth_maccontrol.v',
                    'src/eth_macstatus.v',
                    'src/eth_miim.v',
                    'src/eth_outputcontrol.v',
                    'src/eth_random.v',
                    'src/eth_receivecontrol.v',
                    'src/eth_register.v',
                    'src/eth_registers.v',
                    'src/eth_rxaddrcheck.v',
                    'src/eth_rxcounters.v',
                    'src/eth_rxethmac.v',
                    'src/eth_rxstatem.v',
                    'src/eth_shiftreg.v',
                    'src/eth_spram_256x32.v',
                    'src/eth_top.v',
                    'src/eth_transmitcontrol.v',
                    'src/eth_txcounters.v',
                    'src/eth_txethmac.v',
                    'src/eth_txstatem.v',
                    'src/eth_wishbone.v'])
                self.add_define("ETH_VIRTUAL_SILICON_RAM")
                self.add_file("extra/lambda.v")
                self.add_depfileset(Spram(), "rtl")
                self.add_idir("src")

        with self.active_dataroot("ethmac"):
            with self.active_fileset("sdc.asap7sc7p5t_rvt"):
                self.add_file("constraints/asap7sc7p5t_rvt.sdc")

            with self.active_fileset("sdc_fast.asap7sc7p5t_rvt"):
                self.add_file("constraints/asap7sc7p5t_rvt-fast.sdc")

            with self.active_fileset("sdc.gf180mcu_fd_sc_mcu7t5v0_5LM"):
                self.add_file("constraints/gf180mcu_fd_sc_mcu7t5v0.sdc")

            with self.active_fileset("sdc_fast.gf180mcu_fd_sc_mcu7t5v0_5LM"):
                self.add_file("constraints/gf180mcu_fd_sc_mcu7t5v0-fast.sdc")

            with self.active_fileset("sdc.gf180mcu_fd_sc_mcu9t5v0_5LM"):
                self.add_file("constraints/gf180mcu_fd_sc_mcu9t5v0.sdc")

            with self.active_fileset("sdc_fast.gf180mcu_fd_sc_mcu9t5v0_5LM"):
                self.add_file("constraints/gf180mcu_fd_sc_mcu9t5v0-fast.sdc")

            with self.active_fileset("sdc.nangate45"):
                self.add_file("constraints/nangate45.sdc")

            with self.active_fileset("sdc_fast.nangate45"):
                self.add_file("constraints/nangate45-fast.sdc")

            with self.active_fileset("sdc.sg13g2_stdcell_1p2"):
                self.add_file("constraints/sg13g2_stdcell.sdc")

            with self.active_fileset("sdc_fast.sg13g2_stdcell_1p2"):
                self.add_file("constraints/sg13g2_stdcell-fast.sdc")

            with self.active_fileset("sdc.sky130hd"):
                self.add_file("constraints/sky130hd.sdc")

            with self.active_fileset("sdc_fast.sky130hd"):
                self.add_file("constraints/sky130hd-fast.sdc")

        self.add_target_setup("lint", self.setup_lint)
        self.add_target_setup("gf180_gf180mcu_fd_sc_mcu9t5v0", self.setup_gf180)
        self.add_target_setup("gf180_gf180mcu_fd_sc_mcu7t5v0", self.setup_gf180)

    def setup_gf180(self, project: ASIC):
        MacroPlacementTask.find_task(project).set_openroad_macroplacehalo(20, 10)

    def setup_lint(self, project: Lint):
        try:
            lint_task: SlangLint = SlangLint.find_task(project)
            lint_task.add_commandline_option(['--timescale', '1ns/1ns'])
        except:  # noqa E722
            pass


if __name__ == '__main__':
    project = ASIC(EthmacDesign())
    project.add_fileset("rtl")
    project.add_fileset("sdc.asap7sc7p5t_rvt")
    asap7_demo(project)

    project.run()
    project.summary()
