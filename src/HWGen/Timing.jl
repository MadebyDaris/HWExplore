# Timing.jl: combinational delay estimates for operation chaining.
#
# The schedulers in Scheduler.jl normally charge every operation a whole clock cycle
# (`start >= finish(input) + 1`). Given a target clock period they can instead chain
# operations inside a cycle while the summed delay fits; this file supplies the delays.
#
# The default table was measured with the DSE synthesis flow (Yosys + ABC with
# `DotGen.ABC_SCRIPT_SIZED`, IHP SG13G2 typical corner): one 32-bit operator per module,
# critical-path delay as reported by ABC. `DSE.calibrate_delays!` re-measures it for
# another PDK or script. Chaining estimates are pessimistic: delays add up, while
# synthesis optimizes across operator boundaries (overlapping carry chains, narrowing a
# 32-bit add to the bits that are actually used).

export OP_DELAY_PS, node_delay_ps

"Estimated combinational delay (ps) of one 32-bit operator; see the top of Timing.jl."
const OP_DELAY_PS = Dict{Opcode,Int}(
    OP_ADD => 1320, OP_SUB => 1185, OP_MUL => 2853, OP_MOD => 32386,
    OP_AND => 60, OP_OR => 60, OP_XOR => 78, OP_MUX => 59,
    OP_EQ => 399, OP_NEQ => 399,
    OP_LT => 747, OP_LE => 747, OP_GT => 747, OP_GE => 747,
    OP_LTU => 747, OP_LEU => 747, OP_GTU => 747, OP_GEU => 747,
    OP_SHL => 529, OP_SHR => 529, OP_SAR => 473,
)

"""
    node_delay_ps(graph, node) -> Int

Estimated combinational delay of `node`. Operations that reduce to wiring when an operand
is constant cost nothing: shifts by a constant amount, and AND/OR with a constant mask
(XOR with a constant is a row of inverters). Unknown opcodes get the adder's delay.
"""
function node_delay_ps(graph, node)::Int
    node.op in (OP_ARG, OP_CONST, OP_RET) && return 0
    isconst(i) = i <= length(node.inputs) && graph.nodes[node.inputs[i]].op == OP_CONST
    if node.op in (OP_SHL, OP_SHR, OP_SAR)
        isconst(2) && return 0
    elseif node.op in (OP_AND, OP_OR)
        (isconst(1) || isconst(2)) && return 0
    elseif node.op == OP_XOR
        (isconst(1) || isconst(2)) && return 20
    end
    return get(OP_DELAY_PS, node.op, OP_DELAY_PS[OP_ADD])
end
