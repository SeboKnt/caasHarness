# AI Lab — GitHub issues + OpenCode

Autonomous software agents that live entirely in GitHub issues.

```
GitHub issue (ai:task)
        │
        ▼
Cloud Scheduler ──► dispatcher (private Cloud Run service)
        │                    │
        │                    ├─ lists open issues with `ai:task`
        │                    ├─ claims one with `ai:running`
        │                    └─ starts an agent job with ISSUE_NUMBER
        │
        ▼
Cloud Run Job (OpenCode + gh)
        │
        ├─ reads the issue and every comment
        ├─ clones the repo on `ai/issue-<n>`
        ├─ implements, tests, commits
        ├─ opens a PR, merges it (squash + delete branch)
        ├─ comments on the issue and closes it
        └─ on trouble: comments, adds `ai:blocked`, stops
```

There is no database, no Pub/Sub, no Cloud Tasks, and no dashboard. Issues are
the queue, the conversation, and the audit log.

## One-command deployment

```bash
./build.sh
```

The script is idempotent. It:

1. applies the base infrastructure (APIs, service accounts, secrets, Artifact Registry)
2. builds the agent and dispatcher images with Cloud Build
3. applies the full stack, destroying the old orchestrator/worker stack
4. creates the `ai:*` labels
5. resets `monkeyTogetherStrong` to the second commit
6. closes every pull request and deletes every non-`main` branch

End-to-end verification (creates a small documentation issue, ticks the
dispatcher, and waits for the agent to merge and close it):

```bash
BOOTSTRAP=1 ./build.sh
```

## Using it

Open an issue and add the `ai:task` label. The dispatcher picks it up within
two minutes.

| Label | Meaning |
| --- | --- |
| `ai:task` | queued |
| `ai:running` | an agent job is working |
| `ai:done` | merged and closed |
| `ai:blocked` | needs a decision; stopped |
| `ai:failed` | the run failed |
| `ai:needs-human` | the agent gave up |

The agent merges its own pull requests. It only stops when it is genuinely
blocked, and it says so in the issue.

## Why it is small

- `services/dispatcher/main.py` — ~280 lines: list, claim, start, release stale.
- `services/agent/entrypoint.sh` — issue I/O plus a safety net.
- `services/agent/AGENTS.md` — the agent's contract.
- `services/agent/opencode.json` — one custom provider pointing at FreeLLMAPI.

Terraform modules: `agent`, `security`, `storage`, `freellm`, `monitoring`.

## Local access

The services are private. Use a proxy:

```bash
gcloud run services proxy ai-lab-dev-dispatcher \
  --region europe-west3 --port 8081
```

Or keep all proxies alive:

```bash
scripts/local-proxies.sh watch
```

## Relevant files

```
build.sh                       one-command deploy + repo reset + verification
terraform/                     infrastructure (no secrets in state)
services/agent/                OpenCode container, instructions, entrypoint
services/dispatcher/           GitHub issue dispatcher
scripts/local-proxies.sh       local proxies to the private services
```
