# Explore.jl: build, synthesize and verify every design point, then rank them.
#
#   ex = explore(dot4, NTuple{8,Int32}; objectives=[:area_um2, :time_ns])
#   ex.front                   # the Pareto-optimal points
#
# Per point the harness: emits RTL (realize), synthesizes it with DotGen's Yosys + ABC
# script (cached on the RTL text), checks it in Verilator against vectors from the Julia
# function, for retimed points proves the gate netlist sequentially equivalent to the RTL
# (DotGen's `equiv_check`: ABC `dprove` on a miter against the netlist ABC was given), and
# records metrics. Objectives are metric names (minimized) or `Objective`s, so what gets
# optimized is chosen per call, not fixed here.

export Objective, PointResult, Exploration, realize, evaluate, explore, pareto, write_csv, report

"""
    Objective(name, f, sense=:min)

`f(r::PointResult)` gives the value; `sense` is `:min` or `:max`. A bare `Symbol` used as an
objective means "minimize that metric".
"""
struct Objective
    name::Symbol
    f::Function
    sense::Symbol
end
Objective(name::Symbol, f::Function) = Objective(name, f, :min)

"""
    PointResult

One evaluated point. `metrics` keys (all `Float64`):
- `latency`: cycles from the scheduler (`graph.latency`);
- `area_um2`, `cells`, `flops`, `delay_ps`: synthesis (cell area, ABC critical path);
- `time_ns = latency × delay_ps / 1000`: one operation at the fastest clock the logic allows;
- `adp = area_um2 × time_ns`: area-delay product.
`correct` is `missing` when verification was skipped; `error` is non-empty if any step failed;
`same_as` names an earlier point that emitted the same RTL (its results are copied, and the
point is left out of the Pareto front so the front has no duplicates). `equiv` is the formal
check of the synthesized netlist against the RTL ([`equiv_check`](@ref)): `:proved`,
`:failed` (also recorded in `error`, so the point leaves the front), `:undecided`, `:error`
(the check itself could not run), or `:skipped`.
"""
struct PointResult
    point::DesignPoint
    top::String
    rtl::String
    metrics::Dict{Symbol,Float64}
    correct::Union{Missing,Bool}
    sim_cycles::Int
    error::String
    same_as::String
    equiv::Symbol
end
PointResult(p, top, rtl, m, correct, cycles, err, same="") =
    PointResult(p, top, rtl, m, correct, cycles, err, same, :skipped)

metric(r::PointResult, k::Symbol) = get(r.metrics, k, NaN)
objective(o::Objective) = o
objective(s::Symbol) = Objective(s, r -> metric(r, s), :min)

"""
    Exploration

`results`: every generated point; `front`: the generated points on the Pareto front of
`objectives`; `references`: hand-written implementations of the same function, measured the
same way but kept out of `front` (see [`compare`](@ref)).
"""
struct Exploration
    kernel::String
    knobs::Vector{Knob}
    objectives::Vector{Objective}
    results::Vector{PointResult}
    front::Vector{PointResult}
    references::Vector{PointResult}
end

const REPO_ROOT = normpath(joinpath(@__DIR__, "..", ".."))

"""
    realize(graph, point, dir) -> (rtl_path, scheduled_graph)

Emit `point`'s RTL into `dir`. `graph` is not modified: each point schedules its own copy,
and its module is named `<kernel>_<point id>`.
"""
function realize(graph::HWGraph, p::DesignPoint, dir::AbstractString)
    g = deepcopy(graph)
    g.name = "$(graph.name)_$(p.id)"
    mkpath(dir)
    path = joinpath(dir, "$(g.name).sv")
    clk = p.impl.clock_ps
    if p.impl.datapath == :pipelined
        p.impl.schedule == :asap ? schedule_asap!(g; clock_ps=clk) : schedule_alap!(g; clock_ps=clk)
        check_schedule(g)
        emit_verilog(g, path; retimable=p.impl.retime)
    else
        g.clock_ps = clk
        emit_verilog(g, path; share=copy(p.impl.share))   # re-schedules under the budget
        check_schedule(g)
    end
    return path, g
end

# ---- synthesis cache: one TSV line per (RTL text, liberty, ABC script) ------------------

