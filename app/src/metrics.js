'use strict';

// Minimal Prometheus text-format registry (zero runtime dependencies keeps the
// image tiny and the attack surface small). Label values are always taken from
// a closed set (known routes, HTTP methods, status classes) to bound cardinality.

const BUCKETS = [0.005, 0.01, 0.025, 0.05, 0.1, 0.25, 0.5, 1, 2.5, 5, 10];

function esc(v) {
  return String(v).replace(/\\/g, '\\\\').replace(/\n/g, '\\n').replace(/"/g, '\\"');
}

function labelStr(labels) {
  const parts = Object.keys(labels).map((k) => `${k}="${esc(labels[k])}"`);
  return parts.length ? `{${parts.join(',')}}` : '';
}

function createMetrics({ version, env }) {
  const requests = new Map(); // key -> {labels, value}
  const errors = new Map();
  const hist = new Map(); // key -> {labels, counts[], sum, count}
  const startTime = Date.now() / 1000;

  const keyOf = (labels) => JSON.stringify(labels);

  function inc(map, labels) {
    const k = keyOf(labels);
    const e = map.get(k) || { labels, value: 0 };
    e.value += 1;
    map.set(k, e);
  }

  function observe(labels, seconds) {
    const k = keyOf(labels);
    let e = hist.get(k);
    if (!e) {
      e = { labels, counts: BUCKETS.map(() => 0), sum: 0, count: 0 };
      hist.set(k, e);
    }
    BUCKETS.forEach((b, i) => {
      if (seconds <= b) e.counts[i] += 1;
    });
    e.sum += seconds;
    e.count += 1;
  }

  function record({ method, route, status, seconds }) {
    inc(requests, { method, route, status: String(status) });
    if (status >= 500) inc(errors, { method, route });
    observe({ method, route }, seconds);
  }

  function render() {
    const out = [];
    out.push('# HELP app_info Static application info.');
    out.push('# TYPE app_info gauge');
    out.push(`app_info${labelStr({ version, environment: env })} 1`);

    out.push('# HELP app_start_time_seconds Unix start time of the process.');
    out.push('# TYPE app_start_time_seconds gauge');
    out.push(`app_start_time_seconds ${startTime}`);

    out.push('# HELP http_requests_total Total HTTP requests.');
    out.push('# TYPE http_requests_total counter');
    for (const { labels, value } of requests.values()) {
      out.push(`http_requests_total${labelStr(labels)} ${value}`);
    }

    out.push('# HELP http_errors_total Total HTTP responses with status >= 500.');
    out.push('# TYPE http_errors_total counter');
    for (const { labels, value } of errors.values()) {
      out.push(`http_errors_total${labelStr(labels)} ${value}`);
    }

    out.push('# HELP http_request_duration_seconds HTTP request latency in seconds.');
    out.push('# TYPE http_request_duration_seconds histogram');
    for (const { labels, counts, sum, count } of hist.values()) {
      BUCKETS.forEach((b, i) => {
        out.push(`http_request_duration_seconds_bucket${labelStr({ ...labels, le: b })} ${counts[i]}`);
      });
      out.push(`http_request_duration_seconds_bucket${labelStr({ ...labels, le: '+Inf' })} ${count}`);
      out.push(`http_request_duration_seconds_sum${labelStr(labels)} ${sum}`);
      out.push(`http_request_duration_seconds_count${labelStr(labels)} ${count}`);
    }

    const mem = process.memoryUsage();
    out.push('# HELP process_resident_memory_bytes Resident memory size in bytes.');
    out.push('# TYPE process_resident_memory_bytes gauge');
    out.push(`process_resident_memory_bytes ${mem.rss}`);
    out.push('# HELP nodejs_heap_used_bytes Node.js heap used in bytes.');
    out.push('# TYPE nodejs_heap_used_bytes gauge');
    out.push(`nodejs_heap_used_bytes ${mem.heapUsed}`);

    return `${out.join('\n')}\n`;
  }

  return { record, render, BUCKETS };
}

module.exports = { createMetrics };
