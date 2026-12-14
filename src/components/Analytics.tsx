import { useEffect, useState } from 'react'
import type { WorkspaceSummary } from '../lib/backend'
import { Icon, type IconName } from './Icon'
import { Modal } from './Modal'
import { BarList } from './AnalyticsCharts'
import { CompareTable, Empty, GroupChart, Kpi, MetricInfo, PeriodControls, PeriodText, RecordsModal, TrendChart, type Ctx, type Drill } from './AnalyticsViews'
import { ReportsTab } from './AnalyticsReports'
import {
  analyticsConfig, askQuestion, errorText, formatValue, isGroups, isValue, loadCatalog, loadClientHealth, loadDashboard, loadDataQuality, loadInsights, loadTimeSavings, rangeLabel,
  saveTimeSaving, presetLabels,
  type AskResponse, type Catalog, type ClientHealth, type Dashboard, type HealthState, type InsightsResponse, type Metric, type Period, type PeriodSpec, type QualityIndicator,
  type RecordLink, type TimeSavings, type Unit,
} from '../lib/analytics'
import './Analytics.css'

// M14: the Analytics Center. Each section asks the database for its figures in one call (analytics_dashboard) for
// the selected period; the layouts below only choose which registered figures to show and how.

type Tab = 'overview' | 'leads' | 'sales' | 'outreach' | 'clients' | 'delivery' | 'finance' | 'automation' | 'reports' | 'quality'
const tabs: [Tab, string, IconName][] = [['overview', 'Overview', 'grid'], ['leads', 'Leads', 'users'], ['sales', 'Sales', 'deal'], ['outreach', 'Outreach', 'mail'],
  ['clients', 'Clients', 'building'], ['delivery', 'Delivery', 'project'], ['finance', 'Financials', 'chart'], ['automation', 'Automation', 'flow'], ['reports', 'Reports', 'list'],
  ['quality', 'Data quality', 'check']]
/** Database section per tab (analytics_sections). */
const sections: Partial<Record<Tab, string>> = { overview: 'overview', leads: 'leads', sales: 'sales', outreach: 'outreach', clients: 'clients', delivery: 'delivery', finance: 'finance', automation: 'automation' }

type Block =
  | { kind: 'kpis'; title: string; keys: string[]; note?: string }
  | { kind: 'trend'; title: string; keys: string[]; note?: string }
  | { kind: 'bars'; key: string; title?: string; note?: string }
  | { kind: 'compare'; title: string; columns: [string, string][]; note?: string }
  | { kind: 'grid'; blocks: Block[] }
  | { kind: 'note'; text: string }
  | { kind: 'health' } | { kind: 'time' } | { kind: 'insights' }

