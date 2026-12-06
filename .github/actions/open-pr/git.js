'use strict';

const { execFileSync } = require('node:child_process');
const fs = require('node:fs');
const path = require('node:path');

const SAFE_ENV_KEYS = [
  'PATH', 'HOME', 'USER', 'TMPDIR', 'TEMP', 'TMP', 'LANG', 'LC_ALL',
  'SystemRoot', 'HTTP_PROXY', 'HTTPS_PROXY', 'NO_PROXY',
  'http_proxy', 'https_proxy', 'no_proxy',
  'SSL_CERT_FILE', 'NODE_EXTRA_CA_CERTS',
];
const REPO_SEG_RE = /^[A-Za-z0-9._-]+$/;
const HEX_OID_RE = /^[0-9a-fA-F]{40}$|^[0-9a-fA-F]{64}$/;
const URL_FORBIDDEN_RE = /[\x00-\x20\x7f\\?#]/;
const NET_CFG_RE = '^(http(\\..+)?\\.(extraheader|sslverify|proxy)|credential(\\..+)?\\.helper|remote\\.origin\\.proxy)$';

const hasLineBreak = (s) => /[\r\n]/.test(s);
const isSafeSeg = (s) => Boolean(s) && s !== '.' && s !== '..' && REPO_SEG_RE.test(s);

function fail(msg) {
  throw new Error(`open-pr: ${msg}`);
}

function buildGitEnv(env, { token, indexFile, author, remoteUrls = [], extraConfig = [], allowLocalRemote = false } = {}) {
  const out = { GIT_TERMINAL_PROMPT: '0' };
  for (const key of SAFE_ENV_KEYS) {
    if (env[key] !== undefined) out[key] = env[key];
  }
  const cfg = [
    ['core.hooksPath', '/dev/null'],
    ['core.fsmonitor', 'false'],
    ['core.sshCommand', 'false'],
    ['core.askPass', ''],
    ['protocol.allow', 'never'],
    allowLocalRemote ? ['protocol.file.allow', 'always'] : ['protocol.https.allow', 'always'],
    ...extraConfig,
  ];
  if (token && !allowLocalRemote) {
    const basic = Buffer.from(`x-access-token:${token}`, 'utf8').toString('base64');
    cfg.push(
      ['credential.helper', ''],
      ['http.sslVerify', 'true'],
      ['http.extraheader', ''],
      ['http.https://github.com/.extraheader', ''],
      ['http.https://github.com/.extraheader', `AUTHORIZATION: basic ${basic}`],
    );
    for (const u of remoteUrls) {
      cfg.push(
        [`http.${u}.sslVerify`, 'true'],
        [`http.${u}.extraheader`, ''],
        [`http.${u}.extraheader`, `AUTHORIZATION: basic ${basic}`],
      );
    }
  }
  out.GIT_CONFIG_COUNT = String(cfg.length);
  cfg.forEach(([k, v], i) => {
    out[`GIT_CONFIG_KEY_${i}`] = k;
    out[`GIT_CONFIG_VALUE_${i}`] = v;
  });
  if (indexFile) out.GIT_INDEX_FILE = indexFile;
  if (author) {
    out.GIT_AUTHOR_NAME = author.name;
    out.GIT_AUTHOR_EMAIL = author.email;
    out.GIT_COMMITTER_NAME = author.name;
    out.GIT_COMMITTER_EMAIL = author.email;
  }
  return out;
}

function gitExec(args, opts = {}) {
  const { cwd, env, input, allowExitCodes } = opts;
  try {
    const stdout = execFileSync('git', args, {
      cwd,
      env: buildGitEnv(env, opts),
      input,
      encoding: 'utf8',
      stdio: ['pipe', 'pipe', 'pipe'],
      maxBuffer: 16 * 1024 * 1024,
    });
    return { status: 0, stdout, stderr: '' };
  } catch (err) {
    if (allowExitCodes && typeof err.status === 'number' && allowExitCodes.includes(err.status)) {
      return { status: err.status, stdout: err.stdout || '', stderr: err.stderr || '' };
    }
    const detail = (err.stderr || err.message || '').trim();
    fail(`git ${args[0]} failed: ${detail}`);
  }
}

function collectNetworkOverrides(cwd, env) {
  const res = gitExec(['config', '--name-only', '--get-regexp', NET_CFG_RE], {
    cwd, env, allowExitCodes: [0, 1],
  });
  const envProxy = env.HTTPS_PROXY || env.https_proxy || env.HTTP_PROXY || env.http_proxy || '';
  const seen = new Set();
  const overrides = [];
  for (const rawKey of res.stdout.split(/\r?\n/)) {
    const key = rawKey.trim();
    if (!key || seen.has(key)) continue;
    seen.add(key);
    if (key.endsWith('.sslverify')) overrides.push([key, 'true']);
    else if (key.endsWith('.proxy')) overrides.push([key, envProxy]);
    else overrides.push([key, '']);
  }
  return overrides;
}

function parseOwnerRepoPath(rawPath) {
  const cleaned = rawPath.replace(/^\//, '').replace(/\/$/, '').replace(/\.git$/, '');
  const parts = cleaned.split('/');
  if (parts.length !== 2 || !isSafeSeg(parts[0]) || !isSafeSeg(parts[1])) {
    fail('invalid owner/repo from origin remote URL');
  }
  return { owner: parts[0], repo: parts[1] };
}

function parseHttpsOrigin(url) {
  let parsed;
  try {
    parsed = new URL(url);
  } catch {
    fail('invalid origin remote URL');
  }
  if (parsed.protocol !== 'https:') {
    fail('unsupported origin URL scheme; use https://github.com/...');
  }
  const rest = url.slice(url.indexOf('://') + 3);
  const slashIdx = rest.indexOf('/');
  const authority = slashIdx === -1 ? rest : rest.slice(0, slashIdx);
  const rawPath = slashIdx === -1 ? '' : rest.slice(slashIdx);
  if ((authority.match(/@/g) || []).length > 1 || authority.startsWith('@')) {
    fail('invalid authority in origin remote URL');
  }
  if (parsed.password || (authority.includes('@') && authority.slice(0, authority.indexOf('@')).includes(':'))) {
    fail('origin remote URL must not contain embedded password');
  }
  if (parsed.hostname.toLowerCase() !== 'github.com') {
    fail(`unsupported non-github.com origin host: ${parsed.hostname}`);
  }
  if (parsed.port && parsed.port !== '443') {
    fail(`unsupported non-default HTTPS port on github.com: ${parsed.port}`);
  }
  if (/(^|\/)\.\.?(\/|$)/.test(rawPath) || rawPath.includes('//')) {
    fail('origin remote URL path must not contain dot segments or empty segments');
  }
  return parseOwnerRepoPath(rawPath);
}

function parseGitHubOriginUrl(rawUrl, { allowLocalRemote = false } = {}) {
  const url = rawUrl.replace(/\r?\n$/, '');
  if (!url) fail('origin remote URL must not be empty');
  if (hasLineBreak(url)) fail('origin remote URL must be a single line');
  if (URL_FORBIDDEN_RE.test(url)) fail('origin remote URL contains forbidden characters');

  if (url.startsWith('file://') || !url.includes('://')) {
    if (!url.includes('://') && url.includes(':') && !url.slice(0, url.indexOf(':')).includes('/')) {
      fail('unsupported SCP-style origin URL; use https://github.com/...');
    }
    if (allowLocalRemote) return null;
    fail('local origin remote URLs are not allowed; use https://github.com/...');
  }
  return parseHttpsOrigin(url);
}

function resolveRepoTarget(context, env, cwd, { allowLocalRemote = false } = {}) {
  const serverUrl = env.GITHUB_SERVER_URL ?? '';
  if (serverUrl && (hasLineBreak(serverUrl) || serverUrl.replace(/\/$/, '').toLowerCase() !== 'https://github.com')) {
    fail(`unsupported GITHUB_SERVER_URL '${serverUrl}'; only https://github.com is supported`);
  }
  const apiUrl = env.GITHUB_API_URL ?? '';
  if (apiUrl && (hasLineBreak(apiUrl) || apiUrl.replace(/\/$/, '').toLowerCase() !== 'https://api.github.com')) {
    fail(`unsupported GITHUB_API_URL '${apiUrl}'; only https://api.github.com is supported`);
  }
  const fetchRaw = gitExec(['remote', 'get-url', '--all', 'origin'], { cwd, env, allowExitCodes: [0, 2, 128] }).stdout;
  const pushRaw = gitExec(['remote', 'get-url', '--push', '--all', 'origin'], { cwd, env, allowExitCodes: [0, 2, 128] }).stdout;
  const fetchSlug = parseGitHubOriginUrl(fetchRaw, { allowLocalRemote });
  const pushSlug = parseGitHubOriginUrl(pushRaw, { allowLocalRemote });
  if (fetchSlug || pushSlug) {
    if (!fetchSlug || !pushSlug ||
        fetchSlug.owner.toLowerCase() !== pushSlug.owner.toLowerCase() ||
        fetchSlug.repo.toLowerCase() !== pushSlug.repo.toLowerCase()) {
      fail('origin fetch and push URLs disagree');
    }
    const remoteUrls = [...new Set([fetchRaw.trim(), pushRaw.trim()])];
    return { ...fetchSlug, remoteUrls, isLocalRemote: false };
  }
  const owner = context?.repo?.owner ?? '';
  const repo = context?.repo?.repo ?? '';
  if (isSafeSeg(owner) && isSafeSeg(repo)) {
    return { owner, repo, remoteUrls: [], isLocalRemote: true };
  }
  fail('could not resolve target repository from origin remote or context.repo');
}

function resolveRemoteHeadOid(ref, netOpts) {
  const { stdout } = gitExec(['ls-remote', '--heads', 'origin', `refs/heads/${ref}`], netOpts);
  const target = `refs/heads/${ref}`;
  const matches = stdout.split(/\r?\n/).filter(Boolean).map((l) => l.split('\t')).filter((p) => p[1] === target);
  if (matches.length === 0) return '';
  if (matches.length > 1) fail(`unexpected multiple ls-remote matches for ${target}`);
  const oid = matches[0][0];
  if (!HEX_OID_RE.test(oid)) fail(`unexpected ls-remote OID for ${target}`);
  return oid.toLowerCase();
}

function stageIntoTempIndex({ cwd, env, baseHeadOid, tmpIndex, addPaths, core }) {
  gitExec(['read-tree', baseHeadOid], { cwd, env, indexFile: tmpIndex });
  if (addPaths.length > 0) {
    const existing = [];
    for (const p of addPaths) {
      let onDisk = false;
      try {
        fs.lstatSync(path.resolve(cwd, p));
        onDisk = true;
      } catch {
        onDisk = false;
      }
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
  return gitExec(['diff-index', '--cached', '--quiet', baseHeadOid], {
    cwd, env, indexFile: tmpIndex, allowExitCodes: [0, 1],
  }).status;
}

function shouldPushUpdate({ cwd, env, cfg, netOpts, remoteOid, openPr, commitOid, treeOid, baseHeadOid }) {
  if (!remoteOid || !openPr) return true;
  const isShallow = gitExec(['rev-parse', '--is-shallow-repository'], { cwd, env }).stdout.trim() === 'true';
  const fetchArgs = isShallow
    ? ['fetch', '--no-tags', '--depth=2', 'origin', `refs/heads/${cfg.branch}`]
    : ['fetch', '--no-tags', 'origin', `refs/heads/${cfg.branch}`];
  gitExec(fetchArgs, netOpts);
  const fetchedOid = gitExec(['rev-parse', 'FETCH_HEAD'], { cwd, env }).stdout.trim().toLowerCase();
  if (fetchedOid !== remoteOid) {
    fail(`remote branch refs/heads/${cfg.branch} moved concurrently during fetch`);
  }

  const p1 = gitExec(['rev-parse', '--verify', `${remoteOid}^`], { cwd, env, allowExitCodes: [0, 128] });
  const p2 = gitExec(['rev-parse', '--verify', `${remoteOid}^2`], { cwd, env, allowExitCodes: [0, 128] });
  if (p1.status !== 0 || p2.status === 0) return true;
  const remoteParent = p1.stdout.trim();

  if (cfg.addPaths.length > 0) {
    const tipDiff = gitExec(['diff-tree', '--quiet', '-r', remoteOid, commitOid, '--', ...cfg.addPaths], { cwd, env, allowExitCodes: [0, 1] }).status;
    const baseDiff = gitExec(['diff-tree', '--quiet', '-r', remoteParent, baseHeadOid, '--', ...cfg.addPaths], { cwd, env, allowExitCodes: [0, 1] }).status;
    if (tipDiff !== 0 || baseDiff !== 0) return true;
    const remotePaths = gitExec(['diff-tree', '--no-commit-id', '--no-renames', '--name-only', '-r', '-z', remoteParent, remoteOid], { cwd, env }).stdout;
    const newPaths = gitExec(['diff-tree', '--no-commit-id', '--no-renames', '--name-only', '-r', '-z', baseHeadOid, commitOid], { cwd, env }).stdout;
    return remotePaths !== newPaths;
  }
  const remoteTree = gitExec(['rev-parse', `${remoteOid}^{tree}`], { cwd, env }).stdout.trim();
  const remoteParentTree = gitExec(['rev-parse', `${remoteParent}^{tree}`], { cwd, env }).stdout.trim();
  const baseHeadTree = gitExec(['rev-parse', `${baseHeadOid}^{tree}`], { cwd, env }).stdout.trim();
  return remoteTree !== treeOid || remoteParentTree !== baseHeadTree;
}

module.exports = {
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
};
