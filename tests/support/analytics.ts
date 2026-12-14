import type { PGlite } from '@electric-sql/pglite'
import { createClientsHarness } from './clients.ts'
import { createAnalyticsHandler } from '../../supabase/functions/analytics/handler.ts'
import type { AiClient } from '../../supabase/functions/_shared/analysis/providers.ts'
type AiRequest = Parameters<AiClient>[0]

/**
 * The analytics Edge handler wired to embedded PostgreSQL (through the clients harness), with a simulated AI model, and
 * the same handler without a model. Nothing leaves the process.
 */
export function createAnalyticsHarness(db: PGlite, overrides: Record<string, string> = {}) {
  const base = createClientsHarness(db, overrides)
  const ai = { calls: [] as AiRequest[], answer: (_request: AiRequest): unknown => ({ insights: [] }) }
  const model: AiClient = async request => {
    ai.calls.push(request)
    return { output: ai.answer(request), provider: 'gemini', inputTokens: 900, outputTokens: 200, model: 'gemini-test' }
  }
  return { ...base, ai,
    analytics: createAnalyticsHandler(base.runtime, { ai: model, model: 'gemini-test' }),
    unconfigured: createAnalyticsHandler(base.runtime, { ai: null, model: null }) }
}
/** The facts an insights request handed to the model. */
export const factsOf = (request: AiRequest) => JSON.parse(request.user.split('FACTS:\n')[1]) as { id: string; metric: string; group: string | null; value: number | null }[]
