import { describe, expect, it } from 'vitest';
import { citationTarget, presentCitations, presentDocuments, rankedPreviewPages, searchHitPages } from '../src/citations';
import type { Source } from '../src/api';

describe('citation presentation', () => {
  it('ranks confirmed hits by score, keeps ties stable, and deduplicates pages using the best score', () => {
    const hit = (page: number, score?: number): Source => ({ title: 'Guide.pdf', url: null,
      start_index: null, end_index: null, search_score: score,
      preview: { status: 'confirmed', document_id: `chunk-${page}`, page_number: page, reason: 'verified_reference' },
    });
    const hits = [hit(3, 2.5), hit(11), hit(9, 3.8), hit(3, 3.1), hit(7, 3.1), hit(4)];
    expect(rankedPreviewPages(hits).map(source => [source.preview?.page_number, source.search_score]))
      .toEqual([[9, 3.8], [3, 3.1], [7, 3.1], [11, undefined], [4, undefined]]);
    expect(hits[0].search_score).toBe(2.5);
    expect(searchHitPages([...hits, hit(5, 1.99), hit(6, 2), hit(8, NaN)]).map(source => source.preview?.page_number))
      .toEqual([9, 3, 7, 6]);
  });

  const first = '[4:0\u2020source]';
  const second = '\u30104:1\u2020Guide.pdf\u3011';
  const text = `First ${first}. Next ${second}. Again ${first}.`;
  function reference(marker: string, documentId = 'chunk-a', page = 3): Source {
    const start = Array.from(text.slice(0, text.indexOf(marker))).length;
    return {
      title: 'Guide.pdf', url: null, start_index: start, end_index: start + Array.from(marker).length,
      preview: { status: 'confirmed', document_id: documentId, page_number: page, reason: 'verified_reference' },
    };
  }

  it('numbers in answer order, repeats the same reference, and keeps different pages separate', () => {
    const result = presentCitations(text, [reference(second, 'chunk-b', 9), reference(first), reference(first)]);
    expect(result.sources.map(entry => [entry.number, entry.source.preview?.page_number])).toEqual([[1, 3], [2, 9]]);
    expect(result.parts.filter(part => typeof part !== 'string').map(entry => entry.number)).toEqual([1, 2, 1]);
    expect(result.parts.filter(part => typeof part === 'string').join('')).toBe('First . Next . Again .');
  });

  it('deduplicates different markers pointing to the same document and page', () => {
    const result = presentCitations(text, [reference(first), reference(second)]);
    expect(result.sources).toHaveLength(1);
    expect(result.parts.filter(part => typeof part !== 'string').map(entry => entry.number)).toEqual([1, 1, 1]);
  });

  it('does not merge documents just because their titles and pages match', () => {
    expect(presentCitations(text, [reference(first), reference(second, 'chunk-b')]).sources).toHaveLength(2);
  });

  it('hides unmapped markers without linking them to an arbitrary source', () => {
    const result = presentCitations(text, [reference(first)]);
    expect(result.parts.filter(part => typeof part !== 'string').map(entry => entry.number)).toEqual([1, 1]);
    expect(result.parts.filter(part => typeof part === 'string').join('')).not.toMatch(/4:|source|Guide.pdf/);
  });

  it('does not choose between conflicting annotations for the same marker', () => {
    const result = presentCitations(text, [reference(first), reference(first, 'chunk-b')]);
    expect(result.sources).toHaveLength(2);
    expect(result.parts.every(part => typeof part === 'string')).toBe(true);
  });

  it('uses code-point offsets when an emoji precedes a citation', () => {
    const answer = `\u{1f4d6} ${first}`;
    const source = { ...reference(first), start_index: 2, end_index: Array.from(answer).length };
    const result = presentCitations(answer, [source]);
    expect(result.parts[0]).toBe('\u{1f4d6} ');
    expect(result.parts[1]).toEqual({ number: 1, source });
  });

  it('preserves plain answer text and cards when legacy offsets do not identify markers', () => {
    const source = { ...reference(first), start_index: null, end_index: null };
    expect(presentCitations('Plain\nanswer.', [source])).toEqual({ parts: ['Plain\nanswer.'], sources: [{ number: 1, source }] });
  });

  it.each(['bare', 'markdown', 'autolink'])('hides %s source URLs without moving inline citations', (format) => {
    const url = 'https://account.blob.core.windows.net/documents/%E6%97%A5%E6%9C%AC.pdf?sig=secret';
    const link = format === 'markdown' ? `[Guide](${url})` : format === 'autolink' ? `<${url}>` : url;
    const answer = `First ${link} ${first}. Next claim.`;
    const start = answer.indexOf(first);
    const source = { ...reference(first), start_index: start, end_index: start + first.length };
    const result = presentCitations(answer, [source]);
    const rendered = result.parts.map(part => typeof part === 'string' ? part : `[${part.number}]`).join('');
    expect(rendered).toBe(`First ${format === 'markdown' ? 'Guide' : ''} [1]. Next claim.`);
    expect(rendered).not.toMatch(/https?:|blob\.core|sig=|secret|%E6/);
    expect(result.sources).toHaveLength(1);
  });

  it('hides public citation URLs but retains unrelated URLs in the answer', () => {
    const source = { ...reference(first), url: 'https://docs.test/guide.pdf', start_index: null, end_index: null };
    const result = presentCitations('Guide https://docs.test/guide.pdf?token=secret\nPortal https://portal.test/', [source]);
    expect(result.parts.join('')).toBe('Guide \nPortal https://portal.test/');
  });
});

