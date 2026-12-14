import { boundedJson } from '../_shared/request.ts'
import { rpc, rpcAs, RpcError, type Runtime } from '../_shared/runtime.ts'
import { ProviderError, type AiClient, type AiRequest, type AiResponse } from '../_shared/analysis/providers.ts'
import { answerText, buildAskRequest, matchQuestion, normalizeAsk, UnsupportedQuestion, type AnalyticsCatalog, type Interpretation } from '../_shared/analytics/assistant.ts'
import { buildInsightsRequest, insightFacts, validateInsights } from '../_shared/analytics/insights.ts'

const uuid = /^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$/i
const subjectOf = (token: string) => { try { return JSON.parse(atob(token.split('.')[1].replace(/-/g, '+').replace(/_/g, '/'))).sub as string } catch { return null } }
const positive = (value: string | undefined, fallback: number) => { const number = Number(value); return Number.isInteger(number) && number > 0 ? number : fallback }
const presetNames = ['today', 'yesterday', 'last_7_days', 'last_30_days', 'last_90_days', 'this_month', 'previous_month', 'this_quarter', 'previous_quarter', 'this_year', 'previous_year', 'custom']
const compareNames = ['previous_period', 'previous_month', 'previous_quarter', 'previous_year', 'none']
export interface AnalyticsDeps { ai: AiClient | null; model: string | null }

/** Only the documented period fields reach the database, which validates them again. */
function periodSpec(value: unknown): Record<string, string> | null {
  if (value === undefined || value === null) return { preset: 'last_30_days', compare: 'previous_period' }
  if (typeof value !== 'object' || Array.isArray(value)) return null
  const spec = value as Record<string, unknown>, output: Record<string, string> = {}
  if (spec.preset !== undefined) { if (!presetNames.includes(spec.preset as string)) return null; output.preset = spec.preset as string }
  if (spec.compare !== undefined) { if (!compareNames.includes(spec.compare as string)) return null; output.compare = spec.compare as string }
  for (const key of ['from', 'to']) if (spec[key] !== undefined) { if (typeof spec[key] !== 'string' || !/^\d{4}-\d{2}-\d{2}$/.test(spec[key] as string)) return null; output[key] = spec[key] as string }
  return output
}

/**
 * The Analytics Center's AI actions (M14), for every workspace member. The database calculates every figure, with the
 * member's own token, so their role and workspace are checked exactly as for the dashboards; this function only adds what
 * needs the AI provider:
 * - insights: the model interprets the "insights" section's calculated figures; answers that cite no figure, use a number
 *   that isn't in one, or claim a cause are dropped before anyone sees them;
 * - ask: a question is mapped to one registered metric, period and dimension (by the model when configured, otherwise by
 *   keywords), the database calculates it, and the answer is written from that result. No SQL is generated.
 * Nothing here changes records, sends messages or runs workflows.
 */