const wonNote = 'Won value is the amount agreed on won deals. It isn’t cash received: LeadFlow doesn’t record invoices or payments.'
const layouts: Record<string, Block[]> = {
  overview: [
    { kind: 'insights' },
    { kind: 'kpis', title: 'Leads', keys: ['leads_created', 'leads_discovered', 'leads_qualified', 'leads_followup', 'leads_conversion', 'leads_closed_conversion'] },
    { kind: 'grid', blocks: [{ kind: 'trend', title: 'Leads created', keys: ['leads_trend'] }, { kind: 'bars', key: 'leads_by_source', title: 'Leads by source' }] },
    { kind: 'kpis', title: 'Sales', keys: ['open_deals', 'pipeline', 'weighted', 'won_value', 'lost_value', 'win_rate', 'avg_won', 'cycle'], note: wonNote },
    { kind: 'kpis', title: 'Clients', keys: ['clients_total', 'clients_active', 'clients_new', 'clients_paused', 'clients_completed', 'onboarding_rate'] },
    { kind: 'kpis', title: 'Delivery', keys: ['projects_active', 'projects_completed', 'projects_overdue', 'projects_at_risk', 'deliverables_completed', 'tasks_overdue', 'milestones_on_time'] },
    { kind: 'kpis', title: 'Automation', keys: ['workflows_active', 'runs', 'runs_succeeded', 'runs_failed', 'success_rate'] },
    { kind: 'grid', blocks: [{ kind: 'bars', key: 'top_workflows', title: 'Most active automations' }] },
  ],
  leads: [
    { kind: 'kpis', title: 'Lead volume', keys: ['created', 'discovered', 'imported', 'direct', 'duplicates'] },
    { kind: 'grid', blocks: [{ kind: 'trend', title: 'Leads created', keys: ['trend'] }, { kind: 'trend', title: 'Qualification rate', keys: ['qualification_trend'] }] },
    { kind: 'kpis', title: 'Qualification and progress', keys: ['qualified', 'disqualified', 'qualification_rate', 'with_website', 'with_opportunity', 'with_contacts', 'awaiting_analysis', 'with_deal', 'closed_conversion', 'to_deal', 'to_client'] },
    { kind: 'compare', title: 'Lead source performance', columns: [['source_leads', 'Leads'], ['source_qualified', 'Qualified'], ['source_deals', 'Deals created'], ['source_won', 'Deals won'], ['source_won_value', 'Won value']],
      note: 'Leads are counted by when they were created, deals by when they were created or won. Deals are credited to their lead’s source. ' + wonNote },
    { kind: 'grid', blocks: [{ kind: 'bars', key: 'by_status', title: 'Leads by status' }, { kind: 'bars', key: 'by_origin', title: 'How leads were added' },
      { kind: 'bars', key: 'by_industry', title: 'Leads by industry' }, { kind: 'bars', key: 'by_country', title: 'Leads by country' }] },
    { kind: 'kpis', title: 'Business opportunities', keys: ['opp_identified', 'opp_accepted', 'opp_dismissed', 'opp_unreviewed', 'opp_acceptance', 'opp_with_deal', 'opp_with_won'] },
    { kind: 'grid', blocks: [{ kind: 'bars', key: 'opp_by_type', title: 'Opportunities by type' }, { kind: 'bars', key: 'opp_by_confidence', title: 'Opportunities by confidence' },
      { kind: 'bars', key: 'opp_by_review', title: 'Opportunities by review' }, { kind: 'bars', key: 'opp_by_industry', title: 'Opportunities by industry' },
      { kind: 'bars', key: 'opp_by_country', title: 'Opportunities by country' }] },
    { kind: 'compare', title: 'Service performance', columns: [['service_identified', 'Identified'], ['service_accepted', 'Accepted'], ['service_deals', 'Deals created'], ['service_won', 'Deals won'], ['service_won_value', 'Won value']] },
  ],
  sales: [
    { kind: 'kpis', title: 'Pipeline now', keys: ['open_deals', 'pipeline', 'weighted', 'closing_soon', 'overdue_close', 'stale'] },
    { kind: 'kpis', title: 'Results in the period', keys: ['created', 'won', 'lost', 'won_value', 'lost_value', 'win_rate', 'loss_rate', 'avg_won', 'cycle', 'proposal_win', 'lead_to_deal', 'qualified_to_deal', 'meetings'], note: wonNote },
    { kind: 'compare', title: 'Stages', columns: [['stage_count', 'Open deals'], ['stage_value', 'Open value'], ['stage_entries', 'Entries in period'], ['stage_days', 'Average days in stage'], ['stage_win', 'Won after reaching it']],
      note: 'Open deals and open value are the current pipeline; entries, days in stage and win rates use stage history in the period.' },
    { kind: 'grid', blocks: [{ kind: 'trend', title: 'Won value', keys: ['won_trend'] }, { kind: 'trend', title: 'Deals created and lost', keys: ['created_trend', 'lost_trend'] }] },
    { kind: 'grid', blocks: [{ kind: 'bars', key: 'lost_reasons', title: 'Why deals were lost' }, { kind: 'bars', key: 'lost_reason_value', title: 'Lost value by reason' },
      { kind: 'bars', key: 'lost_by_service', title: 'Lost deals by service' }, { kind: 'bars', key: 'lost_by_source', title: 'Lost deals by lead source' }] },
    { kind: 'compare', title: 'Team', columns: [['owner_created', 'Created'], ['owner_won', 'Won'], ['owner_lost', 'Lost'], ['owner_win_rate', 'Win rate'], ['owner_avg', 'Average won value'],
      ['owner_cycle', 'Average days to win'], ['owner_pipeline', 'Open pipeline']],
      note: 'By deal owner. Visible to workspace owners and admins. These describe recorded deals, not effort or quality of work.' },
  ],
  outreach: [
    { kind: 'note', text: 'LeadFlow writes outreach drafts; it doesn’t send them. “Marked sent” counts drafts your team marked as sent; copying a draft doesn’t count as sending. Response rate is replies ÷ drafts marked sent, never ÷ drafts.' },
    { kind: 'kpis', title: 'Outreach', keys: ['drafts', 'ready', 'sent', 'replies', 'response_rate', 'meetings'] },
    { kind: 'kpis', title: 'Deals from outreach', keys: ['deals', 'deals_won', 'won_value'], note: wonNote },
    { kind: 'compare', title: 'Channels', columns: [['channel_drafts', 'Drafts'], ['channel_sent', 'Marked sent'], ['channel_replies', 'Replies'], ['channel_rate', 'Response rate']] },
    { kind: 'grid', blocks: [{ kind: 'trend', title: 'Drafts, sends and replies', keys: ['drafts_trend', 'sent_trend', 'replies_trend'] }, { kind: 'bars', key: 'by_service', title: 'Marked sent by service' },
      { kind: 'bars', key: 'by_source', title: 'Marked sent by lead source' }] },
    { kind: 'kpis', title: 'Not recorded by LeadFlow', keys: ['confirmed', 'delivered', 'copied', 'positive'] },
  ],
  clients: [
    { kind: 'kpis', title: 'Clients', keys: ['total', 'new', 'onboarding', 'active', 'paused', 'completed', 'archived'] },
    { kind: 'kpis', title: 'Onboarding and handover', keys: ['onboarding_rate', 'onboarded', 'won_to_client', 'to_onboard', 'to_project', 'project_duration', 'satisfaction'] },
    { kind: 'health' },
    { kind: 'grid', blocks: [{ kind: 'trend', title: 'New clients', keys: ['new_trend'] }, { kind: 'bars', key: 'by_service', title: 'Clients by service' },
      { kind: 'bars', key: 'by_industry', title: 'Clients by industry' }, { kind: 'bars', key: 'by_country', title: 'Clients by country' }] },
    { kind: 'kpis', title: 'Client collaboration', keys: ['shared', 'pending_reviews', 'overdue_reviews', 'turnaround', 'approvals', 'revisions', 'feedback', 'open_feedback', 'activations', 'portal_people'] },
  ],
  delivery: [
    { kind: 'kpis', title: 'Projects', keys: ['total', 'active', 'planning', 'on_hold', 'completed', 'at_risk', 'delayed', 'overdue', 'duration', 'delay', 'on_time', 'rescheduled'] },
    { kind: 'grid', blocks: [{ kind: 'bars', key: 'by_type', title: 'Projects by type' }, { kind: 'bars', key: 'by_health', title: 'Projects by health' },
      { kind: 'bars', key: 'by_client', title: 'Projects by client' }, { kind: 'bars', key: 'by_service', title: 'Projects by service' }] },
    { kind: 'kpis', title: 'Milestones', keys: ['milestones', 'milestones_completed', 'milestones_overdue', 'milestones_on_time', 'milestones_on_time_current', 'milestones_rescheduled'] },
    { kind: 'kpis', title: 'Deliverables and reviews', keys: ['deliverables', 'deliverables_completed', 'deliverables_overdue', 'deliverables_approved', 'revisions', 'pending_reviews', 'approval_time', 'revision_requests'] },
    { kind: 'kpis', title: 'Tasks', keys: ['tasks_open', 'tasks_overdue', 'tasks_blocked', 'tasks_completed', 'task_rate'] },
    { kind: 'grid', blocks: [{ kind: 'trend', title: 'Tasks and milestones completed', keys: ['tasks_trend', 'milestones_trend'] }] },
  ],
  finance: [
    { kind: 'note', text: wonNote + ' Project budgets come from each project’s agreed value and costs. Amounts in different currencies are never added together.' },
    { kind: 'kpis', title: 'Sales value', keys: ['won_value', 'pipeline', 'weighted', 'lost_value'] },
    { kind: 'kpis', title: 'Project budgets', keys: ['agreed', 'estimated_cost', 'actual_cost', 'estimated_profit', 'actual_profit', 'budget_used', 'over_budget'] },
    { kind: 'grid', blocks: [{ kind: 'trend', title: 'Won value', keys: ['won_trend'] }, { kind: 'bars', key: 'won_by_service', title: 'Won value by service' },
      { kind: 'bars', key: 'agreed_by_client', title: 'Agreed project value by client' }, { kind: 'bars', key: 'agreed_by_type', title: 'Agreed project value by type' }] },
    { kind: 'kpis', title: 'Not recorded by LeadFlow', keys: ['invoiced', 'collected', 'recurring', 'expenses'] },
  ],
  automation: [
    { kind: 'kpis', title: 'Workflows now', keys: ['active', 'paused', 'attention'] },
    { kind: 'kpis', title: 'Runs in the period', keys: ['runs', 'succeeded', 'failed', 'cancelled', 'waiting', 'success_rate', 'duration', 'retries'], note: 'Test runs are left out.' },
    { kind: 'kpis', title: 'Actions', keys: ['ai', 'emails', 'external', 'saved'] },
    { kind: 'grid', blocks: [{ kind: 'trend', title: 'Runs and failures', keys: ['runs_trend', 'failed_trend'] }, { kind: 'bars', key: 'by_workflow', title: 'Runs by workflow' },
      { kind: 'bars', key: 'failed_by_workflow', title: 'Failed runs by workflow' }, { kind: 'bars', key: 'failure_rate_by_workflow', title: 'Failure rate by workflow' },
      { kind: 'bars', key: 'failed_steps', title: 'Failed steps by action' }, { kind: 'bars', key: 'errors', title: 'Failures by error' },
      { kind: 'bars', key: 'retries_by_workflow', title: 'Retries by workflow' }, { kind: 'bars', key: 'duration_by_workflow', title: 'Average run time by workflow' },
      { kind: 'bars', key: 'saved_by_workflow', title: 'Estimated time saved by workflow' }] },
    { kind: 'time' },
  ],
}

