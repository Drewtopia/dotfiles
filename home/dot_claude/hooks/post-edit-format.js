#!/usr/bin/env node
'use strict';
// PostToolUse(Edit|Write): fix and format the edited file, then lint it. JS-family tools come
// from the config at the file's git root and run from that repo's node_modules, so a repo's
// own versions and plugins apply and a repo without a config is untouched. oxfmt and oxlint,
// which load no plugins, fall back to PATH when the repo has their JSON config but no copy.
// Only findings on lines changed since HEAD count. An error blocks (exit 2 feeds it to
// Claude); a warning alone reaches Claude as additionalContext without blocking.
// Shell files (.sh, .bash, or no extension and a bash/sh/zsh `#!` line) get shfmt and
// shellcheck (warnings and errors) from PATH, with or without a repo; zsh skips shellcheck,
// which rejects it. Python files get ruff's safe fixes and ruff format from PATH, and are
// linted by it when the git root holds ruff config; every finding is an error.
// A tool not on PATH is named in one line.

const fs = require('node:fs');
const path = require('node:path');
const { spawnSync } = require('node:child_process');
const { readStdin, parseInput } = require('./lib/hook-io');
const { isHookEnabled } = require('./lib/hook-flags');
const { git, repoRoot } = require('./lib/git');

const HOOK_ID = 'post:edit:format';
const TIMEOUT_MS = 20000;
const MAX_LINES = 60;
const MAX_CHARS = 8000;

const JS_EXT = new Set(['js', 'jsx', 'ts', 'tsx', 'mjs', 'cjs', 'mts', 'cts']);
const PRETTIER_EXT = new Set([...JS_EXT, 'json', 'md', 'yaml', 'yml', 'css', 'scss', 'html']);
// Every type oxfmt's docs list. The standalone binary on PATH skips the Prettier-backed ones
// (svelte, astro, mdx, handlebars, mjml) as unmatched; the npm package formats them.
const OXFMT_EXT = new Set([
    ...JS_EXT,
    ...['json', 'jsonc', 'json5', 'babelrc', 'swcrc', 'yml', 'yaml', 'toml', 'md', 'markdown'],
    ...['css', 'scss', 'less', 'pcss', 'postcss', 'graphql', 'gql', 'graphqls'],
    ...['html', 'htm', 'xhtml', 'vue', 'svelte', 'astro', 'mdx', 'hbs', 'handlebars', 'mjml'],
]);
const BIOME_EXT = new Set([...JS_EXT, 'json', 'jsonc', 'css']);

const SHELL_EXT = new Set(['sh', 'bash']);

const OXFMT_CONFIGS = ['.oxfmtrc.json', '.oxfmtrc.jsonc', 'oxfmt.config.ts', 'oxfmt.config.mts'];
const PRETTIER_CONFIGS = [
    '.prettierrc',
    ...['json', 'json5', 'yaml', 'yml', 'toml', 'js', 'cjs', 'mjs', 'ts', 'mts', 'cts'].map(e => `.prettierrc.${e}`),
    ...['js', 'cjs', 'mjs', 'ts', 'mts', 'cts'].map(e => `prettier.config.${e}`),
];
const BIOME_CONFIGS = ['biome.json', 'biome.jsonc', '.biome.json', '.biome.jsonc'];
const OXLINT_CONFIGS = ['.oxlintrc.json', '.oxlintrc.jsonc', 'oxlint.config.ts', 'oxlint.config.mts'];
const RUFF_CONFIGS = ['ruff.toml', '.ruff.toml'];
const ESLINT_CONFIGS = [
    ...['js', 'mjs', 'cjs', 'ts', 'mts', 'cts'].map(e => `eslint.config.${e}`),
    '.eslintrc',
    ...['json', 'js', 'cjs', 'yml', 'yaml'].map(e => `.eslintrc.${e}`),
];

const extOf = file => (file.includes('.') ? file.slice(file.lastIndexOf('.') + 1).toLowerCase() : '');

