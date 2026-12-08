# Troubleshooting

The three failure modes below were all hit while running this demo. Each one
is the system working as designed, not a bug.

## 1. `ga-cmd-N: line 2: echo "GH_TOKEN=$GH_TOKEN": command not found`

```
% mocactl sbx run -- 'echo "GH_TOKEN=$GH_TOKEN"'
/tmp/guest-agent/ga-cmd-10: line 2: echo "GH_TOKEN=$GH_TOKEN": command not found
```

**Cause.** `mocactl sbx run -- CMD ...` passes the command as a list of
**words**, quoting each so it runs exactly as typed. A single-quoted string
containing quotes is one word, so the guest agent's staged script ends up
with the whole string — quotes included — as a command name.

**Fix.** Wrap anything containing `$VARS`, quotes, pipes, `&&` or redirects
in `sh -c`:

```bash
mocactl sbx run -- sh -c 'echo "GH_TOKEN=$GH_TOKEN"'
```

Plain word-list commands need no wrapper:

```bash
mocactl sbx run -- gh auth status
```

Longer scripts can go on stdin instead:

```bash
mocactl sbx run <<'EOF'
set -e
echo "GH_TOKEN=$GH_TOKEN"
EOF
```

The quoted `<<'EOF'` matters: it stops the local shell from expanding
`$GH_TOKEN` on the laptop — it must expand inside the sandbox.

## 2. `cd: /tmp/demo: No such file or directory`

```
% mocactl sbx run -- sh -c 'cd /tmp/demo && gh pr create ...'
sh: line 1: cd: /tmp/demo: No such file or directory
```

**Cause.** In the default `per-exec` mode, **each command runs in a VM of its
own, removed when it returns**. Only `/workspace` persists between commands;
`/tmp`, the home directory, installs and every process die with the VM. A
clone into `/tmp` in one `sbx run` is gone by the next one.

This is a security property: anything a compromised process stashed in
`/tmp` — a stolen cookie, an installed backdoor — dies with the VM after
every command.

**Fix.** Clone into `/workspace`, or do the whole sequence in one command:

```bash
mocactl sbx run -- sh -c 'cd /workspace && git clone ... && cd demo && git push ...'
mocactl sbx run -- sh -c 'cd /workspace/demo && gh pr create ...'   # works now
```

Verify the rule in two commands:

```bash
mocactl sbx run -- sh -c 'echo hi > /tmp/x; echo hi > /workspace/y'
mocactl sbx run -- sh -c 'ls -l /tmp/x /workspace/y'
# → /tmp/x: No such file or directory, but /workspace/y is there
```

A warm guest that keeps `/tmp` between commands is available as
[lease mode](https://github.com/rossoctl/moca/blob/main/docs/sandbox/how-to/lease-mode.md)
(`mocactl sbx lease`) if the deployment allows it.

## 3. The Step 4 grep matches `/tmp/guest-agent/ga-cmd-10`

```
% mocactl sbx run -- sh -c 'grep -rIlE "ghp_|github_pat_" /workspace /tmp /root 2>/dev/null || echo ...'
/tmp/guest-agent/ga-cmd-10
```

**Cause.** The grep found **itself**. The guest agent stages the command text
as a tmpfs file (`/tmp/guest-agent/ga-cmd-N`) before running it, and the
script contains the literal pattern `github_pat_`. The only PAT-shaped string
in the VM was the search string.

**Fix.** Exclude the agent's scratch directory:

```bash
mocactl sbx run -- sh -c 'grep -rIlE "ghp_|github_pat_" /workspace /tmp /root \
  --exclude-dir=guest-agent 2>/dev/null || echo "no PAT in any file"'
```

## Background: the guest agent

Commands reach the VM through a **guest agent** — a small Go program baked
into the sandbox image (`remote-worker/internal/guestagent` in the moca
repo) that listens on the vsock, stages each command as a tmpfs script, runs
it in a parked bash, and returns stdout/stderr/exit code. It is the command
door into the VM, where `moca-egress` on the host is the network door out.
Its scratch files are deleted right after the command runs and live in
memory only.
