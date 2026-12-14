import { supabase } from './supabase'
import { failure, RequestError } from './backend'
import { toCsv } from './csv'
import { money } from './sales'

// M14: reporting, analytics and business intelligence. Every figure is calculated by the database's metric registry
// (analytics_metrics) from the workspace's own records; the browser only chooses what to show and formats it. The
// registry's definitions, formulas and limitations come back with each figure so the screens can explain them.

export type Role = 'owner' | 'admin' | 'member'
export type Unit = 'count' | 'percent' | 'money' | 'days' | 'hours' | 'minutes' | 'seconds' | 'number'
export interface Metric {
  id: string; label: string; source: string; date: string | null; unit: Unit; agg: string; better?: 'up' | 'down'; description: string; formula: string
  limitations: string[]; perCurrency?: boolean; estimated?: boolean; available: boolean; reason?: string; restricted?: 'financial'; access: 'ok' | 'restricted'
  dateLabel: string | null; sourceLabel: string
}
export interface Dimension { label: string; restricted?: 'performance'; order?: string }
export type RecordSpec = [key: string, label: string, type?: string, financial?: string]
export interface Source { label: string; description: string; dates: Record<string, string>; dimensions: Record<string, Dimension>; records: RecordSpec[] }
export const presets = ['today', 'yesterday', 'last_7_days', 'last_30_days', 'last_90_days', 'this_month', 'previous_month', 'this_quarter', 'previous_quarter', 'this_year', 'previous_year', 'custom'] as const
export type Preset = typeof presets[number]
export const compares = ['previous_period', 'previous_month', 'previous_quarter', 'previous_year', 'none'] as const
export type CompareMode = typeof compares[number]
export interface Catalog { role: Role; timezone: string; today: string; sources: Record<string, Source>; metrics: Metric[]; presets: Preset[]; compares: CompareMode[] }
export interface PeriodSpec { preset: Preset; from?: string; to?: string; compare: CompareMode }
export interface Period { preset: Preset; from: string; to: string; days: number; today: string; compare: { mode: CompareMode; from: string; to: string } | null }

export interface ValueResult { value: number | null; numerator: number | null; denominator: number | null; count: number }
export interface CurrencyValue { currency: string; value: number | null; count: number }
export interface GroupValue { key: string; currency: string | null; value: number | null; numerator: number | null; denominator: number | null; count: number; compareValue?: number | null }
export interface Point { bucket: string; currency: string | null; value: number | null; numerator: number | null; denominator: number | null; count: number }
export type Interval = 'day' | 'week' | 'month'
export type Result = ValueResult | { byCurrency: CurrencyValue[] } | { groups: GroupValue[]; groupBy: string } | { series: Point[]; interval: Interval }
  | { restricted: true; reason: string } | { available: false; reason: string }
export interface Change { change: number; changePct: number | null }
export interface RunOutput { metric: Metric; result: Result; scope: 'current' | 'period'; compare?: Result; change?: Change | null; changeByCurrency?: ({ currency: string } & Partial<Change>)[] }
export interface Envelope { period: Period; timezone: string; generatedAt: string; freshness: 'live' }
export type QueryOutput = RunOutput & Envelope
export interface Dashboard extends Envelope { section: string; role: Role; items: Record<string, RunOutput> }

export const isRestricted = (result: Result): result is { restricted: true; reason: string } => 'restricted' in result
export const isUnavailable = (result: Result): result is { available: false; reason: string } => 'available' in result
export const isGroups = (result: Result): result is { groups: GroupValue[]; groupBy: string } => 'groups' in result
export const isSeries = (result: Result): result is { series: Point[]; interval: Interval } => 'series' in result
export const isByCurrency = (result: Result): result is { byCurrency: CurrencyValue[] } => 'byCurrency' in result
export const isValue = (result: Result): result is ValueResult => 'value' in result && !('groups' in result)

export type Filters = Record<string, string[]>
export interface RecordLink { type: 'lead' | 'deal' | 'client' | 'project' | 'automation' | null; id: string | null; extra: string | null }
export interface RecordRow { id: string; label: string; link: RecordLink; values: Record<string, string | number | boolean | null> }
export interface RecordColumn { key: string; label: string; type: 'text' | 'date' | 'money' | 'number' }
export interface RecordsQuery { metric: string; period: PeriodSpec; filters?: Filters; groupBy?: string | null; groupKey?: string | null; interval?: Interval | null; bucket?: string | null; page?: number; pageSize?: number }
export interface RecordsPage { total: number; rows: RecordRow[]; columns: RecordColumn[]; page: number; pageSize: number; metric: Metric; period: Period; scope: 'current' | 'period'; generatedAt: string }

