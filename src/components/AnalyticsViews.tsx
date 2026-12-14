import { useEffect, useState, type ReactNode } from 'react'
import { Modal } from './Modal'
import { BarList, LineChart, type Series } from './AnalyticsCharts'
import { downloadCsv, toCsv } from '../lib/csv'
import { money } from '../lib/sales'
import {
  bucketLabel, changeTone, compareLabels, dayLabel, dimensionLabel, errorText, formatChange, formatValue, isByCurrency, isGroups, isRestricted, isSeries, isUnavailable, isValue, loadRecords,
  presetLabels, presets, compares, rangeLabel, ratioNote, recordsCsv, resultRows,
  type Catalog, type Change, type Filters, type GroupValue, type Interval, type Metric, type Period, type PeriodSpec, type RecordLink, type RecordsPage, type Result, type RunOutput,
} from '../lib/analytics'

// Shared pieces of the Analytics Center and saved reports: KPI tiles, chart panels, comparison tables, the records
// drill-down, metric definitions and the period controls. They format and lay out; they never calculate a metric.

export interface Drill { metric: Metric; period: PeriodSpec; filters?: Filters; groupBy?: string | null; groupKey?: string | null; interval?: Interval | null; bucket?: string | null; title: string }
export interface Ctx { workspace: string; catalog: Catalog; spec: PeriodSpec; period: Period | null; openRecords: (drill: Drill) => void; showInfo: (metric: Metric) => void; filters?: Filters }


export function InfoButton({ metric, ctx }: { metric: Metric; ctx: Ctx }) {
  return <button type="button" className="an-info" onClick={() => ctx.showInfo(metric)} aria-label={`How “${metric.label}” is calculated`} title="How it’s calculated">i</button>
}

/** Restricted or unrecorded: say so instead of showing a number. */
export function StateNote({ result }: { result: Result }) {
  if (isRestricted(result)) return <div className="an-state"><strong>Owners and admins only</strong><p>{result.reason}</p></div>
  if (isUnavailable(result)) return <div className="an-state"><strong>Not recorded in LeadFlow</strong><p>{result.reason}</p></div>
  return null
}
export const Empty = ({ children }: { children: ReactNode }) => <div className="an-empty"><p>{children}</p></div>

function Delta({ change, metric, currency }: { change: Partial<Change> | null | undefined; metric: Metric; currency?: string | null }) {
  // No arrow for “no change”: the earlier value is shown beside it.
  if (!change || change.change === undefined || change.change === null || change.change === 0) return null
  const full = { change: change.change, changePct: change.changePct ?? null }
  const tone = changeTone(full, metric.better)
  return <span className={`an-delta is-${tone}`} title={tone === 'good' ? 'Better than the comparison period' : tone === 'bad' ? 'Worse than the comparison period' : 'Change from the comparison period'}>
    <span aria-hidden="true">{full.change > 0 ? '↑' : full.change < 0 ? '↓' : '→'}</span>{formatChange(full, metric.unit, currency)}
    <span className="sr-only">{tone === 'good' ? ' (better)' : tone === 'bad' ? ' (worse)' : ''} compared with the comparison period</span>
  </span>
}

