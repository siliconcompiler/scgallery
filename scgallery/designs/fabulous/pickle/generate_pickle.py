#!/usr/bin/env python3
"""Generate the pickled FABulous fabric used by the gallery.

FABulous generates an embedded FPGA fabric from CSV descriptions of the fabric
and its tiles. This script creates a FABulous project from the template that
ships with FABulous, replaces its fabric with a small one, runs the fabric
flow and folds the RTL the fabric needs into one file.

The fabric is a 3x3 array of the template's LUT4AB tiles (eight LUT4s with
flip-flops each), with W_IO tiles on the west edge and the template's
N_term_single and S_term_single tiles on the north and south edges. The
template ends its east edge in RAM_IO tiles, which pull in BlockRAM_1KB
macros at the top level, so this fabric ends in E_term_single instead, a tile
written here that turns the eastbound wires back west, as N_term_single does
for the northbound wires. It has no configuration bits.

The configuration bits are latches written a frame at a time, through the
template's configuration port (UART, bit-bang or 32-bit parallel).

Usage, with FABulous installed (pip install FABulous-FPGA) and yosys on PATH:
    python3 generate_pickle.py fabulous.v
"""

import argparse
import os
import shutil
import subprocess
import sys
import tempfile
from importlib import metadata

LUT_COLUMNS = 3
LUT_ROWS = 3

# The tiles the fabric uses, in the order their RTL is pickled.
TILES = ["LUT4AB", "W_IO", "N_term_single", "S_term_single", "E_term_single"]

PARAMETERS = [
    "ConfigBitMode,frame_based",
    "GenerateDelayInSwitchMatrix,80",
    "MultiplexerStyle,custom",
    "SuperTileEnable,FALSE",
]

E_TERM_CSV = """\
TILE,E_term_single
#direction,source_name,X-offset,Y-offset,destination_name,wires
EAST,NULL,1,0,E1END,4
EAST,NULL,1,0,E2MID,8
EAST,NULL,1,0,E2END,8
EAST,NULL,4,0,EE4END,4
EAST,NULL,6,0,E6END,2
WEST,W1BEG,-1,0,NULL,4
WEST,W2BEG,-1,0,NULL,8
WEST,W2BEGb,-1,0,NULL,8
WEST,WW4BEG,-4,0,NULL,4
WEST,W6BEG,-6,0,NULL,2
MATRIX,./E_term_single_switch_matrix.list
EndTILE
"""

# Same pattern as the template's N_term_single: each wire goes back the way it
# came, with its bit order reversed. The 6-hop wires keep the order of the two
# wires within a hop: fully reversed, the 6-hop wires a W_IO tile drives come
# back on three columns into the very multiplexer that drove them, a loop
# through a single multiplexer.
E_TERM_LIST = """\
# E_term_single

W1BEG[0|1|2|3],E1END[3|2|1|0]
W2BEG[0|1|2|3|4|5|6|7],E2MID[7|6|5|4|3|2|1|0]
W2BEGb[0|1|2|3|4|5|6|7],E2END[7|6|5|4|3|2|1|0]
WW4BEG[0|1|2|3|4|5|6|7|8|9|10|11|12|13|14|15],EE4END[15|14|13|12|11|10|9|8|7|6|5|4|3|2|1|0]
W6BEG[0|1|2|3|4|5|6|7|8|9|10|11],E6END[10|11|8|9|6|7|4|5|2|3|0|1]
"""

# Primitive models and the configuration port, from the template, then the
# generated fabric and its top level last.
FABRIC_HEAD = ["Fabric/models_pack.v"]
FABRIC_TAIL = [
    "Fabric/eFPGA.v",
    "Fabric/ConfigFSM.v",
    "Fabric/config_UART.v",
    "Fabric/bitbang.v",
    "Fabric/eFPGA_Config.v",
    "Fabric/Frame_Data_Reg.v",
    "Fabric/Frame_Select.v",
    "Fabric/eFPGA_top.v",
]


def fabric_csv() -> str:
    rows = [["NULL"] + ["N_term_single"] * LUT_COLUMNS + ["NULL"]]
    for _ in range(LUT_ROWS):
        rows.append(["W_IO"] + ["LUT4AB"] * LUT_COLUMNS + ["E_term_single"])
    rows.append(["NULL"] + ["S_term_single"] * LUT_COLUMNS + ["NULL"])

    lines = ["FabricBegin"]
    lines.extend(",".join(row) for row in rows)
    lines.append("FabricEnd")
    lines.append("")
    lines.append("ParametersBegin")
    lines.extend(PARAMETERS)
    for tile in TILES:
        lines.append(f"Tile,./Tile/{tile}/{tile}.csv")
    lines.append("ParametersEnd")
    return "\n".join(lines) + "\n"


