# Running harness benchmarks

A benchmark replays a fixed set of tickets with the harness, unattended, and reports how much it finished
without a person, what it cost and which configuration ran. Run the same set before and after a change to
prompts, the pipeline or policy, and you measure the change instead of guessing.

Benchmarks run from the command line with `agentos bench`, not from this app. They never touch your
repositories' harness storage, your tracker, or GitHub. Benchmarks use Copilot by default; pass
`--runtime claude-code` to replay the same set with Claude Code.

## Compare existing reports

```sh
.build/release/agentos bench compare baseline/report.json candidate/report.json [--out comparison.md]
```

The output is Markdown; `--out` writes it to a new file. Reports must match in set name, tickets and pinned
commits in set order, and runs per entry. Replay reports without set identity with a newer `agentos`.

Entries win, lose or tie by the share of runs that passed the baseline and completed every leaf unattended.
Regressions come first. The comparison lists each side's changed configuration values or says they match.
Per category and overall it totals unattended leaf completions across all runs, with the candidate-minus-baseline
difference and each side's cost by unit, agent runs, and landing attempts.

The verdict is **better** with more unattended completions overall and no category declines, or with equal
counts in every category and at least 10% lower overall cost. This cost rule requires both sides to use the same
single unit; otherwise the report explains why it cannot apply and shows costs without conversion.
Fewer completions overall is **worse**; all other results are **not shown to be better**.

## What you need

- **A clean checkout of this harness repository.** The `agentos` build records the harness's source commit.
  A build from a checkout with uncommitted or untracked files is *modified*, and one without git is *unknown*.
  `agentos bench` refuses both unless you pass `--allow-modified`; the report then says so.
- **The selected agent CLI**, installed and signed in. The default is Copilot CLI. For
  `--runtime claude-code`, install Claude Code (`claude`) and sign in with `claude auth login`.
- **Repositories the harness can work on.** At each entry's pinned commit, the repository needs a valid
  `.agentos/config.json`, and its checks must pass there (the baseline).
- **A budget in the runtime's cost unit.** Copilot reports AI credits; Claude Code reports USD and
  input and output tokens. Only costs in the budget's unit stop new agent runs.

## 1. Write a benchmark set

A set is a JSON file with a `name` and a list of `entries`. Each entry is one ticket, replayed from a pinned commit:

```json
{
  "name": "Sample app tickets",
  "entries": [
    {
      "id": "weather-widget",
      "repository": "https://github.com/Grepen74/agent-harness-os.git",
      "commit": "3c6e7dce4644a462ec1e61be32601706f6a12c4b",
      "ticket": {
        "title": "Weather widget",
        "description": "Users want to see today's weather at a glance on the home screen.",
        "acceptanceCriteria": ["Temperature unit: Celsius", "Shows an icon matching the weather condition"]
      },
      "category": "cross-cutting",
      "budget": 10
    },
    {
      "id": "trip-mode",
      "repository": "https://github.com/Grepen74/agent-harness-os.git",
      "commit": "3c6e7dce4644a462ec1e61be32601706f6a12c4b",
      "ticket": {
        "title": "Trip mode for US travel",
        "description": "Travellers to the US want the widget to feel local.",
        "acceptanceCriteria": ["Temperature unit: Fahrenheit"]
      },
      "category": "small",
      "budget": { "amount": 2, "unit": "usd" },
      "blockedBy": ["weather-widget"]
    }
  ]
}
```

| Field | What it is |
| --- | --- |
| `repository` | A Git clone URL, or a local path relative to the folder you run the command from |
| `commit` | The commit the replay starts from. Pin a full commit, so every run starts from the same code |
| `ticket` | `title`, `description` and `acceptanceCriteria`, as a person would write the ticket |
| `category` | `small`, `cross-cutting`, `ui` or `harness-core`. The report totals each category |
| `budget` | A number means AI credits. `{"amount": 2, "unit": "usd"}` sets the unit: `aiCredits` or `usd` |
| `id` | Optional. Needed only to refer to the entry from another entry's `blockedBy` |
| `blockedBy` | Optional. Ids of entries that finish (every run of them) before this one starts |

Changes from one replay are never carried into another: a blocked entry still starts from its own commit.
`AgentOS/HarnessApp/Benchmarks/sample-app.json` is a complete example based on the simulator's tickets.

The whole set and the options are checked before anything runs. A malformed set, an unknown category or
budget unit, a `blockedBy` naming a missing entry, a duplicate id, or a cycle stops the command with a
message naming the entry.

## 2. Build `agentos`

```sh
cd AgentOS/HarnessApp/AgentOSKit
swift build -c release
```

Build from the commit you want to measure, with no local changes, so the report's harness build identifies it.

## 3. Run the set

```sh
.build/release/agentos bench <set.json> --out <new-or-empty-folder> [--runtime copilot|claude-code] [--variant relay|single-owner] [--runs 1] [--allow-modified]
```