function load_cache(path)
    c = Dict{String,NTuple{4,Float64}}()
    isfile(path) || return c
    for line in eachline(path)
        f = split(line, '\t')
        length(f) == 5 && (c[f[1]] = Tuple(parse.(Float64, f[2:5])))
    end
    return c
end

append_cache(path, key, v) = open(io -> println(io, join((key, v...), '\t')), path, "a")

# Synthesize (or look up) `rtl` and add area/cells/flops/delay, and the derived metrics,
# to `m`, which must already hold :latency. Returns the cache key and the netlist (`nothing`
# on a cache hit: nothing was synthesized).
function synth_metrics!(m, rtl, top; dir, pdk, abc_script, cache, retime::Bool=false)
    srcs = rtl isa AbstractString ? [rtl] : collect(rtl)
    lib = find_liberty(pdk)
    # (retime=false keeps the old key, so existing caches stay valid)
    k = (map(f -> read(f, String), srcs), top, lib, abc_script)
    key = string(hash(retime ? (k..., "retime,-M,4;pin-reset-flops") : k); base=16)
    hit = cache === nothing ? nothing : get(cache.data, key, nothing)
    net = nothing
    if hit === nothing
        s = synth_rtl(srcs, top; pdk, dir, abc_script, retime)
        net = s.netlist
        hit = (s.area_um2, Float64(s.cells), Float64(s.flops), s.delay_ps)
        cache === nothing || (cache.data[key] = hit; append_cache(cache.path, key, hit))
    end
    m[:area_um2], m[:cells], m[:flops], m[:delay_ps] = hit
    m[:time_ns] = get(m, :latency, NaN) * m[:delay_ps] / 1000
    m[:adp] = m[:area_um2] * m[:time_ns]
    return (key=key, netlist=net)
end

# ---- equivalence verdicts: one TSV line per synthesis key ("<key>\tproved|failed") --------
# Only definite verdicts are cached: they don't depend on the induction depth or the timeout.

load_equiv_cache(path) =
    isfile(path) ? Dict(String(f[1]) => Symbol(f[2]) for f in (split(l, '\t') for l in eachline(path)) if length(f) == 2) :
    Dict{String,Symbol}()

# Prove the netlist of `rtl` (synthesized as by `synth_metrics!`, key `sk.key`) equivalent to
# it. Re-synthesizes when the synthesis came from the cache and left no netlist.
function equiv_status(rtl, top, sk, latency; dir, pdk, abc_script, cache, retime, timeout)
    ec = cache === nothing ? nothing : get(cache, :equiv, nothing)
    hit = ec === nothing ? nothing : get(ec.data, sk.key, nothing)
    hit === nothing || return (status=hit, log="(cached)", dir="")
    net = sk.netlist
    if net === nothing || !isfile(net)
        net = synth_rtl(rtl, top; pdk, dir=joinpath(dir, "synth"), abc_script, retime).netlist
    end
    e = equiv_check(rtl, top, net; pdk, dir=joinpath(dir, "equiv"), depth=latency + 4, timeout)
    if ec !== nothing && e.status in (:proved, :failed)
        ec.data[sk.key] = e.status
        open(io -> println(io, sk.key, '\t', e.status), ec.path, "a")
    end
    return (status=e.status, log=e.log, dir=e.dir)
end