export type HealthState = 'healthy' | 'watch' | 'attention'
export interface HealthDetail { overdueMilestones: number; unresolvedFeedback: number; longPendingApprovals: number; overdueClientActions: number; projectsOnHold: number; inactive: boolean }
export interface ClientHealth {
  generatedAt: string; label: string; note: string; rules: { key: keyof HealthDetail; label: string; rule: string }[]; states: Record<HealthState, string>
  summary: Record<HealthState, number>; clients: { id: string; name: string; status: string; signals: number; state: HealthState; detail: HealthDetail }[]
}
export interface QualityIndicator { id: string; label: string; detail: string; count: number; total: number; affects: string[] }

export type Visualization = 'kpi' | 'bar' | 'line' | 'donut' | 'table' | 'funnel'
export type Sort = 'value_desc' | 'value_asc' | 'label' | 'natural'
export interface ReportDefinition { source: string; metrics: string[]; groupBy: string | null; interval: 'auto' | Interval | null; filters: Filters; period: PeriodSpec; sort: Sort; limit: number; visualization: Visualization }
export type Frequency = 'daily' | 'weekly' | 'monthly'
export interface Schedule {
  id: string; frequency: Frequency; weekday: number | null; monthDay: number | null; hour: number; recipients: string[]; status: 'active' | 'paused'; nextRunAt: string | null
  lastRunAt: string | null; lastPeriod: string | null; lastSent: number | null; lastError: string | null; createdBy: string; createdByName: string; mine: boolean
}
export interface Report {
  id: string; name: string; description: string; visibility: 'private' | 'workspace'; definition: ReportDefinition; version: number; ownerId: string | null; ownerName: string
  mine: boolean; canEdit: boolean; createdAt: string; updatedAt: string; schedules: Schedule[]
}
export interface ReportRun extends Envelope { report: Report; results: RunOutput[] }
export interface TimeSavings { canEdit: boolean; workflows: { workflowId: string; name: string; status: string; minutesPerRun: number | null; note: string; updatedAt: string | null; updatedByName: string | null }[] }

// ---------- Database functions ----------
const call = async <T>(name: string, args: Record<string, unknown>): Promise<T> => {
  const { data, error } = await supabase!.rpc(name, args)
  if (error) throw failure(error)
  return data as T
}
export const loadCatalog = (workspace: string) => call<Catalog>('analytics_catalog', { target_workspace: workspace })
export const loadDashboard = (workspace: string, section: string, period: PeriodSpec) => call<Dashboard>('analytics_dashboard', { target_workspace: workspace, section, period_spec: period })
export const runQuery = (workspace: string, query: { metric: string; period: PeriodSpec; groupBy?: string | null; interval?: string | null; filters?: Filters; sort?: Sort; limit?: number }) =>
  call<QueryOutput>('analytics_query', { target_workspace: workspace, query })
export const loadRecords = (workspace: string, query: RecordsQuery) => call<RecordsPage>('analytics_records', { target_workspace: workspace, query })
export const dimensionValues = (workspace: string, source: string, dimension: string) => call<string[]>('analytics_dimension_values', { target_workspace: workspace, source_key: source, dimension })
export const loadClientHealth = (workspace: string) => call<ClientHealth>('analytics_client_health', { target_workspace: workspace })
export const loadDataQuality = (workspace: string) => call<{ indicators: QualityIndicator[] }>('analytics_data_quality', { target_workspace: workspace })
export const listReports = (workspace: string) => call<{ role: Role; reports: Report[] }>('analytics_reports_for', { target_workspace: workspace })
export const saveReport = (workspace: string, report: { name: string; description: string; visibility: 'private' | 'workspace'; definition: ReportDefinition }, id: string | null, expectedVersion: number | null) =>
  call<Report>('analytics_save_report', { target_workspace: workspace, report_id: id, report, expected_version: expectedVersion, request_id: crypto.randomUUID() })
