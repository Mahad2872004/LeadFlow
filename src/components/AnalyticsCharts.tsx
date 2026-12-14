import { useEffect, useId, useRef, useState, type KeyboardEvent, type PointerEvent } from 'react'
import { bucketLabel, formatValue, type GroupValue, type Interval, type Point, type Unit } from '../lib/analytics'

// Charts for the Analytics Center, drawn in plain SVG/HTML. Values arrive calculated; these only lay them out.
// Every chart has a table view, keyboard access and a records drill-down. Colours are CSS variables (Analytics.css),
// validated for colour-vision deficiency in light and dark mode; at most three series share a chart.

function useWidth<T extends HTMLElement>() {
  const ref = useRef<T>(null), [width, setWidth] = useState(0)
  useEffect(() => {
    const element = ref.current
    if (!element) return
    setWidth(element.clientWidth)
    if (typeof ResizeObserver === 'undefined') return
    const observer = new ResizeObserver(entries => setWidth(Math.round(entries[0].contentRect.width)))
    observer.observe(element)
    return () => observer.disconnect()
  }, [])
  return [ref, width] as const
}

/** The smallest "nice" step (1, 2, 2.5, 5 × 10ⁿ) that is at least the value; whole numbers for counts. */
function niceStep(raw: number, whole: boolean) {
  if (raw <= 0) return 1
  const exp = 10 ** Math.floor(Math.log10(raw)), f = raw / exp
  const step = (f <= 1 ? 1 : f <= 2 ? 2 : f <= 2.5 ? 2.5 : f <= 5 ? 5 : 10) * exp
  return whole ? Math.max(1, Math.ceil(step)) : step
}

export interface Series { id: string; label: string; unit: Unit; currency: string | null; points: Point[] }

/**
 * A chart over time. Totals per day, week or month (counts, sums) are columns: up to 24px wide, rounded at the value end,
 * 2px apart. Rates and averages are 2px lines, with a light area under a single series. Hover, touch or the arrow keys show
 * every series' value for a period; a click or Enter opens its records.
 */
