# Synth.jl: quick Yosys + ABC synthesis of a generated engine against a liberty file.
#
# This is logic synthesis only (no placement, no wires), so area is cell area and
# delay is ABC's critical-path estimate. Good for comparing design points; real
# post-layout numbers need the OpenROAD flow.

export find_liberty, synth_rtl, synth_dot, SynthResult

const REPO_ROOT = normpath(joinpath(@__DIR__, "..", ".."))

"""
    find_liberty(pdk) -> path

- `"sg13g2"`: `\$HWX_LIBERTY`, else
  `\$PDK_ROOT/ihp-sg13g2/libs.ref/sg13g2_stdcell/lib/sg13g2_stdcell_typ_1p20V_25C.lib`
  (a `ciel`/`volare` install), else `synth/pdk/sg13g2_stdcell_typ_1p20V_25C.lib`.
- `"sky130"`: the Sky130 liberty vendored in the X-HEEP submodule.
- anything else is treated as a path to a `.lib` file.
"""
function find_liberty(pdk::AbstractString)
    haskey(ENV, "HWX_LIBERTY") && return ENV["HWX_LIBERTY"]
    p = lowercase(pdk)
    if p == "sg13g2"
        name = "sg13g2_stdcell_typ_1p20V_25C.lib"
        cands = String[]
        haskey(ENV, "PDK_ROOT") && push!(cands, joinpath(ENV["PDK_ROOT"], "ihp-sg13g2", "libs.ref", "sg13g2_stdcell", "lib", name))
        push!(cands, joinpath(REPO_ROOT, "synth", "pdk", name))
        for c in cands
            isfile(c) && return c
        end
        error("SG13G2 liberty not found. Install the IHP PDK (e.g. `ciel enable --pdk-family ihp-sg13g2 ...`) " *
              "and set PDK_ROOT, put $name in synth/pdk/, or set HWX_LIBERTY.")
    elseif p == "sky130"
        lib = joinpath(REPO_ROOT, "hw", "ext_xheep", "hw", "asic", "sky130", "sky130_fd_sc_lp__ss_150C_1v65.lib")
        isfile(lib) || error("Sky130 liberty not found at $lib (is the hw/ext_xheep submodule checked out?)")
        return lib
    end
    isfile(pdk) || error("unknown PDK '$pdk' and no such liberty file")
    return pdk
end

struct SynthResult
    area_um2::Float64
    cells::Int
    delay_ps::Float64
    flops::Int
    log::String
    netlist::String     # the mapped gate-level netlist (`<dir>/<top>.net.v`), for `equiv_check`
end

