'use strict';
// Generates the Grafana dashboard JSON files committed under observability/grafana/dashboards.
// Run: node scripts/gen-dashboards.js   (the JSON is committed so Grafana provisions it as code)
const fs = require('node:fs');
const path = require('node:path');

const PROM = { type: 'prometheus', uid: 'prometheus' };
const LOKI = { type: 'loki', uid: 'loki' };
let nextId = 1;

const target = (expr, legend, refId = 'A', ds = PROM) => ({ datasource: ds, expr, legendFormat: legend, refId });

function timeseries(title, targets, x, y, w, h, unit = 'short', extra = {}) {
  return {
    id: nextId++, type: 'timeseries', title, datasource: PROM,
    gridPos: { x, y, w, h },
    targets: targets.map((t, i) => ({ ...t, refId: String.fromCharCode(65 + i) })),
    fieldConfig: { defaults: { unit, custom: { lineWidth: 1, fillOpacity: 10, showPoints: 'never' }, ...extra }, overrides: [] },
    options: { legend: { displayMode: 'table', placement: 'bottom', calcs: ['lastNotNull', 'max'] }, tooltip: { mode: 'multi' } },
  };
}

function stat(title, expr, x, y, w, h, unit = 'short', thresholds, legend = '', textMode = 'auto') {
  return {
    id: nextId++, type: 'stat', title, datasource: PROM, gridPos: { x, y, w, h },
    targets: [target(expr, legend)],
    fieldConfig: { defaults: { unit, thresholds: thresholds || { mode: 'absolute', steps: [{ color: 'green', value: null }] } }, overrides: [] },
    options: { colorMode: 'value', graphMode: 'area', textMode, reduceOptions: { calcs: ['lastNotNull'] } },
  };
}

function logs(title, expr, x, y, w, h) {
  return {
    id: nextId++, type: 'logs', title, datasource: LOKI, gridPos: { x, y, w, h },
    targets: [target(expr, '', 'A', LOKI)],
    options: { showTime: true, wrapLogMessage: true, enableLogDetails: true, sortOrder: 'Descending', dedupStrategy: 'none' },
  };
}

function dashboard(uid, title, panels, extraTags = []) {
  nextId = 1;
  return {
    uid, title, tags: ['devops-task', ...extraTags], timezone: 'browser', schemaVersion: 39, version: 1,
    editable: false, refresh: '10s', time: { from: 'now-30m', to: 'now' },
    templating: { list: [] }, annotations: { list: [] }, panels,
  };
}