export function LineChart({ series, interval, label, onSelect, height = 210, columns = false }: { series: Series[]; interval: Interval; label: string; onSelect?: (index: number) => void; height?: number; columns?: boolean }) {
  const [wrap, width] = useWidth<HTMLDivElement>()
  const [active, setActive] = useState<number | null>(null)
  const liveId = useId()
  const buckets = series[0]?.points ?? []
  const n = buckets.length
  const unit = series[0]?.unit ?? 'count'
  const values = series.flatMap(item => item.points.map(point => point.value)).filter((value): value is number => value !== null)
  const max = Math.max(0, ...values), min = Math.min(0, ...values)
  const step = niceStep((max - min) / 4 || 1, unit === 'count')
  const top = Math.ceil(max / step) * step || step, bottom = Math.floor(min / step) * step
  const ticks = Array.from({ length: Math.round((top - bottom) / step) + 1 }, (_, i) => bottom + i * step)
  const left = 58, right = 14, upper = 10, lower = 26
  const innerW = Math.max(width - left - right, 10), innerH = height - upper - lower
  const band = innerW / Math.max(n, 1)
  const x = (i: number) => columns ? left + band * (i + .5) : left + (n <= 1 ? innerW / 2 : i * innerW / (n - 1))
  const columnWidth = Math.max(1, Math.min(24, (band * .72 - 2 * (series.length - 1)) / series.length))
  const groupWidth = columnWidth * series.length + 2 * (series.length - 1)
  /** A column from the baseline to v, rounded (4px) at the value end only. */
  const column = (i: number, k: number, v: number) => {
    const x0 = x(i) - groupWidth / 2 + k * (columnWidth + 2), base = y(Math.max(bottom, 0)), end = y(v), h = Math.abs(base - end)
    const r = Math.min(4, h, columnWidth / 2), up = end <= base
    return up ? `M${x0},${base}V${end + r}Q${x0},${end} ${x0 + r},${end}H${x0 + columnWidth - r}Q${x0 + columnWidth},${end} ${x0 + columnWidth},${end + r}V${base}Z`
      : `M${x0},${base}V${end - r}Q${x0},${end} ${x0 + r},${end}H${x0 + columnWidth - r}Q${x0 + columnWidth},${end} ${x0 + columnWidth},${end - r}V${base}Z`
  }
  const y = (v: number) => upper + innerH - (v - bottom) / (top - bottom || 1) * innerH
  const labelEvery = Math.max(1, Math.ceil(n / Math.max(2, Math.floor(innerW / 86))))
  const single = series.length === 1
  const segments = (points: Point[]) => {
    const out: { i: number; v: number }[][] = []
    let run: { i: number; v: number }[] = []
    points.forEach((point, i) => { if (point.value === null) { if (run.length) out.push(run); run = [] } else run.push({ i, v: point.value }) })
    if (run.length) out.push(run)
    return out
  }
  const pick = (event: PointerEvent<SVGRectElement>) => {
    const box = event.currentTarget.getBoundingClientRect()
    const share = (event.clientX - box.left) / box.width
    const i = n <= 1 ? 0 : columns ? Math.floor(share * n) : Math.round(share * (n - 1))
    setActive(Math.min(n - 1, Math.max(0, i)))
  }
  const keys = (event: KeyboardEvent<HTMLDivElement>) => {
    if (!n) return
    if (event.key === 'ArrowRight' || event.key === 'ArrowLeft') {
      event.preventDefault()
      setActive(current => current === null ? (event.key === 'ArrowRight' ? 0 : n - 1) : Math.min(n - 1, Math.max(0, current + (event.key === 'ArrowRight' ? 1 : -1))))
    } else if ((event.key === 'Enter' || event.key === ' ') && active !== null && onSelect) { event.preventDefault(); onSelect(active) }
    else if (event.key === 'Escape') setActive(null)
  }
  const describe = (i: number) => `${bucketLabel(buckets[i].bucket, interval)}: ${series.map(item => `${series.length > 1 ? item.label + ' ' : ''}${formatValue(item.points[i]?.value ?? null, item.unit, item.currency)}`).join(', ')}`
  const tipLeft = active === null ? 0 : x(active)
  return <div className="an-line" ref={wrap}>
    {series.length > 1 && <ul className="an-legend" aria-label="Series">{series.map((item, index) => <li key={item.id}><span className={`an-swatch${columns ? '' : ' an-line-swatch'} an-c${index + 1}`} aria-hidden="true" />{item.label}</li>)}</ul>}
    <div className="an-plot" tabIndex={0} role="group" aria-label={`${label}. Use the left and right arrow keys to read each ${interval}${onSelect ? ', Enter to see its records' : ''}.`}
      aria-describedby={liveId} onKeyDown={keys} onBlur={() => setActive(null)}>
      {width > 0 && <svg width={width} height={height} aria-hidden="true">
        {ticks.map(tick => <g key={tick}>
          <line x1={left} x2={left + innerW} y1={y(tick)} y2={y(tick)} className={tick === 0 ? 'an-baseline' : 'an-gridline'} />
          <text x={left - 8} y={y(tick)} dy="0.32em" textAnchor="end" className="an-axis">{formatValue(tick, unit, series[0]?.currency, true)}</text>
        </g>)}
        {buckets.map((bucket, i) => (i % labelEvery === 0 || i === n - 1) && (i === n - 1 || n - 1 - i >= labelEvery / 2) &&
          <text key={bucket.bucket} x={x(i)} y={height - 8} textAnchor={n === 1 || columns ? 'middle' : i === 0 ? 'start' : i === n - 1 ? 'end' : 'middle'} className="an-axis">{bucketLabel(bucket.bucket, interval).replace('Week of ', '')}</text>)}
        {active !== null && columns && <rect className="an-band" x={left + band * active} y={upper} width={band} height={innerH} />}
        {columns && series.map((item, index) => <g key={item.id} className={`an-c${index + 1}`}>{item.points.map((point, i) => point.value ? <path key={point.bucket} className="an-column" d={column(i, index, point.value)} /> : null)}</g>)}
        {!columns && series.map((item, index) => segments(item.points).map((run, r) => <g key={`${item.id}:${r}`} className={`an-c${index + 1}`}>
          {single && run.length > 1 && <path className="an-area" d={`M${x(run[0].i)},${y(Math.max(bottom, 0))} ${run.map(p => `L${x(p.i)},${y(p.v)}`).join(' ')} L${x(run[run.length - 1].i)},${y(Math.max(bottom, 0))}Z`} />}
          {run.length > 1 ? <path className="an-stroke" d={run.map((p, k) => `${k ? 'L' : 'M'}${x(p.i)},${y(p.v)}`).join(' ')} />
            : <circle className="an-dot" cx={x(run[0].i)} cy={y(run[0].v)} r={4} />}
        </g>))}
        {active !== null && !columns && <g>
          <line className="an-crosshair" x1={x(active)} x2={x(active)} y1={upper} y2={upper + innerH} />
          {series.map((item, index) => item.points[active]?.value !== null && item.points[active] !== undefined &&
            <circle key={item.id} className={`an-dot an-c${index + 1}`} cx={x(active)} cy={y(item.points[active].value as number)} r={5} />)}
        </g>}
        <rect x={left} y={upper} width={innerW} height={innerH} fill="transparent" className={onSelect ? 'an-hit is-clickable' : 'an-hit'}
          onPointerMove={pick} onPointerDown={pick} onPointerLeave={() => setActive(null)} onClick={() => active !== null && onSelect?.(active)} />
      </svg>}
      {active !== null && buckets[active] && <div className={`an-tip${tipLeft > width * .62 ? ' is-left' : ''}`} style={{ left: tipLeft }} aria-hidden="true">
        <strong>{bucketLabel(buckets[active].bucket, interval)}</strong>
        {series.map((item, index) => <span key={item.id}>{series.length > 1 && <i className={`an-swatch an-c${index + 1}`} />}{series.length > 1 ? `${item.label}: ` : ''}<b>{formatValue(item.points[active]?.value ?? null, item.unit, item.currency)}</b>
          {item.points[active]?.denominator !== null && item.points[active]?.denominator !== undefined && unit === 'percent' && <small> ({item.points[active].numerator} of {item.points[active].denominator})</small>}</span>)}
        {onSelect && <small>Click to see the records</small>}
      </div>}
    </div>
    <p className="sr-only" id={liveId} aria-live="polite">{active !== null && buckets[active] ? describe(active) : ''}</p>
  </div>
}

