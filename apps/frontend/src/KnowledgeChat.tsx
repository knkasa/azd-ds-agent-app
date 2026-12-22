import { useEffect, useRef, useState, type FormEvent, type KeyboardEvent } from 'react';
import Markdown, { type Components } from 'react-markdown';
import { askQuestion, ChatError, getCategories, MAX_QUESTION_LENGTH, pdfEndpoint, reportOperationFailure, type Category, type ChatResponse, type Source } from './api';
import { Icon } from './Icon';
import { SourceCard } from './SourceCard';
import { PdfViewer } from './PdfViewer';
import { BookOpen } from 'lucide-react';
import { UsageGuide } from './UsageGuide';
import { PdfPrefetch } from './pdf';
import { presentDocuments } from './citations';

interface Turn {
  id: number;
  question: string;
  category?: string;
  status: 'loading' | 'complete' | 'error' | 'canceled';
  response?: ChatResponse;
  error?: ChatError;
}

const suggestions = [
  { label: 'AIガイドライン', question: 'AI事業者ガイドラインの目的と主な留意点を教えてください。' },
  { label: '就業規則', question: 'モデル就業規則における労働時間と休暇の規定を教えてください。' },
  { label: '第一生命のAI活用', question: 'AI-OCR基盤更改とデジタルバディ導入の目的をそれぞれ教えてください。' },
];

const answerComponents: Components = {
  h1: ({ children }) => <h3>{children}</h3>,
  h2: ({ children }) => <h4>{children}</h4>,
};

function AnswerContent({ response, onPreview }: { response: ChatResponse; onPreview: (source: Source, hits: Source[]) => void }) {
  const presentation = presentDocuments(response.answer, response.sources);
  return <>
    <div className="answer-text answer-markdown"><Markdown skipHtml unwrapDisallowed
      allowedElements={['h1', 'h2', 'h3', 'h4', 'h5', 'h6', 'p', 'strong', 'em', 'ul', 'ol', 'li', 'hr', 'blockquote', 'code', 'pre', 'br', 'span']}
      components={answerComponents}
    >{response.answer ? presentation.text : '回答が空でした。もう一度お試しください。'}</Markdown></div>
    <section className="sources" aria-label="回答の引用元">
      <h3><Icon name="book" width="15" height="15" />引用元 <span>{presentation.documents.length}</span></h3>
      {presentation.documents.length ? <ul className="source-grid">{presentation.documents.map(({ source, number, pages }) => <SourceCard key={number} source={source} pages={pages} number={number} onPreview={onPreview} />)}</ul> : <p className="no-sources">引用元がありません。重要な情報は別途確認してください。</p>}
    </section>
  </>;
}