"""
    synth_rtl(rtl, top; pdk="sg13g2", dir=mktempdir(), abc_script=ABC_SCRIPT, retime=false) -> SynthResult

Flatten, synthesize and map `top` (from one `.sv` file or a vector of them) to the PDK's
standard cells; report cell area, cell count, flip-flop count and ABC's critical-path delay,
and write the mapped netlist to `<dir>/<top>.net.v` (`netlist`; see [`equiv_check`](@ref)).
Every caller (DotGen sweeps, `HWExplore.DSE`) goes through this one script, so numbers from
different generators are comparable (as long as they use the same `abc_script`).

`retime=true` lets ABC move flip-flops through the logic before mapping (see the comment
in the body). Only flops without a reset can move, so emit with
`emit_verilog(...; retimable=true)`.
"""
function synth_rtl(rtl::Union{AbstractString,AbstractVector{<:AbstractString}}, top::AbstractString;
                   pdk::AbstractString="sg13g2", dir::AbstractString=mktempdir(),
                   abc_script::AbstractString=ABC_SCRIPT, retime::Bool=false)
    Sys.which("yosys") === nothing && error("yosys not found on PATH")
    lib = find_liberty(pdk)
    srcs = join(rtl isa AbstractString ? [rtl] : rtl, " ")
    mkpath(dir)
    ys = joinpath(dir, "$(top).ys")
    net = joinpath(dir, "$(top).net.v")
    logf = joinpath(dir, "$(top).synth.log")
    map_cmds = if retime
        # Hand the reset-free flops to ABC with the logic (`abc -dff`) and retime them for
        # minimum delay (`retime -M 4`, on the AIG, before mapping). Flops with an async
        # reset (control, and the register driving the output) are mapped to library cells
        # first, so ABC sees them as fixed boxes: given to ABC they move too, enables
        # notwithstanding (a register in a feedback loop can still travel around the loop).
        # ABC's `dretime` uses unit delays and made mapped delay worse here; `retime` on
        # the mapped netlist crashes ABC.
        script = replace(abc_script, r"^\+?strash;" => "+strash;retime,-M,4;strash;")
        """
        dfflegalize -cell \$_DFF_P_ 01 -cell \$_DFF_PN0_ 01 -cell \$_DFF_PN1_ 01
        dfflibmap -liberty $lib t:\$_DFF_PN0_ t:\$_DFF_PN1_
        abc -dff -liberty $lib -script $script
        dfflibmap -liberty $lib
        """
    else
        """
        dfflibmap -liberty $lib
        abc -liberty $lib -script $abc_script
        """
    end
    write(ys, """
    read_verilog -sv $srcs
    synth -flatten -top $(top)
    $map_cmds
    opt_clean
    stat -liberty $lib
    write_verilog -noattr $net
    """)
    run(pipeline(ignorestatus(`yosys -q -l $logf -s $ys`); stdout=devnull, stderr=devnull))
    log = isfile(logf) ? read(logf, String) : ""
    area = match(r"Chip area for (?:top )?module.*?:\s*([0-9.]+)", log)
    area === nothing && error("synthesis failed; see $logf")
    # Only the final `stat -liberty` block: "<count> <area> cells", then one line per cell type.
    cm = collect(eachmatch(r"^\s*(\d+)\s+\S+\s+cells$"m, log))
    isempty(cm) && error("could not parse cell count from yosys log")
    cells = parse(Int, cm[end][1])
    block = log[cm[end].offset:area.offset]
    flops = sum((parse(Int, m[1]) for m in eachmatch(r"^\s*(\d+)\s+\S+\s+\S*(?:df|DF|dff|DFF)\S*$"m, block)); init=0)
    delays = [parse(Float64, m[1]) for m in eachmatch(r"Delay\s*=\s*([0-9.]+)\s*ps", log)]
    return SynthResult(parse(Float64, area[1]), cells, isempty(delays) ? NaN : maximum(delays), flops, log, net)
end

"""
ABC mapping scripts. Keep one script per study, so its points are comparable.

- `ABC_SCRIPT`: map for delay, then downsize. No buffering, so a high-fanout net stays on
  one small gate and its delay can dominate the critical path (DotGen's sweeps use this).
- `ABC_SCRIPT_SIZED`: the same plus `buffer -p; upsize`, which buffers high-fanout nets and
  upsizes gates on the critical path, closer to what placement and timing repair would do.
  `HWExplore.DSE` uses it: the select lines of a shared unit's operand mux fan out to
  every operand bit, and unbuffered they made shared designs look up to 2.5× slower.
"""
const ABC_SCRIPT = "+strash;dch,-f;map,-M,1;topo;dnsize;stime,-p"
const ABC_SCRIPT_SIZED = "+strash;dch,-f;map,-M,1;topo;buffer,-p;upsize;dnsize;stime,-p"

"""
    synth_dot(cfg; pdk="sg13g2", dir=mktempdir(), rtl=nothing) -> SynthResult

Synthesize `cfg`'s engine with [`synth_rtl`](@ref) (emitting its RTL first unless `rtl` is given).
"""
function synth_dot(c::DotConfig; pdk::AbstractString="sg13g2", dir::AbstractString=mktempdir(),
                   rtl::Union{Nothing,String}=nothing)
    rtl === nothing && (rtl = emit_dot(c, dir))
    return synth_rtl(rtl, c.name; pdk, dir)
end