// The interpreter named by a `#!` line, directly or through env (`#!/usr/bin/env -S bash -e`).
const SHEBANG = /^#!\s*(?:\S*\/)?(?:env\s+(?:-\S+\s+)*)?(?:\S*\/)?(bash|zsh|sh)(?:\s|$)/;

/** 'sh' or 'bash' by extension; for a file with none, 'sh', 'bash' or 'zsh' by its `#!` line. */
function shellOf(file, repo) {
    const ext = extOf(file);
    if (SHELL_EXT.has(ext)) return ext;
    // A chezmoi template's `{{ }}` is not shell, like a `.tmpl` file's.
    if (path.extname(file) || file.split(path.sep).includes('.chezmoitemplates')) return null;
    const m = repo.readText(file).split('\n', 1)[0].match(SHEBANG);
    return m ? m[1] : null;
}

const fsRepo = {
    exists: p => fs.existsSync(p),
    readPackage: root => {
        try {
            return JSON.parse(fs.readFileSync(path.join(root, 'package.json'), 'utf8'));
        } catch {
            return {};
        }
    },
    readText: p => {
        try {
            return fs.readFileSync(p, 'utf8');
        } catch {
            return '';
        }
    },
};

/** The repo's own binary for `tool` when `root` holds one of `configs` (or `configured`), else null. */
function repoTool(root, tool, configs, repo, configured = false) {
    if (!configured && !configs.some(c => repo.exists(path.join(root, c)))) return null;
    const bin = path.join(root, 'node_modules', '.bin', tool);
    return repo.exists(bin) ? bin : null;
}

/**
 * repoTool for oxfmt and oxlint, falling back to the one on PATH when
 * the repo has a JSON config but no copy of its own: those binaries cannot load a TS config.
 */
function oxcTool(root, tool, configs, repo) {
    const json = configs.filter(c => /\.jsonc?$/.test(c)).some(c => repo.exists(path.join(root, c)));
    return repoTool(root, tool, configs, repo) || (json ? tool : null);
}

function formattersFor(file, root, repo = fsRepo) {
    if (!file) return [];
    if (shellOf(file, repo)) return [{ bin: 'shfmt', args: ['-w', file] }];
    const ext = extOf(file);
    switch (ext) {
        case 'py':
            return [
                { bin: 'ruff', args: ['check', '--fix', '--silent', '--force-exclude', file] },
                { bin: 'ruff', args: ['format', '--quiet', '--force-exclude', file] },
            ];
        case 'go':
            return [{ bin: 'gofmt', args: ['-w', file] }];
        case 'rs':
            return [{ bin: 'rustfmt', args: [file] }];
    }
    if (!root) return [];
    const oxfmt = OXFMT_EXT.has(ext) && oxcTool(root, 'oxfmt', OXFMT_CONFIGS, repo);
    if (oxfmt) {
        // oxc's documented agent hook: oxlint's safe fixes, then oxfmt.
        const oxlint = JS_EXT.has(ext) && oxcTool(root, 'oxlint', OXLINT_CONFIGS, repo);
        return [
            ...(oxlint ? [{ bin: oxlint, args: ['--fix', '--no-error-on-unmatched-pattern', file] }] : []),
            { bin: oxfmt, args: ['--no-error-on-unmatched-pattern', file] },
        ];
    }
    const prettier =
        PRETTIER_EXT.has(ext) &&
        repoTool(
            root,
            'prettier',
            PRETTIER_CONFIGS,
            repo,
            'prettier' in repo.readPackage(root) || /^prettier:/m.test(repo.readText(path.join(root, 'package.yaml'))),
        );
    if (prettier) return [{ bin: prettier, args: ['--write', file] }];
    const biome = BIOME_EXT.has(ext) && repoTool(root, 'biome', BIOME_CONFIGS, repo);
    // `check`, not `format`, so Biome's safe lint fixes apply too, as oxlint --fix does for oxc.
    if (biome) return [{ bin: biome, args: ['check', '--write', '--no-errors-on-unmatched', file] }];
    return [];
}

