# HWExplore.FPGACompiler: GPUCompiler-based compilation of Julia kernels.
#
# Two outputs, both driven by one GPUCompiler job (`fpga_job`) for `FPGATarget`:
#   * typed, optimized Julia IR (`fpga_code_typed`, `fpga_code_ircode`): inference and
#     inlining run with the FPGA method table, so `@fpga_overlay` definitions replace the
#     Base/package methods they shadow. This is the level a future HWGraph translator
#     would consume (inlined user/package code, exact intrinsics and widths).
#   * LLVM IR (`fpga_compile`, `fpga_code_llvm`, `fpga_code_native`) for vendor HLS tools.
#
# The HWGraph generation path (IRTools → IRTranslator) does not use this module.

module FPGACompiler

using GPUCompiler
using LLVM

export FPGATarget, FPGACompilerParams, FPGA_METHOD_TABLE, @fpga_overlay
export fpga_job, fpga_compile, fpga_code_llvm, fpga_code_native
export fpga_code_typed, fpga_code_ircode, validate_kernel, estimate_resources
export @fpga_kernel, @fpga_pipeline, @fpga_unroll
export register_pipeline_hint!, register_unroll_hint!, register_kernel!
export get_pipeline_hint, get_unroll_hint, is_registered_kernel
export clear_hints!, clear_unroll_hints!

# ============================================================================
# Hint registry (filled by @fpga_pipeline / @fpga_unroll / @fpga_kernel)
# ============================================================================

const PIPELINE_HINTS = Dict{UInt64, NamedTuple{(:ii,), Tuple{Int}}}()
const UNROLL_HINTS = Dict{UInt64, NamedTuple{(:factor, :full), Tuple{Int, Bool}}}()
const KERNEL_REGISTRY = Set{Symbol}()
const REGISTRY_LOCK = ReentrantLock()

"Register a pipeline hint (target initiation interval) for the loop with hash `id`."
register_pipeline_hint!(id::UInt64, ii::Int) =
    lock(() -> (PIPELINE_HINTS[id] = (ii=ii,)), REGISTRY_LOCK)

"Register an unroll hint for the loop with hash `id`."
register_unroll_hint!(id::UInt64, factor::Int, full::Bool) =
    lock(() -> (UNROLL_HINTS[id] = (factor=factor, full=full)), REGISTRY_LOCK)

"Register `name` as an FPGA kernel."
register_kernel!(name::Symbol) = lock(() -> push!(KERNEL_REGISTRY, name), REGISTRY_LOCK)

"Pipeline hint for the loop with hash `id`, or `nothing`."
get_pipeline_hint(id::UInt64) = lock(() -> get(PIPELINE_HINTS, id, nothing), REGISTRY_LOCK)

"Unroll hint for the loop with hash `id`, or `nothing`."
get_unroll_hint(id::UInt64) = lock(() -> get(UNROLL_HINTS, id, nothing), REGISTRY_LOCK)

"Whether `name` was registered with `@fpga_kernel`."
is_registered_kernel(name::Symbol) = lock(() -> name in KERNEL_REGISTRY, REGISTRY_LOCK)

"Clear the unroll hints only."
clear_unroll_hints!() = lock(() -> (empty!(UNROLL_HINTS); nothing), REGISTRY_LOCK)

"Clear every registered hint and kernel (useful for testing)."
function clear_hints!()
    lock(REGISTRY_LOCK) do
        empty!(PIPELINE_HINTS); empty!(UNROLL_HINTS); empty!(KERNEL_REGISTRY)
    end
    return nothing
end

# ============================================================================
# Method overlays
# ============================================================================

"""
    FPGA_METHOD_TABLE

Overlay method table consulted by the FPGA compiler's interpreter before the global one.
Methods added with [`@fpga_overlay`](@ref) replace the Base/package methods they shadow
inside `fpga_*` compilation only; ordinary Julia execution is unaffected.
"""
Base.Experimental.@MethodTable FPGA_METHOD_TABLE

