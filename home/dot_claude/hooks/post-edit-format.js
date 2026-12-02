#!/usr/bin/env node
'use strict';
// PostToolUse(Edit|Write): fix and format the edited file, then lint it. JS-family tools come
// from the config at the file's git root and run only from that repo's node_modules,
// so a repo's own versions and plugins apply and a repo without a config is untouched.
// Only findings on lines changed since HEAD count. An error blocks (exit 2 feeds it to
// Claude); a warning alone reaches Claude as additionalContext without blocking.
// Shell files go to shellcheck on PATH (warnings and errors), with or without a repo.
// Python files get ruff's safe fixes and ruff format from PATH, and are linted by it when the
// git root holds ruff config; every finding is an error.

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

function formattersFor(file, root, repo = fsRepo) {
    if (!file) return [];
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
        case 'sh':
        case 'bash':
            return [{ bin: 'shfmt', args: ['-w', file] }];
    }
    if (!root) return [];
    const oxfmt = JS_EXT.has(ext) && repoTool(root, 'oxfmt', OXFMT_CONFIGS, repo);
    if (oxfmt) {
        // oxc's documented agent hook: oxlint's safe fixes, then oxfmt.
        const oxlint = repoTool(root, 'oxlint', OXLINT_CONFIGS, repo);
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
            'prettier' in repo.readPackage(root) ||
                /^prettier:/m.test(repo.readText(path.join(root, 'package.yaml'))),
        );
    if (prettier) return [{ bin: prettier, args: ['--write', file] }];
    const biome = BIOME_EXT.has(ext) && repoTool(root, 'biome', BIOME_CONFIGS, repo);
    if (biome) return [{ bin: biome, args: ['format', '--write', file] }];
    return [];
}

function lintersFor(file, root, repo = fsRepo) {
    if (!file) return [];
    if (SHELL_EXT.has(extOf(file)))
        return [{ bin: 'shellcheck', args: ['--format=gcc', '--severity=warning', file], parse: parseGcc }];
    if (extOf(file) === 'py') {
        const configured =
            root &&
            (RUFF_CONFIGS.some(c => repo.exists(path.join(root, c))) ||
                /^\[tool\.ruff/m.test(repo.readText(path.join(root, 'pyproject.toml'))));
        return configured
            ? [{ bin: 'ruff', args: ['check', '--output-format', 'concise', '--force-exclude', file], parse: parseRuff }]
            : [];
    }
    if (!root || !JS_EXT.has(extOf(file))) return [];
    const oxlint = repoTool(root, 'oxlint', OXLINT_CONFIGS, repo);
    const eslint = repoTool(root, 'eslint', ESLINT_CONFIGS, repo, 'eslintConfig' in repo.readPackage(root));
    return [
        ...(oxlint
            ? [{ bin: oxlint, args: ['--format', 'unix', '--no-error-on-unmatched-pattern', file], parse: parseUnix }]
            : []),
        ...(eslint ? [{ bin: eslint, args: ['--format', 'json', file], parse: parseEslintJson }] : []),
    ];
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

    for (const f of formattersFor(file, root, repo)) {
        try {
            spawn(f.bin, f.args, root);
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
            res = spawn(l.bin, l.args, root);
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
    if (errors.length > 0) {
        const also = warnings.length > 0 ? `\nWarnings on lines you changed:\n${warnings.join('\n')}` : '';
        return { exitCode: 2, stderr: `Lint errors in ${file}:\n${capped(errors.join('\n') + also)}` };
    }
    if (warnings.length === 0) return { exitCode: 0 };
    const additionalContext = `Lint warnings on lines you changed in ${file} (not blocking; fix them unless the rule is wrong here):\n${capped(warnings.join('\n'))}`;
    return { exitCode: 0, stdout: JSON.stringify({ hookSpecificOutput: { hookEventName: 'PostToolUse', additionalContext } }) };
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
