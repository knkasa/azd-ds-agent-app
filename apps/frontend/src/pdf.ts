import type { PDFDocumentLoadingTask } from 'pdfjs-dist';
import workerUrl from 'pdfjs-dist/build/pdf.worker.min.mjs?url';

const MAX_PDF_BYTES = 100 * 1024 * 1024;
const PREFETCH_MAX_BYTES = 16 * 1024 * 1024;
const PREFETCH_TTL_MS = 60_000;

interface PdfData { bytes: Uint8Array; etag: string }
interface PrefetchEntry {
  url: string;
  controller: AbortController;
  promise?: Promise<PdfData>;
  data?: PdfData;
  timer: ReturnType<typeof setTimeout>;
}

function retryDelay(milliseconds: number, signal?: AbortSignal): Promise<void> {
  signal?.throwIfAborted();
  return new Promise((resolve, reject) => {
    const abort = () => {
      clearTimeout(timer);
      signal?.removeEventListener('abort', abort);
      reject(signal?.reason ?? new DOMException('Aborted', 'AbortError'));
    };
    const timer = setTimeout(() => {
      signal?.removeEventListener('abort', abort);
      resolve();
    }, milliseconds);
    signal?.addEventListener('abort', abort, { once: true });
  });
}

async function requestPdf(url: string, options: RequestInit, { notModified = false, retry = true } = {}): Promise<Response> {
  for (let attempt = 0; ; attempt += 1) {
    options.signal?.throwIfAborted();
    const response = await fetch(url, {
      credentials: 'same-origin', cache: 'no-store', redirect: 'error', ...options,
    });
    if (response.status !== 503 || !retry || attempt === 3) {
      if (!response.ok && !(notModified && response.status === 304)) {
        await response.body?.cancel();
        throw { status: response.status };
      }
      return response;
    }
    await response.body?.cancel();
    await retryDelay(1000 * 2 ** attempt, options.signal ?? undefined);
  }
}

async function downloadPdf(url: string, signal?: AbortSignal, {
  previous, maxBytes = MAX_PDF_BYTES, speculative = false,
}: { previous?: PdfData; maxBytes?: number; speculative?: boolean } = {}): Promise<PdfData> {
  const options: RequestInit = { method: 'GET', signal };
  if (previous) options.headers = { 'If-None-Match': previous.etag };
  const download = await requestPdf(url, options, { notModified: Boolean(previous), retry: !speculative });
  const etag = download.headers.get('etag');
  if (download.status === 304 && previous) {
    if (etag !== previous.etag) {
      await download.body?.cancel();
      throw new Error('Invalid PDF version');
    }
    signal?.throwIfAborted();
    return previous;
  }
  const size = Number(download.headers.get('content-length'));
  if (download.status !== 200 || !etag || !/^"[A-Za-z0-9_-]{1,128}"$/.test(etag)
    || download.headers.get('content-type')?.split(';')[0] !== 'application/pdf'
    || !Number.isSafeInteger(size) || size < 5 || !download.body) {
    await download.body?.cancel();
    throw new Error('Invalid PDF response');
  }
  if (size > maxBytes) {
    await download.body.cancel();
    throw { status: 413 };
  }
  const data = new Uint8Array(size);
  const reader = download.body.getReader();
  const abort = () => { void reader.cancel().catch(() => {}); };
  signal?.addEventListener('abort', abort, { once: true });
  let offset = 0;
  try {
    while (true) {
      signal?.throwIfAborted();
      const { done, value } = await reader.read();
      signal?.throwIfAborted();
      if (done) break;
      if (value.byteLength > size - offset) throw new Error('Invalid PDF length');
      data.set(value, offset);
      offset += value.byteLength;
    }
    if (offset !== size || String.fromCharCode(...data.subarray(0, 5)) !== '%PDF-') {
      throw new Error('Invalid PDF data');
    }
  } finally {
    signal?.removeEventListener('abort', abort);
    try { await reader.cancel(); } finally { reader.releaseLock(); }
  }
  signal?.throwIfAborted();
  return { bytes: data, etag };
}

export class PdfPrefetch {
  private entry?: PrefetchEntry;

  clear(): void {
    const entry = this.entry;
    this.entry = undefined;
    if (!entry) return;
    clearTimeout(entry.timer);
    entry.controller.abort();
    entry.data?.bytes.fill(0);
    entry.data = undefined;
    entry.promise = undefined;
  }