function build() {
  // ---------------- Application ----------------
  nextId = 1;
  const app = dashboard('app-overview', 'Application', [
    stat('Instances up', 'sum(up{job="app"})', 0, 0, 4, 4, 'short', { mode: 'absolute', steps: [{ color: 'red', value: null }, { color: 'green', value: 1 }] }),
    stat('Request rate', 'sum(rate(http_requests_total[1m]))', 4, 0, 5, 4, 'reqps'),
    stat('Error rate (5xx %)', '100 * sum(rate(http_errors_total[5m])) / clamp_min(sum(rate(http_requests_total[5m])), 1e-9)', 9, 0, 5, 4, 'percent',
      { mode: 'absolute', steps: [{ color: 'green', value: null }, { color: 'orange', value: 1 }, { color: 'red', value: 5 }] }),
    stat('p95 latency', 'histogram_quantile(0.95, sum by (le) (rate(http_request_duration_seconds_bucket[5m])))', 14, 0, 5, 4, 's'),
    stat('App version', 'max by (version) (app_info{job="app"})', 19, 0, 5, 4, 'none', undefined, '{{version}}', 'name'),
    timeseries('Request rate by route', [target('sum by (route) (rate(http_requests_total[1m]))', '{{route}}')], 0, 4, 12, 8, 'reqps'),
    timeseries('Error rate (5xx) by route', [target('sum by (route) (rate(http_errors_total[1m]))', '{{route}}')], 12, 4, 12, 8, 'reqps'),
    timeseries('Latency p50 / p95 / p99', [
      target('histogram_quantile(0.50, sum by (le) (rate(http_request_duration_seconds_bucket[5m])))', 'p50'),
      target('histogram_quantile(0.95, sum by (le) (rate(http_request_duration_seconds_bucket[5m])))', 'p95'),
      target('histogram_quantile(0.99, sum by (le) (rate(http_request_duration_seconds_bucket[5m])))', 'p99'),
    ], 0, 12, 12, 8, 's'),
    timeseries('Responses by status code', [target('sum by (status) (rate(http_requests_total[1m]))', '{{status}}')], 12, 12, 12, 8, 'reqps'),
    // Metrics and logs in the same view: investigate an error spike without leaving the dashboard.
    logs('App error logs (Loki)', '{compose_service="app", level="error"}', 0, 20, 24, 8),
    logs('App logs - all levels (Loki)', '{compose_service="app"}', 0, 28, 24, 9),
  ]);

  // ---------------- Host ----------------
  const hostNet = 'device!~"lo|veth.*|docker.*|br-.*"';
  const host = dashboard('host-overview', 'Host (Node Exporter)', [
    stat('CPU usage', '100 - avg(rate(node_cpu_seconds_total{mode="idle"}[2m])) * 100', 0, 0, 6, 4, 'percent',
      { mode: 'absolute', steps: [{ color: 'green', value: null }, { color: 'orange', value: 70 }, { color: 'red', value: 90 }] }),
    stat('Memory used', '(1 - node_memory_MemAvailable_bytes / node_memory_MemTotal_bytes) * 100', 6, 0, 6, 4, 'percent',
      { mode: 'absolute', steps: [{ color: 'green', value: null }, { color: 'orange', value: 75 }, { color: 'red', value: 90 }] }),
    stat('Root disk used', '(1 - node_filesystem_avail_bytes{mountpoint="/"} / node_filesystem_size_bytes{mountpoint="/"}) * 100', 12, 0, 6, 4, 'percent',
      { mode: 'absolute', steps: [{ color: 'green', value: null }, { color: 'orange', value: 70 }, { color: 'red', value: 80 }] }),
    stat('Load (1m)', 'node_load1', 18, 0, 6, 4, 'short'),
    timeseries('CPU usage by mode', [target('sum by (mode) (rate(node_cpu_seconds_total{mode!="idle"}[2m])) * 100', '{{mode}}')], 0, 4, 12, 8, 'percent'),
    timeseries('Memory', [
      target('node_memory_MemTotal_bytes', 'total'),
      target('node_memory_MemTotal_bytes - node_memory_MemAvailable_bytes', 'used'),
      target('node_memory_Cached_bytes', 'cached'),
    ], 12, 4, 12, 8, 'bytes'),
    timeseries('Disk usage by mountpoint', [
      target('(1 - node_filesystem_avail_bytes{fstype!~"tmpfs|overlay|squashfs|ramfs"} / node_filesystem_size_bytes{fstype!~"tmpfs|overlay|squashfs|ramfs"}) * 100', '{{mountpoint}}'),
    ], 0, 12, 12, 8, 'percent', { max: 100, min: 0 }),
    timeseries('Network throughput', [
      target(`sum by (device) (rate(node_network_receive_bytes_total{${hostNet}}[2m]))`, 'rx {{device}}'),
      target(`- sum by (device) (rate(node_network_transmit_bytes_total{${hostNet}}[2m]))`, 'tx {{device}}'),
    ], 12, 12, 12, 8, 'Bps'),
    timeseries('Load average', [target('node_load1', '1m'), target('node_load5', '5m'), target('node_load15', '15m')], 0, 20, 12, 8, 'short'),
    timeseries('Disk I/O', [
      target('sum by (device) (rate(node_disk_read_bytes_total[2m]))', 'read {{device}}'),
      target('- sum by (device) (rate(node_disk_written_bytes_total[2m]))', 'write {{device}}'),
    ], 12, 20, 12, 8, 'Bps'),
  ]);

  // ---------------- Containers ----------------
  const containers = dashboard('containers-overview', 'Containers (cAdvisor)', [
    timeseries('CPU usage per container (cores)', [target('sum by (name) (rate(container_cpu_usage_seconds_total{name!=""}[2m]))', '{{name}}')], 0, 0, 12, 8, 'short'),
    timeseries('Memory working set per container', [target('sum by (name) (container_memory_working_set_bytes{name!=""})', '{{name}}')], 12, 0, 12, 8, 'bytes'),
    timeseries('Memory usage vs configured limit (%)', [
      target('100 * sum by (name) (container_memory_working_set_bytes{name!=""}) / (sum by (name) (container_spec_memory_limit_bytes{name!=""}) > 0)', '{{name}}'),
    ], 0, 8, 12, 8, 'percent', { min: 0, max: 100 }),
    timeseries('Memory limit per container', [target('sum by (name) (container_spec_memory_limit_bytes{name!=""} > 0)', '{{name}}')], 12, 8, 12, 8, 'bytes'),
    timeseries('Network receive per container', [target('sum by (name) (rate(container_network_receive_bytes_total{name!=""}[2m]))', '{{name}}')], 0, 16, 12, 8, 'Bps'),
    timeseries('Network transmit per container', [target('sum by (name) (rate(container_network_transmit_bytes_total{name!=""}[2m]))', '{{name}}')], 12, 16, 12, 8, 'Bps'),
    logs('Container logs (Loki, all services)', '{compose_project="devops-task"}', 0, 24, 24, 9),
  ]);

  return { 'application.json': app, 'host.json': host, 'containers.json': containers };
}

const out = path.join(__dirname, '..', 'observability', 'grafana', 'dashboards');
fs.mkdirSync(out, { recursive: true });
for (const [file, d] of Object.entries(build())) {
  fs.writeFileSync(path.join(out, file), `${JSON.stringify(d, null, 2)}\n`);
  console.log('wrote', file);
}
