// SPDX-License-Identifier: Apache-2.0
const fs = require('fs');

module.exports = async ({ github, context, core }) => {
  const isPR = context.eventName === 'pull_request';
  const bpfBaseCommit = (process.env.BPF_BASE_COMMIT || process.env.BPF_COMMIT || '').trim();
  const repoCommit = context.sha;
  const kernelCommitDisplay = bpfBaseCommit || `unknown (repo commit: ${repoCommit})`;
  const commit12 = (bpfBaseCommit || repoCommit).slice(0, 12);

  // Determine failed testcase: only test_progs and test_verifier are specific, others become 'other'
  let testcase = '';
  if (process.env.TEST_PROGS_STATUS === 'failure') {
    testcase = 'test_progs';
  } else if (process.env.TEST_VERIFIER_STATUS === 'failure') {
    testcase = 'test_verifier';
  } else if (fs.existsSync('test_progs_errors.txt') && fs.readFileSync('test_progs_errors.txt', 'utf8').trim()) {
    testcase = 'test_progs';
  } else if (fs.existsSync('test_verifier_errors.txt') && fs.readFileSync('test_verifier_errors.txt', 'utf8').trim()) {
    testcase = 'test_verifier';
  } else {
    testcase = 'other';
  }

  // Extract error logs
  let errorLogs = '';
  if (testcase === 'test_progs') {
    if (fs.existsSync('test_progs_errors.txt')) {
      errorLogs = fs.readFileSync('test_progs_errors.txt', 'utf8').trim();
    }
    if (!errorLogs && fs.existsSync('test_progs.stdout')) {
      errorLogs = fs.readFileSync('test_progs.stdout', 'utf8').trim();
    }
  } else if (testcase === 'test_verifier') {
    if (fs.existsSync('test_verifier_errors.txt')) {
      errorLogs = fs.readFileSync('test_verifier_errors.txt', 'utf8').trim();
    }
    if (!errorLogs && fs.existsSync('test_verifier.stdout')) {
      errorLogs = fs.readFileSync('test_verifier.stdout', 'utf8').trim();
    }
  } else {
    // For 'other': use the first non-empty log; the size guard below
    // keeps the tail.
    for (const file of ['build.stdout', 'setup.stdout']) {
      try {
        if (fs.existsSync(file)) {
          const content = fs.readFileSync(file, 'utf8').trim();
          if (content) {
            errorLogs = content;
            break;
          }
        }
      } catch (_) {}
    }
  }

  // Guard against GitHub issue/comment character limit (65536 chars).
  // Keep the tail: the actual error and the test summary sit at the end,
  // while the head is usually boot/compile noise.
  if (errorLogs.length > 60000) {
    errorLogs = '[... earlier logs truncated ...]\n' + errorLogs.slice(-59000);
  }

  // Choose a Markdown fence longer than any backtick run inside errorLogs.
  const backtickRuns = errorLogs.match(/`+/g) || [];
  const maxBackticks = backtickRuns.reduce((max, run) => Math.max(max, run.length), 0);
  const fence = '`'.repeat(Math.max(3, maxBackticks + 1));

  const body = [
    `## riscv64 bpf vmtest failed`,
    ``,
    `- **Testcase:** ${testcase}`,
    `- **Kernel commit:** ${kernelCommitDisplay}`,
    `- **Run:** ${context.serverUrl}/${context.repo.owner}/${context.repo.repo}/actions/runs/${context.runId}`,
    ``,
    `### Error logs`,
    fence,
    errorLogs,
    fence,
  ].join('\n');

  if (isPR) {
    const prNumber = context.payload.pull_request.number;
    await github.rest.issues.createComment({
      ...context.repo,
      issue_number: prNumber,
      body,
    });
    core.info(`Commented failure details on PR #${prNumber}`);
  } else {
    const title = bpfBaseCommit
      ? `Daily failed at commit ${commit12}`
      : `Daily failed at repo commit ${commit12}`;

    const { data: openIssues } = await github.rest.issues.listForRepo({
      ...context.repo,
      state: 'open',
      labels: testcase,
      per_page: 100,
    });
    const existing = openIssues.find((i) => !i.pull_request && i.title === title);

    if (existing) {
      await github.rest.issues.createComment({
        ...context.repo,
        issue_number: existing.number,
        body,
      });
      core.info(`Commented on existing issue #${existing.number}: ${title}`);
    } else {
      const { data: issue } = await github.rest.issues.create({
        ...context.repo,
        title,
        body,
        labels: [testcase],
      });
      core.info(`Created issue #${issue.number} with label [${testcase}]: ${title}`);
    }
  }
};