"""
    evaluate(graph, point; dir, vectors=nothing, pdk="sg13g2", synth=true,
             abc_script=DotGen.ABC_SCRIPT_SIZED, cache=nothing, seen=nothing,
             equiv=:retimed, equiv_timeout=300) -> PointResult

Build one point and measure it. Each step's failure is recorded in `error` rather than
thrown, so one bad point doesn't stop a sweep. Verification also checks that `done_o`
comes exactly `latency` cycles after `start_i`, so the latency metric is a measured one.
`seen` (a `Dict`, shared across a sweep) maps RTL fingerprints to results: a point whose RTL
matches an earlier one up to the module name and comments reuses that result instead of re-running.
`equiv` picks the points whose synthesized netlist is proved equivalent to their RTL
(`:retimed`: those synthesized with retiming, where ABC moved flops; `:all`; `:none`), after
they pass simulation; the gold model is the RTL after Yosys's word-level synthesis, so the
proof covers what ABC did (retiming, mapping, sizing), and simulation covers the rest. A
counterexample makes the point an error; see `PointResult`.
"""
function evaluate(graph::HWGraph, p::DesignPoint; dir::AbstractString, vectors=nothing,
                  pdk::AbstractString="sg13g2", synth::Bool=true,
                  abc_script::AbstractString=DotGen.ABC_SCRIPT_SIZED, cache=nothing, seen=nothing,
                  equiv::Symbol=:retimed, equiv_timeout::Real=300)
    equiv in (:retimed, :all, :none) || throw(ArgumentError("equiv must be :retimed, :all or :none"))
    m = Dict{Symbol,Float64}()
    eqs = :skipped
    top, rtl, correct, cycles = "$(graph.name)_$(p.id)", "", missing, -1
    fp = UInt(0)
    done(r) = (seen === nothing || fp == 0 || haskey(seen, fp) || (seen[fp] = r); r)
    try
        rtl, g = realize(graph, p, dir)
        m[:latency] = g.latency
        if seen !== nothing
            # same hardware = same RTL once the module name and comments are ignored
            fp = hash(replace(read(rtl, String), top => "TOP", r"//[^\n]*" => ""))
            if haskey(seen, fp)
                q = seen[fp]
                return PointResult(p, top, rtl, copy(q.metrics), q.correct, q.sim_cycles, q.error, q.point.id, q.equiv)
            end
        end
        sk = synth ? synth_metrics!(m, rtl, top; dir=joinpath(dir, "synth"), pdk, abc_script, cache,
                                    retime=p.impl.retime) : nothing
        if vectors !== nothing
            prims = any(n -> n.op == OP_PRIMITIVE, values(g.nodes))
            v = verify_rtl(rtl, top, vectors; dir=joinpath(dir, "verify"),
                           extra_dirs=prims ? [joinpath(REPO_ROOT, "hw", "rtl", "primitives")] : String[])
            correct, cycles = v.pass, v.cycles
            v.pass || return done(PointResult(p, top, rtl, m, false, cycles, "verification failed: " * first(v.log, 600)))
            cycles == g.latency || return done(PointResult(p, top, rtl, m, false, cycles,
                "done_o came $cycles cycles after start_i, but the schedule's latency is $(g.latency)"))
        end
        if sk !== nothing && (equiv == :all || (equiv == :retimed && p.impl.retime))
            e = equiv_status(rtl, top, sk, g.latency; dir, pdk, abc_script, cache, retime=p.impl.retime,
                             timeout=equiv_timeout)
            eqs = e.status
            eqs == :failed && return done(PointResult(p, top, rtl, m, correct, cycles,
                "the synthesized netlist is not equivalent to the RTL (ABC dprove found a counterexample; " *
                "see $(joinpath(e.dir, "miter.abc.log")))", "", eqs))
        end
    catch e
        return done(PointResult(p, top, rtl, m, correct, cycles, sprint(showerror, e), "", eqs))
    end
    return done(PointResult(p, top, rtl, m, correct, cycles, "", "", eqs))
end

"""
    pareto(results, objectives) -> Vector{PointResult}

The non-dominated points among those that built, synthesized (when an objective needs it)
and did not fail verification.
"""
function pareto(results::AbstractVector{PointResult}, objectives)
    objs = objective.(collect(objectives))
    ok = [r for r in results if isempty(r.error) && isempty(r.same_as) && r.correct !== false &&
          all(o -> isfinite(o.f(r)), objs)]
    isempty(ok) && return PointResult[]
    M = [(o.sense == :max ? -1 : 1) * o.f(r) for r in ok, o in objs]
    return ok[pareto_front(M)]
end

