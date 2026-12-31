# Design: running the harness on a real repo

> Status: **proposal**. App-specific design for the harness app. The generic concepts it builds on are in
> the concept docs: repo files and the readiness scan ([01](../../../01-repo-local-files.md)), the V and leaves
> ([02](../../../02-recursive-v-model.md), [08](../../../08-leaves-and-parallel-work.md)), policy layers and
> storage ([04](../../../04-where-the-harness-lives.md) §3, §8), gates and readiness
> ([05](../../../05-starting-and-steering-work.md)).

## Goal

Point the app at a real Mac/iOS repo on this machine and let the harness work there: from a ticket, through
breakdown, tests and implementation, to proven changes on a local branch. Use the simulator's UI to steer it
and watch it. Keep it simple: one machine, one repo, one user.

The simulator stays. It becomes one of two kinds of window in the same app.

**Not in scope yet:** shared or cloud storage, more than one user. Following `main`, pushing or opening pull
requests, and several repos forming one system are planned (phases 8, 9 and 10).

## How it's used

1. **Open Repository…** and choose a git repo.
2. The **readiness scan** runs and shows its findings. Blockers must be fixed before work can start;
   warnings can be accepted.
3. The scan **drafts a repo config** from what it found: how to build and test, components, test
   locations. You review it, and it only counts once it's committed on `main`.
4. Tickets come from the tracker the repo config names (`tracker`): **GitHub Issues**, or without one the
   app's **local tracker** (the simulator's tracker pane, persisted).
5. From here it's the simulator's flow, on real code: preview → breakdown → tests → build → pre-check →
   landing queue → proven.
6. Proven work lands on the local requirement branch **`agentos/<ticket key>`**, for example `agentos/GH-12`.
   You review, merge and push it yourself. Nothing is pushed automatically.

## Terminal tab

The right inspector's **Terminal** tab opens your login shell (`$SHELL`, or `/bin/zsh` if unset) in the
repository folder. Switching inspector tabs keeps the shell and its output. Closing the repository
window ends the shell and its child processes.

It's a full xterm-compatible terminal (SwiftTerm, the same emulator as copilot-sidekick), so full-screen
programs such as Copilot CLI, `vim` or `less` draw correctly. Programs see `TERM=xterm-256color` and the
pane's size, which follows the pane as you resize it. Scrolling moves the scrollback; in a full-screen
program it scrolls that program instead. ⌘V pastes text; a copied image is saved as a PNG file and its
quoted path typed, and copied or dropped files type their quoted paths. Pastes are marked as pasted
when the program asks for it, so a paste with line breaks isn't run line by line.

After an app restart, the first time you open **Terminal** for a repository, the shell automatically
resumes its saved coding agent, for example with `claude --continue` or `copilot --resume <id>`.
With no saved launch, it just shows the shell prompt. Switching away and back does not run the
command again. Quit the agent inside the terminal to clear the saved launch, so the next app
restart opens a plain shell. Closing the window or the app does not clear it.

## Process inspector

The repository window's **Process** tab sits beside Readiness, Policy and Ledger. It draws the
requirement and leaf workflows for the current effective policy, with recovery paths below them.
Its source of stages and guarded transitions is `WorkflowCatalog.standard` in `AgentOSCore`;
`WorkflowProjection` applies the effective policy, and the catalog's current-stage mapping reads
the replayed working state. Root leaves count once, and nested composites use the requirement workflow.

Cards use plain titles, such as **Allow breakdown** and **Allow build** for the breakdown and build gates,
**Wait for child work to finish** for following child workflows, and **Run repository checks on the batch**
for the combined batch's full checks. The same titles appear in the outgoing menus, selection details, the
Work stage filter and the selected node's current stage. Catalog IDs and titles, the ledger and tracker
comments keep the catalog's wording. A **How to read this** key above the lanes, open by default, explains
the lanes (Requirement: split into child tickets; Leaf: built directly; Recovery: side paths), solid and
dashed lines and the card marks; its **Words used here** glossary (repository checks, lands, batch with the
effective landing batch size, proven) starts collapsed. Each lane has a one-line subtitle.

Both workflows end in the catalog's one Proven stage, but Process draws a Proven card in each lane:
leaves count in the Leaf lane's card and requirements in the Requirement lane's, and each lane's
arrows into Proven end at its own card. Root transitions out of Proven (final verification, catch-up)
leave from both, since a root leaf hands off from its own Proven. Dashed arrows are not transitions:
they link **Wait for child work to finish** to a leaf child's entry, **Write acceptance tests**, and each Proven
card back to it, because a requirement waits there until every child is proven. A nested composite starts
again at **Allow breakdown** in the same lane; a dashed line back up the lane would read like a transition,
so the card says it instead. Dashed links can't be selected and aren't in the menus.

Select a stage to see what happens there, in a sentence or two that depends on the lane (a leaf's and a
requirement's Proven differ) and on the policy (the batch size), plus its actor, current loop limits,
shaping settings and enabled signals. Hovering a card shows the same sentence.
Use its outgoing-arrow menu to select a transition and read its reason and condition.
Recovery arrows reach most stages, so they are drawn only while a recovery transition or a stage
at either end of one is selected; highlighting a node selected in **Work** doesn't reveal them.
The outgoing-arrow menus always list every transition. Arrows between side-by-side lanes run
through the gap between them, never behind another lane's cards.
Person stages carry a person mark and an orange stripe on their leading edge, the only colour with a
meaning of its own: a person may need to act there. `harness:go` opens only the breakdown and build
gates for a subtree; questions, landing approval and merging still need a person. Occupied person stages
also show how many nodes wait on a person.
Every stage shows its repository node count. Policy changes reshape the diagram, including
acceptance-test and change review, landing approval under `agent+human`, and publishing stages.
Opening the tab, selecting details and clearing a selection change only UI state: they neither
open gates nor append ledger events.

Select a node in **Work** to project Process for that node's effective review policy (including
its touched areas and changed files). Process marks its current stage with **Selected node** and a
dashed border, and shows the harness status and why it waits under **Selected node in Work**, below
any selection details. Only a stage you click gets the solid selection border, so the node's stage
never looks selected. An interrupted run stays at its original stage, marked **Interrupted**,
until another run starts. Clear the node selection to return to the repository-wide diagram.

The selected-node counters show failed attempts / `maxAttempts`, landing reworks / `maxReworks`,
and test-author and implementer runs since a person last acted / `maxAgentRuns`; verifier and
diagnoser runs do not consume that budget. Failed reviews are counted only for the current review
stage, against `review.maxRounds`. That stage's count starts over after a passing review,
`harness:retry`, `harness:replan`, a person moving the node back to specified, or a person answering
its questions. Reviews with no repeated findings and no increase in findings can converge beyond
the usual limit; the counter then shows the bounded allowance of up to **2 × maxRounds**.

Selecting a Process stage also filters **Work** to nodes currently in that stage; a Proven card
filters to its lane's node kind, e.g. **Stage: Proven (leaf)**. Ancestors stay
expanded for context and are labelled **Context**, but do not count as matches. **Clear stage filter**
restores the full tree. Filtering never clears a selected node: even a hidden selection remains
marked in Process. Node selection and the stage filter are shared window UI state in
`HarnessViewModel`, not ledger events or tracker commands.

## What changes compared to the simulator

| | Simulator | Real repo |
|---|---|---|
| Repo | Created by the harness, `Package.swift` generated | Exists. The harness never restructures it, so it must **discover** how it's built |
| Build and test | `swift test`, hard-coded | Commands from the repo config, e.g. `xcodebuild test -scheme App -destination 'platform=iOS Simulator,name=iPhone 14,OS=18.6'` |
| A leaf's tests | A new test target per leaf | Files in an **existing** test target: a ticket-named folder and suite by default, or a feature folder with a behaviour-named suite. `test.only` selects the suite; the protected-tests fingerprint covers the files recorded in the ledger (the ticket folder for older nodes without a record) |
| Components (touch set) | `Sources/<Component>` folders | Detected: Swift package targets, Xcode targets, or top-level folders; listed in the repo config |
| Agents | Scripted or Copilot CLI | Copilot CLI only. It already reads AGENTS.md and `.github/copilot-instructions.md` |
| Working copies | Harness-owned folder | Git worktrees **outside** the repo folder; your own checkout is never touched |
| Landing | Fast-forward the requirement branch | Fast-forward the requirement branch |
| Check duration | Seconds | Minutes. The landing queue is the bottleneck; acceptable for now |

A leaf's branch pre-check selects its recorded acceptance-test suite, or its legacy test target when
there is no record. If that selection runs no tests, the pre-check fails with
`no tests matched suite <Suite>`, even if the runner exits successfully. Swift Testing and XCTest counts
are considered together: a nonzero count from either means tests ran; unrecognized output is not treated
as zero. The leaf returns to Ready rather than entering the landing queue, its ticket gets the usual
own-mistake pre-check feedback, and the failure counts toward escalation.

### The Xcode project file

If the project uses explicit file references, every new file changes `project.pbxproj`. That makes it the
biggest merge hotspot in an Xcode repo (doc 08 §8). The scan checks for it and suggests fixes:
- **Folder-synchronized groups** (Xcode 16+): new files appear without project changes. Best fix.
- **A generated project** (XcodeGen, Tuist): the project file is generated, ideally not committed. The repo
  config then names the generate command, and the harness runs it before each check.
- Otherwise: a warning, and expect reworks on `project.pbxproj`.

### Integration children

The decomposer adds an **integration tests** child only when a parent's criteria include observations
that require two or more children working together. A breakdown may have at most one, always last,
with at least two ordinary siblings. Its criteria describe the combined behaviour in full rather than
repeating the ordinary children's criteria.

Before either its test author or implementer starts, it waits for **all other current children** of its
parent to be Proven, including a composite sibling's whole subtree. Its test-author worktree starts from
the current requirement branch, containing every sibling's landed changes, even if an older worktree
already existed. The tests exercise that real code together through public entry points; they may
already pass, and the author must not invent failing tests.

Its implementer may change its own touched components plus every sibling's, including all descendants
of composite siblings, to fix seams. Ordinary children's scopes stay unchanged, and other children's
acceptance tests remain read-only. The integration child's own predicted paths must cover plausible
seam fixes as well as its tests, so overlap booking can reserve the right paths.

It follows the normal leaf flow: acceptance tests, review, human build permission, implementation,
independent verification and landing. If the tests pass without implementation changes, the implementer
reports `alreadySatisfied`: the tests' commit is still verified and landed before the child becomes Proven.
The parent becomes Proven only after every child, including the integration child, is Proven.
There is no extra parent-level test stage.

### Leaf risk estimates

The decomposer estimates three signals for every leaf, including a ticket that needs no split:

| Signal | Low | Medium | High |
|---|---|---|---|
| Files touched | One file | 2–5 files, a directory prefix, or a glob within one component | More than five paths or paths spanning components |
| New dependency, contract, or public API | None | Any change is at least medium | High-risk change |
| Design ambiguity | None | One real choice | Open questions |

The harness checks the predicted paths against the leaf's touch set and uses the higher of its
files-touched result and the decomposer's estimate. A missing or unrecognized signal counts as high,
as does a missing path prediction. The highest of the three signals is the estimated tier.

Set minimum tiers for repository-relative paths in `.agentos/config.json`, for example
`"tiers": {"floors": {"Sources/AgentOSCore/**": "high", "Sources/UI/*.swift": "medium"}}`.
`*` does not cross directories; a `**` path segment matches zero or more directories or path
components. A leaf takes the highest floor matching any of its predicted paths, but a floor never
lowers its estimate. Built-in floors set a minimum of `medium` for paths matching the effective
protected paths (including any added by the repo) or `.agentos/**`. The Policy pane lists valid
configured floors with source `repo` and shows a blocker for each unknown tier name; that floor is
ignored without dropping the other entries.

On breakdown, the ledger records `leafTierRecorded` for each new leaf, including when the original
ticket becomes a leaf. The event stores the final tier, the unchanged estimated signals, and the
source (`floor` if the tier was raised, otherwise `estimate`).
The Ledger pane explains the estimate, and replay restores it without assigning tiers to old leaves.
Each new leaf ticket also gets a tier comment, for example
“🎚 Tier: low (1 file, no new contract, no open questions) → single-owner”.
It shows the estimate's signals, any floor that raised the tier, and the pipeline in effect.

Add `harness:tier-low`, `harness:tier-medium`, or `harness:tier-high` to a leaf ticket to override its
tier. The harness consumes the label and posts an updated comment identifying the person override
and the pipeline in effect. Before the first test-author or owner run, the selected tier takes
effect immediately, even if it is below a floor. After that run starts, the new tier is recorded
but does not take effect until the next accepted `harness:retest`; `harness:retry` does not apply it.
Tier labels do not open build gates or approve reviews. Disable any of these labels with
`signals.disable` in `.agentos/config.json` to have the harness reject it like any other disabled signal.

## Policy: two layers, shown with their source

Following doc 04 §8, the app's own **harness settings** (the Settings window) set the outer limits, and the
repo's **`.agentos/config.json`** may only choose within them or make them stricter. The repo config is
read from `main` only.

