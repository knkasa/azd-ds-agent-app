import { useEffect, useRef, useState, type FormEvent } from 'react';
import { MessageCircle, RotateCcw, Send, Sparkles } from 'lucide-react';
import { ChatError, chatServices, MAX_QUESTION_LENGTH, type ServiceSearchAction, type ServiceSearchContextSnapshot, type ServiceSearchTableResult } from './api';
import { Icon } from './Icon';
import { ServiceResults } from './ServiceResults';

type ConversationTurn = {
  message: string;
  reply: string | null;
  status: 'pending' | 'success' | 'error';
};
type RequestState = { status: 'idle' | 'loading' } | { status: 'error'; message: string; requestId?: string };
type Attempt = { message: string; conversationId?: string; turnIndex: number; action?: ServiceSearchAction };

const examples = [
  '東京で家族向けのレジャーを安い順に探して',
  '一人向けのグルメで3,000円以下',
  'オンラインの学習・体験を評価が高い順',
];

export default function App() {
  const [draft, setDraft] = useState('');
  const [turns, setTurns] = useState<ConversationTurn[]>([]);
  const [table, setTable] = useState<ServiceSearchTableResult | null>(null);
  const [context, setContext] = useState<ServiceSearchContextSnapshot | null>(null);
  const [validation, setValidation] = useState('');
  const [request, setRequest] = useState<RequestState>({ status: 'idle' });
  const conversationId = useRef<string | undefined>(undefined);
  const lastAttempt = useRef<Attempt | null>(null);
  const activeRequest = useRef<AbortController | null>(null);
  const composing = useRef(false);
  const input = useRef<HTMLTextAreaElement>(null);
  const log = useRef<HTMLDivElement>(null);
  const busy = request.status === 'loading';

  useEffect(() => {
    log.current?.scrollTo?.({ top: log.current.scrollHeight });
  }, [turns]);

  useEffect(() => () => {
    const active = activeRequest.current;
    activeRequest.current = null;
    active?.abort();
  }, []);

  async function sendMessage(value: string, retry = false, action?: ServiceSearchAction) {
    // A ref closes the gap before React renders the disabled submit button.
    if (activeRequest.current) return;
    if (!retry && (!value.trim() || value.length > MAX_QUESTION_LENGTH)) {
      setValidation('メッセージを1～4,000文字で入力してください。');
      input.current?.focus();
      return;
    }
    const attempt = retry ? lastAttempt.current : {
      message: value.trim(), conversationId: conversationId.current, turnIndex: turns.length, action,
    };
    if (!attempt) return;

    const active = new AbortController();
    activeRequest.current = active;
    lastAttempt.current = attempt;
    setValidation('');
    setRequest({ status: 'loading' });
    if (!retry && !action) setDraft('');
    setTurns((current) => retry
      ? current.map((turn, index) => index === attempt.turnIndex ? { ...turn, reply: null, status: 'pending' } : turn)
      : [...current, { message: attempt.message, reply: null, status: 'pending' }]);

    try {
      const response = await chatServices(attempt.message, { conversationId: attempt.conversationId, signal: active.signal, action: attempt.action });
      // Reset/unmount invalidate ownership before aborting. Even an abort-ignoring
      // transport cannot publish an old session's reply, ID, or table.
      if (activeRequest.current !== active) return;
      conversationId.current = response.conversation_id;
      if (response.table_update !== null) {
        setTable(response.table_update);
        setContext(response.search_context);
      }
      setTurns((current) => current.map((turn, index) => index === attempt.turnIndex
        ? { ...turn, reply: response.reply, status: 'success' } : turn));
      setRequest({ status: 'idle' });
      if (attempt.action?.type === 'remove_filter') input.current?.focus({ preventScroll: true });
    } catch (error) {
      if (activeRequest.current !== active) return;
      setRequest({
        status: 'error',
        message: error instanceof ChatError ? error.message : '回答を取得できませんでした。もう一度お試しください。',
        requestId: error instanceof ChatError ? error.requestId : undefined,
      });
      setTurns((current) => current.map((turn, index) => index === attempt.turnIndex
        ? { ...turn, reply: null, status: 'error' } : turn));
      // Keep the last accepted conversation ID and table, including an empty table.
    } finally {
      if (activeRequest.current === active) activeRequest.current = null;
    }
  }

  function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (!composing.current) void sendMessage(draft);
  }

  function reset() {
    const active = activeRequest.current;
    activeRequest.current = null;
    active?.abort();
    conversationId.current = undefined;
    lastAttempt.current = null;
    composing.current = false;
    setDraft('');
    setTurns([]);
    setTable(null);
    setContext(null);
    setValidation('');
    setRequest({ status: 'idle' });
    input.current?.focus();
  }

  return <div className="benefit-app service-chat">
    <a className="skip-link" href="#main">本文へ移動</a>
    <header className="benefit-header">
      <button type="button" className="benefit-brand" aria-label="Benefit Search ホーム" onClick={reset}>
        <span className="benefit-brand-mark"><Icon name="spark" width="23" height="23" /></span>
        <span><strong>Benefit Search</strong><small>あなたにぴったりの福利厚生を見つける</small></span>
      </button>
      <span className="benefit-demo-label">プレビュー版</span>
    </header>

    <main id="main" className="service-chat-main">
      <div className="service-chat-intro">
        <p className="service-chat-eyebrow"><Sparkles size={16} aria-hidden="true" />会話で見つかる、毎日の楽しみ</p>
        <h1>あなたの希望から、サービス探し。</h1>
        <p>地域や予算、過ごし方を気軽に相談。会話を続けながら、気になるサービスを見つけられます。</p>
      </div>

      <div className="service-chat-workspace">
        <section className="service-chat-panel" aria-labelledby="service-chat-heading">
          <div className="service-chat-panel-header">
            <h2 id="service-chat-heading"><MessageCircle size={19} aria-hidden="true" />サービスを相談する</h2>
            <button type="button" className="service-chat-reset" onClick={reset}><RotateCcw size={14} aria-hidden="true" />新しい会話</button>
          </div>

          <div ref={log} className="service-chat-log" role="log" aria-label="サービス相談の会話履歴" aria-live="polite" aria-relevant="additions text">
            {turns.length === 0 && <div className="service-chat-welcome">
              <span className="service-chat-welcome-icon"><Sparkles size={24} aria-hidden="true" /></span>
              <h3>今日は何を楽しみたいですか？</h3>
              <p>「家族でお出かけ」「自宅で学びたい」など、希望を教えてください。カテゴリや地域についての質問もできます。</p>
            </div>}
            {turns.map((turn, index) => <div key={index} className="service-chat-turn">
              <p className="service-chat-bubble service-chat-user"><span className="sr-only">あなた：</span>{turn.message}</p>
              <p className={`service-chat-bubble service-chat-assistant${turn.status === 'pending' ? ' service-chat-pending' : ''}`}>
                <span className="service-chat-speaker">Benefit Search</span>
                {turn.status === 'success' ? turn.reply : turn.status === 'pending'
                  ? '回答を準備しています…'
                  : '回答を取得できませんでした。再試行するか、別のメッセージを送信してください。'}
              </p>
            </div>)}
          </div>

          {turns.length === 0 && <section className="service-chat-examples" aria-labelledby="service-examples-heading">
            <h3 id="service-examples-heading">こんな探し方もおすすめ</h3>
            {examples.map((example) => <button key={example} type="button" disabled={busy}
              onClick={() => void sendMessage(example)}>{example}<Send size={13} aria-hidden="true" /></button>)}
          </section>}

          {request.status === 'error' && <div className="service-chat-error" role="alert">
            <strong>会話エラー</strong>
            <p>{request.message}</p>
            {request.requestId && <p className="service-chat-request-id">お問い合わせID：{request.requestId}</p>}
            <button type="button" onClick={() => void sendMessage('', true)}>再試行</button>
          </div>}

          <form className="service-chat-composer" aria-label="サービス相談" onSubmit={submit}>
            <label htmlFor="service-message">メッセージ</label>
            <textarea id="service-message" ref={input} value={draft} maxLength={MAX_QUESTION_LENGTH} rows={3}
              placeholder="例：東京で家族向けのレジャーを探して"
              onChange={(event) => { setDraft(event.target.value); setValidation(''); }}
              onCompositionStart={() => { composing.current = true; }}
              onCompositionEnd={() => { composing.current = false; }}
              onKeyDown={(event) => {
                if (event.key !== 'Enter' || event.shiftKey) return;
                if (event.nativeEvent.isComposing || composing.current || event.keyCode === 229) return;
                event.preventDefault();
                void sendMessage(draft);
              }}
              aria-invalid={Boolean(validation)}
              aria-describedby={validation ? 'service-message-error service-message-hint' : 'service-message-hint'} />
            {validation && <p id="service-message-error" className="service-chat-validation" role="alert">{validation}</p>}
            <div className="service-chat-composer-footer">
              <p id="service-message-hint">Enterで送信・Shift + Enterで改行<br />個人情報・認証情報は入力しないでください。</p>
              <button type="submit" disabled={busy || !draft.trim()}><Send size={15} aria-hidden="true" />{busy ? '回答中…' : '送信'}</button>
            </div>
          </form>
          <p className="service-chat-status" role="status">{busy ? '回答を準備しています。検索結果は検索時に更新します。'
            : request.status === 'error' ? '送信に失敗しました。直前の検索結果は変更していません。' : '続けて希望を送信できます。'}</p>
        </section>

        <section className="service-chat-results" aria-labelledby="service-results-heading">
          <div className="service-chat-results-header"><span className="service-chat-eyebrow">検索結果を比較</span><h2 id="service-results-heading">サービス一覧</h2>
            <p>希望に合うサービスをカードで確認できます。会話や条件の変更で、検索結果を更新します。</p>
          </div>
          <ServiceResults result={table} context={context} busy={busy}
            onAction={(action, message) => void sendMessage(message, false, action)} />
        </section>
      </div>
    </main>
  </div>;
}
