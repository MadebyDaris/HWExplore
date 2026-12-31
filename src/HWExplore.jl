module HWExplore

using MacroTools
using LLVM
using GPUCompiler
using IRTools

# Public API
# Core macros
export @nexus_accelerate, @synthesize
# (@unroll, @tree_reduce, @hwkernel, hw_compile: exported from Core/HWMacros.jl)

# Optimization passes
export apply_unroll_pass

# Loop annotation macro
export @nexus_unroll

# Hint registry helpers (useful for tests / downstream tooling)
export register_unroll_hint!, get_unroll_hint, clear_unroll_hints!

# DFG types
export Opcode, OP_ARG, OP_CONST, OP_ADD, OP_SUB, OP_MUL, OP_RET
export OP_SHR, OP_SAR, OP_SHL, OP_AND, OP_OR, OP_XOR, OP_MOD, OP_MUX, OP_REG
export OP_PRIMITIVE, OP_EQ, OP_NEQ, OP_LT, OP_LE, OP_GT, OP_GE, OP_LTU, OP_LEU, OP_GTU, OP_GEU
export DFGNode, HWGraph, OP_LATENCY

# IR Extraction & Translation (Phase 2 & 3)
export extract_ir, extract_and_translate, translate_ir_to_dfg
export FSMState, FSMGraph

# HW Generation
export schedule_asap!, topological_sort, finish_cycle
export schedule_list!, ResourceBudget
export FSMAnalysis, analyse_fsm
export emit_verilog, emit_fsm_verilog
export emit_dispatcher, DatapathEntry
export PrimitiveSpec, PRIMITIVES, register_primitive!

# Block dot-product engine generator (number formats → bit-exact model → RTL → verify/synth).
# Kept as a submodule to avoid name clashes: `using HWExplore.DotGen`.
export DotGen
# Design-space exploration of HWGraph kernels: `using HWExplore.DSE`.
export DSE
# GPUCompiler-based compilation (typed Julia IR with overlays, LLVM IR for HLS):
# `using HWExplore.FPGACompiler`.
export FPGACompiler

# Internals

# Core components
include("Core/Macros.jl")
include("Core/DFG_Builder.jl")
using .DFG_Builder

# Compiler components


# Frontend components
include("Frontend/IRTranslator.jl")
include("Frontend/IRFrontend.jl")

# Hardware Generation
include("HWGen/PrimitiveLibrary.jl")
include("HWGen/Timing.jl")
include("HWGen/Scheduler.jl")
include("HWGen/ResourceAllocator.jl")
include("HWGen/FSMAnalysis.jl")
include("HWGen/VerilogEmitter.jl")
include("HWGen/ResourceSharing.jl")
include("HWGen/DispatcherEmitter.jl")
include("DotGen/DotGen.jl")
include("DSE/DSE.jl")
include("Frontend/FPGA_Compiler.jl")
using .FPGACompiler: register_unroll_hint!, get_unroll_hint, clear_unroll_hints!

# Hardware-description macros (need the Opcode enum and emitters above)
include("Core/HWMacros.jl")

end # module HWExplore