/** A headline figure with its change, base and definition. Click for the records behind it. */
export function Kpi({ output, ctx }: { output: RunOutput | undefined; ctx: Ctx }) {
  if (!output) return null
  const { metric, result } = output
  const head = <div className="an-kpi-head"><span>{metric.label}</span><InfoButton metric={metric} ctx={ctx} /></div>
  if (isRestricted(result) || isUnavailable(result)) return <div className="an-kpi is-muted">{head}<p className="an-kpi-state">{isRestricted(result) ? 'Owners and admins only' : 'Not recorded'}</p><small>{result.reason}</small></div>
  const comparing = output.scope === 'period' && !!ctx.period?.compare
  let figure: ReactNode
  if (isByCurrency(result)) {
    const currencies = [...new Set([...result.byCurrency.map(item => item.currency), ...(output.changeByCurrency ?? []).map(item => item.currency)])].sort()
    figure = currencies.length ? <ul className="an-kpi-currencies">{currencies.map(currency => {
      const value = result.byCurrency.find(item => item.currency === currency)?.value ?? 0
      return <li key={currency}><strong>{formatValue(value, metric.unit, currency)}</strong>{comparing && <Delta change={output.changeByCurrency?.find(item => item.currency === currency)} metric={metric} currency={currency} />}</li>
    })}</ul> : <p className="an-kpi-state">None recorded</p>
  } else if (isValue(result)) {
    figure = <><strong className="an-kpi-value">{formatValue(result.value, metric.unit)}</strong>{comparing && <Delta change={output.change} metric={metric} />}</>
  } else figure = null
  const base = ratioNote(result)
  const earlier = comparing && output.compare && isValue(output.compare) ? formatValue(output.compare.value, metric.unit) : ''
  return <div className="an-kpi">
    {head}
    <button type="button" className="an-kpi-main" onClick={() => ctx.openRecords({ metric, period: ctx.spec, filters: ctx.filters, title: metric.label })} aria-label={`${metric.label}: show the records`}>{figure}</button>
    <small className="an-kpi-foot">
      {output.scope === 'current' && <span className="an-chip" title="The current state, not limited to the reporting period">Now</span>}
      {metric.estimated && <span className="an-chip is-estimate">Estimated</span>}
      {base && <span>{base}</span>}
      {earlier && <span>Before: {earlier}</span>}
    </small>
  </div>
}

function ChartFrame({ title, metric, ctx, table, onTable, onCsv, note, children }: { title: string; metric?: Metric; ctx: Ctx; table: boolean; onTable?: (next: boolean) => void; onCsv?: () => void; note?: ReactNode; children: ReactNode }) {
  return <section className="an-card">
    <div className="an-card-head">
      <h3>{title}{metric && <InfoButton metric={metric} ctx={ctx} />}</h3>
      <div className="an-card-tools">
        {onTable && <button type="button" className="an-toggle" aria-pressed={table} onClick={() => onTable(!table)}>{table ? 'Chart' : 'Table'}</button>}
        {onCsv && <button type="button" className="an-toggle" onClick={onCsv}>CSV</button>}
      </div>
    </div>
    {note && <p className="an-card-note">{note}</p>}
    {children}
  </section>
}

function CurrencyPicker({ currencies, value, onChange }: { currencies: string[]; value: string; onChange: (currency: string) => void }) {
  return <div className="an-currencies" role="group" aria-label="Currency">{currencies.map(currency =>
    <button key={currency} type="button" aria-pressed={currency === value} onClick={() => onChange(currency)}>{currency}</button>)}
    <span>Amounts in different currencies are shown separately, never added together.</span></div>
}
const currenciesOf = (items: { currency: string | null; count: number }[]) => {
  const totals = new Map<string, number>()
  for (const item of items) if (item.currency) totals.set(item.currency, (totals.get(item.currency) ?? 0) + item.count)
  return [...totals.entries()].sort((a, b) => b[1] - a[1] || a[0].localeCompare(b[0])).map(entry => entry[0])
}
const exportCsv = (title: string, output: RunOutput, dimension: string, period: Period | null) => {
  if (!period) return
  downloadCsv(`${title.toLowerCase().replace(/[^a-z0-9]+/g, '-')}-${period.from}-to-${period.to}.csv`, toCsv([[title], ['Period', `${period.from} to ${period.to}`], ['Definition', output.metric.formula], [], ...resultRows(output, dimension)]))
}

