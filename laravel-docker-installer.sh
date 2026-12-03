#!/usr/bin/env bash
# Copyright (c) 2026 ZPM Packages. Released under the MIT License.
set -euo pipefail

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'HELP'
Usage: laravel-docker-installer [--rust | --go] [options] [app-name]
       laravel-docker-installer --existing [options]
       laravel-docker-installer --install
       laravel-docker-installer --shell

--install adds a launcher in /usr/local/bin that runs the current GitHub installer.
--shell prints the Bash function for laracker.

Creates a Laravel app and starts its Docker stack. The default app name is my-app.
--rust or --go selects the framework. New apps default to Rust.
--existing starts or updates the application in the current directory and detects its framework.

--vue or --svelte selects the frontend. React is the default.
--https enables local HTTPS (default).
--http uses localhost over HTTP.
--no-host-setup prints the HTTPS setup instructions for a separate browser host.
--mailpit requests Mailpit for a compatible SMTP mailer.
--hostname=my-app.test sets the local hostname and enables HTTPS.
--wildcard-domains=app,dev,www adds specific subdomains and enables HTTPS.
--wildcard-domains='*' serves any one-level subdomain and enables HTTPS.

Ports are assigned per project. The installer reuses available ports from earlier runs.
On native Linux, local HTTPS can use another loopback address to keep port 443.
Set a port override to require a specific port.

Optional environment variables:
  LARAVEL_DOCKER_APP_PORT       Host HTTP port (preferred 8000)
  LARAVEL_DOCKER_VITE_PORT      Host Vite port (preferred 5173)
  LARAVEL_DOCKER_REVERB_PORT    Host Reverb port for HTTP mode (preferred 8080)
  LARAVEL_DOCKER_MAILPIT_PORT   Host Mailpit web port (preferred 8025)
  LARAVEL_DOCKER_HTTPS_PORT     Host HTTPS port (preferred 443)
  LARAVEL_DOCKER_DOMAIN         Override the generated .test domain for HTTPS
  LARAVEL_DOCKER_NODE           Numeric Node Docker tag (e.g. 24 or 24.11.1)
  LARAVEL_DOCKER_HEALTH_PATH    Override the application HTTP health route
  LARAVEL_DOCKER_WAIT          Compose health timeout in seconds (default 120)

Mailpit uses a registered smtp mailer that supports plaintext SMTP with
MAIL_HOST/MAIL_PORT, MAIL_URL, or SMTP_URL. Otherwise the local mailer logs.
Generated files live in .laravel-rust-docker/. Run again after configuration changes.
HELP
}

as_admin() {
    if (( EUID == 0 )); then
        "$@"
    elif command -v sudo >/dev/null; then
        sudo -- "$@"
    else
        printf 'Administrator access requires sudo.\n' >&2
        return 1
    fi
}

install_command() {
    local destination=/usr/local/bin/laracker
    as_admin /bin/bash -ec '
        destination=$1
        mkdir -p /usr/local/bin
        if [[ -L $destination ]] || { [[ -e $destination ]] &&
            { [[ ! -f $destination ]] || ! grep -Fxq "# Laracker system launcher." "$destination"; }; }; then
            printf "Move the existing %s before installing laracker.\n" "$destination" >&2
            exit 1
        fi
        staged=$(mktemp /usr/local/bin/.laracker.XXXXXXXX)
        trap '\''rm -f -- "$staged"'\'' EXIT
        cat > "$staged"
        /bin/bash -n "$staged"
        chmod 0755 "$staged"
        mv -f -- "$staged" "$destination"
    ' laracker-install "$destination" <<'LAUNCHER'
#!/usr/bin/env bash
# Laracker system launcher.
set -o pipefail
curl -fsSL https://raw.githubusercontent.com/zpm-packages/laravel-docker-installer/main/laravel-docker-installer.sh |
    bash -s -- "$@"
LAUNCHER
    printf 'Installed %s\n' "$destination"
}

configure_local_https() (
    local project=$1 domains=$2 address=$3 temporary updated_hosts anchor platform refresh=no
    PATH=/usr/sbin:/usr/bin:/sbin:/bin:/opt/homebrew/bin:/usr/local/bin
    export PATH

    umask 077
    temporary=$(mktemp -d /tmp/laracker.XXXXXXXX) || exit
    trap 'rm -rf -- "$temporary"' EXIT
    # Read only the public certificate provided on stdin by the project owner.
    openssl x509 -out "$temporary/root.crt" || exit

    platform=$(uname -s)
    case "$platform" in
        Linux)
            if command -v update-ca-trust >/dev/null && [[ -d /etc/pki/ca-trust/source/anchors ]]; then
                anchor=/etc/pki/ca-trust/source/anchors/$project.crt
            elif command -v update-ca-certificates >/dev/null && [[ -d /usr/local/share/ca-certificates ]]; then
                anchor=/usr/local/share/ca-certificates/$project.crt
            else
                printf 'No supported system certificate store was found.\n' >&2
                exit 1
            fi
            ;;
        Darwin) ;;
        *) exit 1 ;;
    esac

    # Lock the host-wide changes across concurrently installed projects.
    exec 8>>/etc/.laracker-host-setup.lock || exit
    flock 8 || exit
    [[ -f /etc/hosts ]] || exit 1
    updated_hosts=$temporary/hosts
    awk -v names="$domains" -v address="$address" -v marker="# laracker:$project" '
        BEGIN { split(names, requested); for (i in requested) nameset[requested[i]] = 1 }
        substr($0, length($0) - length(marker) + 1) == marker {
            if (!seen++) print address " " names " " marker
            next
        }
        {
            entry = $0
            sub(/#.*/, "", entry)
            count = split(entry, fields)
            for (i = 2; i <= count; i++) {
                if (tolower(fields[i]) in nameset && fields[1] != address) {
                    printf "Resolve the existing /etc/hosts entry for %s (%s).\n", fields[i], fields[1] > "/dev/stderr"
                    conflict = 1
                }
            }
            print
        }
        END {
            if (conflict) exit 1
            if (!seen) print address " " names " " marker
        }
    ' /etc/hosts > "$updated_hosts" || exit

    if [[ $platform == Darwin ]]; then
        if ! security verify-cert -c "$temporary/root.crt" -p basic >/dev/null 2>&1; then
            security add-trusted-cert -d -r trustRoot -k /Library/Keychains/System.keychain \
                "$temporary/root.crt" || exit
        fi
    else
        if ! cmp -s "$temporary/root.crt" "$anchor"; then
            install -m 0644 "$temporary/root.crt" "$anchor" || exit
            refresh=yes
        fi
        if [[ $refresh == yes ]] || ! openssl verify "$temporary/root.crt" >/dev/null 2>&1; then
            if [[ $anchor == /etc/pki/* ]]; then
                update-ca-trust extract || exit
            else
                update-ca-certificates || exit
            fi
            openssl verify "$temporary/root.crt" >/dev/null || exit
        fi
    fi

    # Keep the original inode, permissions, and any platform-specific file labels.
    if ! cmp -s "$updated_hosts" /etc/hosts; then
        cat "$updated_hosts" > /etc/hosts || exit
    fi
)

configure_chromium_trust() {
    local certificate=$1 nickname=$2 package_dir=$3/nss-tools base database certutil manual=no
    local -a databases=()
    # Chromium uses the legacy NSS database when it exists, including inside a Snap home.
    for base in "$HOME" "$HOME/snap/chromium/current" "$HOME/snap/chromium/common"; do
        database=$base/.pki/nssdb
        if [[ ! -f $database/cert9.db ]]; then
            database=$base/.local/share/pki/nssdb
        fi
        if [[ -f $database/cert9.db ]]; then
            databases+=("$database")
        fi
    done
    if (( ${#databases[@]} == 0 )); then return; fi

    if ! certutil=$(command -v certutil) && command -v apt-get >/dev/null && command -v dpkg-deb >/dev/null; then
        # Debian and Ubuntu can provide certutil without a system package install.
        if mkdir -p -- "$package_dir" && (
            cd -- "$package_dir" &&
            apt-get -qq -o Acquire::Retries=0 -o Acquire::http::Timeout=8 -o Acquire::https::Timeout=8 \
                download libnss3-tools &&
            dpkg-deb --extract ./libnss3-tools_*.deb .
        ) >/dev/null 2>&1; then
            certutil=$package_dir/usr/bin/certutil
        fi
    fi

    for database in "${databases[@]}"; do
        if [[ -z $certutil ]] || ! "$certutil" -A -d "sql:$database" -n "$nickname" -t 'C,,' -i "$certificate"; then
            manual=yes
        fi
    done
    if [[ $manual == yes ]]; then
        printf 'If Chromium reports a certificate error, import %s in its certificate manager (chrome://settings/certificates), then restart Chromium.\n' "$certificate"
    else
        printf 'If an open Chromium window still shows a security warning, restart Chromium and reopen the HTTPS URL.\n'
    fi
}

shell_bindings() {
    cat <<'BASH'
laracker() {
    local project_commands
    # Capture the activation path separately so installation output stays visible.
    {
        project_commands=$(
            set -o pipefail
            curl -fsSL https://raw.githubusercontent.com/zpm-packages/laravel-docker-installer/main/laravel-docker-installer.sh |
                LARACKER_LOAD_PROJECT=yes bash -s -- "$@" 3>&1 >&4 4>&-
        ) || return
    } 4>&1
    if [[ -n $project_commands ]]; then source "$project_commands"; fi
}
BASH
}

project_bindings() {
    cat <<'BASH'
# Generated by laracker.
_laracker_project_command() (
    local tool=$1 project_dir managed=.laravel-rust-docker launcher
    shift
    project_dir=$(pwd -P) || return

    while [[ ! -f $project_dir/$managed/compose.yaml ]]; do
        if [[ $project_dir == / ]]; then
            command "$tool" "$@"
            return
        fi
        project_dir=${project_dir%/*}
        project_dir=${project_dir:-/}
    done

    launcher=$project_dir/$managed/project.sh
    if [[ -x $launcher && -r $HOME/.config/laracker/projects ]] &&
        grep -Fxq -- "$project_dir" "$HOME/.config/laracker/projects"; then
        "$launcher" "$tool" "$@"
    else
        command "$tool" "$@"
    fi
)

laravel() { _laracker_project_command laravel "$@"; }
npm() { _laracker_project_command npm "$@"; }
npx() { _laracker_project_command npx "$@"; }
node() { _laracker_project_command node "$@"; }
pnpm() { _laracker_project_command pnpm "$@"; }
yarn() { _laracker_project_command yarn "$@"; }
BASH
}

install_project_shell() (
    local project_dir=$1 config=$HOME/.config/laracker login_file candidate temp_file
    local hook='if [ -n "${BASH_VERSION:-}" ] && [ -r "$HOME/.config/laracker/project-shell.bash" ]; then . "$HOME/.config/laracker/project-shell.bash"; fi'

    mkdir -p -- "$config" || exit
    exec 8>>"$config/setup.lock" || exit
    flock 8 || exit

    if [[ -e $config/project-shell.bash || -L $config/project-shell.bash ]]; then
        if [[ -L $config/project-shell.bash ]] ||
            ! grep -Fxq '# Generated by laracker.' "$config/project-shell.bash"; then
            printf 'Move %s before enabling the Bash project hook.\n' "$config/project-shell.bash" >&2
            exit 1
        fi
    fi
    temp_file=$(mktemp "$config/.project-shell.XXXXXXXX") || exit
    trap 'if [[ -f $temp_file ]]; then unlink "$temp_file"; fi' EXIT
    project_bindings > "$temp_file" || exit
    if ! cmp -s "$temp_file" "$config/project-shell.bash"; then
        mv -f -- "$temp_file" "$config/project-shell.bash" || exit
    fi

    if [[ ! -f $config/projects ]] || ! grep -Fxq -- "$project_dir" "$config/projects"; then
        printf '%s\n' "$project_dir" >> "$config/projects" || exit
    fi

    # Login Bash reads the first available login profile.
    login_file=$HOME/.profile
    for candidate in "$HOME/.bash_profile" "$HOME/.bash_login"; do
        if [[ -f $candidate ]]; then
            login_file=$candidate
            break
        fi
    done
    for candidate in "$HOME/.bashrc" "$login_file"; do
        if [[ ! -f $candidate ]] || ! grep -Fxq -- "$hook" "$candidate"; then
            printf '\n# Load laracker project commands.\n%s\n' "$hook" >> "$candidate" || exit
        fi
    done
)

main() {
    local name=my-app name_set=no frontend=react existing=no mailpit_request=auto framework= detected
    local https=yes https_requested=no http_requested=no host_setup=yes
    local hostname=${LARAVEL_DOCKER_DOMAIN:-} wildcard_domains= argument
    for argument in "$@"; do
        case "$argument" in
            -h|--help) usage; return ;;
            --install)
                [[ $# -eq 1 ]] || fail '--install does not accept other arguments.'
                install_command
                return
                ;;
            --shell)
                [[ $# -eq 1 ]] || fail '--shell does not accept other arguments.'
                shell_bindings
                return
                ;;
            --existing) existing=yes ;;
            --rust|--go)
                if [[ -n $framework && $framework != "${argument#--}" ]]; then
                    fail 'Choose either --rust or --go.'
                fi
                framework=${argument#--}
                ;;
            --vue|--svelte)
                if [[ $frontend != react && $frontend != "${argument#--}" ]]; then
                    fail 'Choose either --vue or --svelte.'
                fi
                frontend=${argument#--}
                ;;
            --mailpit) mailpit_request=requested ;;
            --http) http_requested=yes ;;
            --https) https_requested=yes ;;
            --no-host-setup) host_setup=no ;;
            --hostname=*)
                https_requested=yes
                hostname=${argument#*=}
                [[ -n $hostname ]] || fail '--hostname expects a .test hostname.'
                ;;
            --wildcard-domains=*)
                https_requested=yes
                wildcard_domains=${argument#*=}
                [[ -n $wildcard_domains ]] || fail '--wildcard-domains expects * or a comma-separated list.'
                ;;
            -*) fail "Unknown argument '$argument'. See --help." ;;
            ''|.|..|*/*) fail 'Choose a name for a new directory in the current folder.' ;;
            *)
                [[ $name_set == no ]] || fail 'Provide one app name. See --help.'
                name=$argument
                name_set=yes
                ;;
        esac
    done

    if [[ $http_requested == yes ]]; then
        [[ $https_requested == no ]] || fail '--http cannot be combined with HTTPS or domain options.'
        https=no
    fi
    if [[ $existing == yes && ( $name_set == yes || $frontend != react ) ]]; then
        fail 'Run --existing in the application directory. Set the name and frontend when creating an app.'
    fi

    if [[ $existing == yes ]]; then
        detected=$(detect_framework .)
        if [[ -n $framework && $framework != "$detected" ]]; then
            fail "--$framework does not match this Laravel $detected application."
        fi
        framework=$detected
        check_docker
    else
        framework=${framework:-rust}
        check_docker
        create_project "$name" "$frontend" "$framework"
        cd -- "$name"
    fi
    setup_docker
}

