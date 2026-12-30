# Finding recurring problems

`agentos lessons` looks for patterns in a repository's harness ledger. It proposes rules for a person
to review; it does not edit the ledger or apply any rules.

## Run the command

From the repository you want to inspect, run:

```sh
agentos lessons --out lessons.md
```

To inspect another repository, put its path after `lessons`. Use `--since YYYY-MM-DD` to include
events on or after that date (UTC). The required `--out` path is where the command writes the
Markdown report; it must be outside Git metadata and harness storage.

## Read the report

A problem qualifies when it occurs at least three times across at least two tickets. Each group's
heading is its key. The report lists the count, tickets, up to five examples with ledger references,
and a confidence rating (low, medium, or high). Check that the examples support the proposed rule
and its suggested placement, such as `AGENTS.md`, a role prompt, or a readiness or preflight check.
A read-only agent sees only the grouped evidence. If nothing qualifies, the report says so and no
agent runs.

## Record a decision

Save decisions in a JSON array and pass it as `--known known-lessons.json` the next time you run
the command. Copy each group's key from its report heading, set `status` to `promoted` or `rejected`,
and put the decision time in `markedAt` as an ISO 8601 timestamp:

```json
[
  {"key": "copy-the-group-key-here", "status": "promoted", "markedAt": "2026-07-17T15:00:00Z"}
]
```

Either status suppresses old occurrences. A marked lesson is proposed again only if enough new
occurrences after `markedAt` meet the same recurrence threshold.

## Turn a lesson into a rule

If the evidence supports a rule, open a pull request that adds it in the appropriate place and cite
the report's evidence. For a role prompt or pipeline change, include the result of
`agentos bench compare baseline/report.json candidate/report.json` in the pull request. See
**Running benchmarks** for how to produce and compare the two reports. Mark the lesson `promoted`
once the rule is adopted, or `rejected` if you decide not to adopt it.