/** Ranked bars for a grouped figure (a table on request), one currency at a time. */
export function GroupChart({ title, output, ctx, share = false, note }: { title?: string; output: RunOutput | undefined; ctx: Ctx; share?: boolean; note?: ReactNode }) {
  const [table, setTable] = useState(false), [currency, setCurrency] = useState<string | null>(null)
  if (!output) return null
  const { metric, result } = output
  const heading = title ?? metric.label
  if (isRestricted(result) || isUnavailable(result)) return <ChartFrame title={heading} metric={metric} ctx={ctx} table={false}><StateNote result={result} /></ChartFrame>
  if (!isGroups(result)) return null
  const dimension = dimensionLabel(ctx.catalog, metric.source, result.groupBy)
  const currencies = metric.unit === 'money' ? currenciesOf(result.groups) : []
  const active = currencies.length ? (currency && currencies.includes(currency) ? currency : currencies[0]) : null
  const groups = active ? result.groups.filter(group => group.currency === active) : result.groups
  const drill = (group: GroupValue) => ctx.openRecords({ metric, period: ctx.spec, filters: ctx.filters, groupBy: result.groupBy, groupKey: group.key, title: `${metric.label} · ${dimension}: ${group.key}` })
  const compareLabel = output.compare && ctx.period?.compare ? `Comparison period` : undefined
  return <ChartFrame title={heading} metric={metric} ctx={ctx} table={table} onTable={groups.length ? setTable : undefined} onCsv={groups.length ? () => exportCsv(heading, output, dimension, ctx.period) : undefined}
    note={note ?? (output.scope === 'current' ? 'Current state, not limited to the period.' : undefined)}>
    {!groups.length ? <Empty>{output.scope === 'current' ? 'Nothing recorded yet.' : 'Nothing recorded in this period.'}</Empty> : <>
      {currencies.length > 1 && <CurrencyPicker currencies={currencies} value={active!} onChange={setCurrency} />}
      {table ? <GroupTable groups={groups} metric={metric} dimension={dimension} onSelect={drill} comparing={!!compareLabel} />
        : <BarList groups={groups} unit={metric.unit} label={`${heading} by ${dimension.toLowerCase()}`} onSelect={drill} share={share} compareLabel={compareLabel} />}
    </>}
  </ChartFrame>
}

function GroupTable({ groups, metric, dimension, onSelect, comparing }: { groups: GroupValue[]; metric: Metric; dimension: string; onSelect: (group: GroupValue) => void; comparing: boolean }) {
  const ratio = metric.agg === 'ratio'
  return <div className="an-table-wrap"><table className="an-table">
    <thead><tr><th scope="col">{dimension}</th><th scope="col" className="is-num">{metric.label}</th>{ratio && <th scope="col" className="is-num">Of</th>}<th scope="col" className="is-num">Records</th>{comparing && <th scope="col" className="is-num">Comparison period</th>}</tr></thead>
    <tbody>{groups.map(group => <tr key={`${group.key}:${group.currency ?? ''}`}>
      <th scope="row"><button type="button" className="text-button" onClick={() => onSelect(group)}>{group.key}</button></th>
      <td className="is-num">{formatValue(group.value, metric.unit, group.currency)}</td>
      {ratio && <td className="is-num">{group.numerator ?? '—'} of {group.denominator ?? '—'}</td>}
      <td className="is-num">{group.count}</td>
      {comparing && <td className="is-num">{formatValue(group.compareValue ?? null, metric.unit, group.currency)}</td>}
    </tr>)}</tbody>
  </table></div>
}

