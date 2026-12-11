'use strict';

const { test } = require('node:test');
const assert = require('node:assert');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const HOOK = path.join(__dirname, '..', 'executable_session-start-decisions.sh');
const URL = 'https://example.test/plan';

const LIST = [
    { id: 'b', decision: 'Second rule.', order: 20 },
    { id: 'gone', decision: 'Retired rule.', order: 5, removed: true },
    { id: 'a', decision: 'First rule,\nwrapped.', order: 10 },
];

function setup() {
    const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'decisions-'));
    const main = path.join(dir, 'main');
    const git = (...args) => execFileSync('git', args, { cwd: main, stdio: 'pipe' });
    fs.mkdirSync(main);
    git('init', '-q', '-b', 'main');
    git('-c', 'user.name=t', '-c', 'user.email=t@t', 'commit', '-q', '--allow-empty', '-m', 'init');
    git('worktree', 'add', '-q', '-b', 'side', path.join(dir, 'wt'));
    const list = path.join(dir, 'decisions.json');
    fs.writeFileSync(list, JSON.stringify(LIST));
    return { dir, main, wt: path.join(dir, 'wt'), list };
}

const run = (cwd, args) => execFileSync('bash', [HOOK, ...args], { cwd, encoding: 'utf8' });

test('a worktree of the named repo sees the active decisions in order, with the live link and precedence', () => {
    const { main, wt, list } = setup();
    const out = run(wt, [main, list, URL]);
    assert.ok(out.includes(URL));
    assert.match(out, /win over memory notes/);
    assert.ok(out.includes('- First rule, wrapped.\n- Second rule.\n'));
    assert.ok(!out.includes('Retired rule.'));
});

test('another repo sees nothing', () => {
    const { dir, list } = setup();
    const other = path.join(dir, 'other');
    fs.mkdirSync(other);
    execFileSync('git', ['init', '-q'], { cwd: other });
    assert.strictEqual(run(other, [path.join(dir, 'main'), list, URL]), '');
});

test('a machine without the list sees nothing and the hook exits 0', () => {
    const { dir, main } = setup();
    assert.strictEqual(run(main, [main, path.join(dir, 'missing.json'), URL]), '');
});

test('no arguments: nothing', () => {
    const { main } = setup();
    assert.strictEqual(run(main, []), '');
});