export const deleteReport = (workspace: string, id: string) => call<null>('analytics_delete_report', { target_workspace: workspace, report_id: id })
export const duplicateReport = (workspace: string, id: string) => call<Report>('analytics_duplicate_report', { target_workspace: workspace, report_id: id, request_id: crypto.randomUUID() })
export const runReport = (workspace: string, id: string, period: PeriodSpec | null) => call<ReportRun>('analytics_run_report', { target_workspace: workspace, report_id: id, period_spec: period })
export const saveSchedule = (workspace: string, report: string, schedule: { frequency: Frequency; weekday: number | null; monthDay: number | null; hour: number; recipients: string[]; status: 'active' | 'paused' }) =>
  call<Report>('analytics_save_schedule', { target_workspace: workspace, report_id: report, schedule })
export const setScheduleStatus = (workspace: string, schedule: string, status: 'active' | 'paused') => call<Report>('analytics_set_schedule_status', { target_workspace: workspace, schedule_id: schedule, new_status: status })
export const deleteSchedule = (workspace: string, schedule: string) => call<null>('analytics_delete_schedule', { target_workspace: workspace, schedule_id: schedule })
export const loadTimeSavings = (workspace: string) => call<TimeSavings>('analytics_time_savings_for', { target_workspace: workspace })
export const saveTimeSaving = (workspace: string, workflow: string, minutes: number | null, note: string) =>
  call<TimeSavings>('analytics_save_time_saving', { target_workspace: workspace, workflow_id: workflow, minutes, note })

// ---------- Edge Function (AI interpretation; every number still comes from the database) ----------
export class AnalyticsError extends Error { status: number; code: string; constructor(message: string, status: number, code = '') { super(message); this.status = status; this.code = code } }
export interface AiConfig { ai: boolean; model: string | null; monthlyLimit: number }
export interface Fact {
  id: string; key: string; metric: string; label: string; unit: string; value: number | null; compareValue: number | null; change: number | null; changePct: number | null
  currency: string | null; group: string | null; numerator: number | null; denominator: number | null; estimated: boolean; scope: 'current' | 'period'
}
export interface Insight { title: string; explanation: string; comparison: string; evidence: 'strong' | 'moderate' | 'limited'; nextAction: string; factIds: string[]; facts: Fact[] }
export interface InsightsResponse { period: Period; timezone: string; generatedAt: string; factCount: number; insights: Insight[]; rejected: number; model?: string; note: string }
export type AskResponse = { supported: false; question: string; method: 'ai' | 'keywords'; answer: string }
  | { supported: true; question: string; method: 'ai' | 'keywords'; interpretation: { metric: string; preset: Preset; groupBy: string | null }; answer: string; result: QueryOutput; note: string }

const functionUrl = () => { const url = import.meta.env.VITE_SUPABASE_URL; return url ? `${new URL(url).origin}/functions/v1/analytics` : '' }
async function invoke<T>(workspaceId: string, body: Record<string, unknown>, timeoutMs = 30000): Promise<T> {
  const { data } = await supabase!.auth.getSession()
  const token = data.session?.access_token, url = functionUrl()
  if (!token || !url) throw new AnalyticsError('Your session has expired. Sign in again.', 401)
  let response: Response
  try {
    response = await fetch(url, { method: 'POST', headers: { 'Content-Type': 'application/json', Authorization: `Bearer ${token}`, apikey: import.meta.env.VITE_SUPABASE_PUBLISHABLE_KEY ?? '' },
      body: JSON.stringify({ workspaceId, ...body }), signal: AbortSignal.timeout(timeoutMs) })
  } catch (cause) {
    throw new AnalyticsError((cause as Error).name === 'TimeoutError' ? 'This is taking longer than expected. Try again.' : 'We couldn’t reach LeadFlow. Check your connection and try again.', 0)
  }
  const result = await response.json().catch(() => ({})) as Record<string, unknown>
  if (!response.ok) throw new AnalyticsError(typeof result.error === 'string' ? result.error : 'This isn’t available right now.', response.status, typeof result.code === 'string' ? result.code : '')
  return result as T
}
export const analyticsConfig = (workspace: string) => invoke<AiConfig>(workspace, { action: 'config' }, 15000)
export const loadInsights = (workspace: string, period: PeriodSpec) => invoke<InsightsResponse>(workspace, { action: 'insights', period }, 90000)
export const askQuestion = (workspace: string, question: string) => invoke<AskResponse>(workspace, { action: 'ask', question }, 60000)