/** One to three figures over time, on one axis (same unit), one currency at a time. */
export function TrendChart({ title, outputs, ctx, note, initialTable = false }: { title: string; outputs: (RunOutput | undefined)[]; ctx: Ctx; note?: ReactNode; initialTable?: boolean }) {
  const [table, setTable] = useState(initialTable), [currency, setCurrency] = useState<string | null>(null)
  const present = outputs.filter((output): output is RunOutput => !!output)
  if (!present.length) return null
  const usable = present.filter(output => isSeries(output.result))
  if (!usable.length) return <ChartFrame title={title} metric={present[0].metric} ctx={ctx} table={false}><StateNote result={present[0].result} /></ChartFrame>
  const unit = usable[0].metric.unit
  const points = usable.flatMap(output => isSeries(output.result) ? output.result.series : [])
  const currencies = unit === 'money' ? currenciesOf(points) : []
  const active = currencies.length ? (currency && currencies.includes(currency) ? currency : currencies[0]) : null
  const series: Series[] = usable.map(output => ({ id: output.metric.id, label: output.metric.label, unit: output.metric.unit, currency: active,
    points: isSeries(output.result) ? output.result.series.filter(point => (point.currency ?? null) === active) : [] }))
  const interval = isSeries(usable[0].result) ? usable[0].result.interval : 'day'
  const empty = series.every(item => item.points.every(point => !point.count))
  const first = usable[0].metric
  const select = (index: number) => { const bucket = series[0].points[index]?.bucket; if (bucket) ctx.openRecords({ metric: first, period: ctx.spec, filters: ctx.filters, interval, bucket, title: `${first.label} · ${bucketLabel(bucket, interval)}` }) }
  return <ChartFrame title={title} metric={usable.length === 1 ? first : undefined} ctx={ctx} table={table} onTable={empty ? undefined : setTable}
    onCsv={empty ? undefined : () => exportCsv(title, usable[0], '', ctx.period)} note={note}>
    {empty ? <Empty>Nothing recorded in this period.</Empty> : <>
      {currencies.length > 1 && <CurrencyPicker currencies={currencies} value={active!} onChange={setCurrency} />}
      {table ? <div className="an-table-wrap"><table className="an-table">
        <thead><tr><th scope="col">{interval === 'day' ? 'Day' : interval === 'week' ? 'Week starting' : 'Month'}</th>{series.map(item => <th key={item.id} scope="col" className="is-num">{item.label}</th>)}</tr></thead>
        <tbody>{series[0].points.map((point, index) => <tr key={point.bucket}><th scope="row"><button type="button" className="text-button" onClick={() => select(index)}>{bucketLabel(point.bucket, interval)}</button></th>
          {series.map(item => <td key={item.id} className="is-num">{formatValue(item.points[index]?.value ?? null, item.unit, item.currency)}</td>)}</tr>)}</tbody>
      </table></div> : <LineChart series={series} interval={interval} label={title} onSelect={select} columns={usable.every(output => output.metric.agg === 'count' || output.metric.agg === 'sum')} />}
      {usable.length > 1 && <p className="an-card-note">Definitions: {usable.map(output => <span key={output.metric.id} className="an-th">{output.metric.label}<InfoButton metric={output.metric} ctx={ctx} /></span>)}</p>}
    </>}
  </ChartFrame>
}