"""
    @fpga_overlay function f(args...) ... end

Define a method of `f` that is used only when compiling for the FPGA target
(typed IR and LLVM IR from this module). Typical uses: map a package function onto a
hardware-friendly implementation, or strip exception paths
(`@fpga_overlay Base.throw_boundserror(A, I) = Base.inferencebarrier(nothing)`-style).

```julia
mulhi(a::Int32, b::Int32) = Int32((Int64(a) * Int64(b)) >> 32)
@fpga_overlay mulhi(a::Int32, b::Int32) = my_dsp_mulhi(a, b)
```
"""
macro fpga_overlay(ex)
    esc(Expr(:macrocall, GlobalRef(Base.Experimental, Symbol("@overlay")), __source__,
             GlobalRef(@__MODULE__, :FPGA_METHOD_TABLE), ex))
end

# ============================================================================
# GPUCompiler target, parameters and runtime
# ============================================================================

"""
    FPGATarget(; triple=Sys.MACHINE)

GPUCompiler target for FPGA flows. The LLVM triple defaults to the host's (so the
datalayout is one LLVM always supports); HLS front ends usually only need the IR and
re-target it themselves. Pass e.g. `triple="spir64-unknown-unknown"` when the installed
LLVM has that backend.
"""
Base.@kwdef struct FPGATarget <: GPUCompiler.AbstractCompilerTarget
    triple::String = Sys.MACHINE
end

GPUCompiler.llvm_triple(t::FPGATarget) = t.triple

"""
    FPGACompilerParams(; method_table=FPGA_METHOD_TABLE)

Compiler parameters: the overlay method table used during inference.
"""
struct FPGACompilerParams <: GPUCompiler.AbstractCompilerParams
    method_table::Core.MethodTable
end
FPGACompilerParams(; method_table::Core.MethodTable=FPGA_METHOD_TABLE) =
    FPGACompilerParams(method_table)

# Device runtime: GPUCompiler lowers exceptions/allocations to calls into this module
# (it does not use the Julia runtime). Hardware has none of these, so they are stubs;
# validate_kernel reports the code paths that would need them.
module Runtime
    signal_exception() = return
    malloc(sz) = C_NULL
    report_oom(sz) = return
    report_exception(ex) = return
    report_exception_name(ex) = return
    report_exception_frame(idx, func, file, line) = return
end

const FPGAJob = GPUCompiler.CompilerJob{FPGATarget, FPGACompilerParams}

GPUCompiler.runtime_module(::FPGAJob) = Runtime
GPUCompiler.method_table(@nospecialize(job::FPGAJob)) = job.config.params.method_table
# No vectorization: SIMD shuffles are a CPU artefact, not hardware parallelism.
GPUCompiler.can_vectorize(@nospecialize(job::FPGAJob)) = false

_tt(types) = Base.to_tuple_type(types)

"""
    fpga_job(f, types; target=FPGATarget(), params=FPGACompilerParams(), kwargs...)

The GPUCompiler `CompilerJob` for `f(::types...)`. Extra keyword arguments go to
`GPUCompiler.CompilerConfig` (e.g. `optimize=false`, `validate=false`, `opt_level=1`).
Kernels are compiled as ordinary functions (`kernel=false`): they may return values.
Debug info is off and stripped by default (`debug_level=0, strip=true`) so the IR stays readable.
"""
function fpga_job(f, types; target::FPGATarget=FPGATarget(),
                  params::FPGACompilerParams=FPGACompilerParams(), kwargs...)
    mi = GPUCompiler.methodinstance(typeof(f), _tt(types), Base.get_world_counter())
    config = GPUCompiler.CompilerConfig(target, params; kernel=false, debug_level=0, strip=true, kwargs...)
    return GPUCompiler.CompilerJob(mi, config)
end

