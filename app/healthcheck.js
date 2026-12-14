'use strict';

// Used by Docker HEALTHCHECK: distroless has no curl/wget/shell, so we use node itself.
const http = require('node:http');

const port = process.env.PORT || '8080';
const req = http.get({ host: '127.0.0.1', port, path: '/health', timeout: 2000 }, (res) => {
  process.exit(res.statusCode === 200 ? 0 : 1);
});
req.on('timeout', () => req.destroy());
req.on('error', () => process.exit(1));