| Option | Meaning |
| --- | --- |
| `--out` | Where every run's files and the report go. Must be new or empty, and outside the source repositories and Application Support |
| `--runtime` | The agent runtime for every entry: `copilot` (default) or `claude-code`. This overrides `agents.runtime` in the repository config |
| `--variant` | The pipeline every entry runs with: `relay` (default) or `single-owner` |
| `--runs` | Repetitions per entry (default 1). Agents vary from run to run; more runs give a steadier result |
| `--allow-modified` | Run a modified or unknown harness build anyway. The report records it |

The command keeps the Mac awake while it runs. It exits with status 0 when the report is written, 2 for
wrong arguments, and 1 for anything else that stops it (an invalid set, a refused build, a failure).
Runs take a long time: every entry builds and tests its repository several times.

### What happens for each entry run

1. The repository is cloned fresh at the pinned commit into `--out`, with its own local tracker, ledger,
   worktrees and artifacts. Your checkouts, harness storage, remote trackers and GitHub are never used:
   nothing is pushed or published.
2. The baseline (the repository's checks at that commit) runs first. If it fails, the entry is reported as
   `baseline fails` and no agent runs. A clone, pin or readiness failure is reported for that entry the
   same way. Other entries still run.
3. The ticket is created and goes through the normal pipeline. The benchmark opens only the gates a person
   opens by design (`harness:breakdown`, `harness:build`, and `harness:go` for a review waiting on a person),
   on behalf of your login, and the ledger records them as benchmark approvals. It never answers an agent's
   questions or adds `harness:retry`, so anything that would need a person stops there and counts as not
   completed unattended.
4. When the costs reported in the budget's unit reach the budget, no new agent runs start. Work already
   running finishes, so the real cost can end up above the budget, and the report shows it.

Benchmarks use the default harness settings. The app's Settings window doesn't apply.

## 4. Read the report

`report.md` and `report.json` are written at the top of `--out`. The Markdown version has:

- **Harness build**, and whether `--allow-modified` was used.
- **Overall** and **per category**: leaves started, leaves completed unattended and their share, cost and
  agent runs.
- **Per entry run**: runtime (`copilot` or `claude-code`), baseline result, budget and unit, cost, whether it went over budget, runs whose costs
  are in another unit than the budget, wall time and any stop reason. Then a row per leaf: proven, completed
  unattended, stop reason, whether it is an integration-test child, cost, agent runs, landing attempts and
  configuration fingerprints.

The JSON report also records the benchmark set's name and each entry's original position, optional ID,
repository, pinned commit, and ticket (title, description, and acceptance criteria).

**Completed unattended** means the leaf was proven before the entry reached its budget (in the budget's own
unit) without needing a person. Designed gate approvals, automatic infrastructure retries that recover, and
quiet reruns don't count against it. Open questions, safe stops and unresolved escalations do.

## Costs and units

Every agent run records the cost it reports, with its unit (AI credits or USD), plus input and output tokens
when reported. Amounts in different units are never added or converted: the report and the app show them
side by side, for example `16 AI credits, 0.42 USD`. Only costs in a budget's own unit count toward it.

In the app you see the same figures outside benchmarks: the selected node's details in the **Process** pane
show its cost per unit, a proven parent's ticket gets a cost comment, and the **Policy** pane shows a budget's
amount, unit and use, and lists runs whose costs aren't covered by it.

## Run configurations: what exactly ran

When each agent run starts, the ledger records its configuration: the harness build (commit, *modified* or
*unknown*), the effective policy affecting agents (never tokens or account names), role, model, reasoning
effort, agent runtime and version (`claude-code` and its `claude --version`, or `copilot` and its
`copilot --version`), and the pipeline variant. A SHA-256 fingerprint of these parts identifies matching configurations. The report lists each
leaf's fingerprints, and `report.json` maps each listed fingerprint to its recorded configuration parts.

In the app, the **Ledger** pane shows them as `run-… configuration <fingerprint>: harness …, copilot …, relay`.

Compare runs only when their configurations are known. Matching fingerprints mean the recorded parts match.
An unknown build or version, or a modified build without an exact copy of its working tree, doesn't show
that two harnesses were the same.

## Comparing relay and single-owner

`--variant single-owner` runs every leaf with one owner agent that writes both the acceptance tests and the
code, checked by independent reviews, instead of the relay of test author and implementer. Run the same set
with each variant on the same harness build, then compare the two reports' overall and per-category
completion and cost.

## Ledger performance benchmark (for harness developers)

A separate, opt-in benchmark measures the file-backed ledger itself at 20,000 records: opening it, checking
its hash chain and indexed lookups. It doesn't run agents:

```sh
cd AgentOS/HarnessApp/AgentOSKit
AGENTOS_RUN_GH70_BENCHMARK=1 swift test -c release --filter GH_70Tests
```

Without `AGENTOS_RUN_GH70_BENCHMARK=1`, normal test runs skip it.
