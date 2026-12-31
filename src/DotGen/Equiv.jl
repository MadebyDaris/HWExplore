# Equiv.jl: formal sequential equivalence of a synthesized netlist against its RTL (ABC `dprove`).
#
# Simulation checks a design on vectors; this proves, for every input sequence, that the gate
# netlist Yosys + ABC produced behaves like the RTL it came from. It matters most for
# retimed netlists (`synth_rtl(...; retime=true)`), where ABC moved flip-flops through the
# logic and the netlist's registers no longer match the RTL's one-to-one.
#
#   s = synth_rtl(rtl, top)                       # also writes s.netlist
#   e = equiv_check(rtl, top, s.netlist; depth=latency + 4)
#   e.status                                       # :proved, :failed, :undecided or :error
#
# The miter
# - gold (`gold=:synth`, the default): the RTL after Yosys's word-level synthesis
#   (`synth -flatten`, the same command `synth_rtl` starts with), i.e. the netlist ABC was
#   given. The check then covers everything after it: reset-flop pinning, ABC's retiming,
#   mapping, buffering and sizing, and the final flop mapping. `gold=:prep` takes the RTL
#   as elaborated (no optimization), so Yosys's own passes are checked too, but provers
#   struggle when those passes changed the arithmetic (Yosys narrows a 32×32 multiply of
#   sign-extended bytes to 8×8, and proving the two equal is hard for SAT).
# - gate: the netlist, its cells modelled from the liberty file. A cell without a liberty
#   function would be an unchecked black box, so it aborts the check.
# - Outputs: `done_o` is compared on every cycle, every other output only while gold's
#   `done_o` is high. Under the start/done protocol `rd_o` is undefined otherwise, and the
#   datapath flops have no reset, so before they have been flushed `rd_o` differs between
#   any two copies of the same pipeline, retimed or not.
# - Initial state: the wrapper holds `rst_ni` low in the first cycle, then ABC simulates the
#   miter for `2 × depth` cycles of random inputs (`cycle`) and starts the proof from the
#   state reached. Both datapaths have then seen the same inputs for longer than their
#   latency, so their registers agree (the gate's retimed ones included), which is what
#   lets register correspondence and induction work; from arbitrary initial states the
#   retimed registers match nothing in gold and the proof stalls. This covers every run
#   from reset: the datapath is feed-forward and runs free, so it flushes within `latency`
#   cycles, before `done_o` can rise, and until then `rd_o` isn't compared.
# - Async resets become synchronous logic (`async2sync`) on both sides, so a single clock
#   domain is assumed (true for every generated engine).
#
# The engine is ABC's `dprove` (BMC, then register correspondence, k-induction,
# interpolation and PDR); `depth` is the induction depth (more than the latency).

export equiv_check, EquivResult, find_abc

struct EquivResult
    status::Symbol          # :proved, :failed (counterexample), :undecided, :error
    seconds::Float64
    log::String
    dir::String
end

"""
    find_abc() -> path

The ABC binary: `\$HWX_ABC`, else `yosys-abc` (how most Yosys packages ship it), else `abc`.
"""
function find_abc()
    haskey(ENV, "HWX_ABC") && return ENV["HWX_ABC"]
    for n in ("yosys-abc", "abc")
        p = Sys.which(n)
        p === nothing || return p
    end
    error("ABC not found: install Yosys (which ships yosys-abc) or set HWX_ABC")
end

# (direction, range text or "", name) for each port in `top`'s ANSI header.
function module_ports(srcs, top)
    for f in srcs
        m = match(Regex("\\bmodule\\s+$(top)\\b\\s*(?:#\\s*\\(.*?\\)\\s*)?\\((.*?)\\)\\s*;", "s"), read(f, String))
        m === nothing && continue
        hdr = replace(m[1], r"//[^\n]*" => "", r"/\*.*?\*/"s => "")
        ports = Tuple{String,String,String}[]
        dir, rng = "", ""
        for item in split(hdr, ',')
            item = strip(item)
            isempty(item) && continue
            d = match(r"^(input|output|inout)\b\s*(?:logic|wire|reg)?\s*(signed\b)?\s*(\[[^\]]*\])?\s*(\w+)$", item)
            if d !== nothing
                dir, rng = d[1], something(d[3], "")
                push!(ports, (dir, rng, d[4]))
            elseif occursin(r"^\w+$", item) && !isempty(dir)
                push!(ports, (dir, rng, String(item)))      # `input logic [7:0] a, b`
            else
                error("equiv_check: can't parse port declaration '$item' of module $top")
            end
        end
        return ports
    end
    error("equiv_check: module $top not found (or not ANSI-style) in $(join(srcs, ", "))")
