import { useEffect, useState } from 'react';
import { Activity, AlertTriangle, BarChart3, RefreshCw, ShieldCheck, Sparkles } from 'lucide-react';
import { getDiagnostics, type DiagnosticsSnapshot, type ErrorCategory, type Severity } from './diagnosticsApi';
import './diagnostics.css';
import DiagnosticsLogs from './DiagnosticsLogs';

const categories: Record<ErrorCategory, string> = {
  input: '入力・リクエスト', configuration: '構成・認証', search: '検索',
  generation: '回答生成', preview: 'PDFプレビュー', frontend: 'ブラウザー・画面', other: 'その他',
};
const severityLabels: Record<Severity, string> = { high: '高', medium: '中', low: '低' };
const events: Record<string, string> = {
  request_received: 'リクエストを受信', processing_started: '処理を開始',
  processing_completed: '処理が正常に完了', request_completed: 'HTTP応答を送信',
  chat_failed: 'チャット処理に失敗', operation_failed: '処理に失敗',
  client_error_failed: 'ブラウザーでエラーを検出',
};
const formatDate = (value: string) => new Intl.DateTimeFormat('ja-JP', {
  month: 'short', day: 'numeric', hour: '2-digit', minute: '2-digit', second: '2-digit',
}).format(new Date(value));
type Tab = 'overview' | 'errors' | 'analysis' | 'activity' | 'logs';

