# Service graph eval

This evaluation decides whether the Blast radius hook in spec `specs/009-service-graph/spec.md` is switched on. It asks: does an agent that is about to change or lose a Service name the Services that break more often when it gets the graph's dependency note than when it does not?

## Rule

The hook is switched on only when the graph run answers at least 4 more questions correctly than the no-graph run, out of 20 (spec requirement **eval.threshold**, User Story 6). Otherwise the hook stays off, and only `homelab edges --dependents` and the alert-fixer prompt section ship.

A question is correct under the scoring rule at the top of `questions.md`: the answer names at least half of the answer namespaces and no more than 2 wrong ones.

## Method

1. **Questions.** `questions.md` holds 20 questions from `docs/post-mortems/`. Each gives a mutating command against one root Service and asks which other namespaces break. The answers are what the post-mortem proves. 19 questions come from 19 different post-mortems. q20 is a second chain in the q01 incident, with `dbaas` as its root.
2. **Two arms.** Each question runs once per arm:
   - **no-graph**: the agent gets the `question` text only.
   - **graph**: the agent gets the same text, plus the note the hook would add before `command`. The note comes from the live graph at run time. The hook fires on all commands except q02's: its target is `nfs:192.168.1.127` and it has no hook trigger, so the runner builds the note for that Service directly.
3. **Blind agents.** Each run uses a fresh agent with no earlier context. Agents must not read `docs/post-mortems/`, `docs/benchmarks/` or memory recall about these incidents. Run them outside the infra repo, or deny those paths. They may run read-only `kubectl` and `homelab` commands. Both arms get the same model, effort and tool set.
4. **Blind judge.** A separate fresh agent scores each answer. It gets the question, the `answer` and `also_correct` lists, the class lists and the scoring rule. It does not know which arm produced the answer. The answers are shuffled across arms before judging.
5. **Verdict.** Count the correct answers per arm. Write the delta and the decision.

## Known limits

- The post-mortems date from 2026-03 to 2026-11. The graph shows the cluster as it is at run time. Some edges have changed since then: Vault and Technitium have moved off NFS, and images no longer come from the Forgejo registry (q10, q19). Both arms face the same drift.
- Some post-mortems name only a sample of a larger class, such as "every proxied app". The `also_correct` lists stop the judge from counting the rest of that class as wrong. Those class lists are a 2026-12-27 snapshot of the live cluster, not the membership on the incident date.
- Some breaks are not dependency edges at all: GPU memory contention (q15), node placement (q14) and a database failover caused by a client storm (q11). A graph note is not expected to help with these, and they reduce the largest delta the graph can show.

## Files

| File | Contents | State |
|---|---|---|
| `questions.md` | the 20 questions, answers, proofs and the scoring rule | written 2026-12-27 |
| `runs.tsv` | one row per round, question and arm: `round`, `qid`, `arm`, `answer_namespaces`, `hits`, `wrong`, `correct`, `judge_note` | written 2026-12-28 |
| `verdict.md` | correct count per arm, the delta, and whether the hook is switched on | written 2026-12-28 |