end

function miter_wrapper(ports; clock, reset, valid)
    ins = [(r, n) for (d, r, n) in ports if d == "input"]
    outs = [(r, n) for (d, r, n) in ports if d == "output"]
    any(d -> d == "inout", first.(ports)) && error("equiv_check: inout ports are not supported")
    names = last.(ports)
    clock in names || error("equiv_check: no clock port '$clock'")
    has_reset = reset in names
    has_valid = valid in names
    io = IOBuffer()
    println(io, "module hwx_equiv_miter (")
    for (r, n) in ins
        println(io, "  input ", r, " ", n, ",")
    end
    println(io, "  output trigger\n);")
    println(io, "  reg hwx_started = 1'b0;")
    println(io, "  always @(posedge $clock) hwx_started <= 1'b1;")
    has_reset && println(io, "  wire hwx_rst = $reset & hwx_started;   // in reset on the first cycle")
    for (r, n) in outs
        println(io, "  wire ", r, " g_", n, ", n_", n, ";")
    end
    for (inst, mod, p) in (("u_gold", "hwx_gold", "g_"), ("u_gate", "hwx_gate", "n_"))
        conns = String[]
        for (r, n) in ins
            push!(conns, ".$n($(has_reset && n == reset ? "hwx_rst" : n))")
        end
        for (r, n) in outs
            push!(conns, ".$n($p$n)")
        end
        println(io, "  $mod $inst (", join(conns, ", "), ");")
    end
    diffs = String[]
    for (r, n) in outs
        cmp = "(g_$n != n_$n)"
        push!(diffs, has_valid && n != valid ? "(g_$valid & $cmp)" : cmp)
    end
    println(io, "  assign trigger = ", isempty(diffs) ? "1'b0" : join(diffs, " | "), ";")
    println(io, "endmodule")
    return String(take!(io))
end

