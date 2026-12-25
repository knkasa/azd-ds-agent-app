import { fireEvent, render, screen, waitFor } from '@testing-library/react';
import { beforeEach, expect, it, vi } from 'vitest';
import AnalysisApp from '../src/AnalysisApp';
import { cancelAnalysis, getAnalysis, startAnalysis, type AnalysisJob } from '../src/analysisApi';

vi.mock('../src/analysisApi', async importOriginal => {
  const actual = await importOriginal<typeof import('../src/analysisApi')>();
  return { ...actual, startAnalysis: vi.fn(), getAnalysis: vi.fn(), cancelAnalysis: vi.fn() };
});
vi.mock('../src/api', async importOriginal => {
  const actual = await importOriginal<typeof import('../src/api')>();
  return { ...actual, reportOperationFailure: vi.fn() };
});
vi.mock('../src/AnalysisChart', () => ({ default: () => <p>Verified chart component</p> }));

const completed: AnalysisJob = {
  id: '11111111-1111-4111-8111-111111111111', question: 'Analyze sales', status: 'completed',
  phase: 'done', attempt: 2, max_attempts: 10, timeout_seconds: 600, created_at: 1,
  elapsed_seconds: 5, data_version: 'sample', reply: 'Revenue increased in this synthetic sample.',
  code: 'emit_result(...)', error: null,
  result: {
    metrics: { 'Revenue (JPY)': 281271950 }, notes: ['Synthetic data'],
    tables: [{ title: 'Monthly sales', columns: ['Month', 'Revenue'], rows: [['2025-01', 100]], total_rows: 24 }],
    charts: [{ title: 'Sales trend', kind: 'plotly', filename: 'chart-1.plotly.json' }],
  },
};
beforeEach(() => {
  vi.mocked(startAnalysis).mockReset();
  vi.mocked(getAnalysis).mockReset();
  vi.mocked(cancelAnalysis).mockReset();
});
function submit() {
  fireEvent.change(screen.getByRole('textbox', { name: '分析したい内容' }), { target: { value: 'Analyze sales' } });
  fireEvent.click(screen.getByRole('button', { name: '分析する' }));
}

it('keeps only the exploration example and leaves its join to the ontology', async () => {
  vi.mocked(startAnalysis).mockResolvedValue(completed);
  render(<AnalysisApp />);
  expect(screen.queryByRole('heading', { name: 'bnlearnで因果分析を試す' })).not.toBeInTheDocument();
  expect(screen.queryByRole('button', { name: 'bnlearnで条件付けと介入を比較' })).not.toBeInTheDocument();
  expect(screen.queryByText(/サンプルは合成データです|Pythonはバックエンドと同じコンテナ/)).not.toBeInTheDocument();
  expect(screen.getByText('機密データを入力しないでください。')).toBeVisible();
  fireEvent.click(screen.getByRole('button', { name: 'bnlearnで因果関係の候補を探索' }));
  expect(startAnalysis).not.toHaveBeenCalled();
  expect(screen.getByRole('textbox', { name: '分析したい内容' }))
    .toHaveProperty('value', expect.stringContaining('bnlearn'));
  expect(screen.getByText(/観測データだけから実際の因果関係は断定できません/)).toBeVisible();
  fireEvent.click(screen.getByRole('button', { name: '分析する' }));
  await screen.findByText(completed.reply);
  expect(startAnalysis).toHaveBeenCalledTimes(1);
  const prompt = vi.mocked(startAnalysis).mock.calls[0][0];
  expect(prompt).not.toContain('dim_productsとfact_salesをProductIDで結合し');
  expect(prompt).not.toMatch(/Category|TotalRevenue|売上|合成データ/);
  expect(prompt).toContain('分析に適した列を5〜6個選び');
  expect(prompt).toContain('条件付き確率');
  expect(screen.getByRole('textbox', { name: '分析したい内容' })).toHaveValue(prompt);
});

it('places the table-preview example first and fills it as written', () => {
  render(<AnalysisApp />);
  const label = 'どういった表データがあるか一部見せて';
  const examples = screen.getByRole('button', { name: label }).parentElement!;
  expect(examples.querySelector('button')).toHaveTextContent(label);
  expect(examples.textContent).not.toMatch(/売上|商品/);
  fireEvent.click(screen.getByRole('button', { name: label }));
  expect(screen.getByRole('textbox', { name: '分析したい内容' })).toHaveValue(label);
  fireEvent.click(screen.getByRole('button', { name: '数値列の外れ値を調べて' }));
  expect(screen.getByRole('textbox', { name: '分析したい内容' })).toHaveValue('数値列の外れ値を調べて');
  expect(startAnalysis).not.toHaveBeenCalled();
});

it('renders a real result contract, summary, bounded table and chart', async () => {
  vi.mocked(startAnalysis).mockResolvedValue(completed);
  render(<AnalysisApp />);
  submit();
  expect(await screen.findByText(completed.reply)).toBeVisible();
  expect(screen.getByText('281,271,950')).toBeVisible();
  expect(screen.getByText('24行中 1行を表示')).toBeVisible();
  expect(await screen.findByText('Verified chart component')).toBeVisible();
  expect(startAnalysis).toHaveBeenCalledTimes(1);
  expect(getAnalysis).not.toHaveBeenCalled();
});