function lintersFor(file, root, repo = fsRepo) {
    if (!file) return [];
    const shell = shellOf(file, repo);
    if (shell === 'zsh') return [];
    if (shell) return [{ bin: 'shellcheck', args: ['--format=gcc', '--severity=warning', file], parse: parseGcc }];
    if (extOf(file) === 'py') {
        const configured =
            root &&
            (RUFF_CONFIGS.some(c => repo.exists(path.join(root, c))) ||
                /^\[tool\.ruff/m.test(repo.readText(path.join(root, 'pyproject.toml'))));
        return configured
            ? [
                  {
                      bin: 'ruff',
                      args: ['check', '--output-format', 'concise', '--force-exclude', file],
                      parse: parseRuff,
                  },
              ]
            : [];
    }
    if (!root) return [];
    const biome = BIOME_EXT.has(extOf(file)) && repoTool(root, 'biome', BIOME_CONFIGS, repo);
    const biomeLint = biome
        ? [{ bin: biome, args: ['lint', '--reporter=github', '--no-errors-on-unmatched', file], parse: parseGithub }]
        : [];
    if (!JS_EXT.has(extOf(file))) return biomeLint;
    const oxlint = oxcTool(root, 'oxlint', OXLINT_CONFIGS, repo);
    const eslint = repoTool(root, 'eslint', ESLINT_CONFIGS, repo, 'eslintConfig' in repo.readPackage(root));
    return [
        ...(oxlint
            ? [{ bin: oxlint, args: ['--format', 'unix', '--no-error-on-unmatched-pattern', file], parse: parseUnix }]
            : []),
        ...(eslint ? [{ bin: eslint, args: ['--format', 'json', file], parse: parseEslintJson }] : []),
        ...biomeLint,
    ];
}

/** Findings as { line, text, warning } from biome `--reporter=github`: `::error title=…,line=N,…::msg`. */
function parseGithub(out) {
    return out.split('\n').flatMap(text => {
        const m = text.match(/^::(error|warning) .*?\bline=(\d+)/);
        return m ? [{ line: Number(m[2]), text, warning: m[1] === 'warning' }] : [];
    });
}

/** Findings as { line, text, warning } from oxlint `--format unix`. */
function parseUnix(out) {
    return out.split('\n').flatMap(text => {
        const m = text.match(/^.+?:(\d+):\d+: .*\[(Error|Warning)\//);
        return m ? [{ line: Number(m[1]), text, warning: m[2] === 'Warning' }] : [];
    });
}

/** Findings as { line, text } from shellcheck `--format=gcc`: `file:line:col: warning|error: msg [SCnnnn]`. */
function parseGcc(out) {
    return out.split('\n').flatMap(text => {
        const m = text.match(/^.+?:(\d+):\d+: (?:warning|error): /);
        return m ? [{ line: Number(m[1]), text }] : [];
    });
}

/** Findings as { line, text } from ruff `--output-format concise`: `file:line:col: CODE msg`. */
function parseRuff(out) {
    return out.split('\n').flatMap(text => {
        const m = text.match(/^.+?:(\d+):\d+: /);
        return m ? [{ line: Number(m[1]), text }] : [];
    });
}

/** Findings as { line, text, warning } from eslint `--format json`. */
function parseEslintJson(out) {
    try {
        return JSON.parse(out).flatMap(f =>
            f.messages
                .filter(m => m.severity === 1 || m.severity === 2)
                .map(m => ({
                    line: m.line,
                    text: `${f.filePath}:${m.line}:${m.column}: ${m.message} [${m.ruleId}]`,
                    warning: m.severity === 1,
                })),
        );
    } catch {
        return [];
    }
}

/** Lines changed since HEAD, or null when every line counts (a file git does not track). */
function changedLines(file, root, runGit) {
    if (!runGit(['-C', root, 'ls-files', '--error-unmatch', file])) return null;
    const lines = new Set();
    for (const [, start, count = '1'] of runGit(['-C', root, 'diff', '-U0', 'HEAD', '--', file]).matchAll(
        /^@@ -\S+ \+(\d+)(?:,(\d+))? @@/gm,
    )) {
        for (let i = 0; i < Number(count); i++) lines.add(Number(start) + i);
    }
    return lines;
}

function extractFilePath(input) {
    const ti = (input && input.tool_input) || {};
    return ti.file_path || ti.path || '';
}

const spawnTool = (cmd, args, cwd) =>
    spawnSync(cmd, args, { cwd: cwd || undefined, encoding: 'utf8', timeout: TIMEOUT_MS });

function run(input, deps = {}) {
    const repo = { ...fsRepo, ...deps };
    const spawn = deps.spawn || spawnTool;
    const file = extractFilePath(input);
    if (!file) return { exitCode: 0 };
    const root = (deps.repoRoot || repoRoot)(path.dirname(file));

    // spawnSync reports a binary it cannot find as error ENOENT instead of throwing.
    const skipped = new Set();
    const ran = (bin, res) => {
        if (res && res.error && res.error.code === 'ENOENT') skipped.add(bin);
        return res;
    };
    for (const f of formattersFor(file, root, repo)) {
        try {
            ran(f.bin, spawn(f.bin, f.args, root));
        } catch {
            /* formatting never blocks */
        }
    }
    const errors = [];
    const warnings = [];
    let changed;
    for (const l of lintersFor(file, root, repo)) {
        let res;
        try {
            res = ran(l.bin, spawn(l.bin, l.args, root));
        } catch {
            continue;
        }
        // Linters exit 0 when they found only warnings, 1 when they found an error.
        if (!res || (res.status !== 0 && res.status !== 1)) continue;
        const raw = `${res.stdout || ''}${res.stderr || ''}`.trim();
        const found = l.parse(res.stdout || '');
        // Output that parses to nothing is a linter failure worth seeing, not a clean file.
        if (found.length === 0) {
            if (res.status === 1) errors.push(raw);
            continue;
        }
        if (changed === undefined) changed = root ? changedLines(file, root, deps.git || git) : null;
        for (const e of found.filter(e => !changed || changed.has(e.line))) {
            (e.warning ? warnings : errors).push(e.text);
        }
    }
    const notes = [...skipped].map(b => `Skipped ${b} on ${file}: ${b} is not on PATH.`);
    if (errors.length > 0) {
        const also = warnings.length > 0 ? `\nWarnings on lines you changed:\n${warnings.join('\n')}` : '';
        const stderr = [`Lint errors in ${file}:\n${capped(errors.join('\n') + also)}`, ...notes].join('\n');
        return { exitCode: 2, stderr };
    }
    const context = [
        ...(warnings.length > 0
            ? [
                  `Lint warnings on lines you changed in ${file} (not blocking; fix them unless the rule is wrong here):\n${capped(warnings.join('\n'))}`,
              ]
            : []),
        ...notes,
    ];
    if (context.length === 0) return { exitCode: 0 };
    const additionalContext = context.join('\n');
    return {
        exitCode: 0,
        stdout: JSON.stringify({ hookSpecificOutput: { hookEventName: 'PostToolUse', additionalContext } }),
    };
}

// Claude Code swaps hook output over 10,000 characters for a file path it never reads.
function capped(text) {
    const lines = text.split('\n');
    const more = lines.length > MAX_LINES ? `\n… ${lines.length - MAX_LINES} more lines` : '';
    const shown = lines.slice(0, MAX_LINES).join('\n') + more;
    return shown.length > MAX_CHARS ? `${shown.slice(0, MAX_CHARS)}\n… cut at ${MAX_CHARS} characters` : shown;
}

async function main() {
    const raw = await readStdin();
    const input = parseInput(raw);
    let res = { exitCode: 0 };
    if (isHookEnabled(HOOK_ID)) {
        try {
            res = run(input);
        } catch {
            /* a broken hook never blocks the edit */
        }
    }
    if (res.stdout) process.stdout.write(res.stdout + '\n');
    if (res.stderr) process.stderr.write(res.stderr + '\n');
    process.exit(res.exitCode);
}

if (require.main === module) main();

module.exports = { run, formattersFor, lintersFor, extractFilePath, PRETTIER_EXT };
