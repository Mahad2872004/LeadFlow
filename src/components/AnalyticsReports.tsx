import { useEffect, useState } from 'react'
import { Icon } from './Icon'
import { Modal } from './Modal'
import { CompareTable, Empty, GroupChart, InfoButton, Kpi, PeriodControls, PeriodText, TrendChart, type Ctx } from './AnalyticsViews'
import { downloadCsv } from '../lib/csv'
import {
  deleteReport, deleteSchedule, dimensionLabel, dimensionValues, duplicateReport, errorText, fileName, formatChange, headline, isRestricted, isUnavailable, listReports, reportCsv, runQuery, runReport,
  saveReport, saveSchedule, setScheduleStatus, sortLabels, visualizationLabels, weekdays,
  type Filters, type Frequency, type Period, type PeriodSpec, type Report, type ReportDefinition, type RunOutput, type Sort, type Visualization,
} from '../lib/analytics'

// Saved reports: a definition (one data source, one to four registered metrics, a grouping, filters, a period and a
// visualization) validated and stored by the database. Running one recalculates it from live records.

type View = { mode: 'list' } | { mode: 'edit'; report: Report | null } | { mode: 'run'; id: string }
interface Member { id: string; name: string; role: string }

export function ReportsTab({ ctx, members, userId, onNotice }: { ctx: Ctx; members: Member[]; userId: string; onNotice: (message: string) => void }) {
  const [reports, setReports] = useState<Report[] | null>(null), [error, setError] = useState(''), [view, setView] = useState<View>({ mode: 'list' }), [version, setVersion] = useState(0)
  useEffect(() => {
    let active = true
    listReports(ctx.workspace).then(value => { if (active) setReports(value.reports) }).catch(cause => { if (active) setError(errorText(cause)) })
    return () => { active = false }
  }, [ctx.workspace, version])
  const refresh = () => setVersion(value => value + 1)
  if (view.mode === 'edit') return <ReportEditor ctx={ctx} report={view.report} onCancel={() => setView(view.report ? { mode: 'run', id: view.report.id } : { mode: 'list' })}
    onSaved={report => { refresh(); onNotice(`Report “${report.name}” saved.`); setView({ mode: 'run', id: report.id }) }} />
  if (view.mode === 'run') return <ReportView key={view.id} ctx={ctx} id={view.id} members={members} userId={userId} onBack={() => { refresh(); setView({ mode: 'list' }) }}
    onEdit={report => setView({ mode: 'edit', report })} onOpen={id => { refresh(); setView({ mode: 'run', id }) }} onNotice={onNotice} />
  const label = (id: string) => ctx.catalog.metrics.find(metric => metric.id === id)?.label ?? id
  return <section className="an-card">
    <div className="an-card-head"><h3>Saved reports</h3><button className="primary" onClick={() => setView({ mode: 'edit', report: null })}><Icon name="plus" size={16} />New report</button></div>
    <p className="an-card-note">Build a report from LeadFlow’s registered metrics, save it for yourself or share it with the workspace, export it and schedule it to members.</p>
    {error && <p className="field-error" role="alert">{error}</p>}
    {!reports && !error && <p className="an-muted" role="status">Loading…</p>}
    {reports && (reports.length === 0 ? <Empty>No reports yet. Create one to keep a view you check often.</Empty> : <ul className="an-report-list">{reports.map(report => <li key={report.id}>
      <button type="button" className="an-report-open" onClick={() => setView({ mode: 'run', id: report.id })}>
        <strong>{report.name}</strong>
        <span>{ctx.catalog.sources[report.definition.source]?.label} · {report.definition.metrics.map(label).join(', ')}</span>
        {report.description && <small>{report.description}</small>}
      </button>
      <div className="an-report-meta">
        <span className="an-chip">{report.visibility === 'workspace' ? 'Shared with workspace' : 'Private'}</span>
        {report.schedules.some(schedule => schedule.status === 'active') && <span className="an-chip"><Icon name="clock" size={12} />Scheduled</span>}
        <small>{report.mine ? 'Yours' : `By ${report.ownerName || 'a former member'}`} · updated {new Date(report.updatedAt).toLocaleDateString()}</small>
      </div>
    </li>)}</ul>)}
  </section>
}

