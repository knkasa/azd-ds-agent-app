import type { Source } from './api';

export interface NumberedSource {
  number: number;
  source: Source;
}

export type AnswerPart = string | NumberedSource;

export interface DocumentSource extends NumberedSource {
  pages: Source[];
}

const NATIVE_CITATION = /[\[\u3010][0-9]{1,6}:[0-9]{1,3}\u2020[^\[\]\u3010\u3011\r\n]{1,256}[\]\u3011]/gu;

function sourceLocation(value: string): string | null {
  try {
    const url = new URL(value);
    url.search = '';
    url.hash = '';
    return url.href.replace(/%[0-9a-f]{2}/gi, escape => escape.toUpperCase());
  } catch {
    return null;
  }
}

export function presentCitations(answer: string, sources: Source[]): { parts: AnswerPart[]; sources: NumberedSource[] } {
  const sourceLocations = new Set(sources.flatMap(source => source.url ? [sourceLocation(source.url)] : []));
  const isSourceUrl = (url: string) => citationTarget({ url }).kind === 'private'
    || sourceLocations.has(sourceLocation(url) ?? '');
  const hideSourceUrls = (text: string) => text
    .replace(/\[([^\]\r\n]+)\]\((https?:\/\/[^\s)]+)\)/giu,
      (original, label: string, url: string) => isSourceUrl(url) ? label : original)
    .replace(/<(https?:\/\/[^\s<>]+)>/giu,
      (original, url: string) => isSourceUrl(url) ? '' : original)
    .replace(/https?:\/\/[^\s<>"\u3000-\u3002]+/giu,
      url => isSourceUrl(url) ? '' : url);
  const characters = Array.from(answer);
  const identities = new Map<string, NumberedSource>();
  const markers = new Map<string, NumberedSource | null>();
  const entries = sources.map((source, index) => {
    const { start_index: start, end_index: end, preview } = source;
    const span = start !== null && end !== null && start >= 0 && end > start && end <= characters.length && end - start <= 280
      ? characters.slice(start, end).join('') : '';
    const marker = [...span.matchAll(NATIVE_CITATION)].some(match => match[0] === span) ? span : '';
    const target = citationTarget(source);
    const identity = preview?.document_id && preview.status !== 'unavailable'
      ? ['pdf', preview.document_id, preview.page_number]
      : target.kind === 'public' ? ['url', target.href]
        : marker ? ['marker', marker, source.title] : ['source', index];
    const key = JSON.stringify(identity);
    let entry = identities.get(key);
    if (!entry) {
      entry = { number: 0, source };
      identities.set(key, entry);
    }
    if (marker) {
      const previous = markers.get(marker);
      markers.set(marker, previous === undefined || previous === entry ? entry : null);
    }
    return entry;
  });
  const numbered: NumberedSource[] = [];
  const number = (entry: NumberedSource) => {
    if (!entry.number) {
      entry.number = numbered.length + 1;
      numbered.push(entry);
    }
    return entry;
  };
  const parts: AnswerPart[] = [];
  let offset = 0;
  for (const match of answer.matchAll(NATIVE_CITATION)) {
    if (match.index > offset) parts.push(answer.slice(offset, match.index));
    const entry = markers.get(match[0]);
    if (entry) parts.push(number(entry));
    offset = match.index + match[0].length;
  }
  if (offset < answer.length) parts.push(answer.slice(offset));
  entries.forEach(number);
  return { parts: parts.map(part => typeof part === 'string' ? hideSourceUrls(part) : part), sources: numbered };
}

export function rankedPreviewPages(sources: Source[]): Source[] {
  const score = (source: Source) => Number.isFinite(source.search_score) ? source.search_score! : -Infinity;
  const ranked = sources.filter(source => source.preview?.document_id && source.preview.status !== 'unavailable')
    .sort((left, right) => {
      const confirmed = Number(right.preview?.status === 'confirmed') - Number(left.preview?.status === 'confirmed');
      if (confirmed) return confirmed;
      return score(left) === score(right) ? 0 : score(right) - score(left);
    });
  const pages = new Map<string, Source>();
  for (const source of ranked) {
    const key = source.preview?.status === 'confirmed'
      ? `page:${source.preview.page_number}` : `unknown:${source.preview?.document_id}`;
    if (!pages.has(key)) pages.set(key, source);
  }
  return [...pages.values()];
}