/** Which tab shows a metric's figures, for links from the assistant. */
const tabFor = (metric: Metric): Tab => metric.id.startsWith('finance.') ? 'finance' : ({ leads: 'leads', opportunities: 'leads', contacts: 'leads', outreach: 'outreach', deals: 'sales', stage_visits: 'sales',
  meetings: 'sales', clients: 'clients', portal_people: 'clients', reviews: 'clients', feedback: 'clients', projects: 'delivery', milestones: 'delivery', deliverables: 'delivery', tasks: 'delivery',
  runs: 'automation', steps: 'automation', workflows: 'automation' } as Record<string, Tab>)[metric.source] ?? 'overview'

interface Props {
  workspace: WorkspaceSummary; members: { id: string; name: string; role: string }[]
  onOpenLead: (id: string, tab?: 'report' | 'contacts' | 'outreach') => void; onOpenDeal: (id: string) => void
  onOpenClient: (id: string, tab?: 'tasks' | 'portal') => void; onOpenProject: (id: string, tab?: 'milestones' | 'deliverables' | 'tasks' | 'portal', deliverable?: string | null) => void
  onOpenAutomations: () => void; onNotice: (message: string) => void; userId: string
}
export function AnalyticsCenter({ workspace, members, userId, onOpenLead, onOpenDeal, onOpenClient, onOpenProject, onOpenAutomations, onNotice }: Props) {
  const [catalog, setCatalog] = useState<Catalog | null>(null), [error, setError] = useState(''), [attempt, setAttempt] = useState(0)
  const [tab, setTab] = useState<Tab>('overview')
  const [spec, setSpec] = useState<PeriodSpec>({ preset: 'last_30_days', compare: 'previous_period' })
  const [resolved, setResolved] = useState<{ period: Period; timezone: string; generatedAt: string } | null>(null)
  const [drill, setDrill] = useState<Drill | null>(null), [info, setInfo] = useState<Metric | null>(null), [asking, setAsking] = useState(false)
  const [ai, setAi] = useState<boolean | null>(null)
  useEffect(() => {
    let active = true
    loadCatalog(workspace.id).then(value => { if (active) setCatalog(value) }).catch(cause => { if (active) setError(errorText(cause)) })
    analyticsConfig(workspace.id).then(value => { if (active) setAi(value.ai) }).catch(() => { if (active) setAi(false) })
    return () => { active = false }
  }, [workspace.id, attempt])
  if (!catalog) return <section className="panel an-loading">{error ? <div role="alert"><p>{error}</p><button className="secondary" onClick={() => { setError(''); setAttempt(value => value + 1) }}>Try again</button></div> : <p role="status">Loading analytics…</p>}</section>
  const ctx: Ctx = { workspace: workspace.id, catalog, spec, period: resolved?.period ?? null, openRecords: setDrill, showInfo: setInfo }
  const openLink = (link: RecordLink, source: string) => {
    if (!link.id) return
    setDrill(null)
    const extra = link.extra ?? ''
    if (link.type === 'lead') onOpenLead(link.id, extra === 'report' || extra === 'outreach' || extra === 'contacts' ? extra : undefined)
    else if (link.type === 'deal') onOpenDeal(link.id)
    else if (link.type === 'client') onOpenClient(link.id, extra === 'tasks' ? 'tasks' : extra === 'portal' ? 'portal' : undefined)
    else if (link.type === 'project') {
      if (extra.startsWith('deliverable:')) onOpenProject(link.id, source === 'reviews' || source === 'feedback' ? 'portal' : 'deliverables', source === 'reviews' || source === 'feedback' ? extra.slice(12) : null)
      else onOpenProject(link.id, extra === 'milestones' ? 'milestones' : extra === 'tasks' ? 'tasks' : undefined)
    } else if (link.type === 'automation') onOpenAutomations()
  }
  const section = sections[tab]
  return <div className="an-root">
    <div className="an-toolbar">
      <div className="an-tabs" role="tablist" aria-label="Analytics sections">{tabs.map(([key, label, icon]) => <button key={key} role="tab" id={`an-tab-${key}`} aria-selected={tab === key} aria-controls="an-panel"
        className={tab === key ? 'active' : ''} onClick={() => setTab(key)}><Icon name={icon} size={16} />{label}</button>)}</div>
      <button className="secondary" onClick={() => setAsking(true)}><Icon name="search" size={16} />Ask a question</button>
    </div>
    {section && <div className="an-periodbar">
      <PeriodControls spec={spec} onChange={next => setSpec(next)} period={resolved?.period ?? null} idPrefix="an-period" />
      <PeriodText period={resolved?.period ?? null} timezone={resolved?.timezone ?? catalog.timezone} generatedAt={resolved?.generatedAt ?? null} />
    </div>}
    <div id="an-panel" role="tabpanel" aria-labelledby={`an-tab-${tab}`}>
      {section && <SectionView key={section} section={section} ctx={ctx} ai={ai} onAsk={() => setAsking(true)} onOpenClient={id => onOpenClient(id)}
        onResolved={setResolved} />}
      {tab === 'reports' && <ReportsTab ctx={ctx} members={members} userId={userId} onNotice={onNotice} />}
      {tab === 'quality' && <DataQuality ctx={ctx} />}
    </div>
    {drill && <RecordsModal drill={drill} ctx={ctx} onClose={() => setDrill(null)} onOpenLink={openLink} />}
    {info && <MetricInfo metric={info} onClose={() => setInfo(null)} />}
    {asking && <AskDialog ctx={ctx} onClose={() => setAsking(false)} onOpenTab={next => { setAsking(false); setTab(next) }} />}
  </div>
}