// ---------- Results ----------
function ReportResults({ outputs, definition, ctx }: { outputs: RunOutput[]; definition: ReportDefinition; ctx: Ctx }) {
  const viz = definition.visualization
  if (!outputs.length) return <Empty>Nothing to show.</Empty>
  if (definition.groupBy) {
    if (viz === 'table' || (outputs.length > 1 && viz !== 'bar' && viz !== 'donut' && viz !== 'funnel')) return <CompareTable title="Results" columns={outputs.map(output => ({ label: output.metric.label, output }))} ctx={ctx} />
    return <div className="an-grid">{outputs.map(output => <GroupChart key={output.metric.id} output={output} ctx={ctx} share={viz === 'donut'}
      note={viz === 'funnel' ? 'Stages in pipeline order.' : viz === 'donut' ? 'Shares are of the groups listed.' : undefined} />)}</div>
  }
  if (definition.interval) {
    // One axis per unit: figures in different units never share a chart.
    const byUnit = new Map<string, RunOutput[]>()
    for (const output of outputs) byUnit.set(output.metric.unit, [...(byUnit.get(output.metric.unit) ?? []), output])
    const charts = [...byUnit.values()].flatMap(group => group.length > 3 ? [group.slice(0, 3), group.slice(3)] : [group])
    return <div className="an-grid">{charts.map(group => <TrendChart key={group.map(output => output.metric.id).join()} title={group.map(output => output.metric.label).join(', ')} outputs={group} ctx={ctx} initialTable={viz === 'table'} />)}</div>
  }
  if (viz === 'table') return <div className="an-table-wrap"><table className="an-table">
    <thead><tr><th scope="col">Metric</th><th scope="col" className="is-num">Value</th><th scope="col" className="is-num">Change</th></tr></thead>
    <tbody>{outputs.map(output => <tr key={output.metric.id}><th scope="row"><span className="an-th">{output.metric.label}<InfoButton metric={output.metric} ctx={ctx} /></span></th>
      <td className="is-num">{isRestricted(output.result) ? 'Owners and admins only' : isUnavailable(output.result) ? 'Not recorded' : headline(output)}</td>
      <td className="is-num">{output.change ? formatChange(output.change, output.metric.unit) : output.changeByCurrency?.length ? output.changeByCurrency.map(item => item.change !== undefined
        ? `${item.currency} ${formatChange({ change: item.change, changePct: item.changePct ?? null }, output.metric.unit, item.currency)}` : '').filter(Boolean).join(' · ') : '—'}</td></tr>)}</tbody>
  </table></div>
  return <div className="an-kpis">{outputs.map(output => <Kpi key={output.metric.id} output={output} ctx={ctx} />)}</div>
}

function Footnotes({ outputs }: { outputs: RunOutput[] }) {
  return <div className="an-footnotes"><h4>Definitions</h4><dl>{outputs.map(output => <div key={output.metric.id}>
    <dt>{output.metric.label}{output.metric.estimated ? ' (estimated)' : ''}</dt>
    <dd>{output.metric.formula}{output.scope === 'current' ? ' Current state, not limited to the period.' : ''}{output.metric.limitations.length ? ` ${output.metric.limitations.join(' ')}` : ''}</dd>
  </div>)}</dl></div>
}

