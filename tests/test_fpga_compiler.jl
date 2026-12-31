# tests/test_fpga_compiler.jl — HWExplore.FPGACompiler (GPUCompiler target, typed IR,
# overlays, validation, LLVM output). Run with: julia --project=. tests/test_fpga_compiler.jl

using Test
using HWExplore
using HWExplore.FPGACompiler

# ── kernels ──────────────────────────────────────────────────────────────────
sat8(a::Int8, b::Int8) = clamp(Int16(a) + Int16(b), Int16(-128), Int16(127)) % Int8
sat32(a::Int32, b::Int32) = clamp(Int64(a) + Int64(b), typemin(Int32), typemax(Int32)) % Int32
dot4(a::NTuple{4,Int8}, b::NTuple{4,Int8}) = reduce(+, Int32.(a) .* Int32.(b))  # Int32 sum

grow(x::Vector{Int}) = (push!(x, 1); @inbounds x[1])
dyn(x) = (y = Any[x][1]; y + 1)
fib(n::Int) = n < 2 ? n : fib(n - 1) + fib(n - 2)
checked8(x::Int) = Int8(x)                  # InexactError path
guarded(x::Int) = try Int8(x) catch; Int8(0) end

# overlay: the host method and the FPGA method differ, so we can see which one was used
hwop(x::Int32) = x + Int32(1)
@fpga_overlay hwop(x::Int32) = x ⊻ Int32(0x55)
use_hwop(x::Int32) = hwop(x) * Int32(3)
Base.Experimental.@MethodTable(PLAIN_MT)          # an empty overlay table

const TT2_8  = Tuple{Int8,Int8}
const TT_DOT = Tuple{NTuple{4,Int8},NTuple{4,Int8}}

@testset "FPGACompiler" begin

@testset "module wiring" begin
    @test isdefined(HWExplore, :FPGACompiler)
    @test HWExplore.FPGACompiler isa Module
    # HWExplore re-exports the hint registry from the submodule (one copy only)
    @test HWExplore.register_unroll_hint! === FPGACompiler.register_unroll_hint!
    @test HWExplore.get_unroll_hint === FPGACompiler.get_unroll_hint
    # no clash with HWExplore.@unroll (HWGraph loop rewriting)
    @test isdefined(HWExplore, Symbol("@unroll"))
    @test isdefined(FPGACompiler, Symbol("@fpga_unroll"))
    @test !isdefined(FPGACompiler, :code_typed) || FPGACompiler.code_typed === Base.code_typed
    job = fpga_job(sat8, TT2_8)
    @test job.config.target isa FPGATarget
    @test job.config.params.method_table === FPGA_METHOD_TABLE
    @test !job.config.kernel
end

@testset "LLVM IR: saturating add" begin
    ir8 = fpga_code_llvm(sat8, TT2_8)
    @test occursin("define i8 @", ir8)
    @test occursin("llvm.sadd.sat.i8", ir8)          # LLVM recognised the clamp idiom
    @test !occursin("jl_", ir8)                       # no Julia runtime calls
    @test !occursin("!dbg", ir8)                      # debug info stripped
    ir32 = fpga_code_llvm(sat32, Tuple{Int32,Int32})
    @test occursin("define i32 @", ir32)
    @test occursin("llvm.sadd.sat.i32", ir32)
end

@testset "LLVM IR: tuple dot product" begin
    ir = fpga_code_llvm(dot4, TT_DOT)
    @test occursin(r"define i32 @", ir)
    @test occursin("mul", ir)
    @test !occursin("<4 x", ir)                       # vectorisation disabled for this target
    @test !occursin("jl_", ir)
    # the do-block form returns the callback's value and manages the context
    nfun = fpga_compile(dot4, TT_DOT) do mod
        count(f -> !isempty(HWExplore.LLVM.blocks(f)), HWExplore.LLVM.functions(mod))
    end
    @test nfun == 1
    @test_throws ErrorException fpga_compile(dot4, TT_DOT)   # no active context
    r = estimate_resources(dot4, TT_DOT)
    @test r["estimated_dsps"] >= 1
    @test r["estimated_ffs"] > 0
end