"""
    explore(f, argtypes; name, knobs=default_knobs, objectives=[:area_um2, :time_ns],
            pdk="sg13g2", abc_script=DotGen.ABC_SCRIPT_SIZED, outdir="dse/<name>", synth=true,
            verify=true, nvectors=200, seed=1, references=Reference[], equiv=:retimed,
            equiv_timeout=300, csv=joinpath(outdir, "results.csv"), verbose=true) -> Exploration

Compile `f` for `argtypes`, enumerate its design space, and evaluate every point.
- `knobs`: a `Vector{Knob}`, or a function `graph -> Vector{Knob}` (the default picks a
  sharing knob for every opcode class with at least two nodes).
- `objectives`: metric names to minimize (see [`PointResult`](@ref)) and/or `Objective`s.
- `references`: hand-written implementations of `f` ([`Reference`](@ref),
  [`primitive_reference`](@ref)), synthesized with the same script and checked against the
  same vectors, so they can be placed against the generated front.
- `equiv`, `equiv_timeout`: which points get their netlist proved equivalent to their RTL
  (see [`evaluate`](@ref)); default: the retimed ones.
- `outdir`: per-point RTL, synthesis, simulation and equivalence files, the synthesis and
  equivalence caches (`synth_cache.tsv`, `equiv_cache.tsv`) and the CSV.
"""
function explore(f, argtypes::Type{<:Tuple}; name::AbstractString=string(nameof(f)),
                 knobs=default_knobs, objectives=[:area_um2, :time_ns], pdk::AbstractString="sg13g2",
                 abc_script::AbstractString=DotGen.ABC_SCRIPT_SIZED,
                 outdir::AbstractString=joinpath("dse", name), synth::Bool=true, verify::Bool=true,
                 nvectors::Int=200, seed::Int=1, references=Reference[], equiv::Symbol=:retimed,
                 equiv_timeout::Real=300, csv=joinpath(outdir, "results.csv"), verbose::Bool=true)
    graph, _ = extract_and_translate(f, argtypes; name=String(name))
    any(n -> n.op == OP_REG, values(graph.nodes)) &&
        error("[DSE] '$name' has loops (OP_REG nodes); only feedforward kernels are supported so far")
    ks = knobs isa AbstractVector ? collect(Knob, knobs) : knobs(graph)
    points = design_space(graph, ks)
    vectors = verify ? golden_vectors(f, argtypes; n=nvectors, seed) : nothing
    mkpath(outdir)
    cache = (path=joinpath(outdir, "synth_cache.tsv"), data=load_cache(joinpath(outdir, "synth_cache.tsv")),
             equiv=(path=joinpath(outdir, "equiv_cache.tsv"), data=load_equiv_cache(joinpath(outdir, "equiv_cache.tsv"))))
    verbose && println("[DSE] $name: $(length(points)) design points over knobs ",
                       join((k.name for k in ks), ", "))
    results = PointResult[]
    seen = Dict{UInt,PointResult}()
    for (i, p) in enumerate(points)
        verbose && print("  [$i/$(length(points))] $(rpad(p.id, 24))")
        t = @elapsed r = evaluate(graph, p; dir=joinpath(outdir, "points", p.id), vectors, pdk, synth,
                              abc_script, cache, seen, equiv, equiv_timeout)
        push!(results, r)
        if verbose
            status = !isempty(r.same_as) ? "same RTL as $(r.same_as)" :
                     !isempty(r.error) ? "ERROR $(first(r.error, 120))" :
                     r.correct === missing ? "built" : "verified"
            isempty(r.same_as) && r.equiv != :skipped && r.equiv != :failed && (status *= ", netlist $(r.equiv)")
            println(status, "  ($(round(t; digits=1)) s)")
        end
    end
    refs = PointResult[]
    for ref in references
        verbose && print("  [ref] $(rpad(ref.name, 24))")
        t = @elapsed r = evaluate_reference(ref, vectors; dir=joinpath(outdir, "refs", ref.name), pdk,
                                            synth, abc_script, cache)
        push!(refs, r)
        verbose && println(!isempty(r.error) ? "ERROR $(first(r.error, 120))" :
                           r.correct === missing ? "built" : "verified", "  ($(round(t; digits=1)) s)")
    end
    objs = objective.(collect(objectives))
    ex = Exploration(String(name), ks, objs, results, pareto(results, objs), refs)
    csv === nothing || write_csv(ex, csv)
    verbose && report(ex)
    return ex
end

const CSV_METRICS = (:latency, :area_um2, :cells, :flops, :delay_ps, :time_ns, :adp)