# ============================================================================
# Typed Julia IR
# ============================================================================

"""
    fpga_code_typed(f, types; optimize=true, kwargs...) -> CodeInfo => return type

Typed Julia IR of `f(::types...)` as inferred by the FPGA compiler's interpreter:
with `optimize=true`, calls are inlined and constants propagated, and `@fpga_overlay`
methods are used in place of the ones they shadow. `kwargs` go to [`fpga_job`](@ref).
"""
function fpga_code_typed(f, types; optimize::Bool=true, kwargs...)
    job = fpga_job(f, types; kwargs...)
    return only(GPUCompiler.code_typed(job; optimize))
end

"""
    fpga_code_ircode(f, types; kwargs...) -> IRCode => return type

Like [`fpga_code_typed`](@ref) with `optimize=true`, but returns the compiler's
`Core.Compiler.IRCode` (SSA with explicit CFG and φ nodes), the form an IR-to-HWGraph
translator walks.
"""
function fpga_code_ircode(f, types; kwargs...)
    job = fpga_job(f, types; kwargs...)
    interp = GPUCompiler.get_interpreter(job)
    return only(Base.code_ircode_by_type(job.source.specTypes; interp))
end

# ============================================================================
# LLVM IR
# ============================================================================

"""
    fpga_compile(fn, f, types; kwargs...)
    fpga_compile(f, types; kwargs...) -> LLVM.Module

Compile `f(::types...)` to LLVM IR. The module lives in an LLVM context, so the
do-block form `fpga_compile(f, types) do mod ... end` is the safe one: it creates a
context, calls `fn(mod)` and returns its result. The two-argument form requires an
active context (e.g. inside `GPUCompiler.JuliaContext() do ctx ... end`) and returns the
module. `kwargs` go to [`fpga_job`](@ref).

```julia
sat8(a::Int8, b::Int8) = Int8(clamp(Int16(a) + Int16(b), -128, 127))
fpga_compile(sat8, Tuple{Int8,Int8}) do mod
    string(mod)
end
```
"""
function fpga_compile(fn::Function, f, types; kwargs...)
    job = fpga_job(f, types; kwargs...)
    GPUCompiler.JuliaContext() do ctx
        mod, _ = GPUCompiler.compile(:llvm, job)
        try
            fn(mod)
        finally
            dispose(mod)
        end
    end
end

function fpga_compile(f, types; kwargs...)
    LLVM.context(; throw_error=false) === nothing &&
        error("fpga_compile(f, types) needs an active LLVM context; use the do-block form " *
              "`fpga_compile(f, types) do mod ... end` or fpga_code_llvm instead")
    job = fpga_job(f, types; kwargs...)
    mod, _ = GPUCompiler.compile(:llvm, job)
    return mod
end

"""
    fpga_code_llvm(f, types; kwargs...) -> String

The LLVM IR module of `f(::types...)` as text.
"""
fpga_code_llvm(f, types; kwargs...) = fpga_compile(string, f, types; kwargs...)

"""
    fpga_code_native(f, types; format=:ll, output=nothing, kwargs...) -> path

Write the LLVM IR of `f(::types...)` to a file for a vendor HLS tool: text IR
(`format=:ll`) or bitcode (`format=:bc`). The file name defaults to
`<name>_fpga.ll|bc` in the current directory.

```julia
path = fpga_code_native(sat8, Tuple{Int8,Int8}; output="sat8.ll")
run(`vitis_hls -f \$path`)   # vendor tools are not required by this function
```
"""
function fpga_code_native(f, types; format::Symbol=:ll,
                          output::Union{AbstractString,Nothing}=nothing, kwargs...)
    format in (:ll, :bc) || throw(ArgumentError("format must be :ll or :bc, got :$format"))
    output = something(output, string(nameof(f), "_fpga", format == :bc ? ".bc" : ".ll"))
    fpga_compile(f, types; kwargs...) do mod
        format == :bc ? write(output, mod) : write(output, string(mod))
    end
    return output
