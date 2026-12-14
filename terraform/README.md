# Terraform

Infrastructure for the GitHub-issues + OpenCode AI Lab. There are only five
modules:

| Module | What it creates |
| --- | --- |
| `security` | three service accounts, three secret containers, IAM |
| `storage` | Artifact Registry repository for the two images |
| `freellm` | private FreeLLMAPI Cloud Run service and its data bucket |
| `agent` | dispatcher Cloud Run service, agent Cloud Run Job, Scheduler |
| `monitoring` | log bucket and optional budget |

The agent job is started by the dispatcher, never by Scheduler directly.
Scheduler calls `POST /tick` on the private dispatcher.

## First run

Images are built and pushed to GHCR via `.github/workflows/build-image.yml`.
To deploy the infrastructure:

```bash
terraform init
terraform apply
```

`images.auto.tfvars` pins images by reference.

## Secrets

`create_secret_versions` is `false`, so values never enter Terraform state. The
three secret containers are created empty:

- `ai-lab-dev-freellmapi-api-key`
- `ai-lab-dev-github-token`
- `ai-lab-dev-freellmapi-encryption-key`

Populate them with `gcloud secrets versions add ... --data-file=-`.

## Two things that must stay true

1. FreeLLMAPI stays private. `run_invoker_members` contains the owner and the
   agent service account; there is no `allUsers`.
2. The agent job timeout is at most 3600 seconds. It defaults to 3300.
