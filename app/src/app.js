'use strict';

const http = require('node:http');
const { createMetrics } = require('./metrics');

const KNOWN_ROUTES = new Set(['/', '/health', '/metrics', '/boom']);

function createApp({ config, logger }) {
  const metrics = createMetrics({ version: config.version, env: config.environment });
  const state = { shuttingDown: false };

  function send(res, status, body, type = 'application/json') {
    const payload = typeof body === 'string' ? body : JSON.stringify(body);
    res.writeHead(status, { 'Content-Type': type, 'Content-Length': Buffer.byteLength(payload) });
    res.end(payload);
  }

  function handler(req, res) {
    const start = process.hrtime.bigint();
    const path = (req.url || '/').split('?')[0];
    // Unknown paths collapse into one label value so scanners can't blow up cardinality.
    const route = KNOWN_ROUTES.has(path) ? path : 'unmatched';

    res.on('finish', () => {
      const seconds = Number(process.hrtime.bigint() - start) / 1e9;
      metrics.record({ method: req.method, route, status: res.statusCode, seconds });
      // /metrics and /health are polled constantly; log them at debug to keep logs useful.
      const lvl = res.statusCode >= 500 ? 'error' : route === '/metrics' || route === '/health' ? 'debug' : 'info';
      logger[lvl]('request', {
        method: req.method,
        path,
        status: res.statusCode,
        duration_ms: Math.round(seconds * 1000 * 100) / 100,
      });
    });

    if (req.method !== 'GET') return send(res, 405, { error: 'method not allowed' });

    switch (path) {
      case '/':
        return send(res, 200, {
          message: 'Hello from DevOps Task!',
          status: 'running',
          version: config.version,
        });
      case '/health':
        // Flip to 503 on SIGTERM so load balancers / kube stop routing before we close.
        return state.shuttingDown
          ? send(res, 503, { status: 'shutting_down' })
          : send(res, 200, { status: 'ok' });
      case '/metrics':
        return send(res, 200, metrics.render(), 'text/plain; version=0.0.4; charset=utf-8');
      case '/boom':
        if (config.enableFaultEndpoint) return send(res, 500, { error: 'injected failure' });
        return send(res, 404, { error: 'not found' });
      default:
        return send(res, 404, { error: 'not found' });
    }
  }

  const server = http.createServer(handler);
  return { server, state, metrics };
}

module.exports = { createApp };