end

# ============================================================================
# Validation and estimates
# ============================================================================

# Resolve the callee of a `:call` statement to a value when it is a global constant.
function _callee(ci, @nospecialize(x))
    x isa GlobalRef && return isdefined(x.mod, x.name) ? getglobal(x.mod, x.name) : nothing
    x isa QuoteNode && return x.value
    x isa Core.SSAValue && return nothing
    return x
end

_argtype(ci, @nospecialize(x)) =
    x isa Core.Argument ? ci.slottypes[x.n] :
    x isa Core.SSAValue ? ci.ssavaluetypes[x.id] : typeof(x)

const _THROWERS = r"^throw|_throw|^error$"

"""
    validate_kernel(f, types) -> Vector{String}

Synthesizability check on the optimized typed IR produced by the FPGA interpreter
(overlays applied). Returns one message per problem; empty means none found:

- non-concrete argument or return types;
- dynamic dispatch (a call that inference could not resolve);
- runtime/foreign calls (`ccall`, heap allocation such as `jl_alloc_genericmemory`);
- mutable object construction and array resizing (`setfield!` on an `Array`);
- exception paths (`throw`, bounds-check errors; use `@inbounds` or an overlay);
- `try`/`catch`;
- recursion and calls that were not inlined.
"""
function validate_kernel(f, types)
    tt = _tt(types)
    issues = String[]
    fname = nameof(f)
    for (i, t) in enumerate(tt.parameters)
        isconcretetype(t) || push!(issues, "argument $i has non-concrete type $t")
    end
    hasmethod(f, tt) || (push!(issues, "no method of $fname for $tt"); return issues)

    ci, rt = try
        fpga_code_typed(f, tt; optimize=true)
    catch e
        push!(issues, "type inference failed: $(sprint(showerror, e))")
        return issues
    end
    isconcretetype(rt) || rt === Union{} ||
        push!(issues, "return type $rt is not concrete (type instability)")
    rt === Union{} && push!(issues, "$fname always throws")

    self = which(f, tt)
    seen = Set{String}()
    note!(msg) = msg in seen || (push!(seen, msg); push!(issues, msg))

    for stmt in ci.code
        if stmt isa Core.EnterNode
            note!("try/catch in $fname is not supported")
        elseif stmt isa Expr && stmt.head === :foreigncall
            name = stmt.args[1]
            name = name isa QuoteNode ? name.value : name
            note!("runtime/foreign call $(repr(name)) in $fname (allocation or ccall)")
        elseif stmt isa Expr && stmt.head === :new
            T = _callee(ci, stmt.args[1])
            T isa Type && ismutabletype(T) &&
                note!("heap allocation of mutable $T in $fname")
        elseif stmt isa Expr && stmt.head === :invoke
            mi = stmt.args[1]
            mi isa Core.CodeInstance && (mi = mi.def)
            m = mi isa Core.MethodInstance ? mi.def : nothing
            mname = m isa Method ? string(m.name) : string(mi)
            if m === self
                note!("recursion in $fname: FPGAs need a static call graph")
            elseif occursin(_THROWERS, mname)
                note!("exception path ($mname) in $fname: use @inbounds or an @fpga_overlay")
            else
                note!("call to $mname was not inlined in $fname")
            end
        elseif stmt isa Expr && stmt.head === :call
            g = _callee(ci, stmt.args[1])
            if g === Core.throw
                note!("exception path (throw) in $fname")
            elseif g === Core.setfield! && length(stmt.args) >= 2 &&
                   _argtype(ci, stmt.args[2]) <: Array
                note!("array mutation/resizing in $fname (push!, resize!, ...)")
            elseif g isa Core.Builtin || g isa Core.IntrinsicFunction
                # fine: maps to an operator or a field access
            else
                note!("dynamic dispatch on $(something(g, stmt.args[1])) in $fname")
            end
        end
    end
    return issues