csv_cell(x::Missing) = ""
csv_cell(x::Float64) = isnan(x) ? "" : isinteger(x) ? string(Int(x)) : string(round(x; sigdigits=6))
csv_cell(x) = (s = string(x); occursin(r"[,\"\n]", s) ? "\"" * replace(s, "\"" => "\"\"") * "\"" : s)

"""
    write_csv(ex, path)

One row per design point: kernel, id, module, one column per knob (empty where the knob
doesn't apply), the metrics, verification (`correct`: simulation; `equiv`: the netlist
check, empty if skipped), `pareto` (on `ex.objectives`) and any error.
"""
function write_csv(ex::Exploration, path::AbstractString)
    mkpath(dirname(abspath(path)))
    front = Set(r.point.id for r in ex.front)
    knames = [k.name for k in ex.knobs]
    open(path, "w") do io
        println(io, join(vcat(["kernel", "id", "kind", "module"], string.(knames), collect(string.(CSV_METRICS)),
                              ["correct", "equiv", "sim_cycles", "pareto", "same_as", "error"]), ","))
        for (kind, r) in vcat([("generated", r) for r in ex.results], [("reference", r) for r in ex.references])
            row = Any[ex.kernel, r.point.id, kind, r.top]
            append!(row, Any[get(r.point.knobs, k, missing) for k in knames])
            append!(row, Any[metric(r, k) for k in CSV_METRICS])
            append!(row, Any[r.correct, r.equiv == :skipped ? missing : r.equiv,
                          r.sim_cycles < 0 ? missing : r.sim_cycles, r.point.id in front,
                          isempty(r.same_as) ? missing : r.same_as,
                          isempty(r.error) ? missing : first(r.error, 200)])
            println(io, join(csv_cell.(row), ","))
        end
    end
    return path
end

"Print the results table, Pareto points marked with `*`."
function report(ex::Exploration; io::IO=stdout)
    front = Set(r.point.id for r in ex.front)
    fmt(x) = isnan(x) ? "-" : isinteger(x) ? string(Int(x)) : string(round(x; digits=2))
    cols = (:latency, :area_um2, :delay_ps, :time_ns, :flops)
    println(io, "\n  ", rpad("design point", 26), join((lpad(string(c), 10) for c in cols)), "   ok   netlist")
    for r in sort(ex.results; by=r -> metric(r, :area_um2))
        mark = r.point.id in front ? "*" : " "
        ok = !isempty(r.error) ? "ERR" : r.correct === missing ? "-" : r.correct ? "yes" : "NO"
        dup = isempty(r.same_as) ? "" : "   (same RTL as $(r.same_as))"
        eq = r.equiv == :skipped ? "-" : r.equiv == :failed ? "FAILED" : string(r.equiv)
        println(io, " ", mark, rpad(r.point.id, 26), join((lpad(fmt(metric(r, c)), 10) for c in cols)), "   ",
                rpad(ok, 5), eq, dup)
    end
    println(io, "  * Pareto-optimal on ", join((o.name for o in ex.objectives), " × "),
            "; ok: Verilator against the Julia function; netlist: formal check of the gate netlist (ABC)")
    isempty(ex.references) && return
    println(io, "\n  hand-written reference      ", join((lpad(string(c), 10) for c in cols)), "   ok")
    for r in ex.references
        ok = !isempty(r.error) ? "ERR" : r.correct === missing ? "-" : r.correct ? "yes" : "NO"
        println(io, "  ", rpad(r.point.id, 26), join((lpad(fmt(metric(r, c)), 10) for c in cols)), "   ", ok)
        d = metric(r, :declared_latency)
        isfinite(d) && isfinite(metric(r, :latency)) && d != metric(r, :latency) &&
            println(io, "      note: registered latency $(Int(d)), measured $(Int(metric(r, :latency))) cycles")
        isempty(r.error) || println(io, "      ", first(r.error, 300))
        c = compare(ex, r)
        isempty(c.dominated_by) || println(io, "      dominated by generated: ", join(c.dominated_by, ", "))
        isempty(c.dominates) || println(io, "      dominates generated: ", length(c.dominates) == count(q -> isempty(q.same_as) && isempty(q.error), ex.results) ? "all" : join(c.dominates, ", "))
        isempty(c.dominated_by) && isempty(c.dominates) && println(io, "      on the same front as the generated points (neither dominates)")
    end
end
