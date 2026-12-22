import { act, fireEvent, render, screen, within } from '@testing-library/react';
import userEvent from '@testing-library/user-event';
import { describe, expect, it, vi } from 'vitest';
import App from '../src/App';
import { jsonResponse, pendingFetch } from './fixtures';
import { conversationA, conversationB, searchContext, serviceAgent, serviceRow, serviceTable } from './serviceChatFixtures';

const messageInput = () => screen.getByRole('textbox', { name: 'メッセージ' });
async function send(message = '東京で家族向けのレジャーを安い順に探して') {
  fireEvent.change(messageInput(), { target: { value: message } });
  await userEvent.click(screen.getByRole('button', { name: '送信' }));
}

// This suite covers only the Benefit agent screen. Legacy APIs and KnowledgeChat
// retain their separate, unchanged suites.
describe('Benefit Search agent conversation', () => {
  it('shows Japanese branding, mapped examples and a not-searched state without fetching', () => {
    const fetchMock = vi.fn();
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    expect(screen.getByRole('button', { name: 'Benefit Search ホーム' })).toBeVisible();
    expect(screen.getByText('プレビュー版')).toBeVisible();
    expect(screen.getByRole('heading', { name: 'まだ検索していません' })).toBeVisible();
    expect(screen.getByRole('log', { name: 'サービス相談の会話履歴' })).toBeVisible();
    const examples = within(screen.getByRole('region', { name: 'こんな探し方もおすすめ' })).getAllByRole('button');
    expect(examples.map((button) => button.textContent)).toEqual([
      '東京で家族向けのレジャーを安い順に探して', '一人向けのグルメで3,000円以下', 'オンラインの学習・体験を評価が高い順',
    ]);
    expect(screen.getByRole('button', { name: '送信' })).toBeDisabled();
    expect(screen.queryByRole('table')).not.toBeInTheDocument();
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it('sends an example only to chat and displays the actual reply alongside cards without inventing a summary', async () => {
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse(serviceAgent));
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    const message = '一人向けのグルメで3,000円以下';
    await userEvent.click(screen.getByRole('button', { name: message }));
    const table = await screen.findByRole('list', { name: 'サービス検索結果' });
    expect(table).toHaveTextContent(serviceRow.serviceName);
    expect(screen.getByRole('log')).toHaveTextContent(serviceAgent.reply);
    expect(screen.getAllByText(serviceAgent.reply)).toHaveLength(1);
    expect(screen.getByRole('log')).toHaveTextContent(message);
    expect(screen.getByRole('log')).not.toHaveTextContent(serviceRow.serviceName);
    expect(messageInput()).toHaveValue('');
    expect(fetchMock).toHaveBeenCalledOnce();
    expect(fetchMock.mock.calls[0][0]).toBe('/api/service-search/chat');
    expect(JSON.parse(fetchMock.mock.calls[0][1].body)).toEqual({ message });
    expect(screen.getByRole('combobox', { name: '並び順' })).toHaveValue('price_asc');
  });

  it.each([
    ['unrelated conversation', 'ありがとう', 'どういたしまして。'],
    ['list_categories', 'カテゴリを教えて', 'カテゴリはグルメ、レジャーなどです。'],
    ['list_regions', '地域を教えて', '東京都やオンラインのサービスがあります。'],
  ])('keeps the last search table unchanged for %s with table_update null', async (_kind, message, reply) => {
    const fetchMock = vi.fn().mockResolvedValueOnce(jsonResponse(serviceAgent))
      .mockResolvedValueOnce(jsonResponse({ ...serviceAgent, reply, table_update: null }));
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    await send();
    const table = await screen.findByRole('list', { name: 'サービス検索結果' });
    const previous = table.textContent;
    await send(message);
    await screen.findByText(reply);
    expect(screen.getByRole('list', { name: 'サービス検索結果' })).toBe(table);
    expect(table.textContent).toBe(previous);
    expect(screen.getByText('全2件中2件を表示')).toBeVisible();
    expect(JSON.parse(fetchMock.mock.calls[1][1].body)).toEqual({ message, conversation_id: conversationA });
  });

  it('keeps not-searched for a list-only first reply and carries its conversation ID', async () => {
    const fetchMock = vi.fn().mockResolvedValueOnce(jsonResponse({ ...serviceAgent, table_update: null, reply: 'カテゴリをご案内します。' }))
      .mockResolvedValueOnce(jsonResponse(serviceAgent));
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    await send('カテゴリを教えて');
    await screen.findByText('カテゴリをご案内します。');
    expect(screen.getByRole('heading', { name: 'まだ検索していません' })).toBeVisible();
    expect(screen.queryByRole('table')).not.toBeInTheDocument();
    await send('レジャーを検索して');
    await screen.findByRole('list', { name: 'サービス検索結果' });
    expect(JSON.parse(fetchMock.mock.calls[1][1].body)).toEqual({ message: 'レジャーを検索して', conversation_id: conversationA });
  });

  it('replaces rather than merges tables using only the final structured table_update', async () => {
    const finalTable = { rows: [{ ...serviceRow, serviceId: 'last-result', serviceName: '最後の検索結果' }], total_count: 1, truncated: false };
    vi.stubGlobal('fetch', vi.fn().mockResolvedValueOnce(jsonResponse(serviceAgent)).mockResolvedValueOnce(jsonResponse({
      ...serviceAgent, reply: '最後の検索結果を表示します。', table_update: finalTable,
      tool_results: [serviceTable, { rows: [], total_count: 0, truncated: false }],
    })));
    render(<App />);
    await send();
    await screen.findByRole('list', { name: 'サービス検索結果' });
    await send('ほかの条件で探して');
    await screen.findByText('最後の検索結果');
    const table = screen.getByRole('list', { name: 'サービス検索結果' });
    expect(within(table).getAllByRole('listitem')).toHaveLength(1);
    expect(table).not.toHaveTextContent(serviceRow.serviceName);
    expect(screen.getByText('全1件中1件を表示')).toBeVisible();
  });

  it('clears the previous table on an empty update and preserves that empty result on null', async () => {
    const fetchMock = vi.fn().mockResolvedValueOnce(jsonResponse(serviceAgent))
      .mockResolvedValueOnce(jsonResponse({ ...serviceAgent, reply: '一致する結果はありません。', table_update: { rows: [], total_count: 0, truncated: false } }))
      .mockResolvedValueOnce(jsonResponse({ ...serviceAgent, reply: '別の条件も相談できます。', table_update: null }));
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    await send();
    await screen.findByRole('list', { name: 'サービス検索結果' });
    await send('条件を厳しくして');
    expect(await screen.findByText('全0件中0件を表示')).toBeVisible();
    expect(screen.queryByRole('list', { name: 'サービス検索結果' })).not.toBeInTheDocument();
    expect(screen.queryByText(serviceRow.serviceName)).not.toBeInTheDocument();
    expect(screen.queryByText('まだ検索していません')).not.toBeInTheDocument();
    await send('ありがとう');
    await screen.findByText('別の条件も相談できます。');
    expect(screen.getByText('全0件中0件を表示')).toBeVisible();
  });

  it('keeps the previous table visible during a follow-up and prevents overlapping requests', async () => {
    const fetchMock = vi.fn().mockResolvedValueOnce(jsonResponse(serviceAgent)).mockImplementationOnce(pendingFetch);
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    await send();
    const table = await screen.findByRole('list', { name: 'サービス検索結果' });
    await send('東京都だけにして');
    expect(screen.getByRole('list', { name: 'サービス検索結果' })).toBe(table);
    expect(table).toBeVisible();
    expect(screen.getByRole('button', { name: '回答中…' })).toBeDisabled();
    fireEvent.change(messageInput(), { target: { value: '入力途中の次の希望' } });
    fireEvent.submit(screen.getByRole('form', { name: 'サービス相談' }));
    fireEvent.keyDown(messageInput(), { key: 'Enter' });
    expect(fetchMock).toHaveBeenCalledTimes(2);
    expect(screen.getByRole('log').querySelectorAll('.service-chat-turn')).toHaveLength(2);
    expect(messageInput()).toHaveValue('入力途中の次の希望');
  });

  it.each(['network', 'http', 'invalid-json-array', '21-rows'])('preserves the successful table and session on %s errors', async (failure) => {
    const fetchMock = vi.fn().mockResolvedValueOnce(jsonResponse(serviceAgent));
    if (failure === 'network') fetchMock.mockRejectedValueOnce(new TypeError('PRIVATE_ERROR'));
    else if (failure === 'http') fetchMock.mockResolvedValueOnce(jsonResponse({ error: { code: 'internal_error', message: 'PRIVATE_ERROR' } }, 500));
    else fetchMock.mockResolvedValueOnce(jsonResponse({ ...serviceAgent, conversation_id: conversationB, table_update: {
      rows: failure === '21-rows' ? Array.from({ length: 21 }, () => serviceRow) : [{ ...serviceRow, tags: '[1]' }],
      total_count: failure === '21-rows' ? 21 : 1, truncated: false,
    } }));
    fetchMock.mockResolvedValueOnce(jsonResponse({ ...serviceAgent, reply: '次の希望を受け付けました。', table_update: null }));
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    await send();
    const table = await screen.findByRole('list', { name: 'サービス検索結果' });
    await send('失敗する希望');
    expect(await screen.findByRole('alert')).toHaveTextContent('会話エラー');
    expect(screen.getByRole('list', { name: 'サービス検索結果' })).toBe(table);
    expect(table).toHaveTextContent(serviceRow.serviceName);
    expect(screen.queryByText(/PRIVATE_ERROR/)).not.toBeInTheDocument();
    await send('別の希望');
    await screen.findByText('次の希望を受け付けました。');
    expect(JSON.parse(fetchMock.mock.calls[2][1].body)).toEqual({ message: '別の希望', conversation_id: conversationA });
  });

  it.each([
    ['configuration_unavailable', 'サービスの設定を確認できません。管理者にお問い合わせください。'],
    ['server_busy', '現在サービスが混み合っています。時間をおいてもう一度お試しください。'],
  ])('shows a Japanese %s state without exposing diagnostics', async (code, message) => {
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({ error: { code, message: 'PRIVATE_ERROR' } }, 503)));
    render(<App />);
    await send();
    expect(await screen.findByRole('alert')).toHaveTextContent(message);
    expect(screen.getByText('まだ検索していません')).toBeVisible();
    expect(screen.queryByText(/PRIVATE_ERROR/)).not.toBeInTheDocument();
    expect(screen.getByRole('button', { name: '再試行' })).toBeEnabled();
  });

  it('retries the exact failed message and session without duplicating turns or clearing the edited draft', async () => {
    const fetchMock = vi.fn().mockResolvedValueOnce(jsonResponse(serviceAgent)).mockRejectedValueOnce(new TypeError())
      .mockResolvedValueOnce(jsonResponse({ ...serviceAgent, conversation_id: conversationB, reply: '再試行が完了しました。', table_update: null }))
      .mockResolvedValueOnce(jsonResponse({ ...serviceAgent, reply: '下書きも受け付けました。', table_update: null }));
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    await send();
    const table = await screen.findByRole('list', { name: 'サービス検索結果' });
    await send('  東京都だけ、3,000円以下にして  ');
    await screen.findByRole('alert');
    fireEvent.change(messageInput(), { target: { value: '送信前の下書き' } });
    await userEvent.click(screen.getByRole('button', { name: '再試行' }));
    await screen.findByText('再試行が完了しました。');
    expect(fetchMock.mock.calls[2][1].body).toBe(fetchMock.mock.calls[1][1].body);
    expect(JSON.parse(fetchMock.mock.calls[2][1].body)).toEqual({ message: '東京都だけ、3,000円以下にして', conversation_id: conversationA });
    expect(screen.getByRole('log').querySelectorAll('.service-chat-turn')).toHaveLength(2);
    expect(messageInput()).toHaveValue('送信前の下書き');
    expect(screen.getByRole('list', { name: 'サービス検索結果' })).toBe(table);
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();
    await userEvent.click(screen.getByRole('button', { name: '送信' }));
    await screen.findByText('下書きも受け付けました。');
    expect(JSON.parse(fetchMock.mock.calls[3][1].body)).toEqual({ message: '送信前の下書き', conversation_id: conversationB });
  });

  it('retries a failed first message without duplicating it or inventing a session', async () => {
    const fetchMock = vi.fn().mockRejectedValueOnce(new TypeError()).mockResolvedValueOnce(jsonResponse(serviceAgent));
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    await send('最初の希望');
    await screen.findByRole('alert');
    await userEvent.click(screen.getByRole('button', { name: '再試行' }));
    await screen.findByRole('list', { name: 'サービス検索結果' });
    expect(fetchMock.mock.calls.map(([, options]) => JSON.parse(options.body))).toEqual([{ message: '最初の希望' }, { message: '最初の希望' }]);
    expect(screen.getByRole('log').querySelectorAll('.service-chat-turn')).toHaveLength(1);
  });

  it('uses the latest accepted session and resets ID, table and history for a new conversation', async () => {
    const fetchMock = vi.fn().mockResolvedValueOnce(jsonResponse(serviceAgent))
      .mockResolvedValueOnce(jsonResponse({ ...serviceAgent, conversation_id: conversationB, reply: '条件を確認しました。', table_update: null }))
      .mockResolvedValueOnce(jsonResponse({ ...serviceAgent, reply: '続けて相談できます。', table_update: null }))
      .mockResolvedValueOnce(jsonResponse({ ...serviceAgent, reply: '新しい会話を始めました。', table_update: null }));
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    await send('最初の希望');
    await screen.findByRole('list', { name: 'サービス検索結果' });
    await send('2つ目の希望');
    await screen.findByText('条件を確認しました。');
    await send('3つ目の希望');
    await screen.findByText('続けて相談できます。');
    expect(JSON.parse(fetchMock.mock.calls[1][1].body)).toEqual({ message: '2つ目の希望', conversation_id: conversationA });
    expect(JSON.parse(fetchMock.mock.calls[2][1].body)).toEqual({ message: '3つ目の希望', conversation_id: conversationB });
    await userEvent.click(screen.getByRole('button', { name: '新しい会話' }));
    expect(screen.queryByRole('table')).not.toBeInTheDocument();
    expect(screen.queryByRole('combobox')).not.toBeInTheDocument();
    expect(screen.queryByRole('group', { name: '有効な絞り込み条件' })).not.toBeInTheDocument();
    expect(screen.getByRole('log')).not.toHaveTextContent('最初の希望');
    expect(screen.getByText('まだ検索していません')).toBeVisible();
    expect(messageInput()).toHaveFocus();
    await send('リセット後の希望');
    await screen.findByText('新しい会話を始めました。');
    expect(JSON.parse(fetchMock.mock.calls[3][1].body)).toEqual({ message: 'リセット後の希望' });
    expect(screen.getByRole('log').querySelectorAll('.service-chat-turn')).toHaveLength(1);
  });

  it.each(['success', 'failure'])('aborts on reset and ignores a stale %s without releasing the newer request', async (outcome) => {
    let resolveOld!: (response: Response) => void;
    let rejectOld!: (error: Error) => void;
    let resolveNew!: (response: Response) => void;
    const fetchMock = vi.fn()
      .mockImplementationOnce(() => new Promise<Response>((resolve, reject) => { resolveOld = resolve; rejectOld = reject; }))
      .mockImplementationOnce(() => new Promise<Response>((resolve) => { resolveNew = resolve; }))
      .mockResolvedValueOnce(jsonResponse({ ...serviceAgent, reply: '最新の会話です。', table_update: null }));
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    await send('古い会話');
    await userEvent.click(screen.getByRole('button', { name: '新しい会話' }));
    expect(fetchMock.mock.calls[0][1].signal.aborted).toBe(true);
    await send('新しい会話の希望');
    await act(async () => {
      if (outcome === 'success') resolveOld(jsonResponse({ ...serviceAgent, reply: '古い回答' }));
      else rejectOld(new Error('古いエラー'));
    });
    expect(screen.queryByText('古い回答')).not.toBeInTheDocument();
    expect(screen.queryByRole('alert')).not.toBeInTheDocument();
    expect(screen.queryByRole('table')).not.toBeInTheDocument();
    expect(screen.getByRole('button', { name: '回答中…' })).toBeDisabled();
    fireEvent.change(messageInput(), { target: { value: '重複送信しない' } });
    fireEvent.submit(screen.getByRole('form', { name: 'サービス相談' }));
    expect(fetchMock).toHaveBeenCalledTimes(2);
    await act(async () => { resolveNew(jsonResponse({ ...serviceAgent, conversation_id: conversationB, reply: '新しい回答' })); });
    await screen.findByText('新しい回答');
    await send('フォローアップ');
    await screen.findByText('最新の会話です。');
    expect(JSON.parse(fetchMock.mock.calls[2][1].body)).toEqual({ message: 'フォローアップ', conversation_id: conversationB });
  });

  it('aborts an outstanding request on unmount', async () => {
    const fetchMock = vi.fn().mockImplementation(pendingFetch);
    vi.stubGlobal('fetch', fetchMock);
    const view = render(<App />);
    await send();
    view.unmount();
    expect(fetchMock.mock.calls[0][1].signal.aborted).toBe(true);
  });

  it('handles Enter, Shift+Enter and IME composition without accidental sends', async () => {
    const fetchMock = vi.fn().mockResolvedValue(jsonResponse(serviceAgent));
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    const input = messageInput();
    fireEvent.change(input, { target: { value: '東京' } });
    fireEvent.compositionStart(input);
    fireEvent.keyDown(input, { key: 'Enter', isComposing: true });
    fireEvent.submit(screen.getByRole('form', { name: 'サービス相談' }));
    expect(fetchMock).not.toHaveBeenCalled();
    fireEvent.compositionEnd(input);
    fireEvent.keyDown(input, { key: 'Enter', keyCode: 229 });
    expect(fetchMock).not.toHaveBeenCalled();
    await userEvent.click(input);
    await userEvent.keyboard('{Shift>}{Enter}{/Shift}');
    expect(fetchMock).not.toHaveBeenCalled();
    expect(input).toHaveValue('東京\n');
    await userEvent.keyboard('{Enter}');
    await screen.findByRole('list', { name: 'サービス検索結果' });
    expect(fetchMock).toHaveBeenCalledOnce();
    expect(JSON.parse(fetchMock.mock.calls[0][1].body)).toEqual({ message: '東京' });
  });

  it.each(['   ', 'x'.repeat(4001)])('validates input without appending a turn or making a request', (message) => {
    const fetchMock = vi.fn();
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    fireEvent.change(messageInput(), { target: { value: message } });
    fireEvent.submit(screen.getByRole('form', { name: 'サービス相談' }));
    const error = screen.getByRole('alert');
    expect(error).toHaveTextContent('1～4,000文字');
    expect(messageInput()).toHaveAttribute('aria-describedby', `${error.id} service-message-hint`);
    expect(messageInput()).toHaveAttribute('aria-invalid', 'true');
    expect(screen.getByRole('log').querySelectorAll('.service-chat-turn')).toHaveLength(0);
    expect(fetchMock).not.toHaveBeenCalled();
  });

  it('renders messages as plain text rather than HTML, Markdown or links', async () => {
    const markup = '<img src=x onerror=alert(1)> [外部](javascript:alert(1)) **装飾しない**';
    vi.stubGlobal('fetch', vi.fn().mockResolvedValue(jsonResponse({ ...serviceAgent, reply: markup, table_update: null })));
    render(<App />);
    await send(markup);
    await screen.findByText(markup, { selector: '.service-chat-assistant' });
    expect(screen.getAllByText(markup)).toHaveLength(2);
    expect(screen.getByRole('log').querySelector('img, a, script, iframe, strong')).toBeNull();
  });

  it('removes only the chosen chip using a structured action, preserves drafts and adopts server conditions', async () => {
    const fetchMock = vi.fn().mockResolvedValueOnce(jsonResponse(serviceAgent)).mockResolvedValueOnce(jsonResponse({
      ...serviceAgent, reply: '地域の条件を解除しました。',
      search_context: { ...searchContext, regions: [] },
    })).mockResolvedValueOnce(jsonResponse({
      ...serviceAgent, reply: '追加条件を反映しました。', search_context: { ...searchContext, regions: [], max_price: 1000 },
    }));
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    await send();
    await screen.findByRole('list');
    fireEvent.change(messageInput(), { target: { value: '1000円以下にして' } });
    await userEvent.click(screen.getByRole('button', { name: '条件「地域：東京都」を外す' }));
    await screen.findByText('地域の条件を解除しました。');
    expect(JSON.parse(fetchMock.mock.calls[1][1].body)).toEqual({
      message: '条件「地域：東京都」を外す', conversation_id: conversationA,
      action: { type: 'remove_filter', field: 'regions', value: '東京都' },
    });
    expect(screen.queryByRole('button', { name: '条件「地域：東京都」を外す' })).not.toBeInTheDocument();
    expect(screen.getByRole('button', { name: '条件「カテゴリ：レジャー」を外す' })).toBeEnabled();
    expect(messageInput()).toHaveValue('1000円以下にして');
    expect(messageInput()).toHaveFocus();
    await userEvent.click(screen.getByRole('button', { name: '送信' }));
    await screen.findByText('追加条件を反映しました。');
    expect(JSON.parse(fetchMock.mock.calls[2][1].body)).toEqual({ message: '1000円以下にして', conversation_id: conversationA });
    expect(screen.queryByRole('button', { name: '条件「地域：東京都」を外す' })).not.toBeInTheDocument();
    expect(screen.getByRole('button', { name: '条件「料金：1,000円以下」を外す' })).toBeEnabled();
  });

  it('keeps sort and cards unchanged on a failed action, retries the same action and commits the successful server ordering', async () => {
    let resolveAction!: (response: Response) => void;
    const fetchMock = vi.fn().mockResolvedValueOnce(jsonResponse(serviceAgent))
      .mockImplementationOnce(() => new Promise<Response>((resolve) => { resolveAction = resolve; }))
      .mockResolvedValueOnce(jsonResponse({
        ...serviceAgent, reply: '人気順に変更しました。',
        search_context: { ...searchContext, sort_by: 'popularity_desc' },
        table_update: { ...serviceTable, rows: [...serviceTable.rows].reverse() },
      }));
    vi.stubGlobal('fetch', fetchMock);
    render(<App />);
    await send();
    const cards = await screen.findByRole('list');
    const sort = screen.getByRole('combobox', { name: '並び順' });
    await userEvent.selectOptions(sort, 'popularity_desc');
    expect(sort).toBeDisabled();
    expect(sort).toHaveValue('price_asc');
    expect(screen.getByRole('button', { name: '条件「地域：東京都」を外す' })).toBeDisabled();
    expect(screen.getByRole('list')).toBe(cards);
    await act(async () => { resolveAction(jsonResponse({ error: { code: 'server_busy' } }, 429)); });
    await screen.findByRole('alert');
    expect(sort).toHaveValue('price_asc');
    await userEvent.click(screen.getByRole('button', { name: '再試行' }));
    await screen.findByText('人気順に変更しました。');
    expect(sort).toHaveValue('popularity_desc');
    expect(fetchMock.mock.calls[2][1].body).toBe(fetchMock.mock.calls[1][1].body);
    expect(JSON.parse(fetchMock.mock.calls[2][1].body).action).toEqual({ type: 'set_sort', sort_by: 'popularity_desc' });
    expect(within(screen.getByRole('list')).getAllByRole('heading')[0]).toHaveTextContent(serviceTable.rows[1].serviceName);
  });
});