function SectionView({ section, ctx, ai, onAsk, onResolved, onOpenClient }: {
  section: string; ctx: Ctx; ai: boolean | null; onAsk: () => void; onResolved: (value: { period: Period; timezone: string; generatedAt: string }) => void; onOpenClient: (id: string) => void
}) {
  const [attempt, setAttempt] = useState(0)
  // The last figures stay on screen (dimmed) while a new period loads.
  const [loaded, setLoaded] = useState<{ request: string; data: Dashboard } | null>(null), [failed, setFailed] = useState<{ request: string; message: string } | null>(null)
  const request = JSON.stringify([ctx.workspace, section, ctx.spec, attempt])
  useEffect(() => {
    let active = true
    const [workspace, name, spec] = JSON.parse(request) as [string, string, PeriodSpec]
    loadDashboard(workspace, name, spec).then(value => {
      if (!active) return
      setLoaded({ request, data: value }); onResolved({ period: value.period, timezone: value.timezone, generatedAt: value.generatedAt })
    }).catch(cause => { if (active) setFailed({ request, message: errorText(cause) }) })
    return () => { active = false }
  }, [request, onResolved])
  const data = loaded?.data ?? null, error = failed?.request === request ? failed.message : ''
  const busy = loaded?.request !== request && !error
  if (!data) return error ? <section className="panel an-loading" role="alert"><p>{error}</p><button className="secondary" onClick={() => setAttempt(value => value + 1)}>Try again</button></section>
    : <section className="panel an-loading"><p role="status">Calculating…</p></section>
  const view: Ctx = { ...ctx, period: data.period }
  const render = (block: Block, index: number) => {
    switch (block.kind) {
      case 'kpis': return <section key={index} className="an-block"><div className="an-block-head"><h2>{block.title}</h2>{block.note && <p>{block.note}</p>}</div>
        <div className="an-kpis">{block.keys.map(key => <Kpi key={key} output={data.items[key]} ctx={view} />)}</div></section>
      case 'trend': return <TrendChart key={index} title={block.title} outputs={block.keys.map(key => data.items[key])} ctx={view} note={block.note} />
      case 'bars': return <GroupChart key={index} title={block.title} output={data.items[block.key]} ctx={view} note={block.note} />
      case 'compare': return <CompareTable key={index} title={block.title} columns={block.columns.map(([key, label]) => ({ label, output: data.items[key] }))} ctx={view} note={block.note} />
      case 'grid': return <div key={index} className="an-grid">{block.blocks.map(render)}</div>
      case 'note': return <p key={index} className="an-note">{block.text}</p>
      case 'health': return <HealthPanel key={index} ctx={view} onOpenClient={onOpenClient} />
      case 'time': return <TimeSavingsPanel key={index} ctx={view} />
      case 'insights': return <InsightsPanel key={index} ctx={view} ai={ai} onAsk={onAsk} />
    }
  }
  return <div className={busy ? 'an-section is-refreshing' : 'an-section'} aria-busy={busy}>
    {error && <p className="field-error" role="alert">{error} <button className="text-button" onClick={() => setAttempt(value => value + 1)}>Try again</button></p>}
    {(layouts[section] ?? []).map(render)}
  </div>
}

