# Moca SBX0 comparison: Claude Managed Agents on moca's sandbox service

This demo runs Claude Managed Agents (CMA) tool calls on an Agent Substrate
cluster. A natural follow-up question is whether the same integration could run
on [moca](https://github.com/rossoctl/moca)'s **SBX0 sandbox service** instead —
moca's remote sandbox layer (`mocactl sbx`, per-`Exec` microVMs, a gRPC relay,
and per-user egress credential injection). This note records the findings: what
overlaps, what moca is missing, where it is ahead, and which parts of the
substrate integration exist only to solve problems moca does not have.

The harness is remote in both cases (Anthropic's cloud), and where it runs does
not matter here. The question is only whether the CMA harness can integrate
with SBX0's tool-execution layer as easily as it did with substrate.

## What the CMA contract actually requires

Reading the `claude-managed-agents` source (`internal/envworker/worker.go`,
`internal/runner/server.go`), the integration only has to do three things:

1. **Poll / ack / heartbeat.** A controller polls the CMA API for pending work
   items, acknowledges them, and takes over their lease (a 120 s handoff TTL
   via `expected_last_heartbeat` token chaining).
2. **Run the tool runner.** The Anthropic SDK's environment worker
   (`Sessions.Events.NewToolRunner`) executes the session's bash / file / skill
   tool calls and streams results back while heartbeating.
3. **Be cheap between turns.** Suspend idle capacity, resume quickly, pack
   densely.

Substrate's role in this demo is mostly **#3 plus plumbing** (actor lifecycle,
snapshot suspend/resume, session-ID HTTP routing, egress token swap). The CMA
contract itself — #1 and #2 — is small and **pluggable**:
`EnvironmentWorkerOptions` accepts a custom toolset (`Tools` / `ToolsFunc`).
Substrate uses the SDK's default *local* bash/file tools because the worker
runs inside the actor, but nothing requires that. The tool runner can run
anywhere, with tools that execute remotely.

## Two integration shapes for SBX0

- **Option A — brain stays outside (moca-native).** A moca-side controller
  polls CMA and runs the environment worker *outside* the sandbox, with custom
  `BetaTool`s that translate bash / file / skill calls into moca's existing
  `sandbox/v1` gRPC `Exec` calls against a lease-mode sandbox (`/workspace`
  persisted per CMA session). The VM needs **zero network egress and holds
  zero secrets** — not even a placeholder key.
- **Option B — substrate-shaped.** Run the environment worker *inside* the
  microVM as a template image, and let it egress to `api.anthropic.com`
  through moca's host proxy with the environment key injected as an egress
  credential (placeholder swapped in flight). This mirrors substrate's model,
  and moca already has the machinery for it.

Option A is the better fit for moca's architecture and trust model.

## Where SBX0 is ahead of substrate

- **Secrets never enter the VM at all (Option A).** Substrate needs an egress
  gateway that swaps a placeholder bearer token for the real
  `ANTHROPIC_ENVIRONMENT_KEY` per actor, via EgressPolicies and the K8s
  credential provider. With Option A the VM does not egress at all, so the
  gateway dance is *unnecessary*, not just reimplemented — moca's "the worker
  holds no LLM key and no orchestration" property pays off directly.
- **Per-exec isolation.** Substrate keeps one live gVisor actor per session
  for its lifetime, so anything compromised persists between tool calls.
  SBX0's default is a fresh VM per command with only `/workspace` surviving.
- **Templates with provenance and policy.** Hash-chained build provenance,
  policy-gated builds, admin reject/retire, activation leases. Substrate's
  ActorTemplates are just immutable specs.
- **Multi-user control plane** (quotas, per-user egress credentials, IBAC).
  This demo is effectively single-tenant.
- **At-least-once exec semantics on the wire** (`req_id` dedup with command
  fingerprinting in the relay contract).

## Complexity the substrate integration carries that SBX0 can forgo

- **Snapshot suspend/resume with object storage.** Substrate checkpoints actor
  memory + filesystem to GCS/rustfs and resumes sub-second. For CMA this is
  unnecessary on SBX0: session state lives at Anthropic, and the only thing
  that must survive between turns is `/workspace`, which moca already
  persists. The bucket, the transfer service account, the
  `PerTemplateSnapshotLocation` preview gate, and the 30 s idle GC loop all
  disappear; fast template-snapshot VM boot plus `/workspace` persistence is
  the functional equivalent.
- **Session-ID HTTP routing.** Substrate's `atenet-router` is replaced by the
  relay's existing `sandbox_id`-keyed gRPC streams.
