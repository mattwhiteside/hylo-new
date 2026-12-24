# Ground equality in tabled resolution

This experiment applies on top of the v10 profile patch and the coercion filter probe.
No v11 patch is required. Run from the checkout root.

```sh
swift test --filter 'CongruenceClosureTests|TabledResolutionTests'
python3 Tools/probe-coercion-filter.py --closure
```

The second command builds hc and copies the summary to the macOS clipboard.
Use `--no-copy` to disable copying or `--hc PATH` to reuse a patched compiler.
Without `--closure` the runner still does the original observe/retry comparison.

## What to look for

* Original and Reversed should each produce one minimum answer in three steps.
  The steps are the call, the direct conformance, and transport by equality.
  PairConditional needs a fourth step for its own prerequisite.
* MissingPremise can prove transport but must reject the conformance.
  SeparateScopes checks a successful and a failing call in one module.
  NoInverse forbids inferring argument equality from equality of results.
* Chain24 and ChainReverse should succeed. ChainBroken must fail.
  The number of links in the equality proof does not count against implicit depth.
* Associated and DistinctWitnesses check the difference between transporting
  one witness and independently selecting two witnesses.
* Split and SplitMissing load a separately archived trait, constructor and
  generic function. The evidence is local to each client.

The runner saves sources, traces, ASTs for successful cases, and v10 phase profiles
in its temporary folder. Each client stops after typing. Only ProofKit runs through
normalized IR to create its archive. The runner rejects crashes, unexpected diagnostics,
unreported searches, fallback and nested legacy searches. A missing proof is expected
in negative cases. A missing trace is always a failure.

For a single input use the following settings.

```sh
HYLO_TABLED_RESOLUTION=prefer HYLO_CONGRUENCE_CLOSURE=1 HYLO_TABLED_TRACE='*' \
  swift run hc --no-std --emit typed-ast -o /tmp/cc.ast \
  Tests/CompilerTests/positive/coercion-derivability-cache.hylo
```

In compare mode the legacy resolver still decides typing. Disagreements on the
previously pruned examples are expected. The default resolver is unchanged.

## Semantics and limits

Each table builds a fresh union-find forest from visible unconditional equalities.
Only terms in facts and queries are inserted. Matching fixed constructor applications,
tuples and metatypes merge when their children have equal representatives. Rebuilds
stop at a fixed point. Generic parameters are rigid. Associated types are atomic
and retain their witness. Candidate requirements occupy separate table slots.

The merge log stays local to the search. Exact equality witnesses keep their lexical
penalties and ties. A derived equality uses the typer's built-in coercion and costs
one zero-penalty leaf, regardless of how many equations justified it. This is an
experimental ranking policy. Alternative derivations of the same derived equality
are collapsed. Distinct trait candidates still compete in the minimum-cost solver.

The experiment targets closed equality goals, same-trait transport and simple
value coercions. It does not add unification modulo equality for open heads.
Unsupported equality terms, aliases that remain after elaboration, conditional
equality producers and graph budget exhaustion leave the trial to the existing
fallback. Limits are 4096 interned terms, 16384 child edges, and 4096 tuple
elements, in addition to v10's graph and proof budgets. Neither the general
continuation search nor maxImplicitDepth has been removed. The probes make no
claim about code generation for equality evidence.