// ---------- Client health ----------
const stateLabels: Record<HealthState, [string, IconName]> = { healthy: ['No signals', 'check'], watch: ['Watch', 'clock'], attention: ['Needs attention', 'bell'] }
function HealthPanel({ ctx, onOpenClient }: { ctx: Ctx; onOpenClient: (id: string) => void }) {
  const [data, setData] = useState<ClientHealth | null>(null), [error, setError] = useState('')
  useEffect(() => {
    let active = true
    loadClientHealth(ctx.workspace).then(value => { if (active) setData(value) }).catch(cause => { if (active) setError(errorText(cause)) })
    return () => { active = false }
  }, [ctx.workspace])
  return <section className="an-card an-health">
    <div className="an-card-head"><h3>Operational client health</h3><span className="an-chip">Now</span></div>
    {data && <p className="an-card-note">{data.note}</p>}
    {error && <p className="field-error" role="alert">{error}</p>}
    {!data && !error && <p className="an-muted" role="status">Loading…</p>}
    {data && (data.clients.length === 0 ? <Empty>No clients in onboarding, active or paused.</Empty> : <>
      <ul className="an-health-summary">{(['attention', 'watch', 'healthy'] as HealthState[]).map(state => <li key={state} className={`is-${state}`}>
        <Icon name={stateLabels[state][1]} size={15} /><strong>{data.summary[state]}</strong> {stateLabels[state][0]} <small>({data.states[state].toLowerCase()})</small></li>)}</ul>
      <div className="an-table-wrap"><table className="an-table">
        <thead><tr><th scope="col">Client</th><th scope="col">Signals</th><th scope="col">What was found</th></tr></thead>
        <tbody>{data.clients.map(client => <tr key={client.id}>
          <th scope="row"><button type="button" className="text-button" onClick={() => onOpenClient(client.id)}>{client.name}</button></th>
          <td><span className={`an-health-state is-${client.state}`}><Icon name={stateLabels[client.state][1]} size={14} />{stateLabels[client.state][0]}</span></td>
          <td>{client.signals === 0 ? <span className="an-muted">None</span> : data.rules.filter(rule => { const value = client.detail[rule.key]; return value === true || (typeof value === 'number' && value > 0) })
            .map(rule => { const value = client.detail[rule.key]; return typeof value === 'number' ? `${rule.label}: ${value}` : rule.label }).join(' · ')}</td>
        </tr>)}</tbody>
      </table></div>
      <details className="an-rules"><summary>How signals are counted</summary><ul>{data.rules.map(rule => <li key={rule.key}><strong>{rule.label}.</strong> {rule.rule}</li>)}</ul></details>
    </>)}
  </section>
}