| Setting | Built-in harness default | Repo may |
|---|---|---|
| Landing target | Local requirement branch `agentos/<ticket key>` | No override; `landing.branch` is ignored with a warning |
| Push / open pull requests | Off; saved in Settings (only the harness may publish, never agents) | `pullRequests: false` disables it; `true` requires the harness setting to be on |
| Agent tools | Copilot CLI, with `git push`/`fetch`/`pull`/`remote`/`config`/`stash`, `gh` and network installs denied | Deny more |
| Agent models | Offered models, plus a default model per role (breakdown, acceptance tests, implementation); none = the CLI's default | Pick a model per role among the offered ones |
| Reasoning effort | A default effort per role (`copilot --reasoning-effort`; none = the CLI's default) and the highest effort a repo may choose (built-in `high`) | Pick an effort per role up to that cap, or up to the role's harness effort if higher |
| Review | `agent`; default reviewer (the first offered reviewer model that differs from the implementer's, else the agent CLI's default model), or a specific model/command | Tighten to `agent+human`, overall or per area; choose an offered reviewer model |
| Agent timeouts | Per role: 20 minutes, 10 for the diagnoser; the longest a repo may choose: 1 hour (at most 4) | Choose per role, longer or shorter, up to the longest allowed |
| Max attempts / reworks per leaf | 3 / 3 | Lower |
| Max parallel agents | 2 | Lower |
| Landing batch size | 4; 1 lands one at a time | Choose from 1 through the current harness setting |
| Avoid building overlapping work at the same time | On | Turn on, but not off |
| Guesswork | `assume and report`: carry on and post assumptions; a leaf whose work rests on assumptions waits for a person to see its acceptance tests before build, even under `harness:go`. Guesses about what users observe (what to check, which screen, which behaviour) always stop the node; guesses about implementation don't. Other levels: `ask` (assumptions are questions too), `autonomous` (assumptions are posted, nothing waits) | Choose a stricter level (`agents.guesswork`) |
| Pipeline | `relay` by default; select `single-owner` in Settings to allow it | Omit `agents.pipeline` to inherit the harness setting, or set it to `relay` to require relay. A request for `single-owner` is refused unless Settings already allows it |
| Agent guard | `enforce` keeps guard decisions unchanged; `warn` turns denials into warnings; `off` suppresses guard decisions | Choose the same or a stricter mode with `agents.guard` (`off` < `warn` < `enforce`) |
| Signals people may use (doc 05 §3) | All, including `harness:go` | Switch some off, e.g. `go` to force a breakdown review |
| Required checks | Build + the leaf's tests on branch; all tests at landing | Add more (lint, snapshot tests…) |
| Protected paths | Tests of proven leaves, `.agentos/`, AGENTS.md, CONTRIBUTING, CODEOWNERS, copilot-instructions | Add more |

The policy pane shows every effective value with its source (*harness*, *repo*). A repo value that tries to
loosen a limit becomes a blocker finding, not a silent override, and the harness's value applies.
The retired `landing.branch` key has no effect, even when it names the default branch.
Disabling a signal the harness doesn't know is a warning.

### Run configuration records

Each agent run records its configuration in the ledger alongside its start: the harness build, the
effective policy affecting agent work (without tokens, account names or other secrets), role, model,
reasoning effort, agent runtime name and version, and the effective pipeline variant (`relay` or
`single-owner`, `relay` by default). Runs on a leaf, including its reviews and checks, record that
leaf's pipeline and its recorded tier. If the leaf has no tier, the tier key is omitted and the same
configuration parts produce the same fingerprint as before. A SHA-256 fingerprint of these parts,
encoded as canonical JSON with sorted keys, identifies matching configurations.

The app and `agentos` builds stamp the harness's source commit and mark it **modified** if that working copy has
uncommitted changes, including untracked files. This is the harness build, not the repository the agent
works on. Without a stamp, as in tests or builds from a copy without git (like the baseline check's copy
of `main`), the build is **unknown**. When building `agentos` with SwiftPM's legacy native build system,
pass `--disable-build-manifest-caching` so it reruns the stamp even when it can reuse the build plan.
A real-repo Copilot session reads `copilot --version` once and records runtime `copilot` with that version
for its runs; a failed command or output without a version records **unknown** instead.
Claude Code records `claude-code`, the version detected with `claude --version`, the model the run
actually used when reported, and the effort that applied (or **default** when not applied).

Use the records to compare runs only when their configurations are known, and to measure harness
changes rather than guess what differed. Matching fingerprints identify matching recorded parts;
unknown builds or versions, and modified builds without an exact saved working copy, do not establish
identical harnesses. Runs in older ledgers have no configuration record.

### Jobs, claims and results

A **job** describes one agent role or check (leaf check, baseline, landing check or final verification).
It identifies the run and, when applicable, its work node, and records the starting commit, runner
requirements and effective-policy fingerprint. When the harness issues a job, it records the job and its
exclusive **claim** together in one ledger event. The claim names the runner authorized to report back.

Every agent role runs as a claimed job on the local runner: the decomposer (including previews),
test author, implementer, owner, each reviewer, diagnoser, and lesson writer. The harness issues the
job and claim in the same ledger write as the run start, before invoking the agent, and accepts its
result before recording the role's outcome. A stopped agent job closes its claim without accepting a
result. After a restart, an interrupted local run with an open claim finishes as
`abandoned: claim expired (harness restarted)`; the harness closes the claim and refuses late results.

A **result** reports the outcome, output, commit references, and evidence file references with checksums.
The harness accepts it only if the contract version is supported and the job, claim and runner match
an open claim. Closing a claim without a result prevents a late report from being accepted. If the
runner resends an identical accepted result, the harness returns the original acknowledgement without
adding another ledger event.

The ledger pane shows the job, run, role or check, runner identity and short starting commit on the
issued and accepted rows. The accepted row also shows the actual tool and runtime versions the runner
reported, which may differ from the job's requirements. Runs recorded without job events have no job
or runner metadata from this contract.

### Final requirement verification

Whenever a composite becomes proven, the harness posts one cost comment on its ticket after
**✅ Proven**. Linked leaves appear in depth-first current breakdown order, each with its recorded
run costs by unit. **Breakdown** sums recorded costs on that composite and all nested composites;
**Total** adds those amounts to the leaf costs in the same units. Amounts are comma-separated, for
example `1.5 AI credits, 0.42 USD`. Failed and retried runs and earlier runs of retained
nodes count; nodes removed by replanning do not. Later rounds and ledger replay do not repost the
comment, but a new transition to proven after replanning posts a fresh summary.

If a leaf has runs without reported usage, its cost row ends with `(N runs without a reported cost)`
(or `(1 run without a reported cost)`). **Breakdown** uses the same marker for unreported runs on
the composite and its nested composites. When any row has missing costs, the total is a lower bound,
for example `Total: at least 4.5 AI credits`. Explicitly reported zero counts as a known cost;
when every run reports usage, neither the markers nor `at least` appear. The Process pane's selected
node details show that node's recorded amounts by unit, with the same missing-run marker.

After the last leaf is proven, the harness checks a disposable checkout of the requirement branch tip:
After the last leaf is proven, and once the step that marked the requirement proven has finished, the harness checks a disposable checkout of the requirement branch tip:
the full test command (no leaf-suite filter) and all configured checks, including build preparation.
The requirement's ledger records the result, commit, full log artifact and SHA-256. A prior leaf landing
check does not replace this check. Completed verification survives a restart without rerunning. While it
runs before a pull request is opened, the requirement is **In progress** and the check is listed with
the running agents. An open pull request keeps the ticket **In review** during verification.

A failed check runs once more in full, as a landing's does, after every other agent and preview has finished
and with none starting meanwhile: other agents' builds and tests may be what failed it. The evidence keeps both
logs. Only a second failure counts.

Failure or interruption waits for a person; no agent rework or automatic retry starts. Fix the problem
and add `harness:retry` to the requirement ticket to run final verification again. With **Push / open pull
requests** off, passing verification leaves the branch local and the requirement **In review**, until a
person merges its tip into `main`. The harness detects that merge and marks it **Done**.

With publishing on, passing final verification pushes `agentos/<ticket key>` to `origin` and opens one
pull request into `main`. Later catch-ups and landings push new tips and update that same pull request,
including across restarts. Only requirement branches are pushed, never with force; the harness does not
push tags or leaf branches and never merges a pull request. Pushes sign in to GitHub as the same account as
the harness's GitHub API calls: the *GitHub account* in Settings (`--github-account` for `agentos work`), or
`gh`'s active login without one. The harness runs `git` with github.com's credential helpers replaced by
`gh auth git-credential` for that one command, so a keychain entry for another account doesn't decide who
pushes; the token is never written to the ledger, logs or messages, and agents never get it. Without `gh`,
git signs in with its own credential helpers. An SSH remote (`git@github.com:…`) signs in with your SSH key
instead, whichever account that belongs to; use an `https://` remote for pushes as the configured account. A
push refused for lack of access (`403`) means that account
can't write to `origin`: choose an account that can in Settings (sign it in with `gh auth login`), then add
`harness:retry`.

With **Push / open pull requests** on, each round starts by fetching the default branch from `origin`,
before reading ticket signals. The main baseline, requirement catch-up, cross-requirement dependency
checks, merge detection and new requirement branches all use that fetched **`origin/<default branch>`**
commit. A requirement merged on origin is detected as **Done** and unblocks its dependants without you
pulling. Fetching never moves your local default branch, changes your checked-out branch, index or files,
or interrupts an agent already running in its leaf checkout.

While **Run** is on, the app keeps the Mac from going to sleep when idle (agents left without a network
connection stall). After **Pause** or a single **Step** it keeps doing so until the round and every agent it
started have finished; `agentos work` does the same while it runs. Closing the lid or choosing Sleep still
sleeps it.

When a round has to stop the harness (a safe stop), **Run** turns off. The reason is recorded in the ledger
and shown as **Run stopped: …** under **Needs attention**, also after a restart, until a round runs without
stopping. A broken ledger chain is the exception: no more records can be added to it, so the reason is shown
for this session only, and **Run** and **Run baseline, then Run** stay blocked until the chain is repaired. The
latest stop of this session is shown before an older recorded one.

A repo can be open in only one AgentOS window at a time: the first window takes a lock on the repo's storage
(`harness.lock`). Another window or app instance opening the same repo shows "This repo is open in another
AgentOS window or app" under the scan findings and can't run; close the repo there, then rescan. `agentos work`
takes the same lock and exits while a window has the repo open. (Two
harnesses writing to one ledger fork its chain.) The lock is released when the window closes or the app quits,
also after a crash.

**One harness per repo.** The same holds across Macs: with GitHub Issues as the tracker, only one harness runs
a repo at a time, even when several Macs have it open with the same GitHub account. Each Mac keeps its own
ledger, so two harnesses running one repo would both pick up the same `harness:go`, and neither would see the
other's work, dependencies, or budgets. Before its first round, a harness takes the repo's lease: the ref
`refs/agentos/lease` on `origin`, a commit naming the harness (`harness-id` in its storage) and its Mac, pushed
with `--force-with-lease` (signed in as the harness's GitHub account, like requirement pushes), so only one of
two harnesses taking it at once gets it. The harness renews the lease
every 3 minutes while it runs, also while its agents finish after **Pause**, and gives it back when nothing
runs any more or the window closes. A lease not renewed for 15 minutes (the Mac slept or was switched off) may
be taken by another harness. Expiry compares the lease's time with the other Mac's clock, so it assumes the
Macs' clocks agree to within a few minutes (macOS sets them from the network).

When another Mac holds the lease, **Run** stops with "The harness on *Mac* runs this repo (it renewed its lease
at *time*). One harness runs a repo at a time: take over Run only if that Mac no longer does." This stop isn't
recorded in the ledger. **Take over Run…** under it takes the lease at once, after confirmation: the other
harness stops at its next renewal (within 3 minutes), agents already running there finish there, and its
ledger, with the work it recorded, stays on that Mac. If the remote can't be reached, the round does nothing and
says why, and the next round tries again. Without GitHub Issues or an `origin` remote there's no lease. This
keeps two Macs from working on one repo; working from several Macs on shared state needs one harness serving
them (phase 11).

**Moving to another Mac.** A repo's harness (its ledger, evidence, local tracker tickets, harness branches and
leaves' working copies) can move to a Mac that wasn't restored from this one, with the repo cloned into any
folder there. In the app, with the repo's window in front: **File → Export Harness to Another Mac…** on the old
Mac, then **File → Import Harness from Another Mac…** on the new one (into the window in front, or a clone you
choose, which then opens). The window stops Run and lets go of the repo's storage while the command runs, and
refuses while agents or the baseline are running; a sheet with a spinner shows until the move is done, which can
take minutes. Or, with AgentOS quit (or the repo's window closed) on both
Macs:

```
old Mac:  agentos move export [<clone>] --to <folder>
new Mac:  agentos move import <folder>/<repo>-<id>.agentos-move [<clone>]
```

Export first checks that every leaf's working copy has nothing that wouldn't move (uncommitted or untracked
changes, a merge or rebase under way, commits no harness branch or remote-tracking branch holds), then seals this Mac's ledger with a
`harnessMoveSealed` event of yours: from then on this Mac records nothing for the repo and its window says the
harness moved. It writes a move folder: `manifest.json` (the move, the repo's first commit and remote, the seal's
position and hash, every file's size and SHA-256, the refs, where each leaf started, the working copies), the
ledger as it is, `tracker.json`, `artifacts/`, and `refs.bundle` (a git bundle of `refs/heads/agentos/*` and
`refs/agentos/keeping/*`, plus the commit of each detached working copy, since the new clone may not get it
from `origin`). It also records the move as pending on `origin` (`refs/agentos/moves/<move>`).

Import checks the folder (only listed files, apart from `.DS_Store` and `._*` files macOS adds, which are
ignored and never imported or exported; no links; sizes and hashes match), that the ledger's chain is intact
and ends with the seal, and that the clone has the same first commit and `origin`. It refuses a clone whose
harness already has work on this Mac (an earlier ledger without work is kept beside the new one as
`ledger.before-move-<id>.jsonl`; differing tickets likewise as `tracker.before-move-<id>.json`) and refs,
working-copy folders or evidence files in the way. Then it writes `move-in.json` (the move and this Mac's harness
id) in the repo's storage, claims the move on `origin` with `--force-with-lease`, so only one Mac can bring a
move in, and only after that installs the evidence, the refs (each leaf branch started again at its recorded
starting commit, so landing finds it), the working copies and the ledger, and records `harnessMoveImported` with the new storage folder and harness id.
Paths the ledger recorded under the old Mac's storage folder (check logs, screenshots) open from the new one.
Both commands need `origin`; nothing is decided without it.

Not moved: the baseline (run it again on the new Mac), harness settings (set them again), snapshots, trash and
caches. Run either one again after an interruption: export reuses or rewrites the folder for the same
move. While `move-in.json` is there, neither the app nor `agentos work` runs the repo; running the same import
again finishes it (a leaf branch still at its start, a working copy git didn't finish and set-asides are done
again; a working copy that was here before the import is never removed, and the import stops if it has
changes) and removes the file. A file whose import never claimed its move is dropped when you import any folder
of it again; if `origin` answers that the move isn't this Mac's, the file is removed and nothing of the move was
installed. A sealed Mac can't be unsealed: if the folder is lost, export again on
the old Mac. The old Mac's lease is released when its harness stops; if it was still held, the new Mac's first
round waits until it expires (15 minutes) or you take over Run.

If the ledger's chain is broken anyway (for example, by two writers before this lock existed), or a line can't be
read, the **Ledger** pane offers **Cut back to intact part…**. After confirmation, the harness stops, keeps the
records up to the first break, moves every later line unchanged to `ledger.removed-<date>.jsonl` beside the
ledger, records the cut as your event, and rescans. Nothing is deleted, but the harness no longer knows what the
moved lines recorded: rerun the baseline, and check the moved file for agent runs or decisions you may want to
redo. GitHub observations remembered from the old ledger are not written back.

If fetching fails (for example, offline or authentication rejected), **Needs attention** shows the git
error and explains that the **last fetched commit** is used. The round continues using that commit,
retries fetching on the next round, and clears the warning after a successful fetch. If there is no
previously fetched default commit, the round stops and asks you to restore origin access instead of
silently using a different branch. With publishing off, nothing is fetched: the local default branch
remains the source for the baseline, catch-up, dependencies, merge detection and new branches.

The description carries the requirement and breakdown, acceptance criteria with their reported proving
tests, and each check's result, commit, summary and failing tests. Evidence stays local: artifact file names
and SHA-256 hashes identify it, with nothing uploaded. GitHub Issues tickets also get `Closes #<number>`.
GitHub limits a description to 65,536 characters: long summaries are cut (the evidence file has all of
it), and when the checks still don't fit, the oldest attempts are left out first, with a note. Final
verification and the latest result of each check always stay.
Each push and the pull request number and URL are recorded in the ledger. A push or publication error
waits without automatic retries or agent rework: its error appears in a ticket comment and **Needs
attention**. Fix it and add `harness:retry` to push again and open or update the same pull request, including
when GitHub created it but its response was lost. Once `harness:retry` is accepted, the error leaves
**Needs attention** and the ticket no longer shows *Needs input* while the harness verifies and publishes
again; a new failure brings it back.

With publishing on, every requirement commit the harness successfully pushes gets the GitHub commit
status **`agentos/verified`**, posted to `POST repos/{owner}/{repo}/statuses/{sha}`. Its state describes
final requirement verification of that exact commit, never a leaf check or a different branch tip:

| State | Description |
|---|---|
| `pending` | `Waiting for final verification`, when that commit has no recorded final result |
| `pending` | `Final verification running`, before checks start on that commit |
| `success` | `Final verification passed` |
| `failure` | The start of the verification summary, at most 140 characters; longer summaries end with `…` |

If the final result already exists at push time, the harness posts that result instead of `pending`.
A later result updates its own pushed commit even if the branch has moved. No status is posted on a
commit the harness did not push, or while publishing is off.

After catch-up merges main, a later leaf lands, or a person commits to a published requirement branch
(including resolving a catch-up conflict), the harness pushes the new tip in that round and posts
`pending` without requiring a signal. It runs full final verification on that exact checkout commit.
Only one final verification runs at a time: requirements with pull requests go first in ascending pull
request number, then requirements without a pull request in creation order. An unchanged tip with a
recorded final result is not checked again. A failure waits for a person, with **Needs attention** and a
ticket comment, never agent rework; `harness:retry` verifies the current tip again. A new tip without a
result is verified automatically even after a failure.

If main moves during verification, the harness still records and posts the result for the commit it
checked. The next round catches the requirement branch up with main and verifies the new tip.

Each successful status post records its commit and state in the ledger; recorded commit/state pairs
are not posted again when nothing changes. A human retry posts a new pending/running lifecycle and result.
After a restart, missing statuses are recovered from pushed commits and recorded
final results without rerunning verification or repushing the branch. A failed status post shows its
error in **Needs attention** until posting succeeds and is retried automatically next round, at most
once per round, without `harness:retry`. It does not block updating the pull request, change the ticket's
status, or start agent rework. This automatic retry is separate from push/publication failures above.

The requirement's ticket follows its pull request: **In review** while open, **Done** when merged,
and **Needs input** when closed without merging. These statuses appear in ticket labels and comments,
and in the board's status field when `tracker.project` is configured, using `tracker.project.statusMap`.
A close posts the pull request link and waits for a person: `harness:retry` pushes the branch again and
reopens that same pull request, never a replacement. Opening, closing, reopening and merging are durable
ledger events. After a merge, `harness:retry` and other build signals are refused with the merged pull
request link and instructions to open a follow-up ticket.

In the app, the **work tree** row and **Tracker pane** add the open pull request number and its
verification state: `In review · #110 verified`, `In review · #110 waiting for verification (2nd)`,
`In review · #110 verifying`, or `In review · #110 verification failed`. Verified and failed results
describe the current requirement branch tip; a new tip waits for verification. Waiting positions
count only eligible waiting open pull requests, in ascending pull request number, with the next shown
as `1st`. Closed tickets, unfinished requirements, catch-up conflicts and old pull requests without a
published commit are not in that queue until eligible for verification (an explicit verification
retry can recover an old pull request).
The suffix is app-only: ticket labels and the Projects board stay **In review** through verification.
Other blockers retain their usual status, such as **Needs human** for a catch-up conflict or
**Needs input** for failed publication; verification detail never hides those statuses or counts
these rows in the displayed queue. This app display does not change the reconciler's verification
schedule: flags and publication failures do not themselves prevent an initial verification or an
explicit verification retry.
Merged and closed pull requests show plain **Done** and **Needs input**, without a pull request suffix.

**Show Done and closed items** in the work tree and **Show Done items** in the tracker start off.
With the work-tree toggle off, requirements with open pull requests stay
visible even when all their leaves are proven. It hides merged and closed requirements, and any
requirement whose status is **Done**, even if it still has attention entries. Other unfinished
requirements needing a person remain visible. Turning the toggle on shows all requirements.

Select a requirement with a pull request to see its **Pull request** details section. Its **#number**
is a link to the recorded GitHub URL. Labelled rows show the **Last pushed commit**, that exact commit's
**agentos/verified** state (**Pending**, **Success**, **Failure**, or **Not posted**), the **Last verified
commit** with **Passed** or **Failed**, and whether the branch **Contains latest main** (**Yes**, **No**,
or **Unknown** when no current observation exists). The last completed verification stays visible while
another runs; it need not describe the last pushed commit. **Last catch-up** shows this requirement's
latest caught-up main commit and recorded time. **Verification queue** shows its one-based position,
or **Not waiting**. Requirements without a pull request have no such section.

Below **Running now**, **Running agents** also shows **Waiting for final verification**, even when
no agent is running. Rows follow the shared verification queue: eligible pull requests in ascending
number, then unpublished requirements in creation order. Each shows its ticket, its own pull request
number when present, and numeric position. Completed, currently verifying, closed, merged or blocked
requirements are not waiting.

### One-time GitHub branch protection setup

A person, not the harness or its agents, must protect the repository's default branch. In GitHub's
branch protection settings (or an equivalent branch ruleset), require the status check
**`agentos/verified`** and enable **Require branches to be up to date before merging**. Together these
prevent merging a pull request until the harness has verified its commit against the latest main.
No GitHub Actions workflow or GitHub merge queue is needed.

For example, after authenticating `gh` with an account allowed to manage repository protection, run:

```sh
gh api --method PUT repos/OWNER/REPO/branches/DEFAULT_BRANCH/protection --input - <<'JSON'
{
  "required_status_checks": {
    "strict": true,
    "contexts": ["agentos/verified"]
  },
  "enforce_admins": false,
  "required_pull_request_reviews": null,
  "restrictions": null
}
JSON
```

Replace `OWNER`, `REPO` and `DEFAULT_BRANCH` with your repository and default branch (usually `main`).
This PUT sets branch protection, so first review existing protection and preserve any other required
checks, review requirements or restrictions rather than replacing them with this minimal example.
GitHub administrators **can bypass** this configuration because `enforce_admins` is false; rulesets can
also grant bypass permissions. Do not bypass it for ordinary merges. To apply protection to admins too,
use `enforce_admins: true` and review any ruleset bypass list. Availability depends on GitHub's plan and
repository visibility.

The optional boolean `pullRequests` repo key inherits the saved harness setting when absent. `false`
switches publishing off for the repo. `true` while the harness setting is off has no effect and adds a
`config.policy` readiness blocker; remove the key, set it to `false`, or enable publishing in Settings.

**Avoid building overlapping work at the same time** is a Settings toggle, on by default even for older saved
settings. A repo may turn it on with `limits.avoidOverlappingWork: true`, but cannot turn it off when the
harness has it on. The effective policy carries this choice to the reconciler. The Policy pane shows
**On** or **Off** with source *repo* for explicit `true`, and *harness* otherwise. A refused `false`
keeps **On** with `repo asked for false: refused` and a `config.policy` readiness blocker.
Remove `limits.avoidOverlappingWork` or set it to `true` to clear that blocker.

With overlap avoidance on, a ready leaf is held while its predicted repository-relative paths overlap
work that is building, being checked, in review (including human review), or landing. When requirements
have their own branches, only work within the same top-level requirement can hold the leaf. Workspaces
with a shared landing branch still hold overlapping work across requirements. Conflicts between
separate requirement branches are handled when those branches catch up with `main`.

The comparison uses the in-progress node's actual changed files once its implementer has submitted work,
and its predicted paths otherwise. The whole branch diff is recorded in the ledger at submission and replaces predictions,
including when the diff is empty (which holds no other work). A reset for rework clears that recorded diff
until the next submission. Paths overlap when they name the same file or one is a directory prefix of the
other, on whole path components. If either node has no paths (except a known empty actual diff), the
harness compares their touch-set component names instead; without shared components there is no hold.
Unrelated ready leaves can still start.

When a landing rebase conflicts, conflicting files not already covered by the leaf's predictions are
appended to them, even if it had no predictions before. The ledger records the added files, so they
survive replay and appear in the work pane's **Paths** row. Rework uses these expanded predictions to
avoid overlapping work again. A conflict with no named files leaves predictions unchanged.

A held leaf stays **Ready**, with no human-attention flag. Its ticket gets one comment naming the node
it waits for and all overlapping paths, or shared components for the touch-set fallback.
The same explanation appears in the work pane: the leaf starts by itself once the other node lands or
stops being in progress (escalated, needs input, replanned, or its ticket closed); nothing needs to be done.
An unchanged hold is not commented again in later rounds or after restarting the harness. A different
blocking node or different overlaps gets a new explanation. Hold starts and ends, including the blocker
and paths or components, are recorded in the ledger. The pane's explanation disappears when the hold
ends, the leaf starts, or it is no longer eligible to build.

**Detect models** (Settings › Agents) asks the Copilot CLI which models your account offers and which reasoning
efforts each supports. It talks to `copilot --acp` (the Agent Client Protocol): one session in an empty temporary
folder, switched through each model to read its efforts, with no prompt, so no model runs. The CLI keeps that
empty session in its history. You tick which models to offer to agents and reviewers; nothing is saved until you
press Save, and offered models stay offered. A failed or timed-out detection says why and changes nothing; so does
cancelling it, or closing Settings while it runs, which stops the CLI. The CLI's own requests during detection (such
as asking permission) are declined. After
that:
- Settings flags offered models that weren't detected as possibly unavailable, without removing them.
- Each role's effort picker offers only the levels its model supports; the default-model choice names the CLI's
  default seen when detecting (a repository default in a trusted folder may differ).
- The policy pane shows when models were last detected, notes a role whose model wasn't detected, and notes an
  effort the role's model doesn't support (the run then falls back to the CLI's default effort).

Models change with the account and the CLI, so detection is a guide: runs still fall back when a model or effort
isn't available.

The repo config is the manifest from doc 01 in a simple form. It's JSON, so the app needs no extra parser;
unknown keys are reported as likely typos. For an iOS app:

```json
{
  "build": { "prepare": "xcodegen generate" },
  "test": {
    "command": "xcodebuild test -scheme App -destination 'platform=iOS Simulator,name=iPhone 14,OS=18.6'",
    "only": "-only-testing:AppTests/{suite}"
  },
  "checks": [{ "name": "lint", "command": "swiftlint --strict" }],
  "leafTests": { "target": "AppTests", "folder": "AppTests/Acceptance" },
  "components": ["App/Features/Weather", "App/Services", "Packages/Networking"],
  "signals": { "disable": ["go"] },
  "limits": { "maxAttempts": 2 },
  "review": { "level": "agent", "areas": { "App/Features/Weather": "agent+human" },
              "instructions": ".agentos/review.md", "maxRounds": 2 },
  "agents": { "deny": ["rm -rf"], "models": { "implementer": "claude-sonnet-4.5" } },
  "protectedPaths": ["App/Secrets/"],
  "tracker": { "type": "github-issues", "repo": "owner/name",
               "project": { "owner": "owner", "number": 1, "statusMap": { "Landing": "Done" } } }
}
```

Only `test.command` is required to scan and run the baseline; agents also need `leafTests` (where a leaf's
acceptance tests go; missing = blocker) and should have `test.only` (missing = warning: every leaf then runs
all tests). Checks run in order (prepare, build, test, then `checks`) with `/bin/sh -c`
from the repo's top folder, and stop at the first failure. `test.only` selects a leaf's own suite;
the extra checks run at landing.

For SwiftPM, use `"only": "--filter {suiteRegex}"`. `{suiteRegex}` becomes the regex-escaped suite
name with suite boundaries, as a single-quoted shell argument: suite `GH_4_2Tests` produces
`--filter '\.GH_4_2Tests(/|$)'`. SwiftPM identifiers are `Module.Suite/test()` or `Module.Suite`,
so this selects exactly that suite. The generated agent instructions explain the same replacement.

`{suite}` still becomes the bare suite name, for example in `-only-testing:AppTests/{suite}`.
Using it with SwiftPM's `--filter` is unsafe because the filter is an unanchored regex:
`TestFeedbackTests` also matches `AcceptanceTestFeedbackTests`, and regex metacharacters in a suite
name can match other names. The readiness scan warns under `config.leafTests` whenever `test.only`
contains both `--filter` and `{suite}`, suggesting `{suiteRegex}` instead. It does not issue this
warning for `{suiteRegex}` alone or `{suite}` without `--filter`. New SwiftPM config drafts use
`--filter {suiteRegex}`.

### Repo config reference

Add a top-level `"$schema"` to `.agentos/config.json` to use
[`agentos-config.schema.json`](agentos-config.schema.json). Keep your existing settings; in this
abbreviated example for this repository, the path is relative to the config file:

```json
{
  "$schema": "../AgentOS/HarnessApp/docs/agentos-config.schema.json",
  "test": { "command": "cd AgentOS/HarnessApp/AgentOSKit && swift test --build-system native" }
}
```

In another repository, point to a local copy or a URL for the schema. VS Code uses it to complete
keys and allowed values, show descriptions on hover, and flag invalid entries as you type. AgentOS
ignores `"$schema"`; the readiness scan still checks repo-specific requirements and current harness
settings that the schema cannot check.

Before merging, run `agentos scan <repo> --config <file>` (for example, with the checkout's
`.agentos/config.json` as `<file>`). This checks that file in place of the default branch's committed
config. The `Checked against:` line names the settings used for policy findings: the app's saved
Settings if readable, or built-in harness defaults otherwise. It writes nothing to the repo, ledger, or
harness storage. The baseline is reported only as info (`Baseline not checked for a trial config`);
use `agentos baseline <repo> --config <file>` to run the configured checks. The scan exits 1 if any
finding is a blocker, or 0 otherwise, so it can be used in a pre-merge script. Without `--config`, the
scan ignores uncommitted edits to the config.

These are the supported `.agentos/config.json` paths, including container objects. Defaults below
distinguish **built-in** defaults from the **current harness settings** in Settings: changing Settings
changes the limits a repo may choose. Omitted agent models inherit per role; when no concrete model
is configured, Copilot CLI chooses its own default. Display titles are not config tokens:
**assume and report** must be written as `assume-and-report`.

| Config path | Accepted type / values | Omission default / required status | Harness restriction |
|---|---|---|---|
| `$schema` | String: JSON Schema path or URL for editor completion and validation | No schema association | Ignored by the harness |
| `build` | Object containing optional prepare and build commands | No build steps | None beyond command safety below |
| `build.prepare` | String: shell command to prepare or generate the project | No prepare command | Runs before build, test and checks; failure stops the check run. Tracked files that the prepare step or any check changes are put back afterwards, and the check log names them. Files changed before the checks started are left alone. Commit generated files as the generator writes them, so this stays rare |
| `build.command` | String: shell command to build the repo | No separate build command | Runs after prepare, before test; failure stops the check run |
| `test` | Object containing the test command and optional suite selector | Required | Must supply `test.command` |
| `test.command` | String: shell command to run the full test suite | Required, including for the baseline | Must succeed; cannot replace required harness safety checks |
| `test.only` | String: suffix appended to the test command; `{suite}` is the bare leaf suite name, `{suiteRegex}` is its escaped, anchored regex as a single-quoted shell argument | All tests run for each leaf; missing selector produces a warning | Use `--filter {suiteRegex}` for SwiftPM; `--filter` with `{suite}` produces a `config.leafTests` warning. Full tests still run at landing |
| `checks` | Array of check objects, each with a name and command | Empty list; no extra checks | Adds required landing checks; does not replace tests or harness safety checks |
| `checks[].name` | String: human-readable check name | Required for each check object | None; identifies the check in evidence |
| `checks[].command` | String: shell command for the check | Required for each check object | Runs after tests, in array order; failure stops the check run |
| `leafTests` | Object naming the existing acceptance-test target and folder | Missing is a blocker for agents; not required for baseline alone | Agents need an existing test target; the harness does not restructure the repo |
| `leafTests.target` | String: existing acceptance-test target name | Required when `leafTests` is present | Must identify the target leaves add their tests to |
| `leafTests.folder` | String: repository-relative path to the acceptance-test area | Required when `leafTests` is present | Holds ticket-named subfolders or shared feature folders; approved tests are protected |
| `leafTests.layout` | String: `"ticket"` or `"feature"` | Harness default `"ticket"` | Chosen once per node. Any other value is a `config.leafTests.layout` readiness blocker naming the invalid value and both allowed values; the effective layout stays `"ticket"` |
| `leafTests.updatable` | Array of repository-relative folders holding other existing tests (say, other test targets) | Only `leafTests.folder` | Where the test author may update other work's tests a criterion deliberately changes or a person approved for this ticket; nobody else may change tests there. The repo's top folder, absolute paths and `..` are ignored |
| `components` | Array of strings naming source components or repository paths for touch sets | Empty component list | None; declares existing components available to breakdown |
| `landing` | Retired landing configuration object | Requirement-scoped branches | Remove this obsolete object |
| `landing.branch` | String branch name; ignored, with no effect | Always `agentos/<ticket key>` | A warning says the key is ignored and its value has no effect; remove it |
| `pullRequests` | Boolean: allow pushing and opening pull requests | Inherit the harness setting; built-in `false` | A repo may switch it off, not on; `true` is a `config.policy` blocker when the harness setting is off |
| `signals` | Object containing disabled signal tokens | Inherit the harness's offered signals | May only disable signals, not enable ones the harness switched off |
| `signals.disable` | Array of signal-token strings, such as `go` or `harness:go`; multiple tokens allowed | Empty list; inherit harness signals | Only removes signals from the harness's offered set; unknown tokens produce a warning |
| `limits` | Object containing optional integer limits and overlap protection | Inherit current harness limits | Repo limits may only tighten the harness settings |
| `limits.maxAttempts` | Integer: maximum attempts per leaf | Inherit harness setting; built-in 3 | At least 1 and at most the current harness setting |
| `limits.maxReworks` | Integer: maximum reworks per leaf | Inherit harness setting; built-in 3 | At least 1 and at most the current harness setting |
| `limits.maxAgentRuns` | Integer: test-author and implementer runs per ticket since a person last acted on it | Inherit harness setting; built-in 12 | At least 1 and at most the current harness setting; any human action on the ticket starts a new budget |
| `limits.maxParallelAgents` | Integer: maximum concurrent harness-started agents | Inherit harness setting; built-in 2 | At least 1 and at most the current harness setting; does not count agents' sub-agents |
| `limits.landingBatchSize` | Integer: maximum nodes checked together in a landing batch | Inherit harness setting; built-in 4 | At least 1 and at most the current harness setting; 1 lands one at a time. Invalid or larger values are `config.policy` blockers; the harness value applies |
| `limits.avoidOverlappingWork` | Boolean: avoid building overlapping work at the same time | Inherit harness setting; built-in `true` | A repo may turn it on, not off; `false` is refused when the harness has it on |
| `agents` | Object containing agent policy and context options | Inherit harness agent policy and default context | May only tighten policy |
| `agents.runtime` | String: `copilot` or `claude-code` | `copilot` | Any other value, including an empty string, blocks readiness. **Policy** shows the effective runtime, its source and any refusal |
| `agents.deny` | Array of strings naming additional denied tools or commands | No additions to the harness deny list | Additive union with harness denials; cannot remove them |
| `agents.models` | Object with optional role-specific model identifiers | Defaults for the chosen runtime | See [Agent runtime](#agent-runtime) |
| `agents.models.decomposer` | String: model for breakdown | Copilot harness model or CLI default; Claude `sonnet` | Copilot: choose an offered model. Claude: choose a Claude alias or ID |
| `agents.models.testAuthor` | String: model for acceptance tests | Copilot harness model or CLI default; Claude `sonnet` | Copilot: choose an offered model. Claude: choose a Claude alias or ID |
| `agents.models.implementer` | String: model for implementation (also single-owner) | Copilot harness model or CLI default; Claude `opus` | Copilot: choose an offered model. Claude: choose a Claude alias or ID |
| `agents.efforts` | Object with optional role-specific (`decomposer`, `testAuthor`, `implementer`) reasoning efforts: `none`, `minimal`, `low`, `medium`, `high`, `xhigh` or `max` | Inherit each role's harness effort, otherwise the CLI default | At most the harness's cap, or the role's harness effort if higher; unknown levels are refused. A model that doesn't support the level runs with the CLI's default effort, noted in the agent log. Higher effort takes longer: raise the role's timeout too |
| `agents.efforts.decomposer` | String: reasoning effort for the breakdown role | Inherit harness breakdown effort; otherwise CLI default | At most the harness's cap, or the role's harness effort if higher |
| `agents.efforts.testAuthor` | String: reasoning effort for the acceptance-test role | Inherit harness test-author effort; otherwise CLI default | At most the harness's cap, or the role's harness effort if higher |
| `agents.efforts.implementer` | String: reasoning effort for the implementation role | Inherit harness implementer effort; otherwise CLI default | At most the harness's cap, or the role's harness effort if higher |
| `agents.timeouts` | Object from agent role (`decomposer`, `testAuthor`, `implementer`, `reviewer`, `diagnoser`) to seconds | Each role's harness timeout; built-in 1200 for each role, 600 for the diagnoser | 60 seconds to the harness's longest timeout (built-in 3600); may raise as well as lower the harness's value; unknown roles and values out of range are refused, and that role keeps the harness's timeout |
| `agents.guesswork` | String: `ask`, `assume-and-report`, or `autonomous` | Inherit harness setting; built-in `assume-and-report` | Same or stricter than current harness setting; strictest to loosest: `ask`, `assume-and-report`, `autonomous` |
| `agents.pipeline` | String: `relay` or `single-owner` | Inherit harness setting; built-in `relay` | `relay` always applies when requested. A `single-owner` request is refused unless the harness already allows it. Refused or unknown values are blockers; the harness setting still applies |
| `agents.guard` | String: `off`, `warn`, or `enforce` | Inherit harness setting; built-in `enforce` | The same or a stricter mode (`off` < `warn` < `enforce`) applies with source `repo` in the Policy pane. A looser or unknown value is a `config.policy` blocker; the harness value still applies |
| `agents.context` | Array of repository-relative tracked file paths or globs; only tracked matches are read | `["README.md", "AGENTS.md"]` | None beyond tracked-file selection; explicit list replaces default context, and an empty list selects none |
| `protectedPaths` | Array of strings: additional protected file paths, folder prefixes or globs | No additions to harness protected paths | Additive union; cannot remove harness protection or approved leaf-test protection |
| `tiers` | Object configuring leaf tier floors and pipelines | Built-in floors and the effective `agents.pipeline` | Add path-specific minimum tiers or choose a pipeline by tier |
| `tiers.floors` | Object mapping repository-relative path globs to `low`, `medium`, or `high` | `medium` for effective protected paths and `.agentos/**` | May raise, never lower, the estimated tier; unknown tier names are blockers and those entries are ignored |
| `tiers.pipeline` | Object mapping `low`, `medium`, or `high` to `relay` or `single-owner` | With a `tiers.pipeline` mapping, omitted entries use `relay`; without that mapping, leaves still use `agents.pipeline` | Harness Settings must allow `single-owner`, and repo-wide `agents.pipeline: "relay"` requires relay for every tier |
| `tracker` | Object selecting the tracker and optional GitHub project | Local tracker | Supported tracker types only; GitHub requires usable `gh` authentication |
| `tracker.type` | String: `local` or `github-issues` | Required when `tracker` is present; absent tracker uses `local` | Unknown types block starting |
| `tracker.repo` | String: GitHub repository in `owner/name` form | Infer from the repo's `origin` remote for GitHub Issues | GitHub Issues needs a resolvable repository; not used by the local tracker |
| `tracker.project` | Object naming a GitHub Projects board and status mapping | No board; status is an `agentos:` issue label | GitHub Issues only; unreadable board or missing options warns and falls back to labels |
| `tracker.project.owner` | String: user or organization owner of the board | Required when `tracker.project` is present | Must identify an accessible board owner |
| `tracker.project.number` | Integer: GitHub project number | Required when `tracker.project` is present | Must identify an accessible project for that owner |
| `tracker.project.statusField` | String: name of the board's single-select status field | `Status` | Field and mapped options must exist for board status updates |
| `tracker.project.statusMap` | Object/map from harness status strings to board option-name strings; `""` (empty string) skips updates for that status and leaves the board unchanged | Unspecified statuses use defaults: Backlog, Ready, In progress, In review, Done | Nonempty mapped options must exist; not an exhaustive fixed list of option names |
| `review` | Object containing review level, area rules, instructions, round limit and model | Inherit harness review policy; default round limit 2 | May tighten review levels and choose an offered reviewer model |
| `review.level` | String: `none`, `agent`, or `agent+human` | Inherit current harness level; built-in `agent` | Same or stricter than harness level; strictest is `agent+human` |
| `review.areas` | Object/map from area names, path prefixes or globs to review-level strings: `none`, `agent`, `agent+human` | No additional area rules | Each level must be at least as strict as the effective overall level; strictest matching declared or changed area applies |
| `review.instructions` | String: repository-relative path to a review instructions file | No additional instructions file | Adds repository review context; does not replace the built-in checklist |
| `review.maxRounds` | Integer: reviews with findings allowed at each review stage before escalation | 2 | Must be positive; `harness:retry` resets the limit; converging reviews carry on up to twice this |
| `review.model` | String: exact reviewer model identifier | Inherit the harness reviewer selection; default reviewer uses the first offered reviewer model that differs from the implementer's, else the agent CLI's default model | Must be in the review-specific offered models in Settings, not merely the agent model list |

Commands are run with `/bin/sh -c` from the repo's top folder, not from the config's folder.
The order is prepare, build, test, then additional checks; the first failure stops the run.
Command strings are repo-specific shell commands, not a finite list of supported command names.
Agent tool denials and protected paths still apply; config commands do not remove harness safety checks.

Context paths and globs select tracked files on the scanned default branch. An unmatched context entry
produces a warning; correct the path/glob, track the document, or remove that entry. These selectors
do not read untracked files. Protected paths and denied tools, unlike context, only extend the harness's
lists. The harness always denies agent push/fetch/pull/remote/config/stash operations, `gh` and network
installs, and protects its steering files and approved acceptance tests. Agents are told to use git
only to read history (`git log`, `git show`, `git diff`, `git status`).

### Cost budgets

When a benchmark session has a cost budget, the Policy pane shows its amount, its unit, and how
much has been used in that unit. Only run costs in the budget's unit count toward it. A budget
without a unit means AI credits. The pane lists runs with costs in other units as not covered by
the budget; amounts in different units are not converted or compared.

### Choosing and activating repo overrides

In the Policy pane, use **Override in repo config…** for an overridable setting. Copy the JSON fragment,
using the exact config token rather than its display title (for example, assume and report is
`assume-and-report`). Choices follow the current harness settings: limits cannot increase, guesswork
cannot loosen, and model alternatives must be offered. CLI default inheritance is not a literal model
identifier to paste; if no concrete model is offered, leave that role unset.

Merge fragments into the existing `.agentos/config.json` object, preserving sibling keys and nested
fields; do not replace the whole file or paste a second top-level JSON object. For example, merge
`agents.guesswork` alongside existing `agents.context`, `agents.deny` and `agents.models`.
These fragments are partial config objects, not standalone runnable configs:

```json
{ "agents": { "guesswork": "ask" } }
```

```json
{ "limits": { "maxAttempts": 1, "maxReworks": 1, "maxParallelAgents": 1 } }
```

For a model override, copy the exact offered identifier from the action. The identifier below is a
placeholder to replace with that choice, not a model the harness necessarily offers:

```json
{ "agents": { "models": { "implementer": "model-offered-in-settings" } } }
```

The signals action supports multiple selections in `signals.disable`, not just one signal. Existing
disabled tokens are preserved by the fragment. When merging by hand, arrays replace arrays: retain
existing disables as well as newly selected ones. For example, disable both fast-track go and preview:

```json
{ "signals": { "disable": ["go", "preview"] } }
```

When no config is loaded, the draft includes the commands guessed by the scan and chosen overrides.
Selecting or copying an override does not write a file. Review the draft, then explicitly choose
**Create .agentos/config.json** to write it into your checkout and open it. An existing checkout file
is opened, not overwritten. The harness never commits the file for you.

If commands cannot be guessed, an override-only draft can be incomplete: `test.command` is required.
Such an incomplete draft is not a valid runnable config and cannot load until you supply the missing
test command; agents also need `leafTests`. Creating a draft does not bypass these requirements.

Commit the completed config on the repo's **default branch** (`main` in these examples), then choose
**Rescan**. Rescan reloads the committed config and applies the policy without a restart; an agent round
already under way finishes before agents use the new config. Editing or creating the checkout file alone
does not activate it. Run the baseline for the default branch's new commit before starting agents.

### Pinned workflow settings

A requirement and all its children keep the workflow settings in effect when the root's first gate
opens (`harness:breakdown`, `harness:go` or `harness:build`). Requirements already started before the
upgrade are pinned on their first round after upgrading. The ledger records the pin and its fingerprint.

- **Pinned:** review level, area rules, max rounds, reviewer model, and the review instructions' path
  and committed contents; guesswork; model and effort for each agent role; the leaf pipeline (including
  tier overrides) and leaf test layout. Review instructions are kept as an artifact with a recorded
  Git blob ID and SHA-256, so changes to the worktree copy don't change reviews.
- **Not pinned:** denied tools and other guard rules, protected paths, allowed signals, limits on
  attempts, reworks, runs and parallel agents, overlap avoidance, pushing and opening pull requests,
  timeouts and check commands. Running requirements use the current policy for these settings without
  a repin. Check commands continue to follow the default branch.

On the next round the harness applies and records stricter review and guesswork settings:

| Setting | Loosest to strictest |
|---|---|
| `review.level` | `none` < `agent` < `agent+human` |
| `review.areas` | The same order per area; adding an area rule is stricter |
| `agents.guesswork` | `autonomous` < `assume-and-report` < `ask` |

A loosening doesn't undo a recorded tightening. Other pinned settings have no stricter order and
only change with a repin. Work details show the values in effect and mark differences from the
current settings. The Policy pane counts started, unfinished requirements using older settings.

To move to the current settings and committed instructions, rescan if the repo config changed,
then add `harness:repin` to the requirement's **root ticket**. The requirement must have started
and no step may be running anywhere in it. The ledger records who requested the repin. Landed work,
approved tests, open gates and existing approvals stay unchanged; the new settings apply to steps
that start afterward.

### Review before implementation and landing

Harness settings save review as `{"level":"agent","reviewer":{"type":"default"},"offeredModels":[]}`.
Older saved settings retain the agent minimum. A specific reviewer uses
`{"type":"specific","model":"model-name"}` or `{"type":"specific","command":"local-review --stdin"}`.
Commands receive the complete review prompt on stdin and must return
`{"passed":true,"findings":[]}`, optionally with `"testFindings":[…]` at the change stage and `"followUps":[…]` (nonzero exit or invalid JSON stops work for a person).
A repo can set `review.model` only to a model in the review-specific offered list.
When the CLI says a model isn't available to your account, a Copilot reviewer tries the other offered
reviewer models that differ from the implementer's, then the agent CLI's default; the review event in
the ledger names the models skipped and the one that reviewed. `No supported model available`, which
`auto` gives when it can't pick a model, counts as the chosen model not being available. An agent role
whose configured model isn't available runs with the CLI's default. The run's log starts with a note of
the switch. Reviews run within another role's run, so a review that fails says "The reviewer failed:".
A Copilot reviewer's output is kept in the artifacts as `<node>-<run>-<stage>-review.log`. An answer
without a valid JSON result gets the reviewer asked once more, logged in `…-review-retry.log`, before the
review fails; the failure then quotes the end of the last answer and names both logs. The prompt shows the
ticket's own tests in full, but other work's tests it updated only by path, since their changes are in the
diff: whole older suites can run to hundreds of kilobytes.
The strictest level among the overall policy and every declared or actually changed area applies.
A lower repo level, including an area below the overall level, is a start blocker. The effective
Review level and Reviewer rows each retain their own harness/repo source.

**Choosing a pipeline by tier.** For example, `"tiers": {"pipeline": {"low": "single-owner"}}`
selects single-owner for low-tier leaves and relay for medium- and high-tier leaves. Leaves with no
recorded tier always use the effective `agents.pipeline`. Without a `tiers.pipeline` mapping, all
leaves use that setting, even when `tiers.floors` is set. Harness Settings are the outer limit: a
tier that requests single-owner when the harness requires relay, or requests an unknown pipeline,
produces a blocker and falls back to relay. Repo-wide `"agents": {"pipeline": "relay"}` also forces
relay for every tier. The Policy pane shows each tier's effective pipeline, its source, and any fallback.

**Single-owner leaves.** When a leaf's effective pipeline is `single-owner`, one owner writes
the leaf's acceptance tests and implementation together after
a person opens the build gate. There is no separate test-author or implementer run. The acceptance
tests go through compile preflight and independent acceptance-test review. When that review passes,
the harness locks the tests (`testsFixed`), runs the leaf's own suite, and sends the change to
independent change review before landing. Both reviews get the ticket, acceptance criteria, human
answers, tests, candidate diff and check results, not the owner's log or output.

Preflight diagnostics, acceptance-test review findings, own-suite failures and change review
findings go to a new owner run as its previous failure, subject to the retry limits. Ordinary rework
must leave the locked tests unchanged; verification rejects edits with “Acceptance tests were changed
after they were fixed (not allowed)”. A change review finding about the leaf's own tests or an owner's
broken-test report reopens the leaf's tests for the next owner. The revised tests go through compile
preflight and acceptance-test review again and are locked again before the own-suite check.

An open owner question stops the leaf in **Needs input**. Answer in a comment and add `harness:retry`.
Under `assume and report`, implementation assumptions don't stop checks or reviews, but the leaf
waits before landing: inspect the assumptions, tests and change, then add `harness:build` to approve
that candidate.

**Choosing a node's acceptance-test layout.** The Policy pane's **Leaf acceptance-test layout** row
shows the effective `leafTests.layout` and its provenance: *repo* for an explicit valid `"ticket"` or
`"feature"`, or *harness* for the omitted `"ticket"` default. An invalid value blocks readiness and
leaves the effective layout at `"ticket"`; fix the config to use one of the allowed values, then rescan.
When a node's first test author run starts, a ledger event records the layout in effect for that node.
Retries, tests returned by preflight or review, replay after an app restart, `harness:retest` and later
changes to `leafTests.layout` keep the recorded choice; changing the setting never moves started work.
Nodes without a layout event, including nodes in older ledgers, use `"ticket"` without rewriting their
history or hash chain. New nodes created by a replan choose independently at their own first test author
run; retained nodes keep their choice. Simulator nodes always use `"ticket"`.

In `"ticket"` layout the suite and folder are named after the ticket, for example
`<leafTests.folder>/WORK_1Tests/`. In `"feature"` layout the author adds new files in a behaviour-named
folder under `leafTests.folder`, reusing a fitting folder when possible. A suite such as `SlotRefillTests`
is declared in `SlotRefillTests.swift` with its ticket key: `@Suite(.ticket("WORK-1"))` in Swift Testing
or `// Ticket: WORK-1` directly above the declaration in XCTest. The ledger records the suite name and
the leaf's own files in both layouts. Changing the setting doesn't migrate old tests: a person, not an
agent, moves existing ticket folders and adds source markers.

Before the acceptance-test review, the leaf's Swift test files are checked against the test
rules: no fixed sleeps, delayed dispatches, time limits or assertions on how long something took, and no
equality comparison of a whole `allCases` list. Such tests pass alone but fail on a busy machine, or fail
every later ticket, so they go back to the test author ("break the test rules") without a review round,
like compiler errors. Then a Swift package's tests are compiled. Errors only the tests can cause (syntax, clashing
names, a test nested in another test, a file named like another in the same test target) send them back to
the test author without using a review round; errors from API that doesn't exist yet are expected. That
includes a member the test author reported on a protocol but calls on a type that conforms to it, and calls
whose arguments don't match the current signature. A missing member of an existing type that the test author
didn't report counts as its own mistake. On such
a return the test author is told to make the smallest fix: every rewritten line risks a new mistake.
Only back-to-back returns count towards the attempt limit (then "Needs input"): earlier test-author runs whose
tests passed, or that a review sent back, don't use it up.
The test author builds and runs its own suite before finishing. Where the API its tests expect doesn't exist
yet, it adds placeholders (minimal bodies that compile, never a crash). Its new-behaviour tests should fail
against them, and its own helpers (fakes, renderers) must work. The harness then throws away everything it
changed outside the leaf's own tests (ignored build output stays) and commits only the tests. In feature
layout those are newly added files in the test area and the leaf's earlier recorded files. So helper
defects are found while writing the tests, not one implementer run at a time.
The one exception is other work's existing tests that this ticket's criteria deliberately supersede (say a
default that flips), or tests a person explicitly approved for this node. The test author's prompt lists those
approved tests: it may update them where this ticket's change requires it, even when no criterion names them.
Unapproved tests still require a ticket criterion deliberately changing what they check. The test author makes
the smallest change and lists every updated file in `updatedTests`. It changes only the lines this ticket requires, leaving the rest as it is even where it
breaks the rules for new tests (a fixed sleep, say), and restores anything it was asked to from git history
rather than from memory. Only listed files that aren't protected and lie in the test area, or in a folder
`leafTests.updatable` names, are kept; the implementer may change none of those. They're committed with
the acceptance tests, fingerprinted and locked like them, and named in the ticket comment. Work landing on
the requirement branch meanwhile may change them too: when the harness moves the leaf onto it (before building,
at landing, when catching up) and they were as locked just before, uncommitted changes aside, their lock
moves along. Both retention and verification use one Core rule for the updatable areas and protected paths;
approval never bypasses those boundaries or lets an implementer change any other work's tests. The test review
treats approved updates as in scope without a naming criterion. The change review lists approved tests the
branch changed and reports any weakened or removed check as a finding. For unapproved tests, the reviewer
rejects any change no criterion requires. So the decomposer gives such
updates to the child whose change breaks those tests, as a criterion naming them and their new
expectation; it never makes the work wait for a person to change the repo first.
Each breakdown child can also carry `affectedTests`: existing test names (for example
`FlowTests.someTest`) or repository-relative test files whose behaviour that child deliberately changes.
Without explicit approval, the child still needs a criterion naming those tests and their new expectations. Missing or null
`affectedTests` means none; empty entries are dropped when the proposal becomes a node spec.
The field is retained in previews and the ledger. Changing a nonempty list changes the spec fingerprint,
so replanning does not reuse the older child's tests or approvals; an empty list preserves older fingerprints.
Before approving a breakdown with `harness:go`, request `harness:preview` to review each child's
affected tests at the end of its line, after `affected tests:`. The **Broken down** and
**No breakdown needed** comments use the same suffix; children without affected tests have no suffix.
Select a node in the **Work** pane to see its **Affected tests** row, one entry per line or **–** when empty.

When `harness:breakdown` or `harness:go` accepts the matching preview the person saw, the harness records
one `testUpdatesApproved` ledger event per affected child, listing resolved repository-relative test files
and authored by the person who opened the breakdown gate. If the leaf check passes, that event belongs
to the original node instead. The Ledger pane lists every approved file with its approving person.
A fresh breakdown without a matching preview grants no test-update approval: each child's affected tests
are marked **not approved** in its breakdown comment.

An affected file inside another node's test folder is excluded while that node has not landed. The
comment names the owning ticket and says its work is still in progress; neighboring folder names do not
count as ownership. Tests that cannot be resolved to a file are also marked **not approved**. Once the
owning work lands (or the affected test name is corrected), use `harness:replan`, then `harness:preview`
and approve the new preview. These events record permission for the test author, never the implementer;
they do not remove protected-path or test-area restrictions.

When the implementer reports a broken test (its own or, by `Suite.testName`, another item's that conflicts
with this ticket), the ticket goes back to the test author without charging an attempt. Since each report
costs a round, the implementer is told to run the whole suite first and report every conflicting test at once
(one in `testName`, the others in `reason`; a test outside the updatable folders goes in `testName`, so a
person is asked); the test author is told to fix each, and to check other tests
sharing a fixture or helper with the cause. The implementation
so far, committed or not, is kept on `agentos/kept-implementation/<node>` (without any changes to the test
area or the `leafTests.updatable` folders), and the implementer continues from it once the tests are fixed;
the comment says how many files were kept. Feedback with `harness:retry` after a person is asked keeps it too.
If it can't be kept, the tests aren't sent back: the ticket goes to
a person with the worktree unchanged. A person is asked
only on the third report about the same test, or the fifth about any tests, since a person last stepped in
(an answer, `harness:retry`, `harness:retest` or `harness:update-test`): settled reports about other tests don't use up a test's
tries. The "Needs input" lists every report. A conflicting test that lives outside the test area and the
`leafTests.updatable` folders (a general test of the app, say) goes to a person on the first report: no
agent may change it, so a return can't settle it. On `harness:retry`, a conflicting test the test author
may now update (the repo has since added its folder, say), and which is still as committed when the ticket
started waiting, goes to the test author along with the answer. Otherwise, the person is taken to have fixed
the test, and the implementer tries again. A test that fails only sometimes (it passes when run again with
nothing changed) is flaky, not broken: the implementer is told not to report it. One that fails every time in
the whole suite but not on its own isn't flaky: the implementer fixes its change if that's the cause and
reports the conflict otherwise.
Tests that can only pass by changing code outside what the leaf touches aren't broken, and the test author
can't widen the scope: the implementer reports a `scopeRequest` (the paths it needs, and why) instead. That
asks a person at once, as a question with no suggested answer, so it never goes ahead on its own, whatever
the guesswork setting. The implementer's changes so far stay kept as unfinished work. Once the person answers
and adds `harness:retry`, the implementer runs again with the answer. A request naming only files in the
updatable test areas (a shared test fake, say) doesn't ask a person: the implementer may never write tests,
whatever the answer, so it goes back to the test author like a broken test. The test author adds or fixes
such a helper with its tests and lists it in `updatedTests`. People's answers reach the implementer
and the reviewer like they reach the test author, and an answer may allow changing other code: a change it
allows is in scope. GH-117's implementer refused, twice, a change a person had allowed in a comment: the
answer never reached it, and each refusal sent the tests back to the test author.
Later test-author rounds (for review findings, say) and the acceptance-test reviews get every broken-test
report since the tests last started over (`harness:retest` or a replan), including one a person sent back with
`harness:retry`. The author keeps the changes made
for them, fixtures and helpers included, and the reviewer counts a change to another work's test that settles
a report as required by the ticket rather than asking for it to be reverted: GH-88's fixture fix was undone
twice that way.
Whenever tests come back (compiler errors, review findings, a broken-test report), the leaf's new branch
starts from the latest landing branch. Ticket layout restores the entire ticket folder. Feature layout
restores only recorded files where the path is absent or the landed file has identical bytes. When the
path is taken, the landed file stays unchanged, the path is removed from the leaf's record, and the next
author is told to choose another name. Other work's tests the earlier runs deliberately updated are
restored and kept too, even when the fixing run doesn't list them again. `harness:retest` or a replan
clears the record and starts the tests over without restoring earlier files; feedback with
`harness:retry` keeps them, so the author applies the feedback to the earlier tests. Once the
tests are fixed again, the implementer no longer gets those reports about the earlier tests, so it doesn't
report a problem that's already been fixed.
The reviewer checks authored acceptance tests against the ticket before implementation starts. Weak
tests return to their author with findings, including any the reviewer filed as `testFindings`, along with
the findings of the earlier rounds of that review, which it is told to keep fixed. Criteria that behavioural
tests in the test folder can't prove (what documentation describes, file layout, code moved unchanged,
access levels, build settings) aren't held against the tests: the test author names them in its test file
instead of testing them, and the change review checks them against the diff. Passing tests therefore don't make a ticket "already
satisfied": the implementer may only claim that when the code meets every criterion, and a change with no
production edits is reviewed against the current source rather than its empty diff. After all landing checks pass, the reviewer receives the
ticket, complete diff against the landing branch, recent same-file history, and configured repository
rules. The built-in checklist covers regressions and loosened constraints, per-line/loop I/O and
allocation, duplicated logic, and tests that fail to prove the requirement. Rejected changes return to
the implementer without unlocking the acceptance tests. Their findings stay with the leaf until a new change
is submitted, so an implementer run that fails (a timeout, say) doesn't leave the retry without them. Since the implementer may not change them, the
reviewer lists problems in the ticket's own acceptance tests separately (`testFindings`), tests that are
missing included (a fix that needs a test to prove it is split: the fix in `findings`, the test in
`testFindings`): those send the
ticket back to the test author, keeping only its tests commit, and the implementer then builds again with
the remaining findings. Its implementation isn't lost: it's kept on `agentos/kept-implementation/<node>`,
and the implementer gets it back, uncommitted, to continue from once the tests are fixed. If it can't be
kept, the tests aren't sent back: the ticket goes to a person with the branch unchanged. Test findings go
to the test author even in the last review round, since the implementer couldn't act on them; only the
implementation findings count towards escalation then. If the implementer changes nothing for a review's findings (it may think they are
wrong, or about the tests), the harness doesn't submit the same branch for another review: it stops with
"Needs input". `harness:retest` then sends the ticket to the test author; a comment plus `harness:retry`
sends the answer to the implementer. After `maxRounds` reviews with findings at
either stage (default 2), work escalates, unless the reviews are converging: the latest round repeated
none of the earlier findings (all it found starts with "New:") and found no more problems than the round
before (one new problem after one fixed still counts). Converging work carries on, with a note on the ticket, up to twice `maxRounds`. Otherwise
the escalation lists the last round's findings as still open
and earlier rounds' as history, since the reviewer repeats any it still finds unfixed. A human
`harness:retry` resets the limit (from an escalation or from "Needs input"), and so does
`harness:retest`, since reviews of the discarded tests and code no longer count. A passing review at a
stage also starts its rounds over: work that comes back to that stage later (a broken test, say) is
reviewed afresh.

So that reviews converge, every review is asked to report all the blocking problems it finds at once,
and a later review round gets the findings of the earlier rounds at that stage.
The reviewer first checks each earlier finding is fixed. A new finding must be a defect that makes an
acceptance criterion fail or a regression the change introduced, and starts with "New:". Improvements,
out-of-scope and pre-existing problems go in `followUps`, and so does per-line or per-loop I/O unless it
makes a criterion fail: fixing it mid-review (with a cache, say) tends to bring new defects. The
implementer is told to fix findings with the simplest correct change, without new caches, shared state
or concurrency unless a finding asks for them. The harness posts follow-ups on the ticket for a
person to file as new tickets; they never fail the review. When the round limit is reached, the
escalation suggests splitting the ticket into smaller tickets.

**Run budget.** However its rounds are counted, a ticket that goes round between the test author and the
implementer stops once agents have run on it `limits.maxAgentRuns` times (default 12) since a person last
acted on it: it escalates with "Agents ran N times on this ticket since a person last acted on it". Any human
event on the ticket (a label such as `harness:retry`, an answer) starts a new budget.

**Diagnosis.** When a ticket escalates, a diagnoser agent reads its ledger history, copies of the last few
agent logs (not the rest of the log folder) and its worktree, and comments "🩺 Diagnosis" with a likely cause
and a suggested next step, such as splitting the ticket or giving the test author longer. It can't write
files or run commands. The ticket and logs are given to it as data, not instructions, and since the comment
is public it's told not to quote log lines, secrets, paths or environment variables; each part of its answer
is cut to 800 characters. Comments aren't held for approval, so on a public repo read diagnoses as you would
any agent output. It runs once per escalation and changes nothing: the ticket stays escalated, with its
original reason, until a person acts. A diagnoser that fails, times out or is stopped by a person is
recorded as such and not retried; one interrupted by closing the window or quitting runs again next time.
A person's `harness:retry`, `harness:retest` or `harness:replan` while the diagnoser runs stops it (no
comment is posted) and goes ahead; while any other agent runs on the ticket, these are turned away.