def fabulous(project: str, *args: str) -> None:
    exe = shutil.which("FABulous", path=os.path.dirname(sys.executable)) or "FABulous"
    result = subprocess.run([exe, *args], cwd=os.path.dirname(project), check=False,
                            stdout=subprocess.PIPE, stderr=subprocess.STDOUT, text=True)
    if result.returncode != 0:
        print(result.stdout, file=sys.stderr)
        raise RuntimeError(f"FABulous {' '.join(args)} failed")


def generate(project: str) -> None:
    fabulous(project, "create-project", "--writer", "verilog", project)

    # The project names a PDK for the GDS flow, which FABulous would download
    # on start up. Only RTL is generated here.
    env = os.path.join(project, ".FABulous", ".env")
    with open(env) as f:
        lines = [line for line in f if not line.startswith("FAB_PDK=")]
    with open(env, "w") as f:
        f.writelines(lines)

    with open(os.path.join(project, "fabric.csv"), "w") as f:
        f.write(fabric_csv())

    e_term = os.path.join(project, "Tile", "E_term_single")
    os.makedirs(e_term)
    with open(os.path.join(e_term, "E_term_single.csv"), "w") as f:
        # FABulous reads a seventh field from every port line, so pad them as
        # the template's own CSVs are.
        for line in E_TERM_CSV.splitlines():
            fields = line.split(",")
            fields += [""] * (8 - len(fields))
            f.write(",".join(fields) + "\n")
    with open(os.path.join(e_term, "E_term_single_switch_matrix.list"), "w") as f:
        f.write(E_TERM_LIST)

    fabulous(project, "-p", project, "run", "load_fabric; run_fab")


def tile_sources(project: str, tile: str) -> list:
    '''
    The BEL models the tile's CSV lists, then its generated configuration
    memory, switch matrix and tile, in the order they appear on disk.
    '''
    tile_dir = os.path.join(project, "Tile", tile)
    sources = []
    with open(os.path.join(tile_dir, f"{tile}.csv")) as f:
        for line in f:
            fields = line.strip().split(",")
            if fields[0] == "BEL" and fields[1] not in sources:
                sources.append(fields[1])
    sources = [os.path.normpath(os.path.join("Tile", tile, bel)) for bel in sources]
    for suffix in ("_ConfigMem.v", "_switch_matrix.v", ".v"):
        path = os.path.join("Tile", tile, f"{tile}{suffix}")
        if os.path.exists(os.path.join(project, path)):
            sources.append(path)
    return sources


def pickle(project: str, version: str) -> str:
    sources = list(FABRIC_HEAD)
    for tile in TILES:
        sources.extend(tile_sources(project, tile))
    sources.extend(FABRIC_TAIL)

    layout = fabric_csv().split("FabricEnd")[0].splitlines()[1:]
    lines = [
        "// FABulous embedded FPGA fabric, pickled for the SiliconCompiler gallery.",
        "//",
        "// Source: https://github.com/FPGA-Research/FABulous",
        f"// Version: FABulous-FPGA {version}",
        "// License: Apache-2.0, see LICENSE alongside this file",
        "// Generated by scgallery/designs/fabulous/pickle/generate_pickle.py from the",
        "// FABulous project template, with this fabric:",
        "//",
    ]
    lines.extend(f"//   {row}" for row in layout)
    lines.extend([
        "//",
        "// Do not edit by hand, regenerate instead.",
        "",
    ])
    for name in sources:
        lines.append(f"// ---- begin {name} ----")
        with open(os.path.join(project, name)) as f:
            lines.extend(line.rstrip() for line in f.read().splitlines())
        lines.append(f"// ---- end {name} ----")
        lines.append("")
    return "\n".join(lines)


def main() -> None:
    parser = argparse.ArgumentParser(description=__doc__,
                                     formatter_class=argparse.RawDescriptionHelpFormatter)
    parser.add_argument("output", help="pickled verilog to write")
    args = parser.parse_args()

    version = metadata.version("FABulous-FPGA")
    with tempfile.TemporaryDirectory() as workdir:
        project = os.path.join(workdir, "fabric")
        generate(project)
        text = pickle(project, version)

    with open(args.output, "w") as f:
        f.write(text)


if __name__ == "__main__":
    main()
