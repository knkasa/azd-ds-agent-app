import { lazy, Suspense, useEffect, useRef, useState } from 'react';
import type { Nodes } from 'mdast';
import { fromMarkdown } from 'mdast-util-from-markdown';
import Markdown from 'react-markdown';
import remarkGfm from 'remark-gfm';
import { MAX_QUESTION_LENGTH, reportOperationFailure } from './api';
import { cancelAnalysis, getAnalysis, isTerminal, startAnalysis, type AnalysisJob, type Scalar } from './analysisApi';

const AnalysisChart = lazy(() => import('./AnalysisChart'));
// Examples stay data-agnostic: tables and columns come from whatever ontology.json is deployed.
const examples = ['どういった表データがあるか一部見せて', '各テーブルの基本統計量と欠損値を確認して',
  '数値列どうしの相関を調べてヒートマップを作成', '日付・日時の列があれば月次推移をグラフにして',
  '数値列の外れ値を調べて', '主要な数値列でクラスタリングして特徴を説明して'];
const bnlearnExamples = [
  {
    label: 'bnlearnで因果関係の候補を探索',
    prompt: 'bnlearnでデータ内の主要な列の関係をベイジアンネットワークで探索してください。'
      + 'オントロジーとデータから分析に適した列を5〜6個選び、選んだ理由を説明してください。'
      + '連続値の列は低・中・高の3区分に離散化してください。'
      + '関係図はNetworkXとPlotlyで表示し、代表的な条件付き確率を表で示してください。'
      + '観測データからの探索結果として扱い、学習された辺だけでは因果の方向を確定できないという制約を説明してください。',
  },
];
const phaseNames: Record<string, string> = {
  queued: '順番待ち', generating: 'Pythonコードを生成中', repairing: 'エラーを修正中',
  executing: 'SQL・Pythonを実行中', summarizing: '計算結果を要約中', done: '完了',
  failed: '失敗', timed_out: '時間制限に到達', cancelled: 'キャンセル済み',
  interrupted: 'バックエンドが再起動しました', not_completed: '分析を完了できませんでした',
};
function format(value: Scalar): string {
  if (value === null) return '—';
  if (typeof value === 'number') return Number.isInteger(value) ? value.toLocaleString('ja-JP') : value.toPrecision(6);
  return String(value);
}
function proseNewlines(text: string): string {
  const nodes: Nodes[] = [fromMarkdown(text)];
  const codeRanges: { start: number; end: number }[] = [];
  for (const node of nodes) {
    if (node.type === 'code' || node.type === 'inlineCode') {
      const start = node.position?.start.offset;
      const end = node.position?.end.offset;
      if (start === undefined || end === undefined) {
        const failure = new Error('分析結果のコード範囲を確認できませんでした。');
        reportOperationFailure('ui', failure);
        throw failure;
      }
      codeRanges.push({ start, end });
    }
    if ('children' in node) nodes.push(...node.children);
  }
  codeRanges.sort((left, right) => left.start - right.start);
  let formatted = '';
  let cursor = 0;
  for (const range of codeRanges) {
    formatted += text.slice(cursor, range.start).replace(/\\r\\n|\\n/g, '\n')
      + text.slice(range.start, range.end);
    cursor = range.end;
  }
  return formatted + text.slice(cursor).replace(/\\r\\n|\\n/g, '\n');
}
function AnalysisText({ children }: { children: string }) {
  return <div className="analysis-summary"><Markdown skipHtml unwrapDisallowed
    remarkPlugins={[remarkGfm]}
    allowedElements={['h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'p', 'strong', 'em', 'del',
      'ul', 'ol', 'li', 'hr', 'blockquote', 'code', 'pre', 'br', 'span',
      'table', 'thead', 'tbody', 'tr', 'th', 'td']}
    components={{
      h1: ({ children }) => <h3>{children}</h3>,
      h2: ({ children }) => <h4>{children}</h4>,
      table: ({ children }) => <div className="analysis-table"><table>{children}</table></div>,
    }}
  >{proseNewlines(children)}</Markdown></div>;
}
function pause(signal: AbortSignal): Promise<void> {
  return new Promise((resolve, reject) => {
    const abort = () => { clearTimeout(timer); reject(new DOMException('Aborted', 'AbortError')); };
    const timer = setTimeout(() => { signal.removeEventListener('abort', abort); resolve(); }, 1000);
    signal.addEventListener('abort', abort, { once: true });
    if (signal.aborted) abort();
  });
}

