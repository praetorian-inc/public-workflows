'use strict';

const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const SAFE_ENV_KEYS = ['PATH', 'HOME', 'USER', 'TMPDIR', 'TEMP', 'TMP', 'LANG', 'LC_ALL', 'SystemRoot'];
const SECRET_ENV_KEYS = [
  'INPUT_GITHUB-TOKEN', 'GITHUB_TOKEN', 'GH_TOKEN',
  'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN',
];
const REPO_SEG_RE = /^[A-Za-z0-9._-]+$/;
const HEX_SHA1_RE = /^[0-9a-fA-F]{40}$/;
const CTRL_RE = /[\x00-\x1f\x7f]/;
const DIFF_RAW_RE = /^:([0-7]{6}) ([0-7]{6}) ([0-9a-f]{40}) ([0-9a-f]{40}) ([AMDT])$/;
const BLOB_MODES = new Set(['100644', '100755', '120000']);
const MAX_BLOB_BYTES = 100 * 1024 * 1024;

const hasLineBreak = (s) => /[\r\n]/.test(s);
const isSafeSeg = (s) => Boolean(s) && s !== '.' && s !== '..' && REPO_SEG_RE.test(s);

function fail(msg) {
  throw new Error(`open-pr: ${msg}`);
}

function buildLocalGitEnv(env, indexFile) {
  const out = {
    GIT_TERMINAL_PROMPT: '0',
    GIT_CONFIG_COUNT: '3',
    GIT_CONFIG_KEY_0: 'core.hooksPath',
    GIT_CONFIG_VALUE_0: '/dev/null',
    GIT_CONFIG_KEY_1: 'core.fsmonitor',
    GIT_CONFIG_VALUE_1: 'false',
    GIT_CONFIG_KEY_2: 'protocol.allow',
    GIT_CONFIG_VALUE_2: 'never',
  };
  for (const key of SAFE_ENV_KEYS) {
    if (env[key] !== undefined) out[key] = env[key];
  }
  if (indexFile) out.GIT_INDEX_FILE = indexFile;
  return out;
}

function gitExec(args, { cwd, env, indexFile, allowExitCodes, encoding = 'utf8', maxBuffer = 16 * 1024 * 1024 } = {}) {
  try {
    const stdout = execFileSync('git', args, {
      cwd,
      env: buildLocalGitEnv(env, indexFile),
      encoding,
      stdio: ['pipe', 'pipe', 'pipe'],
      maxBuffer,
    });
    return { status: 0, stdout };
  } catch (err) {
    if (allowExitCodes && typeof err.status === 'number' && allowExitCodes.includes(err.status)) {
      return { status: err.status, stdout: err.stdout || '' };
    }
    const detail = (err.stderr ? err.stderr.toString('utf8').trim() : '') || (err.message || '').trim();
    fail(`git ${args[0]} failed: ${detail}`);
  }
}

function validateBranch(field, value, cwd, env) {
  if (!value) fail(`${field} must not be empty`);
  if (hasLineBreak(value)) fail(`${field} must be a single line`);
  if (value.startsWith('-')) fail(`${field} must not start with '-'`);
  if (value.startsWith('refs/')) fail(`${field} must not start with 'refs/'`);
  const res = gitExec(['check-ref-format', `refs/heads/${value}`], { cwd, env, allowExitCodes: [0, 1] });
  if (res.status !== 0) fail(`${field} is not a valid git branch name: ${value}`);
}

function parseAddPaths(raw) {
  if (!raw) return [];
  const paths = [];
  for (const rawLine of raw.split('\n')) {
    const line = rawLine.replace(/\r$/, '').trim();
    if (!line) continue;
    if (line.startsWith('-')) fail(`add-paths entry must not start with '-': ${line}`);
    if (line.startsWith('/')) fail(`add-paths entry must not be absolute: ${line}`);
    if (line.startsWith(':')) fail(`add-paths entry must not start with ':' (git pathspec magic): ${line}`);
    if (/(^|[\\/])\.\.([\\/]|$)/.test(line)) fail(`add-paths entry must not contain '..' component: ${line}`);
    if (CTRL_RE.test(line)) fail('add-paths entry must not contain control characters');
    paths.push(line);
  }
  if (paths.length === 0) fail('add-paths contained no valid paths');
  return paths;
}