detect_framework() {
    local directory=$1 rust=no go=no
    if [[ -f $directory/Cargo.toml && -d $directory/src ]]; then rust=yes; fi
    if [[ -f $directory/go.mod ]]; then go=yes; fi
    if [[ ! -f $directory/package.json || $rust == "$go" ]]; then
        fail 'Expected one Laravel application with package.json and either Cargo.toml plus src/ or go.mod.'
    fi
    if [[ $rust == yes ]]; then printf 'rust\n'; else printf 'go\n'; fi
}

check_docker() {
    [[ ${BASH_VERSINFO[0]} -ge 4 ]] || fail 'Bash 4 or newer is required.'
    command -v docker >/dev/null || fail 'Docker is required.'
    command -v flock >/dev/null || fail 'Install flock (util-linux on Linux, brew install flock on macOS).'
    if command -v sha256sum >/dev/null; then
        sha256=(sha256sum)
    elif command -v shasum >/dev/null; then
        sha256=(shasum -a 256)
    else
        fail 'Install sha256sum or shasum.'
    fi
    docker compose up --help | grep -- '--wait' >/dev/null ||
        fail 'Install a Docker Compose version that supports up --wait.'
    docker info >/dev/null 2>&1 || fail 'Start Docker or enable Docker Desktop integration in this WSL distribution.'
}

