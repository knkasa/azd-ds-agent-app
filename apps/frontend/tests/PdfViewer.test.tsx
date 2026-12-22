import { act, fireEvent, render, screen, waitFor } from '@testing-library/react';
import { StrictMode } from 'react';
import userEvent from '@testing-library/user-event';
import { beforeEach, describe, expect, it, vi } from 'vitest';
import type { Source } from '../src/api';
import { pdfEndpoint } from '../src/api';
import { PdfViewer } from '../src/PdfViewer';
import { SourceCard } from '../src/SourceCard';
import { loadPdf, pdfErrorMessage, PdfPrefetch } from '../src/pdf';
import { getDocument } from 'pdfjs-dist';

vi.mock('pdfjs-dist', () => ({ GlobalWorkerOptions: {}, getDocument: vi.fn() }));

vi.mock('../src/pdf', async (original) => ({
  ...await original<typeof import('../src/pdf')>(), loadPdf: vi.fn(),
}));

const source: Source = {
  title: 'Synthetic employee guide.pdf', url: null, start_index: 0, end_index: 10,
  document_match: { status: 'confirmed', document_ids: ['chunk-a'], reason: 'explicit_reference' },
  preview: { status: 'confirmed', document_id: 'chunk-a', page_number: 2, reason: 'verified_reference' },
};

function pdfTask(pages = 3) {
  const cancel = vi.fn();
  const renderPage = vi.fn().mockReturnValue({ promise: Promise.resolve(), cancel });
  const getPage = vi.fn().mockResolvedValue({
    getViewport: ({ scale }: { scale: number }) => ({ width: 600 * scale, height: 800 * scale }), render: renderPage,
  });
  return { promise: Promise.resolve({ numPages: pages, getPage }), destroy: vi.fn().mockResolvedValue(undefined), getPage, renderPage, cancel };
}

function deliveredPdf(body = '%PDF-', etag = '"version-1"') {
  return new Response(body, { headers: {
    ETag: etag, 'Content-Type': 'application/pdf', 'Content-Length': String(body.length),
  } });
}

beforeEach(() => {
  vi.spyOn(HTMLCanvasElement.prototype, 'getContext').mockReturnValue({} as CanvasRenderingContext2D);
  vi.mocked(loadPdf).mockReset();
  vi.mocked(getDocument).mockReset();
});