function parseLabels(raw) {
  if (!raw) return [];
  const seen = new Set();
  const labels = [];
  for (const rawLine of raw.split('\n')) {
    const line = rawLine.replace(/\r$/, '').replace(/^ +| +$/g, '');
    if (!line) continue;
    if (line.startsWith('-')) fail(`label must not start with '-': ${line}`);
    if (CTRL_RE.test(line)) fail('label must not contain control characters');
    if (!seen.has(line)) {
      seen.add(line);
      labels.push(line);
    }
  }
  return labels;
}

function parseInputs(env, cwd) {
  const base = env.OPEN_PR_BASE ?? 'main';
  const branch = env.OPEN_PR_BRANCH ?? '';
  validateBranch('base', base, cwd, env);
  validateBranch('branch', branch, cwd, env);
  if (branch === base) fail(`branch must not equal base (${base})`);

  const commitMessage = env.OPEN_PR_COMMIT_MESSAGE ?? '';
  if (!commitMessage.trim()) fail('commit-message must not be empty');
  const title = env.OPEN_PR_TITLE ?? '';
  if (!title.trim()) fail('title must not be empty');
  if (hasLineBreak(title)) fail('title must be a single line');

  const rawDelete = env.OPEN_PR_DELETE_BRANCH ?? 'false';
  if (rawDelete !== 'true' && rawDelete !== 'false') {
    fail("delete-branch must be 'true' or 'false'");
  }
  return {
    base,
    branch,
    addPaths: parseAddPaths(env.OPEN_PR_ADD_PATHS ?? ''),
    commitMessage,
    title,
    body: env.OPEN_PR_BODY ?? '',
    labels: parseLabels(env.OPEN_PR_LABELS ?? ''),
    deleteBranch: rawDelete === 'true',
  };
}

function parseRawDiff(raw) {
  if (!raw) return [];
  const parts = raw.split('\0');
  if (parts[parts.length - 1] === '') parts.pop();
  if (parts.length % 2 !== 0) fail('unexpected git diff-index --raw -z output');
  const changes = [];
  for (let i = 0; i < parts.length; i += 2) {
    const match = DIFF_RAW_RE.exec(parts[i]);
    const filePath = parts[i + 1];
    if (!match || !filePath) fail(`unexpected diff-index entry: ${parts[i]}`);
    const [, oldMode, newMode, oldSha, newSha, status] = match;
    if (oldMode === '160000' || newMode === '160000') {
      fail(`submodules/gitlinks are not supported by Git Data API: ${filePath}`);
    }
    changes.push({ oldMode, newMode, oldSha, newSha, status, path: filePath });
  }
  return changes;
}

function collectLocalChanges({ cwd, env, headOid, tmpIndex, addPaths, core }) {
  gitExec(['read-tree', headOid], { cwd, env, indexFile: tmpIndex });
  if (addPaths.length > 0) {
    const existing = [];
    for (const p of addPaths) {
      let onDisk = false;
      try { fs.lstatSync(path.resolve(cwd, p)); onDisk = true; } catch { onDisk = false; }
      if (onDisk || gitExec(['ls-files', '--cached', '--others', '--', p], { cwd, env, indexFile: tmpIndex }).stdout.trim()) {
        existing.push(p);
      } else {
        core.warning(`add-paths entry matched no files in working tree or HEAD, skipping: ${p}`);
      }
    }
    if (existing.length > 0) gitExec(['add', '-A', '--', ...existing], { cwd, env, indexFile: tmpIndex });
  } else {
    gitExec(['add', '-A'], { cwd, env, indexFile: tmpIndex });
  }
  const raw = gitExec(['diff-index', '--cached', '--no-renames', '--raw', '-z', headOid], {
    cwd, env, indexFile: tmpIndex,
  }).stdout;
  const changes = parseRawDiff(raw);
  const expectedTreeOid = changes.length > 0
    ? gitExec(['write-tree'], { cwd, env, indexFile: tmpIndex }).stdout.trim()
    : '';
  return { changes, expectedTreeOid };
}

