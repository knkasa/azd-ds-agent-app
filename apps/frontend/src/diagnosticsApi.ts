export type ErrorCategory = 'input' | 'configuration' | 'search' | 'generation' | 'preview' | 'frontend' | 'other';
export type Severity = 'high' | 'medium' | 'low';
export type LogLevel = 'DEBUG' | 'INFO' | 'WARNING' | 'ERROR' | 'CRITICAL';
export interface OperationalLog {
  timestamp: string;
  level: LogLevel;
  event: string;
  request_id: string | null;
  operation: string;
  stage: string;
  error_code: string;
  exception_type: string;
  status_code: number;
  duration_ms: number;
}
export interface LogsPage {
  until: string;
  offset: number;
  entries: OperationalLog[];
  has_more: boolean;
}

export interface DiagnosticLog {
  timestamp: string;
  ingested_at: string;
  key: string;
  event: string;
  request_id: string;
  operation: string;
  stage: string;
  error_code: string;
  exception_type: string;
  status_code: number;
  duration_ms: number;
  account_id: 'shared-app' | 'system';
  category: ErrorCategory;
  severity: Severity;
}

export interface ErrorGroup {
  category: ErrorCategory;
  severity: Severity;
  error_code: string;
  count: number;
}

export interface AiSummary {
  id: string;
  created_at: string;
  count: 20;
  first_error_at: string;
  last_error_at: string;
  request_ids: string[];
  model: string;
  analysis: {
    summary: string;
    findings: { category: ErrorCategory; explanation: string; likely_cause: string; suggested_check: string }[];
  };
}

export interface DiagnosticsSnapshot {
  fetched_at: string;
  hours: number;
  total_errors: number;
  groups: ErrorGroup[];
  errors: DiagnosticLog[];
  activity: DiagnosticLog[];
  summaries: AiSummary[];
  pending_count: number;
  last_summary_at: string | null;
  analysis_status: 'waiting' | 'failed';
}

const categories = new Set(['input', 'configuration', 'search', 'generation', 'preview', 'frontend', 'other']);
const severities = new Set(['high', 'medium', 'low']);
const uuid = /^[a-f0-9-]{36}$/;
function record(value: unknown): value is Record<string, unknown> {
  return typeof value === 'object' && value !== null && !Array.isArray(value);
}
function text(value: unknown, max = 2000): value is string {
  return typeof value === 'string' && value.length <= max;
}
function date(value: unknown): value is string {
  return text(value, 64) && Number.isFinite(Date.parse(value));
}
function integer(value: unknown, max = Number.MAX_SAFE_INTEGER): value is number {
  return typeof value === 'number' && Number.isSafeInteger(value) && value >= 0 && value <= max;
}
function log(value: unknown): value is DiagnosticLog {
  return record(value) && date(value.timestamp) && date(value.ingested_at) && text(value.key, 300)
    && ['event', 'operation', 'stage', 'error_code', 'exception_type'].every(key => text(value[key], 128))
    && text(value.request_id, 36) && uuid.test(value.request_id)
    && integer(value.status_code, 599) && typeof value.duration_ms === 'number'
    && Number.isFinite(value.duration_ms) && value.duration_ms >= 0
    && (value.account_id === 'shared-app' || value.account_id === 'system')
    && typeof value.category === 'string' && categories.has(value.category)
    && typeof value.severity === 'string' && severities.has(value.severity);
}
function group(value: unknown): value is ErrorGroup {
  return record(value) && typeof value.category === 'string' && categories.has(value.category)
    && typeof value.severity === 'string' && severities.has(value.severity)
    && text(value.error_code, 128) && integer(value.count);
}
function summary(value: unknown): value is AiSummary {
  return record(value) && text(value.id, 64) && /^[a-f0-9]{64}$/.test(value.id)
    && date(value.created_at) && date(value.first_error_at) && date(value.last_error_at) && value.count === 20
    && text(value.model, 128) && Array.isArray(value.request_ids) && value.request_ids.length === 20
    && value.request_ids.every(id => text(id, 36) && uuid.test(id))
    && record(value.analysis) && text(value.analysis.summary)
    && Array.isArray(value.analysis.findings) && value.analysis.findings.length >= 1 && value.analysis.findings.length <= 7
    && value.analysis.findings.every(finding => record(finding) && typeof finding.category === 'string'
      && categories.has(finding.category) && ['explanation', 'likely_cause', 'suggested_check'].every(key => text(finding[key], 1500)));
}
function snapshot(value: unknown): value is DiagnosticsSnapshot {
  return record(value) && date(value.fetched_at) && integer(value.hours, 720)
    && integer(value.total_errors) && integer(value.pending_count, 20)
    && (value.last_summary_at === null || date(value.last_summary_at))
    && (value.analysis_status === 'waiting' || value.analysis_status === 'failed')
    && Array.isArray(value.groups) && value.groups.length <= 1000 && value.groups.every(group)
    && Array.isArray(value.errors) && value.errors.length <= 200 && value.errors.every(log)
    && Array.isArray(value.activity) && value.activity.length <= 200 && value.activity.every(log)
    && Array.isArray(value.summaries) && value.summaries.length <= 20 && value.summaries.every(summary);
}

