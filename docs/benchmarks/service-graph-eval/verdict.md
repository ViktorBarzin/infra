# Service graph eval: verdict

Run on 2026-12-28 against the live graph from the 04:00 UTC drift-detection run (1185 edges: 931 observed, 305 declared, 312 live; 176 stacks mapped to namespaces).

| Arm | Correct of 20 |
|---|---|
| no-graph | 6 (q03, q04, q07, q08, q11, q12) |
| graph | 4 (q03, q04, q07, q11) |
| delta | -2 |

**Decision: the Blast radius hook stays off.** The bar in **eval.threshold** is a delta of at least +4. `homelab edges --dependents` and the alert-fixer prompt section ship as they are.

## Method as run

- Each arm ran as a headless `claude -p --bare` process on Claude Opus 5.5 at high effort, in an empty directory, with no hooks, no CLAUDE.md and no memory. Its only tools were `kubectl get` and `kubectl describe`. That kept both arms away from `docs/post-mortems/`, this directory and `homelab edges`.
- The graph arm got the note that `blast-radius.py` prints for the question's command against the live graph. q02's note was built for `nfs:192.168.1.127` directly. q01, q05 and q06 got no note: the graph has no edge into `nfs-csi` or `metallb-system`, so the hook stays silent there.
- A blind judge, a separate `claude -p --bare` run with no tools, scored each answer. The 40 answers were shuffled and carried no arm label. A mechanical score of the same rule agreed with the judge on all 40.

## What the note changed

- **Fewer wrong names.** On q09, q13, q15 and q16 the graph arm named 0 to 5 wrong namespaces, against 8 to 13 without the graph. None of those questions crossed the bar in either arm, because hits did not rise.
- **No gain in hits.** The note lists Dependents by edge. For most questions, the post-mortem answer names Services that broke by a path the graph does not hold: a node, the GPU, DNS, a database behind a Service, or the image registry.
- **q12 lost.** The Vault note lists every ExternalSecret user, and the graph arm named 14 of them. The post-mortem names 2 (woodpecker, ebooks), and `also_correct` is empty.
- **q08 lost by one name.** The graph arm named 5 of 11 answer namespaces; the half is 6.

## Files

- `runs.tsv`: one row per question per arm, with the judge's hits, wrong names and note.