/** Ranked horizontal bars, one hue: the value printed at the end of each bar, details on hover and in the table view. */
export function BarList({ groups, unit, label, onSelect, share = false, compareLabel }: {
  groups: GroupValue[]; unit: Unit; label: string; onSelect?: (group: GroupValue) => void; share?: boolean; compareLabel?: string
}) {
  const max = Math.max(0, ...groups.map(group => Math.abs(group.value ?? 0)))
  const total = share ? groups.reduce((sum, group) => sum + (group.value ?? 0), 0) : 0
  return <ul className="an-bars" aria-label={label}>{groups.map(group => {
    const value = formatValue(group.value, unit, group.currency)
    const parts = [unit === 'percent' && group.denominator !== null ? `${group.numerator} of ${group.denominator}` : `${group.count} record${group.count === 1 ? '' : 's'}`,
      share && total > 0 && group.value !== null ? `${Math.round(group.value / total * 1000) / 10}% of the groups listed` : '',
      compareLabel && group.compareValue !== undefined ? `${compareLabel}: ${formatValue(group.compareValue, unit, group.currency)}` : ''].filter(Boolean)
    const body = <>
      <span className="an-bar-label">{group.key}</span>
      <span className="an-bar-track"><span className={`an-bar${(group.value ?? 0) < 0 ? ' is-negative' : ''}`} style={{ width: `${max ? Math.abs(group.value ?? 0) / max * 100 : 0}%` }} /></span>
      <span className="an-bar-value">{value}</span>
      <span className="an-bar-more">{parts.join(' · ')}</span>
    </>
    return <li key={`${group.key}:${group.currency ?? ''}`}>{onSelect
      ? <button className="an-bar-row" onClick={() => onSelect(group)} aria-label={`${group.key}: ${value}. ${parts.join('. ')}. Show records.`}>{body}</button>
      : <div className="an-bar-row" aria-label={`${group.key}: ${value}. ${parts.join('. ')}.`}>{body}</div>}</li>
  })}</ul>
}
