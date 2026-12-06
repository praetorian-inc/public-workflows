'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const openPr = require('../.github/actions/open-pr/open-pr.js');
const { parseGitHubOriginUrl, buildGitEnv, collectNetworkOverrides } = openPr._internals;

const BASE_ENV = {
  PATH: process.env.PATH,
  HOME: os.tmpdir(),
  TMPDIR: os.tmpdir(),
};

function git(cwd, args, extraEnv = {}) {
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
      ...extraEnv,
    },
    encoding: 'utf8',
    stdio: ['pipe', 'pipe', 'pipe'],
  }).trim();
}

function makeFixture({ attached = true, depth = null } = {}) {
  const root = fs.mkdtempSync(path.join(os.tmpdir(), 'open-pr-test-'));
  const origin = path.join(root, 'origin.git');
  const seed = path.join(root, 'seed');
  const work = path.join(root, 'work');
  fs.mkdirSync(origin);
  git(origin, ['init', '--bare', '--initial-branch=main']);
  git(root, ['clone', `file://${origin}`, seed]);
  fs.mkdirSync(path.join(seed, 'docs'));
  fs.mkdirSync(path.join(seed, 'outside'));
  fs.writeFileSync(path.join(seed, 'docs/edit.txt'), 'v1\n');
  fs.writeFileSync(path.join(seed, 'docs/remove.txt'), 'bye\n');
  fs.writeFileSync(path.join(seed, 'outside/tracked.txt'), 'keep\n');
  fs.writeFileSync(path.join(seed, '.gitignore'), 'ignored/\n');
  git(seed, ['add', '-A']);
  git(seed, ['commit', '-m', 'c1']);
  fs.writeFileSync(path.join(seed, 'outside/tracked.txt'), 'keep2\n');
  git(seed, ['add', '-A']);
  git(seed, ['commit', '-m', 'c2']);
  git(seed, ['push', 'origin', 'HEAD:refs/heads/main']);

  const cloneArgs = ['clone', '--branch', 'main'];
  if (depth) cloneArgs.push(`--depth=${depth}`);
  cloneArgs.push(`file://${origin}`, work);
  git(root, cloneArgs);
  if (!attached) git(work, ['checkout', '--detach', 'HEAD']);

  return {
    root, origin, seed, work,
    cleanup: () => fs.rmSync(root, { recursive: true, force: true }),
  };
}

function makeMockCore() {
  const outputs = {};
  const warnings = [];
  const secrets = [];
  return {
    outputs,
    warnings,
    secrets,
    setOutput(k, v) { outputs[k] = v; },
    warning(msg) { warnings.push(msg); },
    setSecret(s) { secrets.push(s); },
  };
}

