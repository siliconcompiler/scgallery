# Run mode: the fabric runs the configuration held in its latches, timed with
# the connections that go down in rank cut, see fabric.sdc. This times every
# flip-flop to flip-flop path through the LUTs and the wires running north and
# east.
#
# Read after the target's SDC, which sets the clock, the I/O delays and the
# driving cell, and after fabric.sdc.

fabulous::cut_loops down 1

# The configuration port writes the bitstream into the configuration latches a
# frame at a time, and can rewrite frames while the fabric runs. A frame is
# written by the frame data register (FrameData, running along the rows) and a
# strobe (FrameStrobe, running down the columns) opening one column of latches.
# Both come from registers on CLK, and the strobe opens after the data has
# settled, so both are timed into the latches within a clock period. The
# latches have no clock of their own, so this is a path delay to their D and
# enable pins.
#
# This is not a mode of its own: with two modes whose set_disable_timing
# differ, OpenSTA 3.1 reports garbage slews (around 1e34 and inf) in their
# scenes.
set clk_period [get_property [get_clocks clk] period]
set config_latches [all_registers -level_sensitive]
set_max_delay $clk_period -to [get_pins -of_objects $config_latches -filter "direction == input"]
