# API Reference

Every exported (and a few key internal) docstring in `HWExplore`, generated from the source. If something you'd expect is missing here, it doesn't have a docstring yet check the corresponding `.jl` file directly, if you download the repo locally you can try building the docs locally since it is a standard Julia package, or see the [Guide to Using HWExplore](@ref) and [Guide to High-Level Synthesis (HLS)](@ref) for the narrative version.

```@autodocs
Modules = [HWExplore, HWExplore.DFG_Builder]
Order = [:module, :type, :macro, :function, :constant]
```

## FPGACompiler

`HWExplore.FPGACompiler` compiles a Julia kernel through
[GPUCompiler.jl](https://github.com/JuliaGPU/GPUCompiler.jl) for an FPGA target
(`FPGATarget`, `FPGACompilerParams`). One compiler job yields both:

- **typed, optimized Julia IR** (`fpga_code_typed`, `fpga_code_ircode`): inference runs with
  the FPGA overlay method table, so user and package code is inlined, constants are
  propagated, and methods defined with `@fpga_overlay` replace the ones they shadow;
- **LLVM IR** for vendor HLS tools (`fpga_code_llvm`, `fpga_code_native`, the do-block
  `fpga_compile(f, types) do mod ... end`), with vectorization off and debug info stripped.

`validate_kernel(f, types)` checks the optimized typed IR for what hardware cannot do
(non-concrete types, dynamic dispatch, allocation and `ccall`s, array resizing, exception
paths, `try`/`catch`, recursion). The HWGraph generator does not use this module yet; it
still goes through IRTools (`extract_and_translate`).

```julia
using HWExplore.FPGACompiler

sat8(a::Int8, b::Int8) = clamp(Int16(a) + Int16(b), Int16(-128), Int16(127)) % Int8
validate_kernel(sat8, Tuple{Int8,Int8})      # String[]: nothing to report
fpga_code_llvm(sat8, Tuple{Int8,Int8})       # contains @llvm.sadd.sat.i8

scale(x::Int32) = x * Int32(3)
@fpga_overlay scale(x::Int32) = (x << 1) + x # used only by fpga_* compilation
fpga_code_typed(x -> scale(x) + Int32(1), Tuple{Int32})
```

```@autodocs
Modules = [HWExplore.FPGACompiler]
Order = [:module, :type, :macro, :function, :constant]
```