// ---------- One report ----------
function ReportView({ ctx, id, members, userId, onBack, onEdit, onOpen, onNotice }: {
  ctx: Ctx; id: string; members: Member[]; userId: string; onBack: () => void; onEdit: (report: Report) => void; onOpen: (id: string) => void; onNotice: (message: string) => void
}) {
  type Run = { report: Report; period: Period; timezone: string; generatedAt: string; results: RunOutput[] }
  const [override, setOverride] = useState<PeriodSpec | null>(null), [actionError, setError] = useState('')
  const [scheduling, setScheduling] = useState(false), [confirmDelete, setConfirmDelete] = useState(false), [attempt, setAttempt] = useState(0)
  const [loaded, setLoaded] = useState<{ request: string; run: Run } | null>(null), [failed, setFailed] = useState<{ request: string; message: string } | null>(null)
  const key = JSON.stringify(override)
  const request = JSON.stringify([ctx.workspace, id, override, attempt])
  useEffect(() => {
    let active = true
    const [workspace, report, period] = JSON.parse(request) as [string, string, PeriodSpec | null]
    runReport(workspace, report, period).then(value => { if (active) setLoaded({ request, run: value }) }).catch(cause => { if (active) setFailed({ request, message: errorText(cause) }) })
    return () => { active = false }
  }, [request])
  const run = loaded?.run ?? null, loadError = failed?.request === request ? failed.message : ''
  const error = actionError || loadError, busy = loaded?.request !== request && !loadError
  const setRun = (update: (current: Run) => Run) => setLoaded(current => current ? { ...current, run: update(current.run) } : current)
  if (!run) return <section className="panel an-loading">{error ? <div role="alert"><p>{error}</p><button className="secondary" onClick={onBack}>Back to reports</button></div> : <p role="status">Running report…</p>}</section>
  const { report } = run
  const spec = override ?? report.definition.period
  const view: Ctx = { ...ctx, spec, period: run.period, filters: report.definition.filters }
  const dimension = dimensionLabel(ctx.catalog, report.definition.source, report.definition.groupBy)
  const filters = Object.entries(report.definition.filters)
  const print = () => {
    document.body.classList.add('an-printing')
    const done = () => { document.body.classList.remove('an-printing'); window.removeEventListener('afterprint', done) }
    window.addEventListener('afterprint', done)
    window.print()
  }
  const duplicate = async () => {
    try { const copy = await duplicateReport(ctx.workspace, report.id); onNotice(`Copied to “${copy.name}”.`); onOpen(copy.id) } catch (cause) { setError(errorText(cause)) }
  }
  const remove = async () => {
    try { await deleteReport(ctx.workspace, report.id); onNotice(`Report “${report.name}” deleted.`); onBack() } catch (cause) { setError(errorText(cause)); setConfirmDelete(false) }
  }
  return <div className="an-report">
    <div className="an-report-bar">
      <button type="button" className="text-button" onClick={onBack}>← All reports</button>
      <div className="an-report-actions">
        {report.canEdit && <button type="button" className="secondary" onClick={() => onEdit(report)}>Edit</button>}
        <button type="button" className="secondary" onClick={() => void duplicate()}>Duplicate</button>
        <button type="button" className="secondary" onClick={() => setScheduling(true)}><Icon name="clock" size={15} />Schedule</button>
        <button type="button" className="secondary" onClick={() => downloadCsv(fileName(report.name, run.period), reportCsv(report.name, run.period, run.timezone, run.generatedAt, run.results, dimension || 'Group'))}>Export CSV</button>
        <button type="button" className="secondary" onClick={print} title="Opens your browser’s print dialog, where you can also save as PDF">Print or save PDF</button>
        {report.canEdit && <button type="button" className="secondary is-danger" onClick={() => setConfirmDelete(true)}>Delete</button>}
      </div>
    </div>
    <div className="an-print-area">
      <div className="an-report-head">
        <h2>{report.name}</h2>
        {report.description && <p>{report.description}</p>}
        <p className="an-muted">{ctx.catalog.sources[report.definition.source]?.label}{report.definition.groupBy ? ` · by ${dimension.toLowerCase()}` : ''}{report.definition.interval ? ` · over time` : ''}
          {filters.length > 0 && ` · filtered: ${filters.map(([field, values]) => `${dimensionLabel(ctx.catalog, report.definition.source, field)} is ${values.join(' or ')}`).join('; ')}`}
          {' · '}{report.visibility === 'workspace' ? 'Shared with workspace' : 'Private'} · {report.mine ? 'yours' : `by ${report.ownerName || 'a former member'}`}</p>
      </div>
      <div className="an-periodbar">
        <div className="an-no-print"><PeriodControls key={key} spec={spec} onChange={next => setOverride(next)} period={run.period} idPrefix="an-report-period" />
          {override && <button type="button" className="text-button" onClick={() => setOverride(null)}>Use the report’s saved period</button>}</div>
        <PeriodText period={run.period} timezone={run.timezone} generatedAt={run.generatedAt} />
      </div>
      {error && <p className="field-error" role="alert">{error} <button className="text-button" onClick={() => { setError(''); setAttempt(value => value + 1) }}>Try again</button></p>}
      <div className={busy ? 'is-refreshing' : undefined}><ReportResults outputs={run.results} definition={report.definition} ctx={view} /></div>
      <Footnotes outputs={run.results} />
    </div>
    {scheduling && <ScheduleDialog ctx={ctx} report={report} members={members} userId={userId} timezone={run.timezone} onClose={() => setScheduling(false)}
      onChanged={next => setRun(current => ({ ...current, report: next }))} />}
    {confirmDelete && <Modal title="Delete this report?" onClose={() => setConfirmDelete(false)}>
      <p className="modal-intro">“{report.name}” and its schedules will be deleted for everyone. The records it reports on aren’t affected.</p>
      <div className="modal-actions"><button className="secondary" onClick={() => setConfirmDelete(false)}>Cancel</button><button className="primary is-danger" onClick={() => void remove()}>Delete report</button></div>
    </Modal>}
  </div>
}

