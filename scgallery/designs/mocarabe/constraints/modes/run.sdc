# Run mode: the array runs the schedule held in its configuration storage.
#
# Read after the target's SDC, which sets the clock, the I/O delays and the
# driving cell.

# cfg_en is held low while running: the loader ignores cfg_data and nothing
# writes the configuration storage.
set_case_analysis 0 [get_ports cfg_en]
set_false_path -from [get_ports cfg_data]

# The configuration storage is static while running, so no path out of it is
# timed. It is the loader (frame buffer, word counter, frame write strobe and
# row token), each PE's row token and the rows holding the schedule. Synthesis
# names a flop after the highest net it drives, so most of it shows up under
# the top level nets it feeds: cfg_frame and cfg_frame_we (frame buffer and
# strobe), sched_last (the II row) and cfg_rows (each PE's rows). The rest keeps
# its soft_bitstream scope, which also catches any flop named inside it.
set cfg_regs [list]
foreach reg [all_registers -cells] {
    set name [get_full_name $reg]
    foreach pattern {*soft_bitstream.* cfg_frame* sched_last* *.cfg_rows*} {
        if { [string match $pattern $name] } {
            lappend cfg_regs $reg
            break
        }
    }
}
set_false_path -from $cfg_regs
