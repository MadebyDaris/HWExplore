# tests/test_dse.jl
#
# HWExplore.DSE: design-space enumeration and deduplication, golden vectors, the generated
# testbench, Pareto ranking, and (when yosys, verilator and the SG13G2 liberty are
# available) a full explore() run on a small kernel, and the formal check of retimed netlists
# (ABC dprove), including netlists with a bug planted in them.
# Run with: julia --project=. tests/test_dse.jl

using Test
using HWExplore
using HWExplore.DSE
using HWExplore.DSE: canonical, Objective, PointResult
using HWExplore: chain_arrivals

mac2(a::Int32, b::Int32, c::Int32, d::Int32) = a * b + c * d
dot4(a0::Int32, a1::Int32, a2::Int32, a3::Int32, b0::Int32, b1::Int32, b2::Int32, b3::Int32) =
    (a0 * b0 + a1 * b1) + (a2 * b2 + a3 * b3)
const ARGS4 = NTuple{4,Int32}
function sat_add4_t(a::Int32, b::Int32)
    s0 = ((a << 24) >> 24) + ((b << 24) >> 24)
    s1 = ((a << 16) >> 24) + ((b << 16) >> 24)
    c0 = s0 > Int32(127) ? Int32(127) : s0 < Int32(-128) ? Int32(-128) : s0
    c1 = s1 > Int32(127) ? Int32(127) : s1 < Int32(-128) ? Int32(-128) : s1
    (c0 & Int32(0xff)) | ((c1 & Int32(0xff)) << 8)
end

