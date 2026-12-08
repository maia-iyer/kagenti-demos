# moca-egress credentials: GitHub from inside a sbx0 sandbox

A hands-on demo of [moca](https://github.com/rossoctl/moca)'s **egress
credentials** for the sandbox service (`mocactl sbx`): how an agent working
inside a sandbox — a microVM with **no network device and no secrets** — can
still clone, push, and open pull requests on GitHub *as you*, without your
GitHub token ever entering the VM.

No agent is required: `mocactl sbx run` executes commands directly in the
sandbox, so every claim can be verified by hand.

## What it demonstrates

1. Before storing a credential, the sandbox can reach GitHub (through the
   host's allowlisted egress proxy) but cannot authenticate: the guest's
   `GH_TOKEN` is the inert placeholder `moca-placeholder`, and a request
   carrying it gets `401`.
2. You hand a fine-grained PAT to the **control plane** once
   (`mocactl sbx credentials add`), outside any sandbox.
3. Afterward, `git` over HTTPS and the `gh` CLI work inside the sandbox with
   zero in-guest configuration — the host-side proxy (`moca-egress`) swaps the
   placeholder for your real token in flight.
4. The real token is **never inside the VM**: not in the environment, not in
   any file.
5. Every request the sandbox makes is recorded in the auditable egress log.
6. Deleting the credential stops injection within the proxy's cache TTL
   (default 60 s).

## How it works (one screen)

```
GUEST (microVM, per command)         KVM HOST                     CONTROL PLANE
                                     ┌──────────────────────┐
 gh / git / curl                     │ moca-egress (proxy)  │     encrypted store
 HTTPS_PROXY=127.0.0.1:3128   vsock  │  - allowlist         │     (PVC, sealed
 GH_TOKEN=moca-placeholder  ────────▶│  - credential lookup ──────▶  under KEK)
                                     │  - TLS intercept,    │     ◀── owner's
                                     │    header swap       │         headers
                                     └──────────┬───────────┘
                                                ▼
                                          api.github.com
```

- The VM has no NIC. Its only network door is a vsock to `moca-egress`, a
  systemd service on the KVM host. The guest cannot bypass it or lie about
  which sandbox it is: identity comes from which vsock listener accepted the
  connection.
- On a cache miss, `moca-egress` asks the control plane `POST
  /v1/egress/credential {sandbox, host}`, authenticated as its KVM host. The
  control plane verifies the sandbox is live **on that host**, maps it to its
  owner (you, from `mocactl sbx login`), and returns your matching
  credentials as ready-rendered headers. The host holds them only in memory,
  for at most the TTL.
- `moca-egress` intercepts TLS only for destinations you have a credential
  for, and **overwrites** whatever headers the guest sent — that is how
  `moca-placeholder` becomes your PAT mid-flight. All other allowlisted hosts
  stay opaque tunnels.
- Commands reach the VM through a **guest agent** (`remote-worker/internal/
  guestagent` in the moca repo): a small program baked into the image that
  listens on the vsock, stages each command as a tmpfs script
  (`/tmp/guest-agent/ga-cmd-N`), runs it in a parked bash, and returns
  stdout/stderr/exit code.

Two sandbox behaviors matter for the demo script:

- **Only `/workspace` persists between commands.** Each `sbx run` gets a
  fresh VM; `/tmp`, `$HOME`, installs, and processes die with it.
- **`sbx run` quotes each argument word** so it runs exactly as typed: for
  `$VARS`, pipes, `&&` chains or redirects, use `-- sh -c '...'` (or feed a
  script on stdin). See [TROUBLESHOOTING.md](TROUBLESHOOTING.md).

## Prerequisites

- `mocactl` v0.7.0+ installed (`curl -fsSL
  https://raw.githubusercontent.com/rossoctl/moca/main/scripts/install-mocactl.sh | sh`).
- `mocactl sbx login --control-plane-url https://$API_HOST` done (see
  [the sandbox quickstart](https://github.com/rossoctl/moca/blob/main/docs/sandbox/quickstart.md)).
- A sandbox-service deployment whose operator has **enabled egress
  credentials** and allowlisted `github.com` and `api.github.com`.
- A GitHub account and a **scratch git repository** you don't mind a demo
  touching (a PR and a branch will be created and deleted).
- A local clone of any git repo to run `mocactl sbx up` from (it can be the
  scratch repo itself).

Duration: about 15 minutes.

## Step 0 — Create a sacrificial GitHub PAT

On github.com → Settings → Developer settings → **Fine-grained personal
access token**:

- **Repository access:** only the scratch repo.
- **Permissions:** Contents read/write, Pull requests read/write. Nothing else.

The token's scope is the agent's limit — moca does not narrow it further.
Save it to a file (keeps it out of shell history):

```bash
nano /tmp/pat.txt        # paste, save
```

## Step 1 — Sandbox up, and fail first (the "before" picture)

```bash
cd ~/src/my-project      # any git repo root; the scratch repo is ideal
mocactl sbx up
```

Prove the sandbox can reach GitHub but cannot authenticate:

```bash
mocactl sbx run -- sh -c 'echo "GH_TOKEN=$GH_TOKEN"'
# → GH_TOKEN=moca-placeholder     (not a secret; worthless on its own)

mocactl sbx run -- sh -c 'curl -s -o /dev/null -w "%{http_code}\n" \
  -H "Authorization: Bearer $GH_TOKEN" https://api.github.com/user'
# → 401
```

**The demo in one command:** after Step 3, the same `curl` returns `200` —
same placeholder in, real you out. The proxy overwrites whatever the guest
sends.

## Step 2 — Hand the token to the coat check (once, ever)

```bash
mocactl sbx credentials presets          # see what's available
mocactl sbx credentials add github --preset github < /tmp/pat.txt
mocactl sbx credentials list             # names + destinations, never the secret
rm /tmp/pat.txt
```

The `github` preset covers both `github.com` (git over HTTPS) and
`api.github.com` (`gh`) from one PAT.

> **Wait ~60 seconds before Step 3** if you ran the Step 1 curl: the proxy
> caches a "no credential for this host" answer for up to a minute. That wait
> is also the first lesson in the cache TTL.

## Step 3 — The "after" picture

```bash
# Same placeholder, but now the proxy swaps in the real token:
mocactl sbx run -- sh -c 'curl -s -o /dev/null -w "%{http_code}\n" \
  -H "Authorization: Bearer $GH_TOKEN" https://api.github.com/user'
# → 200

# gh works too (plain word-list commands need no sh -c):
mocactl sbx run -- gh auth status
mocactl sbx run -- gh repo view <owner>/<scratch-repo>
```

A full GitHub loop — clone, branch, push, PR. Clone **into `/workspace`**,
not `/tmp` (see TROUBLESHOOTING: only `/workspace` survives between
commands):

```bash
# Run 1: clone + branch + push
mocactl sbx run -- sh -c 'cd /workspace \
  && git clone https://github.com/<owner>/<scratch-repo>.git demo \
  && cd demo && git checkout -b egress-demo \
  && echo demo > egress-demo.txt && git add . \
  && git -c user.name=You -c user.email=you@example.com commit -m "egress demo" \
  && git push origin egress-demo'

# Run 2: new VM, but /workspace/demo persisted
mocactl sbx run -- sh -c 'cd /workspace/demo \
  && gh pr create --fill --title "egress demo" --body "from my sandbox"'
```

Close the PR and delete the branch from your laptop afterward. Note there was
**zero** git/gh configuration inside the sandbox: no `gh auth login`, no
credential helper, no PAT anywhere.

## Step 4 — Prove the token never entered the VM

```bash
# The environment still holds only the placeholder:
mocactl sbx run -- sh -c 'env | grep GH_TOKEN'
# → GH_TOKEN=moca-placeholder

# No PAT-shaped string in the environment:
mocactl sbx run -- sh -c 'env | grep -E "ghp_|github_pat_" || echo "no PAT in the environment"'

# None in any file either. --exclude-dir=guest-agent stops the grep from
# matching its own staged command script (see TROUBLESHOOTING):
mocactl sbx run -- sh -c 'grep -rIlE "ghp_|github_pat_" /workspace /tmp /root \
  --exclude-dir=guest-agent 2>/dev/null || echo "no PAT in any file"'
```

`gh pr create` worked as you in Step 3, yet Step 4 finds no secret anywhere in
the VM that did it. The credential exists only in the control plane's
encrypted store and the proxy's memory.

## Step 5 — Read the egress log

```bash
mocactl sbx egress                 # per-host summary of what this sandbox reached
mocactl sbx egress --ndjson        # the full log, one JSON record per line
mocactl sbx doctor                 # end-to-end health check
```

Run from the repo root — mocactl picks up the sandbox binding from
`.sbx/sandbox.json` that `up` wrote. Expect `api.github.com` and
`github.com` entries from the demo traffic.

## Step 6 — Clean up, and watch the delete TTL

```bash
mocactl sbx credentials delete github

# Immediately after: possibly still 200 (cached). Same curl:
mocactl sbx run -- sh -c 'curl -s -o /dev/null -w "%{http_code}\n" \
  -H "Authorization: Bearer $GH_TOKEN" https://api.github.com/user'

# Wait ~60 s, run it again:
# → back to 401
```

Finish the cleanup on both sides:

```bash
# 1. On github.com: close the "egress demo" PR, delete the egress-demo
#    branch, and REVOKE the fine-grained PAT. Deleting it in moca stops
#    injection; only GitHub kills the credential itself.

# 2. Remove the demo clone so `sbx rm` has no unpulled work to complain about:
mocactl sbx run -- sh -c 'rm -rf /workspace/demo'

# 3. Delete the sandbox (or `sbx rm --force` — fine here, the work was throwaway):
mocactl sbx rm
```

## Notes

- `this sandbox service does not offer egress credentials` means the operator
  has not enabled the feature. Nothing is wrong with the local setup.
- The `github-mcp` preset (GitHub's remote MCP server) works the same way,
  but `api.githubcopilot.com` is not on the default allowlist — the operator
  must add it or the preset gets `403 destination_denied`.
- Other services (internal MCP gateways, Jira, a cluster API) use
  `credentials add NAME --host host[:port][/prefix]`, with the longest path
  prefix winning per request. The moca repo ships
  `deploy/sbx/examples/ocp-prepare-cred.sh` as the OpenShift worked example.
- Source docs: `docs/sandbox/how-to/egress-credentials.md` and
  `docs/adrs/0046-sbx-egress-credentials-owner-lookup.md` in the moca repo.

See [TROUBLESHOOTING.md](TROUBLESHOOTING.md) for the three failure modes hit
while building this demo (argument quoting, `/tmp` persistence, and a
self-matching grep).