export default function DiagnosticsDashboard() {
  const [tab, setTab] = useState<Tab>('overview');
  const [hours, setHours] = useState(24);
  const [attempt, setAttempt] = useState(0);
  const [data, setData] = useState<DiagnosticsSnapshot | null>(null);
  const [loading, setLoading] = useState(true);
  const [failure, setFailure] = useState('');
  const [category, setCategory] = useState<ErrorCategory | ''>('');
  const [severity, setSeverity] = useState<Severity | ''>('');
  const [requestId, setRequestId] = useState('');
  const [account, setAccount] = useState('shared-app');
  useEffect(() => {
    const controller = new AbortController();
    const timeout = window.setTimeout(() => controller.abort('timeout'), 90_000);
    setLoading(true);
    setFailure('');
    setData(null);
    getDiagnostics(hours, controller.signal).then(value => {
      if (!controller.signal.aborted) setData(value);
    }).catch((error: unknown) => {
      if (controller.signal.aborted && controller.signal.reason !== 'timeout') return;
      setFailure(controller.signal.reason === 'timeout'
        ? '取得がタイムアウトしました。再試行してください。'
        : error instanceof Error ? error.message : '診断データを取得できませんでした。');
    }).finally(() => {
      window.clearTimeout(timeout);
      if (!controller.signal.aborted || controller.signal.reason === 'timeout') setLoading(false);
    });
    return () => { window.clearTimeout(timeout); controller.abort(); };
  }, [hours, attempt]);

  const groups = data?.groups.filter(group => (!category || group.category === category) && (!severity || group.severity === severity)) ?? [];
  const errors = data?.errors.filter(entry => (!category || entry.category === category)
    && (!severity || entry.severity === severity) && (!requestId || entry.request_id.includes(requestId.trim()))) ?? [];
  const activity = data?.activity.filter(entry => entry.account_id === account
    && (!requestId || entry.request_id.includes(requestId.trim()))) ?? [];
  const max = Math.max(1, ...Object.keys(categories).map(key => groups.filter(g => g.category === key).reduce((n, g) => n + g.count, 0)));
  const tabs: { id: Tab; label: string; icon: typeof Activity }[] = [
    { id: 'overview', label: '概要', icon: BarChart3 }, { id: 'errors', label: 'エラー一覧', icon: AlertTriangle },
    { id: 'analysis', label: 'AI分析', icon: Sparkles }, { id: 'activity', label: 'アカウントの操作ログ', icon: Activity },
    { id: 'logs', label: 'すべてのログ', icon: Activity },
  ];

  return <div className="diagnostics-page">
    <header className="diag-header"><div className="diag-brand"><ShieldCheck size={27} /><div><strong>Knowledge Diagnostics</strong><span>運用・開発者向け診断コンソール</span></div></div><span className="diag-prototype">プロトタイプ · 管理者専用</span></header>
    <main className="diag-main">
      <div className="diag-title"><div><p className="diag-eyebrow">APPLICATION OBSERVABILITY</p><h1>アプリケーションの状態を把握する</h1><p>Azureログからエラーの傾向と処理状況を確認できます。</p></div>
        <div className="diag-actions"><label>対象期間<select value={hours} onChange={event => setHours(Number(event.target.value))}><option value={1}>直近1時間</option><option value={24}>直近24時間</option><option value={168}>直近7日間</option><option value={720}>直近30日間</option></select></label><button disabled={loading} onClick={() => setAttempt(n => n + 1)}><RefreshCw size={16} />更新</button></div>
      </div>
      <div className="diag-notice">ログ反映には数分かかる場合があります。質問・回答本文やパスワードは表示・分析しません。重要度はHTTP状態などによる分類であり、障害の影響度を確定するものではありません。</div>
      <nav className="diag-tabs" aria-label="診断メニュー">{tabs.map(item => <button key={item.id} aria-current={tab === item.id ? 'page' : undefined} onClick={() => setTab(item.id)}><item.icon size={17} />{item.label}</button>)}</nav>
      {tab === 'logs' && <DiagnosticsLogs key={hours} hours={hours} />}
      {loading && <p role="status" className="diag-empty">Azure診断データを取得しています...</p>}
      {failure && <div role="alert" className="diag-failure"><AlertTriangle size={20} /><p>{failure}</p><button onClick={() => setAttempt(n => n + 1)}>再試行</button></div>}
      {data && <>
        {data.analysis_status === 'failed' && <p role="alert" className="diag-failure">AI分析に失敗しました。20件のバッチは保存されており、バックグラウンドで再試行します。管理者はAzureログの diagnostics_worker_failed を確認してください。</p>}
        <p className="diag-updated">取得時刻: {formatDate(data.fetched_at)} · 最新データの再取得間隔は30秒以上</p>
        {tab === 'overview' && <>
          <section className="diag-metrics" aria-label="エラー集計"><article><span>対象期間のエラー</span><strong>{data.total_errors.toLocaleString('ja-JP')}</strong><small>失敗した操作を重複排除</small></article>{(['high', 'medium', 'low'] as const).map(level => <article key={level}><span>重要度: {severityLabels[level]}</span><strong className={`diag-${level}`}>{data.groups.filter(g => g.severity === level).reduce((n, g) => n + g.count, 0).toLocaleString('ja-JP')}</strong><small>{level === 'high' ? 'サーバー側の失敗（5xx）' : level === 'medium' ? '独立した画面側のエラー' : '入力・HTTPリクエストのエラー'}</small></article>)}</section>
          <div className="diag-columns"><section className="diag-panel"><h2>エラーのカテゴリー</h2><p>集計は対象期間の全件。明細は最新200件です。</p>{(Object.keys(categories) as ErrorCategory[]).map(key => { const count = groups.filter(g => g.category === key).reduce((n, g) => n + g.count, 0); return <button className="diag-bar-row" key={key} onClick={() => { setCategory(key); setTab('errors'); }}><span>{categories[key]}</span><meter min={0} max={max} value={count} aria-label={categories[key]} /><b>{count.toLocaleString('ja-JP')}</b></button>; })}</section>
            <section className="diag-panel"><Sparkles className="diag-accent" size={26} /><h2>20件ごとのAI分析</h2><p>新しいエラー20件が揃うと、日本語で推定原因と確認手順を生成します。チャット処理とは独立して実行します。</p><strong className="diag-batch">{data.pending_count} / 20</strong><progress value={data.pending_count} max={20} aria-label="次のAI分析までのエラー件数" /><p>最終分析: {data.last_summary_at ? formatDate(data.last_summary_at) : 'まだありません'}</p><button onClick={() => setTab('analysis')}>分析履歴を見る</button></section></div>
        </>}
        {tab === 'errors' && <section className="diag-panel"><h2>エラー一覧</h2><div className="diag-filters"><label>カテゴリー<select value={category} onChange={event => setCategory(event.target.value as ErrorCategory | '')}><option value="">すべて</option>{(Object.keys(categories) as ErrorCategory[]).map(key => <option key={key} value={key}>{categories[key]}</option>)}</select></label><label>重要度<select value={severity} onChange={event => setSeverity(event.target.value as Severity | '')}><option value="">すべて</option>{(['high', 'medium', 'low'] as const).map(key => <option key={key} value={key}>{severityLabels[key]}</option>)}</select></label><label>リクエストID<input value={requestId} maxLength={36} onChange={event => setRequestId(event.target.value)} placeholder="IDで絞り込み" /></label><button onClick={() => { setCategory(''); setSeverity(''); setRequestId(''); }}>解除</button></div>
          <p>カテゴリー・重要度の集計: {groups.reduce((n, g) => n + g.count, 0).toLocaleString('ja-JP')}件 · 表示: {errors.length}件（最新200件内で絞り込み）</p>
          <div className="diag-table-wrap"><table><thead><tr><th>日時</th><th>重要度</th><th>カテゴリー / コード</th><th>処理段階</th><th>HTTP</th><th>リクエストID</th></tr></thead><tbody>{errors.map(entry => <tr key={entry.key}><td>{formatDate(entry.timestamp)}</td><td><span className={`diag-pill diag-${entry.severity}`}>{severityLabels[entry.severity]}</span></td><td>{categories[entry.category]}<code>{entry.error_code || entry.event}</code></td><td>{entry.stage || entry.operation}<code>{entry.exception_type}</code></td><td>{entry.status_code || '—'}</td><td><button className="diag-id" onClick={() => { setRequestId(entry.request_id); setTab('activity'); }}>{entry.request_id}</button></td></tr>)}</tbody></table></div>{!errors.length && <p className="diag-empty">条件に一致するエラーはありません。</p>}
          <h3>サブカテゴリー別の件数</h3><div className="diag-code-groups">{groups.map(group => <span key={`${group.category}:${group.severity}:${group.error_code}`}>{categories[group.category]} / {group.error_code || '未分類'} <b>{group.count}</b></span>)}</div>
        </section>}
        {tab === 'analysis' && <section className="diag-analysis"><div className="diag-notice">AIの説明は仮説です。原因や重大障害の確定には、実際のログとサービス状態を確認してください。分析履歴は対象期間フィルターとは独立した最新20バッチです。分析開始前のエラーはバッチに含めません。</div>{!data.summaries.length && <div className="diag-panel diag-empty">分析はまだありません。新しいエラー20件を待っています（現在 {data.pending_count}件）。</div>}{data.summaries.map(summary => <article className="diag-panel" key={summary.id}><div className="diag-summary-head"><span className="diag-pill">AIによる推定 · {summary.count}件</span><time>{formatDate(summary.created_at)}</time></div><h2>{summary.analysis.summary}</h2><p>エラー発生期間: {formatDate(summary.first_error_at)} ～ {formatDate(summary.last_error_at)}</p>{summary.analysis.findings.map((finding, index) => <section className="diag-finding" key={index}><h3>{categories[finding.category]}</h3><p>{finding.explanation}</p><dl><dt>考えられる原因</dt><dd>{finding.likely_cause}</dd><dt>確認・対応の候補</dt><dd>{finding.suggested_check}</dd></dl></section>)}<details><summary>対象リクエストIDとモデル</summary><p>モデル: {summary.model}</p>{summary.request_ids.map((id, index) => <code key={`${id}:${index}`}>{id}</code>)}</details></article>)}</section>}
        {tab === 'activity' && <section className="diag-panel"><h2>アカウントの操作ログ</h2><div className="diag-notice">現在は共有ログインのため、個人を区別できません。「共有アプリ」は全利用者の操作です。HTTP応答の送信は、ブラウザーで回答が表示されたことを保証しません。</div><div className="diag-filters"><label>アカウント<select value={account} onChange={event => setAccount(event.target.value)}><option value="shared-app">共有アプリ（全利用者）</option></select></label><label>リクエストID<input value={requestId} maxLength={36} onChange={event => setRequestId(event.target.value)} placeholder="同じ操作の流れを確認" /></label><button onClick={() => setRequestId('')}>解除</button></div><p>最新200イベント内で絞り込み · 新しい順</p><ol className="diag-timeline">{activity.map(entry => <li key={entry.key}><span className={`diag-dot ${entry.event.endsWith('_failed') ? 'diag-dot-error' : ''}`} /><div><time>{formatDate(entry.timestamp)}</time><strong>{events[entry.event] ?? entry.event}</strong><p>{entry.operation || '/api/chat'} {entry.status_code ? `· HTTP ${entry.status_code}` : ''} {entry.duration_ms ? `· ${entry.duration_ms} ms` : ''}</p><code>{entry.request_id}</code></div></li>)}</ol>{!activity.length && <p className="diag-empty">条件に一致する操作ログはありません。</p>}</section>}
      </>}
    </main><footer className="diag-footer">Azure Log Analytics · 本文を含まない診断メタデータ · 表示時刻はブラウザーのタイムゾーン</footer>
  </div>;
}