export function createAnalyticsHandler(runtime: Runtime, deps: AnalyticsDeps) {
  return async (request: Request): Promise<Response> => {
    const origin = request.headers.get('Origin') ?? ''
    const allowed = (runtime.env('DISCOVERY_ALLOWED_ORIGINS') || runtime.env('PORTAL_ALLOWED_ORIGINS') || runtime.env('INQUIRY_ALLOWED_ORIGINS') || '').split(',').map(x => x.trim()).filter(Boolean)
    const headers: Record<string, string> = { 'Content-Type': 'application/json', 'Cache-Control': 'no-store', Vary: 'Origin' }
    const respond = (status: number, body: Record<string, unknown>) => new Response(JSON.stringify(body), { status, headers })
    if (!origin || !allowed.includes(origin)) return respond(403, { error: 'This website cannot use analytics.' })
    headers['Access-Control-Allow-Origin'] = origin
    headers['Access-Control-Allow-Methods'] = 'POST, OPTIONS'
    headers['Access-Control-Allow-Headers'] = 'authorization, x-client-info, apikey, content-type'
    if (request.method === 'OPTIONS') return new Response(null, { status: 204, headers })
    if (request.method !== 'POST') return respond(405, { error: 'Use POST.' })
    if (!runtime.env('SUPABASE_URL') || !runtime.env('SUPABASE_SERVICE_ROLE_KEY') || !(runtime.env('SUPABASE_ANON_KEY') || runtime.env('SUPABASE_PUBLISHABLE_KEY')))
      return respond(503, { error: 'Analytics aren’t available right now.' })
    const token = request.headers.get('Authorization')?.match(/^Bearer ([A-Za-z0-9._-]{20,4096})$/)?.[1]
    if (!token) return respond(401, { error: 'Sign in to use analytics.' })
    let body: Record<string, unknown>
    try { body = await boundedJson(request, 8192) } catch { return respond(400, { error: 'Send a request of less than 8 KB.' }) }
    if (typeof body.workspaceId !== 'string' || !uuid.test(body.workspaceId)) return respond(400, { error: 'Reload the page and try again.' })
    const workspaceId = body.workspaceId.toLowerCase(), action = String(body.action ?? ''), actor = subjectOf(token)
    const asUser = async <T>(name: string, args: Record<string, unknown>): Promise<T | Response> => {
      try { return await rpcAs<T>(runtime, token, name, args) } catch (error) {
        if (error instanceof RpcError && error.code === '401') return respond(401, { error: 'Your session has expired. Sign in again.' })
        if (error instanceof RpcError && error.code === '42501') return respond(403, { error: error.detail || 'You don’t have access to this workspace.' })
        if (error instanceof RpcError && error.code === '22023') return respond(422, { error: error.detail })
        return respond(503, { error: 'We couldn’t reach LeadFlow. Try again in a minute.' })
      }
    }
    // Membership check and the registry, read as the member.
    const catalog = await asUser<AnalyticsCatalog & { timezone: string; today: string }>('analytics_catalog', { target_workspace: workspaceId })
    if (catalog instanceof Response) return catalog
    const monthlyLimit = positive(runtime.env('ANALYTICS_AI_MONTHLY_LIMIT') || runtime.env('PROJECT_AI_MONTHLY_LIMIT'), 200)

    if (action === 'config') return respond(200, { ai: !!deps.ai, model: deps.ai ? deps.model : null, monthlyLimit })

    // Rate limit and monthly quota, both checked before the provider is called. Returns a response when refused.
    const reserve = async (): Promise<Response | null> => {
      if (!actor) return respond(401, { error: 'Sign in again.' })
      if (!await rpc<boolean>(runtime, 'inquiry_rate_limit', { bucket_key: `analytics-ai-${workspaceId}` }).catch(() => false)) return respond(429, { error: 'Too many requests this minute. Try again shortly.', code: 'rate_limited' })
      try { await rpc(runtime, 'analytics_ai_reserve', { target_workspace: workspaceId, actor, monthly_limit: monthlyLimit }); return null } catch (error) {
        if (error instanceof RpcError && error.code === 'P0429') return respond(429, { error: error.detail, code: 'limit' })
        if (error instanceof RpcError && error.code === '42501') return respond(403, { error: error.detail })
        return respond(503, { error: 'We couldn’t reach LeadFlow. Try again in a minute.' })
      }
    }
    const record = (usage: Record<string, unknown>[]) => rpc(runtime, 'record_outreach_usage', { target_workspace: workspaceId, actor, usage }).catch(() => {})
    const tokens = (answer: AiResponse, status: 'ok' | 'failed', detail = '') => [
      { provider: 'gemini', operation: 'analytics_ai', quantity: answer.inputTokens, unit: 'input_tokens', status, detail },
      { provider: 'gemini', operation: 'analytics_ai', quantity: answer.outputTokens, unit: 'output_tokens', status, detail }]
    // One retry for timeouts and outages. Returns the answer or the failure.
    const callAi = async (aiRequest: AiRequest): Promise<AiResponse | ProviderError> => {
      const started = Date.now()
      for (let attempt = 1; ; attempt++) {
        try { return await deps.ai!(aiRequest) } catch (error) {
          const failure = error instanceof ProviderError ? error : new ProviderError('failed', 'The AI service failed.')
          await record([{ provider: 'gemini', operation: 'analytics_ai', quantity: 0, unit: 'failures', status: 'failed', detail: failure.kind }])
          if (attempt === 1 && ['timeout', 'unavailable'].includes(failure.kind) && Date.now() - started < 30_000) continue
          return failure
        }
      }
    }

    if (action === 'insights') {
      const spec = periodSpec(body.period)
      if (!spec) return respond(422, { error: 'Choose a reporting period.' })
      if (!deps.ai) return respond(503, { error: 'AI insights aren’t set up. Add a Gemini API key (GEMINI_API_KEY) to the Edge Function secrets. Every dashboard figure still works without it.', code: 'not_configured' })
      const dashboard = await asUser<{ period: { from: string; to: string; days: number; compare: { from: string; to: string } | null }; items: Parameters<typeof insightFacts>[0] }>(
        'analytics_dashboard', { target_workspace: workspaceId, section: 'insights', period_spec: spec })
      if (dashboard instanceof Response) return dashboard
      const facts = insightFacts(dashboard.items)
      const base = { period: dashboard.period, timezone: catalog.timezone, generatedAt: new Date().toISOString(), factCount: facts.length }
      // With almost nothing recorded there is nothing to interpret: say so instead of asking the model.
      if (facts.filter(fact => (fact.value ?? 0) !== 0 || (fact.compareValue ?? 0) !== 0).length < 2)
        return respond(200, { ...base, insights: [], rejected: 0, note: 'There isn’t enough recorded activity in this period for insights.' })
      const refused = await reserve()
      if (refused) return refused
      const answer = await callAi(buildInsightsRequest(facts, dashboard.period))
      if (answer instanceof ProviderError) return respond(answer.kind === 'rate_limited' ? 429 : 502, { error: `${answer.message} Try again later.`, code: answer.kind })
      const { insights, rejected } = validateInsights(answer.output, facts, [dashboard.period.days])
      await record(tokens(answer, insights.length ? 'ok' : 'failed', rejected ? `rejected ${rejected}` : ''))
      console.log(`analytics insights ${workspaceId} kept ${insights.length} rejected ${rejected}`)
      return respond(200, { ...base, insights, rejected, model: answer.model,
        note: 'AI interpretation of the figures listed with each insight. It can be wrong: check the figures before acting. Nothing was changed or sent.' })
    }

    if (action === 'ask') {
      const question = typeof body.question === 'string' ? body.question.trim().replace(/\s+/g, ' ') : ''
      if (question.length < 3 || question.length > 300) return respond(422, { error: 'Ask a question of 3 to 300 characters.' })
      let interpretation: Interpretation | null = null, method: 'ai' | 'keywords' = 'keywords', unsupported: string | null = null
      // The model only picks the metric; when the quota or rate limit is reached (or LeadFlow can't be reached to check
      // them) the keyword matcher answers instead.
      const refused = deps.ai ? await reserve() : null
      if (refused && ![429, 503].includes(refused.status)) return refused
      if (deps.ai && !refused) {
        const answer = await callAi(buildAskRequest(catalog, question))
        if (!(answer instanceof ProviderError)) {
          try { interpretation = normalizeAsk(answer.output, catalog); method = 'ai' } catch (error) {
            if (error instanceof UnsupportedQuestion) unsupported = error.message
          }
          await record(tokens(answer, 'ok'))
        }
      }
      // Without a model (or when it failed), keywords; a model's "unsupported" is final.
      if (!interpretation && unsupported === null) interpretation = matchQuestion(question, catalog)
      if (!interpretation) return respond(200, { supported: false, question, method,
        answer: unsupported ?? 'LeadFlow couldn’t match this question to a metric it records. Try naming a metric, such as “leads created last month” or “open pipeline value”.' })
      const result = await asUser<Parameters<typeof answerText>[0]>('analytics_query', { target_workspace: workspaceId,
        query: { metric: interpretation.metric, period: { preset: interpretation.preset, compare: 'previous_period' }, groupBy: interpretation.groupBy, limit: 10, sort: 'value_desc' } })
      if (result instanceof Response) return result
      const metric = catalog.metrics.find(item => item.id === interpretation!.metric)!
      const dimension = interpretation.groupBy ? catalog.sources[metric.source]?.dimensions[interpretation.groupBy]?.label ?? null : null
      return respond(200, { supported: true, question, method, interpretation, answer: answerText(result, dimension), result,
        note: method === 'ai' ? 'The AI only chose the metric and period; LeadFlow calculated the answer.' : 'Matched by keywords; LeadFlow calculated the answer.' })
    }
    return respond(400, { error: 'Unknown action.' })
  }
}