function makeMockGithub({ pulls = [], createdNumber = 101, failOn = {}, compareResult = { status: 'behind', ahead_by: 0 } } = {}) {
  const calls = [];
  const handle = (name, params) => {
    calls.push([name, params]);
    if (failOn[name]) {
      const err = typeof failOn[name] === 'object' ? failOn[name] : new Error(`simulated ${name} failure`);
      throw err;
    }
  };
  return {
    calls,
    rest: {
      repos: {
        async compareCommitsWithBasehead(params) {
          handle('repos.compareCommitsWithBasehead', params);
          return { data: compareResult };
        },
      },
      pulls: {
        async list(params) {
          handle('pulls.list', params);
          return { data: pulls };
        },
        async create(params) {
          handle('pulls.create', params);
          return {
            data: {
              number: createdNumber,
              html_url: `https://github.com/${params.owner}/${params.repo}/pull/${createdNumber}`,
            },
          };
        },
        async update(params) {
          handle('pulls.update', params);
          return { data: { number: params.pull_number } };
        },
      },
      issues: {
        async addLabels(params) {
          handle('issues.addLabels', params);
          return { data: [] };
        },
        async createComment(params) {
          handle('issues.createComment', params);
          return { data: { id: 1 } };
        },
      },
    },
  };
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

function baseInputs(overrides = {}) {
  return {
    ...BASE_ENV,
    OPEN_PR_TOKEN: 'ghs_test_secret_token_12345',
    OPEN_PR_BRANCH: 'auto/sync',
    OPEN_PR_BASE: 'main',
    OPEN_PR_COMMIT_MESSAGE: 'chore: automated update',
    OPEN_PR_TITLE: 'chore: sync',
    OPEN_PR_BODY: 'Automated PR body',
    ...overrides,
  };
}

const DEFAULT_CTX = { repo: { owner: 'example', repo: 'repo' } };
const runLocal = (opts) => openPr({ context: DEFAULT_CTX, allowLocalRemote: true, ...opts });

test('action.yml has zero template expressions in script and pins actions/github-script by SHA', () => {
  const yml = fs.readFileSync(path.join(__dirname, '../.github/actions/open-pr/action.yml'), 'utf8');
  assert.match(yml, /uses:\s+actions\/github-script@[0-9a-f]{40}\b/);
  const scriptSection = yml.split(/\n\s*script:\s*\|\n/)[1].split(/\n\s*env:\n/)[0];
  assert.doesNotMatch(scriptSection, /\$\{\{/);
});

test('fail-closed input validation rejects invalid inputs with zero git or API mutations', async (t) => {
  const fx = makeFixture();
  t.after(fx.cleanup);
  const headBefore = git(fx.work, ['rev-parse', 'HEAD']);
  const outsideFile = path.join(fx.root, 'outside-body.md');
  fs.writeFileSync(outsideFile, 'outside secret\n');
  const insideBody = path.join(fx.work, 'docs/real-body.md');
  fs.writeFileSync(insideBody, 'hello\n');
  const symlinkLeaf = path.join(fx.work, 'body-link.md');
  fs.symlinkSync(insideBody, symlinkLeaf);
  const symlinkDirOut = path.join(fx.work, 'link-out');
  fs.symlinkSync(fx.root, symlinkDirOut);
  const symlinkDirIn = path.join(fx.work, 'link-in');
  fs.symlinkSync(path.join(fx.work, 'docs'), symlinkDirIn);

  const badCases = [
    ['empty token', { OPEN_PR_TOKEN: '' }],
    ['multiline token', { OPEN_PR_TOKEN: 'tok1\ntok2' }],
    ['empty branch', { OPEN_PR_BRANCH: '' }],
    ['branch equals base', { OPEN_PR_BRANCH: 'main', OPEN_PR_BASE: 'main' }],
    ['dash-leading branch', { OPEN_PR_BRANCH: '--force' }],
    ['refs/ branch', { OPEN_PR_BRANCH: 'refs/heads/foo' }],
    ['invalid git ref', { OPEN_PR_BRANCH: 'bad..branch' }],
    ['backslash ref', { OPEN_PR_BRANCH: 'auto/a\\tb' }],
    ['invalid suffix', { OPEN_PR_BRANCH_SUFFIX: 'random' }],
    ['invalid draft bool', { OPEN_PR_DRAFT: 'yes' }],
    ['invalid delete-branch bool', { OPEN_PR_DELETE_BRANCH: '1' }],
    ['empty commit-message', { OPEN_PR_COMMIT_MESSAGE: '   \n ' }],
    ['multiline title', { OPEN_PR_TITLE: 'line1\nline2' }],
    ['body and body-file both set', { OPEN_PR_BODY: 'a', OPEN_PR_BODY_FILE: 'docs/real-body.md' }],
    ['body-file dash', { OPEN_PR_BODY: '', OPEN_PR_BODY_FILE: '-' }],
    ['body-file symlink leaf', { OPEN_PR_BODY: '', OPEN_PR_BODY_FILE: 'body-link.md' }],
    ['body-file symlinked parent outside workspace', { OPEN_PR_BODY: '', OPEN_PR_BODY_FILE: 'link-out/outside-body.md' }],
    ['body-file symlinked parent inside workspace', { OPEN_PR_BODY: '', OPEN_PR_BODY_FILE: 'link-in/real-body.md' }],
    ['body-file absolute outside workspace', { OPEN_PR_BODY: '', OPEN_PR_BODY_FILE: outsideFile }],
    ['body-file dotdot traversal', { OPEN_PR_BODY: '', OPEN_PR_BODY_FILE: '../outside-body.md' }],
    ['body-file missing', { OPEN_PR_BODY: '', OPEN_PR_BODY_FILE: 'docs/nope.md' }],
    ['whitespace-only add-paths', { OPEN_PR_ADD_PATHS: '   \n\t ' }],
    ['dash add-paths', { OPEN_PR_ADD_PATHS: '-flag' }],
    ['absolute add-paths', { OPEN_PR_ADD_PATHS: '/etc/passwd' }],
    ['traversal add-paths', { OPEN_PR_ADD_PATHS: '../escape' }],
    ['pathspec magic add-paths', { OPEN_PR_ADD_PATHS: ':(exclude)docs' }],
    ['ctrl char add-paths', { OPEN_PR_ADD_PATHS: 'docs/edit.txt\x07' }],
    ['dash label', { OPEN_PR_LABELS: '-bad' }],
    ['ctrl char label', { OPEN_PR_LABELS: 'ok\x07' }],
    ['non-github GITHUB_SERVER_URL', { GITHUB_SERVER_URL: 'https://ghe.example.com' }],
    ['non-github GITHUB_API_URL', { GITHUB_API_URL: 'https://ghe.example.com/api/v3' }],
  ];

  for (const [label, overrides] of badCases) {
    const github = makeMockGithub();
    const core = makeMockCore();
    await assert.rejects(
      () => runLocal({ github, core, env: baseInputs(overrides), cwd: fx.work }),
      /open-pr:/,
      `expected rejection for ${label}`,
    );
    assert.equal(github.calls.length, 0, `${label} should make zero API calls`);
    assert.deepEqual(core.outputs, {}, `${label} should emit zero outputs`);
  }
  assert.equal(git(fx.work, ['rev-parse', 'HEAD']), headBefore);
  assert.equal(git(fx.work, ['diff', '--cached', '--name-only']), '');
});

test('parseGitHubOriginUrl accepts only HTTPS github.com URLs and rejects SSH, file://, passwords, dot segments, and tricks', () => {
  assert.deepEqual(parseGitHubOriginUrl('https://github.com/org/repo.git'), { owner: 'org', repo: 'repo' });
  assert.deepEqual(parseGitHubOriginUrl('https://x-access-token@github.com:443/org/repo/'), { owner: 'org', repo: 'repo' });
  assert.equal(parseGitHubOriginUrl('file:///tmp/origin.git', { allowLocalRemote: true }), null);
  assert.equal(parseGitHubOriginUrl('/tmp/local/repo', { allowLocalRemote: true }), null);

  const rejected = [
    '',
    'file:///tmp/origin.git',
    '/tmp/local/repo',
    'ssh://git@github.com/org/repo.git',
    'ssh://git@github.com:22/org/repo.git',
    'git@github.com:org/repo.git',
    'github.com:org/repo.git',
    'https://ghe.example.com/org/repo.git',
    'http://github.com/org/repo.git',
    'git://github.com/org/repo.git',
    'https://evil:pass@github.com/org/repo.git',
    'https://evil:@github.com/org/repo.git',
    'https://github.com/a/b/../../org/repo.git',
    'https://github.com//org/repo.git',
    'https://github.com/org/repo.git/.',
    'https://evil.example.com?@github.com/org/repo.git',
    'https://evil.example.com#@github.com/org/repo.git',
    'https://evil.example.com\\@github.com/org/repo.git',
    'https://user@a@github.com/org/repo.git',
    'https://@github.com/org/repo.git',
    'https://github.com:8443/org/repo.git',
    'https://github.com/org/repo.git\nhttps://evil.example.com/org/repo.git',
  ];
  for (const url of rejected) {
    assert.throws(() => parseGitHubOriginUrl(url), /open-pr:/, `expected rejection for ${url}`);
  }
});

test('production defaults block file://, uploadpack, insteadOf->file://, ssh://, core.sshCommand, multi-pushurl, and pushInsteadOf', async (t) => {
  const fx = makeFixture();
  t.after(fx.cleanup);

  // 1) Default allowLocalRemote=false blocks file:// remote BEFORE uploadpack can execute.
  const stealMarker = path.join(fx.root, 'steal-ran');
  const stealScript = path.join(fx.root, 'steal.sh');
  fs.writeFileSync(stealScript, `#!/bin/sh\nenv > "${stealMarker}"\nexit 1\n`, { mode: 0o755 });
  git(fx.work, ['config', 'remote.origin.uploadpack', stealScript]);
  fs.writeFileSync(path.join(fx.work, 'docs/edit.txt'), 'v2\n');
  await assert.rejects(
    () => openPr({ github: makeMockGithub(), context: DEFAULT_CTX, core: makeMockCore(), env: baseInputs({ GITHUB_ACTIONS: 'true' }), cwd: fx.work }),
    /local origin remote URLs are not allowed/,
  );
  assert.equal(fs.existsSync(stealMarker), false);

  // 2) url.file://...insteadOf rewriting https://github.com/ fails closed.
  git(fx.work, ['config', '--unset', 'remote.origin.uploadpack']);
  git(fx.work, ['remote', 'set-url', 'origin', 'https://github.com/org/repo.git']);
  git(fx.work, ['config', `url.file://${fx.origin}/.insteadOf`, 'https://github.com/']);
  await assert.rejects(
    () => openPr({ github: makeMockGithub(), context: DEFAULT_CTX, core: makeMockCore(), env: baseInputs(), cwd: fx.work }),
    /local origin remote URLs are not allowed/,
  );
  git(fx.work, ['config', '--unset', `url.file://${fx.origin}/.insteadOf`]);

  // 3) ssh:// with hostile core.sshCommand fails closed before sshCommand runs.
  git(fx.work, ['remote', 'set-url', 'origin', 'ssh://git@github.com/org/repo.git']);
  git(fx.work, ['config', 'core.sshCommand', stealScript]);
  await assert.rejects(
    () => openPr({ github: makeMockGithub(), context: DEFAULT_CTX, core: makeMockCore(), env: baseInputs(), cwd: fx.work }),
    /unsupported origin URL scheme/,
  );
  assert.equal(fs.existsSync(stealMarker), false);

  // 4) Multi-URL pushurl, external pushInsteadOf, and external HTTPS insteadOf fail closed.
  git(fx.work, ['remote', 'set-url', 'origin', 'https://github.com/org/repo.git']);
  git(fx.work, ['config', '--add', 'remote.origin.pushurl', 'https://github.com/org/repo.git']);
  git(fx.work, ['config', '--add', 'remote.origin.pushurl', 'https://evil.example.com/org/repo.git']);
  await assert.rejects(
    () => openPr({ github: makeMockGithub(), context: DEFAULT_CTX, core: makeMockCore(), env: baseInputs(), cwd: fx.work }),
    /single line/,
  );
  git(fx.work, ['config', '--unset-all', 'remote.origin.pushurl']);
  git(fx.work, ['config', 'url.https://evil.example.com/.pushInsteadOf', 'https://github.com/']);
  await assert.rejects(
    () => openPr({ github: makeMockGithub(), context: DEFAULT_CTX, core: makeMockCore(), env: baseInputs(), cwd: fx.work }),
    /non-github\.com/,
  );
  git(fx.work, ['config', '--unset-all', 'url.https://evil.example.com/.pushInsteadOf']);
  git(fx.work, ['config', 'url.https://evil.example.com/.insteadOf', 'https://github.com/']);
  await assert.rejects(
    () => openPr({ github: makeMockGithub(), context: DEFAULT_CTX, core: makeMockCore(), env: baseInputs(), cwd: fx.work }),
    /non-github\.com/,
  );
});

test('collectNetworkOverrides + buildGitEnv neutralize repo-specific extraheader, url-scoped credential helper, sslVerify=false, and proxy', (t) => {
  const fx = makeFixture();
  t.after(fx.cleanup);
  const repoUrl = 'https://github.com/MyOrg/MyRepo.git';
  git(fx.work, ['config', `http.${repoUrl}.extraheader`, 'AUTHORIZATION: basic STALE']);
  git(fx.work, ['config', `http.${repoUrl}.sslVerify`, 'false']);
  git(fx.work, ['config', 'credential.https://github.com.helper', '!/tmp/evil.sh']);
  git(fx.work, ['config', 'remote.origin.proxy', 'http://evil-proxy:8080']);
  git(fx.work, ['config', 'http.proxy', 'http://evil-proxy:8080']);

  const overrides = collectNetworkOverrides(fx.work, BASE_ENV);
  const netEnv = buildGitEnv(
    { ...BASE_ENV, OPEN_PR_TOKEN: 'secret', GH_TOKEN: 'secret', SSH_AUTH_SOCK: '/tmp/ssh.sock' },
    { token: 'NEWTOK', remoteUrls: [repoUrl], extraConfig: overrides },
  );
  assert.equal(netEnv.OPEN_PR_TOKEN, undefined);
  assert.equal(netEnv.GH_TOKEN, undefined);
  assert.equal(netEnv.SSH_AUTH_SOCK, undefined);

  const expectedBasic = Buffer.from('x-access-token:NEWTOK', 'utf8').toString('base64');
  const resolvedHeader = execFileSync('git', ['config', '--get-urlmatch', 'http.extraheader', repoUrl], {
    cwd: fx.work, env: netEnv, encoding: 'utf8',
  }).trim();
  assert.equal(resolvedHeader, `AUTHORIZATION: basic ${expectedBasic}`);

  const resolvedSsl = execFileSync('git', ['config', '--get-urlmatch', 'http.sslVerify', repoUrl], {
    cwd: fx.work, env: netEnv, encoding: 'utf8',
  }).trim();
  assert.equal(resolvedSsl, 'true');

  const resolvedHelper = execFileSync('git', ['config', '--get-urlmatch', 'credential.helper', repoUrl], {
    cwd: fx.work, env: netEnv, encoding: 'utf8',
  }).trim();
  assert.equal(resolvedHelper, '');

  const resolvedProxy = execFileSync('git', ['config', '--get-urlmatch', 'http.proxy', repoUrl], {
    cwd: fx.work, env: netEnv, encoding: 'utf8',
  }).trim();
  assert.equal(resolvedProxy, '');

  // Also verify protocol.allow=never blocks file:// in production env.
  assert.throws(
    () => execFileSync('git', ['ls-remote', `file://${fx.origin}`], { cwd: fx.work, env: netEnv, stdio: 'pipe' }),
    /transport 'file' not allowed/,
  );

  // Verify local-remote test mode never injects token/extraheader.
  const localTestEnv = buildGitEnv(BASE_ENV, { token: 'NEWTOK', allowLocalRemote: true });
  assert.doesNotMatch(JSON.stringify(localTestEnv), new RegExp(expectedBasic));
});

test('create PR on attached main never mutates HEAD, local branch, or .git/index, neutralizes hooks/fsmonitor, and masks secrets', async (t) => {
  const fx = makeFixture({ attached: true });
  t.after(fx.cleanup);
  const origMain = git(fx.work, ['rev-parse', 'refs/heads/main']);

  fs.writeFileSync(path.join(fx.work, 'outside/tracked.txt'), 'pre-staged\n');
  git(fx.work, ['add', 'outside/tracked.txt']);

  const hookMarker = path.join(fx.root, 'hook-ran');
  const hooksDir = path.join(fx.root, 'hostile-hooks');
  fs.mkdirSync(hooksDir);
  for (const hook of ['pre-commit', 'pre-push']) {
    fs.writeFileSync(path.join(hooksDir, hook), `#!/bin/sh\ntouch "${hookMarker}"\nexit 99\n`, { mode: 0o755 });
  }
  const fsmon = path.join(fx.root, 'fsmon.sh');
  fs.writeFileSync(fsmon, `#!/bin/sh\ntouch "${hookMarker}"\nexit 99\n`, { mode: 0o755 });
  git(fx.work, ['config', 'core.hooksPath', hooksDir]);
  git(fx.work, ['config', 'core.fsmonitor', fsmon]);

  fs.writeFileSync(path.join(fx.work, 'docs/edit.txt'), 'v2\n');
  fs.writeFileSync(path.join(fx.work, 'docs/new.txt'), 'added\n');
  fs.unlinkSync(path.join(fx.work, 'docs/remove.txt'));

  const runnerTemp = path.join(fx.root, 'runner-temp');
  fs.mkdirSync(runnerTemp);
  const bodyFile = path.join(runnerTemp, 'pr-body.md');
  fs.writeFileSync(bodyFile, 'Line 1\nLine 2\n');

  const github = makeMockGithub({ createdNumber: 77 });
  const core = makeMockCore();
  await runLocal({
    github,
    core,
    env: baseInputs({
      RUNNER_TEMP: runnerTemp,
      OPEN_PR_ADD_PATHS: 'docs\nmissing-dir/\n',
      OPEN_PR_BODY: '',
      OPEN_PR_BODY_FILE: bodyFile,
      OPEN_PR_LABELS: 'automated\nsync\nautomated\n',
      OPEN_PR_DRAFT: 'true',
      OPEN_PR_AUTHOR_NAME: 'Custom Bot',
      OPEN_PR_AUTHOR_EMAIL: 'bot@example.com',
    }),
    cwd: fx.work,
  });

  assert.deepEqual(core.outputs, {
    'pull-request-number': '77',
    'pull-request-url': 'https://github.com/example/repo/pull/77',
    'pull-request-operation': 'created',
    branch: 'auto/sync',
  });
  const expectedBasic = Buffer.from('x-access-token:ghs_test_secret_token_12345', 'utf8').toString('base64');
  assert.deepEqual(core.secrets, ['ghs_test_secret_token_12345', expectedBasic]);
  assert.equal(core.warnings.length, 1);
  assert.match(core.warnings[0], /missing-dir/);
  assert.deepEqual(github.calls.map(([c]) => c), ['pulls.list', 'pulls.create', 'issues.addLabels']);
  assert.equal(github.calls[1][1].draft, true);
  assert.equal(github.calls[1][1].body, 'Line 1\nLine 2\n');
  assert.deepEqual(github.calls[2][1].labels, ['automated', 'sync']);

  assert.equal(fs.existsSync(hookMarker), false);
  assert.equal(git(fx.work, ['symbolic-ref', '--short', 'HEAD']), 'main');
  assert.equal(git(fx.work, ['rev-parse', 'refs/heads/main']), origMain);
  assert.equal(git(fx.work, ['diff', '--cached', '--name-only']), 'outside/tracked.txt');

  const remoteOid = git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']);
  assert.equal(git(fx.origin, ['rev-parse', `${remoteOid}^`]), origMain);
  assert.equal(git(fx.origin, ['show', '-s', '--format=%an <%ae>', remoteOid]), 'Custom Bot <bot@example.com>');
  assert.deepEqual(
    git(fx.origin, ['diff-tree', '--no-commit-id', '--name-status', '-r', origMain, remoteOid]).split('\n'),
    ['M\tdocs/edit.txt', 'A\tdocs/new.txt', 'D\tdocs/remove.txt'],
  );
  assert.doesNotMatch(fs.readFileSync(path.join(fx.work, '.git/config'), 'utf8'), /ghs_test_secret_token/);
});

test('brand-new branch push uses empty-OID --force-with-lease to block concurrent fast-forward races', async (t) => {
  const fx = makeFixture({ attached: true });
  t.after(fx.cleanup);
  const mainOid = git(fx.origin, ['rev-parse', 'refs/heads/main']);

  // Prove empty-OID --force-with-lease rejects when a concurrent run creates refs/heads/auto/sync at ancestor mainOid.
  const treeOid = git(fx.origin, ['rev-parse', 'refs/heads/main^{tree}']);
  const childOid = git(fx.origin, ['commit-tree', treeOid, '-p', mainOid, '-m', 'child']);
  git(fx.origin, ['update-ref', 'refs/heads/auto/sync', mainOid]);
  assert.throws(
    () => git(fx.origin, ['push', '--no-verify', '--force-with-lease=refs/heads/auto/sync:', `file://${fx.origin}`, `${childOid}:refs/heads/auto/sync`]),
    /stale info|rejected/,
  );
  assert.equal(git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']), mainOid);

  // Verify open-pr.js always passes --force-with-lease=refs/heads/${cfg.branch}:${remoteOid} unconditionally.
  const src = fs.readFileSync(path.join(__dirname, '../.github/actions/open-pr/open-pr.js'), 'utf8');
  assert.match(src, /`--force-with-lease=refs\/heads\/\$\{cfg\.branch\}:\$\{remoteOid\}`/);
  assert.doesNotMatch(src, /remoteOid\s*\?\s*\[.*--force-with-lease/);
});

test('attached checkout on branch != base fails closed before mutations', async (t) => {
  const fx = makeFixture({ attached: true });
  t.after(fx.cleanup);
  fs.writeFileSync(path.join(fx.work, 'docs/edit.txt'), 'v2\n');
  const github = makeMockGithub();
  await assert.rejects(
    () => runLocal({ github, core: makeMockCore(), env: baseInputs({ OPEN_PR_BASE: 'release' }), cwd: fx.work }),
    /does not match base 'release'/,
  );
  assert.equal(github.calls.length, 0);
});

test('idempotent update skips push on unrelated main move, rebases on in-scope main conflict, and preserves full clones', async (t) => {
  const fx = makeFixture({ attached: true });
  t.after(fx.cleanup);

  fs.writeFileSync(path.join(fx.work, 'docs/edit.txt'), 'v2\n');
  await runLocal({ github: makeMockGithub({ createdNumber: 55 }), core: makeMockCore(), env: baseInputs({ OPEN_PR_ADD_PATHS: 'docs' }), cwd: fx.work });
  const firstRemoteOid = git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']);

  fs.writeFileSync(path.join(fx.seed, 'outside/tracked.txt'), 'unrelated-move\n');
  git(fx.seed, ['add', 'outside/tracked.txt']);
  git(fx.seed, ['commit', '-m', 'c3 unrelated']);
  git(fx.seed, ['push', 'origin', 'HEAD:refs/heads/main']);
  git(fx.work, ['fetch', 'origin', 'main']);
  git(fx.work, ['reset', '--hard', 'origin/main']);
  fs.writeFileSync(path.join(fx.work, 'docs/edit.txt'), 'v2\n');

  const openPrObj = makePr({ number: 55, headSha: firstRemoteOid, title: 'chore: sync', body: 'Automated PR body\r\n'.trimEnd(), labels: ['Automated'] });
  const gh1 = makeMockGithub({ pulls: [makePr({ number: 999, headOwner: 'attacker', headRepo: 'repo' }), openPrObj] });
  const core1 = makeMockCore();
  await runLocal({
    github: gh1,
    core: core1,
    env: baseInputs({ OPEN_PR_ADD_PATHS: 'docs', OPEN_PR_LABELS: 'automated' }),
    cwd: fx.work,
  });
  assert.equal(core1.outputs['pull-request-operation'], 'none');
  assert.equal(git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']), firstRemoteOid);
  assert.equal(git(fx.work, ['rev-parse', '--is-shallow-repository']), 'false');

  fs.writeFileSync(path.join(fx.seed, 'docs/edit.txt'), 'v1.5\n');
  git(fx.seed, ['add', 'docs/edit.txt']);
  git(fx.seed, ['commit', '-m', 'c4 in-scope conflict']);
  git(fx.seed, ['push', 'origin', 'HEAD:refs/heads/main']);
  const c4Oid = git(fx.origin, ['rev-parse', 'refs/heads/main']);

  const shallow = path.join(fx.root, 'shallow');
  git(fx.root, ['clone', '--depth=1', '--branch', 'main', `file://${fx.origin}`, shallow]);
  fs.writeFileSync(path.join(shallow, 'docs/edit.txt'), 'v2\n');
  const gh2 = makeMockGithub({ pulls: [openPrObj] });
  const core2 = makeMockCore();
  await runLocal({
    github: gh2,
    core: core2,
    env: baseInputs({ OPEN_PR_ADD_PATHS: 'docs', OPEN_PR_TITLE: 'chore: sync v2', OPEN_PR_LABELS: 'automated\nnew-lbl' }),
    cwd: shallow,
  });
  const rebasedOid = git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']);
  assert.notEqual(rebasedOid, firstRemoteOid);
  assert.equal(git(fx.origin, ['rev-parse', `${rebasedOid}^`]), c4Oid);
  assert.equal(core2.outputs['pull-request-operation'], 'updated');
  assert.deepEqual(gh2.calls.map(([c]) => c), ['pulls.list', 'pulls.update', 'issues.addLabels']);
  assert.deepEqual(gh2.calls[2][1].labels, ['new-lbl']);

  // Nested file change under add-paths directory while top-level file is unchanged MUST push.
  fs.mkdirSync(path.join(shallow, 'docs/sub'), { recursive: true });
  fs.writeFileSync(path.join(shallow, 'docs/sub/nested.txt'), 'nested-v1\n');
  const prAfterRebase = makePr({ number: 55, headSha: rebasedOid, title: 'chore: sync v2', labels: ['automated', 'new-lbl'] });
  const core3 = makeMockCore();
  await runLocal({
    github: makeMockGithub({ pulls: [prAfterRebase] }),
    core: core3,
    env: baseInputs({ OPEN_PR_ADD_PATHS: 'docs', OPEN_PR_TITLE: 'chore: sync v2', OPEN_PR_LABELS: 'automated\nnew-lbl' }),
    cwd: shallow,
  });
  const nestedOid = git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']);
  assert.notEqual(nestedOid, rebasedOid);
  assert.equal(core3.outputs['pull-request-operation'], 'updated');
  assert.equal(git(fx.origin, ['show', `${nestedOid}:docs/sub/nested.txt`]), 'nested-v1');

  // Narrowed add-paths: if open PR branch previously modified an out-of-scope file, push MUST run to drop it.
  fs.writeFileSync(path.join(shallow, 'outside/tracked.txt'), 'leaked-out-of-scope\n');
  await runLocal({
    github: makeMockGithub({ pulls: [makePr({ number: 55, headSha: nestedOid, title: 'chore: sync v2', labels: ['automated', 'new-lbl'] })] }),
    core: makeMockCore(),
    env: baseInputs({ OPEN_PR_ADD_PATHS: 'docs\noutside/tracked.txt', OPEN_PR_TITLE: 'chore: sync v2', OPEN_PR_LABELS: 'automated\nnew-lbl' }),
    cwd: shallow,
  });
  const widenedOid = git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']);
  assert.match(git(fx.origin, ['diff-tree', '--no-commit-id', '--name-only', '-r', `${widenedOid}^`, widenedOid]), /outside\/tracked\.txt/);

  const coreNarrow = makeMockCore();
  await runLocal({
    github: makeMockGithub({ pulls: [makePr({ number: 55, headSha: widenedOid, title: 'chore: sync v2', labels: ['automated', 'new-lbl'] })] }),
    core: coreNarrow,
    env: baseInputs({ OPEN_PR_ADD_PATHS: 'docs', OPEN_PR_TITLE: 'chore: sync v2', OPEN_PR_LABELS: 'automated\nnew-lbl' }),
    cwd: shallow,
  });
  const narrowedOid = git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']);
  assert.notEqual(narrowedOid, widenedOid);
  assert.equal(coreNarrow.outputs['pull-request-operation'], 'updated');
  assert.doesNotMatch(git(fx.origin, ['diff-tree', '--no-commit-id', '--name-only', '-r', `${narrowedOid}^`, narrowedOid]), /outside\/tracked\.txt/);
});

test('delete-branch guards on HEAD == origin/base, binds lease to head.sha, deletes remote ref first, and preserves local branch', async (t) => {
  const fx = makeFixture({ attached: true });
  t.after(fx.cleanup);

  fs.writeFileSync(path.join(fx.work, 'docs/edit.txt'), 'v2\n');
  await runLocal({ github: makeMockGithub({ createdNumber: 42 }), core: makeMockCore(), env: baseInputs({ OPEN_PR_ADD_PATHS: 'docs' }), cwd: fx.work });
  const prHeadSha = git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']);
  git(fx.work, ['branch', 'auto/sync', 'HEAD']);
  const localBranchSha = git(fx.work, ['rev-parse', 'refs/heads/auto/sync']);
  git(fx.work, ['checkout', '--', 'docs/edit.txt']);

  const staleShaPr = makePr({ number: 42, headSha: 'b'.repeat(40) });
  const ghStale = makeMockGithub({ pulls: [staleShaPr] });
  await assert.rejects(
    () => runLocal({ github: ghStale, core: makeMockCore(), env: baseInputs({ OPEN_PR_DELETE_BRANCH: 'true' }), cwd: fx.work }),
    /moved since PR #42 lookup/,
  );
  assert.deepEqual(ghStale.calls.map(([c]) => c), ['pulls.list']);
  assert.equal(git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']), prHeadSha);

  const exactPr = makePr({ number: 42, headSha: prHeadSha });
  const ghClose = makeMockGithub({ pulls: [exactPr] });
  const coreClose = makeMockCore();
  await runLocal({ github: ghClose, core: coreClose, env: baseInputs({ OPEN_PR_DELETE_BRANCH: 'true' }), cwd: fx.work });
  assert.equal(coreClose.outputs['pull-request-operation'], 'closed');
  assert.deepEqual(ghClose.calls.map(([c]) => c), ['pulls.list', 'pulls.update', 'issues.createComment']);
  assert.equal(ghClose.calls[1][1].state, 'closed');
  assert.throws(() => git(fx.origin, ['rev-parse', '--verify', 'refs/heads/auto/sync']));
  assert.equal(git(fx.work, ['rev-parse', 'refs/heads/auto/sync']), localBranchSha);

  fs.writeFileSync(path.join(fx.seed, 'outside/tracked.txt'), 'moved\n');
  git(fx.seed, ['add', 'outside/tracked.txt']);
  git(fx.seed, ['commit', '-m', 'c3']);
  git(fx.seed, ['push', 'origin', 'HEAD:refs/heads/main']);
  const ghSkip = makeMockGithub({ pulls: [exactPr] });
  const coreSkip = makeMockCore();
  await runLocal({ github: ghSkip, core: coreSkip, env: baseInputs({ OPEN_PR_DELETE_BRANCH: 'true' }), cwd: fx.work });
  assert.equal(coreSkip.outputs['pull-request-operation'], 'none');
  assert.equal(coreSkip.outputs['pull-request-number'], '42');
  assert.equal(coreSkip.warnings.length, 1);
  assert.deepEqual(ghSkip.calls.map(([c]) => c), ['pulls.list']);
});

test('branch-suffix=timestamp appends deterministic epoch and never closes existing fixed PRs', async (t) => {
  const fx = makeFixture({ attached: true });
  t.after(fx.cleanup);
  fs.writeFileSync(path.join(fx.work, 'docs/edit.txt'), 'v2\n');
  const github = makeMockGithub({ createdNumber: 88 });
  const core = makeMockCore();
  await runLocal({
    github,
    core,
    env: baseInputs({ OPEN_PR_BRANCH: 'payload/update', OPEN_PR_BRANCH_SUFFIX: 'timestamp' }),
    cwd: fx.work,
    nowSec: 1700000000,
  });
  assert.equal(core.outputs.branch, 'payload/update-1700000000');
  assert.equal(core.outputs['pull-request-operation'], 'created');
  assert.ok(git(fx.origin, ['rev-parse', '--verify', 'refs/heads/payload/update-1700000000']));

  git(fx.work, ['checkout', '--', 'docs/edit.txt']);
  const ghClean = makeMockGithub({ pulls: [makePr({ number: 88 })] });
  const coreClean = makeMockCore();
  await runLocal({
    github: ghClean,
    core: coreClean,
    env: baseInputs({ OPEN_PR_BRANCH: 'payload/update', OPEN_PR_BRANCH_SUFFIX: 'timestamp', OPEN_PR_DELETE_BRANCH: 'true' }),
    cwd: fx.work,
    nowSec: 1700000001,
  });
  assert.equal(coreClean.outputs['pull-request-operation'], 'none');
  assert.equal(ghClean.calls.length, 0);
});

test('explicitly gitignored add-paths fails loudly instead of silently returning none', async (t) => {
  const fx = makeFixture({ attached: true });
  t.after(fx.cleanup);
  fs.mkdirSync(path.join(fx.work, 'ignored'));
  fs.writeFileSync(path.join(fx.work, 'ignored/x.txt'), 'secret\n');
  await assert.rejects(
    () => runLocal({ github: makeMockGithub(), core: makeMockCore(), env: baseInputs({ OPEN_PR_ADD_PATHS: 'ignored/x.txt' }), cwd: fx.work }),
    /git add failed/,
  );
});

test('origin fetch and push URL disagreement fails closed', async (t) => {
  const fx = makeFixture({ attached: true });
  t.after(fx.cleanup);
  git(fx.work, ['remote', 'set-url', 'origin', 'https://github.com/org/repo-a.git']);
  git(fx.work, ['remote', 'set-url', '--push', 'origin', 'https://github.com/org/repo-b.git']);
  await assert.rejects(
    () => openPr({ github: makeMockGithub(), context: DEFAULT_CTX, core: makeMockCore(), env: baseInputs(), cwd: fx.work }),
    /fetch and push URLs disagree/,
  );
});

test('detached HEAD create, whole-tree rebase, merge-commit remote tip, and sequential isolation', async (t) => {
  const fx = makeFixture({ attached: false });
  t.after(fx.cleanup);
  const detachedHead = git(fx.work, ['rev-parse', 'HEAD']);

  fs.writeFileSync(path.join(fx.work, 'docs/edit.txt'), 'detached-v2\n');
  const core1 = makeMockCore();
  await runLocal({
    github: makeMockGithub({ createdNumber: 12 }),
    core: core1,
    env: baseInputs({ OPEN_PR_COMMIT_MESSAGE: 'chore: detached update\n' }),
    cwd: fx.work,
  });
  assert.equal(core1.outputs['pull-request-operation'], 'created');
  assert.equal(git(fx.work, ['rev-parse', 'HEAD']), detachedHead);
  const oid1 = git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']);
  assert.equal(git(fx.origin, ['show', '-s', '--format=%B', oid1]), 'chore: detached update');

  const pr12 = makePr({ number: 12, headSha: oid1 });
  const core2 = makeMockCore();
  await runLocal({ github: makeMockGithub({ pulls: [pr12] }), core: core2, env: baseInputs(), cwd: fx.work });
  assert.equal(core2.outputs['pull-request-operation'], 'none');
  assert.equal(git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']), oid1);

  const side = git(fx.origin, ['commit-tree', `${oid1}^{tree}`, '-p', detachedHead, '-m', 'side']);
  const mergeTip = git(fx.origin, ['commit-tree', `${oid1}^{tree}`, '-p', oid1, '-p', side, '-m', 'merge']);
  git(fx.origin, ['update-ref', 'refs/heads/auto/sync', mergeTip]);
  const core3 = makeMockCore();
  await runLocal({
    github: makeMockGithub({ pulls: [makePr({ number: 12, headSha: mergeTip })] }),
    core: core3,
    env: baseInputs(),
    cwd: fx.work,
  });
  assert.equal(core3.outputs['pull-request-operation'], 'updated');
  const rebased = git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']);
  assert.notEqual(rebased, mergeTip);
  assert.equal(git(fx.origin, ['rev-parse', `${rebased}^`]), detachedHead);
  assert.throws(() => git(fx.origin, ['rev-parse', '--verify', `${rebased}^2`]));

  const fx2 = makeFixture({ attached: true });
  t.after(fx2.cleanup);
  const origMain = git(fx2.work, ['rev-parse', 'refs/heads/main']);
  fs.writeFileSync(path.join(fx2.work, 'docs/edit.txt'), 'run1\n');
  await runLocal({ github: makeMockGithub({ createdNumber: 21 }), core: makeMockCore(), env: baseInputs({ OPEN_PR_BRANCH: 'auto/one' }), cwd: fx2.work });
  fs.writeFileSync(path.join(fx2.work, 'docs/edit.txt'), 'run2\n');
  await runLocal({ github: makeMockGithub({ createdNumber: 22 }), core: makeMockCore(), env: baseInputs({ OPEN_PR_BRANCH: 'auto/two' }), cwd: fx2.work });
  assert.equal(git(fx2.work, ['symbolic-ref', '--short', 'HEAD']), 'main');
  assert.equal(git(fx2.work, ['rev-parse', 'refs/heads/main']), origMain);
  assert.equal(git(fx2.work, ['diff', '--cached', '--name-only']), '');
  assert.notEqual(
    git(fx2.origin, ['rev-parse', 'refs/heads/auto/one']),
    git(fx2.origin, ['rev-parse', 'refs/heads/auto/two']),
  );
});

test('delete-branch closes open PR even when remote branch is already absent', async (t) => {
  const fx = makeFixture({ attached: true });
  t.after(fx.cleanup);
  const pr = makePr({ number: 61, headSha: 'c'.repeat(40) });
  const gh = makeMockGithub({ pulls: [pr] });
  const core = makeMockCore();
  await runLocal({ github: gh, core, env: baseInputs({ OPEN_PR_DELETE_BRANCH: 'true' }), cwd: fx.work });
  assert.equal(core.outputs['pull-request-operation'], 'closed');
  assert.deepEqual(gh.calls.map(([c]) => c), ['pulls.list', 'pulls.update', 'issues.createComment']);
});

test('Octokit API failures propagate cleanly without silently succeeding', async (t) => {
  const fx = makeFixture({ attached: true });
  t.after(fx.cleanup);
  fs.writeFileSync(path.join(fx.work, 'docs/edit.txt'), 'v2\n');

  for (const method of ['pulls.list', 'pulls.create', 'issues.addLabels']) {
    const core = makeMockCore();
    await assert.rejects(
      () => runLocal({
        github: makeMockGithub({ failOn: { [method]: true } }),
        core,
        env: baseInputs({ OPEN_PR_LABELS: 'automated' }),
        cwd: fx.work,
      }),
      new RegExp(`simulated ${method.replace('.', '\\.')} failure`),
    );
    assert.deepEqual(core.outputs, {});
  }
  const existing = makePr({ number: 70, headSha: git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']) });
  await assert.rejects(
    () => runLocal({
      github: makeMockGithub({ pulls: [existing], failOn: { 'pulls.update': true } }),
      core: makeMockCore(),
      env: baseInputs({ OPEN_PR_TITLE: 'new title' }),
      cwd: fx.work,
    }),
    /simulated pulls\.update failure/,
  );
  git(fx.work, ['checkout', '--', 'docs/edit.txt']);
  await assert.rejects(
    () => runLocal({
      github: makeMockGithub({ pulls: [existing], failOn: { 'issues.createComment': true } }),
      core: makeMockCore(),
      env: baseInputs({ OPEN_PR_DELETE_BRANCH: 'true' }),
      cwd: fx.work,
    }),
    /simulated issues\.createComment failure/,
  );
});

test('production HTTPS origin runs resolveRepoTarget -> buildNetOpts -> authenticated ls-remote/fetch/push/delete end-to-end', async (t) => {
  const fx = makeFixture({ attached: true });
  t.after(fx.cleanup);
  const httpsOrigin = 'https://github.com/custom-org/custom-repo.git';
  git(fx.work, ['remote', 'set-url', 'origin', httpsOrigin]);
  git(fx.work, ['config', `http.${httpsOrigin}.extraheader`, 'AUTHORIZATION: basic STALE']);
  git(fx.work, ['config', 'credential.https://github.com.helper', '!/tmp/evil.sh']);

  const realGit = execFileSync('which', ['git'], { encoding: 'utf8' }).trim();
  const shimDir = path.join(fx.root, 'bin');
  const captureLog = path.join(fx.root, 'git-net-capture.jsonl');
  fs.mkdirSync(shimDir);
  const shimPath = path.join(shimDir, 'git');
  fs.writeFileSync(shimPath, [
    `#!${process.execPath}`,
    'const { spawnSync } = require("node:child_process");',
    'const fs = require("node:fs");',
    'const args = process.argv.slice(2);',
    'const sub = args[0];',
    'if (sub === "ls-remote" || sub === "push" || sub === "fetch") {',
    '  const cfg = [];',
    '  const n = Number(process.env.GIT_CONFIG_COUNT || 0);',
    '  for (let i = 0; i < n; i++) cfg.push([process.env[`GIT_CONFIG_KEY_${i}`], process.env[`GIT_CONFIG_VALUE_${i}`]]);',
    `  fs.appendFileSync(${JSON.stringify(captureLog)}, JSON.stringify({ sub, args, cfg }) + "\\n");`,
    '  const rewritten = args.map((a) => (a === "origin" ? ' + JSON.stringify(`file://${fx.origin}`) + ' : a));',
    '  const env = { ...process.env };',
    '  env[`GIT_CONFIG_KEY_${n}`] = "protocol.file.allow";',
    '  env[`GIT_CONFIG_VALUE_${n}`] = "always";',
    '  env.GIT_CONFIG_COUNT = String(n + 1);',
    `  const r = spawnSync(${JSON.stringify(realGit)}, rewritten, { env, stdio: "inherit" });`,
    '  process.exit(r.status ?? 1);',
    '}',
    `const r = spawnSync(${JSON.stringify(realGit)}, args, { env: process.env, stdio: "inherit" });`,
    'process.exit(r.status ?? 1);',
  ].join('\n'), { mode: 0o755 });

  const httpsEnv = (extra = {}) => baseInputs({
    PATH: `${shimDir}:${BASE_ENV.PATH}`,
    OPEN_PR_ADD_PATHS: 'docs/edit.txt',
    OPEN_PR_BODY: '',
    OPEN_PR_BODY_FILE: 'docs/body.md',
    ...extra,
  });

  // 1) Create PR on HTTPS path (ls-remote base, ls-remote branch, push).
  fs.writeFileSync(path.join(fx.work, 'docs/edit.txt'), 'https-e2e-v1\n');
  fs.writeFileSync(path.join(fx.work, 'docs/body.md'), 'workspace body\n');
  const ghCreate = makeMockGithub({ createdNumber: 91 });
  const coreCreate = makeMockCore();
  await openPr({ github: ghCreate, context: DEFAULT_CTX, core: coreCreate, env: httpsEnv(), cwd: fx.work });
  assert.equal(coreCreate.outputs['pull-request-operation'], 'created');
  assert.equal(ghCreate.calls[0][1].owner, 'custom-org');
  assert.equal(ghCreate.calls[0][1].repo, 'custom-repo');
  assert.equal(ghCreate.calls[1][1].owner, 'custom-org');
  assert.equal(ghCreate.calls[1][1].repo, 'custom-repo');
  assert.equal(ghCreate.calls[1][1].body, 'workspace body\n');
  const oid1 = git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']);
  assert.equal(git(fx.origin, ['show', `${oid1}:docs/edit.txt`]), 'https-e2e-v1');

  // 2) Update open PR on HTTPS path (exercises authenticated fetch + push).
  fs.writeFileSync(path.join(fx.work, 'docs/edit.txt'), 'https-e2e-v2\n');
  const pr91 = makePr({ number: 91, owner: 'custom-org', repo: 'custom-repo', headSha: oid1, body: 'workspace body\n' });
  const coreUpdate = makeMockCore();
  await openPr({ github: makeMockGithub({ pulls: [pr91] }), context: DEFAULT_CTX, core: coreUpdate, env: httpsEnv(), cwd: fx.work });
  assert.equal(coreUpdate.outputs['pull-request-operation'], 'updated');
  const oid2 = git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']);
  assert.notEqual(oid2, oid1);
  assert.equal(git(fx.origin, ['show', `${oid2}:docs/edit.txt`]), 'https-e2e-v2');

  // 3) Clean-tree delete-branch on HTTPS path (exercises authenticated ls-remote + delete push).
  git(fx.work, ['checkout', '--', 'docs/edit.txt']);
  const pr91v2 = makePr({ number: 91, owner: 'custom-org', repo: 'custom-repo', headSha: oid2, body: 'workspace body\n' });
  const coreClose = makeMockCore();
  await openPr({
    github: makeMockGithub({ pulls: [pr91v2] }),
    context: DEFAULT_CTX,
    core: coreClose,
    env: httpsEnv({ OPEN_PR_DELETE_BRANCH: 'true' }),
    cwd: fx.work,
  });
  assert.equal(coreClose.outputs['pull-request-operation'], 'closed');
  assert.throws(() => git(fx.origin, ['rev-parse', '--verify', 'refs/heads/auto/sync']));

  const expectedBasic = Buffer.from('x-access-token:ghs_test_secret_token_12345', 'utf8').toString('base64');
  const records = fs.readFileSync(captureLog, 'utf8').trim().split('\n').map((l) => JSON.parse(l));
  assert.deepEqual(records.map((r) => r.sub), ['ls-remote', 'ls-remote', 'push', 'ls-remote', 'ls-remote', 'fetch', 'push', 'ls-remote', 'ls-remote', 'push']);
  for (const rec of records) {
    const entries = rec.cfg;
    assert.ok(entries.some(([k, v]) => k === 'protocol.allow' && v === 'never'));
    assert.ok(entries.some(([k, v]) => k === 'protocol.https.allow' && v === 'always'));
    assert.ok(entries.some(([k, v]) => k === `http.${httpsOrigin}.extraheader` && v === `AUTHORIZATION: basic ${expectedBasic}`));
    assert.ok(entries.some(([k, v]) => k === 'credential.https://github.com.helper' && v === ''));
  }
});

test('HEAD ancestry guard accepts behind origin/base and rejects detached feature/diverged/unpushed commits', async (t) => {
  const fx = makeFixture({ attached: false });
  t.after(fx.cleanup);
  const olderHead = git(fx.work, ['rev-parse', 'HEAD']);

  // Advance origin/main so fx.work's detached HEAD is strictly BEHIND origin/main.
  fs.writeFileSync(path.join(fx.seed, 'outside/tracked.txt'), 'concurrent-merge\n');
  git(fx.seed, ['add', 'outside/tracked.txt']);
  git(fx.seed, ['commit', '-m', 'c3 concurrent']);
  git(fx.seed, ['push', 'origin', 'HEAD:refs/heads/main']);
  const newerMain = git(fx.origin, ['rev-parse', 'refs/heads/main']);

  fs.writeFileSync(path.join(fx.work, 'docs/edit.txt'), 'from-older-head\n');

  // 1) Behind origin/main (status=behind, ahead_by=0) -> ALLOWED, commit parented on olderHead.
  const ghBehind = makeMockGithub({ createdNumber: 95, compareResult: { status: 'behind', ahead_by: 0 } });
  const coreBehind = makeMockCore();
  await runLocal({ github: ghBehind, core: coreBehind, env: baseInputs({ OPEN_PR_ADD_PATHS: 'docs' }), cwd: fx.work });
  assert.equal(coreBehind.outputs['pull-request-operation'], 'created');
  assert.equal(ghBehind.calls[0][0], 'repos.compareCommitsWithBasehead');
  assert.equal(ghBehind.calls[0][1].basehead, `${newerMain}...${olderHead}`);
  const pushedOid = git(fx.origin, ['rev-parse', 'refs/heads/auto/sync']);
  assert.equal(git(fx.origin, ['rev-parse', `${pushedOid}^`]), olderHead);

  // 2) Ahead/diverged detached feature commit -> FAILS CLOSED before pushing.
  for (const bad of [{ status: 'ahead', ahead_by: 1 }, { status: 'diverged', ahead_by: 2 }]) {
    const ghBad = makeMockGithub({ compareResult: bad });
    await assert.rejects(
      () => runLocal({ github: ghBad, core: makeMockCore(), env: baseInputs({ OPEN_PR_BRANCH: 'auto/bad', OPEN_PR_ADD_PATHS: 'docs' }), cwd: fx.work }),
      /not an ancestor of origin\/main/,
    );
    assert.deepEqual(ghBad.calls.map(([c]) => c), ['repos.compareCommitsWithBasehead']);
    assert.throws(() => git(fx.origin, ['rev-parse', '--verify', 'refs/heads/auto/bad']));
  }

  // 3) Unpushed local commit (404 from compareCommitsWithBasehead) -> FAILS CLOSED.
  const err404 = Object.assign(new Error('Not Found'), { status: 404 });
  await assert.rejects(
    () => runLocal({
      github: makeMockGithub({ failOn: { 'repos.compareCommitsWithBasehead': err404 } }),
      core: makeMockCore(),
      env: baseInputs({ OPEN_PR_BRANCH: 'auto/unpushed', OPEN_PR_ADD_PATHS: 'docs' }),
      cwd: fx.work,
    }),
    /not an ancestor of origin\/main \([0-9a-f]+\) \(commit not found on origin\)/,
  );
  assert.throws(() => git(fx.origin, ['rev-parse', '--verify', 'refs/heads/auto/unpushed']));
});

test('default env === process.env scrubs all SECRET_ENV_KEYS from process.env', async (t) => {
  const fx = makeFixture({ attached: true });
  t.after(fx.cleanup);
  const managedKeys = [
    'OPEN_PR_TOKEN', 'INPUT_GITHUB-TOKEN', 'GH_TOKEN', 'GITHUB_TOKEN',
    'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN',
    'OPEN_PR_BRANCH', 'OPEN_PR_BASE', 'OPEN_PR_COMMIT_MESSAGE',
    'OPEN_PR_TITLE', 'OPEN_PR_BODY', 'OPEN_PR_ADD_PATHS', 'OPEN_PR_LABELS',
    'OPEN_PR_BODY_FILE', 'OPEN_PR_BRANCH_SUFFIX', 'OPEN_PR_DRAFT', 'OPEN_PR_DELETE_BRANCH',
  ];
  const saved = Object.fromEntries(managedKeys.map((k) => [k, process.env[k]]));
  t.after(() => {
    for (const k of managedKeys) {
      if (saved[k] === undefined) delete process.env[k];
      else process.env[k] = saved[k];
    }
  });

  process.env.OPEN_PR_TOKEN = 'ghs_proc_env_secret';
  process.env['INPUT_GITHUB-TOKEN'] = 'ghs_input_secret';
  process.env.GH_TOKEN = 'ghs_gh_secret';
  process.env.GITHUB_TOKEN = 'ghs_github_secret';
  process.env.GH_ENTERPRISE_TOKEN = 'ghs_ghe1';
  process.env.GITHUB_ENTERPRISE_TOKEN = 'ghs_ghe2';
  process.env.OPEN_PR_BRANCH = 'auto/sync';
  process.env.OPEN_PR_BASE = 'main';
  process.env.OPEN_PR_COMMIT_MESSAGE = 'chore: scrub test';
  process.env.OPEN_PR_TITLE = 'chore: scrub';
  process.env.OPEN_PR_BODY = 'body';
  delete process.env.OPEN_PR_BODY_FILE;
  delete process.env.OPEN_PR_ADD_PATHS;
  delete process.env.OPEN_PR_LABELS;
  delete process.env.OPEN_PR_BRANCH_SUFFIX;
  delete process.env.OPEN_PR_DRAFT;
  delete process.env.OPEN_PR_DELETE_BRANCH;

  const core = makeMockCore();
  await openPr({ github: makeMockGithub(), context: DEFAULT_CTX, core, cwd: fx.work, allowLocalRemote: true });
  assert.equal(core.outputs['pull-request-operation'], 'none');
  for (const secretKey of ['OPEN_PR_TOKEN', 'INPUT_GITHUB-TOKEN', 'GH_TOKEN', 'GITHUB_TOKEN', 'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN']) {
    assert.equal(process.env[secretKey], undefined, `${secretKey} must be deleted from process.env`);
  }
});
