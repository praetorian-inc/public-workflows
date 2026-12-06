'use strict';

const fs = require('node:fs');
const os = require('node:os');
const path = require('node:path');

const {
  HEX_OID_RE,
  hasLineBreak,
  fail,
  buildGitEnv,
  collectNetworkOverrides,
  gitExec,
  parseGitHubOriginUrl,
  resolveRepoTarget,
  resolveRemoteHeadOid,
  stageIntoTempIndex,
  shouldPushUpdate,
} = require('./git.js');

const SECRET_ENV_KEYS = [
  'OPEN_PR_TOKEN', 'INPUT_GITHUB-TOKEN', 'GH_TOKEN', 'GITHUB_TOKEN',
  'GH_ENTERPRISE_TOKEN', 'GITHUB_ENTERPRISE_TOKEN',
];
const CTRL_RE = /[\x00-\x1f\x7f]/;

function validateBranch(field, value, cwd, env) {
  if (!value) fail(`${field} must not be empty`);
  if (hasLineBreak(value)) fail(`${field} must be a single line`);
  if (value.startsWith('-')) fail(`${field} must not start with '-'`);
  if (value.startsWith('refs/')) fail(`${field} must not start with 'refs/'`);
  const res = gitExec(['check-ref-format', `refs/heads/${value}`], { cwd, env, allowExitCodes: [0, 1] });
  if (res.status !== 0) fail(`${field} is not a valid git branch name: ${value}`);
}

function validateBool(field, raw) {
  if (raw === 'true') return true;
  if (raw === 'false') return false;
  fail(`${field} must be 'true' or 'false'`);
}