@testset "fpga_code_native writes .ll and .bc" begin
    d = mktempdir()
    ll = fpga_code_native(sat8, TT2_8; output=joinpath(d, "sat8.ll"))
    @test isfile(ll) && occursin("llvm.sadd.sat.i8", read(ll, String))
    bc = fpga_code_native(sat8, TT2_8; format=:bc, output=joinpath(d, "sat8.bc"))
    @test isfile(bc) && read(bc)[1:4] == UInt8[0x42, 0x43, 0xc0, 0xde]   # "BC" magic
    @test_throws ArgumentError fpga_code_native(sat8, TT2_8; format=:obj)
end

@testset "typed IR (optimized, inlined)" begin
    ci, rt = fpga_code_typed(dot4, TT_DOT)
    @test ci isa Core.CodeInfo
    @test rt === Int32
    calls = [s for s in ci.code if s isa Expr && s.head in (:call, :invoke)]
    @test !any(s -> s.head === :invoke, calls)        # sum/broadcast fully inlined
    @test any(s -> s.args[1] == GlobalRef(Base, :mul_int), calls)
    ir, rt2 = fpga_code_ircode(sat8, TT2_8)
    @test ir isa Core.Compiler.IRCode
    @test rt2 === Int8
    # unoptimized typed IR still has the generic calls
    ci0, _ = fpga_code_typed(dot4, TT_DOT; optimize=false)
    @test length(ci0.code) != length(ci.code) || ci0.code != ci.code
end

@testset "method overlays" begin
    @test use_hwop(Int32(2)) == Int32(9)              # host: (2+1)*3
    ci, rt = fpga_code_typed(use_hwop, Tuple{Int32})
    s = string(ci)
    @test occursin("xor_int", s)                      # overlay body used
    @test !occursin("add_int", s)
    ir = fpga_code_llvm(use_hwop, Tuple{Int32})
    @test occursin("xor i32", ir) && occursin("85", ir)
    # a job with the global method table only does not see the overlay
    ci2, _ = fpga_code_typed(use_hwop, Tuple{Int32};
                             params=FPGACompilerParams(method_table=PLAIN_MT))
    @test occursin("add_int", string(ci2)) && !occursin("xor_int", string(ci2))
end

@testset "validate_kernel" begin
    @test isempty(validate_kernel(sat8, TT2_8))
    @test isempty(validate_kernel(sat32, Tuple{Int32,Int32}))
    @test isempty(validate_kernel(dot4, TT_DOT))

    has(issues, pat) = any(m -> occursin(pat, m), issues)
    gi = validate_kernel(grow, Tuple{Vector{Int}})
    @test has(gi, "array mutation")
    di = validate_kernel(dyn, Tuple{Int})
    @test has(di, "not concrete")
    @test has(di, "jl_alloc_genericmemory")
    @test has(di, "heap allocation")
    @test has(di, "dynamic dispatch")
    @test has(validate_kernel(fib, Tuple{Int}), "recursion")
    @test has(validate_kernel(checked8, Tuple{Int}), "exception path")
    @test has(validate_kernel(guarded, Tuple{Int}), "try/catch")
    @test has(validate_kernel(sat8, Tuple{Any,Any}), "non-concrete")
    @test has(validate_kernel(sat8, Tuple{Float64,Float64}), "no method")
end

@testset "annotation macros record hints" begin
    clear_hints!()
    @fpga_kernel function k_hint(n::Int)
        s = 0
        @fpga_pipeline II=2 for i in 1:n
            s += i
        end
        @fpga_unroll factor=4 for i in 1:n
            s += i
        end
        s
    end
    @test is_registered_kernel(:k_hint)
    @test k_hint(4) == 20
    @test (ii=2,) in values(FPGACompiler.PIPELINE_HINTS)
    @test (factor=4, full=false) in values(FPGACompiler.UNROLL_HINTS)
    clear_unroll_hints!()
    @test isempty(FPGACompiler.UNROLL_HINTS) && !isempty(FPGACompiler.PIPELINE_HINTS)
    clear_hints!()
    @test !is_registered_kernel(:k_hint)
    @test_throws LoadError @eval @fpga_pipeline II=x for i in 1:2 end
end

end
