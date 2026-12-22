import { act, fireEvent, render, screen, waitFor, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import App from '../src/KnowledgeChat';
import { getCategories } from '../src/api';
import { answer, jsonResponse, pendingFetch } from './fixtures';
import type { Source } from '../src/api';
import * as pdf from '../src/pdf';

vi.mock('../src/api', async (importOriginal) => ({
  ...await importOriginal<typeof import('../src/api')>(),
  getCategories: vi.fn(),
}));

beforeEach(() => {
  vi.mocked(getCategories).mockReset().mockResolvedValue([
    { id: 'ガバナンス', name: 'ガバナンス' }, { id: '人事・労務', name: '人事・労務' }, { id: 'システム', name: 'システム' },
  ]);
});

// Testing Library normalizes rendered whitespace, including newlines. Match the
// complete normalized answer while preserving multiline text in the UI itself.
const answerText = answer.answer.replace(/\s+/g, ' ');

async function ask(text = 'What are my benefits?') {
  const user = userEvent.setup();
  await user.type(screen.getByRole('textbox', { name: '文書への質問' }), text);
  await user.click(screen.getByRole('button', { name: '質問を送信' }));
  return user;
}

describe('knowledge chat', () => {
  it('opens the guide from the left navigation and preserves the draft and category on close', async () => {
    const user = userEvent.setup();
    render(<App />);
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    await screen.findByRole('option', { name: '人事・労務' });
    await user.selectOptions(screen.getByLabelText('カテゴリ'), '人事・労務');
    await user.type(screen.getByRole('textbox', { name: '文書への質問' }), '入力途中の質問');
    const trigger = within(screen.getByRole('complementary', { name: 'ワークスペース' })).getByRole('button', { name: '使い方' });
    await user.click(trigger);
    const guide = screen.getByRole('dialog', { name: '使い方' });
    expect(within(guide).getByRole('heading', { name: 'はじめに：プレビュー公開について' })).toBeVisible();
    expect(within(guide).getByText(/検証用の小規模な構成/)).toBeVisible();
    expect(within(guide).getByRole('button', { name: '使い方を閉じる' })).toHaveFocus();
    await user.click(within(guide).getByRole('button', { name: '使い方を閉じる' }));
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    expect(trigger).toHaveFocus();
    expect(screen.getByRole('textbox', { name: '文書への質問' })).toHaveValue('入力途中の質問');
    expect(screen.getByLabelText('カテゴリ')).toHaveValue('人事・労務');
  });

  it('opens the same guide from the mobile header and exposes all five sections', async () => {
    const user = userEvent.setup();
    render(<App />);
    await user.click(within(screen.getByRole('banner')).getByRole('button', { name: '使い方' }));
    const guide = screen.getByRole('dialog', { name: '使い方' });
    expect(guide.querySelectorAll('details')).toHaveLength(5);
    for (const section of ['基本的な使い方', '登録ドキュメントとカテゴリ', '引用元とPDF', '利用上の注意']) {
      await user.click(within(guide).getByText(section, { selector: 'summary h3' }));
    }
    const table = within(guide).getByRole('table', { name: '登録ドキュメント4件とカテゴリ' });
    expect(within(table).getAllByRole('row')).toHaveLength(5);
    expect(within(table).getByText(/AI事業者ガイドライン/)).toBeVisible();
    expect(within(table).getAllByText('システム')).toHaveLength(2);
    expect(within(guide).getByText(/前の質問・回答は引き継がれない/)).toBeVisible();
    expect(within(guide).getByText('本ツールを利用が認められていない方へ共有・提供しないでください。')).toBeVisible();
    fireEvent(guide, new Event('cancel', { cancelable: true }));
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
  });

  it('keeps an in-flight answer and its history when opening and closing the guide', async () => {
    let resolveResponse!: (response: Response) => void;
    const fetchMock = vi.fn().mockImplementation(() => new Promise<Response>((resolve) => { resolveResponse = resolve; }));
    vi.stubGlobal('fetch', fetchMock);
    const user = userEvent.setup();
    render(<App />);
    await ask('就業規則について教えてください。');
    const trigger = within(screen.getByRole('complementary', { name: 'ワークスペース' })).getByRole('button', { name: '使い方' });
    await user.click(trigger);
    expect(fetchMock).toHaveBeenCalledOnce();
    expect(fetchMock.mock.calls[0][1].signal.aborted).toBe(false);
    await act(async () => { resolveResponse(jsonResponse({ ...answer, sources: [] })); });
    expect(screen.getByRole('dialog', { name: '使い方' })).toBeVisible();
    await user.click(screen.getByRole('button', { name: '使い方を閉じる' }));
    await user.click(trigger);
    await user.keyboard('{Escape}');
    expect(screen.queryByRole('dialog')).not.toBeInTheDocument();
    expect(trigger).toHaveFocus();
    expect(await screen.findByText(answerText)).toBeVisible();
    expect(screen.getByRole('heading', { name: '就業規則について教えてください。' })).toBeVisible();
    expect(fetchMock).toHaveBeenCalledOnce();
  });

  it('renders Markdown without inline citations or unsafe HTML, images or links', async () => {
    const marker = '[0:0\u2020source]';
    const text = `# 適用条件\n\n---\n\n**重要な条件${marker}を確認**してください。\n\n---\n\n## まとめ\n\n- **条件を確認します。**${marker}\n\n---\n\n## 検索のヒント\n\n1. 適用条件は何ですか？\n2. 例外はありますか？\n\n<script>alert(1)</script><img src="https://evil.test/pixel">\n\n[外部リンク](https://evil.test) ![画像](https://evil.test/image)`;
    const response = { ...answer, answer: text, sources: [{
      title: 'Guide.pdf', url: null, start_index: text.indexOf(marker), end_index: text.indexOf(marker) + marker.length,
      document_match: { status: 'confirmed', document_ids: ['chunk-a'], reason: 'explicit_reference' },
      preview: { status: 'confirmed', document_id: 'chunk-a', page_number: 2, reason: 'verified_reference' },
    }] };
    vi.stubGlobal('fetch', vi.fn().mockImplementation((_url, options) => options.method === 'POST'
      ? Promise.resolve(jsonResponse(response)) : pendingFetch(_url, options)));
    const view = render(<App />);
    await ask();
    expect(await screen.findByRole('heading', { name: '適用条件' })).toBeVisible();
    expect(screen.getByRole('heading', { name: 'まとめ' })).toBeVisible();
    expect(screen.getByRole('heading', { name: '検索のヒント' })).toBeVisible();
    const content = view.container.querySelector('.answer-markdown')!;
    expect(content.querySelectorAll('hr')).toHaveLength(3);
    expect(content.querySelectorAll('ol li')).toHaveLength(2);
    expect(content.querySelectorAll('strong')).toHaveLength(2);
    expect(within(content as HTMLElement).queryByRole('button')).not.toBeInTheDocument();
    expect(content.querySelector('strong')).toHaveTextContent('重要な条件を確認');
    expect(content).not.toHaveTextContent(/†|\[0:|［1］/);
    expect(content.querySelector('script, img, a')).toBeNull();
    expect(content).not.toHaveTextContent('alert(1)');
  });

  it('opens one preview per document and navigates its hits in score order without reloading', async () => {
    const first = '[4:0\u2020source]';
    const second = '\u30104:1\u2020Guide.pdf\u3011';
    const text = `First ${first}. Next ${second}. Again ${first}.`;
    const source = (marker: string, documentId: string, page: number, repeated = false): Source => {
      const index = repeated ? text.lastIndexOf(marker) : text.indexOf(marker);
      return {
        document_key: 'a'.repeat(64),
        search_score: page === 9 ? 3.8 : page === 5 ? 1.99 : page === 7 ? 2 : 2.5,
        title: 'Guide.pdf', url: null, start_index: index, end_index: index + marker.length,
        document_match: { status: 'confirmed', document_ids: [documentId], reason: 'explicit_reference' },
        preview: { status: 'confirmed', document_id: documentId, page_number: page, reason: 'verified_reference' },
      };
    };
    const response = { ...answer, answer: text, sources: [
      source(second, 'chunk-b', 9), source(first, 'chunk-a', 3), source(first, 'chunk-a', 3, true),
      { ...source(first, 'chunk-low', 5), start_index: null, end_index: null },
      { ...source(first, 'chunk-edge', 7), start_index: null, end_index: null },
    ] };
    vi.stubGlobal('fetch', vi.fn().mockImplementation((_url, options) => options.method === 'POST'
      ? Promise.resolve(jsonResponse(response)) : pendingFetch(_url, options)));
    vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockReturnValue({} as CanvasRenderingContext2D);
    const task = () => ({
      promise: Promise.resolve({ numPages: 12, getPage: vi.fn().mockResolvedValue({
        getViewport: ({ scale }: { scale: number }) => ({ width: 600 * scale, height: 800 * scale }),
        render: () => ({ promise: Promise.resolve(), cancel: vi.fn() }),
      }) }),
      destroy: vi.fn().mockResolvedValue(undefined),
    });
    const load = vi.spyOn(pdf, 'loadPdf').mockImplementation(async () => task() as never);
    const view = render(<App />);
    await ask();
    await screen.findByRole('button', { name: /^PDFを開く/ });
    expect(screen.queryByRole('button', { name: /^引用元/ })).not.toBeInTheDocument();
    expect(view.container.querySelector('.answer-text')).not.toHaveTextContent(/4:|source|Guide.pdf/);
    const cards = screen.getByRole('region', { name: '回答の引用元' });
    expect(within(cards).getAllByRole('listitem')).toHaveLength(1);
    expect(within(cards).getByLabelText('引用元1')).toHaveTextContent('\uFF3B1\uFF3D');
    expect(within(cards).queryByLabelText('引用元2')).not.toBeInTheDocument();
    expect(within(cards).queryByText(/Character range/)).not.toBeInTheDocument();
    expect(within(cards).getAllByRole('button')).toHaveLength(1);
    expect(within(cards).getByText('検索ヒット：9ページ、3ページ、7ページ')).toBeVisible();
    await userEvent.click(within(cards).getByRole('button', { name: /^PDFを開く/ }));
    await waitFor(() => expect(screen.getByRole('spinbutton', { name: 'ページ' })).toHaveValue(9));
    const hits = screen.getByRole('navigation', { name: '検索でヒットしたページ' });
    expect(within(hits).getAllByRole('button').map(button => button.getAttribute('aria-label')))
      .toEqual(['9ページを表示', '3ページを表示', '7ページを表示']);
    for (const page of [3, 9]) {
      await userEvent.click(within(hits).getByRole('button', { name: `${page}ページを表示` }));
      await waitFor(() => expect(screen.getByRole('spinbutton', { name: 'ページ' })).toHaveValue(page));
    }
    expect(load).toHaveBeenCalledOnce();
    expect(load.mock.lastCall?.[0]).toBe('/api/sources/chunk-b/pdf');
  });

  it('shows the answer without waiting for the first-source prefetch and aborts it on reset', async () => {
    const response = { ...answer, sources: ['chunk-a', 'chunk-b'].map(documentId => ({
      title: 'Synthetic.pdf', url: null, start_index: 0, end_index: 1,
      document_match: { status: 'ambiguous', document_ids: [documentId], reason: 'url_candidates_only' },
      preview: { status: 'ambiguous', document_id: documentId, page_number: null, reason: 'explicit_reference_required' },
    })) };
    const fetchMock = vi.fn().mockImplementation((_url, options) => options.method === 'POST'
      ? Promise.resolve(jsonResponse(response)) : pendingFetch(_url, options));
    vi.stubGlobal('fetch', fetchMock);
    const view = render(<App />);
    await ask();
    expect(await screen.findByText(answerText)).toBeVisible();
    await waitFor(() => expect(fetchMock).toHaveBeenCalledTimes(2));
    const [url, options] = fetchMock.mock.calls[1];
    expect(url).toContain('/api/sources/chunk-a/pdf');
    expect(options.method).toBe('GET');
    expect(options.signal.aborted).toBe(false);
    await userEvent.click(screen.getByRole('button', { name: '新しい質問' }));
    expect(options.signal.aborted).toBe(true);
    view.unmount();
  });

  it('discards the previous prefetch before submitting a new question', async () => {
    const response = { ...answer, sources: [{
      title: 'Synthetic.pdf', url: null, start_index: 0, end_index: 1,
      document_match: { status: 'ambiguous', document_ids: ['chunk-a'], reason: 'url_candidates_only' },
      preview: { status: 'ambiguous', document_id: 'chunk-a', page_number: null, reason: 'explicit_reference_required' },
    }] };
    const fetchMock = vi.fn().mockResolvedValueOnce(jsonResponse(response)).mockImplementation(pendingFetch);
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    await ask();
    await screen.findByText(answerText);
    await waitFor(() => expect(fetchMock).toHaveBeenCalledTimes(2));
    const previousSignal = fetchMock.mock.calls[1][1].signal;
    await ask('Another question');
    expect(previousSignal.aborted).toBe(true);
  });

  it('discards private prefetch data when leaving the page', async () => {
    const response = { ...answer, sources: [{
      title: 'Synthetic.pdf', url: null, start_index: 0, end_index: 1,
      document_match: { status: 'ambiguous', document_ids: ['chunk-a'], reason: 'url_candidates_only' },
      preview: { status: 'ambiguous', document_id: 'chunk-a', page_number: null, reason: 'explicit_reference_required' },
    }] };
    const fetchMock = vi.fn().mockResolvedValueOnce(jsonResponse(response)).mockImplementation(pendingFetch);
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    await ask();
    await screen.findByText(answerText);
    await waitFor(() => expect(fetchMock).toHaveBeenCalledTimes(2));
    const signal = fetchMock.mock.calls[1][1].signal;
    act(() => { window.dispatchEvent(new Event('pagehide')); });
    expect(signal.aborted).toBe(true);
  });

  it('does not start prefetching when an answer arrives in a hidden tab', async () => {
    vi.spyOn(window.document, 'visibilityState', 'get').mockReturnValue('hidden');
    const response = { ...answer, sources: [{
      title: 'Synthetic.pdf', url: null, start_index: 0, end_index: 1,
      document_match: { status: 'ambiguous', document_ids: ['chunk-a'], reason: 'url_candidates_only' },
      preview: { status: 'ambiguous', document_id: 'chunk-a', page_number: null, reason: 'explicit_reference_required' },
    }] };
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse(response));
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    await ask();
    await screen.findByText(answerText);
    expect(fetchMock).toHaveBeenCalledOnce();
  });

  it('loads category choices, sends the selected category, and can return to all categories', async () => {
    const fetchMock = vi.fn().mockImplementation(() => Promise.resolve(jsonResponse()));
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    const selector = screen.getByRole('combobox', { name: 'カテゴリ' });
    expect(selector).toHaveValue('');
    await waitFor(() => expect(selector).toBeEnabled());
    await userEvent.selectOptions(selector, '人事・労務');
    await ask('Manual question');
    await screen.findByText(answerText);
    await userEvent.selectOptions(selector, '');
    await ask('All documents');
    await waitFor(() => expect(screen.getAllByText(answerText)).toHaveLength(2));
    expect(fetchMock.mock.calls.map((call) => JSON.parse(call[1].body))).toEqual([
      { question: 'Manual question', category: '人事・労務' }, { question: 'All documents' },
    ]);
  });

  it('offers retry when categories fail while preserving all-category chat', async () => {
    vi.mocked(getCategories).mockRejectedValueOnce(new Error('internal detail')).mockResolvedValueOnce([{ id: 'ガバナンス', name: 'ガバナンス' }]);
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse()));
    render(<App />);
    expect(await screen.findByText(/カテゴリを取得できませんでした/)).toBeVisible();
    expect(screen.getByRole('combobox', { name: 'カテゴリ' })).toBeDisabled();
    await ask();
    expect(await screen.findByText(answerText)).toBeVisible();
    await userEvent.click(screen.getByRole('button', { name: '再試行' }));
    await waitFor(() => expect(screen.getByRole('combobox', { name: 'カテゴリ' })).toBeEnabled());
    expect(screen.getByRole('option', { name: 'ガバナンス' })).toBeInTheDocument();
  });

  it('restores the original category when retrying an earlier failed question', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({ error: { message: 'Try later.' } }, 503)));
    render(<App />);
    const selector = screen.getByRole('combobox', { name: 'カテゴリ' });
    await waitFor(() => expect(selector).toBeEnabled());
    await userEvent.selectOptions(selector, 'システム');
    await ask();
    await screen.findByRole('alert');
    await userEvent.selectOptions(selector, '人事・労務');
    await userEvent.click(screen.getByRole('button', { name: 'この質問をもう一度入力' }));
    expect(selector).toHaveValue('システム');
  });

  it('shows Knowledge branding, minimal navigation, and input notices', () => {
    render(<App />);
    expect(screen.getByRole('heading', { level: 1 })).toHaveTextContent(/^Knowledge Assistant$/);
    expect(screen.getByRole('link', { name: 'Knowledge Assistant ホーム' })).toBeInTheDocument();
    expect(screen.getByText('Knowledge Workspace')).toBeInTheDocument();
    expect(screen.getByRole('option', { name: '指定なし' })).toHaveValue('');
    expect(screen.getByText('社内ナレッジを活用したAIアシスタント')).toBeVisible();
    expect(screen.getByRole('banner')).not.toHaveTextContent('文書に基づく回答');
    expect(screen.getByRole('region', { name: '◆注意点◆' })).toBeVisible();
    expect(screen.getByRole('main')).toContainElement(screen.getByRole('region', { name: '◆注意点◆' }));
    expect(screen.getByText('顧客情報（証券番号等）の入力はしないでください')).toBeVisible();
    expect(screen.getByText('入力した内容はログに保存されます。')).toBeVisible();
    for (const text of ['文書ナレッジ', '文書チャット', '必要な情報を、', '履歴はこのタブ内のみで保持', '質問の例です。回答は登録された文書の内容によって異なります。', '質問は毎回独立して処理されます。過去の回答は送信されません。', '非公開文書の参照には、適切なAzureアクセス権限が必要です。']) {
      expect(screen.queryByText(text)).not.toBeInTheDocument();
    }
    expect(screen.getByText('AIの回答には誤りが含まれる場合があります。重要な情報は引用元を確認してください。')).toBeVisible();
    expect(screen.getByRole('textbox', { name: '文書への質問' })).toHaveAttribute('maxLength', '4000');
    expect(screen.getByRole('textbox')).toHaveAttribute('rows', '2');
    expect(screen.queryByText(/Enterで送信/)).not.toBeInTheDocument();
    expect(screen.getByRole('textbox')).not.toHaveAttribute('aria-describedby');
    expect(screen.getByRole('textbox').closest('main')).toBeNull();
    expect(screen.getByText('文書への質問')).toHaveClass('sr-only');
    expect(screen.queryByText(/0 \/ 4,000/)).not.toBeInTheDocument();
    expect(screen.getByRole('status')).toHaveAttribute('aria-live', 'polite');
    expect(screen.getByRole('button', { name: '質問を送信' })).toBeDisabled();
  });

  it.each([
    ['AIガイドライン', 'AI事業者ガイドラインの目的と主な留意点を教えてください。'],
    ['就業規則', 'モデル就業規則における労働時間と休暇の規定を教えてください。'],
    ['第一生命のAI活用', 'AI-OCR基盤更改とデジタルバディ導入の目的をそれぞれ教えてください。'],
  ])('prefills the %s suggestion without making a request', async (label, question) => {
    const fetchMock = vi.fn();
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    await userEvent.click(screen.getByRole('button', { name: new RegExp(label) }));
    expect(screen.getByRole('textbox')).toHaveValue(question);
    expect(screen.getByRole('textbox')).toHaveFocus();
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it('shows plain-text answers, minimal source cards, and safe links', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse()));
    render(<App />);
    await ask();
    expect(await screen.findByText(answerText)).toBeVisible();
    expect(screen.getByText(/^Assistant/)).toBeVisible();
    expect(screen.queryByRole('heading', { name: '質問と回答' })).not.toBeInTheDocument();
    expect(screen.getByRole('region', { name: '回答の引用元' })).toBeVisible();
    expect(screen.queryByText(/Character range/)).not.toBeInTheDocument();
    const link = screen.getByRole('link', { name: /example.com/ });
    expect(link).toHaveAttribute('href', 'https://example.com/benefits');
    expect(link).toHaveAttribute('rel', 'noopener noreferrer');
    expect(link).toHaveAttribute('referrerpolicy', 'no-referrer');
    expect(screen.getByText('非公開文書・Azureへのサインインが必要です')).toBeVisible();
    expect(screen.queryByText(/リクエストID：/)).not.toBeInTheDocument();
    expect(screen.queryByText(/request-123/)).not.toBeInTheDocument();
    expect(screen.queryByRole('region', { name: '◆注意点◆' })).not.toBeInTheDocument();
    expect(screen.getByRole('status')).toHaveTextContent('回答を表示しました。引用元は2件です。');
  });

  it('sends each turn independently while keeping a local visual history', async () => {
    const fetchMock = vi.fn().mockImplementation(() => Promise.resolve(jsonResponse()));
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    await ask('First question');
    await screen.findByText(answerText);
    await ask('Second question');
    await waitFor(() => expect(screen.getAllByText(answerText)).toHaveLength(2));
    expect(fetchMock.mock.calls.map((call) => JSON.parse(call[1].body))).toEqual([
      { question: 'First question' }, { question: 'Second question' },
    ]);
  });

  it('announces loading, prevents duplicates, and supports cancel', async () => {
    const fetchMock = vi.fn(pendingFetch);
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    const user = await ask();
    expect(screen.getByRole('status')).toHaveTextContent('文書を検索し、回答を作成しています。');
    expect(screen.queryByRole('region', { name: '◆注意点◆' })).not.toBeInTheDocument();
    expect(screen.queryByText('最大150秒かかることがあります。')).not.toBeInTheDocument();
    await user.type(screen.getByRole('textbox'), 'Next question{Enter}');
    expect(fetchMock).toHaveBeenCalledTimes(1);
    await user.click(screen.getByRole('button', { name: '送信をキャンセル' }));
    expect(await screen.findByText('送信をキャンセルしました。いつでも再度質問できます。')).toBeVisible();
    expect(screen.getByRole('status')).toHaveTextContent('送信をキャンセルしました。');
    expect(screen.getByRole('textbox')).toHaveValue('Next question');
    expect(screen.getByRole('textbox')).toHaveFocus();
    expect(screen.queryByRole('region', { name: '◆注意点◆' })).not.toBeInTheDocument();
    await user.click(screen.getByRole('button', { name: '新しい質問' }));
    expect(screen.getByRole('region', { name: '◆注意点◆' })).toBeVisible();
  });

  it('shows a timeout as a recoverable error', async () => {
    vi.useFakeTimers();
    vi.stubGlobal('fetch', vi.fn(pendingFetch));
    render(<App />);
    fireEvent.change(screen.getByRole('textbox'), { target: { value: 'Benefits?' } });
    fireEvent.click(screen.getByRole('button', { name: '質問を送信' }));
    await act(async () => { await vi.advanceTimersByTimeAsync(150_000); });
    expect(screen.getByRole('alert')).toHaveTextContent('150秒以内に応答がありませんでした');
    expect(screen.getByRole('button', { name: 'この質問をもう一度入力' })).toBeEnabled();
  });

  it('shows contract errors without request IDs, then can retry successfully', async () => {
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(jsonResponse({
        error: { code: 'service_unavailable', message: 'The upstream service is unavailable.' },
        request_id: 'error-42',
      }, 503))
      .mockResolvedValueOnce(jsonResponse());
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    const user = await ask();
    const alert = await screen.findByRole('alert');
    expect(alert).toHaveTextContent('現在サービスを利用できません');
    expect(screen.queryByText(/リクエストID：/)).not.toBeInTheDocument();
    expect(screen.queryByText(/error-42/)).not.toBeInTheDocument();
    expect(screen.queryByRole('region', { name: '◆注意点◆' })).not.toBeInTheDocument();
    await user.click(within(alert).getByRole('button', { name: 'この質問をもう一度入力' }));
    expect(screen.getByRole('textbox')).toHaveValue('What are my benefits?');
    await user.click(screen.getByRole('button', { name: '質問を送信' }));
    expect(await screen.findByText(answerText)).toBeVisible();
  });

  it('never renders nested diagnostics, validation input, or unsafe request IDs', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({
      error: { code: 'upstream_failure', message: { secret: 'do-not-render-message' }, traceback: 'do-not-render-trace' },
      detail: [{ msg: 'do-not-render-validation', input: 'do-not-render-input' }],
      request_id: 'https://internal.example/?sig=do-not-render-id',
    }, 502)));
    const { container } = render(<App />);
    await ask();
    expect(await screen.findByRole('alert')).toHaveTextContent('回答を取得できませんでした。もう一度お試しください。');
    expect(container.innerHTML).not.toContain('do-not-render');
    expect(screen.queryByText(/リクエストID：/)).not.toBeInTheDocument();
  });

  it('uses a Japanese error instead of displaying server markup', async () => {
    const message = '<img src=x onerror=alert(1)>';
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({
      error: { code: 'invalid_request', message }, request_id: 'safe-request-id',
    }, 422)));
    const { container } = render(<App />);
    await ask();
    expect(await screen.findByRole('alert')).toHaveTextContent('入力内容を確認して、もう一度お試しください。');
    expect(container.textContent).not.toContain(message);
    expect(container.querySelector('img')).toBeNull();
  });

  it('bounds pasted questions to 4,000 characters and rejects whitespace', async () => {
    const fetchMock = vi.fn();
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    const textbox = screen.getByRole('textbox');
    fireEvent.change(textbox, { target: { value: 'x'.repeat(4_001) } });
    expect(textbox).toHaveValue('x'.repeat(4_000));
    expect(screen.queryByText('4,000 / 4,000')).not.toBeInTheDocument();
    fireEvent.change(textbox, { target: { value: '  ' } });
    fireEvent.submit(textbox.closest('form')!);
    expect(screen.getByRole('alert')).toHaveTextContent('質問を1～4,000文字で入力してください。');
    expect(textbox).toHaveAttribute('aria-invalid', 'true');
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it('supports Enter to send and Shift+Enter for a new line', async () => {
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse());
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    const user = userEvent.setup();
    await user.type(screen.getByRole('textbox'), 'Line one{Shift>}{Enter}{/Shift}Line two');
    expect(screen.getByRole('textbox')).toHaveValue('Line one\nLine two');
    expect(fetchMock).not.toHaveBeenCalled();
    await user.keyboard('{Enter}');
    expect(await screen.findByText(answerText)).toBeVisible();
    expect(JSON.parse(fetchMock.mock.calls[0][1].body)).toEqual({ question: 'Line one\nLine two' });
  });

  it('does not send on IME confirmation and sends the completed Japanese question unchanged', async () => {
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse());
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    const textbox = screen.getByRole('textbox', { name: '文書への質問' });
    fireEvent.change(textbox, { target: { value: '有給休暇について教えてください。' } });
    fireEvent.compositionStart(textbox);
    fireEvent.keyDown(textbox, { key: 'Enter', isComposing: true });
    expect(fetchMock).not.toHaveBeenCalled();
    fireEvent.compositionEnd(textbox);
    await userEvent.click(screen.getByRole('button', { name: '質問を送信' }));
    await screen.findByText(answerText);
    expect(JSON.parse(fetchMock.mock.calls[0][1].body)).toEqual({ question: '有給休暇について教えてください。' });
  });

  it('renders untrusted question and source title as text and drops raw HTML in answers', async () => {
    const payload = '<img src=x onerror=alert(1)>';
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({ ...answer, answer: payload, sources: [{ title: payload, url: 'javascript:alert(1)', start_index: null, end_index: null }] })));
    const { container } = render(<App />);
    await ask(payload);
    await waitFor(() => expect(screen.getAllByText(payload)).toHaveLength(2));
    expect(container.querySelector('.answer-markdown')).toBeEmptyDOMElement();
    expect(container.querySelector('img')).toBeNull();
    expect(screen.queryByRole('link', { name: /javascript/ })).not.toBeInTheDocument();
    expect(screen.getByText('安全性を確認できないか、未対応のリンクです')).toBeVisible();
  });

  it('never exposes a Blob SAS URL as a public link', async () => {
    const url = 'https://private.blob.core.windows.net/files/guide.pdf?sig=do-not-render';
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({ ...answer, sources: [{ ...answer.sources[0], url }] })));
    const { container } = render(<App />);
    await ask();
    expect(await screen.findByText('非公開文書・Azureへのサインインが必要です')).toBeVisible();
    expect(container.innerHTML).not.toContain('do-not-render');
    expect(screen.queryByRole('link', { name: /blob.core/ })).not.toBeInTheDocument();
  });

  it.each(['evilblob.core.windows.net', 'account.blob.core.windows.net.evil.example'])('does not give a Blob lookalike a private source badge: %s', async (hostname) => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({
      ...answer, sources: [{ ...answer.sources[0], url: `https://${hostname}/doc` }],
    })));
    render(<App />);
    await ask();
    expect(await screen.findByRole('link', { name: new RegExp(hostname.replace(/\./g, '\\.')) })).toHaveAttribute('href', `https://${hostname}/doc`);
    expect(screen.queryByText('非公開文書・Azureへのサインインが必要です')).not.toBeInTheDocument();
  });

  it('warns when an answer has no sources', async () => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({ ...answer, sources: [] })));
    render(<App />);
    await ask();
    expect(await screen.findByText('引用元がありません。重要な情報は別途確認してください。')).toBeVisible();
  });

  it('clears history and ignores a stale response after reset', async () => {
    let resolve: (response: Response) => void = () => {};
    const fetchMock = vi.fn().mockImplementation(() => new Promise<Response>((done) => { resolve = done; }));
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    const user = await ask();
    await user.click(screen.getByRole('button', { name: '新しい質問' }));
    expect(fetchMock.mock.calls[0][1].signal.aborted).toBe(true);
    await act(async () => { resolve(jsonResponse()); });
    expect(screen.getByRole('heading', { level: 1 })).toHaveTextContent('Knowledge Assistant');
    expect(screen.queryByText(answerText)).not.toBeInTheDocument();
    expect(screen.getByRole('textbox')).toHaveFocus();
  });

  it('aborts an outstanding request on unmount', async () => {
    const fetchMock = vi.fn(pendingFetch);
    vi.stubGlobal('fetch', fetchMock);
    const view = render(<App />);
    await ask();
    view.unmount();
    expect(fetchMock.mock.calls[0][1]?.signal?.aborted).toBe(true);
    await act(async () => {});
  });
});