/** Several figures side by side for each value of one field (source, service, stage, owner, channel). */
export function CompareTable({ title, columns, ctx, note }: { title: string; columns: { label: string; output: RunOutput | undefined }[]; ctx: Ctx; note?: ReactNode }) {
  const present = columns.filter((column): column is { label: string; output: RunOutput } => !!column.output)
  if (!present.length) return null
  const usable = present.filter(column => isGroups(column.output.result))
  if (!usable.length) return <ChartFrame title={title} ctx={ctx} table={false} note={note}><StateNote result={present[0].output.result} /></ChartFrame>
  const keys: string[] = []
  for (const column of usable) if (isGroups(column.output.result)) for (const group of column.output.result.groups) if (!keys.includes(group.key)) keys.push(group.key)
  const first = usable[0].output
  const dimension = isGroups(first.result) ? dimensionLabel(ctx.catalog, first.metric.source, first.result.groupBy) : ''
  const csv = () => {
    if (!ctx.period) return
    const rows = [[title], ['Period', `${ctx.period.from} to ${ctx.period.to}`], [], [dimension, ...present.map(column => column.label)],
      ...keys.map(key => [key, ...present.map(column => isGroups(column.output.result) ? column.output.result.groups.filter(group => group.key === key)
        .map(group => `${group.value ?? ''}${group.currency ? ` ${group.currency}` : ''}`).join('; ') : '')])]
    downloadCsv(`${title.toLowerCase().replace(/[^a-z0-9]+/g, '-')}-${ctx.period.from}-to-${ctx.period.to}.csv`, toCsv(rows))
  }
  return <ChartFrame title={title} ctx={ctx} table onCsv={keys.length ? csv : undefined} note={note}>
    {!keys.length ? <Empty>Nothing recorded in this period.</Empty> : <div className="an-table-wrap"><table className="an-table">
      <thead><tr><th scope="col">{dimension}</th>{present.map(column => <th key={column.label} scope="col" className="is-num">
        <span className="an-th">{column.label}<InfoButton metric={column.output.metric} ctx={ctx} /></span>
        {isRestricted(column.output.result) && <small>Owners and admins</small>}{isUnavailable(column.output.result) && <small>Not recorded</small>}</th>)}</tr></thead>
      <tbody>{keys.map(key => <tr key={key}><th scope="row">{key}</th>{present.map(column => {
        const result = column.output.result, metric = column.output.metric
        if (!isGroups(result)) return <td key={column.label} className="is-num">—</td>
        const groups = result.groups.filter(group => group.key === key)
        if (!groups.length) return <td key={column.label} className="is-num"><span className="an-muted">—</span></td>
        return <td key={column.label} className="is-num"><button type="button" className="an-cell" onClick={() => ctx.openRecords({ metric, period: ctx.spec, filters: ctx.filters, groupBy: result.groupBy, groupKey: key, title: `${metric.label} · ${key}` })}
          aria-label={`${column.label} for ${key}: ${groups.map(group => formatValue(group.value, metric.unit, group.currency)).join(', ')}. Show records.`}>
          {groups.map(group => <span key={group.currency ?? ''}>{formatValue(group.value, metric.unit, group.currency)}{metric.agg === 'ratio' && group.denominator !== null && <small> ({group.numerator}/{group.denominator})</small>}</span>)}
        </button></td>
      })}</tr>)}</tbody>
    </table></div>}
  </ChartFrame>
}

// ---------- Definitions ----------
export function MetricInfo({ metric, onClose }: { metric: Metric; onClose: () => void }) {
  return <Modal title={metric.label} onClose={onClose}>
    <div className="an-definition">
      <p>{metric.description}</p>
      <dl>
        <dt>How it’s calculated</dt><dd>{metric.formula}</dd>
        <dt>From</dt><dd>{metric.sourceLabel}{metric.dateLabel ? `, placed in a period by “${metric.dateLabel}”` : '. It is the current state, so it isn’t limited to the reporting period.'}</dd>
        {metric.better && <><dt>Better when</dt><dd>{metric.better === 'up' ? 'Higher' : 'Lower'}</dd></>}
        {metric.unit === 'money' && <><dt>Currencies</dt><dd>Shown per currency. Amounts in different currencies are never added together, and LeadFlow doesn’t convert them.</dd></>}
        {metric.estimated && <><dt>Estimate</dt><dd>Based on minutes per run that your team entered, not measured.</dd></>}
        {metric.restricted && <><dt>Who sees it</dt><dd>Workspace owners and admins.</dd></>}
        {!metric.available && <><dt>Status</dt><dd>Not available: {metric.reason}</dd></>}
      </dl>
      {metric.limitations.length > 0 && <><h3>Limitations</h3><ul>{metric.limitations.map(item => <li key={item}>{item}</li>)}</ul></>}
    </div>
    <div className="modal-actions"><button type="button" className="secondary" onClick={onClose}>Close</button></div>
  </Modal>
}