export default function AnalysisApp() {
  const [question, setQuestion] = useState('');
  const [job, setJob] = useState<AnalysisJob | null>(null);
  const [previous, setPrevious] = useState<AnalysisJob | null>(null);
  const [busy, setBusy] = useState(false);
  const [cancelling, setCancelling] = useState(false);
  const [error, setError] = useState<string>();
  const session = useRef(crypto.randomUUID());
  const active = useRef<{ controller: AbortController; id?: string } | null>(null);
  useEffect(() => () => {
    const operation = active.current;
    active.current = null;
    operation?.controller.abort();
  }, []);

  async function run(existing?: AnalysisJob) {
    if (active.current) return;
    const operation: { controller: AbortController; id?: string } = {
      controller: new AbortController(), id: existing?.id,
    };
    active.current = operation;
    const owned = () => active.current === operation;
    setBusy(true);
    setCancelling(false);
    setError(undefined);
    setJob(existing ?? null);
    try {
      let current = existing ?? await startAnalysis(question, session.current, operation.controller.signal);
      if (!owned()) return;
      operation.id = current.id;
      setJob(current);
      while (!isTerminal(current)) {
        await pause(operation.controller.signal);
        current = await getAnalysis(current.id, session.current, operation.controller.signal);
        if (!owned()) return;
        setJob(current);
      }
      if (current.status === 'completed') setPrevious(current);
    } catch (failure) {
      if (owned() && !operation.controller.signal.aborted) {
        reportOperationFailure('ui', failure);
        setError(failure instanceof Error ? failure.message : '分析を開始できませんでした。');
      }
    } finally {
      if (owned()) {
        active.current = null;
        setBusy(false);
      }
    }
  }
  async function stop() {
    const operation = active.current;
    if (!operation?.id || cancelling) return;
    setCancelling(true);
    try {
      const cancelled = await cancelAnalysis(operation.id, session.current);
      if (active.current === operation) {
        setJob(cancelled);
        if (cancelled.status === 'completed') setPrevious(cancelled);
        operation.controller.abort();
      }
    } catch (failure) {
      if (active.current === operation) {
        reportOperationFailure('ui', failure);
        setError(failure instanceof Error ? failure.message : 'キャンセルできませんでした。');
      }
    } finally {
      if (active.current === operation) setCancelling(false);
    }
  }
  const visible = job && (job.result !== null || job.status === 'completed') ? job : previous;
  return <div className="benefit-app analysis-app">
    <header className="benefit-header"><div><strong>Data Science Assistant</strong><p>SQL · Python · Plotly</p></div><span className="benefit-demo-label">信頼された利用者向けデモ</span></header>
    <main className="benefit-main">
      <h1>データについて質問してください</h1>
      <p>オントロジーで定義された表データの探索・統計分析・機械学習・予測。結果は必ず仮定と制約を確認してください。</p>
      <p className="analysis-warning">機密データを入力しないでください。</p>
      <form className="analysis-form" onSubmit={event => { event.preventDefault(); void run(); }}>
        <label htmlFor="analysis-question">分析したい内容</label>
        <textarea id="analysis-question" value={question} maxLength={MAX_QUESTION_LENGTH} rows={3}
          disabled={busy} onChange={event => setQuestion(event.target.value)}
          onKeyDown={event => {
            if (event.key === 'Enter' && !event.shiftKey && !event.nativeEvent.isComposing && event.keyCode !== 229) {
              event.preventDefault();
              void run();
            }
          }} placeholder="例: 主要な指標の月次推移を分析して、グラフと要約を返してください" />
        <div><button type="submit" disabled={busy || !question.trim()}>分析する</button>
          {busy && <button type="button" disabled={!job || cancelling} onClick={() => void stop()}>キャンセル</button>}
          <span>最大10回・全体で10分 / Enter: 送信、Shift+Enter: 改行</span></div>
      </form>
      <div className="benefit-examples"><div>{examples.map(example =>
        <button type="button" key={example} disabled={busy}
          onClick={() => setQuestion(example)}>{example}</button>)}</div></div>
      <section className="benefit-examples" aria-label="bnlearnの分析例">
        <div>{bnlearnExamples.map(example =>
          <button type="button" key={example.label} disabled={busy}
            onClick={() => setQuestion(example.prompt)}>{example.label}</button>)}</div>
        <p className="analysis-warning">因果グラフの解釈は仮定に依存します。観測データだけから実際の因果関係は断定できません。</p>
      </section>
      {busy && !job && <p role="status">分析ジョブを送信中...</p>}
      {job && <section className="analysis-progress" aria-label="分析の進行状況">
        <p role="status">{phaseNames[job.phase] ?? job.phase} · 試行 {job.attempt}/{job.max_attempts} · {Math.floor(job.elapsed_seconds)}秒 / {job.timeout_seconds}秒</p>
        {job.error && <pre role={job.status === 'failed' || job.status === 'timed_out' ? 'alert' : 'status'}>{job.error.code}: {job.error.message}</pre>}
        {job.status === 'failed' && job.reply && <AnalysisText>{job.reply}</AnalysisText>}
      </section>}
      {error && <p className="error-panel" role="alert">{error}</p>}
      {job && !isTerminal(job) && !busy && <button onClick={() => void run(job)}>同じ分析に再接続</button>}
      {visible && <section className="analysis-result" aria-label="分析結果">
        <h2>{visible.id !== job?.id ? '前回の分析結果' : visible.status === 'completed' ? '分析結果' : '計算済みの出力（要約は未完了）'}</h2>
        <p className="benefit-submitted-query">{visible.question}</p>
        {visible.reply && <AnalysisText>{visible.reply}</AnalysisText>}
        {visible.result && <>
          <dl className="analysis-metrics">{Object.entries(visible.result.metrics).map(([name, value]) =>
            <div key={name}><dt>{name}</dt><dd>{format(value)}</dd></div>)}</dl>
          {visible.result.notes.map((note, index) => <AnalysisText key={index}>{note}</AnalysisText>)}
          <Suspense fallback={<p role="status">グラフを読み込んでいます...</p>}>{visible.result.charts.map(chart =>
            <AnalysisChart key={`${visible.id}:${chart.filename}`} jobId={visible.id} session={session.current} chart={chart} />)}</Suspense>
          {visible.result.tables.map((table, index) => <div className="analysis-table" key={index}>
            <h3>{table.title}</h3><p>{table.total_rows}行中 {table.rows.length}行を表示</p>
            <table><thead><tr>{table.columns.map((column, position) => <th key={position} scope="col">{column}</th>)}</tr></thead>
              <tbody>{table.rows.map((row, position) => <tr key={position}>{row.map((value, column) => <td key={column}>{format(value)}</td>)}</tr>)}</tbody></table>
          </div>)}
        </>}
        {visible.code && <details><summary>生成されたPythonコード</summary><pre>{visible.code}</pre></details>}
      </section>}
    </main>
  </div>;
}
