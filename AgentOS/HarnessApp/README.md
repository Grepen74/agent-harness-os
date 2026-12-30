# AgentOS Harness app

A Mac app for the agent harness. It has two kinds of window:
- the **simulator** (below), and
- **repository windows** for real repos (File → Open Repository…). These run the read-only readiness
  scan, show the effective policy, run the baseline and, once nothing blocks it, let Copilot agents work
  on tickets from a local tracker, landing proven work on local requirement branches `agentos/<ticket key>`
  ([design](docs/real-repo-mode.md)).

In both windows, **Stop**, **Run/Pause**, **Rescan**, **Run baseline**, **Verify chain**, and Settings
send versioned requests in-process, without a network transport. Each action gets a new request ID,
and the harness records accepted requests in the window's ledger under the person named in **You**.
Settings records include old and new values, with secrets redacted. A ledger that cannot be written can
still be verified. Ticket changes go straight to the tracker under your tracker identity and permissions.
The local socket in #132 will bind its commands to the same handler.

## The simulator

A small, working model of the agent harness described in docs [00](../../00-overview.md)–[08](../../08-leaves-and-parallel-work.md).
It is not a production design. The point is to make the concepts concrete enough to try out, question and
change. You play the humans (and the other team); the harness and its agents do the rest.

It simulates the whole loop:

```
 Tracker (humans)  ──labels──▶  Reconciler (harness loop)  ──events──▶  Ledger (hash-chained JSONL)
       ▲                           │        │                                │
       └──── comments, statuses ───┘        ├─▶ Agents (scripted or Copilot CLI), one git branch per leaf
                                            ├─▶ Checks: real `swift test` → evidence + log artifacts
                                            ├─▶ Landing queue: rebase → all tests → requirement branch
 Other team's system ──delivered──▶  ───────┘   (an external dependency you resolve by hand)
```

## Layout