// ---------- Builder ----------
const defaultDefinition: ReportDefinition = { source: 'leads', metrics: ['leads.created'], groupBy: null, interval: null, filters: {}, period: { preset: 'last_30_days', compare: 'previous_period' },
  sort: 'value_desc', limit: 10, visualization: 'kpi' }
type Grouping = 'none' | 'field' | 'time'
const vizFor = (grouping: Grouping, groupBy: string | null, source: string): Visualization[] => grouping === 'none' ? ['kpi', 'table'] : grouping === 'time' ? ['line', 'table']
  : ['bar', 'table', 'donut', ...(groupBy === 'stage' && (source === 'deals' || source === 'stage_visits') ? ['funnel' as const] : [])]

function ReportEditor({ ctx, report, onSaved, onCancel }: { ctx: Ctx; report: Report | null; onSaved: (report: Report) => void; onCancel: () => void }) {
  const [name, setName] = useState(report?.name ?? ''), [description, setDescription] = useState(report?.description ?? ''), [visibility, setVisibility] = useState(report?.visibility ?? 'private')
  const [def, setDef] = useState<ReportDefinition>(report?.definition ?? defaultDefinition)
  const [error, setError] = useState(''), [saving, setSaving] = useState(false)
  const [preview, setPreview] = useState<{ outputs: RunOutput[]; period: Period; timezone: string; generatedAt: string; definition: ReportDefinition } | null>(null), [previewing, setPreviewing] = useState(false)
  const [filterField, setFilterField] = useState(''), [options, setOptions] = useState<{ key: string; values: string[] } | null>(null)
  const filterKey = JSON.stringify([def.source, filterField])
  const filterOptions = filterField && options?.key === filterKey ? options.values : null
  const member = ctx.catalog.role === 'member'
  const source = ctx.catalog.sources[def.source]
  const metrics = ctx.catalog.metrics.filter(metric => metric.source === def.source)
  const chosen = def.metrics.map(id => metrics.find(metric => metric.id === id)).filter(metric => !!metric)
  const grouping: Grouping = def.groupBy ? 'field' : def.interval ? 'time' : 'none'
  const timeable = chosen.every(metric => metric.date !== null)
  const dims = Object.entries(source?.dimensions ?? {}).filter(([, dim]) => !(member && dim.restricted === 'performance'))
  const allowed = vizFor(grouping, def.groupBy, def.source)
  const update = (patch: Partial<ReportDefinition>) => setDef(current => {
    const next = { ...current, ...patch }
    const mode: Grouping = next.groupBy ? 'field' : next.interval ? 'time' : 'none'
    const choices = vizFor(mode, next.groupBy, next.source)
    return choices.includes(next.visualization) ? next : { ...next, visualization: choices[0] }
  })
  useEffect(() => {
    const [source, field] = JSON.parse(filterKey) as [string, string]
    if (!field) return
    let active = true
    dimensionValues(ctx.workspace, source, field).then(values => { if (active) setOptions({ key: filterKey, values }) }).catch(cause => { if (active) { setError(errorText(cause)); setFilterField('') } })
    return () => { active = false }
  }, [ctx.workspace, filterKey])
  const toggleFilter = (field: string, value: string) => {
    const current = def.filters[field] ?? []
    const values = current.includes(value) ? current.filter(item => item !== value) : [...current, value]
    const filters: Filters = { ...def.filters }
    if (values.length) filters[field] = values; else delete filters[field]
    update({ filters })
  }
  const runPreview = async () => {
    setPreviewing(true); setError('')
    try {
      const outputs = await Promise.all(def.metrics.map(metric => runQuery(ctx.workspace, { metric, period: def.period, groupBy: def.groupBy, interval: def.interval, filters: def.filters, sort: def.sort, limit: def.limit })))
      setPreview({ outputs, period: outputs[0].period, timezone: outputs[0].timezone, generatedAt: outputs[0].generatedAt, definition: def })
    } catch (cause) { setError(errorText(cause)) } finally { setPreviewing(false) }
  }
  const save = async () => {
    setSaving(true); setError('')
    try { onSaved(await saveReport(ctx.workspace, { name: name.trim(), description: description.trim(), visibility, definition: def }, report?.id ?? null, report?.version ?? null)) }
    catch (cause) { setError(errorText(cause)) } finally { setSaving(false) }
  }
  return <section className="an-card an-editor">
    <div className="an-card-head"><h3>{report ? `Edit “${report.name}”` : 'New report'}</h3></div>
    <form onSubmit={event => { event.preventDefault(); void save() }}>
      <div className="form-grid">
        <label>Name<input required maxLength={120} value={name} onChange={event => setName(event.target.value)} placeholder="For example: Monthly lead sources" /></label>
        <label>Who can see it<select value={visibility} disabled={!!report && !report.mine} onChange={event => setVisibility(event.target.value as 'private' | 'workspace')}>
          <option value="private">Only me</option><option value="workspace">Everyone in the workspace</option></select></label>
      </div>
      <label>Description (optional)<textarea rows={2} maxLength={1000} value={description} onChange={event => setDescription(event.target.value)} /></label>
      <fieldset className="an-fieldset"><legend>What it shows</legend>
        <label>Data<select value={def.source} onChange={event => {
          const next = event.target.value, first = ctx.catalog.metrics.find(metric => metric.source === next && metric.available)
          setFilterField(''); update({ source: next, metrics: first ? [first.id] : [], groupBy: null, interval: null, filters: {} })
        }}>{Object.entries(ctx.catalog.sources).map(([key, item]) => <option key={key} value={key}>{item.label}</option>)}</select></label>
        {source && <p className="field-help">{source.description}</p>}
        <div className="an-metric-pick" role="group" aria-label="Metrics (one to four)">
          {metrics.map(metric => {
            const checked = def.metrics.includes(metric.id)
            const disabled = !metric.available || (!checked && def.metrics.length >= 4) || (grouping === 'time' && metric.date === null)
            return <label key={metric.id} className={`an-check${disabled && !checked ? ' is-disabled' : ''}`}>
              <input type="checkbox" checked={checked} disabled={disabled && !checked} onChange={() => update({ metrics: checked ? def.metrics.filter(id => id !== metric.id) : [...def.metrics, metric.id] })} />
              <span>{metric.label}{!metric.available && <small> · not recorded</small>}{metric.access === 'restricted' && <small> · owners and admins only</small>}{metric.date === null && <small> · current state</small>}</span>
            </label>
          })}
        </div>
        <p className="field-help">Choose one to four. {chosen.length > 1 && chosen.some(metric => metric.unit !== chosen[0].unit) && 'Figures in different units are charted separately.'}</p>
      </fieldset>
      <fieldset className="an-fieldset"><legend>Break it down</legend>
        <div className="form-grid">
          <label>Group by<select value={def.groupBy ? `field:${def.groupBy}` : def.interval ? 'time' : 'none'} onChange={event => {
            const value = event.target.value
            if (value === 'none') update({ groupBy: null, interval: null })
            else if (value === 'time') update({ groupBy: null, interval: def.interval ?? 'auto' })
            else update({ groupBy: value.slice(6), interval: null, sort: value.slice(6) === 'stage' ? 'natural' : def.sort })
          }}>
            <option value="none">Nothing (totals)</option>
            <option value="time" disabled={!timeable}>Time{timeable ? '' : ' (not for current-state figures)'}</option>
            {dims.map(([key, dim]) => <option key={key} value={`field:${key}`}>{dim.label}</option>)}
          </select></label>
          {grouping === 'time' && <label>Interval<select value={def.interval ?? 'auto'} onChange={event => update({ interval: event.target.value as ReportDefinition['interval'] })}>
            <option value="auto">Automatic</option><option value="day">Day</option><option value="week">Week</option><option value="month">Month</option></select></label>}
          {grouping === 'field' && <label>Order<select value={def.sort} onChange={event => update({ sort: event.target.value as Sort })}>
            {(Object.keys(sortLabels) as Sort[]).map(sort => <option key={sort} value={sort}>{sortLabels[sort]}</option>)}</select></label>}
          {grouping === 'field' && <label>Show up to<input type="number" min={1} max={50} value={def.limit} onChange={event => update({ limit: Math.min(50, Math.max(1, Number(event.target.value) || 10)) })} /></label>}
          <label>Show as<select value={def.visualization} onChange={event => update({ visualization: event.target.value as Visualization })}>
            {allowed.map(viz => <option key={viz} value={viz}>{viz === 'donut' ? 'Share of total (ranked bars)' : visualizationLabels[viz]}</option>)}</select></label>
        </div>
      </fieldset>
      <fieldset className="an-fieldset"><legend>Filters</legend>
        {Object.entries(def.filters).length > 0 && <ul className="an-filter-chips">{Object.entries(def.filters).flatMap(([field, values]) => values.map(value => <li key={`${field}:${value}`}>
          {dimensionLabel(ctx.catalog, def.source, field)}: {value}<button type="button" aria-label={`Remove filter ${value}`} onClick={() => toggleFilter(field, value)}>✕</button></li>))}</ul>}
        <label>Add a filter on<select value={filterField} onChange={event => setFilterField(event.target.value)}><option value="">Choose a field…</option>
          {dims.map(([key, dim]) => <option key={key} value={key}>{dim.label}</option>)}</select></label>
        {filterField && (filterOptions === null ? <p className="an-muted" role="status">Loading values…</p> : filterOptions.length === 0 ? <p className="an-muted">No values recorded.</p>
          : <div className="an-metric-pick" role="group" aria-label={`Values of ${dimensionLabel(ctx.catalog, def.source, filterField)}`}>{filterOptions.map(value => <label key={value} className="an-check">
            <input type="checkbox" checked={(def.filters[filterField] ?? []).includes(value)} onChange={() => toggleFilter(filterField, value)} /><span>{value}</span></label>)}</div>)}
      </fieldset>
      <fieldset className="an-fieldset"><legend>Period</legend>
        <PeriodControls spec={def.period} onChange={period => update({ period })} period={preview?.period ?? null} idPrefix="an-editor-period" />
        <p className="field-help">Saved as a rule (for example “last month”), so the report stays current. Anyone opening it can look at another period without changing it.</p>
      </fieldset>
      {error && <p className="field-error" role="alert">{error}</p>}
      <div className="modal-actions">
        <button type="button" className="secondary" onClick={onCancel}>Cancel</button>
        <button type="button" className="secondary" disabled={previewing || !def.metrics.length} onClick={() => void runPreview()}>{previewing ? 'Calculating…' : 'Preview'}</button>
        <button type="submit" className="primary" disabled={saving || !def.metrics.length || !name.trim()}>{saving ? 'Saving…' : 'Save report'}</button>
      </div>
    </form>
    {preview && <div className="an-preview">
      <h4>Preview</h4>
      <PeriodText period={preview.period} timezone={preview.timezone} generatedAt={preview.generatedAt} />
      <ReportResults outputs={preview.outputs} definition={preview.definition} ctx={{ ...ctx, spec: preview.definition.period, period: preview.period, filters: preview.definition.filters }} />
    </div>}
  </section>
}