"""
    equiv_check(rtl, top, netlist; pdk="sg13g2", dir=mktempdir(), gate_top=top, depth=8,
                timeout=300, gold=:synth, clock="clk_i", reset="rst_ni", valid="done_o") -> EquivResult

Prove that the mapped `netlist` (module `gate_top`, cells from `pdk`'s liberty, as written by
[`synth_rtl`](@ref)) is sequentially equivalent to `top` in the RTL `rtl` (one file or a
vector). See the header of this file for what "equivalent" means here (reset, initial
states, `valid`-qualified outputs) and for `gold` (`:synth` or `:prep`).

`status` is `:proved`, `:failed` (ABC found a counterexample: the netlist is wrong),
`:undecided` (no counterexample within the effort limits, but no proof either) or
`:error` (the miter could not be built; see `log`). `depth` is the induction depth (use
more than the pipeline's latency); `timeout` bounds the whole run, in seconds.
"""
function equiv_check(rtl::Union{AbstractString,AbstractVector{<:AbstractString}}, top::AbstractString,
                     netlist::AbstractString; pdk::AbstractString="sg13g2", dir::AbstractString=mktempdir(),
                     gate_top::AbstractString=top, depth::Int=8, timeout::Real=300, gold::Symbol=:synth,
                     clock::AbstractString="clk_i", reset::AbstractString="rst_ni",
                     valid::AbstractString="done_o")
    Sys.which("yosys") === nothing && error("yosys not found on PATH")
    gold in (:synth, :prep) || throw(ArgumentError("gold must be :synth or :prep"))
    srcs = rtl isa AbstractString ? [String(rtl)] : String.(rtl)
    isfile(netlist) || error("equiv_check: netlist $netlist not found")
    lib = find_liberty(pdk)
    abc = find_abc()
    mkpath(dir)
    wrap, ys, aig = joinpath(dir, "miter.v"), joinpath(dir, "miter.ys"), joinpath(dir, "miter.aig")
    ylog, alog = joinpath(dir, "miter.yosys.log"), joinpath(dir, "miter.abc.log")
    t0 = time()
    fail(msg) = EquivResult(:error, time() - t0, msg, dir)
    local ports
    try
        ports = module_ports(srcs, top)
    catch e
        return fail(sprint(showerror, e))
    end
    write(wrap, miter_wrapper(ports; clock, reset, valid))
    # `t:* t:$* %d`: cells of a non-internal type, i.e. library cells with no liberty function
    write(ys, """
    read_verilog -sv $(join(srcs, " "))
    $(gold == :synth ? "synth" : "prep") -flatten -top $top
    rename $top hwx_gold
    design -stash gold
    read_liberty -ignore_miss_func $lib
    read_verilog $netlist
    hierarchy -top $gate_top
    flatten
    select -assert-none t:* t:\$* %d
    rename $gate_top hwx_gate
    design -stash gate
    design -copy-from gold -as hwx_gold hwx_gold
    design -copy-from gate -as hwx_gate hwx_gate
    read_verilog $wrap
    hierarchy -check -top hwx_equiv_miter
    flatten
    proc
    async2sync
    techmap
    opt -fast -nodffe -nosdff
    dffunmap
    setundef -undriven -anyseq
    setundef -zero
    delete t:\$scopeinfo
    aigmap
    opt_clean
    write_aiger $aig
    """)
    rm(aig; force=true)
    run(pipeline(ignorestatus(`yosys -q -l $ylog -s $ys`); stdout=devnull, stderr=devnull))
    if !isfile(aig) || filesize(aig) == 0
        ylogs = isfile(ylog) ? read(ylog, String) : ""
        errs = [m.match for m in eachmatch(r"ERROR:[^\n]*(?:\n(?!\S)[^\n]*)*", ylogs)]
        return fail("miter construction failed ($ylog): " * (isempty(errs) ? last(ylogs, 600) : join(errs, "\n")))
    end
    # flops without a reset come out of write_aiger uninitialized: zero them, then `cycle` to
    # a state where both datapaths are flushed (see the header). dprove's -T only bounds its
    # final PDR stage; the outer timeout bounds the rest.
    script = "read $aig; init -z; cycle -F $(2 * depth); print_stats; " *
             "dprove -F $depth -E 20000 -C 100000 -T $(max(1, round(Int, timeout / 2)))"
    cmd = `$abc -c $script`
    tm = Sys.which("timeout")
    tm === nothing || (cmd = `$tm --kill-after=10 $(round(Int, timeout)) $cmd`)
    run(pipeline(ignorestatus(cmd); stdout=alog, stderr=alog))
    out = read(alog, String)
    # no verdict line: ABC failed to read the miter (an error), or the outer timeout killed it
    # (ABC words the counterexample differently per engine: "not equivalent", "NOT EQUIVALENT
    # after simulation", "Output 0 ... was asserted in frame k")
    # A miter without latches (a combinational engine, e.g. DotGen with stages=0) makes `cycle`
    # report "The network is combinational" and `dprove` fall back to CEC, which answers
    # SATISFIABLE (a distinguishing input exists) or UNSATISFIABLE (equivalent).
    if occursin("The network has no latches. Running CEC.", out)
        status = occursin(r"^SATISFIABLE"m, out) ? :failed : occursin(r"^UNSATISFIABLE"m, out) ? :proved : :undecided
        return EquivResult(status, time() - t0, out, dir)
    end
    status = occursin(r"Networks are not equivalent"i, out) || occursin(r"was asserted in frame"i, out) ? :failed :
             occursin("Networks are equivalent", out) ? :proved :
             occursin(r"Networks are undecided"i, out) ? :undecided :
             occursin(r"^Error|failed\.?$"m, out) ? :error : :undecided
    return EquivResult(status, time() - t0, out, dir)
end
