# Reference.jl: hand-written implementations as reference points for a sweep.
#
# The research question is where the generated front sits relative to an expert design of
# the same function. For that comparison to mean anything, the hand-written module goes
# through exactly the same measurement: the same Yosys + ABC script and liberty, the same
# golden vectors, and latency measured the same way in simulation. It only needs the
# datapath port contract (clk_i, rst_ni, start_i, [stall_i], rs1_i.., rd_o, done_o).

export Reference, primitive_reference, evaluate_reference, compare

"""
    Reference(name, rtl, top; reset_each=false, latency=-1, note="")

A hand-written implementation of the kernel's function: `rtl` (a file or files) with top
module `top`. `reset_each` resets it between operations (for stateful modules, e.g. an
accumulating MAC). `latency` is the declared latency, only used if verification is off.
"""
struct Reference
    name::String
    rtl::Vector{String}
    top::String
    reset_each::Bool
    latency::Int
    note::String
end
Reference(name, rtl, top; reset_each::Bool=false, latency::Int=-1, note::AbstractString="") =
    Reference(String(name), rtl isa AbstractString ? [String(rtl)] : String.(collect(rtl)), String(top),
              reset_each, latency, String(note))

"""
    primitive_reference(name; reset_each=false, note="") -> Reference

The primitive registered as `name` in `PRIMITIVES` (`src/HWGen/PrimitiveLibrary.jl`), with
its module's default parameters.
"""
function primitive_reference(sym::Symbol; reset_each::Bool=false, note::AbstractString="")
    haskey(PRIMITIVES, sym) || error("[DSE] no primitive :$sym registered; have $(sort!(collect(keys(PRIMITIVES))))")
    s = PRIMITIVES[sym]
    s.variable_latency && error("[DSE] :$sym has a variable latency; reference points need a fixed one")
    path = joinpath(REPO_ROOT, "hw", "rtl", s.file_path)
    isfile(path) || error("[DSE] $path not found")
    return Reference(string(sym), path, s.module_name; reset_each, latency=s.latency, note)
end

"""
    evaluate_reference(ref, vectors; dir, pdk="sg13g2", synth=true,
                       abc_script=DotGen.ABC_SCRIPT_SIZED, cache=nothing) -> PointResult

Measure `ref` like a design point. Its latency is the one measured in simulation (the
declared one if `vectors === nothing`), kept as `:declared_latency` too for comparison.
"""
function evaluate_reference(ref::Reference, vectors; dir::AbstractString, pdk::AbstractString="sg13g2",
                            synth::Bool=true, abc_script::AbstractString=DotGen.ABC_SCRIPT_SIZED, cache=nothing)
    p = DesignPoint("ref_" * ref.name, Impl(datapath=:handwritten), NamedTuple())
    m = Dict{Symbol,Float64}()
    ref.latency > 0 && (m[:declared_latency] = ref.latency)
    correct, cycles, err = missing, -1, ""
    try
        if vectors !== nothing
            v = verify_rtl(ref.rtl, ref.top, vectors; dir=joinpath(dir, "verify"), reset_each=ref.reset_each)
            correct, cycles = v.pass, v.cycles
            v.pass || (err = "verification failed: " * first(v.log, 600))
        end
        lat = cycles > 0 ? cycles : ref.latency
        lat > 0 && (m[:latency] = lat)
        synth && synth_metrics!(m, ref.rtl, ref.top; dir=joinpath(dir, "synth"), pdk, abc_script, cache)
    catch e
        err = sprint(showerror, e)
    end
    return PointResult(p, ref.top, join(ref.rtl, " "), m, correct, cycles, err)
end

"""
    compare(ex, ref::PointResult; objectives=ex.objectives) -> (dominated_by, dominates)

Ids of the valid generated points that dominate the reference, and of those it dominates.
Both empty: the reference sits on the generated front (a trade-off, neither better).
"""
function compare(ex::Exploration, ref::PointResult; objectives=ex.objectives)
    objs = objective.(collect(objectives))
    val(r) = [(o.sense == :max ? -1 : 1) * o.f(r) for o in objs]
    all(isfinite, val(ref)) || return (dominated_by=String[], dominates=String[])
    pts = [r for r in ex.results if isempty(r.error) && isempty(r.same_as) && r.correct !== false &&
           all(isfinite, val(r))]
    dom(a, b) = all(a .<= b) && any(a .< b)
    rv = val(ref)
    return (dominated_by=[r.point.id for r in pts if dom(val(r), rv)],
            dominates=[r.point.id for r in pts if dom(rv, val(r))])
end
