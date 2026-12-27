# Space.jl: what a design point is, the knobs that span the space, and enumeration.
#
# A knob is one axis of the space: a name, the values to try for a given graph, and how
# a value changes the implementation (`Impl`) that gets built. A design point is one
# value per knob. Many combinations build the same hardware (the schedule knob means
# nothing for the shared datapath, a budget of 4 units for 4 multiplies is no sharing),
# so points are deduplicated on the canonical implementation, not on the knob values.
#
# Adding a knob: add a field to `Impl` if the existing ones can't express it, a `Knob`
# constructor below, and handle the field in `canonical` and `realize` (Explore.jl).

export Impl, Knob, DesignPoint, datapath_knob, schedule_knob, share_knob, retime_knob, clock_knob, default_knobs,
       design_space, op_counts

"""
    Impl

How one design point is built. Knobs write into it; `realize` reads it.

- `datapath`: `:pipelined` (one operator per node, values carried in shift chains; the
  plain emitter) or `:shared` (nodes bound onto functional units behind operand muxes,
  results held in registers; `emit_verilog(...; share=...)`).
- `schedule`: `:asap` or `:alap`. Pipelined only: the shared datapath always re-schedules
  itself with the resource-constrained list scheduler.
- `share`: shared only, units per opcode class; a class that is missing (or budgeted at
  least its node count) gets one dedicated operator per node.
- `clock_ps`: target clock period the scheduler chains operations against (both
  datapaths), or `0` for one operation per cycle. Shapes the schedule only: the reported
  delay is still the synthesized one.
- `retime`: pipelined only. Emit the datapath registers free-running (`retimable=true`) and
  let synthesis move them through the logic (`synth_rtl(...; retime=true)`). Same cycle
  count, shorter critical path when the schedule left the stages unbalanced (a 2-cycle
  multiply is one cycle of logic and one of delay until retiming pushes the second register
  into it). The shared datapath's hold registers keep their reset, so they don't move.
"""
Base.@kwdef mutable struct Impl
    datapath::Symbol = :pipelined
    schedule::Symbol = :asap
    share::Dict{Opcode,Int} = Dict{Opcode,Int}()
    retime::Bool = false
    clock_ps::Int = 0
end

"""
    Knob(name, values, apply!, doc)

One axis of the design space. `values(graph)` lists the candidates for that graph;
`apply!(impl, value)` writes a value into an [`Impl`](@ref).
"""
struct Knob
    name::Symbol
    values::Function
    apply!::Function
    doc::String
end

Base.show(io::IO, k::Knob) = print(io, "Knob(:", k.name, ")")

"""
    DesignPoint

One point of the space: `id` (readable, unique, from the implementation), `impl`, and
`knobs`, the knob values, with `missing` for knobs that don't affect this point.
"""
struct DesignPoint
    id::String
    impl::Impl
    knobs::NamedTuple
end

Base.show(io::IO, p::DesignPoint) = print(io, "DesignPoint(\"", p.id, "\")")

"Number of nodes of each shareable opcode class in `graph` (primitive nodes excluded)."
function op_counts(graph::HWGraph)
    c = Dict{Opcode,Int}()
    for n in values(graph.nodes)
        n.op in SHAREABLE_OPS && n.primitive === nothing && (c[n.op] = get(c, n.op, 0) + 1)
    end
    return c
end

opname(op::Opcode) = lowercase(replace(string(op), "OP_" => ""))

# ---- knobs ------------------------------------------------------------------------------

"`:datapath` knob: pipelined (one operator per node) vs shared (units + operand muxes)."
datapath_knob(vals=(:pipelined, :shared)) =
    Knob(:datapath, _ -> collect(vals), (impl, v) -> (impl.datapath = v),
         "pipelined: one operator per node; shared: bound functional units behind operand muxes")

"`:schedule` knob (pipelined datapath only): `:asap` or `:alap`."
schedule_knob(vals=(:asap, :alap)) =
    Knob(:schedule, _ -> collect(vals), (impl, v) -> (impl.schedule = v),
         "start each node as early (asap) or as late (alap) as the minimum latency allows")

"`:retime` knob (pipelined datapath only): synthesize with register retiming (`true`) or with the registers where the schedule put them."
retime_knob(vals=(false, true)) =
    Knob(:retime, _ -> collect(vals), (impl, v) -> (impl.retime = v),
         "let synthesis move the (reset-free) datapath registers through the logic")

"""
    clock_knob(values=nothing; stages=4)

`:clock_ps` knob: the target clock period for operation chaining (`0` = one operation per
cycle, the unchained schedule). By default `0` plus periods derived from the graph: its
critical path P (every operation chained, estimated with `node_delay_ps`) split into
1…`stages` cycles, `cld(P, k)`, keeping one period per distinct ASAP latency.
"""
function clock_knob(values=nothing; stages::Int=4)
    vals(g) = values === nothing ? auto_clocks(g; stages) : collect(Int, values)
    Knob(:clock_ps, vals, (impl, v) -> (impl.clock_ps = v),
         "target clock period (ps) to chain operations against; 0 = one operation per cycle")
