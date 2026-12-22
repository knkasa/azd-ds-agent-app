import { useEffect, useState } from 'react';
import { getLogs, type LogLevel, type LogsPage } from './diagnosticsApi';

export default function DiagnosticsLogs({ hours }: { hours: number }) {
  const [level, setLevel] = useState<LogLevel | ''>('');
  const [offset, setOffset] = useState(0);
  const [until, setUntil] = useState<string | null>(null);
  const [page, setPage] = useState<LogsPage | null>(null);
  const [attempt, setAttempt] = useState(0);
  const [failure, setFailure] = useState('');
  const [loading, setLoading] = useState(true);
  const [filter, setFilter] = useState('');
  useEffect(() => {
    const controller = new AbortController();
    const timeout = window.setTimeout(() => controller.abort('timeout'), 30_000);
    setLoading(true);
    setPage(null);
    setFailure('');
    getLogs(hours, level, offset, until, controller.signal).then(value => {
      if (!controller.signal.aborted) setPage(value);
    }).catch((error: unknown) => {
      if (controller.signal.aborted && controller.signal.reason !== 'timeout') return;
      setFailure(controller.signal.reason === 'timeout' ? 'ログ取得がタイムアウトしました。'
        : error instanceof Error ? error.message : 'ログを取得できませんでした。');
    }).finally(() => {
      window.clearTimeout(timeout);
      if (!controller.signal.aborted || controller.signal.reason === 'timeout') setLoading(false);
    });
    return () => { window.clearTimeout(timeout); controller.abort(); };
  }, [hours, level, offset, until, attempt]);
  const rows = page?.entries.filter(entry => !filter
    || `${entry.event} ${entry.request_id ?? ''}`.includes(filter.trim())) ?? [];
  return <section className="diag-panel">
    <h2>アプリケーションログ</h2>
    <p>構造化イベントのメタデータのみ表示します。DEBUGは出力・収集が有効な場合のみ表示されます。AIの20件バッチには追加しません。</p>
    <div className="diag-filters">
      <label>ログレベル<select value={level} onChange={event => {
        setLevel(event.target.value as LogLevel | ''); setOffset(0); setUntil(null);
      }}><option value="">すべて</option>{(['DEBUG', 'INFO', 'WARNING', 'ERROR', 'CRITICAL'] as const).map(value => <option key={value}>{value}</option>)}</select></label>
      <label>このページのイベント・リクエストID<input value={filter} onChange={event => setFilter(event.target.value)} /></label>
      <button disabled={loading} onClick={() => { setOffset(0); setUntil(null); setAttempt(n => n + 1); }}>ログを更新</button>
    </div>
    {loading && <p role="status">ログを取得しています...</p>}
    {failure && <p role="alert">{failure}<button onClick={() => setAttempt(n => n + 1)}>ログを再試行</button></p>}
    {page && <>
      <p>最新順 · {offset + 1}件目から最大200件 · ページ内フィルター</p>
      <div className="diag-table-wrap"><table><thead><tr><th>時刻</th><th>レベル</th><th>イベント</th><th>処理 / 段階</th><th>状態 / コード</th><th>リクエストID</th></tr></thead>
        <tbody>{rows.map((entry, index) => <tr key={index}>
          <td>{new Date(entry.timestamp).toLocaleString('ja-JP')}</td><td>{entry.level}</td>
          <td>{entry.event}</td><td>{entry.operation} / {entry.stage}</td>
          <td>{entry.status_code || '—'} {entry.error_code} {entry.exception_type}</td>
          <td>{entry.request_id ?? 'システムイベント'}</td>
        </tr>)}</tbody></table></div>
      {rows.length === 0 && <p>条件に一致するログはありません。</p>}
      <div className="diag-actions">
        <button disabled={offset === 0 || loading} onClick={() => { setUntil(page.until); setOffset(n => n - 200); }}>前のページ</button>
        <button disabled={!page.has_more || offset >= 10000 || loading} onClick={() => { setUntil(page.until); setOffset(n => n + 200); }}>次のページ</button>
      </div>
      {offset >= 10000 && page.has_more && <p>表示上限です。対象期間またはレベルを絞り込んでください。</p>}
    </>}
  </section>;
}
