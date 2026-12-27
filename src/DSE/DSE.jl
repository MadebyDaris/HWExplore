# DSE.jl: design-space exploration for HWGraph kernels.
#
# knobs (Space.jl) → design points → RTL (the existing emitters) → Yosys + ABC area/delay
# (DotGen's synth_rtl, the same script DotGen sweeps use) → Verilator check against the
# Julia golden model (Verify.jl) → metrics → Pareto front on the objectives you choose
# (Explore.jl), with hand-written primitives measured the same way as reference points
# (Reference.jl). Use it as `using HWExplore.DSE`.
module DSE

using Random
using ..HWExplore: HWGraph, Opcode, OP_REG, OP_PRIMITIVE, OP_MUL, OP_MOD, SHAREABLE_OPS, extract_and_translate,
                   schedule_asap!, schedule_alap!, check_schedule, emit_verilog, PRIMITIVES, chain_arrivals
using ..DotGen
using ..DotGen: synth_rtl, find_liberty, pareto_front, equiv_check

include("Space.jl")
include("Verify.jl")
include("Explore.jl")
include("Reference.jl")

end # module DSE
