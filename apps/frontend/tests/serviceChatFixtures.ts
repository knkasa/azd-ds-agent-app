import type { ServiceAgentResponse, ServiceRow, ServiceSearchContextSnapshot, ServiceSearchTableResult } from '../src/api';

export const conversationA = '5f4c18e2-0cac-4e56-a14f-05e542847c31';
export const conversationB = 'a7b9d1c3-159e-4982-91d9-140630166830';
export const serviceRequestId = 'c41eec7e-3444-4c28-9c52-517010e16629';

export const serviceRow: ServiceRow = {
  serviceId: 'test-service-a', serviceName: 'テスト用レジャーA',
  categories: '["レジャー", "学習・体験"]', regions: '["東京都","神奈川県"]',
  benefitPrice: 3000, requiredPoints: null, tags: '["屋内", "家族向け"]',
  summary: '表示しないサマリー', detailUrl: 'javascript:alert(1)', usageCount: 1234, reviewRating: 4.2,
};

export const serviceTable: ServiceSearchTableResult = {
  rows: [serviceRow, {
    ...serviceRow, serviceId: 'test-service-b', serviceName: 'テスト用グルメB',
    categories: '["グルメ"]', regions: '["オンライン"]', benefitPrice: null, requiredPoints: 0,
    tags: '[]', usageCount: 0, reviewRating: null,
  }],
  total_count: 2,
  truncated: false,
};

export const searchContext: ServiceSearchContextSnapshot = {
  categories: ['レジャー'], regions: ['東京都'], tags: ['家族向け'], keyword: null,
  min_price: null, max_price: 3000, max_points: null, sort_by: 'price_asc', limit: 20,
};

export const serviceAgent: ServiceAgentResponse = {
  reply: '希望に合うサービスを検索しました。条件は会話で変更できます。',
  conversation_id: conversationA,
  table_update: serviceTable,
  search_context: searchContext,
  request_id: serviceRequestId,
};