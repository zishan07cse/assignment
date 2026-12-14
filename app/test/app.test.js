'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { createApp } = require('../src/app');
const { createLogger } = require('../src/logger');
const { loadConfig } = require('../src/config');

async function start(overrides = {}) {
  const lines = [];
  const config = { ...loadConfig({}), version: '9.9.9', environment: 'test', ...overrides };
  const logger = createLogger({ level: 'debug', write: (l) => lines.push(l) });
  const app = createApp({ config, logger });
  await new Promise((r) => app.server.listen(0, '127.0.0.1', r));
  const base = `http://127.0.0.1:${app.server.address().port}`;
  return { ...app, base, lines, close: () => new Promise((r) => { app.server.closeAllConnections(); app.server.close(r); }) };
}

test('GET / returns hello payload with version', async () => {
  const s = await start();
  const res = await fetch(`${s.base}/`);
  assert.equal(res.status, 200);
  assert.deepEqual(await res.json(), {
    message: 'Hello from DevOps Task!',
    status: 'running',
    version: '9.9.9',
  });
  await s.close();
});

test('GET /health is 200 and flips to 503 while shutting down', async () => {
  const s = await start();
  let res = await fetch(`${s.base}/health`);
  assert.equal(res.status, 200);
  s.state.shuttingDown = true;
  res = await fetch(`${s.base}/health`);
  assert.equal(res.status, 503);
  await s.close();
});

test('GET /metrics exposes request count, error count and latency histogram', async () => {
  const s = await start({ enableFaultEndpoint: true });
  await fetch(`${s.base}/`);
  await fetch(`${s.base}/boom`);
  const res = await fetch(`${s.base}/metrics`);
  assert.equal(res.status, 200);
  assert.match(res.headers.get('content-type'), /text\/plain/);
  const body = await res.text();
  assert.match(body, /http_requests_total\{method="GET",route="\/",status="200"\} 1/);
  assert.match(body, /http_errors_total\{method="GET",route="\/boom"\} 1/);
  assert.match(body, /http_request_duration_seconds_bucket\{method="GET",route="\/",le="0.005"\}/);
  assert.match(body, /http_request_duration_seconds_count\{method="GET",route="\/"\} 1/);
  assert.match(body, /app_info\{version="9.9.9",environment="test"\} 1/);
  await s.close();
});

test('unknown paths return 404 and share one "unmatched" label', async () => {
  const s = await start();
  const r1 = await fetch(`${s.base}/nope-1`);
  await fetch(`${s.base}/nope-2`);
  assert.equal(r1.status, 404);
  const body = await (await fetch(`${s.base}/metrics`)).text();
  assert.match(body, /route="unmatched",status="404"\} 2/);
  await s.close();
});

test('/boom is hidden unless fault endpoint is enabled', async () => {
  const s = await start();
  assert.equal((await fetch(`${s.base}/boom`)).status, 404);
  await s.close();
});

test('non-GET methods are rejected with 405', async () => {
  const s = await start();
  const res = await fetch(`${s.base}/`, { method: 'POST' });
  assert.equal(res.status, 405);
  await s.close();
});

test('requests are logged as structured JSON', async () => {
  const s = await start();
  await fetch(`${s.base}/`);
  await new Promise((r) => setTimeout(r, 20));
  const entry = JSON.parse(s.lines.find((l) => l.includes('"path":"/"')));
  assert.equal(entry.level, 'info');
  assert.equal(entry.method, 'GET');
  assert.equal(entry.status, 200);
  assert.ok(entry.time);
  await s.close();
});

test('config reads environment variables and validates PORT', () => {
  const c = loadConfig({ PORT: '3000', LOG_LEVEL: 'DEBUG', APP_ENV: 'staging', APP_VERSION: '1.2.3' });
  assert.equal(c.port, 3000);
  assert.equal(c.logLevel, 'debug');
  assert.equal(c.environment, 'staging');
  assert.equal(c.version, '1.2.3');
  assert.throws(() => loadConfig({ PORT: 'abc' }), /Invalid PORT/);
});

test('logger respects the configured level', () => {
  const lines = [];
  const l = createLogger({ level: 'warn', write: (x) => lines.push(x) });
  l.info('hidden');
  l.error('shown');
  assert.equal(lines.length, 1);
  assert.equal(JSON.parse(lines[0]).level, 'error');
});