// ---------- Records ----------
const linkLabels: Record<string, string> = { lead: 'Open lead', deal: 'Open deal', client: 'Open client', project: 'Open project', automation: 'Open automations' }
export function RecordsModal({ drill, ctx, onClose, onOpenLink }: { drill: Drill; ctx: Ctx; onClose: () => void; onOpenLink: (link: RecordLink, source: string) => void }) {
  const [page, setPage] = useState(0), [exporting, setExporting] = useState(false), [exportError, setExportError] = useState('')
  const [loaded, setLoaded] = useState<{ request: string; data: RecordsPage } | null>(null), [failed, setFailed] = useState<{ request: string; message: string } | null>(null)
  const query = { metric: drill.metric.id, period: drill.period, filters: drill.filters ?? {}, groupBy: drill.groupBy ?? null, groupKey: drill.groupKey ?? null, interval: drill.interval ?? null, bucket: drill.bucket ?? null }
  const request = JSON.stringify([ctx.workspace, query, page])
  useEffect(() => {
    let active = true
    const [workspace, body, number] = JSON.parse(request) as [string, typeof query, number]
    loadRecords(workspace, { ...body, page: number, pageSize: 25 }).then(value => { if (active) setLoaded({ request, data: value }) })
      .catch(cause => { if (active) setFailed({ request, message: errorText(cause) }) })
    return () => { active = false }
  }, [request])
  const data = loaded?.data ?? null, error = exportError || (failed?.request === request ? failed.message : ''), busy = loaded?.request !== request && !error
  const exportAll = async () => {
    setExporting(true); setExportError('')
    try {
      // Up to 2,000 records, 100 at a time.
      const pages: RecordsPage[] = []
      for (let p = 0; p < 20; p++) {
        const next = await loadRecords(ctx.workspace, { ...query, page: p, pageSize: 100 })
        pages.push(next)
        if ((p + 1) * 100 >= next.total) break
      }
      if (pages.length) downloadCsv(`${drill.title.toLowerCase().replace(/[^a-z0-9]+/g, '-').slice(0, 60)}-records.csv`, recordsCsv({ ...pages[0], rows: pages.flatMap(page => page.rows) }))
    } catch (cause) { setExportError(errorText(cause)) } finally { setExporting(false) }
  }
  const cell = (value: string | number | boolean | null | undefined, type: string, row: RecordsPage['rows'][number]) => {
    if (value === null || value === undefined || value === '') return <span className="an-muted">—</span>
    if (type === 'date') return dayLabel(String(value))
    if (type === 'money') return typeof row.values.currency === 'string' && row.values.currency ? money(Number(value), row.values.currency) : String(value)
    if (type === 'number') return formatValue(Number(value), 'number')
    if (typeof value === 'boolean') return value ? 'Yes' : 'No'
    return String(value)
  }
  const period = data?.period
  return <Modal title={drill.title} onClose={onClose} variant="drawer" id="an-records">
    <div className="an-records">
      <p className="an-records-meta">{data?.scope === 'current' ? 'Current state' : period ? rangeLabel(period.from, period.to) : ''}{data ? ` · ${data.total} record${data.total === 1 ? '' : 's'}` : ''}</p>
      <p className="an-records-def"><strong>Counted:</strong> {drill.metric.formula}</p>
      {error && <p className="field-error" role="alert">{error}</p>}
      {!data && !error && <p role="status" className="an-muted">Loading records…</p>}
      {data && (data.rows.length === 0 ? <Empty>No records.</Empty> : <div className={`an-table-wrap${busy ? ' is-busy' : ''}`}><table className="an-table">
        <thead><tr><th scope="col">Record</th>{data.columns.map(column => <th key={column.key} scope="col" className={column.type === 'money' || column.type === 'number' ? 'is-num' : undefined}>{column.label}</th>)}</tr></thead>
        <tbody>{data.rows.map(row => <tr key={row.id}>
          <th scope="row">{row.link.type && row.link.id ? <button type="button" className="text-button" onClick={() => onOpenLink(row.link, drill.metric.source)} title={linkLabels[row.link.type]}>{row.label || 'Untitled'}</button> : row.label}</th>
          {data.columns.map(column => <td key={column.key} className={column.type === 'money' || column.type === 'number' ? 'is-num' : undefined}>{cell(row.values[column.key], column.type, row)}</td>)}
        </tr>)}</tbody>
      </table></div>)}
      {data && data.total > data.pageSize && <div className="an-pager">
        <button type="button" className="secondary" disabled={page === 0 || busy} onClick={() => setPage(page - 1)}>Previous</button>
        <span>{page * data.pageSize + 1}–{Math.min(data.total, (page + 1) * data.pageSize)} of {data.total}</span>
        <button type="button" className="secondary" disabled={(page + 1) * data.pageSize >= data.total || busy} onClick={() => setPage(page + 1)}>Next</button>
      </div>}
    </div>
    <div className="modal-actions">
      {data && data.total > 0 && <button type="button" className="secondary" disabled={exporting} onClick={() => void exportAll()}>{exporting ? 'Exporting…' : `Export CSV${data.total > 2000 ? ' (first 2,000)' : ''}`}</button>}
      <button type="button" className="primary" onClick={onClose}>Done</button>
    </div>
  </Modal>
}

