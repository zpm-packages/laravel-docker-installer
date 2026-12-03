# Laravel Docker Installer

Paste this line into Bash to bind `laracker`. To keep it, add the line to `~/.bashrc` or your Bash login profile.

```bash
laracker() (set -o pipefail; curl -fsSL https://raw.githubusercontent.com/zpm-packages/laravel-docker-installer/main/laravel-docker-installer.sh | bash -s -- "$@")
```

## Create and start an app

Run from the directory where you want the new app. The installer downloads the latest official release and reads the app's Rust or Go toolchain and Node requirements for Docker.

```bash
laracker --rust --vue --mailpit "My Rust Vue App"
```

```bash
laracker --go --svelte --mailpit "My Go Svelte App"
```

Start or update an existing Rust or Go app from its project root.

```bash
laracker --existing
```

## Options

| Option | What it does |
| --- | --- |
| `--rust` or `--go` | Select the framework. New apps default to Rust. |
| `--vue` or `--svelte` | Choose the Inertia frontend when creating an app. React is the default. |
| `--https` or `--http` | Use HTTPS on a `.test` domain (default) or HTTP on localhost. |
| `--hostname=custom-app-domain.test` | Set the HTTPS hostname. |
| `--wildcard-domains=app,dev,www` or `--wildcard-domains='*'` | Add named or all single-level HTTPS subdomains. |
| `--mailpit` | Use Mailpit when the app registers a compatible SMTP transport. Stock apps log their mail. |
| `--help` | Show all flags and environment overrides, including port overrides. |

Ports are picked and remembered per app. The script prints the URLs, a log command, and the hosts entry and local CA for HTTPS. Add the hosts entry and trust the CA on the computer running your browser. Wildcards need local DNS or individual hosts entries.

## Run commands and stop

After setup, load the generated Bash function from the app root. It uses the Docker stack for the project you are in, including when you run it from a subdirectory.

```bash
source .laravel-rust-docker/laravel.bash
```

Run migrations when you're ready to set up the database.

```bash
laravel migrate
```

To stop the stack, replace `logs -f` in the printed Compose command with `stop`. The app key and database data persist across stops and reruns.

Requires Bash 4+, curl, tar, `flock`, and Docker Compose with `up --wait`. On macOS, use Docker Desktop and install Bash, GNU coreutils, and `flock` with Homebrew. On Windows, run from WSL2 with Docker Desktop integration.

[MIT license](LICENSE)
