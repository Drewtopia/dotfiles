'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const fmt = require('../post-edit-format.js');

// A repo at /r holding `files`; a tool is installed when node_modules/.bin/<tool> is listed.
const repo = (files, pkg = {}, texts = {}) => ({
    exists: p => files.includes(p.replace(/^\/r\//, '')),
    readPackage: () => pkg,
    readText: p => texts[p.replace(/^\/r\//, '')] ?? '',
});
const bin = tool => `node_modules/.bin/${tool}`;
const bins = list => list.map(t => t.bin.replace(/^\/r\//, ''));

test('the repo config picks the formatter, run from its own node_modules', () => {
    const cases = [
        [['.oxfmtrc.json', bin('oxfmt')], 'a.ts', 'oxfmt'],
        [['.prettierrc', bin('prettier')], 'a.ts', 'prettier'],
        [['prettier.config.mjs', bin('prettier')], 'notes.md', 'prettier'],
        [['biome.json', bin('biome')], 'a.tsx', 'biome'],
    ];
    for (const [files, file, tool] of cases) {
        assert.deepEqual(bins(fmt.formattersFor(file, '/r', repo(files))), [bin(tool)], file);
    }
});

test('a "prettier" key in package.json counts as prettier config', () => {
    const got = fmt.formattersFor('a.ts', '/r', repo([bin('prettier')], { prettier: {} }));
    assert.deepEqual(bins(got), [bin('prettier')]);
    const yaml = fmt.formattersFor('a.ts', '/r', repo([bin('prettier')], {}, { 'package.yaml': 'name: x\nprettier:\n  semi: false\n' }));
    assert.deepEqual(bins(yaml), [bin('prettier')]);
});

test('an "eslintConfig" key in package.json counts as eslint config', () => {
    assert.deepEqual(bins(fmt.lintersFor('a.ts', '/r', repo([bin('eslint')], { eslintConfig: {} }))), [bin('eslint')]);
});

test('no formatter without a config, an installed binary, or a git root', () => {
    assert.deepEqual(fmt.formattersFor('a.ts', '/r', repo([bin('prettier')])), []);
    assert.deepEqual(fmt.formattersFor('a.ts', '/r', repo(['.prettierrc'])), []);
    assert.deepEqual(fmt.formattersFor('a.ts', '', repo(['.prettierrc', bin('prettier')])), []);
    assert.deepEqual(fmt.formattersFor('notes.md', '/r', repo(['.oxfmtrc.json', bin('oxfmt')])), []);
});

test('the repo config picks the linters', () => {
    const both = repo(['oxlint.config.ts', bin('oxlint'), 'eslint.config.js', bin('eslint')]);
    assert.deepEqual(bins(fmt.lintersFor('a.ts', '/r', both)), [bin('oxlint'), bin('eslint')]);
    assert.deepEqual(bins(fmt.lintersFor('a.ts', '/r', repo(['.eslintrc.json', bin('eslint')]))), [bin('eslint')]);
    assert.deepEqual(bins(fmt.lintersFor('a.ts', '/r', repo([bin('eslint')]))), []);
    assert.deepEqual(bins(fmt.lintersFor('notes.md', '/r', both)), []);
});

test('python, go, rust and shell keep their PATH formatters', () => {
    assert.deepEqual(fmt.formattersFor('mod.py', '', repo([])), [
        { bin: 'ruff', args: ['check', '--fix', '--silent', '--force-exclude', 'mod.py'] },
        { bin: 'ruff', args: ['format', '--quiet', '--force-exclude', 'mod.py'] },
    ]);
    assert.equal(fmt.formattersFor('main.go', '', repo([]))[0].bin, 'gofmt');
    assert.equal(fmt.formattersFor('lib.rs', '', repo([]))[0].bin, 'rustfmt');
    assert.equal(fmt.formattersFor('run.sh', '', repo([]))[0].bin, 'shfmt');
});

test('python files are linted by ruff on PATH only when the git root holds ruff config', () => {
    assert.equal(fmt.lintersFor('a.py', '/r', repo(['ruff.toml']))[0].bin, 'ruff');
    const pyproject = text => repo([], {}, { 'pyproject.toml': text });
    assert.equal(fmt.lintersFor('a.py', '/r', pyproject('[project]\n[tool.ruff.lint]\n'))[0].bin, 'ruff');
    assert.deepEqual(fmt.lintersFor('a.py', '/r', pyproject('[project]\n')), []);
    assert.deepEqual(fmt.lintersFor('a.py', '', repo(['ruff.toml'])), []);
});

test('a ruff finding on a changed line blocks, one on an unchanged line does not', () => {
    const out = [
        'a.py:1:8: F401 [*] `os` imported but unused',
        'a.py:3:1: invalid-syntax: unexpected EOF while parsing',
        'Found 2 errors.',
    ].join('\n');
    const res = fmt.run(
        { tool_input: { file_path: '/r/a.py' } },
        {
            ...repo(['ruff.toml']),
            repoRoot: () => '/r',
            git: args => (args.includes('ls-files') ? 'a.py' : '@@ -2,0 +3,1 @@\n+x'),
            spawn: cmd => (cmd === 'ruff' ? { status: 1, stdout: out, stderr: '' } : { status: 0 }),
        },
    );
    assert.equal(res.exitCode, 2);
    assert.match(res.stderr, /invalid-syntax/);
    assert.doesNotMatch(res.stderr, /F401/);
});

test('shell files are linted by shellcheck on PATH, with or without a repo', () => {
    for (const root of ['', '/r']) {
        const [l] = fmt.lintersFor('run.sh', root, repo([]));
        assert.equal(l.bin, 'shellcheck');
        assert.deepEqual(
            l.parse('run.sh:3:5: warning: Quote this. [SC2086]\nrun.sh:9:1: note: Ok [SC2148]\nrun.sh:12:2: error: Bad [SC1073]'),
            [
                { line: 3, text: 'run.sh:3:5: warning: Quote this. [SC2086]' },
                { line: 12, text: 'run.sh:12:2: error: Bad [SC1073]' },
            ],
        );
    }
});

test('unknown / extensionless files get no tools', () => {
    for (const file of ['Makefile', 'a.lock', '']) {
        assert.deepEqual(fmt.formattersFor(file, '/r', repo([])), []);
        assert.deepEqual(fmt.lintersFor(file, '/r', repo([])), []);
    }
});

test('extractFilePath reads file_path then path', () => {
    assert.equal(fmt.extractFilePath({ tool_input: { file_path: 'a.ts' } }), 'a.ts');
    assert.equal(fmt.extractFilePath({ tool_input: { path: 'b.ts' } }), 'b.ts');
    assert.equal(fmt.extractFilePath({ tool_input: {} }), '');
});

// run(): formats, then lints; only a linter reporting errors (exit 1) blocks.
const lintRepo = status => {
    const calls = [];
    const deps = {
        ...repo(['.oxfmtrc.json', bin('oxfmt'), 'oxlint.config.ts', bin('oxlint')]),
        repoRoot: () => '/r',
        spawn: (cmd, args) => {
            calls.push(cmd.replace(/^\/r\//, ''));
            return cmd.endsWith('oxlint') ? { status, stdout: 'a.ts:1:1: error no-debugger', stderr: '' } : { status: 0 };
        },
    };
    return { deps, calls };
};

test('with oxfmt and oxlint, the formatters are oxc\'s documented oxlint --fix then oxfmt', () => {
    const got = fmt.formattersFor('a.ts', '/r', repo(['.oxfmtrc.json', bin('oxfmt'), 'oxlint.config.ts', bin('oxlint')]));
    assert.deepEqual(
        got.map(f => [f.bin.replace(/^\/r\//, ''), f.args]),
        [
            [bin('oxlint'), ['--fix', '--no-error-on-unmatched-pattern', 'a.ts']],
            [bin('oxfmt'), ['--no-error-on-unmatched-pattern', 'a.ts']],
        ],
    );
});

test('run fixes and formats before it lints, and feeds lint errors back with exit 2', () => {
    const { deps, calls } = lintRepo(1);
    const res = fmt.run({ tool_input: { file_path: '/r/a.ts' } }, deps);
    assert.deepEqual(calls, [bin('oxlint'), bin('oxfmt'), bin('oxlint')]);
    assert.equal(res.exitCode, 2);
    assert.match(res.stderr, /no-debugger/);
});

test('run passes a clean lint and ignores a linter crash or timeout', () => {
    for (const status of [0, 2, null]) {
        const { deps } = lintRepo(status);
        assert.equal(fmt.run({ tool_input: { file_path: '/r/a.ts' } }, deps).exitCode, 0, String(status));
    }
});

test('run is a no-op (exit 0) for files with no tools', () => {
    const { deps, calls } = lintRepo(1);
    assert.equal(fmt.run({ tool_input: { file_path: '/r/Makefile' } }, deps).exitCode, 0);
    assert.deepEqual(calls, []);
});

// Only errors on lines changed since HEAD block, so old lint debt in a file stays quiet.
const OXLINT_OUT = [
    'a.ts:2:5: `debugger` statement is not allowed [Error/eslint(no-debugger)]',
    'a.ts:5:7: Variable x is declared but never used. [Error/eslint(no-unused-vars)]',
    'a.ts:6:1: Prefer const [Warning/eslint(prefer-const)]',
    '',
    '3 problems',
].join('\n');
const ESLINT_OUT = JSON.stringify([
    {
        filePath: '/r/a.ts',
        messages: [
            { line: 2, column: 1, severity: 2, ruleId: 'no-var', message: 'Unexpected var' },
            { line: 5, column: 1, severity: 2, ruleId: 'eqeqeq', message: 'Expected ===' },
            { line: 6, column: 1, severity: 1, ruleId: 'no-console', message: 'Unexpected console' },
        ],
    },
]);
const changedRepo = ({ tracked = true, diff = '@@ -4,0 +5,2 @@\n+x\n+y', oxlint = OXLINT_OUT, status, eslint } = {}) => ({
    ...repo(['oxlint.config.ts', bin('oxlint'), ...(eslint ? ['eslint.config.js', bin('eslint')] : [])]),
    repoRoot: () => '/r',
    git: args => (args.includes('ls-files') ? (tracked ? 'a.ts' : '') : args.includes('diff') ? diff : ''),
    spawn: cmd =>
        cmd.endsWith('oxlint')
            ? { status: status ?? (oxlint ? 1 : 0), stdout: oxlint || '', stderr: '' }
            : { status: status ?? 1, stdout: eslint, stderr: '' },
});
const lint = deps => fmt.run({ tool_input: { file_path: '/r/a.ts' } }, deps);
const context = res => JSON.parse(res.stdout).hookSpecificOutput;

test('errors on changed lines block, with the warnings on changed lines beside them', () => {
    const res = lint(changedRepo());
    assert.equal(res.exitCode, 2);
    assert.match(res.stderr, /no-unused-vars/);
    assert.match(res.stderr, /prefer-const/);
    assert.doesNotMatch(res.stderr, /no-debugger/);
});

test('errors only on unchanged lines, or only warnings, do not block', () => {
    assert.equal(lint(changedRepo({ diff: '@@ -9,0 +10,1 @@\n+z' })).exitCode, 0);
    assert.equal(lint(changedRepo({ diff: '@@ -5,0 +6,1 @@\n+z' })).exitCode, 0);
});

test('warnings on changed lines reach Claude as context without blocking', () => {
    const res = lint(changedRepo({ diff: '@@ -5,0 +6,1 @@\n+z' }));
    assert.equal(context(res).hookEventName, 'PostToolUse');
    assert.match(context(res).additionalContext, /prefer-const/);
    assert.doesNotMatch(context(res).additionalContext, /no-debugger|no-unused-vars/);
});

test('long warning lines stay under the 10,000-character context limit', () => {
    const long = `a.ts:5:1: ${'x'.repeat(500)} [Warning/playwright(require-tags)]`;
    const res = lint(changedRepo({ oxlint: Array(60).fill(long).join('\n'), status: 0 }));
    assert.ok(res.stdout.length < 10000, String(res.stdout.length));
});

test('a lint that exits 0 with only warnings is still reported', () => {
    const warning = 'a.ts:5:1: Test must have at least one tag [Warning/playwright(require-tags)]\n\n1 problem';
    const res = lint(changedRepo({ oxlint: warning, status: 0 }));
    assert.equal(res.exitCode, 0);
    assert.match(context(res).additionalContext, /require-tags/);
});

test('every line counts in a file git does not track yet', () => {
    const res = lint(changedRepo({ tracked: false }));
    assert.equal(res.exitCode, 2);
    assert.match(res.stderr, /no-debugger/);
    assert.match(res.stderr, /no-unused-vars/);
});

test('eslint JSON output is filtered the same way', () => {
    const res = lint(changedRepo({ oxlint: '', eslint: ESLINT_OUT }));
    assert.equal(res.exitCode, 2);
    assert.match(res.stderr, /eqeqeq/);
    assert.match(res.stderr, /no-console/);
    assert.doesNotMatch(res.stderr, /no-var/);
});

test('output it cannot parse is reported whole rather than hidden', () => {
    const res = lint(changedRepo({ oxlint: 'thread panicked at config.rs' }));
    assert.equal(res.exitCode, 2);
    assert.match(res.stderr, /panicked/);
});