// ---------- Period ----------
/** Period, custom dates and comparison. Custom dates apply together, so a half-typed range never loads. */
export function PeriodControls({ spec, onChange, period, idPrefix }: { spec: PeriodSpec; onChange: (spec: PeriodSpec) => void; period: Period | null; idPrefix: string }) {
  const [from, setFrom] = useState(spec.from ?? period?.from ?? ''), [to, setTo] = useState(spec.to ?? period?.to ?? '')
  const invalid = !from || !to || from > to
  return <div className="an-period-controls">
    <label htmlFor={`${idPrefix}-preset`}>Period</label>
    <select id={`${idPrefix}-preset`} value={spec.preset} onChange={event => {
      const preset = event.target.value as PeriodSpec['preset']
      if (preset === 'custom') { const f = period?.from ?? from, t = period?.to ?? to; setFrom(f); setTo(t); onChange({ preset, from: f, to: t, compare: spec.compare }) }
      else onChange({ preset, compare: spec.compare })
    }}>{presets.map(preset => <option key={preset} value={preset}>{presetLabels[preset]}</option>)}</select>
    {spec.preset === 'custom' && <>
      <label htmlFor={`${idPrefix}-from`} className="sr-only">From</label><input id={`${idPrefix}-from`} type="date" value={from} max={to || undefined} onChange={event => setFrom(event.target.value)} />
      <span aria-hidden="true">–</span>
      <label htmlFor={`${idPrefix}-to`} className="sr-only">To</label><input id={`${idPrefix}-to`} type="date" value={to} min={from || undefined} onChange={event => setTo(event.target.value)} />
      <button type="button" className="secondary" disabled={invalid || (from === spec.from && to === spec.to)} onClick={() => onChange({ ...spec, from, to })}>Apply</button>
    </>}
    <label htmlFor={`${idPrefix}-compare`}>Compare with</label>
    <select id={`${idPrefix}-compare`} value={spec.compare} onChange={event => onChange({ ...spec, compare: event.target.value as PeriodSpec['compare'] })}>
      {compares.map(mode => <option key={mode} value={mode}>{compareLabels[mode]}</option>)}</select>
  </div>
}
export function PeriodText({ period, timezone, generatedAt }: { period: Period | null; timezone: string; generatedAt: string | null }) {
  if (!period) return <p className="an-period-text" role="status">Loading…</p>
  return <p className="an-period-text">
    <span>Showing <strong>{rangeLabel(period.from, period.to)}</strong> ({period.days} day{period.days === 1 ? '' : 's'})</span>
    {period.compare && <span>Compared with {rangeLabel(period.compare.from, period.compare.to)}</span>}
    <span>Dates in {timezone}</span>
    <span className="an-live"><span className="an-live-dot" aria-hidden="true" />Live{generatedAt ? `, calculated ${new Date(generatedAt).toLocaleTimeString(undefined, { hour: 'numeric', minute: '2-digit' })}` : ''}</span>
  </p>
}