// ---------- Time saved (estimates entered by owners and admins) ----------
function TimeSavingsPanel({ ctx }: { ctx: Ctx }) {
  const [data, setData] = useState<TimeSavings | null>(null), [error, setError] = useState(''), [drafts, setDrafts] = useState<Record<string, { minutes: string; note: string }>>({}), [saving, setSaving] = useState('')
  useEffect(() => {
    let active = true
    loadTimeSavings(ctx.workspace).then(value => { if (active) setData(value) }).catch(cause => { if (active) setError(errorText(cause)) })
    return () => { active = false }
  }, [ctx.workspace])
  const save = async (workflow: string) => {
    const draft = drafts[workflow]
    if (!draft) return
    setSaving(workflow); setError('')
    try {
      const minutes = draft.minutes.trim() === '' ? null : Number(draft.minutes)
      if (minutes !== null && !Number.isFinite(minutes)) throw new Error('Enter minutes as a number.')
      setData(await saveTimeSaving(ctx.workspace, workflow, minutes, draft.note))
      setDrafts(current => { const next = { ...current }; delete next[workflow]; return next })
    } catch (cause) { setError(errorText(cause)) } finally { setSaving('') }
  }
  return <section className="an-card">
    <div className="an-card-head"><h3>Estimated time saved</h3><span className="an-chip is-estimate">Estimate</span></div>
    <p className="an-card-note">Minutes of manual work one completed run replaces, as your team estimates it. “Estimated time saved” is completed runs × these minutes; it is never measured. {data && !data.canEdit && 'Owners and admins set the estimates.'}</p>
    {error && <p className="field-error" role="alert">{error}</p>}
    {!data && !error && <p className="an-muted" role="status">Loading…</p>}
    {data && (data.workflows.length === 0 ? <Empty>No automations yet.</Empty> : <div className="an-table-wrap"><table className="an-table">
      <thead><tr><th scope="col">Automation</th><th scope="col" className="is-num">Minutes per run</th><th scope="col">Basis</th>{data.canEdit && <th scope="col"><span className="sr-only">Save</span></th>}</tr></thead>
      <tbody>{data.workflows.map(workflow => {
        const draft = drafts[workflow.workflowId], minutes = draft?.minutes ?? (workflow.minutesPerRun === null ? '' : String(workflow.minutesPerRun)), note = draft?.note ?? workflow.note
        const set = (patch: Partial<{ minutes: string; note: string }>) => setDrafts(current => ({ ...current, [workflow.workflowId]: { minutes, note, ...patch } }))
        return <tr key={workflow.workflowId}>
          <th scope="row">{workflow.name}{workflow.status !== 'active' && <small className="an-muted"> · {workflow.status}</small>}</th>
          <td className="is-num">{data.canEdit ? <input className="an-input an-input-num" type="number" min={0.5} max={1440} step={0.5} value={minutes} aria-label={`Minutes saved per run by ${workflow.name}`} onChange={event => set({ minutes: event.target.value })} />
            : workflow.minutesPerRun === null ? <span className="an-muted">Not set</span> : formatValue(workflow.minutesPerRun, 'minutes')}</td>
          <td>{data.canEdit ? <input className="an-input" maxLength={300} value={note} placeholder="How you estimated it (optional)" aria-label={`Basis for ${workflow.name}`} onChange={event => set({ note: event.target.value })} />
            : workflow.note || <span className="an-muted">—</span>}{workflow.updatedByName && <small className="an-muted"> Set by {workflow.updatedByName}</small>}</td>
          {data.canEdit && <td><button type="button" className="secondary" disabled={!draft || saving === workflow.workflowId} onClick={() => void save(workflow.workflowId)}>{saving === workflow.workflowId ? 'Saving…' : 'Save'}</button></td>}
        </tr>
      })}</tbody>
    </table></div>)}
  </section>
}

