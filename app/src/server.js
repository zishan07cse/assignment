'use strict';

const { loadConfig } = require('./config');
const { createLogger } = require('./logger');
const { createApp } = require('./app');

const config = loadConfig();
const logger = createLogger({ level: config.logLevel });
const { server, state } = createApp({ config, logger });

server.listen(config.port, '0.0.0.0', () => {
  logger.info('server started', {
    port: config.port,
    environment: config.environment,
    version: config.version,
  });
});

let stopping = false;
function shutdown(signal) {
  if (stopping) return;
  stopping = true;
  logger.info('shutdown initiated', { signal });
  state.shuttingDown = true; // /health now returns 503

  // Hard stop if connections refuse to drain.
  const timer = setTimeout(() => {
    logger.error('graceful shutdown timed out, forcing exit');
    process.exit(1);
  }, config.shutdownTimeoutMs);
  timer.unref();

  server.close((err) => {
    if (err) {
      logger.error('error during shutdown', { error: err.message });
      process.exit(1);
    }
    logger.info('shutdown complete');
    process.exit(0);
  });
  server.closeIdleConnections();
}

process.on('SIGTERM', () => shutdown('SIGTERM'));
process.on('SIGINT', () => shutdown('SIGINT'));
