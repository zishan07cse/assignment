'use strict';

const pkg = require('../package.json');

function loadConfig(env = process.env) {
  const port = Number.parseInt(env.PORT ?? '8080', 10);
  if (!Number.isInteger(port) || port < 1 || port > 65535) {
    throw new Error(`Invalid PORT: ${env.PORT}`);
  }
  return {
    port,
    logLevel: (env.LOG_LEVEL ?? 'info').toLowerCase(),
    environment: env.APP_ENV ?? 'development',
    version: env.APP_VERSION || pkg.version,
    // Fault injection endpoint used only to demo alerts/dashboards. Off by default.
    enableFaultEndpoint: env.ENABLE_FAULT_ENDPOINT === 'true',
    shutdownTimeoutMs: Number.parseInt(env.SHUTDOWN_TIMEOUT_MS ?? '10000', 10),
  };
}

module.exports = { loadConfig };
