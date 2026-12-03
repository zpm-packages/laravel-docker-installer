# Laravel Rust Docker

Create a Laravel Rust app and start its Docker development stack with one command. Run this from the directory where you want the new app.

```bash
(set -o pipefail; curl -fsSL https://raw.githubusercontent.com/zpm-packages/laravel-rust-dev-tools/main/laravel-rust-docker.sh | bash -s -- --vue --mailpit "My App")
```

## Short command

Copy this Bash function into your terminal. To keep it, add the same line to `~/.bashrc` or `~/.bash_profile` for Bash login shells.

```bash
laravel-rust-docker() (set -o pipefail; curl -fsSL https://raw.githubusercontent.com/zpm-packages/laravel-rust-dev-tools/main/laravel-rust-docker.sh | bash -s -- "$@")
```

```bash
laravel-rust-docker --vue --mailpit "My App"
```

For an existing app, run from the directory that contains its `Cargo.toml`.

```bash
laravel-rust-docker --existing
```

## Options

| Option | Description |
| --- | --- |
| `[app-name]` | Create and start a new app in that directory. Defaults to `my-app`. |
| `--existing` | Start or update the application in the current directory. |
| `--vue` | Create a Vue 3 app with Inertia. |
| `--svelte` | Create a Svelte 5 app with Inertia. |
| `--https` | Serve the app at `https://app-name.test`. Enabled by default. |
| `--http` | Serve the app over HTTP on localhost. |
| `--hostname=my-app.test` | Set a custom HTTPS hostname. |
| `--wildcard-domains=app,dev,www` | Add the listed HTTPS subdomains. |
| `--wildcard-domains='*'` | Add HTTPS for any single-level subdomain. Keep the quotes. |
| `--mailpit` | Start Mailpit for a compatible SMTP mailer. Stock apps continue logging mail until an SMTP transport is configured. |
| `-h`, `--help` | Show usage. |

React is the default. Choose at most one frontend flag when creating an app. The command prints the app URL, available ports, and log command. For HTTPS, add the printed hosts entry and trust the local CA certificate on the machine running your browser. Wildcards need local DNS or individual hosts entries.

## Environment overrides

Ports are chosen and remembered per app. To require a specific port for one run, prefix the short command:

```bash
LARAVEL_DOCKER_HTTPS_PORT=8443 laravel-rust-docker --existing
```

| Variable | Description |
| --- | --- |
| `LARAVEL_DOCKER_HTTPS_PORT` | HTTPS port. Prefers `443`, then starts looking at `8443`. |
| `LARAVEL_DOCKER_APP_PORT` | App HTTP port. Prefers `8000`. |
| `LARAVEL_DOCKER_VITE_PORT` | Vite HTTP port. Prefers `5173`. |
| `LARAVEL_DOCKER_REVERB_PORT` | Reverb HTTP port. Prefers `8080`. |
| `LARAVEL_DOCKER_MAILPIT_PORT` | Mailpit web port. Prefers `8025`. |
| `LARAVEL_DOCKER_DOMAIN` | Default HTTPS hostname, overridable with `--hostname`. |
| `LARAVEL_DOCKER_NODE` | Numeric Node Docker tag override, such as `24` or `24.11.1`. |
| `LARAVEL_DOCKER_HEALTH_PATH` | Override the app health route. |
| `LARAVEL_DOCKER_WAIT` | Compose health timeout in seconds. Default `120`. |

To save a variable for your user, add its `export` line to your Bash startup file. An administrator can set exports for Linux login shells in `/etc/profile.d/laravel-rust-tools.sh`. Leave port overrides unset for automatic assignment.

## Database and stopping

New apps use cookie sessions in their local `.env` so the welcome page works before database setup. Run migrations yourself from the app directory when you need database-backed features.

```bash
docker compose --env-file /dev/null -f .laravel-rust-docker/compose.yaml run --rm --no-deps -T --entrypoint bash init -c 'cargo run --locked -- migrate'
```

To stop the stack and keep its data, replace `logs -f` in the printed log command with `stop`.

## Requirements

Use Bash 4+, curl, tar, GNU coreutils, `flock`, and Docker Compose with `up --wait`. On macOS, use Docker Desktop and install Bash, coreutils, and `flock` with Homebrew. On Windows, run in WSL2 with Docker Desktop integration enabled.

[MIT license](LICENSE)
