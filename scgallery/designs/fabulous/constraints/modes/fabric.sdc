# Loop cuts for the FABulous fabric, shared by the timing modes.
#
# The fabric's routing has combinational loops everywhere: a route can leave a
# switch matrix and come back to it through the neighbouring tiles or the
# turns at the fabric's edges. Left alone, the timer breaks each loop at a
# connection of its own choosing, and the paths that are left wind through the
# fabric thousands of cells deep. The modes cut the loops themselves, at named
# connections, which bounds the paths.
#
# Synthesis keeps the fabric's multiplexer primitives (cus_mux*) and its LUT
# BELs (LUT4c_frame_config_dffesr) as hierarchy. Each kept instance is a unit,
# and a leaf belongs to the innermost unit it sits in: a LUT BEL's carry logic
# belongs to the BEL, its LUT and multiplexers to their own units. Between
# units there are only wires and buffers. The units are ranked:
#
#   - by tile, x - y: FABulous numbers rows from the north, so the rank rises
#     to the north and to the east,
#   - then, inside a tile, in the order data flows through it: the jump wires
#     that pick up incoming wires, the BEL input multiplexers, the LUT BELs
#     (each BEL's carry logic, then its input multiplexer, LUT and output
#     multiplexer) and MUX8LUT, and last the multiplexers that drive wires
#     out of the tile,
#   - then by name.
#
# A connection from one unit into another goes up or down in rank. Cutting
# every connection that goes down leaves no loop, and neither does cutting
# every connection that goes up. The run mode cuts the ones that go down.
#
# What this leaves untimed, on OpenSTA 3.1:
#
#   - the connections the run mode cuts. A second run mode cutting the
#     connections that go up would time them, and each such mode times cleanly
#     on its own, but with both loaded OpenSTA reports garbage slews and slacks
#     (around 1e33, -inf and nan) in their scenes.
#   - an arc of every loop OpenSTA finds itself, mostly inside the
#     multiplexers, in every mode. OpenSTA levelizes the netlist without these
#     cuts, so it still finds the loops and disables an arc of each.
#
# A cut disables the load pins of the connection. The driving pin becomes a
# path endpoint and the outputs of the unit it feeds become path startpoints,
# both at the edge of the clock, so the connections on either side of a cut
# are still timed, each within a clock period. These budgets check setup only.

namespace eval fabulous {
    # MUX8LUT's multiplexers, in the order data flows through them: the select
    # multiplexers (s*), the pairs of LUTs, the fours, AH and EH_GH, and the
    # outputs (M_*). Ties sort by name, which puts the select multiplexers in
    # order too.
    variable mux8_order {^s ^(AB|CD|EF|GH)$ ^(AD|EH)$ ^(AH|EH_GH)$ ^M_}
    # Leaf instances by name, filled in by cell_units.
    variable cells [dict create]
}

# The unit a leaf instance belongs to, or "" for a leaf outside the units.
# Synthesis flattens the rest of the hierarchy into names with "/" in them, so
# a unit is found by its name, as the innermost unit in the leaf's path.
proc fabulous::unit_of { name } {
    set parts [split [string map {"\\/" "/"} $name] "/"]
    for { set i [expr { [llength $parts] - 2 }] } { $i >= 0 } { incr i -1 } {
        set part [lindex $parts $i]
        set pattern {^(inst_cus_mux\d+(_\w+)?|cus_mux21_\w+|Inst_L[A-H]_LUT4c_frame_config_dffesr)$}
        if { [regexp $pattern $part] } {
            return [join [lrange $parts 0 $i] "/"]
        }
    }
    return ""
}

# The rank of a unit as a string that sorts in rank order.
proc fabulous::rank { unit } {
    variable mux8_order

    if { ![regexp {Tile_X(\d+)Y(\d+)_} $unit -> x y] } {
        error "fabulous: no tile in unit $unit"
    }
    set tile [expr { 100 + $x - $y }]
    set leaf [lindex [split $unit "/"] end]

    if { [regexp {Inst_L([A-H])_LUT4c_frame_config_dffesr(.*)$} $unit -> bel inner] } {
        # The BEL's carry logic, then its input multiplexer, LUT and output
        # multiplexer.
        set step 0
        foreach { pattern order } {I0mux 1 mux161 2 _O$ 3} {
            if { [regexp $pattern $inner] } {
                set step $order
            }
        }
        set local [expr { 300 + 10 * ([scan $bel %c] - 65) + $step }]
    } elseif { [regexp {Inst_MUX8LUT_frame_config_mux} $unit] } {
        set mux [regsub {^cus_mux21_} $leaf ""]
        set local 400
        foreach pattern $mux8_order {
            if { [regexp $pattern $mux] } {
                break
            }
            incr local
        }
    } else {
        set wire [regsub {^inst_cus_mux\d+_} $leaf ""]
        if { [regexp {^(J2MID|J2END|J_l_|J_SR_|J_EN_)} $wire] } {
            # Jump wires picking up incoming wires.
            set local 100
        } elseif { [regexp {^(L[A-H]_(I\d|SR|EN)|S\d|[AB]_[IT])$} $wire] } {
            # BEL inputs: LUT, MUX8LUT and I/O.
            set local 200
        } else {
            # Wires out of the tile.
            set local 500
        }
    }
    return [format "%03d %03d %s" $tile $local $unit]
}

