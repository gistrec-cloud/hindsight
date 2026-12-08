# A/B: omp with and without Hindsight

Measured on 2026-12-08: how much budget, how many model calls and how many
tool calls agent memory saves on questions about past work, and whether
accuracy suffers. The protocol was fixed before the runs.

## Results

240 `omp -p` runs (60 questions × 2 arms × 2 repeats), model
claude-opus-5-5, zero provider errors.

| Metric | With Hindsight | Without Hindsight | Saving | 95% CI | Questions where A is better / worse | p |
|---|---|---|---|---|---|---|
| Main-agent budget | $22.60 | $42.12 | 46% | 35–56% | 46 / 14 | < 0.001 |
| Model calls | 342 | 868 | 61% | 53–67% | 55 / 1 | < 0.001 |
| Tool calls | 288 | 1027 | 72% | 64–79% | 57 / 2 | < 0.001 |
| Input tokens | 15.1M | 42.7M | 65% | 55–73% | 55 / 5 | < 0.001 |
| Wall time | 76 min | 110 min | 31% | 15–45% | 37 / 22 | < 0.001 |
| Accuracy (blind judge) | 88.8% | 84.2% | +4.6 pp | −2.5 to +12.1 pp | 14 / 9 | 0.29 |

- An average question costs $0.19 with Hindsight and $0.35 without it.
- Accuracy does not drop. The difference in favour of Hindsight is not
  statistically significant.
- Without memory the agent looks for the same facts in `MEMORY.md`, in the
  session archive and even on the server. In one run it went over SSH to read
  nginx logs: the answer took 7 minutes and $2.18. With Hindsight the same
  question took 34 s and $0.21.

## Protocol

### Questions

- 60 questions about past work: decisions, agreements, outcomes, incidents.
  Source: 7 omp sessions across 6 repositories, all of them stored in the
  memory bank.
- 20 questions come unchanged from a 20-pair pilot, with no selection by its
  results. For the other 40, a model generated 95 candidates from the
  transcripts, a filter with no access to results dropped duplicates and
  ambiguous ones, and 40 were drawn at random (seed 20261208) with a quota per
  session.
- Reference answers and key points come from the transcript as of the end of
  the session.

### Arms

- **A**: omp with Hindsight: recall on the first turn, mental models, memory
  tools. `hindsight.autoRetain: false`, so the runs don't land in the bank.
- **B**: `memory.backend: off`.
- Shared: the question's repository as cwd, the default model, all tools, file
  memory in `MEMORY.md` and access to the session archive. Flags
  `--max-time 8m` and `--max-cost 3`, a separate `--session-dir` per run. Each
  question carries an instruction not to change anything.
- 2 repeats per arm, random run order, 4 runs in parallel.

### Metrics and analysis

- Cost, tokens and model calls come from message `usage` in `--mode json`.
  Tool calls are counted from `toolCall` blocks in model replies.
- Accuracy: the judge (claude-opus-5-5) does not know the arm and checks the
  answer against the reference. correct = 1, partial = 0.5, wrong = 0.
  Verdicts for the two repeats of a question agree in 87% of cases.
- Unit of analysis: the question; the two repeats are averaged within an arm.
  Saving is 1 − ΣA/ΣB with a 95% CI from a bootstrap over questions. p comes
  from a paired sign-flip permutation test with 200,000 permutations.

## Limitations

- These are questions about past context, not arbitrary tasks, so this is the
  best case for memory. All source sessions are in the bank.
- The effect depends on the repository: budget savings range from −1% (7
  questions from one repository) to 71% (4 questions from another).
- One user, one model, 60 questions. The same model wrote the reference
  answers and judged.
- The budget excludes the advisor (not visible in `--mode json`) and
  Hindsight's own background spend on retain and consolidation. On the full
  day of 2026-12-07 that was $0.77, so Hindsight pays for itself from about 5
  past-context questions a day.
- One repository was excluded: the model transport returned 403 to its
  requests in both arms.
- The session where the test was prepared also ended up in the bank. Its facts
  showed up in recall for two questions. Without those two questions the
  budget saving is 46%, tool calls 71%, accuracy 88.4% vs 83.6%.

## Data

Questions, reference answers and raw runs are not in the repository: they
contain private session content.
