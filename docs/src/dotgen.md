# Dot-Product Engine Generator (DotGen)

`DotGen` generates **block dot-product engines** for low-precision number formats
(OCP MX, plain minifloats, small integers, ternary), together with a bit-exact
reference model and a self-checking testbench, from a single command:

```bash
bin/hwx dot --a mxfp4 --b mxfp8 --block 32 --acc fp32 --pdk sg13g2 --verify --synth
```

```text
design      hwx_dot_mxfp4_mxfp8e4m3_k32_fp32
operation   result = round(2^(Xa-127)·2^(Xb-127)·Σ_{i<32} a_i·b_i) → fp32
elements    a: fp4 (4b + E8M0 scale)   b: fp8e4m3 (8b + E8M0 scale)
per lane    2×4 significand multiplier
alignment   exact (Kulisch): every product on one fixed-point grid, 22 magnitude bits
reduction   32 terms × 23b (sign extension folded into one constant) in a 28b sum, 3:2 carry-save tree + 1 CPA
output      single normalize + round (rne) to fp32, fast (log-depth leading-one search, one shifter)
pipeline    2 register stage(s), latency 2 cycle(s), 1 result/cycle

[verify] PASS: 9096 vectors, 0 mismatches
[synth] area 144102.9 µm²   cells 16212   flops 110   critical path 5.82 ns (logic only, no wires)
```

`bin/hwx` loads only `src/DotGen` (no LLVM/GPUCompiler), so it starts in about a second.
From Julia, use `using HWExplore.DotGen` (or `include("src/DotGen/DotGen.jl")`).

## Knobs