export async function getDiagnostics(hours: number, signal: AbortSignal): Promise<DiagnosticsSnapshot> {
  const response = await fetch(`/api/diagnostics?hours=${hours}`, {
    signal, credentials: 'same-origin', cache: 'no-store', headers: { Accept: 'application/json' },
  });
  if (!response.ok) {
    if (response.status === 401 || response.status === 403) throw new Error('診断画面専用のIDとパスワードで認証してください。');
    if (response.status === 429) throw new Error('アクセスが集中しています。少し待って再試行してください。');
    throw new Error('診断データを取得できませんでした。Azureの権限・ログ収集・設定を確認してください。');
  }

  const value: unknown = await response.json();
  if (!snapshot(value)) throw new Error('診断データの形式が正しくありません。管理者に確認してください。');
  return value;
}

export async function getLogs(
  hours: number, level: LogLevel | '', offset: number, until: string | null, signal: AbortSignal,
): Promise<LogsPage> {
  const params = new URLSearchParams({ view: 'logs', hours: String(hours), offset: String(offset) });
  if (level) params.set('level', level);
  if (until) params.set('until', until);
  const response = await fetch(`/api/diagnostics?${params}`, {
    signal, credentials: 'same-origin', cache: 'no-store', headers: { Accept: 'application/json' },
  });
  if (!response.ok) {
    if (response.status === 401 || response.status === 403) throw new Error('診断画面専用のIDとパスワードで認証してください。');
    throw new Error('ログを取得できませんでした。Azureの権限・ログ収集・設定を確認してください。');
  }
  const value: unknown = await response.json();
  if (!logsPage(value) || value.offset !== offset) {
    throw new Error('ログデータの形式が正しくありません。管理者に確認してください。');
  }
  return value;
}

function logsPage(value: unknown): value is LogsPage {
  return record(value) && date(value.until) && integer(value.offset, 10000)
    && typeof value.has_more === 'boolean' && Array.isArray(value.entries) && value.entries.length <= 200
    && value.entries.every(entry => record(entry) && date(entry.timestamp)
      && typeof entry.level === 'string' && ['DEBUG', 'INFO', 'WARNING', 'ERROR', 'CRITICAL'].includes(entry.level)
      && ['event', 'operation', 'stage', 'error_code', 'exception_type'].every(key => text(entry[key], 128))
      && (entry.request_id === null || (text(entry.request_id, 36) && uuid.test(entry.request_id)))
      && integer(entry.status_code, 599) && typeof entry.duration_ms === 'number'
      && Number.isFinite(entry.duration_ms) && entry.duration_ms >= 0);
}
