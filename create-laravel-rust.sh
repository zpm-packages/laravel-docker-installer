#!/usr/bin/env bash
# Copyright (c) 2026 ZPM Packages. Released under the MIT License.
set -euo pipefail

fail() {
    printf '%s\n' "$*" >&2
    exit 1
}

usage() {
    cat <<'HELP'
Usage: create-laravel-rust.sh [--vue | --svelte] [app-name]

The official React scaffold is the default.
Vue and Svelte use Docker or a compatible local Node.js and npm to write a lockfile.
HELP
}

main() {
    local project=my-app project_set=no frontend=react argument repo release_url tag move=mv
    for argument in "$@"; do
        case "$argument" in
            -h|--help) usage; return ;;
            --vue|--svelte)
                if [[ $frontend != react && $frontend != "${argument#--}" ]]; then
                    fail 'Choose either --vue or --svelte.'
                fi
                frontend=${argument#--}
                ;;
            ''|.|..|*/*|-*) fail 'Choose a name for a new directory in the current folder. See --help.' ;;
            *)
                if [[ $project_set == yes ]]; then
                    usage >&2
                    exit 1
                fi
                project=$argument
                project_set=yes
                ;;
        esac
    done
    if [[ -e $project || -L $project ]]; then
        fail "An entry named \"$project\" already exists in the current folder."
    fi

    if [[ ${OSTYPE:-} == darwin* ]]; then
        command -v gmv >/dev/null || fail 'Install GNU coreutils with brew install coreutils.'
        move=gmv
    fi

    repo=https://github.com/laravel/rust
    release_url=$(curl -fsS -o /dev/null -w '%{redirect_url}' "$repo/releases/latest") ||
        fail 'Could not resolve the latest Laravel Rust release.'
    tag=${release_url##*/}
    if [[ $release_url != "$repo/releases/tag/$tag" || ! $tag =~ ^[a-zA-Z0-9][a-zA-Z0-9._-]*$ ]]; then
        fail 'Could not resolve the latest Laravel Rust release.'
    fi

    stage=$(mktemp -d ./.laravel-rust-create.XXXXXXXX)
    trap 'rm -rf -- "$stage"' EXIT
    trap 'exit 130' INT
    trap 'exit 143' TERM

    curl -fsSL --proto '=https' --proto-redir '=https' "$repo/archive/refs/tags/$tag.tar.gz" -o "$stage/release.tar.gz"
    mkdir -- "$stage/app"
    tar -xzf "$stage/release.tar.gz" --strip-components=1 -C "$stage/app"

    if [[ ! -f $stage/app/Cargo.toml || ! -f $stage/app/src/main.rs || ! -f $stage/app/.env.example ]]; then
        fail "Laravel Rust $tag did not contain the expected application scaffold."
    fi
    (umask 077; cp -- "$stage/app/.env.example" "$stage/app/.env")
    if [[ $frontend != react ]]; then
        scaffold_frontend "$stage/app" "$frontend"
    fi

    # Publish the prepared scaffold in one move, even if another process creates the destination.
    if ! "$move" -nT -- "$stage/app" "$project" || [[ -d $stage/app ]]; then
        if [[ -e $project || -L $project ]]; then
            fail "An entry named \"$project\" already exists in the current folder."
        fi
        fail "Could not create the directory \"$project\"."
    fi

    if [[ $frontend == react ]]; then
        printf 'Created %s from Laravel Rust %s.\n' "$project" "$tag"
    else
        printf 'Created %s from Laravel Rust %s with %s.\n' "$project" "$tag" "$frontend"
    fi
}

scaffold_frontend() {
    local destination=$1 frontend=$2 physical adapter plugin_import plugin
    local -a runtime
    if command -v docker >/dev/null && docker info >/dev/null 2>&1; then
        physical=$(cd "$destination" && pwd -P)
        [[ $physical != *','* && $physical != *$'\n'* ]] ||
            fail 'Use a parent directory without commas or newlines for Docker bind mounts.'
        runtime=(docker run --rm -i --user "$(id -u):$(id -g)"
            --mount "type=bind,source=$physical,target=/app" -w /app
            -e npm_config_cache=/tmp/npm-cache node:22-bookworm-slim node)
    elif command -v node >/dev/null && command -v npm >/dev/null; then
        runtime=(node)
    else
        fail "The $frontend scaffold needs a running Docker daemon or compatible Node.js and npm."
    fi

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
        "${runtime[@]}" - "$frontend" "$adapter" <<'NODE'
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');

const [frontend, adapter] = process.argv.slice(2);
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
if (!template.includes('resources/js/app.tsx') || !template.includes('~ ".tsx"')) {
    throw new Error('The released scaffold uses an unexpected Inertia asset template.');
}
fs.writeFileSync(view, template.replace(/^[ \t]*\{\{ vite_react_refresh\(\) \}\}\r?\n/m, '')
    .replace('resources/js/app.tsx', 'resources/js/app.ts')
    .replace('~ ".tsx"', '~ ".' + frontend + '"'));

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
        'Match the Rust Inertia component names with pages in `resources/js/pages/` using the `.' + frontend + '` extension.',
        'Use the Inertia adapter `' + adapter + '` for links, forms, and shared props.',
        'Consult the installed Laravel Rust framework documentation for the server-side Inertia API.',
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

main "$@"