  prefetch(url: string): Promise<void> {
    if (this.entry?.url === url) return this.entry.promise?.then(() => {}, () => {}) ?? Promise.resolve();
    this.clear();
    const controller = new AbortController();
    const promise = downloadPdf(url, controller.signal, { maxBytes: PREFETCH_MAX_BYTES, speculative: true });
    const entry: PrefetchEntry = {
      url, controller, promise,
      timer: setTimeout(() => { if (this.entry === entry) this.clear(); }, 15_000),
    };
    this.entry = entry;
    return promise.then(data => {
      if (this.entry !== entry) { data.bytes.fill(0); return; }
      entry.promise = undefined;
      entry.data = data;
      this.expire(entry);
    }, () => { if (this.entry === entry) this.clear(); });
  }

  private expire(entry: PrefetchEntry): void {
    clearTimeout(entry.timer);
    entry.timer = setTimeout(() => { if (this.entry === entry) this.clear(); }, PREFETCH_TTL_MS);
  }

  async load(url: string, signal?: AbortSignal): Promise<Uint8Array> {
    signal?.throwIfAborted();
    const entry = this.entry;
    if (!entry || entry.url !== url) {
      this.clear();
      return (await downloadPdf(url, signal)).bytes;
    }
    clearTimeout(entry.timer);
    const abort = () => { if (this.entry === entry) this.clear(); };
    signal?.addEventListener('abort', abort, { once: true });
    const pending = !entry.data;
    try {
      const data = entry.data
        ? await downloadPdf(url, entry.controller.signal, { previous: entry.data })
        : await entry.promise!;
      signal?.throwIfAborted();
      entry.controller.signal.throwIfAborted();
      if (this.entry === entry && data.bytes.byteLength <= PREFETCH_MAX_BYTES) {
        if (entry.data && entry.data !== data) entry.data.bytes.fill(0);
        entry.data = data;
        this.expire(entry);
        return data.bytes.slice();
      }
      if (this.entry === entry) this.clear();
      return data.bytes;
    } catch (failure) {
      if (this.entry === entry) this.clear();
      if (pending && !signal?.aborted && (failure as { name?: string })?.name !== 'AbortError') {
        return (await downloadPdf(url, signal)).bytes;
      }
      throw failure;
    } finally {
      signal?.removeEventListener('abort', abort);
    }
  }
}

export async function loadPdf(url: string, signal?: AbortSignal, prefetch?: PdfPrefetch): Promise<PDFDocumentLoadingTask> {
  const data = prefetch ? await prefetch.load(url, signal) : (await downloadPdf(url, signal)).bytes;
  signal?.throwIfAborted();
  const pdfjs = await import('pdfjs-dist');
  signal?.throwIfAborted();
  pdfjs.GlobalWorkerOptions.workerSrc = workerUrl;
  const assets = `${import.meta.env.BASE_URL}pdfjs/`;
  return pdfjs.getDocument({
    data,
    cMapUrl: `${assets}cmaps/`, cMapPacked: true,
    standardFontDataUrl: `${assets}standard_fonts/`, wasmUrl: `${assets}wasm/`,
    useWasm: false, enableXfa: false, disableFontFace: true,
    useSystemFonts: false, maxImageSize: 16_000_000,
    stopAtErrors: true,
  });
}

export function pdfErrorMessage(error: unknown): string {
  const value = error as { status?: number; name?: string } | null;
  if (value?.status === 403) return 'この文書へのアクセス権限を確認できません。';
  if (value?.status === 404) return 'この文書は見つからないか、利用できなくなっています。';
  if (value?.status === 409) return '文書が更新されました。プレビューを開き直してください。';
  if (value?.status === 413) return 'このPDFはプレビュー可能なサイズを超えています。';
  if (value?.status === 415) return 'この文書はプレビューに対応したPDFではありません。';
  if (value?.status === 503 || value?.status === 504) return '現在PDFを取得できません。時間をおいてもう一度お試しください。';
  if (value?.name === 'PasswordException') return 'パスワード付きのPDFはプレビューできません。';
  return 'PDFを読み込めませんでした。接続を確認してもう一度お試しください。';
}