// ---------- Data quality ----------
function DataQuality({ ctx }: { ctx: Ctx }) {
  const [items, setItems] = useState<QualityIndicator[] | null>(null), [error, setError] = useState('')
  useEffect(() => {
    let active = true
    loadDataQuality(ctx.workspace).then(value => { if (active) setItems(value.indicators) }).catch(cause => { if (active) setError(errorText(cause)) })
    return () => { active = false }
  }, [ctx.workspace])
  const label = (id: string) => ctx.catalog.metrics.find(metric => metric.id === id)?.label ?? id
  return <section className="an-card">
    <div className="an-card-head"><h3>Data quality</h3><span className="an-chip">Now</span></div>
    <p className="an-card-note">Gaps in your records that make some figures incomplete. Filling them in improves the reports listed; nothing here is estimated or filled in for you.</p>
    {error && <p className="field-error" role="alert">{error}</p>}
    {!items && !error && <p className="an-muted" role="status">Checking…</p>}
    {items && <ul className="an-quality">{items.map(item => <li key={item.id} className={item.count ? 'has-gap' : ''}>
      <div className="an-quality-count"><Icon name={item.count ? 'bell' : 'check'} size={15} /><strong>{item.count}</strong><span> of {item.total}</span></div>
      <div><strong>{item.label}</strong><p>{item.detail}</p>{item.affects.length > 0 && <p className="an-muted">Affects: {item.affects.map(label).join(', ')}</p>}</div>
    </li>)}</ul>}
  </section>
}

// ---------- AI insights ----------
const evidenceLabels = { strong: 'Strong evidence', moderate: 'Moderate evidence', limited: 'Limited evidence' }
function InsightsPanel({ ctx, ai, onAsk }: { ctx: Ctx; ai: boolean | null; onAsk: () => void }) {
  // Insights belong to the period they were made for: another period shows none until asked.
  const specKey = JSON.stringify(ctx.spec)
  const [result, setResult] = useState<{ key: string; data?: InsightsResponse; error?: string } | null>(null), [busy, setBusy] = useState(false)
  const data = result?.key === specKey ? result.data ?? null : null, error = result?.key === specKey ? result.error ?? '' : ''
  const run = async () => {
    setBusy(true); setResult(null)
    try { setResult({ key: specKey, data: await loadInsights(ctx.workspace, ctx.spec) }) } catch (cause) { setResult({ key: specKey, error: errorText(cause) }) } finally { setBusy(false) }
  }
  return <section className="an-insights" aria-labelledby="an-insights-title">
    <div className="an-insights-head">
      <div><h2 id="an-insights-title"><Icon name="spark" size={18} />Insights</h2>
        <p>An AI reads this period’s figures and points out what stands out. LeadFlow calculates every number first and checks each insight against them; the AI can’t change records, send messages or run automations.</p></div>
      <div className="an-insights-actions">
        <button className="secondary" onClick={onAsk}><Icon name="search" size={16} />Ask a question</button>
        {ai && <button className="primary" disabled={busy} onClick={() => void run()}><Icon name="spark" size={16} />{busy ? 'Reading the figures…' : data ? 'Refresh insights' : 'Generate insights'}</button>}
      </div>
    </div>
    {ai === false && <p className="an-muted">AI insights aren’t set up for this workspace. Every figure on this page works without them.</p>}
    {error && <p className="field-error" role="alert">{error}</p>}
    {data && <>
      <p className="an-muted">For {rangeLabel(data.period.from, data.period.to)}{data.period.compare ? `, compared with ${rangeLabel(data.period.compare.from, data.period.compare.to)}` : ''}. {data.note}</p>
      {data.insights.length === 0 ? <Empty>No insights this time.</Empty> : <ul className="an-insight-list">{data.insights.map((insight, index) => <li key={index} className="an-insight">
        <div className="an-insight-head"><h3>{insight.title}</h3><span className={`an-evidence is-${insight.evidence}`}>{evidenceLabels[insight.evidence]}</span></div>
        <p>{insight.explanation}</p>
        {insight.comparison && <p className="an-muted"><strong>Compared with before:</strong> {insight.comparison}</p>}
        <p><strong>Possible next step:</strong> {insight.nextAction}</p>
        <details><summary>Figures used ({insight.facts.length})</summary><ul>{insight.facts.map(fact => <li key={fact.id}>
          {fact.label}{fact.group ? ` · ${fact.group}` : ''}: <strong>{formatValue(fact.value, fact.unit as Unit, fact.currency)}</strong>
          {fact.compareValue !== null && ` (before: ${formatValue(fact.compareValue, fact.unit as Unit, fact.currency)})`}
          {fact.numerator !== null && fact.denominator !== null && ` · ${fact.numerator} of ${fact.denominator}`}{fact.scope === 'current' && ' · now'}{fact.estimated && ' · estimated'}
        </li>)}</ul></details>
      </li>)}</ul>}
      {data.rejected > 0 && <p className="an-muted">{data.rejected} suggestion{data.rejected === 1 ? ' was' : 's were'} left out because {data.rejected === 1 ? 'it' : 'they'} didn’t match LeadFlow’s figures or claimed a cause the data can’t show.</p>}
    </>}
  </section>
}