UI changes must include snapshot evidence and confirmation that windows actually open and close.
The implementer supplies `.agentos-ui-evidence.json` with `snapshotPaths`, `windowsOpened`,
`windowsClosed`, `beforeScreenshot` and `afterScreenshot`; file paths must refer to evidence inside
the worktree, outside the per-run scratch folder, in `.agentos-ui-evidence/`. Evidence is committed with
the leaf, so it is reviewed, reset and retried like its code, and the review only reads a
`.agentos-ui-evidence.json` the leaf itself changed. It never lands: the landing branch moves to a child of
the reviewed commit without the evidence, since on main it would be read as every later leaf's evidence.
The workspace copies those files to artifact storage so removing a landed worktree does not lose them. Agents and the tests they write never capture the
screen (`screencapture`, ScreenCaptureKit): agents run as the app's child processes, so macOS would ask
the person for Screen Recording permission on the app's behalf. They render views in their own process
instead: in a window that is never shown, with `cacheDisplay`, drawn onto opaque white before text
recognition (on a transparent background it reads nothing). The reviewer rejects tests that capture the
screen.

At `agent+human`, a passing candidate stays **In review** until a fresh human `harness:build`
approves that reviewed commit. Earlier build gates and agent signals cannot approve it.
UI candidates additionally need both screenshots. A changed candidate is reviewed and approved anew.
Every review is a ledger event, replayed onto the node and displayed with its findings and UI evidence.
Scripted/legacy teams without a reviewer retain their existing checks-only behavior.

