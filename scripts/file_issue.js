// SPDX-License-Identifier: Apache-2.0
const fs = require('fs');
const path = require('path');

function readFirstNonEmpty(paths) {
  for (const filePath of paths) {
    try {
      if (fs.existsSync(filePath)) {
        const content = fs.readFileSync(filePath, 'utf8').trim();
        if (content) return content;
      }
    } catch (_) {}
  }
  return '';
}

module.exports = async ({ github, context, core }) => {
  const isPR = context.eventName === 'pull_request';
  const bpfBaseCommit = (process.env.BPF_BASE_COMMIT || process.env.BPF_COMMIT || '').trim();
  const repoCommit = context.sha;
  const kernelCommitDisplay = bpfBaseCommit || `unknown (repo commit: ${repoCommit})`;
  const commit12 = (bpfBaseCommit || repoCommit).slice(0, 12);

  const logsDir = process.env.FAILURE_LOGS_DIR || '';
  const buildFailed = process.env.BUILD_STATUS === 'failure';
  const progsFailed = process.env.TEST_PROGS_STATUS === 'failure';
  const verifierFailed = process.env.TEST_VERIFIER_STATUS === 'failure';

  const sections = [];
  const failedTestcases = [];

  if (logsDir && fs.existsSync(logsDir)) {
    const entries = fs.readdirSync(logsDir, { withFileTypes: true }).filter((d) => d.isDirectory());

    // Collect failed test_progs shards in numeric order.
    const shardDirs = entries
      .map((d) => {
        const m = d.name.match(/^logs-test-progs-shard-(\d+)$/);
        return m ? { num: Number(m[1]), dir: path.join(logsDir, d.name) } : null;
      })
      .filter(Boolean)
      .sort((a, b) => a.num - b.num);

    if (progsFailed || shardDirs.length > 0 ||
        readFirstNonEmpty([path.join(logsDir, 'test_progs_errors.txt'), path.join(logsDir, 'test_progs.stdout')])) {
      failedTestcases.push('test_progs');
      if (shardDirs.length > 0) {
        for (const shard of shardDirs) {
          const content = readFirstNonEmpty([
            path.join(shard.dir, 'test_progs_errors.txt'),
            path.join(shard.dir, 'test_progs.stdout'),
          ]);
          if (content) {
            sections.push(`=== test_progs shard ${shard.num} ===\n${content}`);
          }
        }
      } else {
        // actions/download-artifact flattens into logsDir directly when only 1 artifact matches.
        const content = readFirstNonEmpty([
          path.join(logsDir, 'test_progs_errors.txt'),
          path.join(logsDir, 'test_progs.stdout'),
        ]);
        if (content) {
          sections.push(content);
        }
      }
    }

    const verifierDir = path.join(logsDir, 'logs-test-verifier');
    if (verifierFailed || fs.existsSync(verifierDir) ||
        readFirstNonEmpty([path.join(logsDir, 'test_verifier_errors.txt'), path.join(logsDir, 'test_verifier.stdout')])) {
      failedTestcases.push('test_verifier');
      const content = readFirstNonEmpty([
        path.join(verifierDir, 'test_verifier_errors.txt'),
        path.join(verifierDir, 'test_verifier.stdout'),
        path.join(logsDir, 'test_verifier_errors.txt'),
        path.join(logsDir, 'test_verifier.stdout'),
      ]);
      if (content) {
        sections.push(sections.length > 0 ? `=== test_verifier ===\n${content}` : content);
      }
    }

    const buildDir = path.join(logsDir, 'logs-build');
    if (buildFailed || (failedTestcases.length === 0 && (fs.existsSync(buildDir) ||
        readFirstNonEmpty([path.join(logsDir, 'build.stdout'), path.join(logsDir, 'setup.stdout')])))) {
      if (failedTestcases.length === 0) failedTestcases.push('other');
      const content = readFirstNonEmpty([
        path.join(buildDir, 'build.stdout'),
        path.join(buildDir, 'setup.stdout'),
        path.join(logsDir, 'build.stdout'),
        path.join(logsDir, 'setup.stdout'),
      ]);
      if (content) {
        sections.push(sections.length > 0 ? `=== build / setup ===\n${content}` : content);
      }
    }
  } else {
    // Fallback for single-job mode without FAILURE_LOGS_DIR.
    if (progsFailed || readFirstNonEmpty(['test_progs_errors.txt'])) {
      failedTestcases.push('test_progs');
      const content = readFirstNonEmpty(['test_progs_errors.txt', 'test_progs.stdout']);
      if (content) sections.push(content);
    }
    if (verifierFailed || readFirstNonEmpty(['test_verifier_errors.txt'])) {
      failedTestcases.push('test_verifier');
      const content = readFirstNonEmpty(['test_verifier_errors.txt', 'test_verifier.stdout']);
      if (content) sections.push(content);
    }
    if (failedTestcases.length === 0) {
      failedTestcases.push('other');
      const content = readFirstNonEmpty(['build.stdout', 'setup.stdout']);
      if (content) sections.push(content);
    }
  }

  const labels = failedTestcases.length > 0 ? failedTestcases : ['other'];
  const testcaseLabel = labels.join(', ');
  let errorLogs = sections.join('\n\n').trim() || '(No error logs captured)';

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
    `- **Testcase:** ${testcaseLabel}`,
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

    const { data: issue } = await github.rest.issues.create({
      ...context.repo,
      title,
      body,
      labels,
    });
    core.info(`Created issue #${issue.number} with labels [${labels.join(', ')}]: ${title}`);
  }
};