export const errorText = (cause: unknown) => cause instanceof RequestError || cause instanceof AnalyticsError || cause instanceof Error ? cause.message : 'Something went wrong. Try again.'

// ---------- Labels and formatting ----------
/** A field's label in a data source, for headings and filters. */
export const dimensionLabel = (catalog: Catalog, source: string, key: string | null | undefined) => key ? catalog.sources[source]?.dimensions[key]?.label ?? key : ''
export const presetLabels: Record<Preset, string> = {
  today: 'Today', yesterday: 'Yesterday', last_7_days: 'Last 7 days', last_30_days: 'Last 30 days', last_90_days: 'Last 90 days', this_month: 'This month',
  previous_month: 'Last month', this_quarter: 'This quarter', previous_quarter: 'Last quarter', this_year: 'This year', previous_year: 'Last year', custom: 'Custom dates',
}
export const compareLabels: Record<CompareMode, string> = {
  previous_period: 'Previous period', previous_month: 'Same period last month', previous_quarter: 'Same period last quarter', previous_year: 'Same period last year', none: 'No comparison',
}
export const visualizationLabels: Record<Visualization, string> = { kpi: 'KPI cards', bar: 'Bar chart', line: 'Line chart', donut: 'Share of total', table: 'Table', funnel: 'Stage funnel' }
export const sortLabels: Record<Sort, string> = { value_desc: 'Largest first', value_asc: 'Smallest first', label: 'Alphabetical', natural: 'Natural order (stages)' }
export const weekdays = ['Monday', 'Tuesday', 'Wednesday', 'Thursday', 'Friday', 'Saturday', 'Sunday']

/** A calendar date ("2026-12-14") in the reader's locale, without shifting it through a time zone. */
export const dayLabel = (date: string, withYear = true) => new Date(`${date}T12:00:00`).toLocaleDateString(undefined, { day: 'numeric', month: 'short', ...(withYear ? { year: 'numeric' } : {}) })
export const rangeLabel = (from: string, to: string) => from === to ? dayLabel(from) : `${dayLabel(from, from.slice(0, 4) !== to.slice(0, 4))} – ${dayLabel(to)}`
export function bucketLabel(bucket: string, interval: Interval) {
  const date = new Date(`${bucket}T12:00:00`)
  if (interval === 'month') return date.toLocaleDateString(undefined, { month: 'short', year: 'numeric' })
  return (interval === 'week' ? 'Week of ' : '') + date.toLocaleDateString(undefined, { day: 'numeric', month: 'short' })
}

const numberFormat = new Intl.NumberFormat(undefined, { maximumFractionDigits: 1 })
/** A figure in its unit: "66.7%", "15.5 days", "36 h", "47.5 s", "€2,000". Money needs its currency; amounts are never summed across currencies. */
export function formatValue(value: number | null | undefined, unit: Unit, currency?: string | null, compact = false): string {
  if (value === null || value === undefined || Number.isNaN(Number(value))) return '—'
  const n = Number(value)
  switch (unit) {
    case 'percent': return `${numberFormat.format(n)}%`
    case 'money': return currency ? money(n, currency, compact) : numberFormat.format(n)
    case 'days': return `${numberFormat.format(n)} ${n === 1 ? 'day' : 'days'}`
    case 'hours': return `${numberFormat.format(n)} h`
    case 'minutes': return n >= 120 ? `${numberFormat.format(n / 60)} h` : `${numberFormat.format(n)} min`
    case 'seconds': return n >= 120 ? `${numberFormat.format(n / 60)} min` : `${numberFormat.format(n)} s`
    default: return compact && Math.abs(n) >= 10000 ? new Intl.NumberFormat(undefined, { notation: 'compact', maximumFractionDigits: 1 }).format(n) : numberFormat.format(n)
  }
}
/** "+3", "−12.5%": the change, in the metric's unit (percentage points for rates). */
export function formatChange(change: Change, unit: Unit, currency?: string | null): string {
  const sign = change.change > 0 ? '+' : change.change < 0 ? '−' : '±'
  const magnitude = Math.abs(change.change)
  if (unit === 'percent') return `${sign}${numberFormat.format(magnitude)} pts`
  const amount = unit === 'money' ? formatValue(magnitude, unit, currency) : formatValue(magnitude, unit)
  return `${sign}${amount}${change.changePct !== null && change.changePct !== undefined ? ` (${sign}${numberFormat.format(Math.abs(change.changePct))}%)` : ''}`
}
/** Whether a change is an improvement, by the metric's registered direction; neutral without one. */
export const changeTone = (change: Change | null | undefined, better?: 'up' | 'down'): 'good' | 'bad' | 'neutral' =>
  !change || !better || change.change === 0 ? 'neutral' : (change.change > 0) === (better === 'up') ? 'good' : 'bad'