| option | values | meaning |
|---|---|---|
| `--a`, `--b` | `mxfp4`, `mxfp6e2m3`, `mxfp6e3m2`, `mxfp8` (E4M3), `mxfp8e5m2`, `mxint8`, `fp4`…, `int8`, `int4`, `int2`, `ternary` | element formats; `mx*` adds an E8M0 shared-scale input (`hwx formats` lists all) |
| `--block` | K | lanes per result |
| `--acc` | `fp32`, `bf16`, `fp16`, `int<N>` | output; `int<N>` saturates and is for integer × integer only |
| `--window` | `exact` or W | accumulator width: exact Kulisch, or W bits per aligned term |
| `--round` | `rne`, `rtz` | the single final rounding |
| `--tree` | `csa`, `adder` | compressor tree vs balanced adder tree |
| `--stages` | 0–3 | pipeline registers (output, + after the tree, + after the products) |
| `--norm` | `fast`, `serial` | float back end: fast (default) or the original serial chain ([below](#The-output-stage-and-the-tree-operands)) |
| `--signext` | `const`, `full` | tree operands: sign extension folded into one constant (default), or every term sign-extended |

Mixed precision is just two different formats (`--a int4 --b int8`, `--a mxfp4 --b mxfp8`).

## Verification

- **Reference model** (`dot_ref`): mirrors the hardware algorithm in BigInt arithmetic.
- **Independent oracle** (`dot_oracle`): decodes elements to exact rationals, sums
  exactly, and rounds by binary search over the output code space. It shares no
  arithmetic with the reference model, and the two agree on every test vector.
- **Exhaustive** per-product sweeps where feasible (every FP4×FP4 pair is only 256 cases;
  FP8×FP8 is 65,536), plus structured random blocks: sparse, near-total cancellation,
  same-sign maximum magnitude, NaN/Inf injection, and scales chosen to force
  subnormal and overflowing results.
- **Verilator**: `--verify` builds a self-checking testbench and compares every output
  bit-exactly. Mutation checks confirm that it catches injected bugs (a wrong rounding mode,
  a one-bit error in one lane).

Tests: `julia --project=. tests/test_dotgen.jl`.

## Synthesis

`--synth` runs Yosys + ABC against a liberty file: `--pdk sg13g2` looks in `$HWX_LIBERTY`,
then `$PDK_ROOT/ihp-sg13g2/...`, then `synth/pdk/` (gitignored); `--pdk sky130` uses the
liberty vendored with X-HEEP. This is logic synthesis only: cell area and an ABC
critical-path estimate without wires. Use it to compare design points, not as sign-off numbers.

`examples/dot_sweep.jl` verifies and synthesizes a set of design points and writes
`synth/results/dot_sweep_<pdk>.csv`. SG13G2 results (typical corner, K=32, FP32 output
unless noted, 2 pipeline stages, every point bit-exact in Verilator first), measured with the
original back end (`norm=:serial, signext=:full`); see the next section for what the current
defaults change:

| design | sum bits | area µm² | cells | logic path ns |
|---|---:|---:|---:|---:|
| mxfp4×mxfp4 | 14 | 49,190 | 5,379 | 5.03 |
| mxfp4×mxfp8 (E4M3) | 28 | 140,489 | 15,905 | 8.19 |
| mxfp4×mxfp8, adder tree | 28 | 163,443 | 18,423 | 8.58 |
| mxfp4×mxfp8, window 16 | 22 | 161,130 | 18,100 | 10.68 |
| mxfp6×mxfp6 (E2M3) | 18 | 128,437 | 14,473 | 5.57 |
| mxfp8×mxfp8 (E4M3) | 42 | 235,903 | 26,686 | 10.72 |
| mxfp8×mxfp8, window 16 | 22 | 184,301 | 20,864 | 11.89 |
| mxfp8×mxfp8 (E5M2) | 70 | 258,114 | 28,362 | 14.03 |
| mxint8×mxint8 | 21 | 237,402 | 26,926 | 6.38 |
| ternary×mxfp8 | 24 | 87,244 | 9,484 | 8.24 |
| int4×int8 → int32 | 17 | 116,674 | 13,377 | 4.43 |
| int8×int8 → int32 | 21 | 245,946 | 28,192 | 4.76 |
| ternary×int8 → int32 | 14 | 43,377 | 4,936 | 3.45 |

What this shows so far:

- The **compressor tree beats the adder tree** by 14% area at the same function.
- **Exact accumulation is not automatically the expensive option.** For FP4×FP8 the Kulisch
  sum is only 28 bits, and a 16-bit window is *larger*, because it adds a block-max tree and
  variable right shifters. The window only pays off once the exact width grows: for FP8×FP8
  (42 bits) it saves 22%.
- **Ternary weights** cost 5.7× less area than INT8×INT8, and 2.7× less than FP4×FP8.
- MXFP4×MXFP4 is 4.8× smaller than MXFP8×MXFP8. Accuracy decides whether that trade is worth it.

## The output stage and the tree operands

Two generator knobs change how the engine computes, not what it computes. Both settings of
each knob are bit-exact against the reference model.

**`norm`: the float back end.** The sum `S` (Ws bits, two's complement) has to become
`round(|S|·2^e_lsb)`. The original back end (`norm=:serial`) is a serial chain: negate `S`
(a Ws-bit carry chain), count leading zeros with a priority loop, shift left by that count,
then shift right again for subnormal results and build sticky by masking the bits shifted out.
On MXFP8×MXFP8 with two pipeline stages this stage was the critical path (10.7 ns).
`norm=:fast` (the default) does the following instead:

- **No serial negate.** The leading-one search runs on the one's complement
  `m1 = S ⊻ sgn = |S| − sgn` (one XOR level). `|S| = m1 + sgn` is formed by an incrementer *in
  parallel*. msb(|S|) is either msb(m1) or msb(m1)+1 (the second only when |S| is a power of
  two), so the shifter keeps one extra bit on top and a 1-bit mux corrects the estimate.
- **Log-depth leading-one detector** (a tree of (valid, position) pairs) instead of a priority loop.
- **Subnormals without a second shifter.** With mag bit k weighing 2^(e_lsb+k), the bit of
  weight 2^(1−bias) is `rsub = 1 − bias − e_lsb`. The bit that must land on the implicit-one
  position is `r = max(msb(|S|), rsub)`. A sentinel one ORed in at `rsub` makes the same tree
  compute this maximum. Then ONE right shift of `{|S|, 0…0}` by `r` delivers exactly the
  significand and the guard bit, so the shifter output is MB+3 bits, not Ws.
- **Sticky without a shifted copy.** Sticky is "a one below the guard bit", i.e.
  `tz(S) < r − MB − 1`. Here tz is a trailing-zero count of `S` itself (S and −S have the
  same trailing zeros), computed in parallel.
- **Narrow exponent logic.** `rsub`, the overflow threshold and `bias + e_lsb` come from the
  scales and the window maximum. They are computed beside the tree, in a width derived from
  their static range (10 bits instead of 16 for MX FP32). On the critical path the exponent
  is an EB-bit add `r + ebase`.

**`signext`: tree operands.** A negative term enters the tree one's-complemented, and its
top `Ws−Mw` bits are all copies of the lane's sign. `signext=:const` (the default) uses

    ~zext(p) = (p ⊻ neg·1…1) − neg·2^Mw = {¬neg, p ⊻ neg·1…1} − 2^Mw   (mod 2^Ws)

so every lane is an (Mw+1)-bit word, and the K copies of −2^Mw are one constant. That
constant shares the existing `+popcount(neg)` operand, so no operand is added. Integer-multiplier
lanes do the same with the signed product (`{¬p[B−1], p[B−2:0]} − 2^(B−1)`).

**Results** (SG13G2, K=32, FP32 out, same ABC script as the table above; raw data in
`synth/results/dotgen_norm_signext.csv`):

| design | stages | old area µm² | old ns | new area µm² | new ns | Δ area | Δ delay |
|---|---:|---:|---:|---:|---:|---:|---:|
| mxfp4×mxfp8 | 1 | 144,887 | 13.84 | 145,067 | 12.35 | +0.1% | −10.8% |
| mxfp4×mxfp8 | 2 | 140,489 | 8.19 | 144,103 | 5.82 | +2.6% | −29.0% |
| mxfp4×mxfp8 | 3 | 142,665 | 8.21 | 164,263 | 5.47 | +15.1% | −33.3% |
| mxfp8×mxfp8 | 1 | 277,786 | 18.50 | 267,227 | 15.70 | −3.8% | −15.1% |
| mxfp8×mxfp8 | 2 | 235,903 | 10.72 | 258,385 | 7.43 | +9.5% | −30.7% |
| mxfp8×mxfp8 | 3 | 231,783 | 9.72 | 260,919 | 6.06 | +12.6% | −37.7% |
| e5m2×e5m2 | 1 | 390,875 | 24.53 | 365,846 | 19.06 | −6.4% | −22.3% |
| e5m2×e5m2 | 2 | 258,114 | 14.03 | 362,804 | 8.87 | +40.6% | −36.7% |
| int8×int8 → fp32 | 1 | 249,048 | 7.24 | 239,405 | 8.77 | −3.9% | +21.1% |
| int8×int8 → fp32 | 2 | 242,038 | 4.89 | 243,574 | 4.62 | +0.6% | −5.5% |
| int8×int8 → int32 | 2 | 245,946 | 4.76 | 248,328 | 4.84 | +1.0% | +1.5% |

The area growth at 2–3 stages is mostly ABC's doing, not extra logic. The default script maps
for minimum delay and only recovers area off the critical path. Once the back end is fast,
the large front end (multipliers, aligners, tree) is near-critical and gets mapped for speed.
Mapped against the same delay target (`map -D <old delay>`, both designs), area is
unchanged and the new engine is still faster:

| design (2 stages) | old area | old ns | new area | new ns |
|---|---:|---:|---:|---:|
| mxfp4×mxfp8 | 103,670 | 8.20 | 105,551 (+1.8%) | 6.52 |
| mxfp8×mxfp8 | 173,076 | 11.96 | 174,551 (+0.9%) | 7.87 |
| e5m2×e5m2 | 248,654 | 16.04 | 249,453 (+0.3%) | 8.60 |
| int8×int8 → fp32 | 209,099 | 4.81 | 204,044 (−2.4%) | 4.70 |

The output stage synthesized on its own (stage-2 registers → normalize/round → output
register) drops from 7.75 to 5.86 ns (mxfp4×mxfp8), 9.63 to 7.65 ns (mxfp8×mxfp8), 14.37 to
9.31 ns (e5m2×e5m2) and 3.31 to 2.73 ns (int8 → fp32). It costs +0.8 to 3.4k µm², including
the extra flops of the registered exponent bookkeeping (sentinel, thresholds).

What this shows:

- The back end was the limiter. Fixing it cuts the 2-stage delay by about 30% for every MX
  float pair. With 3 stages MXFP8×MXFP8 reaches 6.1 ns, down from 9.7.
- The fast back end is a pipelining feature. With everything in one stage (`stages=1`), the
  path is dominated by multiplier + tree + adder, and the gain is 11–22% for the float pairs.
  For int8 → fp32 it is a 21% loss: without MX scales there are no subnormals, so the old
  chain's second shifter and mask were constant-folded away, and the old priority LZC on 21
  bits is already short. Use `norm=:serial` there if one stage is the target.
- **`signext=:const` saves little after synthesis:** 1–4% area against `signext=:full`
  with the same back end (`fast_only` rows in the CSV). The sign columns of different terms are
  identical functions of the same inputs, and Yosys/ABC already merge most of them
  (opt_merge, structural hashing). With 3 stages the term registers merge too. The constant
  form makes that saving explicit in the RTL instead of leaving it to the tools. Before
  synthesis it shrinks the tree input from 33·Ws bits to 32·(Mw+1)+Ws bits (−17% for
  mxfp4×mxfp8, −12% for mxfp8×mxfp8). For int8×int8 it goes from 32·Ws to 32·16+Ws bits (−21%).
- Delay differences of ±10% between nearby points are within ABC's run-to-run variation
  (`dch` and `map` are heuristic). The ~30% gains above hold at every stage count and for
  every float pair.

## Worked example: the Pareto frontier of one operation

`examples/pareto_mxfp8_dot.jl` explores a single operation, the **MXFP8 (E4M3) × MXFP8 dot product,
K = 32, FP32 out**. It varies the alignment window W ∈ {8, 10, …, 24, 28, exact} and the tree
style, and measures three objectives, all minimized:

- **area**: SG13G2 cell area (Yosys + ABC);
- **delay**: ABC's logic-only critical path;
- **error**: mean `|hw − exact| / Σ|aᵢbᵢ|` on 2,000 blocks of realistic data. The data is N(0,1)
  activations with 2% ×30 outlier channels and N(0,1) weights, quantized to MXFP8 as in
  OCP MX §6.3. "Exact" is the exact dot product of the *quantized* values, so the metric
  measures only what the hardware adds on top of quantization.

![MXFP8 dot-product design space](../../synth/results/pareto_mxfp8_dot.png)

**How the front is found.** Design A *dominates* B when A is no worse on every objective and
strictly better on at least one; the Pareto front is the set of designs nobody dominates
(`pareto_front`, `dominators`). Every design off the front has a named replacement that is
at least as good on all axes. The script prints that replacement, and it checks every front
design bit-exactly in Verilator.