function validateSingleLine(field, value) {
  if (!value.trim()) fail(`${field} must not be empty`);
  if (hasLineBreak(value)) fail(`${field} must be a single line`);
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
    if (/(^|\/)\.\.(\/|$)/.test(line)) fail(`add-paths entry must not contain '..' component: ${line}`);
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

function hasSymlinkComponent(realRoot, relPath) {
  let cur = realRoot;
  for (const part of relPath.split(path.sep)) {
    if (!part || part === '.') continue;
    cur = path.join(cur, part);
    if (fs.lstatSync(cur).isSymbolicLink()) return true;
  }
  return false;
}

function findContainedBodyPath(fullPath, allowedRoots) {
  const stat = fs.lstatSync(fullPath);
  if (stat.isSymbolicLink() || !stat.isFile()) return null;
  const realPath = fs.realpathSync(fullPath);
  for (const root of allowedRoots) {
    let realRoot;
    try { realRoot = fs.realpathSync(root); } catch { continue; }
    if (!realPath.startsWith(`${realRoot}${path.sep}`)) continue;
    const resolvedRoot = path.resolve(root);
    const base = fullPath.startsWith(`${resolvedRoot}${path.sep}`) ? resolvedRoot
      : (fullPath.startsWith(`${realRoot}${path.sep}`) ? realRoot : null);
    if (!base) continue;
    const rel = path.relative(base, fullPath);
    if (!rel.startsWith('..') && !path.isAbsolute(rel) && !hasSymlinkComponent(realRoot, rel)) {
      return realPath;
    }
  }
  return null;
}

function resolveBody(rawBody, bodyFile, cwd, env) {
  if (rawBody && bodyFile) fail('body and body-file are mutually exclusive');
  if (!bodyFile) return rawBody;
  if (hasLineBreak(bodyFile)) fail('body-file must be a single line');
  if (bodyFile === '-') fail("body-file must not be '-'");
  if (/(^|[\\/])\.\.([\\/]|$)/.test(bodyFile)) {
    fail(`body-file must not contain '..' component: ${bodyFile}`);
  }
  const allowedRoots = env.RUNNER_TEMP ? [cwd, env.RUNNER_TEMP] : [cwd];
  const fullPath = path.resolve(cwd, bodyFile);
  let realPath;
  try {
    realPath = findContainedBodyPath(fullPath, allowedRoots);
  } catch {
    realPath = null;
  }
  if (!realPath) {
    fail(`body-file must be a readable non-symlink regular file inside workspace or RUNNER_TEMP: ${bodyFile}`);
  }
  try {
    return fs.readFileSync(realPath, 'utf8');
  } catch {
    fail(`body-file must be a readable non-symlink regular file inside workspace or RUNNER_TEMP: ${bodyFile}`);
  }
}

function parseInputs(env, token, cwd, nowSec) {
  if (!token) fail('token must not be empty');
  if (hasLineBreak(token)) fail('token must be a single line');
  const base = env.OPEN_PR_BASE ?? 'main';
  const rawBranch = env.OPEN_PR_BRANCH ?? '';
  const branchSuffix = env.OPEN_PR_BRANCH_SUFFIX ?? '';
  validateBranch('base', base, cwd, env);
  validateBranch('branch', rawBranch, cwd, env);
  if (branchSuffix !== '' && branchSuffix !== 'timestamp') {
    fail("branch-suffix must be '' or 'timestamp'");
  }
  const branch = branchSuffix === 'timestamp' ? `${rawBranch}-${nowSec}` : rawBranch;
  if (branchSuffix) validateBranch('branch', branch, cwd, env);
  if (branch === base) fail(`branch must not equal base (${base})`);

  const commitMessage = env.OPEN_PR_COMMIT_MESSAGE ?? '';
  if (!commitMessage.trim()) fail('commit-message must not be empty');
  const title = env.OPEN_PR_TITLE ?? '';
  const authorName = env.OPEN_PR_AUTHOR_NAME ?? 'github-actions[bot]';
  const authorEmail = env.OPEN_PR_AUTHOR_EMAIL ?? '41898282+github-actions[bot]@users.noreply.github.com';
  validateSingleLine('title', title);
  validateSingleLine('author-name', authorName);
  validateSingleLine('author-email', authorEmail);

  return {
    token,
    base,
    branch,
    branchSuffix,
    addPaths: parseAddPaths(env.OPEN_PR_ADD_PATHS ?? ''),
    commitMessage,
    title,
    body: resolveBody(env.OPEN_PR_BODY ?? '', env.OPEN_PR_BODY_FILE ?? '', cwd, env),
    labels: parseLabels(env.OPEN_PR_LABELS ?? ''),
    draft: validateBool('draft', env.OPEN_PR_DRAFT ?? 'false'),
    deleteBranch: validateBool('delete-branch', env.OPEN_PR_DELETE_BRANCH ?? 'false'),
    author: { name: authorName, email: authorEmail },
  };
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
  if (typeof pr.head?.sha !== 'string' || !HEX_OID_RE.test(pr.head.sha)) fail('invalid head.sha from pulls.list');
  return pr;
}

function emitOutputs(core, op, branch, pr) {
  core.setOutput('pull-request-number', pr ? String(pr.number) : '');
  core.setOutput('pull-request-url', pr ? pr.html_url : '');
  core.setOutput('pull-request-operation', op);
  core.setOutput('branch', branch);
}

async function handleCleanTree({ github, core, owner, repo, cfg, baseHeadOid, netOpts }) {
  if (!cfg.deleteBranch || cfg.branchSuffix) {
    emitOutputs(core, 'none', cfg.branch, null);
    return;
  }
  const openPr = await findOpenPr(github, owner, repo, cfg.base, cfg.branch);
  if (!openPr) {
    emitOutputs(core, 'none', cfg.branch, null);
    return;
  }
  const baseRemoteOid = resolveRemoteHeadOid(cfg.base, netOpts);
  if (!baseRemoteOid) fail(`base branch refs/heads/${cfg.base} not found on origin`);
  if (baseHeadOid.toLowerCase() !== baseRemoteOid) {
    core.warning(`skipping delete-branch close for PR #${openPr.number}: HEAD (${baseHeadOid}) does not match origin/${cfg.base} (${baseRemoteOid})`);
    emitOutputs(core, 'none', cfg.branch, openPr);
    return;
  }
  const closeRemoteOid = resolveRemoteHeadOid(cfg.branch, netOpts);
  if (closeRemoteOid) {
    if (closeRemoteOid !== openPr.head.sha.toLowerCase()) {
      fail(`remote branch refs/heads/${cfg.branch} (${closeRemoteOid}) moved since PR #${openPr.number} lookup (${openPr.head.sha})`);
    }
    gitExec(
      ['push', '--no-verify', `--force-with-lease=refs/heads/${cfg.branch}:${openPr.head.sha.toLowerCase()}`, 'origin', `:refs/heads/${cfg.branch}`],
      netOpts,
    );
  }
  await github.rest.pulls.update({ owner, repo, pull_number: openPr.number, state: 'closed' });
  await github.rest.issues.createComment({
    owner, repo, issue_number: openPr.number,
    body: `Closing automatically because no changes remain relative to ${cfg.base}.`,
  });
  emitOutputs(core, 'closed', cfg.branch, openPr);
}

async function syncPullRequest({ github, core, owner, repo, cfg, openPr, pushed }) {
  if (!openPr) {
    const { data: created } = await github.rest.pulls.create({
      owner, repo, base: cfg.base, head: cfg.branch,
      title: cfg.title, body: cfg.body, draft: cfg.draft,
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

function buildNetOpts(cwd, env, token, target) {
  if (target.isLocalRemote) {
    return { cwd, env, allowLocalRemote: true };
  }
  return {
    cwd,
    env,
    token,
    remoteUrls: target.remoteUrls,
    extraConfig: collectNetworkOverrides(cwd, env),
    allowLocalRemote: false,
  };
}

async function assertHeadAncestorOfBase({ github, owner, repo, cfg, baseHeadOid, netOpts }) {
  const baseRemoteOid = resolveRemoteHeadOid(cfg.base, netOpts);
  if (!baseRemoteOid) fail(`base branch refs/heads/${cfg.base} not found on origin`);
  if (baseHeadOid.toLowerCase() === baseRemoteOid) return;
  let data;
  try {
    ({ data } = await github.rest.repos.compareCommitsWithBasehead({
      owner, repo, basehead: `${baseRemoteOid}...${baseHeadOid}`, per_page: 1,
    }));
  } catch (err) {
    if (err && err.status === 404) {
      fail(`HEAD (${baseHeadOid}) is not an ancestor of origin/${cfg.base} (${baseRemoteOid}) (commit not found on origin)`);
    }
    throw err;
  }
  const ok = (data?.status === 'identical' || data?.status === 'behind') && data?.ahead_by === 0;
  if (!ok) {
    fail(`HEAD (${baseHeadOid}) is not an ancestor of origin/${cfg.base} (${baseRemoteOid})`);
  }
}

function createCommitAndPush({ cwd, env, cfg, netOpts, tmpIndex, baseHeadOid, openPrObj }) {
  const treeOid = gitExec(['write-tree'], { cwd, env, indexFile: tmpIndex }).stdout.trim();
  const commitMsg = cfg.commitMessage.endsWith('\n') ? cfg.commitMessage : `${cfg.commitMessage}\n`;
  const commitOid = gitExec(
    ['-c', 'commit.gpgsign=false', 'commit-tree', treeOid, '-p', baseHeadOid],
    { cwd, env, author: cfg.author, input: commitMsg },
  ).stdout.trim();
  const remoteOid = resolveRemoteHeadOid(cfg.branch, netOpts);
  const needPush = shouldPushUpdate({ cwd, env, cfg, netOpts, remoteOid, openPr: openPrObj, commitOid, treeOid, baseHeadOid });
  if (needPush) {
    gitExec(
      ['push', '--no-verify', `--force-with-lease=refs/heads/${cfg.branch}:${remoteOid}`, 'origin', `${commitOid}:refs/heads/${cfg.branch}`],
      netOpts,
    );
  }
  return needPush;
}

async function openPr({
  github, context, core,
  env = process.env, cwd = process.cwd(),
  nowSec = Math.floor(Date.now() / 1000),
  allowLocalRemote = false,
}) {
  const token = env.OPEN_PR_TOKEN ?? env['INPUT_GITHUB-TOKEN'] ?? '';
  if (token && typeof core.setSecret === 'function') {
    core.setSecret(token);
    core.setSecret(Buffer.from(`x-access-token:${token}`, 'utf8').toString('base64'));
  }
  if (env === process.env) {
    for (const k of SECRET_ENV_KEYS) delete process.env[k];
  }
  const cfg = parseInputs(env, token, cwd, nowSec);
  const target = resolveRepoTarget(context, env, cwd, { allowLocalRemote });
  const { owner, repo } = target;
  const netOpts = buildNetOpts(cwd, env, cfg.token, target);

  const localBranch = gitExec(['symbolic-ref', '--quiet', '--short', 'HEAD'], { cwd, env, allowExitCodes: [0, 1] }).stdout.trim();
  if (localBranch && localBranch !== cfg.base) {
    fail(`checked-out branch '${localBranch}' does not match base '${cfg.base}'; check out '${cfg.base}' first`);
  }
  const baseHeadOid = gitExec(['rev-parse', '--verify', 'HEAD'], { cwd, env }).stdout.trim();
  const tmpDir = fs.mkdtempSync(path.join(os.tmpdir(), 'open-pr-'));
  try {
    const tmpIndex = path.join(tmpDir, 'index');
    const diffStatus = stageIntoTempIndex({ cwd, env, baseHeadOid, tmpIndex, addPaths: cfg.addPaths, core });
    if (diffStatus === 0) {
      await handleCleanTree({ github, core, owner, repo, cfg, baseHeadOid, netOpts });
      return;
    }
    await assertHeadAncestorOfBase({ github, owner, repo, cfg, baseHeadOid, netOpts });
    const openPrObj = await findOpenPr(github, owner, repo, cfg.base, cfg.branch);
    const pushed = createCommitAndPush({ cwd, env, cfg, netOpts, tmpIndex, baseHeadOid, openPrObj });
    await syncPullRequest({ github, core, owner, repo, cfg, openPr: openPrObj, pushed });
  } finally {
    fs.rmSync(tmpDir, { recursive: true, force: true });
  }
}

module.exports = openPr;
module.exports._internals = { parseGitHubOriginUrl, parseAddPaths, parseLabels, buildGitEnv, collectNetworkOverrides };
