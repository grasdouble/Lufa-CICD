import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { test } from 'node:test';
import { URL } from 'node:url';

test('the write-token workflow never runs action code from the pull request checkout', () => {
  const workflow = readFileSync(new URL('../../.github/workflows/dependabot-changeset.yml', import.meta.url), 'utf8');

  assert.doesNotMatch(workflow, /uses:\s+\.\//);
  assert.match(workflow, /uses: grasdouble\/Lufa-CICD\/actions\/setup-node-pnpm@setup-node-pnpm-v1/);
  assert.match(workflow, /uses: grasdouble\/Lufa-CICD\/actions\/dependabot-changeset@dependabot-changeset-v1/);
});
