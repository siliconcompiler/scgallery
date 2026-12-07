# Config mode: the bitstream is shifted in on cfg_data while cfg_en is high.
#
# Read after the target's SDC, which sets the clock, the I/O delays and the
# driving cell.

# cfg_en is held high while programming. Run mode holds it low, so the cfg_en
# input itself is timed in neither mode.
set_case_analysis 1 [get_ports cfg_en]

# The array keeps clocking while it is programmed, so its register to register
# paths stay timed as in run mode, but its data ports carry nothing meaningful
# until rst is pulsed after the last frame.
set_false_path -from [get_ports {rst io_data_in*}]
set_false_path -to [get_ports {pe_o* pe_input0_o* pe_input1_o* done_pe done_all}]

# The configuration rows feed only the array, which computes nothing useful
# until programming is done and rst has been pulsed, so paths out of the rows
# are not timed here. The rows are written every frame, so they stay timed as
# endpoints. Synthesis names a row flop after the top level net it drives,
# sched_last (the II row) or cfg_rows (each PE's rows), or else inside its
# cfg_row instance (global_row and slot[*].row).
set cfg_rows [list]
foreach reg [all_registers -cells] {
    set name [get_full_name $reg]
    foreach pattern {sched_last* *.cfg_rows* *soft_bitstream.loader*global_row*
                     *soft_bitstream.cfg_inst*row*} {
        if { [string match $pattern $name] } {
            lappend cfg_rows $reg
            break
        }
    }
}
set_false_path -from $cfg_rows
