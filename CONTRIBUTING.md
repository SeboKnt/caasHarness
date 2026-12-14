# Contributing to caasHarness

Thank you for your interest in contributing to `caasHarness`! This project is an autonomous agent-based system for managing GitHub issues.

## Getting Started

1.  **Clone the repository**:
    ```bash
    git clone https://github.com/SeboKnt/caasHarness.git
    cd caasHarness
    ```

2.  **Environment Setup**:
    The project uses Terraform and Google Cloud Platform. Ensure you have the necessary CLI tools installed (`gcloud`, `terraform`, `gh`).

3.  **Deployment**:
    - Container images are built and pushed to GHCR automatically via GitHub Actions (`.github/workflows/build-image.yml`).
    - Infrastructure is deployed via Terraform in `terraform/` (`terraform init && terraform apply`).

## Development Workflow

Contributions are primarily managed through GitHub Issues using the `ai:task` label.

- **For New Features / Bug Fixes**:
    - Open a new issue describing your proposed change.
    - If the task is well-defined, it can be picked up by the autonomous agent if labeled `ai:task`.
    - If you are contributing manually, follow the conventions defined in `services/agent/AGENTS.md`.

- **Coding Standards**:
    - Keep changes small, minimal, and focused on the issue.
    - Always verify your changes before submitting a PR.
    - Do not commit sensitive files, credentials, or secrets.

- **Infrastructure**:
    - Infrastructure is managed via Terraform in the `terraform/` directory.
    - **Note**: The agent is restricted from executing infrastructure commands (`gcloud`, `terraform`, etc.) to maintain security. Manual infrastructure changes require human intervention.

## Submitting Changes

- Work on a feature branch.
- Open a Pull Request against `main`.
- Ensure all tests pass.
- Squash-merge your changes.

## Contact

For questions or issues, please open a GitHub issue or contact the maintainers.