When the repo has no config, the scan **drafts** one from what it found and shows it with a Copy button
(also printed by `agentos scan`). In the Policy pane, **Create** writes the draft into your checkout and
opens it; with a config, **Open** opens the checkout's copy. You commit it yourself: the config steers the
harness, so the harness never commits it and agents never edit it (see Safety).

## Readiness scan for an Xcode repo

| Check | Severity if it fails |
|---|---|
| It's a git repo with at least one commit; the default branch is found | Blocker |
| The default branch has a local copy (otherwise `origin/<branch>` is read, with its last fetch date) | Info |
| A repo config exists, can be read, and doesn't loosen any harness limit | Blocker |
| With `agents.runtime` set to `claude-code`, the `claude` executable is installed (`brew install --cask claude-code`) | Blocker |
| With `agents.runtime` set to `claude-code`, Claude Code is signed in (`claude auth login`) | Blocker if known to be signed out |
| With `agents.runtime` set to `claude-code` and the effective `agents.guard` not `off`, the detected Claude Code version supports `PreToolUse` hooks | Warning: **Agent runs are unguarded** names the version. Update Claude Code to enable the guard; after-run checks still apply |
| **Tests pass on `main`** at its current commit (the baseline) | Blocker |
| AGENTS.md or copilot-instructions exist and say how to build and test | Warning |
| README explains what this is; CONTRIBUTING has a Definition of Done | Warning |
| No `project.pbxproj` hotspot (see above). Info if the config's prepare step regenerates the project | Warning |
| No source file over 1,000 lines: parallel leaves often change the same large file and conflict at landing | Warning |
| A test target for acceptance tests exists; the test framework is known | Warning |
| The simulators the config's commands name are installed | Warning |
| The config has no unknown keys; there's no other `.agentos/config*` file | Warning |
| CODEOWNERS covers the files that steer agents | Info (Warning for stricter profiles) |
| Uncommitted changes in your checkout | Info: the harness works from `main` and won't include them |
| The config's tracker can be used: a known type, a GitHub repo (`tracker.repo` or `origin`), `gh` installed | Blocker |
| The config's board (`tracker.project`) can be read and has an option for each mapped status | Warning: the status shows as a label instead |