// ---------- Ask (registered metrics only; no free-form queries) ----------
const examples = ['How many leads did we get last month?', 'What is our win rate this quarter?', 'Which lead sources brought the most leads this year?', 'How many projects are overdue?']
function AskDialog({ ctx, onClose, onOpenTab }: { ctx: Ctx; onClose: () => void; onOpenTab: (tab: Tab) => void }) {
  const [question, setQuestion] = useState(''), [answer, setAnswer] = useState<AskResponse | null>(null), [busy, setBusy] = useState(false), [error, setError] = useState('')
  const ask = async (text: string) => {
    const value = text.trim()
    if (value.length < 3) { setError('Ask a question of at least 3 characters.'); return }
    setBusy(true); setError(''); setQuestion(value)
    try { setAnswer(await askQuestion(ctx.workspace, value)) } catch (cause) { setError(errorText(cause)) } finally { setBusy(false) }
  }
  const metric = answer?.supported ? ctx.catalog.metrics.find(item => item.id === answer.interpretation.metric) ?? answer.result.metric : null
  // Grouped amounts are listed one currency at a time (the first group's), never on a shared scale.
  const groups = answer?.supported && isGroups(answer.result.result) ? answer.result.result.groups : []
  const currency = groups[0]?.currency ?? null
  const shown = currency ? groups.filter(group => group.currency === currency) : groups
  return <Modal title="Ask about your numbers" onClose={onClose}>
    <form className="an-ask" onSubmit={event => { event.preventDefault(); void ask(question) }}>
      <p className="modal-intro">Answers come from LeadFlow’s registered metrics, calculated from your records. Questions are matched to a metric; nothing else is run.</p>
      <label>Question<input value={question} maxLength={300} onChange={event => setQuestion(event.target.value)} placeholder="For example: how many deals did we win last month?" autoFocus /></label>
      <div className="an-examples">{examples.map(example => <button key={example} type="button" className="an-chip-button" onClick={() => void ask(example)}>{example}</button>)}</div>
      <div className="modal-actions"><button type="submit" className="primary" disabled={busy}>{busy ? 'Working it out…' : 'Ask'}</button></div>
    </form>
    {error && <p className="field-error" role="alert">{error}</p>}
    {answer && <div className="an-answer" aria-live="polite">
      <p className="an-answer-text">{answer.answer}</p>
      {answer.supported && metric && <>
        {shown.length > 0 && <BarList groups={shown} unit={metric.unit} label={metric.label} />}
        {shown.length < groups.length && <p className="an-muted">Showing amounts in {currency}; other currencies are in the full report.</p>}
        {isValue(answer.result.result) && answer.result.result.numerator !== null && answer.result.result.denominator !== null && <p className="an-muted">{answer.result.result.numerator} of {answer.result.result.denominator}</p>}
        <dl className="an-answer-meta">
          <dt>Metric</dt><dd>{metric.label}</dd>
          <dt>Period</dt><dd>{answer.result.scope === 'current' ? 'Current state' : `${presetLabels[answer.interpretation.preset] ?? ''} (${rangeLabel(answer.result.period.from, answer.result.period.to)})`}</dd>
          <dt>Calculated as</dt><dd>{metric.formula}</dd>
          <dt>How it was matched</dt><dd>{answer.note}</dd>
        </dl>
        <button type="button" className="secondary" onClick={() => onOpenTab(tabFor(metric))}>Open {tabs.find(([key]) => key === tabFor(metric))?.[1]} analytics</button>
      </>}
    </div>}
  </Modal>
}