async function getBranchRef(github, owner, repo, branch) {
  let data;
  try {
    ({ data } = await github.rest.git.getRef({ owner, repo, ref: `heads/${branch}` }));
  } catch (err) {
    if (err && err.status === 404) return null;
    throw err;
  }
  if (Array.isArray(data)) return null;
  const sha = data?.object?.sha;
  if (data?.ref !== `refs/heads/${branch}` || data?.object?.type !== 'commit' || !HEX_SHA1_RE.test(sha ?? '')) {
    fail(`unexpected ref response for heads/${branch}`);
  }
  return sha.toLowerCase();
}

async function assertHeadAncestorOfBase({ github, owner, repo, base, headOid }) {
  const baseRemoteOid = await getBranchRef(github, owner, repo, base);
  if (!baseRemoteOid) fail(`base branch refs/heads/${base} not found on remote`);
  if (headOid.toLowerCase() === baseRemoteOid) return;
  let data;
  try {
    ({ data } = await github.rest.repos.compareCommitsWithBasehead({
      owner, repo, basehead: `${baseRemoteOid}...${headOid}`, per_page: 1,
    }));
  } catch (err) {
    if (err && err.status === 404) {
      fail(`HEAD (${headOid}) is not an ancestor of ${base} (${baseRemoteOid}) (commit not found on remote)`);
    }
    throw err;
  }
  const ok = (data?.status === 'identical' || data?.status === 'behind') && data?.ahead_by === 0;
  if (!ok) fail(`HEAD (${headOid}) is not an ancestor of ${base} (${baseRemoteOid})`);
}