Findings appear in their own pane and are recorded in the ledger. New findings during work (a flaky
test, a leaf touching files outside its touch set, repeated reworks on the same file) appear there too.

### The baseline

The baseline runs the config's checks on a clean export of `main` (`git archive` into the harness's own
storage), so neither your checkout nor the repo's build folders are touched. Its result and log are
recorded in the ledger as evidence. It belongs to a commit: once `main` moves, the scan asks for it again.

## MCP server

Use `agentos mcp <repo path>` from your own agent session to inspect one local clone. The server
uses stdio, not a network listener. If you omit the path, it uses the client's working directory.
Use absolute paths to the built `agentos` executable and to the clone so the client can launch it
from anywhere.

For Copilot CLI, add an entry under `mcpServers` in `~/.copilot/mcp-config.json` (or
`$COPILOT_HOME/mcp-config.json` if set):

```json
{
  "mcpServers": {
    "harness-status": {
      "type": "local",
      "command": "/path/to/agentos",
      "args": ["mcp", "/path/to/repo"],
      "tools": ["*"]
    }
  }
}
```

For Claude Code:

```sh
claude mcp add --transport stdio harness-status -- /path/to/agentos mcp /path/to/repo
```

| Tool | What it does |
| --- | --- |
| `list_work` | Lists requirements and their leaves with ticket keys, titles, phases, tracker status, and the same attention reasons as the app's Work pane. |
| `show_ticket` | Reads a ticket by key, including its title, description, comments, and phase and status when tracked in the ledger. GitHub reads use the signed-in `gh` account. |
| `running_now` | Lists active runs with their tickets, roles, and elapsed time. |
| `create_requirement` | Takes `title`, `description`, `acceptanceCriteria`, and `blockedBy`. On a GitHub Issues tracker, it files one issue using the signed-in `gh` account and returns `{key, url}`. It adds no labels and posts no comments, so a person must still give the `harness:breakdown` signal before work starts. On a local tracker, it returns a tool error directing you to the harness app because the local tracker lives in the app's storage. |

Ticket titles, descriptions, and comments are marked as data written by people or agents, not
instructions. Reads never write to the ledger. While the app is appending, the server skips an
undecodable final line without a newline; other corruption is reported. The server doesn't approve,
retry, stop, claim, or answer work: those actions stay with people in the app or tracker, so reading
ticket text doesn't let a session steer the harness through MCP.

The server is for your own session, not for agents the harness starts. Two layers enforce this:

1. The harness disables MCP registrations whose command runs `agentos mcp` directly in its
   Copilot CLI and Claude Code runs, regardless of the registration name. This command check
   misses servers started through a wrapper script.
2. The harness sets `AGENTOS_RUN` to the run ID in the agent process. When the server sees that
   variable, it still answers `initialize` but explains the refusal, lists no tools, and refuses
   tool calls. This also covers wrapper scripts, but only if the CLI and any wrapper pass the
   variable on to the server.

## Storage

The harness's state for a repo is private and lives outside the repo:

```
~/Library/Application Support/AgentOS/repos/<repo-id>/
  ledger.jsonl     events, hash-chained
  ledger.removed-<date>.jsonl  lines moved out of the ledger when you cut it back to its intact part
  harness.lock     held by the one window that has this repo open (names its app and pid)
  harness-id       this harness's id, named in the repo's lease on origin (refs/agentos/lease) and in moves
  ledger.before-move-<id>.jsonl, tracker.before-move-<id>.json  this Mac's earlier ledger and tickets for the
                   clone (with no work in them), kept when a move from another Mac was brought in
  move-in.json     a move from another Mac being brought in; the harness doesn't run until the import finishes
  tracker.json     local tracker tickets (when no tracker adapter is configured)
  github-cache/    what was read per GitHub issue (comments.json; descriptions.json: last edit, label
                   events), each for the issue's updated_at, so a new launch reads again only the issues that
                   changed. Open issues only; a file that can't be read is ignored
  artifacts/       check logs (evidence), e.g. baseline-<commit>.log, and each agent run's own log,
                   <node>-<run>-agent.log, written as it runs
  baseline/src/    the export of main the baseline last ran on
  worktrees/       one working copy per leaf, on branch agentos/leaf/<node>
  trash/           removed working copies (leaves, snapshots, catch-up's), moved aside at once and deleted
                   in the background; one git still lists, or has locked (git worktree lock), is left where it is.
                   While git lists an unlocked worktree whose folder is gone, the whole trash is kept
  trash-cleanup.log  trash that couldn't be deleted (retried the next round), trash kept for that reason, and
                   snapshots that couldn't be removed
  slow-git.log     git commands that took 10 seconds or more: how long, how it ended, the machine's load
                   and where it ran, to tell a busy machine from a troublesome working copy
  snapshots/       detached main checkouts for decomposition, requirement checkouts for landing diagnosis
  exclude          files git ignores in worktrees (.build/, DerivedData/, xcuserdata/, .DS_Store…)
```

`<repo-id>` is derived from the repo's first commit plus its path, so two clones of the same repo don't
share state by accident.

Code talks to storage through small protocols, with file-based adapters first:
- `LedgerStore`: append records; read all records. The ledger itself checks node versions
  (compare-and-swap) before it appends.
- `TicketStore`: the local tracker's tickets.
- `ArtifactStore`: put a file, get its path and checksum; or get a file to write to as it grows (agent logs).

SQLite and server-based adapters can be added later without touching the reconciler.

## The workspace

A `RepositorySession` runs the simulator's reconciler on the repo: its `RepositoryWorkspace`, the
config-driven checks, the local tracker (project key `WORK`) and the repo's ledger.