/** The headline of a result: one value, or one per currency. */
export function headline(output: RunOutput, compact = false): string {
  const { result, metric } = output
  if (isRestricted(result) || isUnavailable(result)) return '—'
  if (isByCurrency(result)) return result.byCurrency.length ? result.byCurrency.map(item => formatValue(item.value, metric.unit, item.currency, compact)).join(' · ') : formatValue(0, metric.unit, null)
  if (isValue(result)) return formatValue(result.value, metric.unit, null, compact)
  return '—'
}
/** "2 of 3" under a rate, so a percentage is never shown without its base. */
export const ratioNote = (result: Result) => isValue(result) && result.numerator !== null && result.denominator !== null ? `${numberFormat.format(result.numerator)} of ${numberFormat.format(result.denominator)}` : ''

/** Rows of a result for a table view or a CSV file. */
export function resultRows(output: RunOutput, dimensionLabel: string): string[][] {
  const { result, metric } = output, isMoney = metric.unit === 'money'
  const valueHeader = `${metric.label}${metric.estimated ? ' (estimated)' : ''}`
  if (isRestricted(result) || isUnavailable(result)) return [[metric.label], [result.reason]]
  if (isGroups(result)) return [[dimensionLabel, ...(isMoney ? ['Currency'] : []), valueHeader, ...(metric.agg === 'ratio' ? ['Numerator', 'Denominator'] : []), 'Records', ...(result.groups.some(g => g.compareValue !== undefined) ? ['Comparison period'] : [])],
    ...result.groups.map(g => [g.key, ...(isMoney ? [g.currency ?? ''] : []), plain(g.value), ...(metric.agg === 'ratio' ? [plain(g.numerator), plain(g.denominator)] : []), String(g.count), ...(g.compareValue !== undefined ? [plain(g.compareValue)] : [])])]
  if (isSeries(result)) return [['Period starting', ...(isMoney ? ['Currency'] : []), valueHeader, 'Records'], ...result.series.map(p => [p.bucket, ...(isMoney ? [p.currency ?? ''] : []), plain(p.value), String(p.count)])]
  if (isByCurrency(result)) return [['Currency', valueHeader, 'Records'], ...result.byCurrency.map(c => [c.currency, plain(c.value), String(c.count)])]
  return [[valueHeader, ...(metric.agg === 'ratio' ? ['Numerator', 'Denominator'] : []), 'Records'], [plain(result.value), ...(metric.agg === 'ratio' ? [plain(result.numerator), plain(result.denominator)] : []), String(result.count)]]
}
const plain = (value: number | null | undefined) => value === null || value === undefined ? '' : String(value)

/** A CSV file of report results: a header block with the period, time zone and definitions, then each metric's rows. */
export function reportCsv(name: string, period: Period, timezone: string, generatedAt: string, outputs: RunOutput[], dimensionLabel: string): string {
  const rows: string[][] = [[name], ['Period', `${period.from} to ${period.to}`], ['Time zone', timezone], ['Generated', generatedAt]]
  if (period.compare) rows.push(['Compared with', `${period.compare.from} to ${period.compare.to}`])
  for (const output of outputs) {
    rows.push([], [output.metric.label], ['Definition', output.metric.formula], ...(output.scope === 'current' ? [['Scope', 'Current state, not limited to the period']] : []),
      ...output.metric.limitations.map(item => ['Limitation', item]), ...resultRows(output, dimensionLabel))
  }
  return toCsv(rows)
}
export function recordsCsv(page: RecordsPage): string {
  return toCsv([['Record', ...page.columns.map(c => c.label)], ...page.rows.map(row => [row.label, ...page.columns.map(c => { const v = row.values[c.key]; return v === null || v === undefined ? '' : String(v) })])])
}
export const fileName = (name: string, period: Period) => `${name.toLowerCase().replace(/[^a-z0-9]+/g, '-').replace(/^-|-$/g, '') || 'report'}-${period.from}-to-${period.to}.csv`