describe('citation URI guard', () => {
  it('groups pages by document key without merging identical titles and removes inline citations', () => {
    const source = (key: string, id: string, page: number): Source => ({
      document_key: key.repeat(64), title: 'Same.pdf', url: null, start_index: null, end_index: null,
      preview: { status: 'confirmed', document_id: id, page_number: page, reason: 'verified_reference' },
    });
    const result = presentDocuments('Answer [0:0†source] [1] (0,1)', [
      source('a', 'chunk-a3', 3), source('a', 'chunk-a9', 9), source('a', 'duplicate', 3), source('b', 'chunk-b', 3),
    ]);
    expect(result.text.trim()).toBe('Answer');
    expect(result.documents).toHaveLength(2);
    expect(result.documents[0].pages.map(page => page.preview?.page_number)).toEqual([3, 9]);
    expect(result.documents[1].pages[0].preview?.document_id).toBe('chunk-b');
  });

  it('does not merge unidentifiable private documents based on filename', () => {
    const source: Source = { title: 'Same.pdf', url: null, start_index: null, end_index: null };
    expect(presentDocuments('Answer', [source, source]).documents).toHaveLength(2);
  });

  it('accepts HTTPS document links without claiming host authorization', () => {
    expect(citationTarget({ url: 'https://docs.example.com/policy#section' })).toEqual({
      kind: 'public', href: 'https://docs.example.com/policy#section', hostname: 'docs.example.com',
    });
  });

  it.each([
    null,
    'https://account.blob.core.windows.net/private/handbook.pdf?sig=secret',
    'https://account.blob.core.windows.net./private/handbook.pdf',
    'https://account.blob.core.usgovcloudapi.net/document',
    'https://account.blob.core.chinacloudapi.cn/document',
    'https://account.z00.blob.storage.azure.net/document',
    'https://ACCOUNT.BLOB.CORE.WINDOWS.NET/private/document',
  ])('keeps private Blob citations non-clickable: %s', (url) => {
    expect(citationTarget({ url })).toEqual({ kind: 'private' });
  });

  it.each([
    '', 'javascript:alert(1)', 'data:text/html,<script>alert(1)</script>',
    'http://example.com', '//example.com', '/api/secret', 'https://',
    'https://user:pass@example.com', 'https://trusted.example@evil.example',
    'https://user:pass@account.blob.core.windows.net/private/document',
    'http://account.blob.core.windows.net/private/document',
    'https://example.com:8443', 'https://example.com\\@evil.example',
    'https://example.com\n/x', 'https://example.com/\u202etxt',
    'https://localhost', 'https://127.0.0.1', 'https://169.254.169.254',
    'https://[::1]', 'https://backend-app-name', 'https://app.internal', 'https://app.local',
  ])('never creates a link for unsafe URL %s', (url) => {
    expect(citationTarget({ url })).toEqual({ kind: 'unavailable' });
  });

  it.each([
    'evilblob.core.windows.net',
    'evilblob.core.usgovcloudapi.net',
    'evilblob.core.chinacloudapi.cn',
    'evilblob.storage.azure.net',
    'account.blob.core.windows.net.evil.example',
    'account.blob.core.windows.net.evil.example.',
  ])('does not label a Blob suffix lookalike as private: %s', (hostname) => {
    const url = `https://${hostname}/doc`;
    expect(citationTarget({ url })).toEqual({ kind: 'public', href: url, hostname: hostname.replace(/\.$/, '') });
    // Syntax checks are not host approval: an exact-host allowlist must be enforced server-side.
  });
});