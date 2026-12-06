'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const crypto = require('node:crypto');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const openPr = require('../.github/actions/open-pr/open-pr.js');
const { buildLocalGitEnv, gitExec, parseRawDiff } = openPr._internals;

const BASE_ENV = {
  PATH: process.env.PATH,
  HOME: os.tmpdir(),
  TMPDIR: os.tmpdir(),
};

function git(cwd, args) {
  return execFileSync('git', args, {
    cwd,
    env: {
      ...BASE_ENV,
      GIT_CONFIG_GLOBAL: '/dev/null',
      GIT_CONFIG_SYSTEM: '/dev/null',
      GIT_AUTHOR_NAME: 'Test Author',
      GIT_AUTHOR_EMAIL: 'test@example.com',
      GIT_COMMITTER_NAME: 'Test Author',
      GIT_COMMITTER_EMAIL: 'test@example.com',
    },
    encoding: 'utf8',
    stdio: ['pipe', 'pipe', 'pipe'],
  }).trim();
}

function makeRepo({ attached = true } = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'open-pr-test-'));
  const work = path.join(root, 'work');
  fs.mkdirSync(work);
  git(work, ['init', '--initial-branch=main']);
  fs.mkdirSync(path.join(work, 'docs'));
  fs.mkdirSync(path.join(work, 'outside'));
  fs.writeFileSync(path.join(work, 'docs/edit.txt'), 'v1\n');
  fs.writeFileSync(path.join(work, 'docs/remove.txt'), 'bye\n');
  fs.writeFileSync(path.join(work, 'outside/tracked.txt'), 'keep\n');
  fs.writeFileSync(path.join(work, '.gitignore'), 'ignored/\n');
  git(work, ['add', '-A']);
  git(work, ['commit', '-m', 'c1']);
  const c1 = git(work, ['rev-parse', 'HEAD']);
  const c1Tree = git(work, ['rev-parse', 'HEAD^{tree}']);
  if (!attached) git(work, ['checkout', '--detach', 'HEAD']);
  return {
    root, work, c1, c1Tree,
    cleanup: () => fs.rmSync(root, { recursive: true, force: true }),
  };
}

function makeMockCore() {
  const outputs = {};
  const warnings = [];
  return {
    outputs,
    warnings,
    setOutput(k, v) { outputs[k] = v; },
    warning(msg) { warnings.push(msg); },
  };
}

function sha1Hex(seed) {
  return crypto.createHash('sha1').update(seed).digest('hex');
}

function makePr({
  number = 42,
  owner = 'example',
  repo = 'repo',
  base = 'main',
  branch = 'auto/sync',
  headSha = 'a'.repeat(40),
  headOwner = owner,
  headRepo = repo,
  state = 'open',
  title = 'chore: sync',
  body = 'Automated PR body',
  labels = [],
} = {}) {
  return {
    number,
    state,
    html_url: `https://github.com/${owner}/${repo}/pull/${number}`,
    title,
    body,
    head: { ref: branch, sha: headSha, repo: headOwner ? { full_name: `${headOwner}/${headRepo}` } : null },
    base: { ref: base, repo: { full_name: `${owner}/${repo}` } },
    labels: labels.map((name) => ({ name })),
  };
}

