# examples/dse_primitives.jl
#
# Generated design spaces against the hand-written primitives in hw/rtl/primitives/:
# each kernel below is the Julia version of one primitive, explored like any other kernel,
# with the primitive added as a reference point (same synthesis script, same vectors,
# latency measured the same way).
#
#   julia --project=. examples/dse_primitives.jl
#   python3 synth/plot_dse.py dse/simd_dot4/results.csv dse/sat_add4/results.csv dse/mod_12289/results.csv
#
# The frontend doesn't inline calls to helper functions yet, so each lane is written out.

using HWExplore
using HWExplore.DSE

# hwx_simd_mac with the accumulator reset: Σ a_i·b_i over four signed bytes of each operand.
function simd_dot4(a::Int32, b::Int32)
    ((a << 24) >> 24) * ((b << 24) >> 24) + ((a << 16) >> 24) * ((b << 16) >> 24) +
    (((a << 8) >> 24) * ((b << 8) >> 24) + (a >> 24) * (b >> 24))
end

# hwx_saturating_add: four signed bytes added lane by lane, clamped to [-128, 127].
function sat_add4(a::Int32, b::Int32)
    s0 = ((a << 24) >> 24) + ((b << 24) >> 24)
    s1 = ((a << 16) >> 24) + ((b << 16) >> 24)
    s2 = ((a << 8) >> 24) + ((b << 8) >> 24)
    s3 = (a >> 24) + (b >> 24)
    c0 = s0 > Int32(127) ? Int32(127) : s0 < Int32(-128) ? Int32(-128) : s0
    c1 = s1 > Int32(127) ? Int32(127) : s1 < Int32(-128) ? Int32(-128) : s1
    c2 = s2 > Int32(127) ? Int32(127) : s2 < Int32(-128) ? Int32(-128) : s2
    c3 = s3 > Int32(127) ? Int32(127) : s3 < Int32(-128) ? Int32(-128) : s3
    (c0 & Int32(0xff)) | ((c1 & Int32(0xff)) << 8) | ((c2 & Int32(0xff)) << 16) | ((c3 & Int32(0xff)) << 24)
end

# hwx_barrett_reduction: x mod 12289 (the generated version is a plain `%`).
mod_12289(x::UInt32) = x % UInt32(12289)

for (f, T, ref) in ((simd_dot4, NTuple{2,Int32}, primitive_reference(:simd_mac; reset_each=true)),
                    (sat_add4,  NTuple{2,Int32}, primitive_reference(:saturating_add)),
                    (mod_12289, Tuple{UInt32},   primitive_reference(:barrett_reduction)))
    explore(f, T; references=[ref], objectives=[:area_um2, :time_ns], knobs=g -> [default_knobs(g)..., retime_knob()])
end
