# AgentOSKit

The harness from the [AgentOS Harness app](../README.md) as a Swift package. The code is kept as
simple as the concepts allow. Comments marked *Production:* say what a real system would need on top.

| Target | What |
|---|---|
| `AgentOSCore` (library) | The harness: model, ledger, reconciler, policy, and the protocols for everything outside it (tracker adapter, workspace, check runner, agents, ledger/ticket/artifact stores). No UI, files or processes. |
| `AgentOSAdapters` (library) | Real adapters: file stores, the local tracker, the SwiftPM and config-driven check runners, the baseline runner, Copilot CLI agents (denied tools, a model per role), the read-only readiness scan, and the real-repo workspace and session (worktrees outside the repo, landing on `agentos/main`). |
| `AgentOSSimulation` (library) | The simulated world: a generated git monorepo, the other team's system, scripted agents, demo tickets. `Simulation` wires everything together. |
| `AgentOSUI` (library) | The SwiftUI panes (tracker, work tree, ledger, readiness findings, policy) and `HarnessViewModel`, which any backend can drive. Ticket text is rendered as Markdown with [MarkdownUI](https://github.com/gonzalezreal/swift-markdown-ui), the package's only external dependency. |
| `agentos` (executable) | Runs the whole demo in the terminal, with the human steps scripted; scans a real repo, runs its baseline, and runs Copilot agents on it (`work`). |
| `AgentOS…Tests` | Ledger rules and policy resolution (Core), file stores, the readiness scan, the check runners and the repository workspace with fake agents (Adapters), and the flows with a fast fake check runner (Simulation), in Swift Testing. |

Dependencies point one way: Adapters, Simulation and UI depend on Core, never the reverse. So the
harness can run on a real repo by swapping adapters, without touching the reconciler.

```bash
swift run agentos demo [--agents scripted|copilot] [--dir <path>] [--keep]
swift run agentos tree|verify --dir <path>
swift run agentos scan <repo path> [--config <file>]
swift run agentos baseline <repo path> [--config <file>]   # the repo's checks on main; --config tries one, unrecorded
swift run agentos mcp [<repo path>]                        # read one repo's harness state over stdio
swift run agentos work <repo path> [--ticket <title> --criterion <text> --go]   # Copilot agents on the local tracker; lands on agentos/main
swift test --build-system native
```

`scan` reads the config committed on the default branch unless you supply `--config <file>` to
check a draft before merging. A trial scan records nothing and reports the baseline as info only:
`Baseline not checked for a trial config`. Use `agentos baseline <repo path> --config <file>` to run
the draft's checks. The scan exits 1 if any finding is a blocker, or 0 otherwise.

For MCP client setup and available tools, see [MCP server](../docs/real-repo-mode.md#mcp-server).

The demo exits with 0 only if the epic is proven, a merge conflict was reworked, the contradicting
requirement was escalated and the ledger chain is intact. It uses a temporary folder unless you pass `--dir`.

Tests use the native build system for now: with Xcode 27.2's default build system, timing-sensitive tests
fail at random.

Every target in `Package.swift` lists every module of this package it imports, even one it already gets
through another dependency (`PackageDependencyTests` checks this). SwiftPM only recompiles a target when a
listed dependency changes, so an unlisted one can change a type's layout under it: the stale test code
then crashes with signal 11 or fails to link. If that still happens, `rm -rf .build` and run it again.

## How it works

The agents build a *product*: one git monorepo the harness creates in its data folder (`workspace/repo`).
There, each folder in `Sources/` is a component (module) and each folder in `Tests/` is one leaf's
acceptance tests. `Package.swift` is generated from the folders and never
committed. Every leaf works on its own branch in its own working copy (`workspace/worktrees/<node>`) and
may touch several components (a vertical slice, doc 08 §1).

Each reconciler round:

1. checks the ledger's hash chain (a broken chain is a safe stop),
2. reads human signals (labels) from the tracker and state changes from the other team's system,
3. advances every node one step: break down → acceptance tests on the leaf's branch → build → pre-check
   of its own tests,
4. runs the landing queue one leaf at a time: rebase onto `main` (conflict → rework), run *all* tests
   (another node's test fails → requirements conflict, escalated), merge,
5. projects statuses and comments back to the tracker.

Every decision is an event in the ledger (`ledger.jsonl`); the working state is rebuilt from it after a
restart.

## Where the concepts live

| Concept (doc) | Code (in `Sources/AgentOSCore/` unless noted) |
|---|---|
| Work Node, phases, gates, flags, typed links (02, 00 §typed links) | `Model/Model.swift`, `Ledger/WorkingState.swift` |
| Ledger: append-only, hash chain, compare-and-swap, idempotent (04 §7) | `Ledger/Ledger.swift`, `Ledger/LedgerEvent.swift` |
| Storage behind small protocols, file adapters first (04 §8) | `Storage/Stores.swift`, `AgentOSAdapters/Stores/FileStores.swift` |
| Tracker adapter: signals in; comments and statuses out (03, 05) | `Tracker/TrackerAdapter.swift`, `AgentOSAdapters/Tracker/` |
| Deliberate signals, preview ("what you saw is what you get"), readiness (05) | `Reconciler/Reconciler.swift` (intake), `Reconciler/Policy.swift` |
| Reconciler round, one step per node, safe stop, restart recovery (07) | `Reconciler/Reconciler.swift` |
| Builder ≠ checker; locked acceptance tests; evidence pinned to a commit (02, 04, 08 §2) | `Reconciler.preCheck`, `Reconciler.land`, `Ledger.validate` |
| Vertical-slice leaves with a touch set; one test target per leaf (08 §1–2) | `NodeSpec.touches`, `NodeSpec.testTarget`, `Planner.childSpecs` |
| Leaf check: a node small enough is built as it is (02 §4, 05 §9) | `Reconciler.breakDown`, `EventKind.becameLeaf` |
| Branch per leaf, parallel build, optimistic landing queue (08 §4) | `Workspace/Workspace.swift` (protocol), `AgentOSSimulation/Workspace/SimulationWorkspace.swift`, `Reconciler.land`, `WorkingState.landingQueue` |
| Rework on merge conflict; requirements conflict → human (08 §5) | `Reconciler.land`, `Policy.maxReworks` |
| Escalation: attempt limit and the no-progress rule (02 §7) | `Policy.escalationReason` |
| Run budget per ticket; a diagnoser explains escalations | `Policy.maxAgentRuns`, `Reconciler+Diagnosis.swift`, `AgentOSAdapters/Agents/CopilotDiagnoser.swift` |
| External dependency in another system (03) | `Tracker/ExternalDependencySource.swift`, `AgentOSSimulation/External/MockExternalSystem.swift` |
| Observability: tree, attention list, ledger log (06) | `AgentOSUI/` |
| Readiness scan of a real repo: read-only, findings recorded in the ledger (01) | `Model/Readiness.swift`, `Ledger.record(_:)`, `AgentOSAdapters/Readiness/`, `AgentOSUI/FindingsPane.swift` |
| Two policy layers: harness limits, repo config may only tighten (04 §8) | `Config/` (`RepoConfig`, `HarnessSettings`, `EffectivePolicy`), `AgentOSUI/PolicyPane.swift` |
| Baseline: checks pass on main before any work (08) | `Baseline` in `Model/Readiness.swift`, `AgentOSAdapters/Checks/CommandCheckRunner.swift` (`BaselineRunner`) |
| Real repo: worktrees outside the repo, leaf tests in its own folder, protected paths, landing by update-ref (08) | `AgentOSAdapters/Workspace/` (`RepositoryWorkspace`, `RepositorySession`), `Policy.protectedPathViolations`, `Reconciler.protectedTestsViolation` |
| Agents follow the policy layers: denied tools, a model per role (04 §8) | `Config/AgentModels.swift`, `EffectivePolicy.agentModels`, `AgentOSAdapters/Agents/CopilotAgents.swift` (`denyPatterns`) |

## Deliberate simplifications

- One process, with steps run one after another. There is no leader election or fencing. Leaves are still
  "parallel" where it matters for conflicts: each starts from the `main` of its time on its own branch.
- One repo and one profile, so the tree is at most two levels (an epic and its leaves) and there are no
  integration nodes. The leaf check is reduced to "would the breakdown give more than one child?"; if
  not, the ticket itself becomes the leaf (`EventKind.becameLeaf`). Going up the V is: the epic is proven
  when all leaves landed.
- No touch-set scheduling (doc 08 §4 layer 1), no batching in the landing queue, no leases.
- The scripted agents "implement" by writing each criterion as a *fact* in every component they touch
  (`"temperature unit": "Celsius"`). That's trivial, but it causes real merge conflicts and real
  regressions, and the checks are real `swift test` runs.
- No spec changes: a requirements conflict stays escalated. In production a human edits one of the
  tickets, which re-plans the affected nodes.
- One policy profile. No security or safety profiles, and no human review gate before merge.
- The ledger is a local JSONL file (`FileLedgerStore`). Production would use a database and external anchoring (doc 04 §7).
