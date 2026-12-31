# examples/dse_vector_dot4.jl
#
# Design-space exploration of a 4-element dot product: every combination of datapath
# style (pipelined / shared), schedule (ASAP / ALAP) and number of multipliers and adders,
# each one synthesized (Yosys + ABC, IHP SG13G2) and checked bit-exactly in Verilator
# against the Julia function itself.
#
#   julia --project=. examples/dse_vector_dot4.jl
#
# Writes dse/vector_dot4/results.csv (+ per-point RTL and logs under dse/vector_dot4/points/).

using HWExplore
using HWExplore.DSE

function dot4(a0::Int32, a1::Int32, a2::Int32, a3::Int32,
              b0::Int32, b1::Int32, b2::Int32, b3::Int32)
    (a0 * b0 + a1 * b1) + (a2 * b2 + a3 * b3)
end

# share adders too (the default only shares multipliers and dividers)
ex = explore(dot4, NTuple{8,Int32}; name="vector_dot4", objectives=[:area_um2, :time_ns],
             knobs=g -> [default_knobs(g; share=(OP_MUL, OP_ADD))..., retime_knob()])

# Same results, a different question: smallest area for a given number of cycles.
println("\nPareto front on area × latency (cycles):")
for r in sort(pareto(ex.results, [:area_um2, :latency]); by=r -> r.metrics[:latency])
    println("  ", rpad(r.point.id, 24), Int(r.metrics[:latency]), " cycles  ", round(r.metrics[:area_um2]), " µm²")
end
