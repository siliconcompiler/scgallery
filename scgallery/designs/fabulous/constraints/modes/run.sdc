# Run mode: the fabric runs the configuration held in its latches, timed with
# the connections that go down in rank cut, see fabric.sdc. This times every
# flip-flop to flip-flop path through the LUTs and the wires running north and
# east.
#
# Read after the target's SDC, which sets the clock, the I/O delays and the
# driving cell, and after fabric.sdc.

fabulous::cut_loops down 1