# The unit of every leaf instance: "" outside the units and "register" for a
# register, which is a path endpoint and startpoint already and never part of
# a loop.
proc fabulous::cell_units { } {
    variable cells
    set cell_units [dict create]
    foreach cell [get_cells -hierarchical *] {
        if { ![get_property $cell is_hierarchical] } {
            set name [get_full_name $cell]
            dict set cells $name $cell
            dict set cell_units $name [fabulous::unit_of $name]
        }
    }
    foreach cell [all_registers -cells] {
        dict set cell_units [get_full_name $cell] register
    }
    return $cell_units
}

# Takes every unit out of timing, for modes that do not time the fabric.
proc fabulous::disable_units { } {
    variable cells
    set unit_cells []
    dict for { name unit } [fabulous::cell_units] {
        if { $unit ne "" && $unit ne "register" } {
            lappend unit_cells [dict get $cells $name]
        }
    }
    puts "fabulous: disabling [llength $unit_cells] cells of the fabric's units"
    set_disable_timing $unit_cells
}

# The loads of a pin, as a list of load pins and their units, following
# through the cells outside the units (buffers and inverters on the wires).
proc fabulous::loads { pin cell_units } {
    set loads []
    set queue [list $pin]
    set seen [dict create]
    while { [llength $queue] > 0 } {
        set queue [lassign $queue from]
        foreach load [get_fanout -from $from -flat -pin_levels 1 -trace_arcs all] {
            if { [get_property $load direction] ne "input" } {
                continue
            }
            set cell [get_cells -quiet -of_objects $load]
            if { [llength $cell] == 0 } {
                continue
            }
            set name [get_full_name $cell]
            if { ![dict exists $cell_units $name] } {
                continue
            }
            set unit [dict get $cell_units $name]
            if { $unit ne "" } {
                lappend loads $load $unit
            } elseif { ![dict exists $seen $name] } {
                dict set seen $name 1
                lappend queue {*}[get_pins -of_objects $cell -filter "direction == output"]
            }
        }
    }
    return $loads
}

# Cuts the connections between units that go "down" or "up" in rank. With
# budget, the pins on either side of each cut become endpoints and startpoints.
proc fabulous::cut_loops { direction budget } {
    variable cells
    set cell_units [fabulous::cell_units]
    set ranks [dict create]

    set cut_pins []
    set end_pins []
    set start_units [dict create]
    set unit_outputs [dict create]
    dict for { name unit } $cell_units {
        if { $unit eq "" || $unit eq "register" } {
            continue
        }
        if { ![dict exists $ranks $unit] } {
            dict set ranks $unit [fabulous::rank $unit]
        }
        set rank [dict get $ranks $unit]
        foreach pin [get_pins -of_objects [dict get $cells $name] -filter "direction == output"] {
            set cut 0
            foreach { load load_unit } [fabulous::loads $pin $cell_units] {
                if { $load_unit eq $unit } {
                    continue
                }
                dict set unit_outputs $unit $pin 1
                if { $load_unit eq "register" } {
                    continue
                }
                if { ![dict exists $ranks $load_unit] } {
                    dict set ranks $load_unit [fabulous::rank $load_unit]
                }
                set down [expr { [string compare $rank [dict get $ranks $load_unit]] > 0 }]
                if { $down == ($direction eq "down") } {
                    lappend cut_pins $load
                    dict set start_units $load_unit 1
                    set cut 1
                }
            }
            if { $cut } {
                lappend end_pins $pin
            }
        }
    }

    puts "fabulous: cutting [llength $cut_pins] connections that go $direction in rank"
    set_disable_timing $cut_pins
    if { !$budget } {
        return
    }

    set start_pins []
    foreach unit [dict keys $start_units] {
        if { [dict exists $unit_outputs $unit] } {
            lappend start_pins {*}[dict keys [dict get $unit_outputs $unit]]
        }
    }
    set clock [get_clocks clk]
    set_output_delay -max 0 -clock $clock $end_pins
    set_input_delay -max 0 -clock $clock $start_pins
}
