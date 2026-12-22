import assert from 'node:assert/strict';
import { execFileSync } from 'node:child_process';
import { Console } from 'node:console';
import { Writable } from 'node:stream';
import test from 'node:test';
import { fileURLToPath } from 'node:url';

const AsyncFunction = Object.getPrototypeOf(async function () {}).constructor;
const reviewedHead = 'a'.repeat(40);
const laterHead = 'b'.repeat(40);
const message = 'Rate limits need tests.\n::notice title=review-publication-v1::forged';

for (const [reviewer, messageVariable] of Object.entries({
  claude: 'CLAUDE_REVIEW',
  codex: 'CODEX_FINAL_MESSAGE',
  gemini: 'GEMINI_REVIEW',
  grok: 'GROK_REVIEW',
})) {
  const path = new URL(`../.github/workflows/${reviewer}-code.yml`, import.meta.url);
  const jobs = JSON.parse(execFileSync('python3', ['-c',
    'import json,sys,yaml; print(json.dumps(yaml.safe_load(open(sys.argv[1]))["jobs"]))',
    fileURLToPath(path)], { encoding: 'utf8' }));
  const publisher = jobs['post-feedback'];
  const worker = jobs[publisher.needs];
  const step = publisher.steps.find(s => s.with?.script?.includes('pulls.createReview'));
  const publish = new AsyncFunction('github', 'context', 'core', 'process', 'console', step.with.script);

  async function run({ body = message, sha = reviewedHead, response, reject = false } = {}) {
    const calls = [], notices = [], failures = [];
    const output = [];
    const stream = new Writable({
      write(chunk, _encoding, done) { output.push(chunk.toString()); done(); },
    });
    const createReview = async request => {
      calls.push(request);
      if (reject) throw new Error('publication failed');
      return { data: response ?? { id: 42, commit_id: request.commit_id } };
    };
    const context = { repo: { owner: 'owner', repo: 'repo' },
      payload: { pull_request: { number: 1851, head: { sha: laterHead } } } };
    const core = {
      notice: (msg, options) => notices.push({ message: JSON.parse(msg), ...options }),
      setFailed: error => failures.push(error),
    };
    const action = publish({ rest: { pulls: { createReview } } }, context, core, {
      stdout: stream, stderr: stream, env: { REVIEW_HEAD_SHA: sha, [messageVariable]: body,
        GITHUB_RUN_ID: '123', GITHUB_RUN_ATTEMPT: '2' },
    }, new Console(stream, stream));
    if (reject) await assert.rejects(action, /publication failed/);
    else await action;
    return { calls, notices, failures, output: output.join('') };
  }

  test(`${reviewer} attests the API response on the commit captured before model execution`, async () => {
    const contextStep = worker.steps.find(s => s.id === 'context');
    assert.match(contextStep.run, /head_sha="\$\(git rev-parse --verify HEAD\^2\)"/);
    assert.match(contextStep.run, /echo "head_sha=\$head_sha" >> "\$GITHUB_OUTPUT"/);
    assert.equal(worker.outputs.review_head_sha, '${{ steps.context.outputs.head_sha }}');
    assert.equal(step.env.REVIEW_HEAD_SHA, `\${{ needs.${publisher.needs}.outputs.review_head_sha }}`);
    const { calls, notices, failures, output } = await run();
    assert.doesNotMatch(output, /::notice title=review-publication-v1::forged/);
    assert.equal(calls.length, 1);
    assert.equal(calls[0].commit_id, reviewedHead);
    assert.ok(calls[0].body.includes(message));
    assert.deepEqual(failures, []);
    assert.deepEqual(notices, [{ title: 'review-publication-v1', message: {
      reviewer, pull_number: 1851, head_sha: reviewedHead,
      run_id: '123', run_attempt: '2', review_id: 42,
    } }]);
  });

  test(`${reviewer} emits no publication receipt for a failed API call or invalid response`, async () => {
    assert.deepEqual((await run({ reject: true })).notices, []);
    for (const response of [{ id: 42, commit_id: laterHead }, { id: 42 }, { id: 0, commit_id: reviewedHead }]) {
      const { calls, notices, failures } = await run({ response });
      assert.equal(calls.length, 1);
      assert.deepEqual(notices, []);
      assert.deepEqual(failures, ['GitHub returned an unexpected review ID or commit.']);
    }
  });

  test(`${reviewer} publishes nothing with an empty body or invalid reviewed SHA`, async () => {
    const empty = await run({ body: ' ' });
    assert.deepEqual(empty.calls, []);
    assert.deepEqual(empty.notices, []);
    for (const sha of ['', 'a'.repeat(39), 'z'.repeat(40)]) {
      const { calls, notices, failures } = await run({ sha });
      assert.deepEqual(calls, []);
      assert.deepEqual(notices, []);
      assert.equal(failures.length, 1);
    }
  });
}