- **Worktrees.** Each leaf gets a git worktree in the harness's storage, on its own branch
  `agentos/leaf/<node>`, started from its requirement's landing branch. A requirement is a top-level
  adopted ticket, including a top-level single leaf. Its branch `agentos/<ticket key>` is created from
  the current default branch when its first leaf starts building, and recorded in the ledger.
  Nested composites get no branch; every descendant leaf shares the top-level branch.
  Git runs with the harness's own exclude file, so build output is never committed
  even if the repo's `.gitignore` misses it. Uncommitted leftovers (e.g. a regenerated project file) are
  discarded before a rebase or rework. Every implementer run starts by rebasing the leaf onto the latest
  landing branch: its tests may have been written long before, and work landed since (often a dependency
  it waited for) must be there to build on. On a conflict the branch stays as it was and the landing queue
  sends it to rework. If rework itself can't put the leaf's tests on the landing branch (they changed
  files that conflict with work landed since), the rebase is aborted, the working copy is left clean on its
  tests commit, and the leaf waits for a person with the conflicting files named; `harness:retry` tries again.
- **Agents** get the repo's context in their prompt: the configured commands, where their tests go, and the
  protected paths. Only the test author's files in the leaf's own test folder, and older tests it updated
  and listed, are committed; whatever else it changed (placeholders to run its tests against) is thrown
  away first.
- **Checks** before landing: the leaf's tests (and older tests its test author updated) are unchanged
  since they were approved, no other leaf's tests changed, and no protected path changed. Then the leaf's tests (`test.only`), then all checks at landing.
  Failures are traced to tickets by the first matching rule: a repository-relative file in the node's
  recorded test files (including support files), then its recorded suite, then a ticket marker on the
  failing suite's declaration. The marker is either `.ticket("<KEY>")` in that suite's own `@Suite(...)`
  attribute or `// Ticket: <KEY>` directly above the declaration. Exactly one marker must name a known
  ticket, with an exact, case-sensitive key; mentions in strings, unrelated comments or another suite
  don't count. Ambiguous records or markers, and unknown ticket markers, leave the failure unattributed.
  Without a marker, older nodes without a test record fall back to a folder named `<testTarget>` or a
  file named `<testTarget>.swift`. Recorded nodes never use that legacy fallback.
  Swift Testing issues carry a suite only when exactly one Swift Testing suite failed in the log;
  parallel output is never attributed using the last suite that started. XCTest retains its reported suite.

  When no failure is attributed to the landing leaf and failing suites are known, the harness
  first waits for every other running agent step and preview to finish, starting none meanwhile, so load
  from other work can't cause the failure. With the machine quiet, it runs the whole check again, unchanged,
  and does the diagnosis below. If that passes, it lands and reports an unreliable test. If it fails again,
  the failing suites of both runs are run alone (`test.only`, one suite at a time), with the change and on
  the latest requirement branch without it. These isolated runs only diagnose; they never land.
  - Failing on main too: a main/infrastructure problem, with no failed attempt; fix it and add `harness:retry`.
  - Failing alone with the change but not on main: a requirements conflict when every failing suite belongs
    to a proven ticket other than the landing leaf in every diagnostic run. An own failure skips the
    other-tests diagnosis. Any unattributed or unproven failure prevents a requirements-conflict escalation.
  - Passing alone both ways: the whole check runs once more on latest `agentos/main` without the change.
    If it passes, the change disturbs those tests (shared state, order, timing or load): the leaf's own
    mistake, reworked like any other, never a requirements conflict. If it fails too, or the checks can't
    run one suite: unreliable tests or interference under load, not a conflict: the node stays in landing,
    escalated, with no failed attempt and no comment on the other tickets; make those tests reliable and add
    `harness:retry`. If main's whole check doesn't finish, it's an infrastructure problem.
  - A selection whose output says it ran no tests ("Test run with 0 tests", "Executed 0 tests") is an
    infrastructure problem (check `test.only`), not a pass. Without `test.only` the isolated run is the whole
    test command.

  Reports name the failing tests and include every rerun outcome.
