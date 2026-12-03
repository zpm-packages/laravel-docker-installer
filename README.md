# Laravel Docker Installer

## Install `laracker` system-wide

Run this once from any directory in Bash. It uses `sudo` to install a launcher at `/usr/local/bin/laracker` for every user. The launcher stays installed after logout and reboot and runs the current installer from GitHub each time you call it.

```bash
(set -o pipefail; curl -fsSL https://raw.githubusercontent.com/zpm-packages/laravel-docker-installer/main/laravel-docker-installer.sh | bash -s -- --install)
```

If you previously loaded the Bash function with `--shell`, remove its setup line or function from your startup file and open a new terminal to pick up the installed launcher.

## Create and start an app

Run as your regular user from the directory where you want the new app. The installer downloads the latest official release and reads the app's Rust or Go toolchain and Node requirements for Docker.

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
| `--no-host-setup` | Print the HTTPS setup instructions for a separate browser host. |
| `--hostname=custom-app-domain.test` | Set the HTTPS hostname. |
| `--wildcard-domains=app,dev,www` or `--wildcard-domains='*'` | Add named or all single-level HTTPS subdomains. |
| `--mailpit` | Use Mailpit when the app registers a compatible SMTP transport. Stock apps log their mail. |
| `--help` | Show all flags and environment overrides, including port overrides. |

Ports are picked and remembered per app. The script prints the URLs and a log command.

## Local HTTPS

On Linux with `update-ca-certificates` or `update-ca-trust`, and on macOS, the installer uses `sudo` to update `/etc/hosts` and trust the project's local root CA in the system certificate store. It adds the app, Vite, and any configured named subdomains and reuses the same hosts entry on subsequent runs. The hosts and trust settings persist across reboot.

HTTPS URLs omit the port when the proxy uses `443`. With native Docker on Linux, Laracker can use another loopback address on `443` when `127.0.0.1:443` is occupied. Rerun `laracker --existing` to move an existing project to `443` when available. If a listener occupies `443` on all addresses, Laracker uses an available fallback port and includes it in the URLs. Set `LARAVEL_DOCKER_HTTPS_PORT=443` to require the standard port.

On Linux, Laracker uses `certutil` to trust the root CA in existing Chromium NSS stores, including the Chromium Snap. On Debian and Ubuntu, it can download and extract `libnss3-tools` into its temporary directory when `certutil` is missing. If Chromium was open during setup and still shows **Not secure**, restart it and reopen the HTTPS URL. If a certificate error persists after restarting, import `.laravel-rust-docker/local-ca.crt` as a trusted authority through `chrome://settings/certificates` and restart Chromium again.

For a Windows browser with WSL2, or a browser on a separate machine, use the hosts entry and `.laravel-rust-docker/local-ca.crt` path printed by the installer. Edit the browser machine's hosts file and import the certificate into its trusted root store with administrator access. Use `--no-host-setup` to request these instructions on Linux or macOS. A browser that uses its own trust store may also need the certificate imported there.

The `--wildcard-domains='*'` option still needs local DNS for arbitrary subdomains, or individual entries in the hosts file.

## Run commands and stop

The installer sets up Bash for your user so `laravel`, `npm`, and `node` work in new Bash terminals. From an installed app's root or a subdirectory, they run in that project's containers. In an existing shell, you can run `.laravel-rust-docker/project.sh` from the app root with the command and its arguments.

```bash
laravel migrate
```

```bash
npm run types:check
```

To stop the stack, replace `logs -f` in the printed Compose command with `stop`. The app key and database data persist across stops and reruns.

Requires Bash 4+, curl, tar, `flock`, and Docker Compose with `up --wait`. On macOS, use Docker Desktop and install Bash, GNU coreutils, and `flock` with Homebrew. On Windows, run from WSL2 with Docker Desktop integration.

[MIT license](LICENSE)