async function findOpenPr(github, owner, repo, base, branch) {
  const { data } = await github.rest.pulls.list({
    owner, repo, state: 'open', base, head: `${owner}:${branch}`, per_page: 100,
  });
  if (!Array.isArray(data)) fail('expected array from pulls.list');
  const expectedSlug = `${owner}/${repo}`.toLowerCase();
  const pr = data.find((p) =>
    p && p.state === 'open' &&
    p.head?.ref === branch && p.base?.ref === base &&
    p.head?.repo?.full_name?.toLowerCase() === expectedSlug &&
    p.base?.repo?.full_name?.toLowerCase() === expectedSlug
  );
  if (!pr) return null;
  if (!Number.isInteger(pr.number) || pr.number <= 0) fail('invalid PR number from pulls.list');
  if (typeof pr.html_url !== 'string' || !/^https?:\/\//.test(pr.html_url)) fail('invalid PR url from pulls.list');
  if (typeof pr.head?.sha !== 'string' || !HEX_SHA1_RE.test(pr.head.sha)) fail('invalid head.sha from pulls.list');
  return pr;
}

function emitOutputs(core, op, branch, pr) {
  core.setOutput('pull-request-number', pr ? String(pr.number) : '');
  core.setOutput('pull-request-url', pr ? pr.html_url : '');
  core.setOutput('pull-request-operation', op);
  core.setOutput('branch', branch);
}

async function handleCleanTree({ github, core, owner, repo, cfg, headOid }) {
  if (!cfg.deleteBranch) {
    emitOutputs(core, 'none', cfg.branch, null);
    return;
  }
  const openPr = await findOpenPr(github, owner, repo, cfg.base, cfg.branch);
  if (!openPr) {
    emitOutputs(core, 'none', cfg.branch, null);
    return;
  }
  const baseRemoteOid = await getBranchRef(github, owner, repo, cfg.base);
  if (!baseRemoteOid) fail(`base branch refs/heads/${cfg.base} not found on remote`);
  if (headOid.toLowerCase() !== baseRemoteOid) {
    core.warning(`skipping delete-branch close for PR #${openPr.number}: HEAD (${headOid}) does not match ${cfg.base} (${baseRemoteOid})`);
    emitOutputs(core, 'none', cfg.branch, openPr);
    return;
  }
  const remoteOid = await getBranchRef(github, owner, repo, cfg.branch);
  if (remoteOid) {
    if (remoteOid !== openPr.head.sha.toLowerCase()) {
      fail(`remote branch refs/heads/${cfg.branch} (${remoteOid}) moved since PR #${openPr.number} lookup (${openPr.head.sha})`);
    }
    await github.rest.git.deleteRef({ owner, repo, ref: `heads/${cfg.branch}` });
  }
  await github.rest.pulls.update({ owner, repo, pull_number: openPr.number, state: 'closed' });
  await github.rest.issues.createComment({
    owner, repo, issue_number: openPr.number,
    body: `Closing automatically because no changes remain relative to ${cfg.base}.`,
  });
  emitOutputs(core, 'closed', cfg.branch, openPr);
}

async function publishCommitViaOctokit({ github, owner, repo, cfg, headOid, changes, remoteOid, cwd, env }) {
  const { data: headCommit } = await github.rest.git.getCommit({ owner, repo, commit_sha: headOid });
  const baseTreeSha = headCommit?.tree?.sha;
  if (!HEX_SHA1_RE.test(baseTreeSha ?? '')) fail(`invalid base tree SHA for ${headOid}`);

  const ordered = [
    ...changes.filter((c) => c.status === 'D'),
    ...changes.filter((c) => c.status !== 'D'),
  ];
  const tree = [];
  for (const c of ordered) {
    if (c.status === 'D') {
      if (!BLOB_MODES.has(c.oldMode)) fail(`unsupported deleted mode ${c.oldMode} for ${c.path}`);
      tree.push({ path: c.path, mode: c.oldMode, type: 'blob', sha: null });
      continue;
    }
    if (!BLOB_MODES.has(c.newMode)) fail(`unsupported mode ${c.newMode} for ${c.path}`);
    const contentBuf = gitExec(['cat-file', 'blob', c.newSha], {
      cwd, env, encoding: 'buffer', maxBuffer: MAX_BLOB_BYTES,
    }).stdout;
    const { data: blob } = await github.rest.git.createBlob({
      owner, repo, content: contentBuf.toString('base64'), encoding: 'base64',
    });
    if (!HEX_SHA1_RE.test(blob?.sha ?? '')) fail(`invalid blob SHA from git.createBlob for ${c.path}`);
    tree.push({ path: c.path, mode: c.newMode, type: 'blob', sha: blob.sha });
  }

  const { data: newTree } = await github.rest.git.createTree({ owner, repo, base_tree: baseTreeSha, tree });
  if (!HEX_SHA1_RE.test(newTree?.sha ?? '')) fail('invalid tree SHA from git.createTree');
  const { data: newCommit } = await github.rest.git.createCommit({
    owner, repo, message: cfg.commitMessage, tree: newTree.sha, parents: [headOid],
  });
  if (!HEX_SHA1_RE.test(newCommit?.sha ?? '')) fail('invalid commit SHA from git.createCommit');
  if (remoteOid) {
    await github.rest.git.updateRef({ owner, repo, ref: `heads/${cfg.branch}`, sha: newCommit.sha, force: true });
  } else {
    await github.rest.git.createRef({ owner, repo, ref: `refs/heads/${cfg.branch}`, sha: newCommit.sha });
  }
}

async function syncPullRequest({ github, core, owner, repo, cfg, openPr, pushed }) {
  if (!openPr) {
    const { data: created } = await github.rest.pulls.create({
      owner, repo, base: cfg.base, head: cfg.branch, title: cfg.title, body: cfg.body,
    });
    if (cfg.labels.length > 0) {
      await github.rest.issues.addLabels({ owner, repo, issue_number: created.number, labels: cfg.labels });
    }
    emitOutputs(core, 'created', cfg.branch, created);
    return;
  }
  const norm = (s) => (s ?? '').replace(/\r\n/g, '\n');
  const metaChanged = (openPr.title ?? '') !== cfg.title || norm(openPr.body) !== norm(cfg.body);
  const existingLabels = new Set((openPr.labels || []).map((l) => (l?.name ?? '').toLowerCase()));
  const missingLabels = cfg.labels.filter((l) => !existingLabels.has(l.toLowerCase()));

  if (metaChanged) {
    await github.rest.pulls.update({ owner, repo, pull_number: openPr.number, title: cfg.title, body: cfg.body });
  }
  if (missingLabels.length > 0) {
    await github.rest.issues.addLabels({ owner, repo, issue_number: openPr.number, labels: missingLabels });
  }
  emitOutputs(core, pushed || metaChanged || missingLabels.length > 0 ? 'updated' : 'none', cfg.branch, openPr);
}

async function openPr({ github, context, core, env = process.env, cwd = process.cwd() }) {
  if (env === process.env) {
    for (const k of SECRET_ENV_KEYS) delete process.env[k];
  }
  const owner = context?.repo?.owner ?? '';
  const repo = context?.repo?.repo ?? '';
  if (!isSafeSeg(owner) || !isSafeSeg(repo)) fail('invalid context.repo owner/repo');

  const cfg = parseInputs(env, cwd);
  const localBranch = gitExec(['symbolic-ref', '--quiet', '--short', 'HEAD'], { cwd, env, allowExitCodes: [0, 1] }).stdout.trim();
  if (localBranch && localBranch !== cfg.base) {
    fail(`checked-out branch '${localBranch}' does not match base '${cfg.base}'; check out '${cfg.base}' first`);
  }
  const headOid = gitExec(['rev-parse', '--verify', 'HEAD'], { cwd, env }).stdout.trim();
  if (!HEX_SHA1_RE.test(headOid)) fail(`unsupported HEAD OID (expected 40-char SHA-1): ${headOid}`);

  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'open-pr-'));
  try {
    const tmpIndex = path.join(tmpDir, 'index');
    const { changes, expectedTreeOid } = collectLocalChanges({ cwd, env, headOid, tmpIndex, addPaths: cfg.addPaths, core });
    if (changes.length === 0) {
      await handleCleanTree({ github, core, owner, repo, cfg, headOid });
      return;
    }
    await assertHeadAncestorOfBase({ github, owner, repo, base: cfg.base, headOid });
    const openPrObj = await findOpenPr(github, owner, repo, cfg.base, cfg.branch);
    const remoteOid = await getBranchRef(github, owner, repo, cfg.branch);

    let needPush = true;
    if (remoteOid && openPrObj) {
      const { data: rc } = await github.rest.git.getCommit({ owner, repo, commit_sha: remoteOid });
      needPush = !(
        rc?.parents?.length === 1 &&
        rc.parents[0]?.sha?.toLowerCase() === headOid.toLowerCase() &&
        rc.tree?.sha?.toLowerCase() === expectedTreeOid.toLowerCase()
      );
    }
    if (needPush) {
      await publishCommitViaOctokit({ github, owner, repo, cfg, headOid, changes, remoteOid, cwd, env });
    }
    await syncPullRequest({ github, core, owner, repo, cfg, openPr: openPrObj, pushed: needPush });
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

module.exports = openPr;
module.exports._internals = { buildLocalGitEnv, gitExec, parseAddPaths, parseLabels, parseRawDiff };