// ---------- Schedules ----------
const frequencyText = (schedule: { frequency: Frequency; weekday: number | null; monthDay: number | null; hour: number }) =>
  `${schedule.frequency === 'daily' ? 'Every day' : schedule.frequency === 'weekly' ? `Every ${weekdays[(schedule.weekday ?? 1) - 1]}` : `Monthly on day ${schedule.monthDay ?? 1}`} at ${String(schedule.hour).padStart(2, '0')}:00`
const coverage: Record<Frequency, string> = { daily: 'the previous day', weekly: 'the previous 7 days', monthly: 'the previous calendar month' }

function ScheduleDialog({ ctx, report, members, userId, timezone, onClose, onChanged }: {
  ctx: Ctx; report: Report; members: Member[]; userId: string; timezone: string; onClose: () => void; onChanged: (report: Report) => void
}) {
  const mine = report.schedules.find(schedule => schedule.mine)
  const [frequency, setFrequency] = useState<Frequency>(mine?.frequency ?? 'weekly'), [weekday, setWeekday] = useState(mine?.weekday ?? 1), [monthDay, setMonthDay] = useState(mine?.monthDay ?? 1)
  const [hour, setHour] = useState(mine?.hour ?? 8), [recipients, setRecipients] = useState<string[]>(mine?.recipients ?? [userId]), [error, setError] = useState(''), [busy, setBusy] = useState(false)
  const canSendOthers = ctx.catalog.role !== 'member' && report.visibility === 'workspace'
  const name = (id: string) => id === userId ? 'You' : members.find(member => member.id === id)?.name ?? 'Former member'
  const save = async () => {
    setBusy(true); setError('')
    try { onChanged(await saveSchedule(ctx.workspace, report.id, { frequency, weekday: frequency === 'weekly' ? weekday : null, monthDay: frequency === 'monthly' ? monthDay : null, hour,
      recipients: canSendOthers ? recipients : [userId], status: mine?.status ?? 'active' })) }
    catch (cause) { setError(errorText(cause)) } finally { setBusy(false) }
  }
  const act = async (work: () => Promise<Report | null>) => {
    setBusy(true); setError('')
    try { const next = await work(); if (next) onChanged(next) } catch (cause) { setError(errorText(cause)) } finally { setBusy(false) }
  }
  return <Modal title={`Schedule “${report.name}”`} onClose={onClose}>
    <p className="modal-intro">LeadFlow recalculates the report and delivers its headline figures to members of this workspace: in their notifications, and by email to those who keep scheduled-report emails on in Settings. Each person sees only the figures their role allows. Reports are never sent outside the workspace.</p>
    {report.schedules.length > 0 && <ul className="an-schedules">{report.schedules.map(schedule => <li key={schedule.id}>
      <div><strong>{frequencyText(schedule)}</strong> <span className={`an-chip${schedule.status === 'paused' ? ' is-paused' : ''}`}>{schedule.status === 'active' ? 'Active' : 'Paused'}</span>
        <p className="an-muted">To {schedule.recipients.map(name).join(', ')} · set up by {schedule.mine ? 'you' : schedule.createdByName}</p>
        <p className="an-muted">{schedule.status === 'active' && schedule.nextRunAt ? `Next: ${new Date(schedule.nextRunAt).toLocaleString()}` : ''}{schedule.lastRunAt ? ` · Last: ${new Date(schedule.lastRunAt).toLocaleString()}, ${schedule.lastSent ?? 0} delivered` : ''}</p>
        {schedule.lastError && <p className="field-error">{schedule.lastError}</p>}</div>
      <div className="an-schedule-actions">
        <button type="button" className="text-button" disabled={busy} onClick={() => void act(() => setScheduleStatus(ctx.workspace, schedule.id, schedule.status === 'active' ? 'paused' : 'active'))}>{schedule.status === 'active' ? 'Pause' : 'Resume'}</button>
        <button type="button" className="text-button is-danger" disabled={busy} onClick={() => void act(async () => { await deleteSchedule(ctx.workspace, schedule.id); return { ...report, schedules: report.schedules.filter(item => item.id !== schedule.id) } })}>Remove</button>
      </div>
    </li>)}</ul>}
    <form onSubmit={event => { event.preventDefault(); void save() }}>
      <h3 className="an-form-title">{mine ? 'Your schedule' : 'Add a schedule'}</h3>
      <div className="form-grid">
        <label>How often<select value={frequency} onChange={event => setFrequency(event.target.value as Frequency)}><option value="daily">Daily</option><option value="weekly">Weekly</option><option value="monthly">Monthly</option></select></label>
        {frequency === 'weekly' && <label>On<select value={weekday} onChange={event => setWeekday(Number(event.target.value))}>{weekdays.map((day, index) => <option key={day} value={index + 1}>{day}</option>)}</select></label>}
        {frequency === 'monthly' && <label>Day of the month<select value={monthDay} onChange={event => setMonthDay(Number(event.target.value))}>{Array.from({ length: 28 }, (_, index) => <option key={index} value={index + 1}>{index + 1}</option>)}</select></label>}
        <label>At<select value={hour} onChange={event => setHour(Number(event.target.value))}>{Array.from({ length: 24 }, (_, index) => <option key={index} value={index}>{String(index).padStart(2, '0')}:00</option>)}</select></label>
      </div>
      <p className="field-help">Times are in the workspace time zone ({timezone}). Each delivery covers {coverage[frequency]}.</p>
      {canSendOthers ? <fieldset className="an-fieldset"><legend>Send to</legend><div className="an-metric-pick">{[{ id: userId, name: 'You', role: '' }, ...members.filter(member => member.id !== userId)].map(member =>
        <label key={member.id} className="an-check"><input type="checkbox" checked={recipients.includes(member.id)} onChange={event => setRecipients(event.target.checked ? [...recipients, member.id] : recipients.filter(id => id !== member.id))} />
          <span>{member.name}{member.role && <small> · {member.role}</small>}</span></label>)}</div></fieldset>
        : <p className="field-help">{ctx.catalog.role === 'member' ? 'Members can schedule reports to themselves.' : 'Share the report with the workspace to send it to other members.'}</p>}
      {error && <p className="field-error" role="alert">{error}</p>}
      <div className="modal-actions"><button type="button" className="secondary" onClick={onClose}>Close</button>
        <button type="submit" className="primary" disabled={busy || (canSendOthers && recipients.length === 0)}>{busy ? 'Saving…' : mine ? 'Update schedule' : 'Schedule report'}</button></div>
    </form>
  </Modal>
}