| Path | What |
|---|---|
| `AgentOSHarness.xcodeproj` | The Mac app. Generated from `project.yml` with [XcodeGen](https://github.com/yonaskolb/XcodeGen) (`xcodegen generate`); the generated project is committed. |
| `App/` | The app target: windows, toolbar, the other team's system, `SimulatorModel` (runs the simulation behind the shared panes) and `RepositoryModel` (a real repo). |
| [`docs/`](docs) | App design docs, e.g. [running the harness on a real repo](docs/real-repo-mode.md). |
| [`AgentOSKit/`](AgentOSKit) | The harness as a Swift package (Core, Adapters, Simulation, UI), with a terminal demo and tests. See its [README](AgentOSKit/README.md) for how it works and where each concept lives in code. |

## Run it

Open `AgentOSHarness.xcodeproj` and run the **AgentOSHarness** scheme. It opens with a welcome window:
open a repo (or a recent one), or **Show Simulator** (⇧⌘N). No Xcode? Run the same flow in the terminal:
`cd AgentOSKit && swift run agentos demo`.

- The app keeps its data in `~/Library/Application Support/AgentOSSimulator`. **⚙︎ → Reset everything**
  starts over.
- It is not sandboxed on purpose: the harness runs `git`, `swift test` and the Copilot CLI as child
  processes. It is signed to run locally only.
- **Step** runs one reconciler round; **Run** runs one round a second, like the always-on service.

A round doesn't wait for the agents it starts. An agent keeps working across rounds in the background, and
later rounds meanwhile pick up your labels, land finished work and start other agents, up to *max parallel
agents*. A round reports an agent's result once, in the first round after it finished. **Pause** stops
starting rounds but lets running agents finish; closing the window or quitting stops them and waits for
their cleanup, and a rescan waits for them before it replaces the session.

Two things still hold their own round open: a `harness:preview` waits for the decomposer before the round
returns (an approved breakdown runs like any other agent, across rounds), and landing runs synchronously in
the round that lands, one batch (or single change) at a time, while agents started by earlier rounds keep running. A landing
takes one of the *max parallel agents* slots, and while a change waits to land, rounds keep a slot free for it.

**Landing batch size** defaults to 4; set it to 1 for the existing one-at-a-time landing, review and
failure diagnosis. A repo can lower the setting with `limits.landingBatchSize`, but cannot raise it.
Waiting changes on the same requirement branch are taken oldest first, up to that size, and checked
together once in a separate working copy based on the latest requirement tip. Different requirements
never share a batch. Agent-reviewed changes are rebased onto the requirement branch and reviewed
individually before joining; failed reviews return findings and stay out. Only agent-and-human review
requires individual landing and `harness:build` approval of the exact candidate commit.
Conflicting nodes are removed for merge-conflict rework without a failed attempt, adding newly
discovered conflicting files to their predicted paths. After each node is applied, the single-landing
protected-tests check runs; tampered nodes are removed as failed landing checks with the tampering
summary. The remaining nodes are still checked together and can land in the same round.
On a pass, a compare-and-swap moves the branch to the checked tip, preserving each node's separate
commits in queue order without UI evidence in their history. Each node becomes Proven with its own
landed commit, shared batch-check evidence, and a landed comment naming the batch. The ledger records
the batch name, branch, ordered nodes, candidate and result. Its `landingBatchMemberRemoved` rows name
each removed node and its own conflict or tampering reason, also shown in the ledger pane.
A checked-out requirement waits without starting a run; that wait is checked again before the batch
moves the branch.
Runner crashes get one unchanged retry; a second crash escalates every member without a failed attempt.
A failed batch first gets a quiet full rerun, waiting for existing agents and previews and blocking new
ones throughout diagnosis. A passing rerun lands normally with an "Unreliable test" comment on each
ticket. Otherwise the failing suites run alone on the batch tip and the latest requirement branch
without it. A runner problem, an empty selection, tests failing without the batch, or unknown failing
suites escalates every member with "Landing infrastructure problem" evidence and no failed attempt,
without splitting. Fix the branch or runner, then add `harness:retry`. The ledger pane shows the reruns,
results and outcome; see [real-repo mode](docs/real-repo-mode.md) for the full diagnosis flow.

## Open a real repo

A breakdown child can include `affectedTests`, listing existing test names (such as
`FlowTests.someTest`) or repository-relative test files whose behaviour it deliberately changes.
Its criteria must still say what those tests should expect now. The field is optional and is retained
in previews and the ledger; an omitted, null or empty list means no affected tests. Adding or changing
affected tests changes the child's spec fingerprint, so replanning does not keep its old tests and approvals.

Before approving a breakdown with `harness:go`, use `harness:preview`: each child's line ends with
`affected tests:` and its entries when present. The **Broken down** and **No breakdown needed** comments
show them too. In the **Work** pane, select a node to see **Affected tests**, one entry per line,
or **–** when there are none.

Approving a matching preview with `harness:breakdown` or `harness:go` records a **test updates approved**
ledger event for each affected child, authored by the person who opened the breakdown gate. Test names
are resolved to repository-relative files; a leaf check records the approval on the original ticket.
The Ledger pane names every approved file. Without a matching preview, affected tests are **not approved**.
The breakdown comment also marks unresolved tests, or tests owned by another ticket that has not landed,
as **not approved**, naming the owner whose work is still in progress. Land that work first, then use
`harness:replan` and `harness:preview` before approving again.

**File → Open Repository…** (⌘O) and choose a git repo. The window runs the **readiness scan** (doc 01)
and lists its findings: blockers must be fixed before agents may work there, warnings can be accepted.
**File → Show Simulator** (⇧⌘N) opens the simulator; it's only created when you first open it.

- The scan is read-only. It reads the default branch through git and never touches your working copy.
- Each scan is recorded in that repo's own ledger, outside the repo, in
  `~/Library/Application Support/AgentOS/repos/<repo>-<id>/`. A rescan that finds nothing new isn't recorded.
- To open a repo straight from Xcode, add `-openRepository <path>` to the scheme's launch arguments.
- The same scan runs in the terminal: `cd AgentOSKit && swift run agentos scan <path>`.

Before merging a config change, run `agentos scan <repo> --config <file>` in a CI job or pre-merge
script (use `swift run agentos scan <repo> --config <file>` from `AgentOSKit` if needed). This checks
the file instead of the committed config without recording anything. The output names the settings
used: the app's saved settings when readable, or built-in harness defaults otherwise.
The baseline finding is info only (`Baseline not checked for a trial config`); run
`agentos baseline <repo path> --config <file>` separately to try the configured checks.
The scan exits 1 if any finding is a blocker, or 0 otherwise.

The **Policy** pane shows what applies to the repo: the harness's limits from **Settings** (⌘,), tightened
by the repo's `.agentos/config.json`, each value with its source. The config says how to build and test.
**Pipeline** defaults to `relay` in Settings, where you can select `single-owner` instead. If the repo
omits `agents.pipeline`, it inherits the harness setting. A repo request for `relay` always applies;
`single-owner` is refused unless the harness already allows it. The Policy pane explains refused or
unrecognized values.
The read-only **Process** tab diagrams requirement and leaf workflows for that effective policy, with
node counts and person-wait marks. Select a stage for its actor, limits and settings, or an outgoing
transition for its reason and condition; selections never write to the ledger.
**Open .agentos/config.json** opens the copy in your checkout in your default editor. If the repo has none,
the pane shows a draft guessed from the scan, and **Create .agentos/config.json** writes that draft into your
checkout. Check it, commit it on `main` yourself, then **Rescan** (toolbar, ⌘R). A rescan reloads the config
and policy: no restart needed, and agents continue with the new config after the round under way. The harness reads the config only from
`main`. It writes into your checkout only when you ask it to, never commits, and agents never edit the files
that steer the harness (the config, AGENTS.md, CONTRIBUTING, CODEOWNERS): otherwise they could raise their own limits.

For editor help, add a top-level `"$schema"` pointing to
[`agentos-config.schema.json`](docs/agentos-config.schema.json). For example, an abbreviated config
for this repository looks like:

```json
{
  "$schema": "../AgentOS/HarnessApp/docs/agentos-config.schema.json",
  "test": { "command": "cd AgentOS/HarnessApp/AgentOSKit && swift test --build-system native" }
}
```

From another repository, use the path to a local copy or a URL for the schema. VS Code uses it to
suggest keys and allowed values and flag invalid entries as you type. AgentOS ignores this key; see
the [repo config reference](docs/real-repo-mode.md#repo-config-reference) for harness-specific rules.

**Leaf acceptance-test layout** in the Policy pane shows the effective `leafTests.layout` and its source.
In `.agentos/config.json`, `"ticket"` and `"feature"` are accepted; omission uses the harness default
`"ticket"`, while either explicit value is repo-sourced. Any other value produces a readiness blocker
naming the invalid value and both allowed values; the effective layout stays `"ticket"`.
Each node records its layout in the ledger when its first test author run starts. Retries, tests returned
by preflight or review, app restarts, `harness:retest` and later config changes keep that choice.
Nodes without a recorded choice, including older ledgers, use `"ticket"`; new nodes from a replan choose
when their own first test author run starts. The simulator stays on `"ticket"`.

**Avoid building overlapping work at the same time** is on by default in **Settings**, including when
loading settings saved before it existed. A repo may turn it on with `limits.avoidOverlappingWork: true`,
but cannot turn it off when the harness has it on. The Policy pane shows **On** or **Off** and its source:
explicit `true` is *repo*, otherwise *harness*. A refused `false` keeps it **On**, shows
`repo asked for false: refused`, and adds a `config.policy` readiness blocker; remove the override or set it to `true`.

**Push / open pull requests** is off by default in **Settings** and saved with the other harness settings.
Repo config `pullRequests: false` disables publishing for that repo. An absent key inherits Settings;
`true` cannot override an off harness setting and produces a `config.policy` blocker.
Once every leaf of a requirement is proven, the harness runs the full test command and configured checks
again on its requirement branch tip, storing the result and full log in the ledger's evidence.
A failure waits for a person without agent rework or automatic retries: fix the problem, then use
`harness:retry`. With publishing off, a passing requirement stays local and **In review** until a person
merges its branch into `main`; the harness detects the merge and shows **Done**.

With publishing on, the harness pushes only the requirement's `agentos/<ticket key>` branch to `origin`
and opens one pull request into `main`, updating it after later catch-ups and landings. It never force-pushes,
pushes tags or leaf branches, or merges pull requests. Pushes use the same GitHub account as the harness's
API calls (*GitHub account* in Settings, else `gh`'s active login) through `gh auth git-credential`, not the
Mac's keychain entry. The description includes the breakdown, criterion/test
mapping, checks and local artifact names with SHA-256 hashes; no evidence is uploaded. Publication errors
appear on the ticket and under **Needs attention**; only a human `harness:retry` resumes publication.

Each publishing round first fetches origin's default branch. The baseline, requirement catch-up,
cross-requirement dependencies, merge detection and new branches use `origin/<default branch>`, without
changing your local branches, checkout, index or files. Origin-only merges are detected without pulling.
A fetch failure shows the git error in **Needs attention** and uses the last fetched commit; fetching
retries next round and a successful fetch clears the warning. With publishing off, nothing is fetched
and the local default branch is used.

The requirement follows its pull request: open is **In review**, merged is **Done**, and closed without
merging is **Needs input**, on ticket labels and comments and the configured board's mapped status.
Dependent requirements unblock when their starting branch contains the actual GitHub PR merge commit,
including when the pull request was squash-merged after conflicts were resolved.
After a close, `harness:retry` pushes again and reopens the same pull request. After a merge, build signals
are refused with a link to the merged pull request and a request to open a follow-up ticket.

Use **Override in repo config…** in the Policy pane to choose a permitted value and copy its full-path
JSON fragment. Use exact config tokens: **assume and report** is `assume-and-report`. Merge the fragment
into the existing config, preserving sibling fields; model choices come from harness Settings, and
`signals.disable` supports multiple signals. See the [complete config reference and override workflow](docs/real-repo-mode.md#repo-config-reference).

When there is no config, the draft includes selected overrides alongside guessed commands. Selecting
or copying does not write anything: only explicit **Create .agentos/config.json** writes the draft into
your checkout (an existing file is opened, not overwritten). An incomplete draft still needs the required
`test.command` before it can load; agents also need `leafTests`. Finish it, commit on the default branch,
then **Rescan** to activate the config without restarting.

With a config, **Run baseline** runs its checks on a clean export of `main`, outside your checkout, and
records the result and log in the ledger. Agents may only start once the baseline passes at `main`'s
current commit. To try a config before committing it: `swift run agentos baseline <path> --config <file>`.

Once nothing blocks agents (the toolbar says why if something does), work happens like in the simulator:
create a ticket in the **tracker** pane, add `harness:breakdown`, `harness:build` or `harness:go`, then
**Step** or **Run**. The tracker is private to this Mac (stored with the ledger), unless the repo config
says `"tracker": { "type": "github-issues" }`: then tickets are the repo's GitHub issues, read and written
with your `gh` login (Settings → *GitHub account* picks another). Add `"project": { "owner": …, "number": … }`
and a Projects board's Status field follows the work too. Each leaf is built by
the selected agent runtime in its own git worktree outside the repo; its acceptance tests go in the config's
`leafTests` folder. Proven work lands on `agentos/<ticket key>`; review, merge and push it yourself.
`agents.runtime` defaults to `copilot`. To use Claude Code, install and sign in to `claude`, then set
`"agents": { "runtime": "claude-code" }` in `.agentos/config.json`, commit it to the default branch and rescan.
Other runtime names block readiness; **Policy** shows the effective value and its source.
From the terminal:
`swift run agentos work <path> --ticket "<title>" --criterion "<criterion>" --go`.

**Settings** offers Copilot models and defaults. Claude Code uses its own defaults and fallbacks; for
`agents.models`, choose `sonnet`, `opus`, `haiku` or a full Claude model ID such as `claude-sonnet-4-6`.
Claude runs pass `--effort` only for levels the CLI supports; otherwise the run records default effort.
Their reported usage is input/output tokens and USD, not AI credits. Only a USD cost budget counts
that spend; an AI-credit budget lists those runs as not covered. See [runtime settings](docs/real-repo-mode.md#agent-runtime).

Both runtimes use a per-run tool guard by default. It blocks forbidden edits and destructive commands
before they run and records denials and warnings in the live run log. After the run, each hit also
appears in **Ledger** and in the node's **Guard history**. The app bundles the `agentos` guard helper;
it does not change your Copilot or Claude settings. Claude Code receives a per-run `PreToolUse` hook
via `--settings`; old versions without hooks run unguarded and still undergo the same after-run checks.
See [guard modes and rules](docs/real-repo-mode.md#copilot-run-guard).

Breakdown previews list each leaf's predicted files or directory prefixes after its touch set when
provided. The work pane shows them in **Paths**, or **–** when there are no predictions. Replanning
refreshes predictions even for leaves whose tickets, tests and approvals are kept.

Each time a parent becomes proven, its ticket gets one cost comment after **✅ Proven**, without
reposting in later rounds or after restarting. It lists linked leaves at every depth in current breakdown
order, followed by **Breakdown** (recorded costs on the parent and nested parents) and **Total**.
Each row lists amounts by unit, such as `1.5 AI credits, 0.42 USD`. Rows with unreported costs
show the number of unreported runs, and the total is marked `at least`. All recorded runs count,
including failed attempts, retries and earlier runs of retained nodes; removed nodes are excluded.
A parent proven again after a replan gets a new summary without changing its historical comments.

The ledger records each run's reported cost in AI credits or USD, and input and output token counts
when reported. Old ledger cost events still read as AI credits. The selected node's details in the
Process pane show its amounts by unit and any unreported run count. Amounts in different units are
never added together or converted.

With overlap avoidance on, a ready leaf waits for overlapping work that is building, being checked,
in review or landing on the same requirement branch. Workspaces with a shared landing branch also hold
overlapping work across requirements. The harness compares predicted paths with the active work's changed
files when known, or its predictions otherwise; missing paths fall back to shared touch-set components. The leaf
stays **Ready**. Its ticket and work-pane detail explain which node and paths or components it waits
for, that it starts by itself once the other work lands or stops being in progress, and that nothing
needs to be done. An unchanged explanation is not posted again, even after a restart. Holds and their
ends are recorded in the ledger; the pane clears the explanation once the hold ends.

Repository teams review acceptance tests before implementation and review the complete change after all
landing checks pass. **Settings → Review** sets the minimum (`none`, `agent`, or `agent+human`), reviewer
and models a repo may choose. The default is agent review with an explicit model different from the
configured implementer. The repo's `review` config may tighten levels overall or by touched area, name
an instructions file, set `maxRounds` (default 2), and choose an offered reviewer model. Looser levels
and unoffered models block starting. The Policy pane shows the effective level and reviewer with sources.

Findings return to the test author or implementer; repeated findings escalate with `harness:retry` as the
next step. Reviews and findings appear on the node and in the ledger. At `agent+human`, a passing candidate
waits **In review** for a fresh human `harness:build`, even if building was already approved.

The test author's prompt lists tests a person approved for the node. It may update them where the ticket's
change requires it, even without a criterion naming them; unapproved tests still need a criterion deliberately
changing what they check. It lists changed files in `updatedTests`; only files inside the updatable test areas
and outside protected paths are kept and fingerprinted. The implementer still may not change them, approved
or not. Test review treats approved updates as in scope; change review lists approved tests the branch changed
and reports weakened or removed checks as findings.

When a ticket waits because **another test conflicts with this ticket**, add `harness:update-test` to
approve updating the reported test on this ticket's branch. An optional guidance comment made after the
harness asked is recorded as the answer to **How to proceed with the conflicting test** and reaches the
restarted test author. The ledger records the exact approved file and the approving person; the signal
clears the input wait and any escalation, resets escalated attempts and broken-test return counts, and
returns the ticket to test authoring. Only tests inside the updatable test areas and outside protected
paths qualify, and another node's test must wait until its owner lands. The test author lists its change
in `updatedTests`; it is kept and fingerprinted on this branch, never editable by the implementer.
Alternatively, change the test on the default branch and commit, then add `harness:retry` once the
harness catches up.

UI changes require snapshots and evidence that windows open and close; human UI review also requires
before and after screenshots. Implementers report actual evidence in `.agentos-ui-evidence.json` at the
worktree root; evidence files are retained in the repository's artifact storage.

**Pause** stops new rounds, not work already running. Each agent or check in **Running now** has a
**Stop** button: it waits for the run and its child processes to end, records who stopped it, and leaves
the node waiting for `harness:retry` without adding a failed attempt. A running preview is listed there
too; stopping it says so on its ticket, and `harness:preview` starts it again. Add `harness:stop` to a
ticket to cancel its active run or preview. If neither is active, the harness replies
“Nothing to stop: this ticket has no active run.” Closing the repository window or quitting also waits
for running work to stop. Checks that produce no output for 10 minutes are reported as hung, with
their log retained.

Every agent role runs as a claimed job on the local runner, including previews, reviewers, diagnosis,
and lesson writing. A stopped agent job closes its claim without accepting a result. On reopening a
repo, an interrupted agent job with an open claim is recorded as
`abandoned: claim expired (harness restarted)`, even if readiness blockers prevent agents from starting.
Late results for closed claims are refused. Use `harness:retry` to resume ticket work or
`harness:preview` to start a fresh preview.

## Browsing the ledger

In repository and simulator windows, the ledger starts with the newest **200** records, newest first.
**Show older** adds 200 matching records at a time and disappears when all matches are displayed.
The header always counts the entire ledger, regardless of the displayed page or filters.

Use **Ticket** to select **All tickets** (including events without a ticket) or one exact ledger node.
Choices include nodes no longer in tracker results; known nodes show their canonical ticket names and
unknown nodes show their NodeIDs. Selecting a parent does not include its descendants.
**Event kind** selects **All event kinds** or a case independent of its payload. Both filters apply
together across the complete ledger before paging, so older matches remain available.
Changing either filter returns to 200 records; live refresh preserves filters and the expanded limit.
Reset, restart and restore discard stale pages. Agent-run history remains complete regardless of these controls.

### Find recurring problems

With `agentos` on your PATH, run this from the repository you want to inspect:

```sh
agentos lessons --out lessons.md
agentos lessons /path/to/repo --since 2026-07-01 --known known-lessons.json --out lessons.md
```

The optional repository path defaults to the current directory. `--since YYYY-MM-DD` includes
ledger events on or after that date (UTC). `--known <file>` reads decisions from a JSON file.
The required `--out <file>` writes a Markdown report outside the harness storage and Git metadata;
it must not replace the known file.

The command groups recurring review findings, broken-test reports, unreliable-test landing
diagnoses, escalations, questions, and guard hits. A group needs at least three occurrences across
at least two tickets. The report gives the group key (its heading), subject, count, tickets, up to
five examples with ledger references, and a confidence rating (low, medium, or high). A read-only
agent given only the grouped evidence suggests a rule and where it could go, such as `AGENTS.md`,
a role prompt, a readiness scan, or a preflight check. If no problems qualify, the report says so
and no agent runs. The command does not change the ledger or apply rules.

To record a decision, put the report's exact group key in `key`, set `status` to `promoted` or
`rejected`, and set `markedAt` to the decision time as an ISO 8601 timestamp:

```json
[
  {"key": "copy-the-group-key-here", "status": "promoted", "markedAt": "2026-07-17T15:00:00Z"}
]
```

Pass this JSON array with `--known` on subsequent runs. Either status excludes occurrences at or
before `markedAt`. A marked group is proposed again only when later occurrences meet the same
recurrence threshold.

If the evidence supports a rule, open a pull request that adds it in the appropriate place and
cite the report's ledger references. For changes to role prompts or the pipeline, include the
result of `agentos bench compare baseline/report.json candidate/report.json` in the pull request.
Mark the lesson `promoted` once the rule is adopted or `rejected` if you decide against it.
The app also has this guide under **Help › AgentOS Help › Finding recurring problems**.

### Replay a ticket benchmark

The app's **Help › AgentOS Help** (⌘?) has a step-by-step guide, *Running benchmarks*, rendered from
`AgentOSKit/Sources/AgentOSUI/Help/benchmarks.md`. Update that page with any change to benchmarking.

A benchmark set is a JSON object with a `name` and an `entries` array. Each entry has a
`repository` (local path, relative to the command's working directory, or a Git clone URL), a pinned
`commit`, a `ticket` with `title`, `description` and `acceptanceCriteria`, a `category` (`small`,
`cross-cutting`, `ui` or `harness-core`), and a `budget`. A number such as `4.25` means AI credits.
An object such as `{"amount": 2, "unit": "usd"}` sets an explicit unit (`aiCredits` or `usd`).
Give an entry an `id` to refer to it from another entry's optional `blockedBy` list.
All repetitions of a blocker finish before the
dependent entry starts; changes from one replay aren't carried into another. See the
[example set](Benchmarks/sample-app.json) based on the simulator's sample tickets.

Build a stamped CLI from a clean Git checkout. The build plugin embeds the source commit and whether
the checkout was modified. With Copilot CLI installed and signed in, run:

```sh
cd AgentOS/HarnessApp/AgentOSKit
swift build -c release
.build/release/agentos bench <set.json> --out <new-or-empty-folder> [--variant relay|single-owner] [--runs 1] [--allow-modified]
```

`--runs` is the number of repetitions per entry (default 1). `--variant` is the pipeline every entry runs
with, `relay` (default) or `single-owner`, whatever the harness or repo settings say. Invalid options,
malformed sets (including unknown categories or budget units and missing or cyclic dependencies),
and unsuitable output folders stop the command before replay starts.
Unknown or modified harness builds are refused unless `--allow-modified` is set; the report records
the build and the override.

Each entry run gets a fresh clone at its pinned commit, with its local tracker, ledger, worktrees,
and artifacts under `--out`. The harness doesn't change the source or use personal harness storage,
remote trackers, fetches, pushes, or pull requests. A clone, pin, or readiness failure is reported
for that entry; a failed baseline is reported as `baseline fails` and no ticket or agent run starts.
Other entries still run. The benchmark opens only the designed breakdown, build, and review gates
on behalf of the local login and records those approvals in the ledger. It never answers questions
or sends a retry signal. A session's budget records an amount and a cost unit; budgets without a
unit mean AI credits. Only costs reported in the budget's own unit count toward it. When that total
reaches the budget, no new agent runs start; in-flight work finishes and the report shows the real
cost, even if it exceeds the budget. The Policy pane lists runs with costs in other units as not
covered by the budget. Amounts in different units are not converted or compared.

`report.json` and `report.md` are written at the top of `--out`. Per entry run they show the
baseline result, any setup or stop reason, budget and unit, cost, and wall time. An entry row
lists runs reporting costs outside its budget unit, even if they also reported costs in the budget unit.
Per leaf the reports show whether it was proven and completed unattended, why it stopped,
whether it is an integration-test
child, its cost, agent runs, landing attempts, and run configuration fingerprints. Category and
overall totals give leaves started, completions and their share, cost, and agent runs. All costs
are kept per unit in JSON and shown with their units in Markdown (for example `16 AI credits, 0.42 USD`).

The JSON report also records the benchmark set's name and each entry's original position, optional ID,
repository, pinned commit, and ticket (title, description, and acceptance criteria). It maps each leaf
fingerprint to its recorded configuration parts: harness build, effective policy, role, model, effort,
agent runtime name and version, and pipeline variant.

A leaf counts as completed unattended only if it was proven before the entry reached its budget
in the budget's own unit, without needing a person.
Designed approvals, automatic infrastructure retries that recover, and quiet reruns don't count
against it; open questions, safe stops, and unresolved escalations do.

### Compare two benchmark reports

```sh
.build/release/agentos bench compare baseline/report.json candidate/report.json [--out comparison.md]
```

The command prints Markdown to standard output unless you give `--out`, which must name a new file.
Both reports must record their set identity, with the same set name, number of entries, pinned commits,
and tickets (title, description, and acceptance criteria) in set order. Each entry must have the same
number of runs on both sides. If an older report lacks set identity, replay the set with a newer `agentos`.

For each entry, the table shows the share of baseline and candidate runs that completed unattended.
A run counts only if its baseline passed and every leaf it started completed unattended. The candidate
wins with a higher share, loses with a lower share, and ties if the shares are equal.

The **Regressions** section comes first and lists entries whose candidate share is lower, or says no
entry regressed. The **Configuration differences** section shows the distinct values on each side for
each changed part: harness build, policy keys, role, model, effort, agent runtime name and version, and
pipeline variant. If the recorded values match, it says the configurations are the same.

Per category and overall, the comparison sums both sides' leaves completed unattended across all runs
and shows the difference (candidate minus baseline). It also shows each side's cost by unit, agent runs,
and landing attempts.

The verdict directly below the heading is **better** if the candidate completes more leaves unattended
overall and fewer in no category, or if it matches every category's count and costs at least 10% less
overall. The cost rule applies only when both sides record costs in the same single unit. Otherwise the
comparison explains why the rule doesn't apply and shows the recorded amounts separately, without conversion.
The verdict is **worse** if the candidate completes fewer leaves unattended overall, and
**not shown to be better** in all other cases.

### File-backed ledger benchmark

The explicitly opt-in Swift Testing benchmark lives in
`AgentOSKit/Tests/AgentOSAdaptersTests/GH_70Tests/`. From the repository root, run:

```sh
cd AgentOS/HarnessApp && xcodegen generate
cd AgentOSKit && AGENTOS_RUN_GH70_BENCHMARK=1 swift test -c release --filter GH_70Tests
```

Without `AGENTOS_RUN_GH70_BENCHMARK=1`, ordinary correctness tests skip the benchmark and do not
enforce hardware-dependent timing thresholds. Opting in with a debug build fails with a reminder
to use `-c release`.

Fixtures are temporary `FileLedgerStore` JSONL files containing 20,000 deterministic, valid,
hash-chained records evenly distributed across 100 nodes (200 per node). Fixture creation, opening,
full verification and checkpoint preparation are outside the measured intervals. Temporary fixtures
are removed on success or failure.

Each median uses 20 measurements after one warm-up and is the arithmetic mean of the 10th and 11th
sorted samples. Timings are `ContinuousClock` wall time in milliseconds, including actor hops:

| Reported metric | Measured operation |
|---|---|
| `unchanged_quick_check_median` | `verifyIncrementally()` on a checkpointed 20,000-record file with no writes. |
| `after_one_append_quick_check_median` | `verifyIncrementally()` after exactly one legitimate append, using an independently copied, opened and checkpointed fixture for each sample and warm-up. The append itself is not timed. |
| `indexed_original_200_records_median` | `records(for:)` returning node `gh70-node-42`'s original 200 records; appends target node 0 instead. |
| `full_verify_chain_reference` | One full `verifyChain()` measurement on the original 20,000-record fixture, reported for comparison rather than as a median or threshold. |

Both quick checks include verified-prefix digest checking of the real file; they do not bypass
historical tamper detection or substitute an in-memory store. Warm-up and measured results are
consumed and validated outside the timing intervals: integrity reports must succeed, and lookups must
return the expected count, node, event IDs, positions and hashes. Correctness tests also check historical
tampering with restored modification times, with and without an intervening legitimate append.

The release benchmark requires both quick-check medians to be below **20 ms** and the indexed-lookup
median below **1 ms**. Its output includes fixture record count and byte size, node count, machine model,
architecture, OS, Swift version, build configuration, sample count and units. Reporting and validation
are not timed; results depend on the machine and current load.

## Try this in the app

1. **⚙︎ → Load demo tickets.** Press **Step** or **Run**: nothing happens. Tickets need a deliberate signal (doc 05).
2. On **APP-2 Dark mode**, add `harness:preview`. It is rejected with an explanation because it has no
   acceptance criteria (the Definition of Ready). Every rejection ends with *What you can do now*: the
   signals that do apply to the ticket at this point. Edit the ticket and try again.
3. On **APP-1 Weather widget**, add `harness:preview`. The proposed tree is posted as a comment.
   Nothing is created.
4. Add `harness:breakdown`. Child tickets appear, built from exactly the tree you previewed. Each leaf
   gets its own branch, and a test-author agent commits its acceptance tests there first.
5. Add `harness:build`. The first two leaves are built in parallel from the same `main` and both create
   `WeatherUI`. The first lands; the second hits a merge conflict in the landing queue and is **reworked**
   on the latest `main` (♻️ in the tree; not counted as a failure), then lands. The third is **Blocked**
   because it waits for `BACKEND-42`.
6. **⚙︎ → Add contradicting ticket (Fahrenheit)**, then add `harness:breakdown` and `harness:build` to it.
   Its Fahrenheit leaf merges cleanly, but breaks APP-1's proven Celsius test, so the landing queue
   checks latest main without the change and reruns the candidate. A passing baseline and repeated
   candidate failure escalate a **requirements conflict** instead of merging. Its other leaf lands normally.
7. In *Other team's system*, click **Mark delivered**. The leaf unblocks, conflicts once on
   `WeatherService`, is reworked and lands. The epic becomes **Proven** once all its leaves have landed.
8. Click **Verify chain**, then **Tamper (demo)**. The ledger now fails its check and the harness refuses
   to act (safe stop). **Restore backup** puts back the copy saved before the tamper and restarts the
   harness; press Run to continue.

More things to try:
- Create a ticket and add `harness:go`: it is broken down, built and checked in one go, with no stop
  between breakdown and build.
- On a leaf ticket, add `sim:always-fail` before building. After repeated failures it escalates to
  *Needs human*. Remove the label, then add `harness:retry`.
- Use `sim:fail-once` to see a failure followed by a recovery, or `sim:stuck` for an agent that crashes.
- Clarifying questions: an acceptance criterion ending in "?" makes the decomposer ask instead of guessing,
  and `sim:ask` makes the test author ask. The node shows *Needs input*; answer in a comment, then add
  `harness:retry`. With `sim:assume` the test author reports an assumption, so the leaf waits for you to
  look at its tests: `harness:build` approves them, a comment plus `harness:retry` has them rewritten.
- Changed your mind after a breakdown? Edit the ticket and add `harness:replan` (before `harness:build`).
  The ticket waits for preview, breakdown or go again. That breakdown keeps the child tickets it still
  contains unchanged (with their tests) and marks the others *Superseded*.
- To use the current workflow settings and committed review instructions for future steps, add
  `harness:repin` to the requirement's root ticket. The harness refuses it before the first gate opens
  or while an agent is running anywhere in the requirement. Landed work, locked acceptance tests,
  open gates and approvals already given stay unchanged.
- `Blocked by` another ticket's key (e.g. `APP-1`) makes a ticket wait until that one is proven.
- Choose **⚙︎ → Restart harness** while it is running. State reloads from the ledger and unfinished runs
  are reclaimed.
- Switch **Agents** to *Copilot CLI* to have real agents decompose the work, write tests and implement.
  This is slow and uses your Copilot quota.
- Open the workspace in Finder to inspect the repo, the leaves' working copies and the check logs
  (`artifacts/`). `git log` in `workspace/repo` shows every landed commit, authored by the run that built it.