create_project() (
    local project=$1 frontend=$2 framework=$3 repo release_url tag move=mv label
    if [[ $framework == rust ]]; then label=Rust; else label=Go; fi
    if [[ -e $project || -L $project ]]; then
        fail "An entry named \"$project\" already exists in the current folder."
    fi

    if [[ ${OSTYPE:-} == darwin* ]]; then
        command -v gmv >/dev/null || fail 'Install GNU coreutils with brew install coreutils.'
        move=gmv
    fi

    repo=https://github.com/laravel/$framework
    release_url=$(curl -fsS -o /dev/null -w '%{redirect_url}' "$repo/releases/latest") ||
        fail "Could not resolve the latest Laravel $label release."
    tag=${release_url##*/}
    if [[ $release_url != "$repo/releases/tag/$tag" || ! $tag =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]]; then
        fail "Could not resolve the latest Laravel $label release."
    fi

    stage=$(mktemp -d ./.laravel-docker-create.XXXXXXXX)
    trap 'rm -rf -- "$stage"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    curl -fsSL --proto '=https' --proto-redir '=https' "$repo/archive/refs/tags/$tag.tar.gz" -o "$stage/release.tar.gz"
    mkdir -- "$stage/app"
    tar -xzf "$stage/release.tar.gz" --strip-components=1 -C "$stage/app"

    if [[ $(detect_framework "$stage/app") != "$framework" || ! -f $stage/app/.env.example ]]; then
        fail "Laravel $label $tag did not contain the expected application scaffold."
    fi
    # Keep the welcome page usable before the database tables are created manually.
    (umask 077; awk '
        /^SESSION_DRIVER=/ { print "SESSION_DRIVER=cookie"; found = 1; next }
        { print }
        END { if (!found) print "SESSION_DRIVER=cookie" }
    ' "$stage/app/.env.example" > "$stage/app/.env")
    if [[ $frontend != react ]]; then
        scaffold_frontend "$stage/app" "$frontend" "$label"
    fi

    # Publish the prepared scaffold in one move, even if another process creates the destination.
    if ! "$move" -nT -- "$stage/app" "$project" || [[ -d $stage/app ]]; then
        if [[ -e $project || -L $project ]]; then
            fail "An entry named \"$project\" already exists in the current folder."
        fi
        fail "Could not create the directory \"$project\"."
    fi

    if [[ $frontend == react ]]; then
        printf 'Created %s from Laravel %s %s.\n' "$project" "$label" "$tag"
    else
        printf 'Created %s from Laravel %s %s with %s.\n' "$project" "$label" "$tag" "$frontend"
    fi
)

select_node_version() {
    # Use npm's semver implementation so choosing a Node line follows package.json.
    docker run --rm -i --mount "type=bind,source=$1,target=/project,readonly" -w /project node:22-bookworm-slim \
        node - "${LARAVEL_DOCKER_NODE:-}" <<'NODE'
const fs = require('node:fs');
const path = require('node:path');
const semver = require(path.resolve(path.dirname(process.execPath), '../lib/node_modules/npm/node_modules/semver'));
const { engines = {} } = JSON.parse(fs.readFileSync('package.json', 'utf8'));
const pin = process.argv[2] || ['.node-version', '.nvmrc']
    .filter(file => fs.existsSync(file))
    .map(file => fs.readFileSync(file, 'utf8').trim())[0];
const range = engines.node || '*';
if (!semver.validRange(range)) throw Error('Invalid package.json engines.node range: ' + range);
if (pin) {
    const version = pin.replace(/^v/, '');
    if (!/^\d+(?:\.\d+){0,2}$/.test(version) || !semver.intersects(range, version)) {
        throw Error('Node pin ' + pin + ' does not match engines.node ' + range +
            '. Set LARAVEL_DOCKER_NODE to a compatible numeric Docker tag.');
    }
    console.log(version);
} else {
    const exact = semver.valid(range.trim());
    const majors = [22, 24, 26, 20, 25, 23, 21, 18];
    const major = majors.find(version => semver.satisfies(version + '.999.999', range));
    const minimum = semver.minVersion(range);
    const minor = minimum ? minimum.major + '.' + minimum.minor : '';
    if (exact && /^\d+\.\d+\.\d+$/.test(exact)) {
        console.log(exact);
    } else if (major) {
        console.log(major);
    } else if (minimum && minimum.major >= 18 && semver.satisfies(minor + '.999', range)) {
        console.log(minor);
    } else {
        throw Error('Set LARAVEL_DOCKER_NODE to an exact release matching engines.node ' + range);
    }
}
NODE
}

scaffold_frontend() {
    local destination=$1 frontend=$2 label=$3 physical node_version adapter plugin_import plugin
    local -a runtime
    physical=$(cd "$destination" && pwd -P)
    [[ $physical != *','* && $physical != *$'\n'* ]] ||
        fail 'Use a parent directory without commas or newlines for Docker bind mounts.'
    node_version=$(select_node_version "$physical") || fail 'Could not select the Node toolchain.'
    runtime=(docker run --rm -i --user "$(id -u):$(id -g)"
        --mount "type=bind,source=$physical,target=/app" -w /app
        -e npm_config_cache=/tmp/npm-cache "node:$node_version-bookworm-slim" node)

    case "$frontend" in
        vue)
            adapter=@inertiajs/vue3
            plugin_import="import vue from '@vitejs/plugin-vue';"
            plugin=vue
            write_vue_pages "$destination"
            ;;
        svelte)
            adapter=@inertiajs/svelte
            plugin_import="import { svelte } from '@sveltejs/vite-plugin-svelte';"
            plugin=svelte
            write_svelte_pages "$destination"
            ;;
    esac

    cat > "$destination/resources/js/app.ts" <<ENTRY
import '../css/app.css';
import { createInertiaApp, router } from '$adapter';

void createInertiaApp({
    serverHead: true,
    progress: {
        color: '#F53003',
    },
});

if (import.meta.env.DEV && typeof document !== 'undefined') {
    document.addEventListener('laravel:restarted', (event) => {
        event.preventDefault();
        router.reload();
    });
}
ENTRY

    cat > "$destination/vite.config.ts" <<VITE
import inertia from '@inertiajs/vite';
import tailwindcss from '@tailwindcss/vite';
$plugin_import
import laravel from 'laravel-vite-plugin';
import { defineConfig, lazyPlugins } from 'vite-plus';

export default defineConfig({
    lint: {
        ignorePatterns: ['public/**', 'bootstrap/ssr/**', 'storage/**', 'target/**'],
        options: { denyWarnings: true },
    },
    fmt: {
        printWidth: 120,
        tabWidth: 4,
        singleQuote: true,
        ignorePatterns: ['**/*.md', 'resources/views/**'],
    },
    plugins: lazyPlugins(() => [
        laravel({
            input: 'resources/js/app.ts',
            refresh: ['resources/views/**'],
            detectTls: false,
        }),
        inertia(),
        $plugin(),
        tailwindcss(),
    ]),
    server: {
        host: 'localhost',
        watch: { ignored: ['**/storage/**', '**/target/**'] },
    },
});
VITE

    printf 'Preparing the %s frontend and dependency lockfile…\n' "$frontend"
    (
        cd "$destination"
        "${runtime[@]}" - "$frontend" "$adapter" "$label" <<'NODE'
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');

const [frontend, adapter, backend] = process.argv.slice(2);
const isVue = frontend === 'vue';
const readJson = (path) => JSON.parse(fs.readFileSync(path, 'utf8'));
const writeJson = (path, data) => fs.writeFileSync(path, JSON.stringify(data, null, 4) + '\n');

const manifest = readJson('package.json');
const lock = readJson('package-lock.json');
const inertiaVersion = lock.packages['node_modules/@inertiajs/vite']?.version;
if (!inertiaVersion?.startsWith('3.')) {
    throw new Error('The released scaffold must provide a locked Inertia v3 Vite plugin.');
}

const reactPackages = [
    '@inertiajs/react', '@types/react', '@types/react-dom', '@vitejs/plugin-react',
    'react', 'react-dom', 'vgpu', '@vgpu/wgsl',
];
for (const name of reactPackages) {
    delete manifest.dependencies[name];
    delete manifest.devDependencies[name];
}
manifest.dependencies['@inertiajs/vite'] = inertiaVersion;
manifest.dependencies[adapter] = inertiaVersion;
if (isVue) {
    manifest.dependencies.vue = '^3.5.0';
    manifest.devDependencies['@vitejs/plugin-vue'] = '^6.0.0';
    manifest.devDependencies['vue-tsc'] = '^3.0.0';
    manifest.scripts['types:check'] = 'vue-tsc --noEmit';
} else {
    manifest.dependencies.svelte = '^5.46.4';
    manifest.devDependencies['@sveltejs/vite-plugin-svelte'] = '^7.0.0';
    manifest.devDependencies['svelte-check'] = '^4.0.0';
    manifest.scripts['types:check'] = 'svelte-check --tsconfig ./tsconfig.json';
}
for (const kind of ['dependencies', 'devDependencies']) {
    manifest[kind] = Object.fromEntries(Object.entries(manifest[kind]).sort(([left], [right]) =>
        left.localeCompare(right, 'en')));
}
writeJson('package.json', manifest);

const tsconfig = readJson('tsconfig.json');
delete tsconfig.compilerOptions.jsx;
tsconfig.compilerOptions.types = tsconfig.compilerOptions.types.filter((type) => type !== '@vgpu/wgsl/wgsl-types');
tsconfig.include = ['resources/js/**/*.ts', 'resources/js/**/*.' + frontend, 'vite.config.ts'];
const formattedTsconfig = JSON.stringify(tsconfig, null, 4).replace(/\[\n(?:\s+"[^"]*",?\n)+\s*\]/g, (array) =>
    '[' + JSON.parse(array).map((item) => JSON.stringify(item)).join(', ') + ']');
fs.writeFileSync('tsconfig.json', formattedTsconfig + '\n');

const view = 'resources/views/app.html';
const template = fs.readFileSync(view, 'utf8');
const pageSuffix = /("resources\/js\/pages\/[^\r\n]*")\.tsx"/;
if (!template.includes('resources/js/app.tsx') || !pageSuffix.test(template)) {
    throw new Error('The released scaffold uses an unexpected Inertia asset template.');
}
fs.writeFileSync(view, template.replace(/^[ \t]*\{\{\s*(?:vite_react_refresh\(\)|viteReactRefresh)\s*\}\}\r?\n/m, '')
    .replace('resources/js/app.tsx', 'resources/js/app.ts')
    .replace(pageSuffix, '$1.' + frontend + '"'));

for (const file of ['resources/js/app.tsx', 'resources/js/pages/Welcome.tsx', 'resources/js/pages/Error.tsx']) {
    fs.unlinkSync(file);
}
fs.rmSync('resources/js/welcome', { recursive: true, force: true });

const label = isVue ? 'Vue' : 'Svelte';
if (fs.existsSync('AGENTS.md')) {
    const guidance = fs.readFileSync('AGENTS.md', 'utf8').replaceAll('React', label);
    fs.writeFileSync('AGENTS.md', guidance);
}
const skill = '.agents/skills/inertia-frontend/SKILL.md';
if (fs.existsSync(skill)) {
    fs.writeFileSync(skill, [
        '---',
        'name: inertia-frontend',
        'description: Builds Inertia v3 pages and forms with ' + label + ', TypeScript, Tailwind, and Vite Plus.',
        '---',
        '',
        '# Inertia frontend with ' + label,
        '',
        'Match the Inertia component names with pages in `resources/js/pages/` using the `.' + frontend + '` extension.',
        'Use the Inertia adapter `' + adapter + '` for links, forms, and shared props.',
        'Consult the Laravel ' + backend + ' framework documentation for the server-side Inertia API.',
        'Verify changes with `npm run types:check`, `npm run check`, and `npm run build`.',
        '',
    ].join('\n'));
}

execFileSync('npm', [
    'install', '--package-lock-only', '--engine-strict', '--ignore-scripts', '--no-audit', '--no-fund',
], { stdio: ['ignore', 'inherit', 'inherit'] });
NODE
    )
}

write_vue_pages() {
    local destination=$1
    cat > "$destination/resources/js/pages/Welcome.vue" <<'VUE'
<script setup lang="ts">
import { Head } from '@inertiajs/vue3';

defineProps<{
    name: string;
    laravelVersion: string;
    status?: string | null;
}>();
</script>

<template>
    <Head :title="name" />

    <main class="grid min-h-screen place-items-center bg-stone-50 px-6 py-16 text-stone-900">
        <section class="w-full max-w-xl rounded-2xl border border-stone-200 bg-white p-8 shadow-sm sm:p-12">
            <h1 class="font-serif text-5xl sm:text-6xl">{{ name }}</h1>
            <p class="mt-4 text-stone-600">Laravel Rust {{ laravelVersion }} with Vue 3 and Inertia.</p>
            <p v-if="status" role="status" class="mt-6 rounded-lg bg-emerald-50 p-3 text-sm text-emerald-900">
                {{ status }}
            </p>
            <nav aria-label="Documentation" class="mt-8 flex flex-wrap gap-x-6 gap-y-3 text-sm font-medium">
                <a href="https://laravel.com/rust/docs" class="text-emerald-800 underline underline-offset-4">
                    Laravel Rust docs
                </a>
                <a href="https://inertiajs.com/docs/v3" class="text-emerald-800 underline underline-offset-4">
                    Inertia docs
                </a>
            </nav>
        </section>
    </main>
</template>
VUE
    cat > "$destination/resources/js/pages/Error.vue" <<'VUE'
<script setup lang="ts">
import { Head, Link } from '@inertiajs/vue3';

defineProps<{
    error: {
        status: number;
        message: string;
    };
}>();
</script>

<template>
    <Head :title="String(error.status)" />

    <main class="grid min-h-screen place-items-center bg-stone-50 px-6 text-stone-900">
        <section class="w-full max-w-lg rounded-2xl border border-stone-200 bg-white p-8 shadow-sm">
            <h1 class="font-serif text-5xl">{{ error.status }}</h1>
            <p class="mt-3 text-stone-600">{{ error.message }}</p>
            <Link href="/" class="mt-6 inline-block text-sm font-medium text-emerald-800 underline underline-offset-4">
                Back home
            </Link>
        </section>
    </main>
</template>
VUE
}

write_svelte_pages() {
    local destination=$1
    cat > "$destination/resources/js/pages/Welcome.svelte" <<'SVELTE'
<script lang="ts">
    let { name, laravelVersion, status }: {
        name: string;
        laravelVersion: string;
        status?: string | null;
    } = $props();
</script>

<svelte:head>
    <title>{name}</title>
</svelte:head>

<main class="grid min-h-screen place-items-center bg-stone-50 px-6 py-16 text-stone-900">
    <section class="w-full max-w-xl rounded-2xl border border-stone-200 bg-white p-8 shadow-sm sm:p-12">
        <h1 class="font-serif text-5xl sm:text-6xl">{name}</h1>
        <p class="mt-4 text-stone-600">Laravel Rust {laravelVersion} with Svelte 5 and Inertia.</p>
        {#if status}
            <p role="status" class="mt-6 rounded-lg bg-orange-50 p-3 text-sm text-orange-900">{status}</p>
        {/if}
        <nav aria-label="Documentation" class="mt-8 flex flex-wrap gap-x-6 gap-y-3 text-sm font-medium">
            <a href="https://laravel.com/rust/docs" class="text-orange-800 underline underline-offset-4">
                Laravel Rust docs
            </a>
            <a href="https://inertiajs.com/docs/v3" class="text-orange-800 underline underline-offset-4">
                Inertia docs
            </a>
        </nav>
    </section>
</main>
SVELTE
    cat > "$destination/resources/js/pages/Error.svelte" <<'SVELTE'
<script lang="ts">
    import { Link } from '@inertiajs/svelte';

    let { error }: {
        error: {
            status: number;
            message: string;
        };
    } = $props();
</script>

<svelte:head>
    <title>{error.status}</title>
</svelte:head>

<main class="grid min-h-screen place-items-center bg-stone-50 px-6 text-stone-900">
    <section class="w-full max-w-lg rounded-2xl border border-stone-200 bg-white p-8 shadow-sm">
        <h1 class="font-serif text-5xl">{error.status}</h1>
        <p class="mt-3 text-stone-600">{error.message}</p>
        <Link href="/" class="mt-6 inline-block text-sm font-medium text-orange-800 underline underline-offset-4">
            Back home
        </Link>
    </section>
</main>
SVELTE
}


setup_docker() {
root=$(pwd -P)
[[ $root != *','* && $root != *$'\n'* ]] ||
    fail 'Docker bind mounts require a project path without commas or newlines.'
managed=.laravel-rust-docker
[[ ! -L $managed ]] || fail "$managed must be a directory inside the project."
mkdir -p "$managed"
[[ ! -L $managed/.installer.lock ]] || fail "$managed/.installer.lock is a symlink."
exec 9>>"$managed/.installer.lock"
flock -n 9 || fail 'Another installer is running for this project.'
stage=$(mktemp -d "$managed/.staging.XXXXXXXX")
trap 'rm -rf -- "$stage"' EXIT
mkdir -p "$stage/build/toolchain"

port_overrides=("${LARAVEL_DOCKER_APP_PORT:-}" "${LARAVEL_DOCKER_VITE_PORT:-}"
    "${LARAVEL_DOCKER_REVERB_PORT:-}" "${LARAVEL_DOCKER_MAILPIT_PORT:-}" "${LARAVEL_DOCKER_HTTPS_PORT:-}")
timeout=${LARAVEL_DOCKER_WAIT:-120}
[[ $timeout =~ ^[1-9][0-9]{0,5}$ ]] || fail 'LARAVEL_DOCKER_WAIT must be a positive integer.'
project_hash=$(printf '%s' "$root" | "${sha256[@]}")
project=laravel-$framework-${project_hash:0:12}
project_mount="type=bind,source=$root,target=/project,readonly"
local_host_setup=no
alternate_loopback=no
if [[ $https == yes && $host_setup == yes && -z ${WSL_DISTRO_NAME:-} ]] &&
    ! grep -qi microsoft /proc/sys/kernel/osrelease 2>/dev/null; then
    local_host_setup=yes
    if [[ ${OSTYPE:-} == linux* && $(docker info --format '{{.OperatingSystem}}') != 'Docker Desktop' ]]; then
        alternate_loopback=yes
    fi
fi

printf 'Checking the project toolchains and development settings…\n'
node_version=$(select_node_version "$root") || fail 'Could not select the Node toolchain.'

collect_listeners() {
    local -a containers
    : > "$stage/socket-addresses"
    if command -v ss >/dev/null && ss -H -ltn > "$stage/ss" 2>/dev/null; then
        awk '{print $4}' "$stage/ss" > "$stage/socket-addresses"
    elif command -v lsof >/dev/null; then
        (lsof -nP -iTCP -sTCP:LISTEN -Fn 2>/dev/null || true) |
            sed -n 's/^n//p' > "$stage/socket-addresses"
    fi
    awk -v marker="laracker:$project" '$NF ~ /^laracker:/ && $NF != marker { print $1 }' \
        /etc/hosts > "$stage/laracker-addresses"

    # Docker Desktop can publish on a host that differs from the current shell.
    docker ps --quiet > "$stage/container-ids"
    mapfile -t containers < "$stage/container-ids"
    : > "$stage/docker-bindings"
    if (("${#containers[@]}")); then
        docker inspect --format '{{ $project := index .Config.Labels "com.docker.compose.project" }}{{ $service := index .Config.Labels "com.docker.compose.service" }}{{ range $target, $bindings := .NetworkSettings.Ports }}{{ range $bindings }}{{ printf "%s\t%s\t%s\t%s\t%s\n" $project $service $target .HostIp .HostPort }}{{ end }}{{ end }}' \
            "${containers[@]}" > "$stage/docker-bindings" 2>/dev/null || true
    fi
}

allocate_project_network() {
    local network=${project}_default subnet
    local -a networks
    docker network ls --quiet > "$stage/network-ids"
    mapfile -t networks < "$stage/network-ids"
    # A network may disappear between listing and inspecting it.
    docker network inspect --format '{{range .IPAM.Config}}{{println .Subnet}}{{end}}' \
        "${networks[@]}" > "$stage/network-subnets" 2>/dev/null || true

    : > "$stage/host-routes"
    if command -v ip >/dev/null; then
        ip -4 route show table all > "$stage/host-routes" 2>/dev/null || true
    elif command -v netstat >/dev/null; then
        netstat -rn -f inet > "$stage/host-routes" 2>/dev/null || true
    fi

    docker run --rm -i --network none \
        --mount "type=bind,source=$root/$stage,target=/out,readonly" python:3.12-slim \
        python - > "$stage/subnet-candidates" <<'PYTHON'
from ipaddress import IPv4Network
from itertools import islice
from pathlib import Path

occupied = []
for filename in ("network-subnets", "host-routes"):
    for line in (Path("/out") / filename).read_text().splitlines():
        fields = line.split()
        if not fields:
            continue
        address, slash, prefix = fields[0].partition("/")
        if slash and address.count(".") < 3:
            address += ".0" * (3 - address.count("."))
        try:
            network = IPv4Network(address + slash + prefix, strict=False)
        except ValueError:
            continue
        if network.prefixlen:
            occupied.append(network)


def candidates():
    size = 32
    for private in ("10.0.0.0/8", "172.16.0.0/12", "192.168.0.0/16"):
        pool = IPv4Network(private)
        start = int(pool.broadcast_address) - size + 1
        while start >= int(pool.network_address):
            candidate = IPv4Network((start, 27))
            overlap = next((network for network in occupied if candidate.overlaps(network)), None)
            if overlap:
                start = (int(overlap.network_address) // size - 1) * size
            else:
                yield candidate
                start -= size


for subnet in islice(candidates(), 16):
    print(subnet)
PYTHON

    while IFS= read -r subnet; do
        if docker network create --driver bridge --subnet "$subnet" \
            --label "com.docker.compose.project=$project" --label com.docker.compose.network=default \
            "$network" > "$stage/network-create.log" 2>&1; then
            printf 'Using private subnet %s for %s.\n' "$subnet" "$network"
            return
        fi
        # Docker also checks for overlaps that appear after the earlier inspection.
        if ! grep -iq 'overlap' "$stage/network-create.log"; then
            cat "$stage/network-create.log" >&2
            return 1
        fi
    done < "$stage/subnet-candidates"
    fail "Could not allocate a free private subnet for $network."
}

prepare_stack() {
    local result
    if "${compose[@]}" run --rm --no-deps -T init prepare </dev/null 2>&1 |
        tee "$stage/prepare.log"; then
        return
    else
        result=$?
    fi
    if ! grep -Eq 'all predefined address pools have been fully subnetted|address pool among the defaults' \
        "$stage/prepare.log"; then
        return "$result"
    fi

    allocate_project_network
    "${compose[@]}" run --rm --no-deps -T init prepare </dev/null
}

render_configuration() {
    collect_listeners
    docker run --rm --user "$(id -u):$(id -g)" --mount "$project_mount" \
        --mount "type=bind,source=$root/$stage,target=/out" -w /project python:3.12-slim \
        python /out/configure.py "$framework" "$project" "$node_version" "$mailpit_request" "$(id -u)" "$(id -g)" \
        "${LARAVEL_DOCKER_HEALTH_PATH:-}" "$https" "${root##*/}" "$hostname" "$wildcard_domains" "$alternate_loopback" \
        "${port_overrides[@]}"
}

: > "$stage/rejected-bindings"
cat > "$stage/configure.py" <<'PYTHON'
import hashlib
import json
import os
import re
import sys
import tomllib
from collections import defaultdict
from pathlib import Path
from urllib.parse import quote, unquote

(framework, project, node, mailpit_request, uid, gid, health_override, https,
 app_dir, domain, wildcard_domains, alternate_loopback, *overrides) = sys.argv[1:]
https = https == "yes"
out = Path("/out")
namespace = ".laravel-rust-docker"


def fail(message):
    sys.exit(f"Laravel Docker: {message}")


def note(message):
    print(f"Laravel Docker: {message}", file=sys.stderr)


def read_toml(path):
    return tomllib.loads(Path(path).read_text(encoding="utf-8"))


def dotenv(path):
    values = {}
    contents = path.read_text(encoding="utf-8-sig")
    position = 0
    assignment = re.compile(r"[ \t]*(?:export[ \t]+)?([\w.]+)[ \t]*=[ \t]*")
    reference = re.compile(r"(?<!\\)\$(?:\{([A-Za-z_]\w*)\}|([A-Za-z_]\w*))")
    while position < len(contents):
        newline = contents.find("\n", position)
        end = len(contents) if newline == -1 else newline
        line = contents[position:end]
        if not line.strip() or line.lstrip().startswith("#"):
            position = end + 1
            continue
        match = assignment.match(contents, position)
        if not match:
            fail(f"Cannot read {path} at line {contents.count(chr(10), 0, position) + 1}.")
        key = match[1]
        start = match.end()
        delimiter = contents[start:start + 1]
        if delimiter in ("'", '"'):
            quoted = re.compile(re.escape(delimiter) + r"((?:\\.|[^\\"
                                + re.escape(delimiter) + r"])*)" + re.escape(delimiter), re.S)
            value_match = quoted.match(contents, start)
            if not value_match:
                fail(f"{path} has an unterminated quoted value for {key}.")
            value = value_match[1]
            newline = contents.find("\n", value_match.end())
            end = len(contents) if newline == -1 else newline
            remainder = contents[value_match.end():end].strip()
            if remainder and not remainder.startswith("#"):
                fail(f"{path} has trailing text after {key}.")
        else:
            value = re.split(r"(?:^|\s+)#", contents[start:end], maxsplit=1)[0].rstrip()
        if delimiter != "'":
            value = reference.sub(lambda item: values.get(item[1] or item[2], ""), value)
            value = re.sub(r"\\([\\$\"' nrt])",
                           lambda item: {"n": "\n", "r": "\r", "t": "\t"}.get(item[1], item[1]),
                           value)
        values.setdefault(key, value)
        position = end + 1
    return values


def application_go_files():
    for directory, folders, files in os.walk("."):
        folders[:] = [name for name in folders if not name.startswith(".")
                      and name not in {"node_modules", "public", "storage", "vendor"}]
        for name in files:
            if name.endswith(".go") and not name.endswith("_test.go"):
                yield Path(directory) / name


if framework == "rust":
    try:
        manifest = read_toml("Cargo.toml")
    except (OSError, ValueError) as error:
        fail(f"Cannot read Cargo.toml ({error}).")

    package = manifest.get("package")
    if not package:
        fail("Cargo.toml must be the application package. Run in the package root.")
    rust = package.get("rust-version")
    if isinstance(rust, dict) and rust.get("workspace"):
        rust = manifest.get("workspace", {}).get("package", {}).get("rust-version")
    if rust and (not isinstance(rust, str) or not re.fullmatch(r"1\.\d+(?:\.\d+)?", rust)):
        fail("Set a concrete package.rust-version in Cargo.toml or in the local workspace manifest.")
    toolchains = [name for name in ("rust-toolchain.toml", "rust-toolchain") if Path(name).is_file()]
    if toolchains:
        # rustup gives the legacy filename priority when both files exist.
        name = toolchains[-1]
        (out / "build" / "toolchain" / name).write_bytes(Path(name).read_bytes())
    backend_image = "rust:" + (rust + "-" if rust else "") + "bookworm"
else:
    go_mod = Path("go.mod").read_text()
    go = re.search(r"(?m)^go[ 	]+(1\.\d+(?:\.\d+)?)[ 	]*(?://.*)?$", go_mod)
    toolchain = re.search(r"(?m)^toolchain[ 	]+(\S+)", go_mod)
    if not go:
        fail("go.mod must declare a supported Go version, such as go 1.27.")
    version = go[1]
    if toolchain and toolchain[1] != "default":
        if not re.fullmatch(r"go1\.\d+\.\d+", toolchain[1]):
            fail(f"go.mod declares unsupported Go toolchain {toolchain[1]}. Use a stable Go release.")
        pinned = toolchain[1].removeprefix("go")
        if tuple(map(int, pinned.split("."))) < tuple(map(int, version.split("."))):
            fail(f"go.mod toolchain {toolchain[1]} is older than Go {version}.")
        version = pinned
    backend_image = f"golang:{version}-bookworm"

env_path = Path(".env")
example_path = Path(".env.example")
if (env_path.exists() or env_path.is_symlink()) and not env_path.is_file():
    fail(".env must be a readable file inside the project bind mount.")
if not env_path.is_file() and not example_path.is_file():
    fail("Create .env or .env.example with the application's Laravel settings.")
example = dotenv(example_path) if example_path.is_file() else {}
env = dotenv(env_path) if env_path.is_file() else example

if framework == "rust":
    config_root = Path("src/config")
    sections = {path: path.read_text(encoding="utf-8") for path in config_root.rglob("*.rs")}
    app_path = Path("src/app.rs")
    app_source = app_path.read_text(encoding="utf-8") if app_path.is_file() else ""
    section_types = {
        "database": "Database", "cache": "Cache", "session": "Session",
        "queue": "Queue", "redis": "Redis", "broadcasting": "Broadcasting",
        "reverb": "Reverb", "mail": "Mail",
    }
    stock_db = re.compile(r'\s*let mut database = Database::from_env\(env\);\s*'
                          r'database\s*\.add_connection\(\s*"postgres",\s*'
                          r'ConnectionConfig::new\("postgres://postgres@127\.0\.0\.1/laravel"\),?\s*\)'
                          r'\s*\.apply_env\(env\);\s*database\s*')
    for source_path, source in sections.items():
        for section, section_type in section_types.items():
            declaration = re.search(rf'\bfn\s+{section}\b[^{{]*\{{', source)
            if source_path.stem != section and not declaration:
                continue
            if section == "mail":
                if re.search(r'\b(?:mail|config\.mail)\.default\s*=', source):
                    fail(f"{source_path} hardcodes the mailer. Use Mail::from_env and MAIL_MAILER.")
                if not re.search(r'\bMail::from_env\s*\(', source):
                    fail(f"Cannot establish the active mailer in {source_path}. Use Mail::from_env.")
                continue
            simple = re.search(rf'\bfn\s+{section}\b[^{{]*\{{\s*'
                               rf'{section_type}::from_env\(env\)\s*\}}', source)
            if simple:
                continue
            if section == "database" and declaration:
                body = source[declaration.end():].split("}", 1)[0]
                if stock_db.fullmatch(body):
                    continue
            fail(f"Cannot infer the {section} settings in {source_path}. "
                 f"Use {section_type}::from_env or the stock database configuration.")
    for section in section_types:
        if re.search(rf'\.\s*{section}\s*(?:=|\.\s*default\s*=)', app_source):
            fail(f"src/app.rs overrides the {section} section. Use the matching environment settings.")
    mail_sources = "\n".join(path.read_text(encoding="utf-8") for path in Path("src").rglob("*.rs"))
    smtp_registered = all(re.search(pattern, mail_sources) for pattern in (
        r'\badd_mailer\s*\(\s*"smtp"', r'\bextend\s*\(\s*"smtp"'))
    health_route = re.search(r'\.health\(\s*"([^"]+)"\s*\)', app_source)
else:
    sources = {path: path.read_text(encoding="utf-8") for path in application_go_files()}
    app_source = "\n".join(text for path, text in sources.items()
                           if path.name == "main.go" or path.parts[0] == "bootstrap")
    for path, source in sources.items():
        if re.search(r'\b(?:cfg|config)\.(?:Database|Session|Cache|Queue|Redis|Broadcasting|Reverb|Mail)'
                     r'(?:\.[\w.]+)?\s*=[^=]', source):
            fail(f"{path} overrides Laravel connection settings. Use the matching environment variables.")
    mail_sources = "\n".join(sources.values())
    smtp_registered = bool(re.search(
        r'\.Mailer\s*\(\s*"smtp"|\bMailers\s*:\s*map\[string\]mail\.Transport\s*\{[^}]*"smtp"\s*:',
        mail_sources))
    health_route = re.search(r'\bHealth\s*:\s*"([^"]+)"', app_source)

drivers = {"postgres": "postgres", "postgresql": "postgres", "mysql": "mysql", "sqlite": "sqlite"}
database_url = env.get("DATABASE_URL", "")
scheme = database_url.split(":", 1)[0].lower() if database_url else ""
if framework == "go":
    database = drivers.get(scheme)
    if not database:
        fail("Set DATABASE_URL in .env to the Go application's postgres, mysql, or sqlite connection.")
    connection = env.get("DB_CONNECTION") or "default"
else:
    connection = env.get("DB_CONNECTION") or drivers.get(scheme, "postgres")
    database = drivers.get(connection)
    if not database or (scheme and drivers.get(scheme) != database):
        fail("Unsupported or conflicting DB_CONNECTION and DATABASE_URL. "
             "Choose matching postgres, mysql, or sqlite settings in .env.")
if any(env.get(key) for key in ("DB_READ_HOSTS", "DB_WRITE_URL")):
    fail("DB_READ_HOSTS or DB_WRITE_URL configures additional endpoints. "
         "Clear those settings in the local .env to use a single Compose database.")
if framework == "go":
    driver_import = re.search(rf'(?:^|\n)\s*(?:import\s+)?(?:(\w+)\s+)?'
                              rf'"go\.laravel\.com/db/{database}"', app_source)
    alias = (driver_import[1] or database) if driver_import else database
    if not driver_import or not re.search(rf'\b{alias}\.Driver\b', app_source):
        fail(f"DATABASE_URL selects {database}, but bootstrap does not register its Go driver. "
             f"Import go.laravel.com/db/{database} and include {database}.Driver in Options.Drivers.")
features = {"database-" + database}

choices = {
    "CACHE_STORE": ("memory", {"memory", "database", "redis", "discard", "failover"}),
    "SESSION_DRIVER": ("cookie", {"cookie", "file", "database", "redis", "memory"}),
    "QUEUE_CONNECTION": ("database", {"database", "redis", "sync", "discard"}),
    "BROADCAST_CONNECTION": ("discard", {"discard", "log", "reverb"}),
}
default_queue = env.get("QUEUE_CONNECTION") or "database"
for key in ("MAIL_QUEUE_CONNECTION", "BROADCAST_QUEUE_CONNECTION", "SMS_QUEUE_CONNECTION",
            "NOTIFICATION_QUEUE_CONNECTION"):
    if key.startswith("BROADCAST") and env.get("BROADCAST_CONNECTION") != "reverb":
        continue
    if env.get(key):
        choices[key] = (default_queue, choices["QUEUE_CONNECTION"][1])

selected = {}
for key, (default, supported) in choices.items():
    value = env.get(key) or default
    if value not in supported:
        fail(f"{key} selects an unsupported driver. Set {key} to one of: "
             + ", ".join(sorted(supported)) + ".")
    selected[key] = value
worker_connections = sorted({
    value for key, value in selected.items() if key.endswith("QUEUE_CONNECTION") and value in ("database", "redis")
})
cache_stores = {selected["CACHE_STORE"]}
if framework == "go" and "failover" in cache_stores:
    cache_stores = {store.strip().lower() for store in env.get("CACHE_FAILOVER_STORES", "").split(",")
                    if store.strip()} or {"database", "memory"}
    unsupported = cache_stores - (choices["CACHE_STORE"][1] - {"failover"})
    if unsupported:
        fail("Unsupported CACHE_FAILOVER_STORES entries: " + ", ".join(sorted(unsupported)) + ".")
redis = "redis" in selected.values() or "redis" in cache_stores
reverb = selected["BROADCAST_CONNECTION"] == "reverb"
if redis:
    features.add("redis")
    for key in ("REDIS_QUEUE_CONNECTION", "REDIS_CACHE_CONNECTION", "REDIS_CACHE_LOCK_CONNECTION",
                "SESSION_CONNECTION"):
        relevant = {
            "REDIS_QUEUE_CONNECTION": "redis" in [value for name, value in selected.items() if "QUEUE" in name],
            "REDIS_CACHE_CONNECTION": "redis" in cache_stores,
            "REDIS_CACHE_LOCK_CONNECTION": "redis" in cache_stores,
            "SESSION_CONNECTION": selected["SESSION_DRIVER"] == "redis",
        }
        if relevant[key] and env.get(key) not in (None, "", "default", "cache"):
            fail(f"{key} selects a custom Redis connection. Use default or cache for local Compose Redis.")
if reverb:
    features.add("reverb")
    for key in ("REVERB_APP_ID", "REVERB_APP_KEY", "REVERB_APP_SECRET"):
        if not env.get(key):
            fail(f"BROADCAST_CONNECTION=reverb requires {key} in .env.")
if selected["SESSION_DRIVER"] == "database" and env.get("SESSION_CONNECTION") not in (None, "", connection):
    fail("SESSION_CONNECTION selects a separate database. Use the default for the local stack.")
if "database" in cache_stores:
    for key in ("DB_CACHE_CONNECTION", "DB_CACHE_LOCK_CONNECTION"):
        if env.get(key) not in (None, "", connection):
            fail(f"{key} selects a separate database. Use the default for the local stack.")
for key in ("DB_QUEUE_CONNECTION", "DB_QUEUE_FAILED_CONNECTION"):
    if env.get(key) not in (None, "", connection):
        fail(f"{key} selects a separate database. Use the default for the local stack.")

smtp_url = bool(re.search(r'"(?:MAIL_URL|SMTP_URL)"', mail_sources))
smtp_host = all(re.search(r'"' + key + r'"', mail_sources) for key in ("MAIL_HOST", "MAIL_PORT"))
smtp_compatible = smtp_registered and (smtp_url or smtp_host)
mailer = env.get("MAIL_MAILER") or "log"
mailpit = smtp_compatible and (mailer != "log" or mailpit_request == "requested")
if (mailpit_request == "requested" or mailer != "log") and not mailpit:
    note("Using the log mailer. Mailpit needs a registered smtp mailer that reads "
         "MAIL_HOST and MAIL_PORT, MAIL_URL, or SMTP_URL and accepts local plaintext SMTP.")

locks = {"npm": ("npm-shrinkwrap.json", "package-lock.json"),
         "pnpm": ("pnpm-lock.yaml",), "yarn": ("yarn.lock",), "bun": ("bun.lock", "bun.lockb")}
package_json = json.loads(Path("package.json").read_text())
manager_spec = package_json.get("packageManager", "")
present = {manager: next((name for name in names if Path(name).is_file()), "")
           for manager, names in locks.items()}
present = {manager: name for manager, name in present.items() if name}
manager = manager_spec.split("@", 1)[0] if manager_spec else next(iter(present), "")
if manager not in ("npm", "pnpm", "yarn") or manager not in present:
    fail("The frontend needs a matching npm, pnpm, or Yarn lockfile (see package.json packageManager).")
if not manager_spec and len(present) != 1:
    fail("Multiple frontend lockfiles exist. Set packageManager in package.json.")
if manager_spec and not re.fullmatch(r"(npm|pnpm|yarn)@\d+\.\d+\.\d+(?:[-+][\w.+-]+)?", manager_spec):
    fail("Use an exact packageManager version in package.json.")
if manager != "npm" and not manager_spec:
    fail(f"Pin the {manager} version in package.json packageManager so the lockfile is reproducible.")
vite_configs = [path.name for path in Path().glob("vite.config.*")
                if path.suffix in (".ts", ".mts", ".cts", ".js", ".mjs", ".cjs")]
if len(vite_configs) != 1:
    fail("Expected a single vite.config.{ts,js,mjs,mts,cjs,cts} in the project root.")
scripts = package_json.get("scripts", {})
if "dev:vite" in scripts:
    vite_command = [manager, "run", "dev:vite"]
    if manager == "npm":
        vite_command += ["--"]
elif "vite-plus" in (package_json.get("dependencies", {}) | package_json.get("devDependencies", {})):
    vite_command = [".bin/vp", "dev"]
else:
    vite_command = [".bin/vite"]

def read_generated_json(filename):
    path = Path(namespace) / filename
    if not path.is_file() or path.is_symlink():
        return {}
    try:
        data = json.loads(path.read_text())
    except (OSError, ValueError):
        return {}
    return data if isinstance(data, dict) else {}


def port_number(value):
    if re.fullmatch(r"[1-9][0-9]{0,4}", str(value)) and int(value) <= 65535:
        return int(value)
    return None


def select_ports(settings, active):
    sockets = defaultdict(set)
    for listener in (out / "socket-addresses").read_text().splitlines():
        address, _, raw_port = listener.rpartition(":")
        if (port := port_number(raw_port)) is not None:
            sockets[port].add(address.strip("[]"))
    owners = defaultdict(set)
    for line in (out / "docker-bindings").read_text().splitlines():
        parts = line.split("\t")
        if len(parts) != 5:
            continue
        owner, service, target, address, raw_port = parts
        if target.endswith("/tcp") and (port := port_number(raw_port)) is not None:
            owners[address, port].add((owner, service))
    rejected = set((out / "rejected-bindings").read_text().split())
    reserved = set((out / "laracker-addresses").read_text().split())
    loopback = "127.0.0.1"
    extra_addresses = [f"127.0.0.{i}" for i in range(2, 255)] if alternate_loopback == "yes" else []
    addresses = [loopback, *extra_addresses]

    # Reuse ports from installations that predate the saved port file.
    previous = read_generated_json("ports.json")
    legacy = read_generated_json("compose.yaml").get("services", {})
    for name in settings:
        bindings = legacy.get(name, {}).get("ports", [])
        for binding in bindings:
            parts = binding.split(":") if isinstance(binding, str) else []
            if len(parts) == 3 and parts[0] in addresses:
                previous.setdefault(name, parts[1])
                if name == "proxy":
                    previous.setdefault("proxy_address", parts[0])
                break

    selected = {}

    def available(name, port, address=loopback):
        if f"{address}:{port}" in rejected or (address, port) in selected.values():
            return False
        matching = {address, "::ffff:" + address, "0.0.0.0", "::", "*", ""}
        published = set().union(*(owners.get((ip, port), ()) for ip in matching))
        listeners = sockets[port] & matching
        own_binding = published == {(project, name)}
        if own_binding:
            listeners -= {address, "::ffff:" + address}
        return not listeners and (not published or own_binding)

    def https_address():
        current = previous.get("proxy_address")
        candidates = addresses
        if port_number(previous.get("proxy")) == 443 and current in addresses:
            candidates = [current, *addresses]
        return next((address for address in candidates
                     if (address == loopback or address not in reserved) and available("proxy", 443, address)), None)

    # Honor overrides first, then prefer port 443 for native Linux HTTPS.
    for name, (variable, requested, _, _) in settings.items():
        if not requested:
            continue
        port = port_number(requested)
        if port is None:
            fail(f"{variable} must be a port number between 1 and 65535.")
        if name in active:
            address = https_address() if name == "proxy" and port == 443 else loopback
            if address is None or not available(name, port, address):
                fail(f"{variable} requests port {port}, which is already in use. Choose another port or unset {variable}.")
            selected[name] = (address, port)

    if "proxy" in active and "proxy" not in selected and extra_addresses:
        if address := https_address():
            selected["proxy"] = (address, 443)

    for name in active:
        port = port_number(previous.get(name))
        if name not in selected and port is not None and available(name, port):
            selected[name] = (loopback, port)

    for name in active:
        if name in selected:
            continue
        variable, _, preferred, fallback = settings[name]
        port = preferred if available(name, preferred) else next(
            (candidate for candidate in range(fallback, fallback + 1000) if available(name, candidate)),
            None,
        )
        if port is None:
            fail(f"Could not find an available port for {name}. Set {variable} to a free port.")
        if port != preferred:
            note(f"Port {preferred} is in use. Using {port} for {name}.")
        selected[name] = (loopback, port)

    remembered = {name: previous[name] for name in settings if port_number(previous.get(name)) is not None}
    remembered.update({name: port for name, (_, port) in selected.items()})
    proxy_address = selected.get("proxy", (loopback, 443))[0]
    saved_address = proxy_address if "proxy" in selected else previous.get("proxy_address")
    if saved_address in extra_addresses:
        remembered["proxy_address"] = saved_address
    (out / "ports.json").write_text(json.dumps(remembered, indent=2) + "\n")
    (out / "automatic-bindings").write_text(
        "".join(f"{address}:{port}\n" for name, (address, port) in selected.items()
                if not settings[name][1] or (name == "proxy" and port == 443 and extra_addresses))
    )
    return [str(selected.get(name, (loopback, defaults[2]))[1]) for name, defaults in settings.items()], proxy_address


app_override, vite_override, reverb_override, mail_override, https_override = overrides
settings = {
    "app": ("LARAVEL_DOCKER_APP_PORT", app_override, 8000, 8001),
    "vite": ("LARAVEL_DOCKER_VITE_PORT", vite_override, 5173, 5174),
    "reverb": ("LARAVEL_DOCKER_REVERB_PORT", reverb_override, 8080, 8081),
    "mailpit": ("LARAVEL_DOCKER_MAILPIT_PORT", mail_override, 8025, 8026),
    "proxy": ("LARAVEL_DOCKER_HTTPS_PORT", https_override, 443, 8443),
}
active_ports = ["proxy"] if https else ["app", "vite"] + (["reverb"] if reverb else [])
if mailpit:
    active_ports.append("mailpit")
ports, proxy_address = select_ports(settings, active_ports)
app_port, vite_port, reverb_port, mail_port, tls_port = ports

aliases = []
wildcard = wildcard_domains == "*"
if https:
    directory_slug = re.sub(r"[^a-z0-9]+", "-", app_dir.lower()).strip("-")[:63].rstrip("-")
    domain = domain or (f"{directory_slug}.test" if directory_slug else "")
    label_pattern = r"[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?"
    if len(domain) > 246 or not re.fullmatch(rf"(?:{label_pattern}\.)+test", domain):
        fail("Set --hostname to a valid lowercase .test hostname, such as my-app.test.")
    if wildcard_domains and not wildcard:
        for label in dict.fromkeys(wildcard_domains.split(",")):
            if not re.fullmatch(label_pattern, label) or len(label) + len(domain) + 1 > 253:
                fail("--wildcard-domains expects * or comma-separated lowercase DNS labels, such as app,dev,www.")
            if label in ("vite", "reverb"):
                fail("The vite and reverb subdomains are reserved for the development services.")
            aliases.append(f"{label}.{domain}")
    # The browser connects to the published port; Caddy listens on 443 in the container.
    suffix = "" if tls_port == "443" else ":" + tls_port
    app_url = f"https://{domain}{suffix}"
    vite_host, reverb_host = f"vite.{domain}", f"reverb.{domain}"
    vite_url = f"https://{vite_host}{suffix}"
    reverb_url = f"wss://{reverb_host}{suffix}"
else:
    app_url = f"http://localhost:{app_port}"
    vite_host = reverb_host = "localhost"
    vite_url = f"http://localhost:{vite_port}"
    reverb_url = f"ws://localhost:{reverb_port}"

overrides = {
    "APP_ENV": "local", "APP_URL": app_url, "INERTIA_SSR": "false",
    "LOG_CHANNEL": "stderr", "MAIL_MAILER": "smtp" if mailpit else "log",
    "DOCKER_LARAVEL_FRAMEWORK": framework,
    "DOCKER_VITE_ORIGIN": vite_url, "DOCKER_VITE_HOST": vite_host,
    "DOCKER_VITE_PORT": tls_port if https else vite_port,
    "DOCKER_APP_HOSTS": " ".join([domain, *aliases] if https else ["localhost", "127.0.0.1"]),
    "DOCKER_WILDCARD_DOMAIN": domain if wildcard else "",
}
if framework == "rust":
    overrides["DB_CONNECTION"] = connection
services = {}
volumes = {"cache": {}, "node-modules": {}}


def keep_volume(name):
    # Retain names from previous installer versions and protect data from Compose teardown.
    volumes[name] = {"name": f"{project}_{name}", "external": True}


published = lambda port, target: [f"127.0.0.1:{port}:{target}"]
health = lambda command: {"test": command, "interval": "2s", "timeout": "3s", "retries": 25}
if database == "postgres":
    overrides["DATABASE_URL"] = "postgres://laravel:laravel@postgres:5432/laravel"
    services["postgres"] = {
        "image": "postgres:16-alpine",
        "environment": {"POSTGRES_USER": "laravel", "POSTGRES_PASSWORD": "laravel", "POSTGRES_DB": "laravel"},
        "volumes": ["postgres-data:/var/lib/postgresql/data"],
        "healthcheck": health(["CMD", "pg_isready", "-h", "127.0.0.1", "-U", "laravel", "-d", "laravel"]),
    }
    keep_volume("postgres-data")
elif database == "mysql":
    overrides["DATABASE_URL"] = "mysql://laravel:laravel@mysql:3306/laravel"
    services["mysql"] = {
        "image": "mysql:8.4",
        "environment": {"MYSQL_DATABASE": "laravel", "MYSQL_USER": "laravel",
                        "MYSQL_PASSWORD": "laravel", "MYSQL_ROOT_PASSWORD": "docker-local-root"},
        "volumes": ["mysql-data:/var/lib/mysql"],
        "healthcheck": health(["CMD", "mysql", "-h", "127.0.0.1", "-ularavel", "-plaravel",
                               "laravel", "-e", "SELECT 1"]),
    }
    keep_volume("mysql-data")
else:
    sqlite_path = unquote(database_url.removeprefix("sqlite:").removeprefix("//").split("?", 1)[0])
    if sqlite_path in ("", ":memory:"):
        sqlite_path = namespace + "/data/database.sqlite"
    path = Path(sqlite_path)
    if not path.is_absolute():
        path = Path.cwd() / path
    try:
        path.resolve().relative_to(Path.cwd())
        sqlite_path = str(path.relative_to(Path.cwd()))
    except ValueError:
        fail("SQLite DATABASE_URL must name a file inside the project. Use a project-relative path.")
    sqlite_uri = "sqlite:" if framework == "go" else "sqlite://"
    overrides["DATABASE_URL"] = sqlite_uri + quote(sqlite_path) + "?mode=rwc"
    overrides["DOCKER_SQLITE_PARENT"] = str(Path(sqlite_path).parent)

if redis:
    overrides["REDIS_URL"] = "redis://redis:6379"
    services["redis"] = {
        "image": "valkey/valkey:8-alpine",
        "command": ["valkey-server", "--appendonly", "yes"],
        "volumes": ["redis-data:/data"],
        "healthcheck": health(["CMD", "valkey-cli", "ping"]),
    }
    keep_volume("redis-data")

if reverb:
    overrides.update({"REVERB_HOST": "reverb", "REVERB_PORT": "8080", "REVERB_SCHEME": "http",
                      "REVERB_SERVER_HOST": "0.0.0.0", "REVERB_SERVER_PORT": "8080",
                      "REVERB_SERVER_TLS_CERT": "", "REVERB_SERVER_TLS_KEY": "", "REVERB_SERVER_PATH": "",
                      "VITE_REVERB_HOST": reverb_host, "VITE_REVERB_PORT": tls_port if https else reverb_port,
                      "VITE_REVERB_PATH": "", "VITE_REVERB_SCHEME": "https" if https else "http"})
    vite_key = env["REVERB_APP_KEY"]
    overrides["VITE_REVERB_APP_KEY"] = vite_key

if mailpit:
    overrides.update({"MAIL_HOST": "mailpit", "MAIL_PORT": "1025", "MAIL_URL": "smtp://mailpit:1025",
                      "SMTP_URL": "smtp://mailpit:1025", "MAIL_ENCRYPTION": "", "MAIL_SCHEME": "smtp",
                      "MAIL_USERNAME": "", "MAIL_PASSWORD": "", "MAIL_TLS": "false"})
    services["mailpit"] = {
        "image": "axllent/mailpit:v1.28.3",
        "ports": published(mail_port, 8025),
        "environment": {"MP_DATABASE": "/data/mailpit.db"},
        "volumes": ["mailpit-data:/data"],
        "healthcheck": health(["CMD", "/mailpit", "readyz"]),
    }
    keep_volume("mailpit-data")
support_services = list(services)
common = {
    "image": project + "-dev:local",
    "init": True,
    "entrypoint": ["bash", "/workspace/" + namespace + "/dev.sh"],
    "environment": {key: value.replace("$", "$$") for key, value in overrides.items()},
    "volumes": ["..:/workspace", "cache:/cache", "node-modules:/workspace/node_modules"],
}
if not env.get("APP_KEY"):
    common["env_file"] = ["./app-key.env"]
services["init"] = common | {"profiles": ["tools"], "command": ["prepare"]}
app_health_path = health_override or (health_route[1] if health_route else "/")
if not re.fullmatch(r"/[A-Za-z0-9/_~.-]*", app_health_path):
    fail("LARAVEL_DOCKER_HEALTH_PATH must be a simple relative HTTP path.")
services["app"] = common | {
    "build": {"context": "build", "args": {
        "BACKEND_IMAGE": backend_image, "FRAMEWORK": framework,
        "NODE_IMAGE": f"node:{node}-bookworm-slim", "DEV_UID": uid, "DEV_GID": gid,
    }},
    "command": ["app"], "ports": [] if https else published(app_port, 8000),
    "healthcheck": health(["CMD", "curl", "-fsS", f"http://127.0.0.1:8000{app_health_path}"]),
    "depends_on": {service: {"condition": "service_healthy"} for service in support_services},
}
worker_services = []
worker_path = "/cache/go-bin/" if framework == "go" else "/cache/target/debug/"
for worker_connection in worker_connections:
    worker_name = "worker" if worker_connection == default_queue else "worker-" + worker_connection
    worker_services.append(worker_name)
    services[worker_name] = common | {
        "command": ["worker", worker_connection],
        "depends_on": {"app": {"condition": "service_healthy"}},
        "healthcheck": health(["CMD", "pgrep", "-f",
                               f"^{worker_path}[^ ]+ queue:work {worker_connection}$"]),
    }
services["vite"] = common | {"command": ["vite"], "ports": [] if https else published(vite_port, 5173),
                            "healthcheck": health(["CMD", "curl", "-fsS", "http://127.0.0.1:5173/@vite/client"])}
if reverb:
    services["reverb"] = common | {
        "command": ["reverb"], "ports": [] if https else published(reverb_port, 8080),
        "healthcheck": health(["CMD", "bash", "-c", "echo > /dev/tcp/127.0.0.1/8080"]),
    }
    services["app"]["depends_on"]["reverb"] = {"condition": "service_healthy"}

domain_names = []
if https:
    routes = {domain: "app:8000", vite_host: "vite:5173"}
    if reverb:
        routes[reverb_host] = "reverb:8080"
    routes.update({alias: "app:8000" for alias in aliases})
    domain_names = list(routes)
    if wildcard:
        routes["*." + domain] = "app:8000"
    # The proxy only publishes TCP, so advertise HTTP/1.1 and HTTP/2.
    caddyfile = "{\n    local_certs\n    skip_install_trust\n    auto_https disable_redirects\n    servers {\n        protocols h1 h2\n    }\n}\n"
    for hostname, upstream in routes.items():
        caddyfile += f"\nhttps://{hostname} {{\n    reverse_proxy {upstream}\n}}\n"
    (out / "Caddyfile").write_text(caddyfile)
    services["proxy"] = {
        "image": "caddy:2.10-alpine",
        "ports": [f"{proxy_address}:{tls_port}:443"],
        "volumes": ["./Caddyfile:/etc/caddy/Caddyfile:ro", "https-data:/data"],
        "networks": {"default": {"aliases": domain_names}},
        "labels": {"dev.zpmpackages.caddyfile": hashlib.sha256(caddyfile.encode()).hexdigest()},
        "healthcheck": health(["CMD", "wget", "-q", "--no-check-certificate", "-O", "/dev/null",
                               f"https://{domain}{app_health_path}"]),
        "depends_on": {upstream.split(":", 1)[0]: {"condition": "service_healthy"}
                       for upstream in routes.values()},
    }
    keep_volume("https-data")

(out / "compose.yaml").write_text(json.dumps({"name": project, "services": services, "volumes": volumes}, indent=2) + "\n")
(out / "frontend.json").write_text(json.dumps({
    "manager": manager, "managerSpec": manager_spec, "lock": present[manager], "command": vite_command,
}, indent=2) + "\n")
(out / "required-features").write_text("".join(feature + "\n" for feature in sorted(features)))
(out / "vite.config.mjs").write_text(
    "import projectConfig from '../" + vite_configs[0] + "';\n" + """
export default async (context) => {
    const config = await (typeof projectConfig === 'function' ? projectConfig(context) : projectConfig);
    const server = config.server ?? {};
    const origin = process.env.DOCKER_VITE_ORIGIN;
    const host = process.env.DOCKER_VITE_HOST;
    const appUrl = new URL(process.env.APP_URL);
    const allowed = process.env.DOCKER_APP_HOSTS.split(' ').map((hostname) => {
        const alias = new URL(appUrl);
        alias.hostname = hostname;
        return alias.origin;
    });
    const wildcard = process.env.DOCKER_WILDCARD_DOMAIN;
    if (wildcard) {
        const domainPattern = wildcard.replaceAll('.', '[.]');
        const port = appUrl.port ? ':' + appUrl.port : '';
        allowed.push(new RegExp('^https://[a-z0-9](?:[a-z0-9-]{0,61}[a-z0-9])?[.]' + domainPattern + port + '$', 'i'));
    }
    const allowedHosts = host === 'localhost' || server.allowedHosts === true
        ? server.allowedHosts : [...(server.allowedHosts ?? []), host];
    return {
        ...config,
        server: {
            ...server,
            host: '0.0.0.0',
            port: 5173,
            strictPort: true,
            origin,
            allowedHosts,
            cors: { ...server.cors, origin: allowed },
            hmr: {
                ...server.hmr, host, protocol: origin.startsWith('https:') ? 'wss' : 'ws',
                clientPort: Number(process.env.DOCKER_VITE_PORT),
            },
            watch: { ...server.watch, usePolling: true },
        },
    };
};
""")
(out / "plan").write_text("\n".join([
    database, "yes" if not env.get("APP_KEY") else "no", "yes" if reverb else "no",
    "yes" if mailpit else "no", " ".join(worker_services), app_url, vite_url, reverb_url,
    " ".join(domain_names), domain if wildcard else "",
    " ".join(volume["name"] for volume in volumes.values() if volume.get("external")), mail_port,
    proxy_address, *support_services,
]) + "\n")
PYTHON

cat > "$stage/build/Dockerfile" <<'DOCKERFILE'
ARG NODE_IMAGE=node:22-bookworm-slim
ARG BACKEND_IMAGE=rust:bookworm
FROM ${NODE_IMAGE} AS node
FROM ${BACKEND_IMAGE}
COPY --from=node /usr/local/ /usr/local/
COPY toolchain/ /toolchain/
ARG FRAMEWORK
RUN if [ "$FRAMEWORK" = rust ]; then cd /toolchain && rustup show >/dev/null && chmod -R a+rX /usr/local/rustup; fi
ARG DEV_UID
ARG DEV_GID
RUN mkdir -p /cache/home /cache/cargo /cache/target /cache/go-build /cache/go-mod /cache/go-bin /workspace/node_modules \
    && chown -R "${DEV_UID}:${DEV_GID}" /cache /workspace
ENV HOME=/cache/home CARGO_HOME=/cache/cargo CARGO_TARGET_DIR=/cache/target \
    CARGO_BUILD_BUILD_DIR=/cache/target/build CARGO_BUILD_JOBS=6 \
    GOCACHE=/cache/go-build GOMODCACHE=/cache/go-mod GOTOOLCHAIN=local
WORKDIR /workspace
USER ${DEV_UID}:${DEV_GID}
DOCKERFILE
cat > "$stage/build/.dockerignore" <<'IGNORE'
**
!Dockerfile
!toolchain/
!toolchain/**
IGNORE
cat > "$stage/.gitignore" <<'IGNORE'
*
IGNORE
cat > "$stage/dev.sh" <<'DEV'
#!/usr/bin/env bash
set -euo pipefail
directory=.laravel-rust-docker
case "$1" in
    prepare)
        if [[ -n ${DOCKER_SQLITE_PARENT:-} ]]; then mkdir -p -- "$DOCKER_SQLITE_PARENT"; fi
        node --version
        python3 "$directory/dev.py" install &
        frontend_pid=$!
        trap 'kill "$frontend_pid" 2>/dev/null || true' EXIT
        if [[ $DOCKER_LARAVEL_FRAMEWORK == go ]]; then
            go version
            go list -mod=readonly -m -f 'Laravel Go {{.Version}}' go.laravel.com
            go build -mod=readonly -o /cache/go-bin/command .
        else
            rustc --version
            cargo_args=()
            [[ ! -f Cargo.lock ]] || cargo_args+=(--locked)
            cargo tree --edges normal --depth 1 --prefix none --format '{p}|{f}' "${cargo_args[@]}" |
                python3 "$directory/dev.py" features
            cargo build --locked
        fi
        wait "$frontend_pid"
        ;;
    key)
        if [[ $DOCKER_LARAVEL_FRAMEWORK == go ]]; then
            exec /cache/go-bin/command key:generate --show
        fi
        exec cargo run --locked --quiet -- --no-interaction key:generate --show
        ;;
    laravel|command)
        shift
        if [[ $DOCKER_LARAVEL_FRAMEWORK == go ]]; then
            exec go run -mod=readonly . "$@"
        fi
        exec cargo run --locked -- "$@"
        ;;
    npm|npx|node|pnpm|yarn) exec python3 "$directory/dev.py" frontend-command "$@" ;;
    app) exec python3 "$directory/dev.py" watch serve --host=0.0.0.0 --port=8000 ;;
    worker) exec python3 "$directory/dev.py" watch queue:work "$2" ;;
    vite) exec python3 "$directory/dev.py" vite ;;
    reverb) exec python3 "$directory/dev.py" watch reverb:start ;;
esac
DEV
cat > "$stage/project.sh" <<'PROJECT'
#!/usr/bin/env bash

if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    set -euo pipefail
    case "${1:-}" in
        laravel) service=app ;;
        npm|npx|node|pnpm|yarn) service=vite ;;
        *) printf 'Usage: %s {laravel|npm|npx|node|pnpm|yarn} [arguments]\n' "${0##*/}" >&2; exit 1 ;;
    esac

    cd -- "$(dirname -- "${BASH_SOURCE[0]}")/.."
    tty=()
    if [[ ! -t 0 || ! -t 1 ]]; then tty=(-T); fi

    # Use the project name in the generated Compose file.
    unset COMPOSE_PROJECT_NAME
    exec docker compose --env-file /dev/null -f .laravel-rust-docker/compose.yaml \
        exec "${tty[@]}" "$service" bash .laravel-rust-docker/dev.sh "$@"
fi
PROJECT
project_bindings >> "$stage/project.sh"
cat > "$stage/laravel.bash" <<'LARAVEL'
#!/usr/bin/env bash
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then
    exec "$(dirname -- "${BASH_SOURCE[0]}")/project.sh" laravel "$@"
fi
source "$(dirname -- "${BASH_SOURCE[0]}")/project.sh"
LARAVEL
chmod +x "$stage/project.sh" "$stage/laravel.bash"
cat > "$stage/dev.py" <<'DEV'
import hashlib
import json
import os
import signal
import subprocess
import sys
import time
from pathlib import Path

directory = Path(__file__).parent


def features():
    framework = [line.rstrip().split("|", 1) for line in sys.stdin if line.startswith("laravel-rust v")]
    if len(framework) != 1:
        sys.exit("Expected one laravel-rust application dependency in Cargo.toml.")
    version, features = framework[0]
    available = set(features.split(","))
    needed = set((directory / "required-features").read_text().split())
    if needed - available:
        sys.exit("Enable these laravel-rust Cargo features for the active settings: "
                 + ", ".join(sorted(needed - available))
                 + ". Update Cargo.toml (and Cargo.lock if present), then rerun.")
    print(version.replace("laravel-rust v", "Laravel Rust ", 1) + " with " + ", ".join(sorted(needed)))


def frontend(action, arguments):
    config = json.loads((directory / "frontend.json").read_text())
    manager, spec = config["manager"], config["managerSpec"]
    corepack = ["npx", "--yes", "--package", "corepack", "corepack"]
    if manager == "npm":
        runner = ["npx", "--yes", "--package", spec, "npm"] if spec else ["npm"]
        install = ["ci", "--no-audit", "--no-fund"]
    else:
        runner = corepack + [manager]
        install = ["install", "--frozen-lockfile"] if manager == "pnpm" or spec.startswith("yarn@1.") else [
            "install", "--immutable"
        ]

    def execute(command):
        os.execvp(command[0], command)

    if action == "frontend-command":
        if arguments[0] == manager:
            execute(runner + arguments[1:])
        if arguments[0] in {"pnpm", "yarn"}:
            execute(corepack + arguments)
        execute(arguments)

    if action == "vite":
        command = config["command"]
        if command[0] == manager:
            command = runner + command[1:]
        elif manager == "yarn":
            command = runner + ["run", Path(command[0]).name] + command[1:]
        elif manager == "pnpm":
            command = runner + ["exec", Path(command[0]).name] + command[1:]
        else:
            command[0] = "./node_modules/" + command[0]
        execute(command + ["--config", str(directory / "vite.config.mjs")])

    check = """
        const path = require('node:path');
        const semver = require(path.resolve(path.dirname(process.execPath),
            '../lib/node_modules/npm/node_modules/semver'));
        const range = require('./package.json').engines?.node;
        if (range && !semver.satisfies(process.version, range)) {
            console.error(`Node ${process.version} does not satisfy engines.node ${range}. Set LARAVEL_DOCKER_NODE.`);
            process.exit(1);
        }
    """
    subprocess.run(["node", "-e", check], check=True)
    digest = hashlib.sha256(subprocess.check_output(["node", "--version"]))
    for name in ("package.json", config["lock"], ".npmrc", ".yarnrc.yml", "pnpm-workspace.yaml"):
        path = Path(name)
        if path.is_file():
            digest.update(path.read_bytes())
    marker = Path("node_modules/.laravel-rust-docker-install")
    if marker.is_file() and marker.read_text() == digest.hexdigest():
        return
    marker.unlink(missing_ok=True)
    subprocess.run(runner + install, stdin=subprocess.DEVNULL, check=True)
    marker.write_text(digest.hexdigest())


def watch(arguments):
    go = os.environ["DOCKER_LARAVEL_FRAMEWORK"] == "go"
    if go:
        binary = "/cache/go-bin/" + "-".join(arguments[:2] if arguments[0] == "queue:work" else arguments[:1])
        command = ["bash", "-c", 'go build -mod=readonly -o "$1" . && exec "$1" "${@:2}"',
                   "laravel-go", binary, *arguments]
        paths = ("go.mod", "go.sum", "database/migrations", "database/schema", "resources/views", ".env")
    else:
        command = ["cargo", "run", "--locked", "--quiet", "--", *arguments]
        paths = ("src", "database/migrations", "database/schema", "resources/views",
                 "Cargo.toml", "Cargo.lock", "build.rs", ".env")

    def source_files():
        for name in paths:
            path = Path(name)
            yield from path.rglob("*") if path.is_dir() else (path,)
        if go:
            for root, folders, files in os.walk("."):
                folders[:] = [name for name in folders if not name.startswith(".")
                              and name not in {"node_modules", "public", "storage", "vendor"}]
                yield from (Path(root) / name for name in files
                            if name.endswith(".go") and not name.endswith("_test.go"))

    def snapshot():
        return {str(file): file.stat().st_mtime_ns for file in source_files() if file.is_file()}

    def stop(signum, frame):
        raise SystemExit(128 + signum)

    def terminate(process):
        if process.poll() is None:
            os.killpg(process.pid, signal.SIGTERM)
            try:
                process.wait(timeout=8)
            except subprocess.TimeoutExpired:
                os.killpg(process.pid, signal.SIGKILL)
                process.wait()

    for sig in (signal.SIGTERM, signal.SIGINT):
        signal.signal(sig, stop)
    while True:
        try:
            old = snapshot()
        except FileNotFoundError:
            continue
        process = subprocess.Popen(command, start_new_session=True)
        try:
            # Keep watching after the command exits so an edit can repair a compilation failure.
            while True:
                time.sleep(0.5)
                process.poll()
                try:
                    if snapshot() != old:
                        break
                except FileNotFoundError:
                    continue
        finally:
            terminate(process)


match sys.argv[1]:
    case "features":
        features()
    case "install" | "vite" | "frontend-command":
        frontend(sys.argv[1], sys.argv[2:])
    case "watch":
        watch(sys.argv[2:])
DEV

safe_parent() {
    local current=$1
    while [[ $current != "$managed" ]]; do
        [[ ! -L $current ]] || fail "$current is a symlink. Move it before running the installer."
        current=$(dirname -- "$current")
    done
}
checksum() { "${sha256[@]}" < "$1" | cut -d ' ' -f 1; }
apply_configuration() {
    render_configuration
    # Detect edits before replacing managed templates; never overwrite a file we don't own.
    local -a checked_files=(.gitignore build/.dockerignore build/Dockerfile compose.yaml dev.sh dev.py
        frontend.json laravel.bash ports.json project.sh required-features vite.config.mjs build/toolchain/.keep)
    local toolchain
    if [[ -f $stage/Caddyfile ]]; then checked_files+=(Caddyfile); fi
    : > "$stage/build/toolchain/.keep"
    for toolchain in rust-toolchain rust-toolchain.toml; do
        if [[ -f $stage/build/toolchain/$toolchain ]]; then
            checked_files+=("build/toolchain/$toolchain")
        fi
    done
    local index_file=$managed/.installer-checksums file destination digest name next previous
    [[ ! -L $index_file ]] || fail "$index_file is a symlink."
    local -A known=() pending=()
    if [[ -f $index_file ]]; then
        while read -r digest name next; do
            [[ -n $name ]] || fail "$index_file contains an invalid record."
            known["$name"]=$digest
            pending["$name"]=$next
        done < "$index_file"
    fi
    for file in "${checked_files[@]}" "${!known[@]}"; do
        [[ $file =~ ^([a-zA-Z0-9_.-]+/)*[a-zA-Z0-9_.-]+$ && /$file/ != *'/../'* && /$file/ != *'/./'* ]] ||
            fail "$index_file has an invalid path."
        destination=$managed/$file
        safe_parent "$destination"
        if [[ -e $destination ]]; then
            [[ -f $destination ]] || fail "$destination must be a regular file."
            digest=$(checksum "$destination")
            [[ $digest == "${known[$file]:-}" || $digest == "${pending[$file]:-}" ]] ||
                fail "$destination has local changes or was created outside the installer. Move it to keep it."
        fi
    done

    : > "$stage/checksums"
    : > "$stage/pending"
    for file in "${checked_files[@]}"; do
        previous=-
        if [[ -f $managed/$file ]]; then previous=$(checksum "$managed/$file"); fi
        digest=$(checksum "$stage/$file")
        printf '%s %s\n' "$digest" "$file" >> "$stage/checksums"
        printf '%s %s %s\n' "$previous" "$file" "$digest" >> "$stage/pending"
    done
    local -a obsolete=()
    for file in "${!known[@]}"; do
        if [[ -f $managed/$file && ! -f $stage/$file ]]; then
            obsolete+=("$file")
            printf '%s %s -\n' "$(checksum "$managed/$file")" "$file" >> "$stage/pending"
        fi
    done
    # Record both versions before replacing files so a retry can resume an interrupted write.
    mv -f -- "$stage/pending" "$index_file"
    for file in "${checked_files[@]}"; do
        mkdir -p -- "$(dirname -- "$managed/$file")"
        cp -p -- "$stage/$file" "$stage/replace"
        mv -f -- "$stage/replace" "$managed/$file"
    done
    for file in "${obsolete[@]}"; do rm -f -- "$managed/$file"; done
    mv -f -- "$stage/checksums" "$index_file"

    local -a plan
    mapfile -t plan < "$stage/plan"
    database=${plan[0]}
    needs_key=${plan[1]}
    reverb=${plan[2]}
    mailpit=${plan[3]}
    read -r -a workers <<< "${plan[4]}"
    app_url=${plan[5]}
    vite_url=${plan[6]}
    reverb_url=${plan[7]}
    domain_names=${plan[8]}
    wildcard_domain=${plan[9]}
    read -r -a data_volumes <<< "${plan[10]}"
    mail_port=${plan[11]}
    proxy_address=${plan[12]}
    services=("${plan[@]:13}" app vite "${workers[@]}")
    [[ $reverb != yes ]] || services+=(reverb)
    [[ $https != yes ]] || services+=(proxy)
    if [[ ! -e .env && ! -L .env ]]; then
        (umask 077; set -o noclobber; cat .env.example > .env)
    fi
    if [[ $needs_key == yes ]]; then
        [[ ! -L $key_file ]] || fail "$key_file is a symlink."
        if [[ ! -e $key_file ]]; then
            (umask 077; set -o noclobber; : > "$key_file")
        fi
        [[ -f $key_file ]] || fail "$key_file must be a regular file."
    fi
    "${compose[@]}" config --quiet
    for volume in "${data_volumes[@]}"; do
        docker volume create "$volume" >/dev/null
    done
}

key_file=$managed/app-key.env
compose=(docker compose --env-file /dev/null -p "$project" -f "$managed/compose.yaml")
apply_configuration

printf 'Building the development image and preparing %s…\n' "$database"
"${compose[@]}" build app </dev/null
prepare_stack

if [[ $needs_key == yes && ! -s $key_file ]]; then
    key=$("${compose[@]}" run --rm --no-deps -T init key </dev/null)
    [[ $key =~ ^base64:[a-zA-Z0-9+/]+={0,2}$ ]] || fail 'key:generate did not return an application key.'
    (umask 077; printf 'APP_KEY=%s\n' "$key" > "$stage/app-key.env")
    mv -f -- "$stage/app-key.env" "$key_file"
    unset key
fi
for attempt in 1 2 3 4 5; do
    if "${compose[@]}" up -d --wait --wait-timeout "$timeout" --remove-orphans "${services[@]}" \
        </dev/null 2>&1 | tee "$stage/start.log"; then
        break
    fi
    conflict=$(sed -nE '/address already in use|port is already allocated|cannot assign requested address/{
        s/.*(127[.]0[.]0[.][0-9]+:[0-9]+).*/\1/
        t found
        b
        :found
        p
        q
    }' "$stage/start.log")
    if [[ $attempt == 5 || -z $conflict ]] || ! grep -Fxq -- "$conflict" "$stage/automatic-bindings"; then
        "${compose[@]}" ps
        printf 'Inspect logs with:'
        printf ' %q' "${compose[@]}" logs --tail=100
        printf '\n'
        exit 1
    fi
    printf '%s\n' "$conflict" >> "$stage/rejected-bindings"
    if [[ $conflict != 127.0.0.1:* ]] && grep -q 'cannot assign requested address' "$stage/start.log"; then
        alternate_loopback=no
    fi
    printf '%s became unavailable. Selecting another listening address or port…\n' "$conflict"
    apply_configuration
done
if [[ $https == yes ]]; then
    ca_file=$managed/local-ca.crt
    "${compose[@]}" exec -T proxy cat /data/caddy/pki/authorities/local/root.crt </dev/null > "$stage/root.crt"
    [[ ! -L $ca_file ]] || fail "$ca_file is a symlink."
    if [[ ! -e $ca_file ]]; then
        (set -o noclobber; cat "$stage/root.crt" > "$ca_file")
    elif ! cmp -s "$stage/root.crt" "$ca_file"; then
        fail "The local CA changed. Move $ca_file aside, rerun, and trust the new certificate."
    fi
    host_configured=no
    if [[ $local_host_setup == yes ]]; then
        if as_admin /bin/bash -c "$(declare -f configure_local_https)"$'\n''configure_local_https "$@"' \
            laracker-host-setup "$project" "$domain_names" "$proxy_address" < "$stage/root.crt"; then
            host_configured=yes
            printf '\nConfigured local HTTPS in /etc/hosts and the system trust store.\n'
            if [[ ${OSTYPE:-} == linux* ]]; then
                configure_chromium_trust "$root/$ca_file" "$project" "$root/$stage"
            fi
        else
            printf '\nAutomatic HTTPS host setup failed. See the manual setup below.\n' >&2
        fi
    fi
    if [[ $host_configured == no ]]; then
        printf '\nAdd this line to the hosts file on the machine running your browser\n'
        printf '%s %s\n' "$proxy_address" "$domain_names"
        printf 'Import this local root certificate into that machine’s trust store\n%s/%s\n' "$root" "$ca_file"
    fi
    if [[ -n $wildcard_domain ]]; then
        printf 'Map *.%s to %s in local DNS, or add each subdomain to your hosts file.\n' "$wildcard_domain" "$proxy_address"
    fi
fi
printf '\nApp      %s\nVite     %s\n' "$app_url" "$vite_url"
if [[ $reverb == yes ]]; then printf 'Reverb   %s\n' "$reverb_url"; fi
if [[ $mailpit == yes ]]; then printf 'Mailpit  http://localhost:%s\n' "$mail_port"; fi
printf 'Project commands  %q\n' "$root/$managed/project.sh"
if ! install_project_shell "$root"; then
    printf 'Bash startup setup failed. Run project commands with %q.\n' "$root/$managed/project.sh" >&2
fi
printf 'Follow logs with:'
printf ' %q' "${compose[@]}" logs -f
printf '\n'
if [[ ${LARACKER_LOAD_PROJECT:-} == yes ]]; then
    printf '%s\n' "$root/$managed/project.sh" >&3
fi
}

main "$@"
