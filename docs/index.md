# Docs Index

This directory contains deeper reference docs for engineering and agent workflows.

## Documents

- `docs/architecture.md`: Contract and test architecture, core flows, and invariants context.
  - Includes Jane token/rewards architecture coverage for `src/jane/` and `MarkdownController` interactions.
  - Includes the LCC vault domain for `src/lcc/`, including `LCCVault`, `LCCVaultFactory`, and USD3 Notification Vault (`USD3l`) integration.
- `src/lcc/README.md`: auditor-facing LCC mechanics deep-dive with Mermaid diagrams (epoch phases, funding/slash/auction flows, worked examples).
- `docs/lcc-deferred-epochstate-repack.md`: commit-pinned decision record for the deferred LCC storage repack (NOT implemented).
- `docs/lcc-deferred-full-closeout-bounce.md`: measured decision record for the deferred full-closeout bounce design.
- `docs/lcc-deferred-partial-withdraw.md`: decision record for deferring user-directed partial withdrawals.
- `docs/deferred-f04-dead-tranche.md`: commit-pinned decision record for deferred F-04 part 2, dead-tranche recapitalization (NOT implemented; the shelved design and its validation findings).
- `docs/tech-stack.md`: Toolchain, Foundry profiles, and environment requirements.
- `docs/deployment.md`: CI workflow behavior and execution model, plus the mainnet authority register.
- `deployments/production.json`: deployed production addresses, keyed by chain (Ethereum: core, governance, LCC family; Base: governance).
- `docs/operations-runbook.md`: Incident and operator procedures, including USD3 pending-loss admission and borrow windows, LCC auction outages, bounces, registry migration, policy re-enablement, and factory ownership rotation.
- `docs/doc-gardening.md`: Ongoing documentation maintenance checklist and guardrails.

## Primary Entry Points

- Human quick start: `README.md`
- Agent operational guide: `AGENTS.md`
- Claude compatibility loader: `CLAUDE.md`