it.each(['newlines', 'escaped newlines', 'escaped CRLF'])(
  'renders Japanese Markdown summaries with %s as headings, emphasis, lists and tables',
  async encoding => {
    const markdown = [
      '## 探索結果', '', '**合成データ**の結果です。', '',
      '- ノード数: 4', '- 辺数: 4', '',
      '| 条件 | 確率 |', '| --- | ---: |', '| 家電 | 0.8791 |',
    ].join('\n');
    const reply = encoding === 'newlines' ? markdown
      : markdown.replace(/\n/g, encoding === 'escaped CRLF' ? '\\r\\n' : '\\n');
    vi.mocked(startAnalysis).mockResolvedValue({ ...completed, reply, result: null });
    render(<AnalysisApp />);
    submit();
    expect(await screen.findByRole('heading', { name: '探索結果' })).toBeVisible();
    expect(screen.getByText('合成データ', { selector: 'strong' })).toBeVisible();
    expect(screen.getAllByRole('listitem')).toHaveLength(2);
    expect(screen.getByRole('columnheader', { name: '確率' })).toBeVisible();
    expect(screen.getByRole('cell', { name: '0.8791' })).toBeVisible();
    expect(screen.getByRole('region', { name: '分析結果' })).not.toHaveTextContent('\\n');
  },
);

it('repairs prose newlines without changing code escapes or structured source values', async () => {
  const path = 'C:\\new\\reports.csv';
  const code = "import re\npattern = r'\\n\\n'";
  const reply = '## コード例\\n\\n`\\n` と `' + path + '` はそのままです。'
    + '\n\n```python\n' + code + '\n```\n\n## 解釈\\n\\n合成データです。';
  vi.mocked(startAnalysis).mockResolvedValue({
    ...completed, reply, code,
    result: {
      metrics: { 'Revenue (JPY)': 281271950 },
      notes: ['**注記**\\n\\n因果関係は断定できません。'],
      tables: [{ title: '元データ', columns: ['パス', '文字列'], rows: [[path, '\\n']], total_rows: 1 }],
      charts: [],
    },
  });
  const { container } = render(<AnalysisApp />);
  submit();
  expect(await screen.findByRole('heading', { name: '解釈' })).toBeVisible();
  expect(screen.getByText('\\n', { selector: 'code' })).toBeVisible();
  expect(screen.getByText(path, { selector: 'code' })).toBeVisible();
  expect(container.querySelector('.analysis-summary pre code')).toHaveProperty('textContent', code + '\n');
  expect(container.querySelector('details pre')).toHaveProperty('textContent', code);
  expect(screen.getByRole('cell', { name: path })).toBeVisible();
  expect(screen.getByRole('cell', { name: '\\n' })).toBeVisible();
  expect(screen.getByText('注記', { selector: 'strong' })).toBeVisible();
  expect(screen.getByText('因果関係は断定できません。')).toBeVisible();
});

it('does not create executable HTML, images or navigation from model Markdown', async () => {
  const reply = '## 注意\n\n<script>window.analysisInjected = true</script>\n\n'
    + '<img src="https://example.com/tracker.png" onerror="alert(1)">\n\n'
    + '![画像](https://example.com/tracker.png)\n\n[外部リンク](https://example.com)';
  vi.mocked(startAnalysis).mockResolvedValue({ ...completed, reply, result: null });
  const { container } = render(<AnalysisApp />);
  submit();
  expect(await screen.findByRole('heading', { name: '注意' })).toBeVisible();
  expect(screen.getByText('外部リンク')).toBeVisible();
  expect(container.querySelector('.analysis-summary script, .analysis-summary img, .analysis-summary a')).toBeNull();
});

it('preserves IME composition and prevents duplicate submissions', async () => {
  vi.mocked(startAnalysis).mockResolvedValue(completed);
  render(<AnalysisApp />);
  const input = screen.getByRole('textbox', { name: '分析したい内容' });
  fireEvent.change(input, { target: { value: 'Analyze sales' } });
  fireEvent.keyDown(input, { key: 'Enter', isComposing: true, keyCode: 229 });
  expect(startAnalysis).not.toHaveBeenCalled();
  fireEvent.keyDown(input, { key: 'Enter', isComposing: false });
  fireEvent.keyDown(input, { key: 'Enter', isComposing: false });
  await screen.findByText(completed.reply);
  expect(startAnalysis).toHaveBeenCalledTimes(1);
});

it('cancels the backend job, not just the polling request', async () => {
  vi.mocked(startAnalysis).mockResolvedValue({ ...completed, status: 'running', phase: 'executing', result: null, reply: '' });
  vi.mocked(cancelAnalysis).mockResolvedValue({
    ...completed, status: 'cancelled', phase: 'cancelled', result: null, reply: '',
    error: { code: 'analysis_cancelled', message: 'Analysis was cancelled.' },
  });
  render(<AnalysisApp />);
  submit();
  await waitFor(() => expect(screen.getByRole('button', { name: 'キャンセル' })).toBeEnabled());
  fireEvent.click(screen.getByRole('button', { name: 'キャンセル' }));
  expect(await screen.findByText(/キャンセル済み/)).toBeVisible();
  await waitFor(() => expect(screen.getByRole('button', { name: '分析する' })).toBeEnabled());
  expect(cancelAnalysis).toHaveBeenCalledWith(completed.id, expect.stringMatching(/^[0-9a-f-]{36}$/));
});

it('reconnects to an existing job after a polling error without another paid generation', async () => {
  vi.mocked(startAnalysis).mockResolvedValue({ ...completed, status: 'running', phase: 'generating', result: null, reply: '' });
  vi.mocked(getAnalysis).mockRejectedValueOnce(new Error('Temporary network failure')).mockResolvedValue(completed);
  render(<AnalysisApp />);
  submit();
  expect(await screen.findByText('Temporary network failure', {}, { timeout: 2500 })).toBeVisible();
  fireEvent.click(screen.getByRole('button', { name: '同じ分析に再接続' }));
  expect(await screen.findByText(completed.reply, {}, { timeout: 2500 })).toBeVisible();
  expect(startAnalysis).toHaveBeenCalledTimes(1);
  expect(getAnalysis).toHaveBeenCalledTimes(2);
});
