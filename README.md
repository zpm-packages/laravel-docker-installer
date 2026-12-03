# Laravel Rust Dev Tools

Create a Laravel Rust app, then start its Docker development stack. Use these GitHub commands once the scripts are published to `main`.

## 1. Create an app

Run one line from the directory where you want the app. React is the default.

```bash
(set -o pipefail; curl -fsSL https://raw.githubusercontent.com/zpm-packages/laravel-rust-dev-tools/main/create-laravel-rust.sh | bash -s -- "My React App")
(set -o pipefail; curl -fsSL https://raw.githubusercontent.com/zpm-packages/laravel-rust-dev-tools/main/create-laravel-rust.sh | bash -s -- --vue "My Vue App")
(set -o pipefail; curl -fsSL https://raw.githubusercontent.com/zpm-packages/laravel-rust-dev-tools/main/create-laravel-rust.sh | bash -s -- --svelte "My Svelte App")
```

| Option | Description |
| --- | --- |
| `[app-name]` | New directory name. Defaults to `my-app`. |
| `--vue` | Scaffold Vue 3 with Inertia. |
| `--svelte` | Scaffold Svelte 5 with Inertia. |
| `-h`, `--help` | Show usage. |

Choose at most one frontend flag. Vue and Svelte use Docker or local Node.js and npm to generate the lockfile.

## 2. Start Docker

Start Docker, then run one line from inside the app directory containing `Cargo.toml`.

```bash
(set -o pipefail; curl -fsSL https://raw.githubusercontent.com/zpm-packages/laravel-rust-dev-tools/main/laravel-rust-docker-installer.sh | bash -s --)
(set -o pipefail; curl -fsSL https://raw.githubusercontent.com/zpm-packages/laravel-rust-dev-tools/main/laravel-rust-docker-installer.sh | bash -s -- --hostname=my-app.test --wildcard-domains=app,dev,www)
```

| Option | Description |
| --- | --- |
| `--https` | Enable HTTPS at an `app-name.test` hostname derived from the folder name. |
| `--hostname=my-app.test` | Set a custom `.test` hostname and enable HTTPS. |
| `--wildcard-domains=app,dev,www` | Add the listed subdomains and enable HTTPS. |
| `--wildcard-domains='*'` | Enable HTTPS for any single-level subdomain. Keep the quotes. |
| `--mailpit` | Request a local inbox for a compatible SMTP mailer. Falls back to app logs when SMTP is unavailable. |
| `-h`, `--help` | Show usage. |

The default app URL is [http://localhost:8000](http://localhost:8000/). For HTTPS, add the printed hosts entry and trust `.laravel-rust-docker/local-ca.crt` on the machine running your browser. Wildcards need local DNS or individual hosts entries.

### Environment overrides

Put overrides before `bash` in the same command:

```bash
(set -o pipefail; curl -fsSL https://raw.githubusercontent.com/zpm-packages/laravel-rust-dev-tools/main/laravel-rust-docker-installer.sh | LARAVEL_DOCKER_APP_PORT=8100 LARAVEL_DOCKER_VITE_PORT=5180 bash -s --)
```

| Variable | Description |
| --- | --- |
| `LARAVEL_DOCKER_APP_PORT` | App HTTP port. Default `8000`. |
| `LARAVEL_DOCKER_VITE_PORT` | Vite HTTP port. Default `5173`. |
| `LARAVEL_DOCKER_REVERB_PORT` | Reverb port in HTTP mode. Default `8080`. |
| `LARAVEL_DOCKER_MAILPIT_PORT` | Mailpit web port. Default `8025`. |
| `LARAVEL_DOCKER_HTTPS_PORT` | HTTPS port. Default `443`. |
| `LARAVEL_DOCKER_DOMAIN` | Alternative to `--hostname` for choosing the `.test` hostname in HTTPS mode. |
| `LARAVEL_DOCKER_NODE` | Numeric Node Docker tag override, such as `24` or `24.11.1`. |
| `LARAVEL_DOCKER_HEALTH_PATH` | Override the app health route. |
| `LARAVEL_DOCKER_WAIT` | Compose health timeout in seconds. Default `120`. |

### Database and logs

Apply migrations manually from the app directory when you need to initialize the schema:

```bash
docker compose --env-file /dev/null -f .laravel-rust-docker/compose.yaml run --rm --no-deps -T --entrypoint bash init -c 'cargo run --locked -- migrate'
```

Replace `migrate` with `migrate:status` to inspect the schema. The installer prints the log command. Replace its final `logs -f` with `stop` to shut down the stack and keep its data.

### Requirements

Use Bash, curl, tar, and GNU coreutils. Docker setup also needs Bash 4+, `flock`, and Docker Compose with `up --wait`. On macOS, use Docker Desktop and Homebrew Bash, `flock`, and coreutils. On Windows, run the commands inside WSL2 with Docker Desktop integration enabled.

[MIT license](LICENSE)