@testset "DSE" begin
    graph, _ = extract_and_translate(dot4, NTuple{8,Int32}; name="dot4")

    @testset "knobs and design space" begin
        @test op_counts(graph)[OP_MUL] == 4
        @test op_counts(graph)[OP_ADD] == 3
        @test [k.name for k in default_knobs(graph)] == [:datapath, :schedule, :clock_ps, :share_mul]  # cheap ops not shared
        ks = default_knobs(graph; share=(OP_MUL, OP_ADD), clock=false)
        @test [k.name for k in ks] == [:datapath, :schedule, :share_add, :share_mul]

        pts = design_space(graph, ks)
        ids = [p.id for p in pts]
        @test allunique(ids)
        # pipelined × {asap, alap} + shared × add{1,2,3} × mul{1,2,3,4} (add3/mul4 = no sharing)
        @test length(pts) == 2 + 3 * 4
        @test "pipelined_asap" in ids && "pipelined_alap" in ids && "shared_full" in ids
        @test "shared_add1_mul2" in ids

        p = pts[findfirst(==("shared_mul2"), ids)]
        @test p.impl.share == Dict(OP_MUL => 2)       # add3 = one adder per node, dropped
        @test p.knobs.schedule === missing              # schedule doesn't apply to shared
        @test p.knobs.share_mul == 2
        q = pts[findfirst(==("pipelined_alap"), ids)]
        @test q.knobs.share_mul === missing && q.knobs.schedule == :alap

        # a budget at or above the node count builds the same hardware as no budget
        c = op_counts(graph)
        @test canonical(Impl(datapath=:shared, share=Dict(OP_MUL => 4)), c) ==
              canonical(Impl(datapath=:shared), c)

        # custom space: one knob, restricted values
        pts2 = design_space(graph, [share_knob(OP_MUL; values=[1, 2])])
        @test [p.id for p in pts2] == ["pipelined_asap"]  # datapath stays pipelined: share ignored
        pts3 = design_space(graph, [datapath_knob((:shared,)), share_knob(OP_MUL; values=[1, 2])])
        @test [p.id for p in pts3] == ["shared_mul1", "shared_mul2"]
        @test_throws ErrorException share_knob(OP_MUX)

        # retime: pipelined only (the shared datapath's hold registers have enables)
        pts4 = design_space(graph, [datapath_knob(), retime_knob()])
        @test [p.id for p in pts4] == ["pipelined_asap", "shared_full", "pipelined_asap_rt"]
        @test pts4[3].impl.retime && !pts4[2].impl.retime
        @test pts4[2].knobs.retime === missing && pts4[3].knobs.retime == true
    end

    @testset "retimable emitter" begin
        g = deepcopy(graph); schedule_asap!(g)
        dir = mktempdir()
        emit_verilog(g, joinpath(dir, "a.sv"))
        emit_verilog(g, joinpath(dir, "b.sv"); retimable=true)
        a, b = read(joinpath(dir, "a.sv"), String), read(joinpath(dir, "b.sv"), String)
        @test count("if (!stall_i)", a) == 2               # datapath + done shift register
        @test count("if (!stall_i)", b) == 2               # output register + done shift register
        @test occursin("always_ff @(posedge clk_i) begin", b)
        @test_throws ErrorException emit_verilog(deepcopy(graph), joinpath(dir, "c.sv");
                                                 share=Dict(OP_MUL => 1), retimable=true)
    end

    @testset "operation chaining (clock_ps)" begin
        lat(clk; alap=false) = (g = deepcopy(graph); alap ? schedule_alap!(g; clock_ps=clk) :
                                schedule_asap!(g; clock_ps=clk); check_schedule(g); g)
        @test lat(0).latency == 5 && lat(0).clock_ps == 0          # default rules unchanged
        @test lat(10^6).latency == 1                               # everything in one cycle
        g = lat(3000)                                              # mul | add, add chained
        @test g.latency == 2
        @test maximum(values(chain_arrivals(g))) <= 3000
        @test all(n.latency == 1 for n in values(g.nodes) if n.op in (OP_ADD, OP_MUL))
        @test lat(1000).latency == 7                               # mul = 3 cycles, add = 2
        for clk in (1000, 1500, 3000, 10^6)
            @test lat(clk; alap=true).latency == lat(clk).latency
        end
        # a schedule that only fits a slower clock is rejected
        g = lat(3000); g.clock_ps = 1500
        @test_throws ErrorException check_schedule(g)
        # shared datapath, chained: the list scheduler respects the budget and the clock
        g = deepcopy(graph); g.clock_ps = 3000
        emit_verilog(g, joinpath(mktempdir(), "s.sv"); share=Dict(OP_MUL => 1))
        @test check_schedule(g) && g.clock_ps == 3000 && g.latency == 5   # 4 muls + adds chained
        # knob: 0 plus one period per distinct latency, from the critical path
        clocks = clock_knob().values(graph)
        @test clocks[1] == 0 && length(clocks) >= 3 && allunique(clocks)
        pts = design_space(graph, [clock_knob([0, 3000])])
        @test [p.id for p in pts] == ["pipelined_asap", "pipelined_asap_clk3000"]
    end

    @testset "realize leaves the graph alone" begin
        before = Dict(id => n.scheduled_cycle for (id, n) in graph.nodes)
        dir = mktempdir()
        for p in design_space(graph)
            path, g = realize(graph, p, dir)
            @test isfile(path)
            @test occursin("module dot4_$(p.id)", read(path, String))
            @test check_schedule(g)
        end
        @test Dict(id => n.scheduled_cycle for (id, n) in graph.nodes) == before
    end

    @testset "golden vectors" begin
        v = golden_vectors(mac2, ARGS4; n=50, seed=3)
        @test length(v) == 50
        @test all(length(r) == 4 for r in v.inputs)
        for (r, e) in zip(v.inputs, v.expected)
            a, b, c, d = (reinterpret(Int32, x) for x in r)
            @test e == reinterpret(UInt32, a * b + c * d)
        end
        @test v.inputs[1] == zeros(UInt32, 4)                       # all-zero edge row
        @test UInt32(0x80000000) in reduce(vcat, v.inputs)          # typemin(Int32) appears
        @test golden_vectors(mac2, ARGS4; n=50, seed=3).inputs == v.inputs   # deterministic
        @test_throws ErrorException golden_vectors((x, y) -> x + y, Tuple{Int64,Int64})

        tb = emit_testbench("m", v, joinpath(mktempdir(), "tb.cpp"))
        src = read(tb, String)
        @test occursin("static const int NV = 50;", src)
        @test occursin("dut->rs4_i = IN[i][3];", src)
        @test !occursin("rs5_i", src)
    end

    @testset "pareto and objectives" begin
        mk(id, area, lat; err="", same="") = PointResult(
            DesignPoint(id, Impl(), NamedTuple()), id, "",
            Dict(:area_um2 => area, :latency => lat), true, Int(lat), err, same)
        rs = [mk("a", 10, 5), mk("b", 5, 9), mk("c", 12, 6), mk("d", 1, 1; err="boom"), mk("e", 10, 5; same="a")]
        @test Set(r.point.id for r in pareto(rs, [:area_um2, :latency])) == Set(["a", "b"])
        # maximize something instead: area up, latency down
        @test Set(r.point.id for r in pareto(rs, [Objective(:area, r -> r.metrics[:area_um2], :max), :latency])) ==
              Set(["a", "c"])
    end

    @testset "references and constants" begin
        r = primitive_reference(:simd_mac; reset_each=true)
        @test r.top == "hwx_simd_mac" && isfile(r.rtl[1]) && r.reset_each && r.latency == 3
        @test_throws ErrorException primitive_reference(:no_such_primitive)
        @test_throws ErrorException primitive_reference(:montgomery_multiplier)   # variable latency
        tb = read(emit_testbench("m", golden_vectors(mac2, ARGS4; n=8), joinpath(mktempdir(), "tb.cpp"); reset_each=true), String)
        @test occursin("dut->rst_ni = 0; tick(dut); dut->rst_ni = 1;", tb)
        # negative constants: two's complement, not the illegal 32'd-128
        @test HWExplore.sv_const(-128, 32) == "32'hffffff80"
        @test HWExplore.sv_const(5, 32) == "32'd5"
        @test HWExplore.sv_const(true, 32) == "32'd1"
    end

    @testset "frontend: shifts, compares, branch merges" begin
        ops(f, T) = (g = first(extract_and_translate(f, T)); [n.op for n in values(g.nodes)])
        sar(a::Int32, b::Int32) = (a >> 3) + b
        shr_u(a::UInt32, b::UInt32) = (a >> 3) + b
        lshr(a::Int32, b::Int32) = (a >>> 5) ⊻ b
        min_u(a::UInt32, b::UInt32) = a < b ? a : b
        min_s(a::Int32, b::Int32) = ifelse(a < b, a, b)
        nested(s::Int32, t::Int32) = s > Int32(127) ? Int32(127) : (s < Int32(-128) ? Int32(-128) : s)
        function if_phi(s::Int32, t::Int32)
            x = s + t
            if x > Int32(5)
                y = x * t
            else
                y = x - Int32(1)
            end
            y + Int32(2)
        end
        @test OP_SAR in ops(sar, NTuple{2,Int32}) && !(OP_SHR in ops(sar, NTuple{2,Int32}))
        @test OP_SHR in ops(shr_u, NTuple{2,UInt32}) && !(OP_SAR in ops(shr_u, NTuple{2,UInt32}))
        @test OP_SHR in ops(lshr, NTuple{2,Int32}) && OP_XOR in ops(lshr, NTuple{2,Int32})
        @test OP_LTU in ops(min_u, NTuple{2,UInt32})
        add3(a::Int32, b::Int32) = a + b + a * b * b             # +(x, y, z) and *(x, y, z) calls
        g3, _ = extract_and_translate(add3, NTuple{2,Int32})
        @test all(length(n.inputs) == 2 for n in values(g3.nodes) if n.op in (OP_ADD, OP_MUL))
        @test count(n -> n.op == OP_ADD, values(g3.nodes)) == 2 && count(n -> n.op == OP_MUL, values(g3.nodes)) == 2
        @test OP_MUX in ops(min_s, NTuple{2,Int32}) && !(OP_PRIMITIVE in ops(min_s, NTuple{2,Int32}))
        g, _ = extract_and_translate(nested, NTuple{2,Int32})
        @test length(g.graph_outputs) == 1                       # two returns merged into one
        for n in values(g.nodes)                                  # every mux selects on a comparison
            n.op == OP_MUX && @test g.nodes[n.inputs[1]].op in (OP_GT, OP_LT, OP_XOR, OP_AND)
        end
        if Sys.which("verilator") !== nothing
            for (f, T) in ((sar, NTuple{2,Int32}), (shr_u, NTuple{2,UInt32}), (min_u, NTuple{2,UInt32}),
                           (min_s, NTuple{2,Int32}), (nested, NTuple{2,Int32}), (if_phi, NTuple{2,Int32}),
                           (add3, NTuple{2,Int32}))
                r = explore(f, T; knobs=Knob[], synth=false, outdir=mktempdir(), nvectors=80, verbose=false).results[1]
                @test r.correct === true
            end
        end
    end

    lib_ok = try
        DotGen.find_liberty("sg13g2"); true
    catch
        false
    end
    if Sys.which("yosys") !== nothing && Sys.which("verilator") !== nothing && lib_ok
        @testset "explore end to end (mac2)" begin
            out = mktempdir()
            ex = explore(mac2, ARGS4; name="mac2", outdir=out, nvectors=60, verbose=false,
                         knobs=g -> default_knobs(g; clock=false))
            @test length(ex.results) == 2 + 2      # pipelined asap/alap, shared mul1 / full (add: 1 node)
            for r in ex.results
                @test isempty(r.error)
                @test r.correct === true
                @test r.sim_cycles == r.metrics[:latency]
                @test r.metrics[:area_um2] > 0 && r.metrics[:delay_ps] > 0
            end
            byid = Dict(r.point.id => r for r in ex.results)
            @test byid["shared_mul1"].metrics[:area_um2] < byid["shared_full"].metrics[:area_um2]
            @test byid["shared_mul1"].metrics[:latency] > byid["shared_full"].metrics[:latency]
            @test !isempty(ex.front)
            csv = read(joinpath(out, "results.csv"), String)
            @test startswith(csv, "kernel,id,kind,module,datapath,schedule,share_mul,latency,area_um2")
            @test count(==('\n'), csv) == 1 + length(ex.results)

            # second run: every synthesis comes from the cache, same numbers
            ex2 = explore(mac2, ARGS4; name="mac2", outdir=out, verify=false, verbose=false,
                          knobs=g -> default_knobs(g; clock=false))
            @test [r.metrics[:area_um2] for r in ex2.results] == [r.metrics[:area_um2] for r in ex.results]
        end
        @testset "chaining verified in Verilator (mac2, sat_add4)" begin
            for (f, T) in ((mac2, ARGS4), (sat_add4_t, NTuple{2,Int32}))
                ex = explore(f, T; name=string(f), outdir=mktempdir(), nvectors=60, verbose=false,
                             knobs=[datapath_knob(), clock_knob()])
                @test length(ex.results) >= 4
                @test all(r -> isempty(r.error) && r.correct === true, ex.results)
                @test all(r -> r.sim_cycles == r.metrics[:latency], ex.results)
            end
        end
        @testset "retiming (mac2)" begin
            # the testbench's stall pass checks the free-running datapath; retiming splits the
            # one-cycle-of-logic multiply across its two cycles
            ex = explore(mac2, ARGS4; name="mac2", outdir=mktempdir(), nvectors=60, verbose=false,
                         knobs=[retime_knob()])
            byid = Dict(r.point.id => r for r in ex.results)
            @test sort!(collect(keys(byid))) == ["pipelined_asap", "pipelined_asap_rt"]
            @test all(r -> isempty(r.error) && r.correct === true, ex.results)
            @test byid["pipelined_asap_rt"].metrics[:latency] == byid["pipelined_asap"].metrics[:latency]
            @test byid["pipelined_asap_rt"].metrics[:delay_ps] < 0.8 * byid["pipelined_asap"].metrics[:delay_ps]
            # the retimed netlist is proved equivalent to its RTL (default equiv=:retimed)
            @test byid["pipelined_asap_rt"].equiv == :proved
            @test byid["pipelined_asap"].equiv == :skipped
        end
        @testset "netlist equivalence (ABC dprove)" begin
            dir = mktempdir()
            g, _ = extract_and_translate(mac2, ARGS4; name="mac2")
            p = only(filter(q -> q.impl.retime, design_space(g, [retime_knob()])))
            rtl, sg = realize(g, p, dir)
            top = sg.name
            s = DotGen.synth_rtl(rtl, top; dir=joinpath(dir, "synth"), abc_script=DotGen.ABC_SCRIPT_SIZED, retime=true)
            @test isfile(s.netlist)
            chk(net) = DotGen.equiv_check(rtl, top, net; dir=mktempdir(), depth=sg.latency + 4, timeout=200).status
            @test chk(s.netlist) == :proved
            net = read(s.netlist, String)
            mutant(src) = (f = joinpath(mktempdir(), "mutant.v"); write(f, src); f)
            # one gate changed (nand2 -> nor2: same pins)
            @test chk(mutant(replace(net, "sg13g2_nand2_1 " => "sg13g2_nor2_1 "; count=1))) == :failed
            # one free-running data flop bypassed: a value arrives a cycle early
            m = match(r"  sg13g2_dfrbpq_1 \S+ \(\n\s*\.CLK\(clk_i\),\n\s*\.D\(([^)]+)\),\n\s*\.Q\(([^)]+)\),\n\s*\.RESET_B\(1'h1\)\n\s*\);", net)
            @test m !== nothing
            @test chk(mutant(replace(net, m.match => "  assign $(m[2]) = $(m[1]);"))) == :failed
            # the same flop stuck at its own value
            @test chk(mutant(replace(net, m.match => replace(m.match, ".D($(m[1]))" => ".D($(m[2]))")))) == :failed
            # the check itself can't run: an error, not a verdict
            @test DotGen.equiv_check(rtl, "no_such_module", s.netlist; dir=mktempdir()).status == :error
        end
        @testset "hand-written reference (barrett vs x % 12289)" begin
            m12289(x::UInt32) = x % UInt32(12289)
            ex = explore(m12289, Tuple{UInt32}; name="m12289", outdir=mktempdir(), nvectors=60, verbose=false,
                         references=[primitive_reference(:barrett_reduction)])
            @test length(ex.references) == 1
            ref = ex.references[1]
            @test isempty(ref.error) && ref.correct === true
            @test ref.metrics[:latency] == 3 == ref.metrics[:declared_latency]
            @test ref.metrics[:area_um2] > 0
            @test isempty(ex.front ∩ ex.references)
            c = compare(ex, ref)
            @test c.dominated_by isa Vector{String} && c.dominates isa Vector{String}
        end
    else
        @info "yosys, verilator or the SG13G2 liberty missing; skipping the end-to-end DSE test"
    end
end