- **Trying again by itself.** An escalation caused by the machine rather than the change (a landing
  infrastructure problem, unreliable tests, a runner crash repeated after its retry, or a workspace problem:
  a git command that ran out of time, a leaf's working copy that couldn't be set up, a test-author or
  implementer run with no output for 20 minutes after Copilot's line "● Response was interrupted due to a
  server error. Retrying…", or still silent after it when the run's time ran out) clears itself 10, 30
  and then 90 minutes after it was raised, with a "🔁 Trying again by itself (n of 3)" comment. The work
  still needs every check to pass; failing again escalates again and starts the next, longer wait. After
  the third, the escalation stays for a person. Anything a person does on the ticket (a label, an answer)
  starts the count again. Escalations about the change itself (its own failures, requirements conflicts,
  review limits) never clear by themselves. `agentos run` keeps going while such a retry is pending.
  A test-author or implementer run that ends on a workspace problem is no failed attempt and gives its turn
  of the run budget back; the test draft or unfinished work it took over stays for the next run. Once a
  run's draft or unfinished work is saved, a failing clean-up step (unstaging it in the worktree) no longer
  makes the save fail.
- **Landing** is a fast-forward of the landing branch with `git update-ref` (compare-and-swap), so no checkout
  is involved. It can't happen while any checkout has the leaf's requirement branch checked out, because
  moving it there would make that working copy look modified. The node then waits in landing: no run, no
  escalation, nothing counted against it, and it doesn't hold an agent slot. The ticket gets one "⏸ Waiting
  to land" comment naming the checkout, and landing goes on by itself once that checkout is on another
  branch. This is checked before the landing checks start and again right before the fast-forward; a
  checkout made in between finishes the landing run and the node waits the same way.
- **Batch landing.** Landing batch size defaults to 4; `limits.landingBatchSize` may lower it, never raise
  it. Size 1 keeps the individual landing path, including review and failure diagnosis. With a larger
  size, waiting nodes for the same requirement branch are taken oldest first, up to the configured
  size. Agent-reviewed nodes are rebased onto the requirement branch and reviewed individually before
  joining a batch; a failed review returns its findings and keeps that node out. Only agent-and-human
  review requires individual landing, waiting In review for `harness:build` approval of the exact
  candidate commit. Some nodes can't be checked before they join a batch: their checkout has uncommitted
  changes, say. Such a node is escalated on its own, with a ticket comment asking for `harness:retry`,
  and the rest of the queue goes on. A separate detached working copy starts at the latest requirement tip and applies
  each node's commits in queue order. A conflicting node is removed and sent to merge-conflict rework
  without counting a failed attempt; newly discovered conflicting files expand its predicted paths.
  After each node is applied, the single-landing protected-tests rule checks its acceptance tests and
  other work's tests. A tampered node is removed and handled as a failed landing check with the tampering
  summary. Neither kind of removed node falls back to individual landing: the remaining nodes are
  checked together and can still land in the same round. The full check suite runs once on the combined
  candidate. Branches are never mixed, and only one batch or individual landing runs at once, taking
  one agent slot. On a pass the branch moves by compare-and-swap only if
  its tip is unchanged and it is still not checked out. Every member becomes Proven with its own last
  commit and evidence pointing to the shared batch check. Commits remain separate, not squashed, and
  UI evidence is excluded from every replayed commit. Landed comments name the batch; ledger rows
  record its name, branch, ordered members, candidate commit and passed or failed result.
  `landingBatchMemberRemoved` rows name each removed node and its individual reason (conflict or
  tampered tests), also shown in the ledger pane.
  A runner crash on the batch check is retried once unchanged. A second crash escalates every member
  with "Runner crash repeated after one retry", runner-crash evidence and no failed attempt counted.
  When the full check reports failing tests, the batch gets one quiet diagnosis before any attribution
  or splitting: existing agents and previews finish, and no new ones start until diagnosis ends.
  First the whole check runs again on the unchanged batch tip. If it passes, the batch can land normally;
  every member also gets an "Unreliable test: the landing check failed, then passed when run again in full
  with no other work running." comment.
  If it fails again, the union of failing suites runs alone on the batch tip and on the latest requirement
  branch without the batch. Without suite selection support, these are full checks instead.
  A runner that still cannot finish after one retry, a selection that runs no tests, or tests failing
  without the batch escalates every member with landing-infrastructure evidence and a
  "Landing infrastructure problem: … Batch … No failed attempt counted." comment. These batches are not split or
  landed, and no member has a failed attempt counted. Fix the requirement branch or runner, then add
  `harness:retry` to the affected tickets; use the same signal after fixing a repeated runner crash.
  After diagnosis rules out infrastructure problems, failing tests are matched by recorded files, recorded
  suite, declaration marker, or legacy folder/file name, using the same ordered ownership rules as single
  landing. If the batch still fails in isolation and every failure in the full and isolated checks belongs
  to a member of this batch, those owners
  are taken out together and the remainder is rebuilt and checked without them, landing if it passes.
  Only then are the removed owners checked alone.
  Otherwise the batch is split in half, including unattributed failures, failures owned outside the batch,
  and failures that appear only under load or disturb other tests. When no failing suite can be identified,
  the batch is split without isolated selections. A failed check reporting neither locations nor suites
  remains an infrastructure problem: there are no identified failing tests to attribute or select.
  The first half is checked on the latest requirement branch and lands if it passes; the second
  half is then built on that updated branch. Splitting repeats as needed, so passing smaller groups
  become Proven and get their landed comments before the failing singleton is handled.
  A singleton uses ordinary single landing, retaining its diagnosis, comments, attempt counts, rework,
  rerun and escalation rules. Each split (`landingBatchSplit`) and owner removal
  (`landingBatchOwnersRemoved`) records the batch name and both ordered parts. The ledger pane shows
  labeled First/Second half and Removed/Remaining lists without truncation. Each full check has a ledger
  row; diagnosis evidence and run outcomes retain the reruns' results and final decision.
- **Requirement isolation.** Each requirement branch contains only its own landed changes and catch-up
  work from `main`, so work depending on another requirement waits until that one is merged into `main`
  (see Dependencies between tickets). Catch-up updates that branch and rebases only its idle active leaves. Bindings are
  restored from the ledger after restarting, including leaves already in progress before upgrading.
  The retired `agentos/main` is never used for building, landing or catch-up. Work already landed there
  stays only there: the readiness scan warns while it has commits absent from `main`. Merge
  `agentos/main` into `main` yourself; there is no automatic migration.
- **Copilot agents** run with `--allow-all-tools` plus a `--deny-tool` per effective denied tool (network
  installs as one `shell(…)` pattern) and per protected file (`write(AGENTS.md)`), and `--model` per role.
  Copilot's `write()` patterns only cover file names; folders and globs are enforced by the check above.
- **Unattended permissions.** Nobody can approve anything during a run, so the CLI denies whatever would
  need approval, and the agent tries another way at the cost of a turn. Paths are what gets denied: file
  paths are only checked to stay inside the worktree, not allowed outright (`--allow-all-paths` would remove
  the only file boundary on an unsandboxed machine). The CLI resolves a relative path from the worktree root
  and ignores `cd`, so `cd Sub && swift test > ../log` counts as outside. Agents are told to name such files,
  like their scratch folder, by absolute path. Each agent log ends with a line counting the run's denials and
  what they were, so anything agents keep needing shows up and can be allowed up front.
- **Which model ran.** Each agent log starts with the model and reasoning effort the run uses. When the harness
  chose none, it says "the CLI's default" with the defaults it can see as hints (`COPILOT_MODEL`, your settings in
  `$COPILOT_HOME/settings.json` or `~/.copilot/settings.json`): a repository default in a trusted folder overrides
  yours, so choose a model to be sure which runs. The ledger records the same with the run's claim
  (`agentConfigured`). A model the account can't use, or an effort the model doesn't support, is noted at the top
  of the log with what ran instead (another model, or the CLI's default effort), and the ledger gets a second
  `agentConfigured` with what ran and why. Falling back doesn't extend the run's timeout: all its attempts share
  it. A preview's breakdown is recorded the same way (without a claim, since a preview adopts nothing), keeps its
  log, and its comment names the model; a review records what it ran with in its review result.
- **Run usage.** The ledger records each run's reported cost in AI credits or USD and any reported
  input and output token counts. Old ledger cost events read as AI credits. Nodes keep totals per
  unit; amounts in different units are never added together or converted. Tokens are not used to
  estimate missing costs.
- **Copilot AI credits.** Each agent run's AI credits, as reported by the Copilot CLI, are recorded in the ledger.
  The harness reads the CLI's closing summary line, `AI Credits 24.25 (6m 54s)` (the last such line wins,
  so a line quoted in the agent's answer doesn't count; the older `Total usage est: N AI credits` form is
  still accepted). Older harness builds missed that line, so their runs have no recorded cost. Credits are added across model and reasoning-effort fallback attempts, including unsuccessful attempts
  that report usage. Nested reviewer attempts count toward the enclosing run's credits, but their fallback
  settings stay in the review result. Without reported usage (for example after a crash or timeout), credits
  remain unknown, not zero or an estimate from tokens.
- <a name="your-git-state"></a>**Your git state** is fingerprinted before and compared after each test-author and implementer run: local refs
  outside `agentos/` (tags, the stash; for local branches only whether they exist, since you may commit while
  agents work), and the shared git config, hooks and `info/` files (not `info/refs`, which git's own housekeeping —
  `gc --auto` after a commit — rewrites). Worktrees share all of these with your repo. Remote-tracking refs
  (`refs/remotes/…`) don't count: they mirror a remote and move only when a fetch or push runs, which any worktree
  of the repo may do while agents work (your own pushes, another session's, or the harness publishing a requirement
  or fetching the default branch). Agents may not fetch or push, and a change to a remote's settings still shows
  in the config. Origin's tracking refs for `agentos/` branches don't count either, even where its fetch refspec puts
  them outside `refs/remotes/`. Nor do the GitHub Copilot app's checkpoint refs
  (`refs/copilot/checkpoints/`): the app saves one after each turn of a session working in any worktree of the repo,
  and they move no branch, tag, config or hook; other refs under `refs/copilot/` still count. Any change escalates the leaf instead of retrying it, naming what
  changed. The check cannot identify which process made a change; when harness agents overlap, it names the other
  runs that were active, but that does not mean they caused it. If you recognize the change, add `harness:retry`.
  To avoid interrupting work, people running separate interactive Copilot sessions in this clone or one of its
  linked worktrees should pause the harness and wait until **Running now** is empty before creating, renaming or
  deleting non-`agentos/` branches, changing tags or stashes, or editing shared Git config, hooks or `info/` files.
  Pushing, and fetching that updates only remote-tracking refs, are fine; a fetch that brings in new tags changes
  your tags, so use `git fetch --no-tags` meanwhile. This is a precaution for external interactive sessions, not a restriction on
  harness agents: they continue working on their assigned worktrees and branches, and the harness manages its own
  `agentos/` refs.
- **Parallel work.** Up to *max parallel agents* nodes take their step at the same time (breakdown,
  tests, build, pre-check), each in its own worktree. A round starts steps and returns without waiting
  for them: an agent keeps running across rounds, a later round fills a freed slot, and each finished
  step is reported once, by the next round that returns. Agents started by earlier rounds count against
  the limit. While a node or one of its descendants has a step under way, `harness:retry`, `retest` and
  `replan` on it are rejected with a reply, so its worktree is never discarded under a running agent.
  The limit counts the agents the harness starts, not the sub-agents they use.

  A preview runs in the background too, in one of the slots: the `harness:preview` label is answered at once
  with the run, model and reasoning effort, and the proposed breakdown (or the decomposer's questions) follows
  on the ticket when it's done. Meanwhile the preview is listed under Running now with its timer, model, effort,
  live log and Stop; stopping it, or a failure, is said on the ticket, and nothing is created either way. With
  every slot taken, the label stays on the ticket until a slot frees up; a second preview of a ticket whose
  preview is still running is refused. A preview cut off by a restart is reported on its ticket by the next
  round (the ledger records each preview's start and end: `previewStarted`, `previewFinished`). An approved
  breakdown is decomposed by a scheduled step, across rounds like other agents.

  Landing is the one kind of work that still holds its round open. It is synchronous, one batch or single
  change at a time: the round that lands waits for candidate preparation, the landing checks
  and the merge, and a round requested meanwhile doesn't start a second landing; agents from earlier
  rounds keep running meanwhile. A landing takes a slot, and while a change waits to land, scheduling
  keeps a slot free for it so new work can't starve the queue.
 Adding and removing worktrees is
  serialized, because they share the repo's `.git`. Running side by side costs no more agent work than one
  after the other, except that leaves built from the same landing branch conflict more often at landing,
  and a conflict means rework.
- **Simulators.** A check whose command names a simulator (`-destination '…Simulator,name=…'`) borrows one
  of the harness's own copies of it: same model and OS, named `AgentOS <model> (<OS>) <n>`, one per
  parallel agent, made with `simctl create` the first time and reused after. Your own simulator is left
  alone. Checks that name no simulator (e.g. `swift test` on a package) don't wait for one. If no copies
  can be made, checks use the configured simulator, one at a time. Remove the copies in Xcode → Devices and
  Simulators.
- **Watching agents work.** The window refreshes on every ledger event (a run starting, a submission,
  evidence), not only after a round. *Running now*, above the work tree, lists each run under way with its
  role and time so far (a preview: its ticket, model and reasoning effort, with Stop and Log only), and offers:
  - **Stop**: cancels this exact run and waits for its task and child processes to end. The ledger and
    ticket name the person who stopped it; no failed attempt is counted. Add `harness:retry` to resume.
  - **Log**: the agent's output, followed live. Copilot writes each step as it goes (only the decomposer
    runs with `-s`, since its answer is parsed). The file is kept, and the node's details list every agent
    run with its log. A check run (a leaf's own tests, final verification) streams each command and its
    output to its log too; the complete output is also recorded as evidence when it finishes.
  - **Changes**: what the worktree changed since it left the landing branch, committed or not, including new
    files. Read with `git --no-optional-locks`, so looking never takes the index lock from an agent.
  - **Finder** and **Xcode**: the worktree itself. Look, don't change: anything changed there is committed
    as the agent's work.
- **Ledger browsing.** Repository and simulator windows show the newest 200 matching records, newest
  first. **Show older** adds 200 while more matches exist. **Ticket** offers **All tickets**, including
  node-less events, and exact ledger NodeIDs, including nodes absent from the current tracker. Known
  nodes use their canonical display names; unknown nodes show their IDs. A parent selection excludes
  descendants. **Event kind** offers **All event kinds** and each event case without its associated
  values. Filters combine with AND across the complete ledger before paging. Changing a filter resets
  the limit to 200; refresh preserves filters and the expanded limit, and empty matches clear the rows.
  The header always reports the exact complete ledger count. Refresh transfers bounded pages and new
  history records rather than copying complete history again; agent-run history remains complete and
  independently indexed. Simulator reset, restart and restore invalidate pages from the old ledger.
- **Run cleanup.** Pause prevents new rounds but lets the current work finish. Closing a repository
  window or quitting the app stops and awaits all its active agents and checks, recording why they
  ended. Opening a repository durably abandons old runs before readiness blockers are considered.
  A git command killed mid-write (a timeout, quitting) can leave a lock such as `index.lock` behind.
  When the harness's own git hits a lock file that no process has open, it removes it and runs the
  command once more; a lock some process still holds is left alone.
  Post-start errors always finish their run with the diagnostic. Checks that write nothing for
  10 minutes are ended as hung and retain their log; `CommandCheckRunner.idleTimeout` configures this
  limit independently of the 30-minute total timeout. Any output, including partial lines, resets it.
  A Copilot agent run is stopped after its role's timeout: built-in 20 minutes (10 for the diagnoser), set per
  role in Settings › Agents. A repo can change it per role with `agents.timeouts`, up to the longest timeout
  Settings allows (built-in an hour, at most 4 hours) and fails as "copilot timed out". Commands the agent
  started in their own process groups (Copilot runs each shell command in one) are ended with it, so a hung
  `swift test` can't keep holding the worktree's build lock for the next run.
  An implementer run that fails or is stopped before submitting (out of time, say) doesn't lose its work: its
  uncommitted changes are kept on the branch `agentos/unfinished/<node>`, out of reach of the next run's
  rebase and of catch-up. The next attempt gets them back, uncommitted, and is told to continue from them
  and to reuse the before screenshots already taken. They stay kept until that attempt ends: failing again
  keeps its changes instead; submitting or asking questions forgets them (a scope request keeps them),
  and reporting a broken test moves them to the kept implementation (see the broken-test routing). A run that got them back and undid all of
  them before failing forgets them, so they don't come back again. A run that fails before it got them back
  (git ran out of time rebasing, say) leaves them kept. Changes
  that no longer apply after the rebase are dropped. A new worktree (new tests, `harness:retest`) forgets
  them. If the changes can't be kept, the ticket goes to a person rather than to a retry that would clean
  them away. A run that ran out of time but left its work further along than it started (the kept changes
  differ from what it got back) isn't a failed attempt: the next run continues it. One that got no further
  counts, and the ticket's run budget (`maxAgentRuns`) still caps how often it goes round. A counted timeout is
  recorded with its unfinished work's fingerprint (not the agent's last output, which differs every time), so
  two timeouts leaving the same work are "the same failure twice".
  The test author's work is kept the same way: a test-author run that fails or is stopped leaves its test
  files as a draft in the worktree, recorded in the ledger (also when a person stops it). If tests an
  earlier run left uncommitted can't be kept as a draft, the ticket goes to a person and the worktree
  holding them stays as it is. Before the next attempt the harness checks the
  draft itself (does it build, which tests fail), and the test author is told to continue from the draft with
  that result instead of starting over. A draft that is accepted, or replaced by `harness:retest`, is
  forgotten.

Known limits: a leaf's tests go in the one configured test target, so if that target needs a simulator,
every leaf's checks do; picking a target per leaf (e.g. a package's tests for service-layer work) would
let those skip it. Tickets blocked by another system never unblock (there's no external system adapter
yet).

`agentos work [<repo>] [--ticket <title> --criterion <text>… --go]` runs it from the terminal until nothing
more can happen without a human. In the app, the repository window shows the tracker and work tree next to
the findings, policy and ledger, with Step and Run once nothing blocks agents. When only a missing or
out-of-date baseline blocks them, Run becomes **Run baseline, then Run** (a circular arrow around a small play
symbol): it runs the baseline on the current commit, rescans, and starts Run if nothing blocks agents then. A
baseline that fails on the current commit still needs a person.

### Agent runtime

Copilot CLI is the default. To use Claude Code, install `claude`, sign in, and set
`"agents": { "runtime": "claude-code" }` in `.agentos/config.json` on the default branch.
Rescan the repo and check **Agent runtime** in **Policy**. The repo runtime runs all agent roles;
a separately configured reviewer command remains a command.

Copilot uses the role's harness model and offered alternatives from Settings. Claude Code accepts
`sonnet`, `opus`, `haiku` and full Claude model IDs such as `claude-sonnet-4-6`. Its defaults are
`sonnet` for breakdown, acceptance tests and reviews, `opus` for implementation and single-owner,
and `haiku` for diagnosis. The default reviewer prefers an alias different from the implementer's.
If a model is unavailable, Claude runs retry with another Claude alias, not a Copilot model.
Configured `agents.efforts` still follow the harness cap. Claude Code passes `--effort` for `low`,
`medium` or `high` on supported versions, and for `xhigh` or `max` when advertised by the CLI.
Unsupported effort is logged and recorded as `default`.

Claude Code reports input and output tokens and a USD cost when available. USD and Copilot's AI
credits are totaled separately, never converted. A budget counts only costs in its own unit:
set a USD budget to count Claude spend, or keep an AI-credit budget and see those runs listed as
not covered. Unitless budgets still mean AI credits.

### Copilot run guard

The guard rule is tool-neutral: it decides allow, warn or deny with a reason from the role, write
scope and normalized tool call. Each agent tool needs its own adapter to translate hook calls and
replies and attach the hook for that run only. The Copilot adapter uses `preToolUse` and invokes
`agentos guard --tool copilot --run <manifest>`. The hook configuration and write-scope manifest
live in harness storage, not in the worktree or the person's `$COPILOT_HOME` (normally `~/.copilot`).
The macOS app bundles the helper; the terminal harness uses its own `agentos` executable.
Copilot's `apply_patch` calls are checked against the same write scope whether the CLI sends raw
patch text or wraps it in an arguments object.
Claude Code uses the same rules via a `PreToolUse` hook in a per-run `--settings` file in harness
storage. It does not edit `~/.claude`, the repo's `.claude/`, or `CLAUDE.md`. Versions before
Claude Code 1.0.38 run without the hook, log why, and still go through after-run verification.

| Rule | Why it applies |
|---|---|
| Deny edits, creations, moves and deletions that verification would reject as changes to locked acceptance tests or other nodes' tests. | The implementation must satisfy independently approved tests, not rewrite them. Report an incorrect test as a broken test in `.agentos-report.json`. |
| Deny writes to protected paths. | Agents cannot rewrite the project instructions, harness configuration or other protected files. |
| Deny destructive Git commands on a best-effort basis: `git push`, `git reset --hard`, `git clean`, switching or deleting branches, `git worktree`, `git update-ref` and rebasing. | Leave shared Git state alone and let the harness manage branches and worktrees. |
| Deny writes or deletions outside the run directory and its extra readable folders, including shell commands the guard can recognize. | Keep unrelated files out of the job's reach. |
| Deny writes by read-only roles except to their own report files. | A review or diagnosis reports findings without altering the work. |
| Warn on writes outside predicted paths. | Unexpected edits are useful scope feedback but may be legitimate. |

`agents.guard` is `enforce` by default (honor denials and warnings), `warn` (allow calls but record
what would have been denied or warned about), or `off` (attach no hook). A repo can inherit the
harness setting or tighten it (`off` < `warn` < `enforce`), never loosen it. **Policy** shows the
effective value and its source.

Denials and warnings appear in the live run log. Even if the run fails, each hit becomes a
`guardHitRecorded` ledger event with the run, rule, target, decision and reason. Filter **Ledger**
by that event or select a node to see its **Guard history**, which the diagnoser also uses.

The harness supports per-run hook plugins on Copilot CLI 1.x and later. When the guard is enabled
in policy but a detected CLI is older, readiness warns but does not block work. Runs proceed without
the guard, and **Activity** explains why it is off. Update Copilot CLI to enable the guard.
This is different from a missing or nonexecutable guard helper on a supported CLI:
the harness refuses to start that run. Rebuild or reinstall the harness, then retry the work.

The after-run checks are still the safety net, with or without the guard. Shell checks cannot see
every edit: missed changes to locked tests, another node's tests or protected paths still fail
verification with the same rejection.

## Packaging

The app and the harness are split so the harness core never depends on the simulator or the UI:

| Package / target | Contains |
|---|---|
| `AgentOSCore` | Model, ledger and working state, reconciler, policy, the adapter and store protocols |
| `AgentOSAdapters` | Git workspace, config-driven check runner, Copilot agents, local tracker, file stores, readiness scan |
| `AgentOSSimulation` | Mock tracker and external system, scripted agents, demo content, the `agentos` CLI |
| `AgentOSUI` | Shared panes: tracker, work tree, ledger, findings, settings |
| App (Xcode target) | Two kinds of window: **repository** (File → Open Repository…) and the **simulator** |

All four live in one Swift package, `AgentOSKit`. Dependencies point one way: Adapters, Simulation and UI
depend on Core, never the reverse. The panes read a `HarnessViewModel` and send requests to a
`HarnessActions` backend, so the same panes serve both window kinds.

## Safety

The harness does write to the repo, but only in one place: it moves its landing branch (and keeps
worktrees for it). Three rules bound that:

- **Your checkout and `main` are never changed.** Your working copy may hold uncommitted work and be open
  in Xcode; writing there would clobber it. Agents work in worktrees outside the repo folder, and you merge
  the requirement branch into `main` yourself. Nothing is pushed.
- **The harness never edits the files that steer it** (`.agentos/`, AGENTS.md, CONTRIBUTING, CODEOWNERS,
  copilot-instructions). They set its limits, so a harness that could edit them could loosen its own
  policy. They're read from `main` only, and a leaf that changes them fails its check, like changing
  someone else's tests. A suggested config is shown for you to commit.
- **Code only arrives through the landing branch, with evidence.** Any other write would skip the checks
  and the ledger.

Agent processes also get a clean environment and restricted tools (see the workspace's denied tools), and a
run that changes your refs or git config anyway is escalated. Branch refs and worktree records do live in
the repo's `.git`. Removing the `agentos/` branches and the harness's storage removes every trace of it.

The harness never creates or moves your local default branch. With publishing on it fetches only origin's
default branch each round, without fetching tags or changing your checkout; its own ref updates do not
escalate running agents. With publishing off it does not fetch. If the remote's default branch (`origin/HEAD`)
has no local copy, the scan, baseline and landing read **`origin/<branch>`** as of your last fetch; the
scan shows when that was and suggests `git fetch` or `git branch <branch> origin/<branch>`. The landing
branch is created with `--no-track`, so no upstream is written to your config.

Denied tools are a speed bump, not a wall: agents run as you, with your SSH agent and `gh` login, so a
determined agent could still reach the remote by other means. The git state check catches the local
traces; running agents without your credentials (a sandbox or separate user) is future work.

## Phases

Each phase is usable on its own.

1. **Package split and storage protocols.** File adapters; rename the folder. The simulator behaves exactly
   as before. *Done.*
2. **Readiness scan and findings pane.** Read-only, so it's safe to run on any repo. Pilot: this repo. *Done:*
   File → Open Repository…, `agentos scan [--config <file>]`. Checking simulators and SDKs waits for the configured test
   command (phase 3).
3. **Repo config and policy layers.** Settings pane with sources; a check runner driven by the config;
   baseline check on `main`. *Done:* `.agentos/config.json`, Settings window (harness limits), policy pane
   (effective values with source, checks, baseline, draft config), `agentos baseline [--config <file>]`.
   The reconciler doesn't run on real repos yet, so the effective policy is shown but not yet enforced.
4. **Real workspace.** Worktrees outside the repo, a leaf's tests in an existing target, landing on
   `agentos/main`, Copilot agents with restricted tools. Agents follow the two policy layers: the harness
   settings name the providers and models on offer, plus a default model per role (breakdown, tests,
   implementation); the repo's `agents` section may only pick among those and deny more tools. The
   policy pane shows each role's agent and model with its source, and the effective denied tools are
   passed to the agent (`--deny-tool`) instead of allowing all tools. *Done:* see The workspace;
   `agentos work`; Step / Run in the repository window; agent models in Settings.
5. **Parallel agents.** Up to *max parallel agents* nodes at a time, worktree setup serialized, a pool of
   the harness's own simulators for checks that need one, and the git state check naming the agents that
   ran together; and watching it happen: live refresh, the runs under way with their live logs, changes so
   far and worktree. *Done:* see The workspace.
6. **Clarifying questions.** Agents say what they're unsure of instead of guessing (doc 05: open questions
   and assumptions; doc 00: when unsure, escalate). Found on this repo: WORK-3 was a one-line ticket
   without acceptance criteria, became a leaf at once, and its test author guessed the wrong view.
   - **Ready check before breakdown:** a ticket without acceptance criteria, or too vague to test, isn't
     started; the harness comments with what's missing.
   - **Questions and assumptions from every agent:** the decomposer and test author return them with their
     result, recorded in the ledger. An open question stops that node (`needs input` flag, the questions
     on the ticket and in the attention list); the answer on the ticket plus `harness:retry` continues it.
     Assumptions are posted on the ticket.
   - **How much guessing is allowed**, a policy setting (see Policy).
   - **The build gate shows what it approves:** `harness:go` comes after the leaf's acceptance tests and
     assumptions are visible, since the tests are where intent gets fixed. The test author is told to
     test behaviour, not source text.

   *Done:*
   - The decomposer first checks the ticket is ready ("could someone test each criterion without guessing
     what users observe?") and answers with questions instead of children when it isn't. A preview with
     questions records nothing; you answer in a comment (or edit the ticket) and preview again. The next
     preview reads those answers, and adopting the ticket (breakdown or go) keeps them for later agents.
   - **Suggested answers:** under `autonomous`, when every question comes with a suggested answer, the work
     carries on with the suggestions and posts "💡 Proceeding on suggested answers", listing them once
     (assumptions that only restate one are dropped). The comment names only signals that work on the
     ticket: on a preview, correct a suggestion by commenting `2. Answer: <answer>` (one per line) and add
     `harness:preview`; on adopted work, comment and add `harness:retry`. `harness:breakdown` and
     `harness:go` refuse a preview when answers were given after it, so it never silently ignores them.
   - The decomposer runs in a read-only snapshot of `agentos/main` (a detached worktree, removed afterwards),
     so it reads the code and the repo's `AGENTS.md` when it splits the work. Anything it writes there is
     thrown away. If the snapshot can't be made, it splits from the ticket alone.
   - **Checked breakdowns:** after readiness and question handling, every fresh proposal is checked for
     vague rule references (such as "existing rule", "as agreed" or "see child"), path-based scope criteria
     (such as "Sources/Reader.swift is unchanged"), and siblings touching the same component without direct
     or transitive `after` ordering, and children with more than 6 acceptance criteria (more than one agent run
     can prove; even a single-child "leaf" proposal is checked for this), and the same criterion in several
     children (case, spacing and a closing full stop aside), which each child's test author would test
     again: a rule belongs to the child that builds it, and later children wait for it with `after`. Findings trigger exactly one decomposer retry with the prior proposal
     and structured findings, separate from human answers. A clean first proposal needs no retry.
     The second eligible proposal is used even if findings remain; there is never a third checker-driven call.
     Ownership wording does not suppress overlap findings: they remain advisory, so a person can accept
     a stated division of responsibility. Warnings do not open or revoke gates, stop already-authorized
     work, or become questions or assumptions.
   - Initial findings, the retry, and the second check's outcome (including a clean result) appear on the
     ticket and in ticket-keyed ledger events, even before adoption. Remaining warnings survive ledger
     replay with the preview. Adopting a matching preview creates its stored proposal without calling
     the decomposer or checker again and keeps the warning evidence. Each fresh preview or replan gets
     its own one-retry budget. Approve anyway with `harness:go`; for an adopted ticket, comment with
     corrections and add `harness:replan`. For an unadopted preview, comment or edit the ticket and add
     `harness:preview` instead. Previously stored previews without checker evidence remain readable.
   - The decomposer and test author return questions and assumptions with their result. Questions write
     `questionsRaised` and the `needs input` flag, and post a "❓ Needs input" comment with them. Tests
     written on a guess are thrown away. You answer in comments, then add `harness:retry`; without a
     comment after the question it's refused. The answer is recorded (`questionsAnswered`) and every agent
     working on the node or below it gets it as data: dated, oldest first, with later answers winning where
     they disagree. A comment containing `<!-- agentos:ignore -->` is a note for people (a diagnosis, a
     status update): it's never taken as an answer or a correction, nor shown to agents. Apart from
     answers, the decomposer and test author also see people's comments on the ticket and its parent
     (the newest, within a limit); the implementer doesn't, and works from the tests and answers. To give
     the implementer guidance, put it in the ticket's description or acceptance criteria.
   - Every leaf's tests are posted when written: files, test names and the assumptions the work rests on.
     Under `assume and report`, a leaf with assumptions waits (`needs input`). `harness:build` (or `go`)
     approves its tests as they are; a comment plus `harness:retry` has them written again with your
     feedback. Accepting a preview accepts its assumptions.
   - The Copilot test author reports in `.agentos-report.json`, which the harness reads and removes before
     the commit. Simulation hints `sim:ask` and `sim:assume`; a criterion ending in "?" makes the scripted
     decomposer ask.
   - Guesswork in Settings and in the repo config (`agents.guesswork`); a looser value is a blocker.
7. **GitHub Issues adapter**, as the first real tracker.

   *Done:*
   - `"tracker": { "type": "github-issues" }` in the repo config; `repo` defaults to the `origin` remote.
     The scan reports which tracker is used, and blocks when it can't be (unknown type, no GitHub repo, no
     `gh`).
   - Issues are tickets keyed `GH-<number>`; pull requests are left out. Acceptance criteria are the list
     under an "Acceptance criteria" heading (bullets, numbers or task list); `Blocked by:` and `Parent: #n`
     lines carry the links. Child issues are also linked as GitHub sub-issues where available.
   - An issue form, `.github/ISSUE_TEMPLATE/agentos-ticket.yml` (in this repo; copy it to yours), has
     separate Description, Acceptance criteria and Blocked by fields. The parser reads the sections GitHub
     makes from them (`### …` headings, `_No response_` for empty fields, `#12` meaning `GH-12`).
   - Signals are `harness:` labels, created in the repo on first use. Who set a label comes from the issue's
     events, so only people's labels count, as before. The status is an `agentos: <status>` label.
   - **`harness:update-test`** applies when a ticket is waiting because **another test conflicts with this
     ticket**. It records `testUpdatesApproved(files:)` for the reported test's exact file, authored by the
     approving person. An optional human comment after the harness asked is recorded as the answer to
     **How to proceed with the conflicting test** and reaches the test author's restarted prompt. The signal
     clears **Needs input** and any escalation, resets escalated attempts and both broken-test return
     budgets, and returns the node to the specified phase for test authoring. The author lists the change
     in `updatedTests`; it is kept and fingerprinted on this ticket's branch. The implementer still may
     not change it. Approval cannot reach outside the updatable test areas or into protected paths:
     no agent may change those tests. A test inside another unlanded node's test folder is also refused;
     the reply names its ticket and asks you to wait for it to land. Alternatively, change the test on
     the default branch and commit, then add `harness:retry` after the harness catches up.
   - The harness talks to GitHub through `gh api` with your login, or the account set in Settings
     (*GitHub account*; `--github-account` for `agentos work`); its pushes to GitHub use the same account.
     Agents never get the token. Since it acts as
     you, everything it writes carries a hidden `<!-- agentos -->` marker. A comment counts as the
     harness's own only when it carries that marker **and** was written by the login the harness posts
     with (read from the authenticated GitHub connection). Anyone can type the marker, so a marked
     comment from another login remains that author's comment, used or ignored according to their
     permission; it cannot ask harness questions or change which replies count as answers.
   - Polling, kept small: open issues at most every 10 seconds and after the harness's own changes;
     comments and label events only when an issue changed. Failed requests show in the activity log.
   - Only comments by people with **write, maintain or admin** repository permission count as ticket or
     parent context, answers, corrections, escalation replies or preview feedback. Bot comments and comments
     by authors with read, triage or no access are ignored, but stay on GitHub. Anyone can comment on a
     public repository, so otherwise strangers could steer agents through prompt injection. Each author's
     permission is cached for five minutes per tracker session, then refreshed even for unchanged issues.
     Failed permission requests exclude that author's input for that read and are retried on the next read;
     failures appear in the activity log. Comments written in the local app continue to count as input.
   - Description approval is saved in the ledger: the accepted body is the one current when a person
     with **write, maintain or admin** access last added a `harness:` label or edited the description
     (GitHub's `Issue.editor`). Issue authors can edit their own descriptions without write access even
     after a maintainer approved them. Later outside edits therefore do not change agent context,
     previews, adoption or replanning, including after a restart. For an adopted ticket, *Needs attention*
     names the editor and asks a person with write access to edit the description or add `harness:replan`
     to accept it. Any description edit by a person with **write, maintain or admin** access, including
     a whitespace-only change, confirms the current description. Alternatively, that person can add
     `harness:replan` without editing or commenting: the harness accepts the current description before
     replanning. Either route clears the held-edit *Needs attention* entry and updates the description
     used by subsequent agent context and previews; replanning does not approve any gates.
     When editor permission is unreadable, the accepted body is kept for the round and
     checked again next round. Before any trusted approval the current body is read as it is; the next
     trusted `harness:` label accepts it. The local tracker always reads its current description.
   - A tracker that refuses a child ticket escalates the breakdown; `harness:retry` creates the rest.
   - **Closing an issue** stops the harness's work on it: no new steps, no landing, no status updates, and
     it leaves *Needs attention* (status *Closed*, unless already proven). A running agent finishes but its
     next step doesn't start. Its flags stay in the ledger, so **reopening** the issue brings them back. An
     issue missing from the open list is read once to confirm it's closed.
   - **`harness:stop`** cancels the active run or preview on that ticket without accepting an agent
     result. It doesn't stop work on other tickets. If neither is active, the harness replies
     “Nothing to stop: this ticket has no active run.” Add `harness:retry` to resume ticket work or
     `harness:preview` to start a fresh preview.
   - **`harness:replan`** redoes an adopted ticket's plan from the ticket as it is now, e.g. after you
     changed its criteria or added a forgotten `Blocked by`. It works on the top ticket (not on its children)
     until building starts below it. The ticket keeps the answers given to questions; nothing is approved
     afterwards: preview, breakdown or go again. Its child tickets wait, paused, for that breakdown, which
     compares itself with the old one: children it contains unchanged (same title, intent and criteria) are
     kept, with their tickets, acceptance tests and approvals, and take any new dependencies. The others are
     closed as *not planned* with a comment (with the local tracker, status *Superseded*), and signals on them
     are refused. The ticket's status is *Replanned* and its children's *Paused* until then. The work tree
     shows the same statuses as the tickets; the ledger's phase is in the node's details.
   - **`harness:repin`** moves an adopted requirement to the current workflow settings and committed review
     instructions for steps that start afterward. Add it to the requirement's root ticket, not a child.
     The harness refuses it if no gate is open or if an agent is running anywhere in the requirement.
     Landed work, locked acceptance tests, open gates and approvals already given stay unchanged.
   - **Dependencies between tickets.** `Blocked by: #12` on a ticket waits until `GH-12` is proven here. On
     a ticket that's broken down, it holds every leaf unless the breakdown gave that dependency to particular
     leaves. When `GH-12` belongs to another requirement, being proven isn't enough: its work landed on
     `agentos/GH-12`, so it also waits until the waiting ticket's requirement branch (or `main`, before that
     branch exists) contains the dependency. For a merged GitHub PR, the harness checks GitHub's actual merge
     commit, including squash merges with conflict resolutions. Older recorded merges get that commit when
     unfinished work depends on them. Without a PR merge commit, the harness checks the latest landing,
     which includes the earlier ones. In that fallback, equivalent content and a landing commit no longer
     present in the repository also count. It's checked at the start of each round: work proven
     since then waits until the next one. Its requirement as a whole must also be **Done** (all its leaves
     proven, final verification passed, and merged: its pull request merged or its tip in `main`; squashing
     or rebasing it into `main` without a pull request leaves it *In review*, so merge it instead).
     Until then the ticket shows *Blocked* with "Waiting for GH-12", or "… to be merged into main" once it's
     Done but its work isn't in the selected default commit yet; merge it (and let
     catch-up bring it into the requirement branch) and it unblocks by itself. Within one requirement, proven
     is enough: the work is already on that requirement's branch.
   - **Projects board (opt-in).** With `tracker.project` (owner, number, optional `statusField` and
     `statusMap`), the board's Status field follows the harness: Specifying, Breaking down, Replanned (waits for
     preview, breakdown or go) and Paused (a replanned ticket's children) → Backlog,
     Ready, In progress, In review (checking and landing), Done. Issues not on the board are added.
     Statuses needing attention (Needs input, Needs human, Blocked) have no option by default: they stay
     `agentos:` labels and the card stays where it was. A `statusMap` entry overrides a default; `""`
     leaves the board alone for that status. One way only: moving a card never asks the harness for
     anything. Uses GraphQL and needs the `project` scope (`gh auth refresh -s project`); the scan warns
     when the board can't be read or lacks options, and an unreadable board is tried again every 5 minutes,
     with labels meanwhile.
   - Not yet: webhooks, ETags and rate-limit back-off; closing issues (the status says *Done*).
8. **Catching up with `main`.** Today `agentos/main` is created from `main` once and never follows it, so
   your later commits never reach the agents. When `main` moves and its baseline passes, the harness
   rebases `agentos/main` onto it (or merges, if rebasing would rewrite landed work you've already
   merged). Leaves in progress then rebase as usual; conflicts go to rework, as at landing. Leaves whose
   agent is running or about to start are left alone and catch up on a later round. Catch-up runs at the
   start of every round, so work started or retried in that round begins from the latest `main`; an
   unresolved catch-up conflict stays the status of its tickets after the round. A conflict waits for a
   person: the ticket comment names the files and the commands (`git switch agentos/GH-N`,
   `git merge <main commit>`), your own merge shows git's usual conflict markers, and the next round
   recognises it. The harness keeps no merge settings of its own in git (older versions wrote
   `merge=union` aids to `.git/info/attributes`, which hid the conflict; any left over are removed).
   With **Push / open pull requests** on, the round first fetches the default branch from `origin`; the
   baseline, catch-up,
   cross-requirement dependencies, merge detection and new requirement branches use
   `origin/<default branch>`, leaving local branches and your checkout untouched. A failed fetch shows
   its git error in **Needs attention** and continues with the last fetched commit; the next successful
   fetch clears the warning. With publishing off, nothing is fetched and the local default branch is used.
9. **Publishing pull requests.** The way out to the world, and the end state of concept docs 04 and 08 (every
   change a reviewed pull request). One pull request per **requirement** (a top-level ticket, or a
   composite node), opened once all its leaves are proven; single leaves are too small to review on their
   own. The **harness** pushes the branch (e.g. `agentos/WORK-1`) and opens the pull request; agents keep
   `git push` and `gh` denied. The description carries the requirement, its breakdown, which tests prove
   which acceptance criteria and the check results, with links to the evidence. With phase 7 the pull
   request links to its issue, and the issue follows the pull request's state. Governed by *Push / open
   pull requests*: the harness setting allows it (off by default), the repo may only switch it off.
   Later, in production, each leaf goes through the remote's merge queue with CI as the check runner,
   replacing the local `agentos/main` (doc 08).
10. **Several repos, one system.** Until now one repo is one system: one ledger and work tree per repo,
   components are parts of it, and other systems appear only as external dependencies. Here a system
   spans repos, possibly in different source control systems: the ledger and work tree belong to the
   system, and each node names the repo it lives in. Each repo keeps its own workspace, config, checks,
   policy and landing branch. **Integration nodes** (composites spanning repos) are proven by checks
   across them, such as contract or end-to-end tests, once their children have landed in their own repos.
   With phase 9, one requirement can become pull requests in several repos. Also covers the reverse case:
   several apps in one repo, as separate systems.
11. **Runners and clients** (concept doc 09). The harness, the machines doing the work and the people using
   it become separate parts, so an always-on Mac can do the work while laptops follow and steer it. Target
   setup: a Mac mini runs the harness and one runner (3 agent slots, 1 UI-test slot); a MacBook Air is a
   client with the manager role; more runners and viewers join later. Today everything is one process: the
   reconciler awaits agent and check `Task`s (`tasks`, `ownedRuns`), the `Workspace` makes local worktrees,
   agent output goes to `ArtifactStore.liveFile`, and the panes read a `HarnessViewModel` connected in-process.
   In steps:
   - **11a. Jobs and requests in one process.** A `Job` value (doc 09 §2) and a runner protocol in
     `AgentOSCore`. Today's worktree, Copilot agents and check runners become the **local runner**. The
     reconciler hands out jobs under claims and records results in a later round. The local runner's jobs still
     end with the app, so a restart keeps abandoning them as today; picking runs up again only applies to remote
     runners (11d). In the repository and simulator windows, Stop, Run/Pause, Rescan, Run baseline, Verify
     chain and Settings send versioned **requests** through the in-process client connection. Each action gets
     a new ID and uses the person's name from **You**. The harness records accepted requests under that name in
     the window's ledger; a settings record includes old and new values but redacts secrets. Verification
     still works without an audit write when the ledger is broken or sealed. Panes read the result through the
     connection and show a rejection's reason without replacing the prior state. Tracker changes still go
     directly to the tracker using the person's tracker identity and permissions. The local socket in #132
     will bind its commands to the same request handler.
     Do this together with the
     AgentRuntime seam (#101); the runner and its tool versions go into the run configuration fingerprint (#93).
   - **11b. Viewers on the local network.** The harness serves current state, the event stream from a ledger
     position, live agent output and evidence files over HTTP with WebSocket (Network.framework, no extra
     dependencies). It announces `_agentos._tcp` with Bonjour. The app gets File → **Connect to Harness…**,
     which opens the usual panes read-only, except for GitHub: labels, comments and tickets go straight to
     GitHub with the `gh` login on the viewer's own Mac, so GitHub's repo permissions decide, as on github.com.
     With the local tracker they need the manager role (11c). Off by default: Settings → *Let others on this
     network view*. Only this read-only view may be unencrypted, on the local network. The app declares
     `NSLocalNetworkUsageDescription` and `NSBonjourServices`, so macOS asks once for local network access; that
     needs stable code signing (today the app is signed ad hoc, which macOS may not remember, TN3179).
   - **11c. Paired managers.** Pairing exchanges keys: from here on, every manager and runner connection is
     authenticated and encrypted (TLS with the key pinned at pairing). A device paired for a named person with
     the manager role sends the requests from 11a over that connection, so a connected window can do
     everything the local one can: Stop, the Run
     switch, rescan, baseline, verify chain, and the Settings pane, with model detection run on the harness's Mac.
     Machine-bound buttons change meaning: *Open in Xcode* and *Reveal in Finder* fetch the run's branch into your
     own clone of the repo and open it there; *Open config* opens it in your own clone.
     Managers can remove pairings; a new pairing shows up on the attention list.
   - **11d. Remote runners.** `agentos runner` runs headless, as a LaunchAgent in a logged-in user session,
     because simulators and UI tests need one and a LaunchDaemon has none. It is paired once with a code shown
     by the harness, over the encrypted connection from 11c. The app installs it with `SMAppService`, so macOS
     attributes its local network access to the signed app. It opens the one connection, asks for jobs, renews
     claims with heartbeats and streams output.
     It keeps a cached clone and gets starting commits and returns results as git bundles over that connection,
     so no separate git server is needed. It needs its own Copilot CLI login. Denied tools stay as they are.
     Landing stays on the harness: merge there, landing tests as a job.
   - **11e. Runner pool.** Settings: maximum runners, slots per runner and kind. Providers later: wake a sleeping
     Mac (Wake-on-LAN), start macOS virtual machines (Virtualization framework; Apple's licence allows up to two
     extra macOS VMs per Mac; check the licence), rent cloud Macs (often rented for at least a day, so start
     only when work queues up).
   - **11f. Signed-in people.** Sign in with GitHub (device flow) instead of device pairing, so a person's
     requests and tracker labels carry the same identity. Roles per system (doc 09); which repos a person may
     change stays with GitHub.

## Pilot: this repo

The first repo to try is this one (`agent-harness-os`). The first scan (phase 2) found what was expected:
- Blocker: no repo config. Only one test entry point was found (`swift test` in `AgentOSKit`), because
  the app target has no tests.
- Warnings: no AGENTS.md or copilot-instructions; no CONTRIBUTING; `project.pbxproj` is generated by
  XcodeGen but committed (hotspot); the app target has no test target.
- Info: Swift package `AgentOSKit` using Swift Testing; the XcodeGen project; no CODEOWNERS; baseline not
  checked yet; uncommitted changes in the checkout.

Phase 3: the scan drafted a config with `xcodegen generate` as the prepare step, `swift test` in
`AgentOSKit` as the test command (`--filter {suite}` for a leaf), and an `xcodebuild build` of the app as an
extra check. Tried uncommitted with `agentos baseline --config .agentos/config.json`: it passed on `main` in
44 seconds, running `main`'s tests rather than the working copy's.

Phase 4: with `leafTests` in the config (leaf suites go in `AgentOSAdaptersTests`), the scan's only blocker
was a baseline for the new `main` commit. With that, `agentos work` starts a session and creates
`agentos/main`, leaving the checkout untouched. A first baseline run failed once on a flaky simulator test
(`contradictingWorkIsEscalatedAsARequirementsConflict`) and passed when run again. A real Copilot run on
this repo hasn't been done yet.

## Open questions

- Repo identity: should a fresh clone of the same repo pick up the old state, or start over?
- Repos with several apps or platforms: one config with several test commands, or one per product?
- How to keep landing fast when a full `xcodebuild test` takes many minutes: affected tests only, or
  batching (doc 08 §6)?
- Where do findings go when the tracker is a real one: a ticket per blocker, or only the app's pane?