export default function KnowledgeChat() {
  const [question, setQuestion] = useState('');
  const [guideOpen, setGuideOpen] = useState(false);
  const [preview, setPreview] = useState<{ source: Source; hits: Source[] } | null>(null);
  const [pdfPrefetch] = useState(() => new PdfPrefetch());
  const [turns, setTurns] = useState<Turn[]>([]);
  const [busy, setBusy] = useState(false);
  const [announcement, setAnnouncement] = useState('');
  const [validation, setValidation] = useState('');
  const [categories, setCategories] = useState<Category[]>([]);
  const [category, setCategory] = useState('');
  const [categoriesLoading, setCategoriesLoading] = useState(true);
  const [categoriesFailed, setCategoriesFailed] = useState(false);
  const [categoryAttempt, setCategoryAttempt] = useState(0);
  const controller = useRef<AbortController | null>(null);
  const nextId = useRef(0);
  const input = useRef<HTMLTextAreaElement>(null);
  const latestTurn = useRef<HTMLElement>(null);

  useEffect(() => {
    const active = new AbortController();
    setCategoriesLoading(true);
    setCategoriesFailed(false);
    getCategories({ signal: active.signal }).then((items) => {
      if (!active.signal.aborted) setCategories(items);
    }).catch((failure) => {
      if (!active.signal.aborted) {
        reportOperationFailure('library', failure);
        setCategoriesFailed(true);
      }
    }).finally(() => {
      if (!active.signal.aborted) setCategoriesLoading(false);
    });
    return () => active.abort();
  }, [categoryAttempt]);

  useEffect(() => {
    const discard = () => { pdfPrefetch.clear(); setPreview(null); };
    const hidden = () => { if (window.document.visibilityState === 'hidden') discard(); };
    window.addEventListener('pagehide', discard);
    window.document.addEventListener('visibilitychange', hidden);
    return () => {
      controller.current?.abort();
      controller.current = null;
      pdfPrefetch.clear();
      window.removeEventListener('pagehide', discard);
      window.document.removeEventListener('visibilitychange', hidden);
    };
  }, [pdfPrefetch]);
  useEffect(() => {
    if (window.document.visibilityState !== 'visible') return;
    const latest = turns.at(-1);
    if (latest?.status !== 'complete') return;
    const source = latest.response?.sources.find(item => item.preview?.document_id && item.preview.status !== 'unavailable');
    if (source?.preview?.document_id) void pdfPrefetch.prefetch(pdfEndpoint(source.preview.document_id));
  }, [turns, pdfPrefetch]);
  useEffect(() => {
    if (turns.length) latestTurn.current?.scrollIntoView?.({ behavior: 'smooth', block: 'nearest' });
  }, [turns]);

  async function submit(event: FormEvent<HTMLFormElement>) {
    event.preventDefault();
    if (controller.current) return;
    if (!question.trim() || question.length > MAX_QUESTION_LENGTH) {
      setValidation('質問を1～4,000文字で入力してください。');
      input.current?.focus();
      return;
    }

    pdfPrefetch.clear();
    setPreview(null);
    const active = new AbortController();
    controller.current = active;
    const id = ++nextId.current;
    const asked = question.trim();
    const selectedCategory = category || undefined;
    setTurns((current) => [...current, { id, question: asked, category: selectedCategory, status: 'loading' }]);
    setQuestion('');
    setValidation('');
    setBusy(true);
    setAnnouncement('文書を検索し、回答を作成しています。');
    try {
      const response = await askQuestion(asked, { signal: active.signal, category: selectedCategory });
      if (controller.current !== active) return;
      setTurns((current) => current.map((turn) => turn.id === id ? { ...turn, status: 'complete', response } : turn));
      setAnnouncement(`回答を表示しました。引用元は${presentDocuments(response.answer, response.sources).documents.length}件です。`);
    } catch (error) {
      if (controller.current !== active) return;
      const failure = error instanceof ChatError ? error : new ChatError('処理に失敗しました。もう一度お試しください。', 'network');
      const canceled = failure.kind === 'aborted';
      reportOperationFailure('chat', failure);
      setTurns((current) => current.map((turn) => turn.id === id
        ? { ...turn, status: canceled ? 'canceled' : 'error', error: failure }
        : turn));
      setAnnouncement(canceled ? '送信をキャンセルしました。' : '回答を取得できませんでした。エラーを確認してもう一度お試しください。');
    } finally {
      if (controller.current === active) {
        controller.current = null;
        setBusy(false);
        input.current?.focus();
      }
    }
  }

  function reset() {
    pdfPrefetch.clear();
    setPreview(null);
    controller.current?.abort();
    controller.current = null;
    setTurns([]);
    setBusy(false);
    setQuestion('');
    setValidation('');
    setCategory('');
    setAnnouncement('表示をクリアしました。');
    input.current?.focus();
  }

  function chooseQuestion(value: string, selectedCategory = category) {
    setQuestion(value);
    setCategory(selectedCategory);
    setValidation('');
    input.current?.focus();
  }

  function handleKeyDown(event: KeyboardEvent<HTMLTextAreaElement>) {
    if (event.key === 'Enter' && !event.shiftKey && !event.nativeEvent.isComposing) {
      event.preventDefault();
      event.currentTarget.form?.requestSubmit();
    }
  }

  return (
    <div className="app-shell">
      <a className="skip-link" href="#main">本文へ移動</a>
      <aside className="sidebar" aria-label="ワークスペース">
        <a className="brand" href="/" aria-label="Knowledge Assistant ホーム">
          <span className="brand-mark"><Icon name="spark" width="23" height="23" /></span>
          <span>Knowledge Assistant</span>
        </a>
        <button type="button" className="new-question" onClick={reset}><Icon name="plus" width="18" height="18" />新しい質問</button>
        <div className="sidebar-support">
          <button type="button" className="sidebar-help" aria-haspopup="dialog" onClick={() => setGuideOpen(true)}><BookOpen size={18} aria-hidden="true" />使い方</button>
          <div className="sidebar-footer"><span className="avatar">K</span><div><strong>Knowledge Workspace</strong></div></div>
        </div>
      </aside>

      <div className="main-shell">
        <header className="topbar">
          <button type="button" className="mobile-help" title="使い方" aria-label="使い方" aria-haspopup="dialog" onClick={() => setGuideOpen(true)}><BookOpen size={20} aria-hidden="true" /></button>
          <div className="breadcrumb"><span className="mobile-brand">Knowledge Assistant</span><span>ワークスペース</span><span className="desktop-breadcrumb" aria-hidden="true">/</span><strong className="desktop-breadcrumb">Knowledge Assistant</strong></div>
        </header>

        <main id="main" className="main-content">
          <div className="content-column">
            {turns.length === 0 ? (
              <section className="welcome" aria-labelledby="welcome-heading">
                <div className="welcome-symbol"><Icon name="spark" width="32" height="32" /></div>
                <h1 id="welcome-heading">Knowledge Assistant</h1>
                <p className="welcome-description">社内ナレッジを活用したAIアシスタント</p>
                <div className="suggestions" aria-label="質問の例">
                  {suggestions.map((suggestion) => (
                    <button className="suggestion-card" key={suggestion.label} type="button" onClick={() => chooseQuestion(suggestion.question)}>
                      <span className="suggestion-label">{suggestion.label}<Icon name="external" width="15" height="15" /></span>
                      <span>{suggestion.question}</span>
                    </button>
                  ))}
                </div>
              </section>
            ) : (
              <section className="conversation" aria-label="質問と回答" aria-busy={busy}>
                <div className="conversation-heading"><button type="button" className="text-button" onClick={reset}>表示をクリア</button></div>
                {turns.map((turn, index) => (
                  <article className="turn" key={turn.id} ref={index === turns.length - 1 ? latestTurn : undefined} aria-label={`質問${index + 1}`}>
                    <div className="question-row"><span className="question-avatar">質問</span><h2>{turn.question}</h2></div>
                    <div className="answer-row"><span className="answer-avatar"><Icon name="spark" width="18" height="18" /></span><div className="answer-content">
                      <p className="answer-label">Assistant <span>・文書に基づく回答</span></p>
                      {turn.status === 'loading' && <div className="loading-answer"><span className="loading-dots" aria-hidden="true"><i /><i /><i /></span><p>文書を検索しています…</p></div>}
                      {turn.status === 'complete' && turn.response && <AnswerContent response={turn.response} onPreview={(source, hits) => setPreview({ source, hits })} />}
                      {turn.status === 'error' && <div className="error-panel" role="alert"><div className="error-heading"><Icon name="alert" width="18" height="18" /><strong>回答を取得できませんでした</strong></div><p>{turn.error?.message}</p><button type="button" className="text-button" disabled={busy} onClick={() => chooseQuestion(turn.question, turn.category ?? '')}>この質問をもう一度入力</button></div>}
                      {turn.status === 'canceled' && <p className="canceled-message">送信をキャンセルしました。いつでも再度質問できます。</p>}
                    </div></div>
                  </article>
                ))}
              </section>
            )}
            {turns.length === 0 && <section className="usage-notice" aria-labelledby="usage-notice-heading">
              <h2 id="usage-notice-heading">◆注意点◆</h2>
              <ul><li>顧客情報（証券番号等）の入力はしないでください</li><li>入力した内容はログに保存されます。</li></ul>
            </section>}
          </div>
        </main>
        <div className="composer-area">
          <form className={`composer${validation ? ' composer-invalid' : ''}`} onSubmit={submit}>
            <div className="category-picker">
              <label htmlFor="category">カテゴリ</label>
              <select id="category" value={category} onChange={(event) => setCategory(event.target.value)} disabled={busy || categoriesLoading || categoriesFailed} aria-describedby={categoriesFailed ? 'category-error' : undefined}>
                <option value="">指定なし</option>
                {categories.map((item) => <option key={item.id} value={item.id}>{item.name}</option>)}
              </select>
              {categoriesLoading && <span className="category-state">カテゴリを読み込んでいます…</span>}
              {categoriesFailed && <span id="category-error" className="category-state">カテゴリを取得できませんでした。<button type="button" className="text-button" onClick={() => setCategoryAttempt((attempt) => attempt + 1)}>再試行</button></span>}
            </div>
            <label htmlFor="question" className="sr-only">文書への質問</label>
            <textarea id="question" ref={input} value={question} onChange={(event) => { setQuestion(event.target.value.slice(0, MAX_QUESTION_LENGTH)); setValidation(''); }} onKeyDown={handleKeyDown} placeholder="知りたいことを入力してください" rows={2} maxLength={MAX_QUESTION_LENGTH} aria-describedby={validation ? 'question-error' : undefined} aria-invalid={Boolean(validation)} />
            <div className="composer-toolbar"><div className="composer-actions">{busy ? <button type="button" className="send-button cancel-button" onClick={() => controller.current?.abort()} aria-label="送信をキャンセル"><Icon name="stop" width="16" height="16" /></button> : <button type="submit" className="send-button" disabled={!question.trim()} aria-label="質問を送信"><Icon name="arrow" /></button>}</div></div>
          </form>
          {validation && <p id="question-error" className="validation-error" role="alert">{validation}</p>}
          <p className="disclaimer">AIの回答には誤りが含まれる場合があります。重要な情報は引用元を確認してください。</p>
        </div>
      </div>
      <div className="sr-only" role="status" aria-live="polite" aria-atomic="true">{announcement}</div>
      {preview && <PdfViewer source={preview.source} hits={preview.hits} prefetch={pdfPrefetch} onClose={() => setPreview(null)} />}
      {guideOpen && <UsageGuide onClose={() => setGuideOpen(false)} />}
    </div>
  );
}