'use strict';

const {test} = require('node:test');
const assert = require('node:assert/strict');
const {spawnSync} = require('node:child_process');
const path = require('node:path');

test('nav-proxy discovery exports only computeWalkingRoute, binds only GOOGLE_ROUTES_API_KEY, and omits sharp', () => {
  const pkg = require('../package.json');
  assert.equal('sharp' in (pkg.dependencies || {}), false);
  const result = spawnSync(
    process.execPath,
    [
      '-e',
      "const f=require('./'); const e=f.computeWalkingRoute.__endpoint; console.log(JSON.stringify({names:Object.keys(f),secrets:e.secretEnvironmentVariables?.map(v=>v.key),memory:e.availableMemoryMb,concurrency:e.concurrency}));",
    ],
    {
      cwd: path.join(__dirname, '..'),
      env: {
        ...process.env,
        FIREBASE_CONFIG: JSON.stringify({projectId: 'demo-pathguide-nav'}),
      },
      encoding: 'utf8',
    },
  );
  assert.equal(result.status, 0, result.stderr);
  const info = JSON.parse(result.stdout.trim());
  assert.deepEqual(info.names, ['computeWalkingRoute']);
  assert.deepEqual(info.secrets, ['GOOGLE_ROUTES_API_KEY']);
  assert.equal(info.memory, 256);
  assert.equal(info.concurrency, 20);
});
