# Service graph eval: verdict

Run on 2026-12-28 in two rounds against the live graph from the 04:00 UTC drift-detection run.

| Round | Graph | no-graph correct | graph correct | delta | wrong names, no-graph / graph |
|---|---|---|---|---|---|
| 1 | 1185 edges, 286 names no longer namespaces | 6 (q03 q04 q07 q08 q11 q12) | 4 (q03 q04 q07 q11) | -2 | 66 / 43 |
| 2 | 687 edges, 8 names no longer namespaces | 4 (q03 q04 q07 q17) | 4 (q03 q04 q07 q11) | 0 | 41 / 71 |

**Decision: the Blast radius hook stays off.** The bar in **eval.threshold** is a delta of at least +4. `homelab edges --dependents` and the alert-fixer prompt section ship as they are.

## Why two rounds

Round 1 showed that the graph listed namespaces deleted long ago as Dependents: 274 of the 343 Dependents of dbaas. The aggregator built Observed Edges from every flow ever stored. It now lists a pair only when its last flow is within 30 days (**edge.observed-window**, `OBSERVED_WINDOW`). Round 2 ran once on the fixed graph. The decision does not change.

## Method as run

- Each arm ran as a headless `claude -p --bare` process on Claude Opus 5.5 at high effort, in an empty directory, with no hooks, no CLAUDE.md and no memory. Its only tools were `kubectl get` and `kubectl describe`. That kept both arms away from `docs/post-mortems/`, this directory and `homelab edges`.
- The graph arm got the note that `blast-radius.py` prints for the question's command against the live graph. q02's note was built for `nfs:192.168.1.127` directly. Questions whose target has no Dependents in the graph got no note: q01, q05 and q06 in both rounds, q08 and q13 in round 2.
- A blind judge, a separate `claude -p --bare` run with no tools, scored each answer. The 40 answers of a round were shuffled and carried no arm label. A mechanical score of the same rule agreed with the judge on all 80.

## What the runs show

- **The note does not raise hits.** The note lists Dependents by edge. Most post-mortem answers name Services that broke by a path the graph does not hold: a node, the GPU, DNS, a database behind a Service, or the image registry.
- **Run-to-run noise is about 2 questions.** The no-graph arm scored 6 and then 4 with the same prompts. The total of wrong names moved the other way between rounds in both arms. One round cannot show a delta smaller than that noise.
- **A hub's note invites over-listing.** With the Vault or dbaas note, the agent tends to name every listed Dependent. The post-mortems name a few, so wrong names rise (q12 in round 1: 14 wrong).

## Files

- `runs.tsv`: one row per round, question and arm, with the judge's hits, wrong names and note.