end

"""
    estimate_resources(f, types) -> Dict{String,Int}

Very rough FPGA resource estimate from the LLVM IR: one DSP per multiply, 10 LUTs per
add/sub, one BRAM port per load/store, one FF per instruction.
"""
function estimate_resources(f, types)
    fpga_compile(f, types) do mod
        r = Dict("estimated_luts" => 0, "estimated_ffs" => 0,
                 "estimated_dsps" => 0, "estimated_brams" => 0)
        for fn in LLVM.functions(mod), bb in LLVM.blocks(fn), inst in LLVM.instructions(bb)
            op = LLVM.opcode(inst)
            if op == LLVM.API.LLVMFMul || op == LLVM.API.LLVMMul
                r["estimated_dsps"] += 1
            elseif op == LLVM.API.LLVMAdd || op == LLVM.API.LLVMSub
                r["estimated_luts"] += 10
            elseif op == LLVM.API.LLVMLoad || op == LLVM.API.LLVMStore
                r["estimated_brams"] += 1
            end
            r["estimated_ffs"] += 1
        end
        r
    end
end

# ============================================================================
# Annotation macros (record hints; Julia semantics unchanged)
# ============================================================================

"""
    @fpga_kernel function f(...) ... end

Define `f` and register it as an FPGA kernel (`is_registered_kernel(:f)`).
Kernels should be type-stable, allocation-free, exception-free and non-recursive;
check with [`validate_kernel`](@ref).
"""
macro fpga_kernel(expr)
    Meta.isexpr(expr, (:function, :(=))) || error("@fpga_kernel expects a function definition")
    sig = expr.args[1]
    Meta.isexpr(sig, :where) && (sig = sig.args[1])
    Meta.isexpr(sig, :(::)) && (sig = sig.args[1])
    Meta.isexpr(sig, :call) || error("could not extract the function name in @fpga_kernel")
    name = sig.args[1]
    quote
        $(register_kernel!)($(QuoteNode(name)))
        $(esc(expr))
    end
end

"""
    @fpga_pipeline [II=n] loop

Record a pipelining hint (target initiation interval, default 1) for `loop`, keyed by
the loop expression's hash, then run the loop unchanged.
"""
macro fpga_pipeline(args...)
    isempty(args) && error("@fpga_pipeline requires a loop expression")
    ii = 1
    for a in args[1:end-1]
        Meta.isexpr(a, :(=)) && a.args[1] == :II && a.args[2] isa Integer ||
            error("@fpga_pipeline: unknown parameter $a, expected II=n")
        ii = a.args[2]
    end
    loop = args[end]
    Meta.isexpr(loop, (:for, :while)) || error("@fpga_pipeline expects a for or while loop")
    quote
        $(register_pipeline_hint!)($(hash(loop)), $ii)
        $(esc(loop))
    end
end

"""
    @fpga_unroll [factor=n] [full=true] loop

Record an unroll hint for `loop` (for HLS back ends), then run the loop unchanged.
For HWGraph generation use `HWExplore.@unroll`, which rewrites the loop.
"""
macro fpga_unroll(args...)
    isempty(args) && error("@fpga_unroll requires a loop expression")
    factor, full = 0, false
    for a in args[1:end-1]
        Meta.isexpr(a, :(=)) || error("@fpga_unroll: expected parameter=value, got $a")
        k, v = a.args
        if k == :factor && v isa Integer
            factor = v
        elseif k == :full && v isa Bool
            full = v
        else
            error("@fpga_unroll: bad parameter $a, expected factor=n or full=true|false")
        end
    end
    loop = args[end]
    Meta.isexpr(loop, (:for, :while)) || error("@fpga_unroll expects a for or while loop")
    quote
        $(register_unroll_hint!)($(hash(loop)), $factor, $full)
        $(esc(loop))
    end
end

end # module FPGACompiler