function makeMockGithub({
  refs = {},
  commits = {},
  pulls = [],
  createdNumber = 101,
  compareResult = { status: 'behind', ahead_by: 0 },
  failOn = {},
  prefixArrayOn = null,
} = {}) {
  const calls = [];
  const state = {
    refs: { ...refs },
    commits: { ...commits },
    blobs: {},
    trees: {},
  };
  let seq = 0;
  const record = (name, params) => {
    calls.push([name, params]);
    if (failOn[name]) {
      throw typeof failOn[name] === 'object' ? failOn[name] : new Error(`simulated ${name} failure`);
    }
  };
  return {
    calls,
    state,
    rest: {
      git: {
        async getRef(params) {
          record('git.getRef', params);
          if (prefixArrayOn && params.ref === prefixArrayOn) {
            return { data: [{ ref: `refs/${params.ref}/sub`, object: { sha: 'e'.repeat(40), type: 'commit' } }] };
          }
          const sha = state.refs[params.ref];
          if (!sha) throw Object.assign(new Error('Not Found'), { status: 404 });
          return { data: { ref: `refs/${params.ref}`, object: { sha, type: 'commit' } } };
        },
        async getCommit(params) {
          record('git.getCommit', params);
          const c = state.commits[params.commit_sha];
          if (!c) throw Object.assign(new Error('Not Found'), { status: 404 });
          return { data: c };
        },
        async createBlob(params) {
          record('git.createBlob', params);
          const buf = Buffer.from(params.content, params.encoding);
          const sha = sha1Hex(Buffer.concat([Buffer.from(`blob ${buf.length}\0`), buf]));
          state.blobs[sha] = buf;
          return { data: { sha } };
        },
        async createTree(params) {
          record('git.createTree', params);
          seq += 1;
          const sha = sha1Hex(`tree:${seq}:${params.base_tree}:${JSON.stringify(params.tree)}`);
          state.trees[sha] = params;
          return { data: { sha } };
        },
        async createCommit(params) {
          record('git.createCommit', params);
          seq += 1;
          const sha = sha1Hex(`commit:${seq}:${params.tree}:${params.parents.join(',')}`);
          state.commits[sha] = { sha, tree: { sha: params.tree }, parents: params.parents.map((p) => ({ sha: p })), message: params.message };
          return { data: { sha } };
        },
        async createRef(params) {
          record('git.createRef', params);
          const key = params.ref.replace(/^refs\//, '');
          state.refs[key] = params.sha;
          return { data: { ref: params.ref, object: { sha: params.sha, type: 'commit' } } };
        },
        async updateRef(params) {
          record('git.updateRef', params);
          state.refs[params.ref] = params.sha;
          return { data: { ref: `refs/${params.ref}`, object: { sha: params.sha, type: 'commit' } } };
        },
        async deleteRef(params) {
          record('git.deleteRef', params);
          delete state.refs[params.ref];
          return { data: {} };
        },
      },
      repos: {
        async compareCommitsWithBasehead(params) {
          record('repos.compareCommitsWithBasehead', params);
          return { data: compareResult };
        },
      },
      pulls: {
        async list(params) {
          record('pulls.list', params);
          return { data: pulls };
        },
        async create(params) {
          record('pulls.create', params);
          return { data: { number: createdNumber, html_url: `https://github.com/${params.owner}/${params.repo}/pull/${createdNumber}` } };
        },
        async update(params) {
          record('pulls.update', params);
          return { data: { number: params.pull_number } };
        },
      },
      issues: {
        async addLabels(params) {
          record('issues.addLabels', params);
          return { data: [] };
        },
        async createComment(params) {
          record('issues.createComment', params);
          return { data: { id: 1 } };
        },
      },
    },
  };
}

function baseInputs(overrides = {}) {
  return {
    ...BASE_ENV,
    OPEN_PR_BRANCH: 'auto/sync',
    OPEN_PR_BASE: 'main',
    OPEN_PR_COMMIT_MESSAGE: 'chore: automated update',
    OPEN_PR_TITLE: 'chore: sync',
    OPEN_PR_BODY: 'Automated PR body',
    ...overrides,
  };
}

const DEFAULT_CTX = { repo: { owner: 'example', repo: 'repo' } };

test('action.yml has zero template expressions in script, pins actions/github-script by SHA, and never passes token in env', () => {
  const yml = fs.readFileSync(path.join(__dirname, '../.github/actions/open-pr/action.yml'), 'utf8');
  assert.match(yml, /uses:\s+actions\/github-script@[0-9a-f]{40}\b/);
  const scriptSection = yml.split(/\n\s*script:\s*\|\n/)[1].split(/\n\s*env:\n/)[0];
  assert.doesNotMatch(scriptSection, /\$\{\{/);
  const envSection = yml.split(/\n\s*env:\n/)[1];
  assert.doesNotMatch(envSection, /inputs\.token/i);
});

test('fail-closed input validation rejects invalid inputs and bad context.repo with zero git or API mutations', async (t) => {
  const fx = makeRepo();
  t.after(fx.cleanup);

  const badCases = [
    ['empty branch', { OPEN_PR_BRANCH: '' }],
    ['branch equals base', { OPEN_PR_BRANCH: 'main', OPEN_PR_BASE: 'main' }],
    ['dash-leading branch', { OPEN_PR_BRANCH: '--force' }],
    ['refs/ branch', { OPEN_PR_BRANCH: 'refs/heads/foo' }],
    ['invalid git ref', { OPEN_PR_BRANCH: 'bad..branch' }],
    ['backslash ref', { OPEN_PR_BRANCH: 'auto/a\\tb' }],
    ['invalid delete-branch bool', { OPEN_PR_DELETE_BRANCH: '1' }],
    ['empty commit-message', { OPEN_PR_COMMIT_MESSAGE: '   \n ' }],
    ['multiline title', { OPEN_PR_TITLE: 'line1\nline2' }],
    ['whitespace-only add-paths', { OPEN_PR_ADD_PATHS: '   \n\t ' }],
    ['dash add-paths', { OPEN_PR_ADD_PATHS: '-flag' }],
    ['absolute add-paths', { OPEN_PR_ADD_PATHS: '/etc/passwd' }],
    ['traversal add-paths', { OPEN_PR_ADD_PATHS: '../escape' }],
    ['pathspec magic add-paths', { OPEN_PR_ADD_PATHS: ':(exclude)docs' }],
    ['ctrl char add-paths', { OPEN_PR_ADD_PATHS: 'docs/edit.txt\x07' }],
    ['dash label', { OPEN_PR_LABELS: '-bad' }],
    ['ctrl char label', { OPEN_PR_LABELS: 'ok\x07' }],
  ];

  for (const [label, overrides] of badCases) {
    const github = makeMockGithub();
    const core = makeMockCore();
    await assert.rejects(
      () => openPr({ github, context: DEFAULT_CTX, core, env: baseInputs(overrides), cwd: fx.work }),
      /open-pr:/,
      `expected rejection for ${label}`,
    );
    assert.equal(github.calls.length, 0);
    assert.deepEqual(core.outputs, {});
  }

  await assert.rejects(
    () => openPr({ github: makeMockGithub(), context: { repo: { owner: '../bad', repo: 'repo' } }, core: makeMockCore(), env: baseInputs(), cwd: fx.work }),
    /invalid context\.repo/,
  );
  assert.equal(git(fx.work, ['rev-parse', 'HEAD']), fx.c1);
});

test('create PR via Octokit handles modified, binary, executable, symlink, deletion, add-paths, and never mutates local HEAD/index', async (t) => {
  const fx = makeRepo({ attached: true });
  t.after(fx.cleanup);

  // Pre-stage an unrelated file in live .git/index and install hostile post-index-change hook + core.fsmonitor.
  fs.writeFileSync(path.join(fx.work, 'outside/tracked.txt'), 'pre-staged\n');
  git(fx.work, ['add', 'outside/tracked.txt']);
  const hookMarker = path.join(fx.root, 'hook-ran');
  const fsmonMarker = path.join(fx.root, 'fsmon-ran');
  const hooksDir = path.join(fx.root, 'hostile-hooks');
  fs.mkdirSync(hooksDir);
  fs.writeFileSync(path.join(hooksDir, 'post-index-change'), `#!/bin/sh\ntouch "${hookMarker}"\nexit 99\n`, { mode: 0o755 });
  const fsmon = path.join(fx.root, 'fsmon.sh');
  fs.writeFileSync(fsmon, `#!/bin/sh\ntouch "${fsmonMarker}"\nexit 99\n`, { mode: 0o755 });
  git(fx.work, ['config', 'core.hooksPath', hooksDir]);
  git(fx.work, ['config', 'core.fsmonitor', fsmon]);

  // Create diverse working-tree changes under docs/: modify, delete, executable, symlink, binary.
  fs.writeFileSync(path.join(fx.work, 'docs/edit.txt'), 'v2\n');
  fs.unlinkSync(path.join(fx.work, 'docs/remove.txt'));
  fs.writeFileSync(path.join(fx.work, 'docs/run.sh'), '#!/bin/sh\necho ok\n', { mode: 0o755 });
  fs.symlinkSync('edit.txt', path.join(fx.work, 'docs/link.txt'));
  const binBytes = Buffer.from([0x00, 0xff, 0x01, 0x89, 0x50, 0x4e, 0x47]);
  fs.writeFileSync(path.join(fx.work, 'docs/bin.dat'), binBytes);

  const github = makeMockGithub({
    refs: { 'heads/main': fx.c1 },
    commits: { [fx.c1]: { sha: fx.c1, tree: { sha: fx.c1Tree }, parents: [] } },
    createdNumber: 77,
    prefixArrayOn: 'heads/auto/sync',
  });
  const core = makeMockCore();

  await openPr({
    github,
    context: DEFAULT_CTX,
    core,
    env: baseInputs({
      OPEN_PR_ADD_PATHS: 'docs\nmissing-dir/\n',
      OPEN_PR_LABELS: 'automated\nsync\nautomated\n',
    }),
    cwd: fx.work,
  });

  assert.deepEqual(core.outputs, {
    'pull-request-number': '77',
    'pull-request-url': 'https://github.com/example/repo/pull/77',
    'pull-request-operation': 'created',
    branch: 'auto/sync',
  });
  assert.equal(core.warnings.length, 1);
  assert.match(core.warnings[0], /missing-dir/);
  assert.equal(fs.existsSync(hookMarker), false);
  assert.equal(fs.existsSync(fsmonMarker), false);
  assert.equal(git(fx.work, ['symbolic-ref', '--short', 'HEAD']), 'main');
  assert.equal(git(fx.work, ['rev-parse', 'refs/heads/main']), fx.c1);
  assert.equal(git(fx.work, ['diff', '--cached', '--name-only']), 'outside/tracked.txt');

  // Verify Octokit tree payload: deletions ordered first, exact modes, binary roundtrip, symlink target (not target file contents).
  const createTreeCall = github.calls.find(([c]) => c === 'git.createTree')[1];
  assert.equal(createTreeCall.base_tree, fx.c1Tree);
  assert.equal(createTreeCall.tree[0].path, 'docs/remove.txt');
  assert.equal(createTreeCall.tree[0].sha, null);
  const byPath = Object.fromEntries(createTreeCall.tree.map((e) => [e.path, e]));
  assert.deepEqual(Object.keys(byPath).sort(), ['docs/bin.dat', 'docs/edit.txt', 'docs/link.txt', 'docs/remove.txt', 'docs/run.sh']);
  assert.equal(byPath['docs/remove.txt'].sha, null);
  assert.equal(byPath['docs/remove.txt'].mode, '100644');
  assert.equal(byPath['docs/run.sh'].mode, '100755');
  assert.equal(byPath['docs/link.txt'].mode, '120000');
  assert.equal(github.state.blobs[byPath['docs/link.txt'].sha].toString('utf8'), 'edit.txt');
  assert.deepEqual(github.state.blobs[byPath['docs/bin.dat'].sha], binBytes);

  // Verify git.createCommit omitted author & committer (so GitHub signs/verifies commit automatically) and created refs/heads/auto/sync.
  const createCommitCall = github.calls.find(([c]) => c === 'git.createCommit')[1];
  assert.equal(createCommitCall.author, undefined);
  assert.equal(createCommitCall.committer, undefined);
  assert.deepEqual(createCommitCall.parents, [fx.c1]);
  assert.equal(github.calls.find(([c]) => c === 'git.createRef')[1].ref, 'refs/heads/auto/sync');
  assert.deepEqual(github.calls.find(([c]) => c === 'issues.addLabels')[1].labels, ['automated', 'sync']);

  // Verify local git env never carries tokens and enforces hooks/fsmonitor/protocol overrides.
  const gitEnv = buildLocalGitEnv({ ...BASE_ENV, GITHUB_TOKEN: 'secret', GH_TOKEN: 'secret' });
  assert.equal(gitEnv.GITHUB_TOKEN, undefined);
  assert.equal(gitEnv.GH_TOKEN, undefined);
  assert.equal(gitEnv.GIT_CONFIG_KEY_0, 'core.hooksPath');
  assert.equal(gitEnv.GIT_CONFIG_VALUE_0, '/dev/null');
  assert.equal(gitEnv.GIT_CONFIG_KEY_1, 'core.fsmonitor');
  assert.equal(gitEnv.GIT_CONFIG_VALUE_1, 'false');
  assert.equal(gitEnv.GIT_CONFIG_KEY_2, 'protocol.allow');
  assert.equal(gitEnv.GIT_CONFIG_VALUE_2, 'never');
});

test('idempotent update skips blob/commit/ref writes when parent+tree match, normalizes CRLF body, and updates when parent or tree differs', async (t) => {
  const fx = makeRepo({ attached: true });
  t.after(fx.cleanup);
  fs.writeFileSync(path.join(fx.work, 'docs/edit.txt'), 'v2\n');

  // Compute expected tree SHA from isolated index.
  const idx = path.join(fx.root, 'calc.idx');
  execFileSync('git', ['read-tree', fx.c1], { cwd: fx.work, env: { ...BASE_ENV, GIT_INDEX_FILE: idx } });
  execFileSync('git', ['add', '-A', '--', 'docs'], { cwd: fx.work, env: { ...BASE_ENV, GIT_INDEX_FILE: idx } });
  const expectedTree = execFileSync('git', ['write-tree'], { cwd: fx.work, env: { ...BASE_ENV, GIT_INDEX_FILE: idx }, encoding: 'utf8' }).trim();
  const remoteCommitSha = 'b'.repeat(40);

  // 1) Matching parent + tree + CRLF-normalized body + existing case-insensitive label -> ZERO writes, operation=none.
  const openPrObj = makePr({
    number: 55,
    headSha: remoteCommitSha,
    title: 'chore: sync',
    body: 'Line 1\r\nLine 2',
    labels: ['Automated'],
  });
  const ghNoop = makeMockGithub({
    refs: { 'heads/main': fx.c1, 'heads/auto/sync': remoteCommitSha },
    commits: {
      [fx.c1]: { sha: fx.c1, tree: { sha: fx.c1Tree }, parents: [] },
      [remoteCommitSha]: { sha: remoteCommitSha, tree: { sha: expectedTree }, parents: [{ sha: fx.c1 }] },
    },
    pulls: [makePr({ number: 999, headOwner: 'attacker', headRepo: 'repo' }), openPrObj],
  });
  const coreNoop = makeMockCore();
  await openPr({
    github: ghNoop,
    context: DEFAULT_CTX,
    core: coreNoop,
    env: baseInputs({ OPEN_PR_ADD_PATHS: 'docs', OPEN_PR_BODY: 'Line 1\nLine 2', OPEN_PR_LABELS: 'automated' }),
    cwd: fx.work,
  });
  assert.equal(coreNoop.outputs['pull-request-operation'], 'none');
  assert.equal(ghNoop.calls.some(([c]) => c === 'git.createBlob' || c === 'git.updateRef' || c === 'pulls.update' || c === 'issues.addLabels'), false);

  // 2) Different remote parent (e.g. base moved or multi-commit branch) -> updates ref + metadata + missing labels only.
  const ghUpdate = makeMockGithub({
    refs: { 'heads/main': fx.c1, 'heads/auto/sync': remoteCommitSha },
    commits: {
      [fx.c1]: { sha: fx.c1, tree: { sha: fx.c1Tree }, parents: [] },
      [remoteCommitSha]: { sha: remoteCommitSha, tree: { sha: expectedTree }, parents: [{ sha: 'c'.repeat(40) }] },
    },
    pulls: [openPrObj],
  });
  const coreUpdate = makeMockCore();
  await openPr({
    github: ghUpdate,
    context: DEFAULT_CTX,
    core: coreUpdate,
    env: baseInputs({ OPEN_PR_ADD_PATHS: 'docs', OPEN_PR_TITLE: 'chore: sync v2', OPEN_PR_BODY: 'Line 1\nLine 2', OPEN_PR_LABELS: 'automated\nnew-lbl' }),
    cwd: fx.work,
  });
  assert.equal(coreUpdate.outputs['pull-request-operation'], 'updated');
  assert.equal(ghUpdate.calls.find(([c]) => c === 'git.updateRef')[1].ref, 'heads/auto/sync');
  assert.equal(ghUpdate.calls.find(([c]) => c === 'git.updateRef')[1].force, true);
  assert.deepEqual(ghUpdate.calls.find(([c]) => c === 'issues.addLabels')[1].labels, ['new-lbl']);
});

test('HEAD ancestry guard rejects branch != base and detached non-ancestor commits, while accepting behind-base', async (t) => {
  const fx = makeRepo({ attached: true });
  t.after(fx.cleanup);
  fs.writeFileSync(path.join(fx.work, 'docs/edit.txt'), 'v2\n');

  // 1) Attached checkout on branch != base fails closed before API calls.
  const ghWrongBranch = makeMockGithub();
  await assert.rejects(
    () => openPr({ github: ghWrongBranch, context: DEFAULT_CTX, core: makeMockCore(), env: baseInputs({ OPEN_PR_BASE: 'release' }), cwd: fx.work }),
    /does not match base 'release'/,
  );
  assert.equal(ghWrongBranch.calls.length, 0);

  // 2) Detached HEAD behind remote base -> ALLOWED.
  git(fx.work, ['checkout', '--detach', 'HEAD']);
  const newerMain = 'd'.repeat(40);
  const ghBehind = makeMockGithub({
    refs: { 'heads/main': newerMain },
    commits: { [fx.c1]: { sha: fx.c1, tree: { sha: fx.c1Tree }, parents: [] } },
    compareResult: { status: 'behind', ahead_by: 0 },
    createdNumber: 81,
  });
  const coreBehind = makeMockCore();
  await openPr({ github: ghBehind, context: DEFAULT_CTX, core: coreBehind, env: baseInputs({ OPEN_PR_ADD_PATHS: 'docs' }), cwd: fx.work });
  assert.equal(coreBehind.outputs['pull-request-operation'], 'created');
  assert.equal(ghBehind.calls.find(([c]) => c === 'repos.compareCommitsWithBasehead')[1].basehead, `${newerMain}...${fx.c1}`);

  // 3) Detached feature commit (ahead/diverged/404) -> FAILS CLOSED with zero writes.
  for (const cfg of [
    { compareResult: { status: 'ahead', ahead_by: 1 } },
    { compareResult: { status: 'diverged', ahead_by: 2 } },
    { failOn: { 'repos.compareCommitsWithBasehead': Object.assign(new Error('Not Found'), { status: 404 }) } },
  ]) {
    const ghBad = makeMockGithub({ refs: { 'heads/main': newerMain }, ...cfg });
    await assert.rejects(
      () => openPr({ github: ghBad, context: DEFAULT_CTX, core: makeMockCore(), env: baseInputs({ OPEN_PR_ADD_PATHS: 'docs' }), cwd: fx.work }),
      /not an ancestor of main/,
    );
    assert.equal(ghBad.calls.some(([c]) => c === 'git.createBlob' || c === 'git.createRef'), false);
  }
});

test('delete-branch guards on HEAD == remote base, verifies head.sha, deletes remote ref first, closes PR, and preserves local branch', async (t) => {
  const fx = makeRepo({ attached: true });
  t.after(fx.cleanup);
  const prHead = 'a'.repeat(40);
  git(fx.work, ['branch', 'auto/sync', 'HEAD']);

  // 1) Remote branch moved past openPr.head.sha -> fails closed before deleteRef or pulls.update.
  const ghMoved = makeMockGithub({
    refs: { 'heads/main': fx.c1, 'heads/auto/sync': 'f'.repeat(40) },
    pulls: [makePr({ number: 42, headSha: prHead })],
  });
  await assert.rejects(
    () => openPr({ github: ghMoved, context: DEFAULT_CTX, core: makeMockCore(), env: baseInputs({ OPEN_PR_DELETE_BRANCH: 'true' }), cwd: fx.work }),
    /moved since PR #42 lookup/,
  );
  assert.equal(ghMoved.calls.some(([c]) => c === 'git.deleteRef' || c === 'pulls.update'), false);

  // 2) HEAD behind remote base -> skips with warning, operation=none.
  const ghBehind = makeMockGithub({
    refs: { 'heads/main': 'd'.repeat(40), 'heads/auto/sync': prHead },
    pulls: [makePr({ number: 42, headSha: prHead })],
  });
  const coreBehind = makeMockCore();
  await openPr({ github: ghBehind, context: DEFAULT_CTX, core: coreBehind, env: baseInputs({ OPEN_PR_DELETE_BRANCH: 'true' }), cwd: fx.work });
  assert.equal(coreBehind.outputs['pull-request-operation'], 'none');
  assert.equal(coreBehind.warnings.length, 1);
  assert.equal(ghBehind.calls.some(([c]) => c === 'git.deleteRef' || c === 'pulls.update'), false);

  // 3) HEAD == remote base & head.sha matches -> deleteRef FIRST, pulls.update closed, comment, local branch untouched.
  const ghClose = makeMockGithub({
    refs: { 'heads/main': fx.c1, 'heads/auto/sync': prHead },
    pulls: [makePr({ number: 42, headSha: prHead })],
  });
  const coreClose = makeMockCore();
  await openPr({ github: ghClose, context: DEFAULT_CTX, core: coreClose, env: baseInputs({ OPEN_PR_DELETE_BRANCH: 'true' }), cwd: fx.work });
  assert.equal(coreClose.outputs['pull-request-operation'], 'closed');
  assert.deepEqual(
    ghClose.calls.map(([c]) => c),
    ['pulls.list', 'git.getRef', 'git.getRef', 'git.deleteRef', 'pulls.update', 'issues.createComment'],
  );
  assert.equal(git(fx.work, ['rev-parse', 'refs/heads/auto/sync']), fx.c1);

  // 4) Remote branch already absent -> still closes PR + posts comment.
  const ghAbsent = makeMockGithub({
    refs: { 'heads/main': fx.c1 },
    pulls: [makePr({ number: 43, headSha: prHead })],
  });
  const coreAbsent = makeMockCore();
  await openPr({ github: ghAbsent, context: DEFAULT_CTX, core: coreAbsent, env: baseInputs({ OPEN_PR_DELETE_BRANCH: 'true' }), cwd: fx.work });
  assert.equal(coreAbsent.outputs['pull-request-operation'], 'closed');
  assert.equal(ghAbsent.calls.some(([c]) => c === 'git.deleteRef'), false);
});

test('explicitly gitignored add-paths and submodule gitlinks fail loudly', async (t) => {
  const fx = makeRepo({ attached: true });
  t.after(fx.cleanup);
  fs.mkdirSync(path.join(fx.work, 'ignored'));
  fs.writeFileSync(path.join(fx.work, 'ignored/x.txt'), 'secret\n');
  await assert.rejects(
    () => openPr({ github: makeMockGithub(), context: DEFAULT_CTX, core: makeMockCore(), env: baseInputs({ OPEN_PR_ADD_PATHS: 'ignored/x.txt' }), cwd: fx.work }),
    /git add failed/,
  );
  assert.throws(
    () => parseRawDiff(`:000000 160000 ${'0'.repeat(40)} ${'a'.repeat(40)} A\0submod\0`),
    /submodules\/gitlinks are not supported/,
  );

  // Verify typechange (T: tracked regular file replaced with symlink) uploads symlink mode + target string.
  fs.unlinkSync(path.join(fx.work, 'docs/edit.txt'));
  fs.symlinkSync('remove.txt', path.join(fx.work, 'docs/edit.txt'));
  const ghType = makeMockGithub({
    refs: { 'heads/main': fx.c1 },
    commits: { [fx.c1]: { sha: fx.c1, tree: { sha: fx.c1Tree }, parents: [] } },
    createdNumber: 90,
  });
  await openPr({
    github: ghType,
    context: DEFAULT_CTX,
    core: makeMockCore(),
    env: baseInputs({ OPEN_PR_ADD_PATHS: 'docs/edit.txt' }),
    cwd: fx.work,
  });
  const typeEntry = ghType.calls.find(([c]) => c === 'git.createTree')[1].tree[0];
  assert.equal(typeEntry.path, 'docs/edit.txt');
  assert.equal(typeEntry.mode, '120000');
  assert.equal(ghType.state.blobs[typeEntry.sha].toString('utf8'), 'remove.txt');

  // Verify gitExec with encoding='buffer' surfaces err.message when stderr is an empty Buffer (e.g. ENOBUFS).
  assert.throws(
    () => gitExec(['cat-file', 'blob', git(fx.work, ['rev-parse', 'HEAD:docs/remove.txt'])], {
      cwd: fx.work, env: BASE_ENV, encoding: 'buffer', maxBuffer: 1,
    }),
    /git cat-file failed: .*ENOBUFS/,
  );
});

test('covers existing remote branch without open PR, deleted tracked add-paths entry, and default empty add-paths', async (t) => {
  const fx = makeRepo({ attached: true });
  t.after(fx.cleanup);

  // 1) Deleted tracked file passed explicitly in add-paths (absent on disk, present in HEAD via ls-files --cached).
  fs.unlinkSync(path.join(fx.work, 'docs/remove.txt'));
  const ghDel = makeMockGithub({
    refs: { 'heads/main': fx.c1, 'heads/auto/sync': 'e'.repeat(40) },
    commits: { [fx.c1]: { sha: fx.c1, tree: { sha: fx.c1Tree }, parents: [] } },
    pulls: [],
    createdNumber: 66,
  });
  const coreDel = makeMockCore();
  await openPr({
    github: ghDel,
    context: DEFAULT_CTX,
    core: coreDel,
    env: baseInputs({ OPEN_PR_ADD_PATHS: 'docs/remove.txt' }),
    cwd: fx.work,
  });
  assert.equal(coreDel.outputs['pull-request-operation'], 'created');
  assert.equal(coreDel.warnings.length, 0);
  // Existing remote branch with NO open PR -> force updateRef + pulls.create (not createRef).
  assert.equal(ghDel.calls.some(([c]) => c === 'git.createRef'), false);
  assert.equal(ghDel.calls.find(([c]) => c === 'git.updateRef')[1].force, true);
  assert.equal(ghDel.calls.some(([c]) => c === 'pulls.create'), true);
  assert.deepEqual(ghDel.calls.find(([c]) => c === 'git.createTree')[1].tree, [
    { path: 'docs/remove.txt', mode: '100644', type: 'blob', sha: null },
  ]);

  // 2) Default empty add-paths stages all working-tree changes across directories.
  fs.writeFileSync(path.join(fx.work, 'outside/tracked.txt'), 'changed-all\n');
  const ghAll = makeMockGithub({
    refs: { 'heads/main': fx.c1 },
    commits: { [fx.c1]: { sha: fx.c1, tree: { sha: fx.c1Tree }, parents: [] } },
    createdNumber: 67,
  });
  const coreAll = makeMockCore();
  await openPr({
    github: ghAll,
    context: DEFAULT_CTX,
    core: coreAll,
    env: baseInputs({ OPEN_PR_ADD_PATHS: '' }),
    cwd: fx.work,
  });
  assert.equal(coreAll.outputs['pull-request-operation'], 'created');
  assert.deepEqual(
    ghAll.calls.find(([c]) => c === 'git.createTree')[1].tree.map((e) => e.path).sort(),
    ['docs/remove.txt', 'outside/tracked.txt'],
  );
});

test('default env === process.env scrubs SECRET_ENV_KEYS from process.env', async (t) => {
  const fx = makeRepo({ attached: true });
  t.after(fx.cleanup);
  const managed = [
    'INPUT_GITHUB-TOKEN', 'GITHUB_TOKEN', 'GH_TOKEN', 'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN',
    'OPEN_PR_BRANCH', 'OPEN_PR_BASE', 'OPEN_PR_COMMIT_MESSAGE', 'OPEN_PR_TITLE', 'OPEN_PR_BODY',
    'OPEN_PR_ADD_PATHS', 'OPEN_PR_LABELS', 'OPEN_PR_DELETE_BRANCH',
  ];
  const saved = Object.fromEntries(managed.map((k) => [k, process.env[k]]));
  t.after(() => {
    for (const k of managed) {
      if (saved[k] === undefined) delete process.env[k];
      else process.env[k] = saved[k];
    }
  });
  process.env['INPUT_GITHUB-TOKEN'] = 'secret1';
  process.env.GITHUB_TOKEN = 'secret2';
  process.env.GH_TOKEN = 'secret3';
  process.env.GH_ENTERPRISE_TOKEN = 'secret4';
  process.env.GITHUB_ENTERPRISE_TOKEN = 'secret5';
  process.env.OPEN_PR_BRANCH = 'auto/sync';
  process.env.OPEN_PR_BASE = 'main';
  process.env.OPEN_PR_COMMIT_MESSAGE = 'm';
  process.env.OPEN_PR_TITLE = 't';
  process.env.OPEN_PR_BODY = 'b';
  delete process.env.OPEN_PR_ADD_PATHS;
  delete process.env.OPEN_PR_LABELS;
  delete process.env.OPEN_PR_DELETE_BRANCH;

  const core = makeMockCore();
  await openPr({ github: makeMockGithub(), context: DEFAULT_CTX, core, cwd: fx.work });
  assert.equal(core.outputs['pull-request-operation'], 'none');
  for (const k of ['INPUT_GITHUB-TOKEN', 'GITHUB_TOKEN', 'GH_TOKEN', 'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN']) {
    assert.equal(process.env[k], undefined);
  }
});

test('Octokit API failures propagate cleanly without silently succeeding', async (t) => {
  const fx = makeRepo({ attached: true });
  t.after(fx.cleanup);
  fs.writeFileSync(path.join(fx.work, 'docs/edit.txt'), 'v2\n');
  const baseState = {
    refs: { 'heads/main': fx.c1 },
    commits: { [fx.c1]: { sha: fx.c1, tree: { sha: fx.c1Tree }, parents: [] } },
  };
  for (const method of ['pulls.list', 'git.createBlob', 'git.createTree', 'git.createCommit', 'git.createRef', 'pulls.create', 'issues.addLabels']) {
    const core = makeMockCore();
    await assert.rejects(
      () => openPr({
        github: makeMockGithub({ ...baseState, failOn: { [method]: true } }),
        context: DEFAULT_CTX,
        core,
        env: baseInputs({ OPEN_PR_LABELS: 'automated' }),
        cwd: fx.work,
      }),
      new RegExp(`simulated ${method.replace('.', '\\.')} failure`),
    );
    assert.deepEqual(core.outputs, {});
  }
});
