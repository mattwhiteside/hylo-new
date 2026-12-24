# Profiling implicit resolution

Apply this change on top of the v9 tabled resolver. Normal invocations keep their existing resolver selection. Use a debug build for comparisons within the same checkout.

From the repository root run

```sh
python3 Tools/profile-resolution.py --scope smoke
python3 Tools/profile-resolution.py --rounds 3
```

The first command runs a fresh standard library compilation and the generated VecMath compiler test. The second covers the standard library and the generated positive and negative compiler tests, including packages and VecMath. Each command builds hc and runs the filtered Swift unit tests first. Use --scope suite, --scope stdlib or --scope vecmath to isolate a workload. The default is all with one timing pair. Use --rounds 0 for counters only. The summary goes to pbcopy when available unless --no-copy is passed. The script requires Python 3.9 or later and the usual Swift toolchain.

Each target gets a compare run and a prefer run. The suite uses its own cached standard library and the compiler's existing standard library exclusion. The standalone standard library job explicitly enables tabled search for Hylo, builds from source through normalized IR and disables archive caching. No experimental archive is installed for the compiler tests. Ordinary compiler test behavior still applies, including saving observed artifacts on test failures.

## Reading the results

- The denominator is the number of calls that actually attempted tabled resolution, including speculative branches. Direct unification, skipping empty scopes and cache hits that bypass takeSummonResults are outside this denominator. One source expression can generate many attempts.
- In prefer mode every attempt is independent, assisted or a fallback. Independent means the table completed without observing an internal continuation search on the trial typer. Assisted means the table completed but called that path during exploration. Fallback means the entire tabled attempt was abandoned and the original search ran. Empty answers and ambiguities are valid completed outcomes. Nested searches are counted separately, including work during abandoned attempts. These are observations of work, not a proof of which calls were logically necessary.
- openType means head matching left inference variables or an invalid premise. nonTrait covers prerequisites outside the supported trait fragment. coercion means additional coercion work was requested. graphBudget, proofBudget and answerBudget guard search or materialization. An unsupported alternative causes fallback for the whole request.
- withTail counts legacy searches that examined a thread with a nonempty continuation. resumed counts searches with at least one completed candidate that applied a continuation, before penalty filtering. tail is the maximum number of pending substitutions inspected. A zero resumption count alone does not establish that a continuation can be removed. Check cutoffs and empty searches too.
- In compare mode the original result controls compilation. The profiler compares multisets of reified witnesses with penalties, retaining multiplicity. It separates changes to answer count, witness identity and penalties. A cutoff is an incomplete reference search and has its own bucket even when both arrays are empty. The v9 text trace is still available separately.
- goals counts distinct interned premises per search, excluding its synthetic root and including any explored losing alternatives. steps counts applications in a winning expanded proof, including the root and repeated premises. penalty sums lexical distances. overLimit counts completed searches whose minimum proof exceeds maxImplicitDepth.
- Timing runs use off and prefer with search counters and tracing disabled. Each pair reverses the previous order. Driver intervals exclude profile writes, Swift builds, startup, parsing, scoping, linking and execution. The suite total sums the intervals reached by each test. The standalone library stops after normalization. Failed pairs and pairs with unequal phase coverage are excluded. A single pair is a smoke measurement. Use several pairs before evaluating overhead.

## Files and follow-up

The runner creates a fresh temporary folder. summary.txt, commands.txt and per-run logs are at its root. Each target has a counts CSV, examples text file and, when measured, timing CSV. Each phase emits its own JSON file. Examples are bounded to three distinct samples per category per phase. A location marked scope or file is approximate. Nonzero exit means a failure, missing evidence, a non-cutoff disagreement or an observed legacy cutoff in prefer mode. Unsupported attempts alone do not fail the run. A zero exit does not establish full coverage or justify removing the legacy implementation.

For a single compiler invocation, create an empty directory and set HYLO_RESOLUTION_PROFILE to its absolute path. Set HYLO_TABLED_RESOLUTION to compare or prefer. HYLO_RESOLUTION_TIME_ONLY=1 suppresses counters. HYLO_TABLED_STDLIB=1 explicitly opts the standard library into the configured resolver. Use --no-caching when experimenting with the library. Leave HYLO_TABLED_TRACE unset during performance measurements.

Prioritize mismatches without a cutoff and prefer-mode cutoffs first. Then inspect assisted searches and the fallback categories that still resume continuations. Before removing the limit, define how unrestricted type growth and search resource exhaustion should be diagnosed. A finite suite cannot establish termination for all programs.
