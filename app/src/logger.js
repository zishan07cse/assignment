'use strict';

const LEVELS = { debug: 10, info: 20, warn: 30, error: 40 };

function createLogger({ level = 'info', write = (line) => process.stdout.write(line) } = {}) {
  const threshold = LEVELS[level] ?? LEVELS.info;

  function log(lvl, msg, fields = {}) {
    if (LEVELS[lvl] < threshold) return;
    // One JSON object per line on stdout: the 12-factor way, parsed by Alloy.
    write(`${JSON.stringify({ time: new Date().toISOString(), level: lvl, msg, ...fields })}\n`);
  }

  return {
    debug: (m, f) => log('debug', m, f),
    info: (m, f) => log('info', m, f),
    warn: (m, f) => log('warn', m, f),
    error: (m, f) => log('error', m, f),
  };
}

module.exports = { createLogger, LEVELS };