describe('PDF preview', () => {
  it('starts on the highest score and switches hit pages without reloading or closing the PDF', async () => {
    const hit = (page: number, score?: number): Source => ({ ...source, search_score: score,
      preview: { status: 'confirmed', document_id: `chunk-${page}`, page_number: page, reason: 'verified_reference' },
    });
    const task = pdfTask(12);
    vi.mocked(loadPdf).mockResolvedValue(task as never);
    const close = vi.fn();
    render(<PdfViewer source={source} hits={[hit(3, 2.5), hit(9, 3.8), hit(3, 2.2), hit(11), hit(5, 1.99), hit(7, 2)]} onClose={close} />);
    await waitFor(() => expect(screen.getByRole('spinbutton', { name: 'ページ' })).toHaveValue(9));
    const buttons = screen.getAllByRole('button', { name: /^\d+ページを表示$/ });
    expect(buttons.map(button => button.getAttribute('aria-label'))).toEqual(['9ページを表示', '3ページを表示', '7ページを表示']);
    expect(screen.queryByText(/スコア/)).not.toBeInTheDocument();
    expect(buttons[0]).toHaveAttribute('aria-pressed', 'true');
    await userEvent.click(screen.getByRole('button', { name: '3ページを表示' }));
    await waitFor(() => expect(task.getPage).toHaveBeenLastCalledWith(3));
    expect(screen.getByRole('button', { name: '3ページを表示' })).toHaveAttribute('aria-pressed', 'true');
    expect(screen.getByRole('spinbutton', { name: 'ページ' })).toHaveValue(3);
    expect(loadPdf).toHaveBeenCalledOnce();
    expect(close).not.toHaveBeenCalled();
  });

  it('keeps a settled 75% render for equivalent sizes, page inputs and parent renders', async () => {
    let notify!: ResizeObserverCallback;
    const disconnect = vi.fn();
    vi.stubGlobal('ResizeObserver', class {
      constructor(callback: ResizeObserverCallback) { notify = callback; }
      observe = vi.fn();
      disconnect = disconnect;
    });
    const resize = (width: number) => notify([
      { contentRect: { width } } as ResizeObserverEntry,
    ], {} as ResizeObserver);
    const task = pdfTask();
    vi.mocked(loadPdf).mockResolvedValue(task as never);
    const close = vi.fn();
    const view = render(<PdfViewer source={source} onClose={close} />);
    act(() => resize(732.1));
    await waitFor(() => expect(screen.getByRole('spinbutton', { name: 'ページ' })).toHaveValue(2));
    await userEvent.click(screen.getByRole('button', { name: '縮小' }));
    await waitFor(() => expect(task.renderPage.mock.lastCall?.[0].viewport.width).toBe(525));
    await waitFor(() => expect(screen.queryByText('ページを描画しています…')).not.toBeInTheDocument());
    const renders = task.renderPage.mock.calls.length;
    const lookups = task.getPage.mock.calls.length;
    await act(async () => { resize(732.1); resize(732.4); });
    view.rerender(<PdfViewer source={{ ...source }} onClose={close} />);
    fireEvent.submit(screen.getByRole('spinbutton', { name: 'ページ' }).closest('form')!);
    expect(task.renderPage).toHaveBeenCalledTimes(renders);
    expect(task.getPage).toHaveBeenCalledTimes(lookups);
    expect(loadPdf).toHaveBeenCalledOnce();
    expect(screen.queryByText('ページを描画しています…')).not.toBeInTheDocument();
    await act(async () => resize(832));
    await waitFor(() => expect(task.renderPage).toHaveBeenCalledTimes(renders + 1));
    expect(task.renderPage.mock.lastCall?.[0].viewport.width).toBe(600);
    view.unmount();
    expect(disconnect).toHaveBeenCalledOnce();
  });

  it('starts loading only once under StrictMode without discarding prefetch', async () => {
    const task = pdfTask();
    const cache = new PdfPrefetch();
    vi.mocked(loadPdf).mockResolvedValue(task as never);
    render(<StrictMode><PdfViewer source={source} onClose={() => {}} prefetch={cache} /></StrictMode>);
    await waitFor(() => expect(task.getPage).toHaveBeenCalled());
    expect(loadPdf).toHaveBeenCalledOnce();
    expect(vi.mocked(loadPdf).mock.calls[0][1]?.aborted).toBe(false);
    expect(vi.mocked(loadPdf).mock.calls[0][2]).toBe(cache);
  });

  it('revalidates prefetched bytes with ETag instead of downloading the body again', async () => {
    const cache = new PdfPrefetch();
    const headers = { ETag: '"version-1"', 'Content-Type': 'application/pdf', 'Content-Length': '5' };
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(new Response('%PDF-', { headers }))
      .mockResolvedValue(new Response(null, { status: 304, headers: { ETag: '"version-1"' } }));
    vi.stubGlobal('fetch', fetchMock);
    try {
      await cache.prefetch('/api/sources/chunk-a/pdf');
      const bytes = await cache.load('/api/sources/chunk-a/pdf');
      expect([...bytes]).toEqual([37, 80, 68, 70, 45]);
      bytes.fill(0);
      expect([...(await cache.load('/api/sources/chunk-a/pdf'))]).toEqual([37, 80, 68, 70, 45]);
      expect(fetchMock).toHaveBeenLastCalledWith('/api/sources/chunk-a/pdf', expect.objectContaining({
        method: 'GET', headers: { 'If-None-Match': '"version-1"' },
      }));
      expect(fetchMock).toHaveBeenCalledTimes(3);
    } finally { cache.clear(); }
  });

  it('shares an in-flight prefetch with a click without a second GET', async () => {
    const cache = new PdfPrefetch();
    let complete!: (response: Response) => void;
    const fetchMock = vi.fn().mockReturnValue(new Promise<Response>(resolve => { complete = resolve; }));
    vi.stubGlobal('fetch', fetchMock);
    try {
      const background = cache.prefetch('/api/sources/chunk-a/pdf');
      const clicked = cache.load('/api/sources/chunk-a/pdf');
      complete(new Response('%PDF-', { headers: {
        ETag: '"version-1"', 'Content-Type': 'application/pdf', 'Content-Length': '5',
      } }));
      expect([...(await clicked)]).toEqual([37, 80, 68, 70, 45]);
      await background;
      expect(fetchMock).toHaveBeenCalledOnce();
    } finally { cache.clear(); }
  });

  it('releases a prefetched document after 60 seconds and performs a fresh GET', async () => {
    const cache = new PdfPrefetch();
    const fetchMock = vi.fn().mockImplementation(async () => deliveredPdf());
    vi.stubGlobal('fetch', fetchMock);
    vi.useFakeTimers();
    try {
      await cache.prefetch('/api/sources/chunk-a/pdf');
      await vi.advanceTimersByTimeAsync(60_001);
      expect([...(await cache.load('/api/sources/chunk-a/pdf'))]).toEqual([37, 80, 68, 70, 45]);
      expect(fetchMock).toHaveBeenCalledTimes(2);
      expect(fetchMock.mock.lastCall?.[1].headers).toBeUndefined();
    } finally { cache.clear(); vi.useRealTimers(); }
  });

  it('uses updated bytes when ETag revalidation returns a new PDF', async () => {
    const cache = new PdfPrefetch();
    const fetchMock = vi.fn()
      .mockResolvedValueOnce(deliveredPdf())
      .mockResolvedValueOnce(deliveredPdf('%PDF-2', '"version-2"'))
      .mockResolvedValueOnce(new Response(null, { status: 304, headers: { ETag: '"version-2"' } }));
    vi.stubGlobal('fetch', fetchMock);
    try {
      await cache.prefetch('/api/sources/chunk-a/pdf');
      expect(new TextDecoder().decode(await cache.load('/api/sources/chunk-a/pdf'))).toBe('%PDF-2');
      expect(new TextDecoder().decode(await cache.load('/api/sources/chunk-a/pdf'))).toBe('%PDF-2');
      expect(fetchMock.mock.lastCall?.[1].headers).toEqual({ 'If-None-Match': '"version-2"' });
    } finally { cache.clear(); }
  });

  it.each(['', '"other-version"'])('rejects a 304 with an invalid ETag: %s', async (etag) => {
    const cache = new PdfPrefetch();
    vi.stubGlobal('fetch', vi.fn().mockResolvedValueOnce(deliveredPdf())
      .mockResolvedValueOnce(new Response(null, { status: 304, headers: { ETag: etag } })));
    try {
      await cache.prefetch('/api/sources/chunk-a/pdf');
      await expect(cache.load('/api/sources/chunk-a/pdf')).rejects.toThrow('Invalid PDF version');
    } finally { cache.clear(); }
  });

  it('never displays held bytes after revalidation denies access', async () => {
    const cache = new PdfPrefetch();
    const fetchMock = vi.fn().mockResolvedValueOnce(deliveredPdf())
      .mockResolvedValueOnce(new Response(null, { status: 403 }))
      .mockResolvedValueOnce(deliveredPdf());
    vi.stubGlobal('fetch', fetchMock);
    try {
      await cache.prefetch('/api/sources/chunk-a/pdf');
      await expect(cache.load('/api/sources/chunk-a/pdf')).rejects.toMatchObject({ status: 403 });
      await cache.load('/api/sources/chunk-a/pdf');
      expect(fetchMock.mock.lastCall?.[1].headers).toBeUndefined();
    } finally { cache.clear(); }
  });

  it('cancels a different background document to prioritize a click', async () => {
    const cache = new PdfPrefetch();
    let backgroundSignal!: AbortSignal;
    const fetchMock = vi.fn()
      .mockImplementationOnce((_url, options) => new Promise<Response>((_resolve, reject) => {
        backgroundSignal = options.signal;
        backgroundSignal.addEventListener('abort', () => reject(backgroundSignal.reason), { once: true });
      }))
      .mockResolvedValueOnce(deliveredPdf());
    vi.stubGlobal('fetch', fetchMock);
    try {
      const pending = cache.prefetch('/api/sources/chunk-a/pdf');
      expect(new TextDecoder().decode(await cache.load('/api/sources/chunk-b/pdf'))).toBe('%PDF-');
      await pending;
      expect(backgroundSignal.aborted).toBe(true);
      expect(fetchMock).toHaveBeenCalledTimes(2);
    } finally { cache.clear(); }
  });

  it('aborts shared fetching when the viewer closes and does not restart it', async () => {
    const cache = new PdfPrefetch();
    const controller = new AbortController();
    const fetchMock = vi.fn().mockImplementation((_url, options) => new Promise<Response>((_resolve, reject) => {
      options.signal.addEventListener('abort', () => reject(options.signal.reason), { once: true });
    }));
    vi.stubGlobal('fetch', fetchMock);
    try {
      const pending = cache.prefetch('/api/sources/chunk-a/pdf');
      const failure = expect(cache.load('/api/sources/chunk-a/pdf', controller.signal)).rejects.toMatchObject({ name: 'AbortError' });
      controller.abort();
      await failure;
      await pending;
      expect(fetchMock).toHaveBeenCalledOnce();
    } finally { cache.clear(); }
  });

  it('times out an unclaimed prefetch without retaining a pending request', async () => {
    const cache = new PdfPrefetch();
    let signal!: AbortSignal;
    vi.stubGlobal('fetch', vi.fn().mockImplementation((_url, options) => new Promise<Response>((_resolve, reject) => {
      signal = options.signal;
      signal.addEventListener('abort', () => reject(signal.reason), { once: true });
    })));
    vi.useFakeTimers();
    try {
      const pending = cache.prefetch('/api/sources/chunk-a/pdf');
      await vi.advanceTimersByTimeAsync(15_001);
      await pending;
      expect(signal.aborted).toBe(true);
    } finally { cache.clear(); vi.useRealTimers(); }
  });

  it('limits speculative data to 16 MiB but keeps ordinary click loading available', async () => {
    const cache = new PdfPrefetch();
    const cancel = vi.fn();
    const fetchMock = vi.fn().mockResolvedValueOnce(new Response(new ReadableStream({ cancel }), {
      headers: { ETag: '"version-1"', 'Content-Type': 'application/pdf', 'Content-Length': String(16 * 1024 * 1024 + 1) },
    })).mockResolvedValueOnce(deliveredPdf());
    vi.stubGlobal('fetch', fetchMock);
    try {
      await cache.prefetch('/api/sources/chunk-a/pdf');
      expect(cancel).toHaveBeenCalledOnce();
      expect(new TextDecoder().decode(await cache.load('/api/sources/chunk-a/pdf'))).toBe('%PDF-');
      expect(fetchMock).toHaveBeenCalledTimes(2);
    } finally { cache.clear(); }
  });

  it('falls back to ordinary loading if a shared speculative request fails', async () => {
    const cache = new PdfPrefetch();
    let complete!: (response: Response) => void;
    const fetchMock = vi.fn().mockImplementationOnce(() => new Promise<Response>(resolve => { complete = resolve; }))
      .mockResolvedValueOnce(deliveredPdf());
    vi.stubGlobal('fetch', fetchMock);
    try {
      const pending = cache.prefetch('/api/sources/chunk-a/pdf');
      const clicked = cache.load('/api/sources/chunk-a/pdf');
      complete(new Response(null, { status: 503 }));
      expect(new TextDecoder().decode(await clicked)).toBe('%PDF-');
      await pending;
      expect(fetchMock).toHaveBeenCalledTimes(2);
    } finally { cache.clear(); }
  });

  it('loads one bounded GET without HEAD or PDF.js range requests', async () => {
    const actual = await vi.importActual<typeof import('../src/pdf')>('../src/pdf');
    const task = pdfTask();
    vi.mocked(getDocument).mockReturnValue(task as never);
    const headers = { ETag: '"version-1"', 'Content-Type': 'application/pdf', 'Content-Length': '5' };
    const fetchMock = vi.fn().mockResolvedValueOnce(new Response('%PDF-', { headers }));
    vi.stubGlobal('fetch', fetchMock);
    const controller = new AbortController();
    expect(await actual.loadPdf('/api/sources/chunk-a/pdf', controller.signal)).toBe(task);
    expect(fetchMock).toHaveBeenCalledOnce();
    expect(fetchMock).toHaveBeenCalledWith('/api/sources/chunk-a/pdf', {
      method: 'GET', signal: controller.signal,
      redirect: 'error', credentials: 'same-origin', cache: 'no-store',
    });
    expect(getDocument).toHaveBeenCalledWith(expect.objectContaining({
      data: new Uint8Array([37, 80, 68, 70, 45]), useWasm: false, enableXfa: false,
      disableFontFace: true, useSystemFonts: false, maxImageSize: 16_000_000,
      stopAtErrors: true,
    }));
    expect(vi.mocked(getDocument).mock.lastCall?.[0]).not.toHaveProperty('url');
  });

  it('retries a temporary GET 503 without parallel downloads', async () => {
    const actual = await vi.importActual<typeof import('../src/pdf')>('../src/pdf');
    const headers = { ETag: '"version-1"', 'Content-Type': 'application/pdf', 'Content-Length': '5' };
    const task = pdfTask();
    vi.mocked(getDocument).mockReturnValue(task as never);
    let busy = true;
    const fetchMock = vi.fn().mockImplementation(async () => {
      if (busy) {
        busy = false;
        return new Response(null, { status: 503 });
      }
      return new Response('%PDF-', { headers });
    });
    vi.stubGlobal('fetch', fetchMock);
    vi.useFakeTimers();
    try {
      const pending = actual.loadPdf('/api/sources/chunk-a/pdf');
      await vi.runAllTimersAsync();
      expect(await pending).toBe(task);
      expect(fetchMock).toHaveBeenCalledTimes(2);
    } finally { vi.useRealTimers(); }
  });

  it('stops after three retries instead of retrying a busy server indefinitely', async () => {
    const actual = await vi.importActual<typeof import('../src/pdf')>('../src/pdf');
    const fetchMock = vi.fn().mockImplementation(async () => new Response(null, { status: 503 }));
    vi.stubGlobal('fetch', fetchMock);
    vi.useFakeTimers();
    try {
      const failure = expect(actual.loadPdf('/api/sources/chunk-a/pdf')).rejects.toMatchObject({ status: 503 });
      await vi.runAllTimersAsync();
      await failure;
      expect(fetchMock).toHaveBeenCalledTimes(4);
      expect(getDocument).not.toHaveBeenCalled();
    } finally { vi.useRealTimers(); }
  });

  it('cancels a pending retry without issuing another request', async () => {
    const actual = await vi.importActual<typeof import('../src/pdf')>('../src/pdf');
    const controller = new AbortController();
    const fetchMock = vi.fn().mockResolvedValue(new Response(null, { status: 503 }));
    vi.stubGlobal('fetch', fetchMock);
    vi.useFakeTimers();
    try {
      const failure = expect(actual.loadPdf('/api/sources/chunk-a/pdf', controller.signal)).rejects.toMatchObject({ name: 'AbortError' });
      await vi.advanceTimersByTimeAsync(0);
      controller.abort();
      await failure;
      await vi.runAllTimersAsync();
      expect(fetchMock).toHaveBeenCalledOnce();
      expect(getDocument).not.toHaveBeenCalled();
    } finally { vi.useRealTimers(); }
  });

  it.each(['', '4', '1.5', String(100 * 1024 * 1024 + 1)])('cancels an invalid or excessive PDF response before reading: %s', async (size) => {
    const actual = await vi.importActual<typeof import('../src/pdf')>('../src/pdf');
    const cancel = vi.fn();
    const body = new ReadableStream<Uint8Array>({ cancel });
    const fetchMock = vi.fn().mockResolvedValue(new Response(body, {
      headers: { ETag: '"version-1"', 'Content-Type': 'application/pdf', 'Content-Length': size },
    }));
    vi.stubGlobal('fetch', fetchMock);
    await expect(actual.loadPdf('/api/sources/chunk-a/pdf')).rejects.toBeDefined();
    expect(cancel).toHaveBeenCalledOnce();
    expect(fetchMock).toHaveBeenCalledOnce();
    expect(getDocument).not.toHaveBeenCalled();
  });

  it.each([
    { body: '%PDF', etag: '"version-1"', size: '5', status: 200 },
    { body: '%PDF-X', etag: '"version-1"', size: '5', status: 200 },
    { body: 'hello', etag: '"version-1"', size: '5', status: 200 },
    { body: '%PDF-', etag: 'W/"version-1"', size: '5', status: 200 },
    { body: '%PDF-', etag: '', size: '5', status: 200 },
    { body: '%PDF-', etag: 'version-1', size: '5', status: 200 },
    { body: '%PDF-', etag: '"version-1"', size: '6', status: 200 },
    { body: '%PDF-', etag: '"version-1"', size: '5', status: 206 },
  ])('rejects inconsistent downloads before handing data to PDF.js: %j', async ({ body, etag, size, status }) => {
    const actual = await vi.importActual<typeof import('../src/pdf')>('../src/pdf');
    vi.stubGlobal('fetch', vi.fn().mockResolvedValueOnce(new Response(body, {
      status, headers: { ETag: etag, 'Content-Type': 'application/pdf', 'Content-Length': size },
    })));
    await expect(actual.loadPdf('/api/sources/chunk-a/pdf')).rejects.toThrow();
    expect(getDocument).not.toHaveBeenCalled();
  });

  it.each([403, 409, 413, 415, 504])('does not retry a download failure with status %s', async (status) => {
    const actual = await vi.importActual<typeof import('../src/pdf')>('../src/pdf');
    const fetchMock = vi.fn().mockResolvedValueOnce(new Response(null, { status }));
    vi.stubGlobal('fetch', fetchMock);
    await expect(actual.loadPdf('/api/sources/chunk-a/pdf')).rejects.toMatchObject({ status });
    expect(fetchMock).toHaveBeenCalledOnce();
    expect(getDocument).not.toHaveBeenCalled();
  });

  it('cancels an in-progress response body when the viewer closes', async () => {
    const actual = await vi.importActual<typeof import('../src/pdf')>('../src/pdf');
    const controller = new AbortController();
    const cancel = vi.fn();
    const body = new ReadableStream<Uint8Array>({ cancel });
    const headers = { ETag: '"version-1"', 'Content-Type': 'application/pdf', 'Content-Length': '5' };
    vi.stubGlobal('fetch', vi.fn().mockResolvedValueOnce(new Response(body, { headers })));
    const failure = expect(actual.loadPdf('/api/sources/chunk-a/pdf', controller.signal)).rejects.toMatchObject({ name: 'AbortError' });
    await waitFor(() => expect(body.locked).toBe(true));
    controller.abort();
    await failure;
    expect(cancel).toHaveBeenCalledOnce();
    expect(body.locked).toBe(false);
    expect(getDocument).not.toHaveBeenCalled();
  });

  it('opens from a verified source without linking to a private Blob', async () => {
    const open = vi.fn();
    render(<ul><SourceCard source={source} number={1} onPreview={open} /></ul>);
    await userEvent.click(screen.getByRole('button', { name: /PDFを開く/ }));
    expect(open).toHaveBeenCalledWith(source, []);
    expect(screen.queryByRole('link')).not.toBeInTheDocument();
    expect(screen.getByText('閾値以上の検索ヒットなし')).toBeVisible();
  });

  it('does not offer an unavailable preview or expose a private link', () => {
    render(<ul><SourceCard source={{ ...source, preview: {
      status: 'unavailable', document_id: null, page_number: null, reason: 'lookup_failed',
    } }} number={1} onPreview={vi.fn()} /></ul>);
    expect(screen.getByText('PDFプレビューを利用できません')).toBeVisible();
    expect(screen.queryByRole('button')).not.toBeInTheDocument();
    expect(screen.queryByRole('link')).not.toBeInTheDocument();
  });

  it('renders an indexed page and supports next, previous, page input, zoom and close', async () => {
    const task = pdfTask();
    vi.mocked(loadPdf).mockResolvedValue(task as never);
    const close = vi.fn();
    const view = render(<PdfViewer source={source} onClose={close} />);
    const controls = view.container.querySelector('.pdf-toolbar')!;
    expect(controls.previousElementSibling).toHaveClass('pdf-surface');
    expect(controls.parentElement?.lastElementChild).toBe(controls);
    expect(screen.getByRole('heading', { name: source.title })).toBeVisible();
    expect(view.container.querySelector('.pdf-header p')).toBeNull();
    expect(screen.queryByRole('link')).not.toBeInTheDocument();
    expect(screen.queryByRole('button', { name: /ダウンロード|幅に合わせる|全画面|Download|Fit width|full.?screen/i })).not.toBeInTheDocument();
    await waitFor(() => expect(screen.getByRole('spinbutton', { name: 'ページ' })).toHaveValue(2));
    await userEvent.click(screen.getByRole('button', { name: '次のページ' }));
    expect(screen.getByRole('spinbutton', { name: 'ページ' })).toHaveValue(3);
    expect(screen.getByRole('button', { name: '次のページ' })).toBeDisabled();
    await userEvent.click(screen.getByRole('button', { name: '前のページ' }));
    fireEvent.change(screen.getByRole('spinbutton', { name: 'ページ' }), { target: { value: '1' } });
    fireEvent.submit(screen.getByRole('spinbutton', { name: 'ページ' }).closest('form')!);
    expect(screen.getByRole('spinbutton', { name: 'ページ' })).toHaveValue(1);
    await userEvent.click(screen.getByRole('button', { name: '拡大' }));
    expect(screen.getByText('125%')).toBeVisible();
    await userEvent.click(screen.getByRole('button', { name: '縮小' }));
    expect(screen.getByText('100%')).toBeVisible();
    await userEvent.click(screen.getByRole('button', { name: 'プレビューを閉じる' }));
    expect(close).toHaveBeenCalledOnce();
    view.unmount();
    expect(task.destroy).toHaveBeenCalledOnce();
  });

  it.each([null, 99])('does not guess an unknown or out-of-bounds indexed page: %s', async (page) => {
    vi.mocked(loadPdf).mockResolvedValue(pdfTask() as never);
    const candidate = { ...source, preview: page === null
      ? { status: 'ambiguous', document_id: 'chunk-a', page_number: null, reason: 'explicit_reference_required' }
      : { ...source.preview, page_number: page } } as Source;
    const view = render(<PdfViewer source={candidate} onClose={vi.fn()} />);
    await waitFor(() => expect(screen.getByRole('spinbutton', { name: 'ページ' })).toBeEnabled());
    expect(screen.getByRole('spinbutton', { name: 'ページ' })).toHaveValue(1);
    expect(view.container.querySelector('.pdf-header p')).toBeNull();
    expect(screen.queryByText('ページ情報なし')).not.toBeInTheDocument();
    if (page !== null) {
      expect(screen.getByText('参照ページがPDFの範囲外のため、1ページ目を表示しています。').closest('.pdf-surface')).not.toBeNull();
    }
  });

  it('sanitizes failures and retries without exposing SDK diagnostics', async () => {
    const failed = { promise: Promise.reject({ status: 403, message: 'SECRET_URL_TOKEN' }), destroy: vi.fn().mockResolvedValue(undefined) };
    vi.mocked(loadPdf).mockResolvedValueOnce(failed as never).mockResolvedValueOnce(pdfTask() as never);
    render(<PdfViewer source={source} onClose={vi.fn()} />);
    expect(await screen.findByRole('alert')).toHaveTextContent('この文書へのアクセス権限を確認できません。');
    expect(screen.queryByText(/SECRET/)).not.toBeInTheDocument();
    await userEvent.click(screen.getByRole('button', { name: '再試行' }));
    await waitFor(() => expect(screen.getByRole('spinbutton', { name: 'ページ' })).toBeEnabled());
    expect(failed.destroy).toHaveBeenCalledOnce();
  });

  it('destroys a superseded load even if its module resolves after closing', async () => {
    let resolve!: (task: never) => void;
    vi.mocked(loadPdf).mockReturnValue(new Promise((done) => { resolve = done; }));
    const view = render(<PdfViewer source={source} onClose={vi.fn()} />);
    await waitFor(() => expect(loadPdf).toHaveBeenCalledOnce());
    view.unmount();
    const task = pdfTask();
    await act(async () => { resolve(task as never); });
    expect(task.destroy).toHaveBeenCalledOnce();
  });

  it('restores focus to the source trigger on close', async () => {
    vi.mocked(loadPdf).mockResolvedValue(pdfTask() as never);
    const trigger = window.document.createElement('button');
    window.document.body.append(trigger);
    trigger.focus();
    const view = render(<PdfViewer source={source} onClose={vi.fn()} />);
    expect(screen.getByRole('button', { name: 'プレビューを閉じる' })).toHaveFocus();
    expect(window.document.documentElement.style.overflow).toBe('hidden');
    view.unmount();
    expect(trigger).toHaveFocus();
    expect(window.document.documentElement.style.overflow).toBe('');
    trigger.remove();
  });

  it('closes on Escape while focus is inside the dialog', () => {
    vi.mocked(loadPdf).mockReturnValue(new Promise(() => {}));
    const close = vi.fn();
    render(<PdfViewer source={source} onClose={close} />);
    fireEvent.keyDown(screen.getByRole('button', { name: 'プレビューを閉じる' }), { key: 'Escape' });
    expect(close).toHaveBeenCalledOnce();
  });

  it.each(['../file', 'x\n', '', 'x'.repeat(1025)])('rejects unsafe IDs: %s', (identifier) => {
    expect(() => pdfEndpoint(identifier)).toThrow();
  });

  it('rejects cross-origin delivery and keeps the configured same-origin prefix', () => {
    expect(() => pdfEndpoint('chunk-a', 'https://other.test')).toThrow();
    expect(pdfEndpoint('chunk-a', `${window.location.origin}/prefix`)).toBe(`${window.location.origin}/prefix/api/sources/chunk-a/pdf`);
  });

  it.each([403, 404, 409, 413, 415, 503, 504])('uses a safe public message for status %s', (status) => {
    expect(pdfErrorMessage({ status, message: 'SECRET', url: 'SECRET' })).not.toContain('SECRET');
  });
});