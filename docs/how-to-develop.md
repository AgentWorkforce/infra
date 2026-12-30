# How to develop

You can edit the dashboard or the Mac app and see the result before you
merge or deploy. Start with [setup](#set-up-once) on a new machine. You
only need Docker for the full stack.

| I want to… | Start here | Where my changes go |
| --- | --- | --- |
| Try a layout or an empty state | [Design workbench](#design-workbench) | Synthetic data, no login |
| See my dashboard edits with real sessions | [Dashboard on staging](#dashboard-on-staging) | Local UI, shared staging data |
| Change a Control API and its UI together | [Local Control](#local-control) | A database on this computer |
| Edit Swift or Rust | [Mac app](#mac-app) | A separate app for staging or local data |
| Test session uploads, reads or messaging locally | [Full stack](#full-stack) | Local services and storage |
| See a teammate’s sessions | [Two-machine test](#two-machine-test) | Selected sessions in a shared workspace |

**Staging is live.** A save, upload or delete there affects other people.
Use a test workspace and only run code you trust with your signed-in account.
For experiments that change data, start with local Control.

## Set up once

If you need a fresh checkout, open Terminal in your projects folder and run

```sh
git clone https://github.com/AgentWorkforce/infra.git
cd infra
```

Run the remaining commands **from the root of `infra`**. Keep the repositories
side by side. Skip any clone you already have. Each launcher uses the branch
and uncommitted edits in the corresponding checkout.

For the dashboard, use Node 24.5 or newer and npm. The repository is named
`relay-web` on GitHub. The launchers expect its folder to be named `relay-webapp`.

```sh
git clone https://github.com/AgentWorkforce/relay-web.git ../relay-webapp
(cd ../relay-webapp && npm ci)
```

For either dashboard mode with sign-in, also install Control. Its development
dependencies include Playwright, which opens Chrome for the staging preview.

```sh
git clone https://github.com/AgentWorkforce/relay-control.git ../relay-control
(cd ../relay-control && npm ci)
```

For Mac-only work on staging, skip the Node setup and go straight to
[Mac app](#mac-app).

## Design workbench

```sh
(cd ../relay-webapp && npm run design)
```

Open [the workbench](http://127.0.0.1:5174/). Pick a scenario, edit a
component in `../relay-webapp/src` and save. The page updates immediately.
Try **No sessions** or **Service error** to check a state that is hard to
reproduce with real data. Press Ctrl-C to stop.

## Dashboard on staging

Requires [both dashboard checkouts](#set-up-once), Google Chrome and a staging account.

```sh
node scripts/dev/dashboard.mjs staging
```

1. Sign in to [staging](https://app.public-staging.agentrelay.com/) in the
   temporary Chrome window that opens. Check the workspace name.
2. Look for **LOCAL UI · LIVE STAGING** in the bottom right. Leave that tab
   open. Your usual browser shows the deployed version at the same URL.
3. Change a heading in `../relay-webapp/src` and save. The preview rebuilds
   and reloads the page. Finish any form edits before saving source files.

The preview substitutes your compiled HTML, JavaScript and CSS in that tab.
Staging still supplies login, runtime flags, API responses and files from
`public/`. Your browser handles the session. Never paste cookies or tokens
into a config file. Close the preview tab or press Ctrl-C to stop.
If your sign-in provider refuses the temporary browser, try a staging
password if your account supports one, or use [local Control](#local-control).

## Local Control

Start with [both dashboard checkouts](#set-up-once). This runs Vite and the
Control development server with PGlite, an embedded Postgres database.

```sh
node scripts/dev/dashboard.mjs local
```

1. Wait for **Local Control ready**. Open [local login](http://127.0.0.1:5173/login)
   in Chrome.
2. Type the `XXXX-XXXX` code from that page into the **same terminal** and
   press Return. The browser should show **Dev Owner** in **Default**.
3. Open **Settings**. Edit `../relay-control/src` and wait for Control to
   restart, then refresh. Edits in `../relay-webapp/src` hot reload.

**Sessions can show a load error here.** This server has no session reader,
ingest service or Relaycast. Use the full stack to test those features.

Press Ctrl-C to stop both servers. Ports 5173 and 8787 must be free.
The database stays in `~/.local/share/relay-dev/control`. Use synthetic data
only and keep both ports on loopback. The harness uses fixed test credentials.
To try a migration without changing your usual database, run this instead.

```sh
RELAY_LOCAL_DB="$(mktemp -d)/control" node scripts/dev/dashboard.mjs local
```

## Mac app

On an Apple Silicon Mac, install Xcode with the macOS SDK and a current Rust
toolchain with Cargo. Start with staging to avoid running any local services.
Run these commands from `infra`, skipping the clone if you already have
`../relay-app`.

```sh
git clone https://github.com/AgentWorkforce/relay-app.git ../relay-app
./scripts/dev/mac.sh staging
```

The first run builds **Agent Relay Stage Dev** in `~/Applications` and opens
it. Sign in from that app. Check the name before uploading anything. Its
service, socket and data directory are separate from your regular app.
macOS may ask you to approve a locally signed build or its background service.

**After editing, quit just the development app with Command-Q.** Leave
the background core running. Choose the command that matches your edit.

| What changed? | Rebuild and open |
| --- | --- |
| Swift views or resources in `../relay-app/macos` | `./scripts/dev/mac.sh staging ui` |
| Rust in `../relay-app/desktop-core`, Cargo inputs or the generated bridge | `./scripts/dev/mac.sh staging full` |
| Nothing, just reopen the existing app | `./scripts/dev/mac.sh staging` |

The app and helper each have a fixed backend. Run
`./scripts/dev/mac.sh staging check` to verify both and print the site.
The staging build uses its own `agentrelay-stage-dev://` links. Links for
the distributed Alpha build still target Alpha.

## Full stack

Use this when a test needs real uploads and reads on local storage.
Follow the [full setup guide](dev-launcher.md) for Docker, sibling services,
Google sign-in and HTTPS first. Use a disposable test host for steps that
require the fixture CA. **Do not run `make local-trust` on a daily-use Mac.**

In terminal one, check the setup, then start the stack.

```sh
./dev.sh --check --no-desktop
./dev.sh --no-desktop
```

Open [the local dashboard](http://localhost:3100/cloud/dashboard/).
Use `localhost` for the Google callback. The dashboard hot reloads. Backend
edits trigger container builds and rollouts, which take longer.

For native testing, use the [Mac prerequisites](#mac-app) and run this in
terminal two, also from `infra`.

```sh
./scripts/dev/mac.sh local
```

This opens **Agent Relay Lab** against `http://localhost:3100`.
Use `local ui` and `local full` for rebuilds. The `--no-desktop` flag lets you
work in `relay-app` directly. The older integrated Desktop launcher expects
a sibling named `relay-desktop`.

Quit the test UI, then press Ctrl-C in terminal one and wait for the
launcher to restore the services. Next time you can reuse the configured
cluster with `./dev.sh --no-desktop --reuse-containers`.

## Two-machine test

Being on the same Wi-Fi does not connect two local installations. For a
quick test, use staging with a separate account for each person and one
shared test workspace.

1. On both machines, verify the staging site and workspace. Start a harmless
   test session on each with distinct text such as `TEST_BLUE` and `TEST_RED`.
2. In **My sessions**, check only the test session and click **Upload selected**.
   Each owner should verify the other tester has read access. Workspace
   membership alone may be insufficient.
3. In the staging dashboard, find both markers and check the authors.
   Add a message on the second machine and confirm it appears on the first.
   End the test sessions when done. Selected sessions keep syncing.

If data must stay on the LAN, skip staging. You need one shared installation
with private DNS, trusted HTTPS for the site and advertised services, and
Desktop builds targeting that site. The stock launchers bind to loopback.
They do not set up a LAN server. Keep the development API and database private.
