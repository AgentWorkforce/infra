# AgentWorkforce Infrastructure

Install Agent Relay in your own cloud account. This repository provides the infrastructure and application packages operators use to bring the services online.

## Get started

Start with the [Agent Relay getting-started guide](https://agentrelay.com/docs/getting-started). See the [repository guide](docs/repository-guide.md) for supported install paths, platform guides, requirements and releases.

## Deploy to Render

[![Deploy to Render](https://render.com/images/deploy-to-render-button.svg)](https://render.com/deploy?repo=https://github.com/AgentWorkforce/infra)

One click creates the core Agent Relay stack (dashboard, Control API,
Relaycast and Postgres) in your own Render account from
[`render.yaml`](render.yaml). It costs roughly $50 a month in paid Render
plans. Session history is a separate, optional tier. See
[Deploy Agent Relay on Render](docs/render-install.md) for first sign-in,
limits and upgrades.

This repository is BUSL-1.1 (see [LICENSE](LICENSE) and [NOTICE](NOTICE)), and
the deployed images carry their own licenses. Self-hosting for your
organization's internal use is permitted within each license's free-use terms,
including any limits on production use. A hosted or managed offering to third
parties is not, and Enterprise (`ee/`) features are not included. See
[Licensing](docs/render-install.md#licensing).

## Local application development

For application development with the sibling Next app, editable dashboard and
Desktop hot reload, start with [`./dev.sh`](docs/dev-launcher.md). It checks
required sibling repositories and local Google OAuth configuration before
starting. Container readiness and full application E2E are reported separately.