export function searchHitPages(sources: Source[]): Source[] {
  return rankedPreviewPages(sources.filter(source => source.preview?.status === 'confirmed'
    && Number.isFinite(source.search_score) && source.search_score! >= 2));
}

export function presentDocuments(answer: string, sources: Source[]): { text: string; documents: DocumentSource[] } {
  const presentation = presentCitations(answer, sources);
  const documents = new Map<string, DocumentSource>();
  for (const { source } of presentation.sources) {
    let key = source.document_key ? `document:${source.document_key}` : '';
    if (!key && citationTarget(source).kind === 'public' && source.url) {
      const url = new URL(source.url);
      url.hash = '';
      key = `url:${url.href}`;
    }
    if (!key) key = source.preview?.document_id
      ? `chunk:${source.preview.document_id}` : `unknown:${documents.size}`;
    let document = documents.get(key);
    if (!document) {
      document = { number: documents.size + 1, source, pages: [] };
      documents.set(key, document);
    }
    const page = source.preview?.status === 'confirmed' ? source.preview.page_number : null;
    const existing = document.pages.findIndex(existing => page !== null
      ? existing.preview?.status === 'confirmed' && existing.preview.page_number === page
      : existing.preview?.document_id === source.preview?.document_id);
    if (existing < 0) document.pages.push(source);
    else if ((source.search_score ?? -Infinity) > (document.pages[existing].search_score ?? -Infinity)) document.pages[existing] = source;
  }
  const text = presentation.parts.filter((part): part is string => typeof part === 'string').join('')
    .replace(/[\[\uFF3B\u3010]\s*\d+(?:\s*[,\u3001\uFF0C]\s*\d+)*\s*[\]\uFF3D\u3011]/gu, '')
    .replace(/[(\uFF08]\s*\d+(?:\s*[,\u3001\uFF0C]\s*\d+)+\s*[)\uFF09]/gu, '');
  return { text, documents: [...documents.values()] };
}

export type CitationTarget =
  | { kind: 'public'; href: string; hostname: string }
  | { kind: 'private' }
  | { kind: 'unavailable' };

const BLOB_DOMAINS = [
  'blob.core.windows.net',
  'blob.core.usgovcloudapi.net',
  'blob.core.chinacloudapi.cn',
  'blob.storage.azure.net',
];

/** URI syntax guard only: sanitization does not prove host approval or document access. */
export function citationTarget(source: Pick<Source, 'url'>): CitationTarget {
  if (source.url === null) return { kind: 'private' };
  if (!/^https:\/\//i.test(source.url) || /[\s\\\u0000-\u001f\u007f-\u009f\u200b-\u200f\u202a-\u202e\u2060-\u206f]/u.test(source.url)) {
    return { kind: 'unavailable' };
  }
  try {
    const url = new URL(source.url);
    if (url.protocol !== 'https:' || url.username || url.password || (url.port && url.port !== '443')) {
      return { kind: 'unavailable' };
    }
    const hostname = url.hostname.toLowerCase().replace(/\.$/, '');
    if (BLOB_DOMAINS.some((domain) => hostname === domain || hostname.endsWith(`.${domain}`))) {
      // Match a complete domain or a dot-delimited suffix, never "evilblob...".
      // Hide storage URLs/SAS tokens; this badge is not verified authorization.
      return { kind: 'private' };
    }
    if (!hostname.includes('.') || hostname.endsWith('.localhost') || hostname.endsWith('.local')
      || hostname.endsWith('.internal') || /^[\d.]+$/.test(hostname) || hostname.includes(':')) {
      return { kind: 'unavailable' };
    }
    return { kind: 'public', href: url.href, hostname };
  } catch {
    return { kind: 'unavailable' };
  }
}