- **The internal event queue.** The Valkey queue exists to serialize events
  per session; the controller could lean on CMA's own queue semantics
  instead (upstream's "Improvements" section wants to delete their queue for
  exactly this reason).
- **gVisor worker image build and WorkerPool management.** moca's
  snapshot-boot templates already solve "start fast".

## The real gaps

1. **A CMA controller ("moca-ant").** Poll, ack, first-heartbeat lease
   handoff, per-session serialization, dispatch, idle handling. This is the
   one genuinely missing component — substrate's `ate-ant` controller minus
   the actor lifecycle. moca's control plane, Redis and supervisor are
   natural hosting; this demo's scripts are a working reference for the API
   calls.
2. **A tool adapter (Option A).** Custom `BetaTool`s implementing bash /
   file / skill semantics over `Exec` / `put` / `pull`. Skills need the
   `SetupSkills` files pushed into `/workspace` automatically — moca's push
   covers the mechanism, the wiring does not exist yet. Riskiest unknown: how
   well the SDK's tool runner behaves with a fully remote toolset (the API
   supports it; nobody has exercised it this way — a small spike against
   `ToolsFunc` would settle it).
3. **Long-running worker lifecycle (Option B only).** The environment worker
   is a daemon that streams for minutes; that demands `lease+processes`
   (tracked processes, 4 h cap, security review pending sign-off) or a new
   lifecycle. Option A avoids this entirely, since the long-lived process is
   the controller, outside the VM.
4. **Cold-start SLO.** The lease handoff TTL is 120 s; a template build that
   must be activated (queued / activating) could exceed it. The CMA
   environment needs an always-active pre-warmed template.
5. **Mode choice is effectively forced.** Per-exec mode boots a fresh VM per
   tool call, which is too slow for an agent making dozens of edits, so a CMA
   integration realistically requires lease mode (Level 1, allowed by
   default).

## Architectural tensions (design choices that cut against CMA)

No wire-level incompatibility exists — the relay contract is harness-agnostic
and the toolset is pluggable — but four deliberate moca design choices
structurally conflict with what the CMA default toolset assumes:

1. **No persistent shell, no surviving processes (the serious one).** The
   SDK's default bash tool is a persistent `/bin/bash` whose cwd, env and
   background jobs survive across tool calls — agents rely on that (start a
   server, curl it two calls later). moca's exec contract is deliberately the
   opposite: every command is self-contained with stdin closed at EOF, and
   even `lease` mode kills every process at the end of each Exec (guest
   cgroup `cgroup.kill`); only `process_start`-tracked processes survive, and
   `lease+processes` is gated pending security sign-off. A remote toolset must
   emulate shell state, host a persistent shell as a tracked process over
   FIFOs, or degrade the semantics. Substrate has no such conflict: the
   actor's process tree lives for the session.
2. **Read-only rootfs, only `/workspace` persists.** Substrate's actor is a
   normal writable Linux box (`AllowedRoots: "/"`); moca's rootfs is
   read-only, system packages cannot install, and `$HOME` and `/tmp` vanish
   between commands (per-exec) or at lease end. State cached outside
   `/workspace` is silently lost.
3. **Human-centric tenancy.** The sandbox service assumes members with
   laptops (repo push/pull, per-user egress credentials, per-person quotas —
   3 sandboxes by default). A CMA environment needs one service identity
   owning a fleet of session sandboxes; the identity and quota model must
   stretch to fit.
4. **Option B fights the trust model.** An in-VM env worker is a long-lived,
   network-egressing, key-adjacent daemon — exactly what moca's security
   architecture exists to prevent (hence the `lease+processes` gate). Option
   B is not merely harder; it runs against stated invariants, which makes the
   remote-toolset route (tension 1) the path that must work.

Retired as non-issues: the command-duration cap (the SDK's bash tool caps at
295 s anyway), idle handling between turns (`/workspace` persists; moca's own
E15 measurements show lease-mode density comparable to resident), and
keepalives, streaming, connection direction and dedup, all of which map
cleanly.

## Bottom line

CMA can integrate with SBX0, and arguably more easily than with substrate:
the CMA contract's hard requirements (poll/ack/heartbeat plus a toolset) map
onto things moca already has — relay, exec streaming, persistent workspaces,
egress credential injection — while substrate's hardest machinery (memory
snapshotting, actor routing, egress gateway) solves problems moca's
architecture does not have. The build is one new controller component plus a
tool adapter.
