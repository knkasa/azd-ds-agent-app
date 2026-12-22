import type { ChatResponse, ServiceSearchDemoResponse, ServiceSearchResponse } from '../src/api';

export const serviceDemo: ServiceSearchDemoResponse = {
  is_demo: true,
  items: [
    {
      id: 'test-service-a', name: '[TEST ONLY] Service A', description: 'Synthetic UI connection data. Not an available service.',
      categories: ['レジャー', '学習・体験'], regions: ['東京都', '神奈川県'],
      benefit_price: 0, required_points: null, tags: ['屋内', '家族向け'], detail_url: '/demo/services/test-service-a',
      usage_count: 100, review_rating: 4.2,
    },
    {
      id: 'test-service-b', name: '[TEST ONLY] Service B', description: 'Synthetic UI connection data. Not an available service.',
      categories: ['グルメ'], regions: ['東京都'],
      benefit_price: null, required_points: 0, tags: [], detail_url: '/demo/services/test-service-b',
      usage_count: 50, review_rating: null,
    },
  ],
  total: 2,
  request_id: 'demo-request-123',
};

export const serviceSearch: ServiceSearchResponse = {
  ...serviceDemo,
  search_mode: 'keyword',
  keywords: ['屋内'],
  min_price: null, max_price: null, sort_order: 'popular',
};

export const answer: ChatResponse = {
  answer: 'Employees can find health benefits in the benefits guide.\nCheck the source for eligibility.',
  sources: [
    { title: 'Benefits guide', url: 'https://example.com/benefits', start_index: 0, end_index: 52 },
    { title: 'Employee handbook', url: null, start_index: null, end_index: null },
  ],
  request_id: 'request-123',
};

export function jsonResponse(data: unknown = answer, status = 200) {
  return new Response(JSON.stringify(data), { status, headers: { 'Content-Type': 'application/json' } });
}

export function pendingFetch(_url: unknown, init?: RequestInit): Promise<Response> {
  return new Promise((_resolve, reject) => {
    const abort = () => reject(new DOMException('Aborted', 'AbortError'));
    if (init?.signal?.aborted) abort();
    else init?.signal?.addEventListener('abort', abort, { once: true });
  });
}