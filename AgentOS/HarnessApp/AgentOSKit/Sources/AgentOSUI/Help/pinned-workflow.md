# Pinned workflow settings

A requirement keeps the workflow settings in effect when its first gate opens (`harness:breakdown`, `harness:go` or `harness:build`). Requirements already started when you upgrade are pinned on their first round after the upgrade.

The pin includes review level, area rules, max rounds, reviewer model and the committed review instructions' contents. It also keeps guesswork, the pipeline (including tier rules), the leaf test layout, and each agent role's model and effort. Safety rules, run limits, timeouts, publishing and check commands aren't pinned.

## What can get stricter?

On the next round, stricter review levels apply: `none` < `agent` < `agent+human`. Each review area follows the same order, and adding an area rule is stricter. Guesswork can tighten from `autonomous` to `assume-and-report` to `ask`. The ledger records each tightening; loosening later doesn't undo it.

## When to repin

Work details show the values in effect and how they differ from current settings. The Policy pane counts unfinished requirements using older settings.

To use current settings for future steps, add `harness:repin` to the requirement's root ticket after it starts and when no step is running. Repinning keeps landed work, approved tests and approvals already given.