end

function auto_clocks(graph::HWGraph; stages::Int=4)
    g = deepcopy(graph)
    schedule_asap!(g; clock_ps=10^9)
    P = maximum(values(chain_arrivals(g)); init=0)
    P > 0 || return [0]
    clocks, seen = [0], Set{Int}()
    for k in 1:stages
        T = cld(P, k)
        h = deepcopy(graph)
        schedule_asap!(h; clock_ps=T)
        h.latency in seen && continue
        push!(seen, h.latency)
        push!(clocks, T)
    end
    return clocks
end

"""
    share_knob(op; values=nothing)

`:share_<op>` knob (shared datapath only): how many units of class `op`. By default every
count from 1 up to the number of `op` nodes in the graph.
"""
function share_knob(op::Opcode; values=nothing)
    op in SHAREABLE_OPS || error("[DSE] $op can't be shared; shareable: $(SHAREABLE_OPS)")
    vals(g) = values === nothing ? collect(1:max(1, get(op_counts(g), op, 0))) : collect(values)
    Knob(Symbol("share_", opname(op)), vals, (impl, v) -> (impl.share[op] = v),
         "number of $(opname(op)) units in the shared datapath")
end

"""
    default_knobs(graph; share=(OP_MUL, OP_MOD)) -> Vector{Knob}

Datapath style, schedule, a target clock for chaining (unless `clock=false`; see
[`clock_knob`](@ref)), and a sharing budget for each class in `share` that has at least
two nodes in `graph` (sharing one node with itself saves nothing). Only multipliers and
dividers by default: a unit's operand mux costs about as much as an adder, and far more than
a bitwise gate, so sharing cheap classes multiplies the space without saving area. Pass
e.g. `share=(OP_MUL, OP_ADD)` to explore more.
"""
function default_knobs(graph::HWGraph; share=(OP_MUL, OP_MOD), clock::Bool=true)
    ks = [datapath_knob(), schedule_knob()]
    clock && push!(ks, clock_knob())
    for (op, n) in sort!(collect(op_counts(graph)); by=kv -> Int(kv[1]))
        op in share && n >= 2 && push!(ks, share_knob(op))
    end
    return ks
end

# ---- enumeration ------------------------------------------------------------------------

# The hardware an Impl builds, with everything that can't change it normalized away.
function canonical(impl::Impl, counts::Dict{Opcode,Int})
    impl.datapath in (:pipelined, :shared) || error("[DSE] unknown datapath $(impl.datapath)")
    if impl.datapath == :pipelined
        impl.schedule in (:asap, :alap) || error("[DSE] unknown schedule $(impl.schedule)")
        return (:pipelined, impl.schedule, (), impl.retime, impl.clock_ps)
    end
    share = Tuple(sort!([(op, n) for (op, n) in impl.share if n < get(counts, op, 0)]; by=t -> Int(t[1])))
    return (:shared, :list, share, false, impl.clock_ps)
end

function point_id(key)
    sfx = (key[5] > 0 ? "_clk$(key[5])" : "") * (key[4] ? "_rt" : "")
    key[1] == :pipelined && return "pipelined_$(key[2])$sfx"
    isempty(key[3]) && return "shared_full$sfx"
    return "shared_" * join(("$(opname(op))$n" for (op, n) in key[3]), "_") * sfx
end

function build_impl(knobs, vals)
    impl = Impl()
    for (k, v) in zip(knobs, vals)
        k.apply!(impl, v)
    end
    return impl
end

"""
    design_space(graph, knobs=default_knobs(graph)) -> Vector{DesignPoint}

Every combination of knob values, deduplicated on the hardware it builds, in enumeration
order. A knob value is recorded as `missing` when changing that knob alone could not
change the point (e.g. `schedule` on a shared point).
"""
function design_space(graph::HWGraph, knobs::AbstractVector{Knob}=default_knobs(graph))
    isempty(knobs) && return [DesignPoint("pipelined_asap", Impl(), NamedTuple())]
    counts = op_counts(graph)
    vals = [k.values(graph) for k in knobs]
    any(isempty, vals) && error("[DSE] knob(s) with no values: $(join((k.name for (k, v) in zip(knobs, vals) if isempty(v)), ", "))")
    names = Tuple(k.name for k in knobs)
    seen = Set{Any}()
    points = DesignPoint[]
    for combo in Iterators.product(vals...)
        impl = build_impl(knobs, combo)
        key = canonical(impl, counts)
        key in seen && continue
        push!(seen, key)
        # a knob matters here if some other value of it alone changes the hardware
        shown = map(enumerate(combo)) do (i, v)
            matters = any(vals[i]) do w
                w == v && return false
                alt = collect(Any, combo); alt[i] = w
                canonical(build_impl(knobs, alt), counts) != key
            end
            matters ? v : missing
        end
        impl.share = Dict{Opcode,Int}(key[3])        # build exactly what was deduplicated on
        impl.retime = key[4]
        impl.clock_ps = key[5]
        push!(points, DesignPoint(point_id(key), impl, NamedTuple{names}(Tuple(shown))))
    end
    return points
end
