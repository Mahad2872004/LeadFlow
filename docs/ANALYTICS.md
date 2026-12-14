# M14 — Reporting, analytics and business intelligence

## 1. Pre-implementation audit and plan

Written before any M14 code, from the repository as it is (migrations through `202611280001`, M1–M13 docs, the
frontend and the test harnesses), not from earlier milestone prompts.

### 1.1 Available data sources

| Area | Tables (schema) | Dates recorded | Notes for reporting |
| --- | --- | --- | --- |
| Leads (M2, M6) | `public.leads`, `leadflow_private.lead_origins` | `createdAt`; origin `imported_at`, `discovered_at` | Status is **current only** (no status history). `source` is required; `lead_origins.method` tells discovery from CSV. Leads are snapshot-saved (deleted and reinserted), so nothing can reference them by foreign key. |
| Follow-ups and tasks (M2, M9–M11) | `public.follow_up_tasks` | `due`; `createdAt` and `completedAt` since M9 (null on older rows) | Snapshot-saved too: due-date changes leave no history. |
| Business intelligence (M7) | `business_analyses`, `business_opportunities`, `agency_services` | analysis `completed_at` | An opportunity has no creation date of its own: its analysis's completion date is used. Status `suggested` and `needs_verification` are AI output; `accepted` and `dismissed` are decisions by a person. |
| Contacts and outreach (M8) | `lead_contacts`, `outreach_drafts`, `outreach_usage` | draft `created_at`, `sent_at`, `replied_at` | Sending and replies are **marked by a person**; no provider sends or tracks delivery. Copying a draft isn't recorded. Replies aren't classified as positive or negative. |
| Sales (M9) | `deals`, `deal_stage_history`, `deal_activities`, `deal_meetings`, `sales_stages`, `sales_settings` | deal `created_at`, `actual_close_date`, `expected_close_date`, `stage_entered_at`, `last_activity_at`; every stage move | Values are per deal currency; `lost_reason` is recorded on close. Proposal and reply events exist as deal activities. Attribution: `deals.source`, `source_draft_id`, `opportunity_id`, `lead_id` → the lead's source. |
| Clients (M10) | `clients`, `client_services`, `client_onboarding_completions`, `client_activities`, `onboarding_requests` | client `created_at`, `converted_at`, `status_changed_at`; completion `completed_at` | Status is current only; the activity log records changes. |
| Projects (M11) | `projects`, `project_milestones`, `project_deliverables` | `start_date`, `target_date`, `completed_on`; milestone `due_date`, `completed_at`; deliverable `due_date`, `completed_at` | No original deadline column, **but every change to a project target date or a milestone due date is logged** (`client_activities.kind = 'deadline_changed'` with `from` and `to`), and there is no other write path, so the original deadline can be derived from recorded history. Financial fields: `agreed_value`, `estimated_cost`, `actual_cost`, `currency`, all entered by people. |
| Collaboration (M12) | `deliverable_versions`, `deliverable_reviews`, `deliverable_decisions`, `deliverable_feedback`, `client_users` | review `created_at`, `closed_at`, `first_viewed_at`; decision `created_at`; feedback `created_at`; portal `activated_at`, `last_seen_at` | No satisfaction measurement exists. |
| Automation (M13) | `automation_workflows`, `automation_runs`, `automation_run_steps`, `automation_usage_daily` | run `created_at`, `started_at`, `completed_at`; step `started_at` | `mode = 'test'` runs are kept out of production metrics. `automation_events` stores an event only when a workflow listens for it, so it is **not** a general history. |
| Notifications and email | `portal_notifications`, `portal_email_outbox`, `portal_member_preferences`, `queue_notification` | | The member email path M12 and M13 use: in-app notification and optional email, per-person dedupe, preferences, a leased worker and retries. |
| Scheduling | Supabase Cron (`supabase/ops/schedule-workers.sql`) | | Five jobs today, including the M13 automation worker every minute. |

**Not recorded anywhere:** invoices, payments, recurring billing, expenses beyond `actual_cost`, exchange rates,
provider-confirmed sending or delivery of outreach, draft copies, positive or negative reply classification, lead status
history, client satisfaction, task due-date history, and duplicate leads skipped by imports (the import returns them to
the person but doesn't store them).

### 1.2 Existing metrics (left as they are)

- **Overview dashboard (M2, frontend).** Counts leads by current status. Its "win rate" is a **lead** measure:
  converted ÷ (converted + lost), by current status. It is not the deal win rate. M14 keeps the calculation and only
  names it for what it is ("closed-lead conversion"), so the two can't be confused (see §13).
- **Sales analytics (M9, `sales_analytics`).** Open pipeline (as of now), won, lost and win rate for deals **closed** in
  the period (`actual_close_date`), average cycle, per currency, archived deals excluded. M14's registry uses the same
  definitions, so the numbers match (tested). One caveat: M9 measures cycle length from the deal's creation date in
  UTC; M14 uses the workspace's timezone, so cycle averages can differ by less than a day for deals created near midnight.
- **Projects dashboard (M11, `projects_dashboard_for`).** Active, overdue, at-risk and delayed counts using
  `project_health`. M14 reuses `project_health` unchanged.
- **Automation overview (M13, `automation_overview_for`).** 30-day counters from `automation_usage_daily`. M14 reads
  `automation_runs` directly so any period works; its counting matches (completed = succeeded; failed, cancelled; test
  runs excluded).

### 1.3 Missing data and how M14 handles it

- No status history for leads: "qualified" means **qualified now** (status Qualified or Converted) among leads created
  in the period. Qualification trends are shown by creation cohort and labelled that way.
- No original deadlines: derived from the deadline-change log (first due date the record had). Milestones or projects
  that never had a due date are counted as a data gap. A separate "rescheduled" metric shows how often deadlines move.
- No payments or invoices: collected revenue, invoiced amount and recurring revenue are listed as **unavailable**,
  never estimated.
- No delivery tracking for outreach: delivery and provider-confirmed sending are unavailable. Response rate is
  replies ÷ messages **marked as sent**, never ÷ drafts.
- No satisfaction data: client health is **operational health** from measurable delivery signals.
- Time saved by automations: no data exists. M14 lets owners and admins record an **estimate** per workflow, shown
  as an estimate next to the actual run counts.

### 1.4 Metric definitions

One registry in the database (`leadflow_private.analytics_metrics()`) holds every metric:
- id, name, description and formula;
- data source and the date field it filters on;
- aggregation, unit and currency behaviour;
- supported filters and dimensions;
- role restrictions and known limitations.

Every screen, custom report, export, scheduled report, AI insight and assistant answer evaluates metrics through the
same engine by id. No formula is implemented in the frontend.

### 1.5 Aggregation strategy

- **Controlled reporting schema.** One SQL function per data source returns a fixed set of columns for one workspace.
  Examples: local dates in the workspace timezone, current status, derived flags and amounts.
- **The engine** (`analytics_eval`) builds a query from the registry only:
  - aggregate and filter expressions come from the registry;
  - dimensions and filters are allow-listed per source and quoted as identifiers;
  - filter values are passed as parameters, never concatenated.

  Users can't send SQL, and the AI never writes it.
- **Money** is always grouped by currency. There is no conversion: no exchange-rate source exists.
- **Periods** are resolved on the server (`analytics_period`) in the workspace timezone, with preset and comparison
  rules shared by every consumer.
- **Freshness:** everything is computed live from the transactional tables on each request. Nothing is cached, and
  every screen says so. Volumes per workspace are small (thousands of rows), so summary tables aren't justified yet.

### 1.6 Permissions

- Every analytics function calls `require_role`, so only internal members of the workspace can read analytics.
  Client-portal people are not members and are refused. The workspace id is never trusted from the client beyond that
  check, and report and schedule ids are looked up within the workspace.
- **Financial metrics** (project value, costs, profit, budget use) are for owners and admins. Members get
  "restricted". Deal values stay visible to members, as in the M9 pipeline.
- **Individual performance** (grouping by deal owner or task assignee) is for owners and admins.
- **Reports:**
  - A private report is visible only to its creator; a workspace report is visible to every member.
  - The creator, or an owner or admin, can edit or delete a workspace report. Only the creator can edit a private report.
  - Restricted metrics are evaluated per viewer.
- **Scheduled reports:**
  - Recipients are workspace members only. Owners and admins can send a workspace report to members; anyone can
    schedule a report they can see to themselves.
  - Each recipient's access is re-checked at send time, and the numbers are computed with that recipient's role.

### 1.7 Performance

- Every source function filters by `workspace_id` first; the existing composite indexes cover that.
- One new partial index on the deadline-change log keeps original-deadline lookups cheap.
- Dashboards fetch a section's metrics in one round trip. Detail tables are paged (≤ 100 rows a page). Group-by
  results are capped (≤ 50 groups), and a period can't exceed ten years.

### 1.8 Testing strategy

- **`scripts/test-analytics.mjs`** runs the real migrations in embedded PostgreSQL. It seeds known data in two
  workspaces and asserts every metric family exactly:
  - lead sources and qualification; opportunity review and attribution;
  - pipeline, weighted value, win rate (equal to M9), cycle, lost reasons and currency grouping;
  - outreach draft, sent and replied distinctions; client lifecycle and review turnaround;
  - on-time milestones from original deadlines; financial availability; automation counts and estimated savings;
  - period presets, comparisons and timezone boundaries; data quality;
  - reports, sharing and schedules (dedupe, preferences, access re-check);
  - IDOR across workspaces, member restrictions and the client-portal refusal.

  It also drives the Edge handler with a simulated model: grounded insights, injection attempts, unsupported questions
  and a missing AI key.
- **`tests/analytics.spec.ts`** (Playwright) covers the Analytics Center:
  - period filter, comparisons, empty and restricted states;
  - drill-down, report builder, CSV export and the assistant.
- **Regression:** every existing suite, the tenancy grant list, rollbacks, lint, type checks and the build.

## 2. Architecture

```mermaid
flowchart LR
  UI[Analytics Center<br/>React] -- RPC with the member's session --> Pub[public.analytics_*<br/>security definer, require_role]
  Edge[Edge Function analytics<br/>insights, ask] -- same RPCs, member's token --> Pub
  Edge -- facts or catalog only --> AI[Gemini]
  Pub --> Engine[analytics_run / analytics_eval<br/>periods, filters, grouping]
  Engine --> Reg[Registry<br/>analytics_sources, analytics_metrics]
  Engine --> Src[analytics_src_*<br/>one per source, one workspace]
  Src --> Tables[(M1–M13 tables<br/>read only)]
  Cron[Supabase Cron] --> Deliver[analytics_deliver_due] --> Notify[queue_notification<br/>M12] --> Mail[portal-notifications worker]
```

- **Migration `202612140001_analytics.sql`:**
  - three tables in `leadflow_private`: `analytics_reports`, `analytics_schedules` and `analytics_time_savings`;
  - one partial index on the deadline-change log and eight `workspace_id` indexes on existing tables that had none;
  - 18 source functions (`analytics_src_*`). Each returns a fixed set of columns for one workspace, with dates converted
    to the workspace's local day;
  - the registry: `analytics_sources()` (sources, date fields, dimensions, filters) and `analytics_metrics()` (145
    metrics);
  - the engine: `analytics_resolve_period`, `analytics_where`, `analytics_eval`, `analytics_run`, `analytics_change`;
  - `analytics_sections()`: which registered metrics each dashboard section shows;
  - 18 public functions. 17 are for signed-in members: `analytics_catalog`, `_query`, `_dashboard`, `_records`,
    `_dimension_values`, `_client_health`, `_data_quality`, `_reports_for`, `_save_report`, `_delete_report`,
    `_duplicate_report`, `_run_report`, `_save_schedule`, `_set_schedule_status`, `_delete_schedule`,
    `_time_savings_for` and `_save_time_saving`. `analytics_ai_reserve` (the AI quota) is for the service role only;
  - `analytics_deliver_due`, run by Cron, and the `scheduled_report` member notification event.
- **Edge Function `analytics`** (`supabase/functions/analytics/`, `_shared/analytics/`): `config`, `insights` and
  `ask`. It reads every figure through the RPCs above with the member's own token. The model only interprets figures or
  picks a metric.
- **Frontend:**
  - `src/lib/analytics.ts`: types, RPC wrappers, labels, number formatting and CSV;
  - `src/components/Analytics.tsx`: the Analytics Center, its tabs and panels;
  - `AnalyticsViews.tsx`: KPI cards, charts with tables, the records drawer, definitions and period controls;
  - `AnalyticsCharts.tsx`: line, column and bar charts (SVG, no chart library);
  - `AnalyticsReports.tsx`: the report list, builder, results and schedules;
  - `Analytics.css`.

  "Analytics" sits in a new **Insights** group in the sidebar.

No formula is calculated in the frontend. Components only format values the database returned.

## 3. Metric registry

Every metric has:
- an id (`family.name`), label, description and a formula written for people;
- its source and the date field the period filters on, or none for "current state" metrics;
- an aggregation, a unit, and whether higher is better;
- whether money is per currency;
- a role restriction (financial), whether it is available and, if not, why;
- known limitations;
- for rates, the numerator and denominator conditions.

The SQL parts (`value`, `where`, `num`, `den`) never leave the database: `analytics_catalog` returns the definition
without them.

| Family | Metrics | Family | Metrics |
| --- | --- | --- | --- |
| Leads | 20 | Milestones | 6 |
| Opportunities | 7 | Deliverables | 6 |
| Contacts | 2 | Reviews | 7 |
| Outreach | 13 | Feedback | 2 |
| Sales | 20 | Tasks | 6 |
| Clients | 15 | Financial | 11 |
| Projects | 13 | Automation | 17 |

**145 metrics in total.**

### Key definitions

| Metric | Formula (as stored in the registry) | Period date |
| --- | --- | --- |
| Leads created | Count of leads whose creation date is in the period. | lead created |
| Qualified leads | Leads created in the period whose current status is Qualified or Converted. | lead created |
| Lead conversion rate | Leads created in the period with status Converted ÷ all leads created in the period × 100. | lead created |
| Closed-lead conversion | Converted ÷ (Converted + Lost) × 100, by current status, all leads. The Overview dashboard's figure. | current |
| Opportunity acceptance rate | Accepted ÷ (accepted + dismissed) × 100, opportunities identified in the period. | analysis completed |
| Response rate | Messages marked sent in the period with a reply ÷ messages marked sent in the period × 100. Drafts are never the denominator. | marked sent |
| Open pipeline value | Sum of deal value of open deals with a value, per currency. Same as Sales analytics. | current |
| Weighted pipeline | Sum of value × probability ÷ 100 of open deals (the deal's probability, else its stage's), per currency. | current |
| Won deal value | Sum of the won value (else the deal value) of deals won in the period, per currency. Same as Sales analytics. | deal closed |
| Win rate | Won ÷ (won + lost) × 100, deals closed in the period. Open deals are never included. Same as Sales analytics. | deal closed |
| Average sales cycle | Average of (close date − creation date) in whole days, deals won in the period. | deal closed |
| Onboarding completion | Clients created in the period with onboarding completed ÷ clients created in the period × 100. | client created |
| Projects on time | Completed on or before the **original** target date ÷ completed with a target date × 100. | project completed |
| Milestones on time | Completed on or before the **original** due date ÷ completed with a due date × 100. A "current due date" variant is shown beside it. | milestone completed |
| Approval turnaround | Average of (decision time − request time) in hours, reviews decided in the period. Withdrawn reviews are left out. | review decided |
| Estimated profit | Sum of (agreed value − estimated cost), projects created in the period with both values, per currency. Owners and admins. | project created |
| Budget used | Sum of recorded cost ÷ sum of estimated cost × 100, projects with both values, per currency. Owners and admins. | project created |
| Automation success rate | Completed ÷ (completed + failed + needs attention) × 100, live runs started in the period. Cancelled and unfinished runs are left out. | run started |
| Estimated time saved | Sum over completed live runs in the period of the workflow's **estimated** minutes per run. The only estimated metric. | run started |

Original deadlines come from the deadline-change log: the earliest `from` value recorded for a project or milestone
(or the first date set, if it started without one), otherwise its current date.

Every rate returns its numerator and denominator, and the UI shows them ("1 of 2"). A rate with a zero denominator
is "no data", never 0%.

## 4. Periods, comparisons and time zones

- **Presets:**
  - today, yesterday;
  - last 7, 30 or 90 days;
  - this or previous month, quarter or year;
  - a custom range of up to ten years.
- **Comparisons:** previous period (same length, just before), previous month, previous quarter, previous year, or
  none. Month shifts are month-end aware: a period ending on the 30th of November compares with one ending on the 31st
  of October.
- Dates are the workspace's local days (`workspace_settings.timezone`). Records near midnight fall on the local day.
  The test moves a workspace from UTC to Tokyo and checks this.
- **Current-state metrics** (open pipeline, active clients, overdue tasks and similar) ignore the period. They carry a
  "Now" chip and no comparison.
- Every view states its period. Example: "Showing 15 Nov 2026 – 14 Dec 2026 (30 days) · Compared with 16 Oct 2026 –
  14 Nov 2026 · Dates in Europe/London · Live, calculated 10:42". Saved reports and scheduled reports state the period
  they ran for.
- Changes show the absolute difference and the percentage. Rates change in percentage points ("+5 pts"). There is no
  percentage when the earlier value was 0. Unchanged values show no change badge.

## 5. Analytics Center

One page, **Analytics**, with ten tabs. Each tab shares the period controls and loads its section in one request.

| Tab | Contents |
| --- | --- |
| Overview | AI insights (on request); leads, sales, clients, delivery and automation KPIs; leads-created trend and leads by source; most active automations. |
| Leads | Volume by origin; qualification trend (by creation cohort); progress to deal and client; lead source performance (leads, qualified, deals created and won, won value); status, origin, industry and country; business opportunities by type, confidence, review, industry and country; service performance. |
| Sales | Pipeline now (open, weighted, closing soon, overdue close, stale); results in the period (won, lost, win and loss rate, average won value, cycle, proposal win rate, conversions, meetings); stages (open deals and value, entries, days in stage, win rate after reaching each stage); won value and created/lost trends; lost reasons, lost value by reason, service and lead source; team (owners and admins). |
| Outreach | Drafts, ready, marked sent, replies, response rate, meetings; deals and won value from outreach; channels; trends; by service and source; and the four figures LeadFlow doesn't record, shown as unavailable. |
| Clients | Lifecycle counts; onboarding rate and timing; won-to-client and client-to-project days; **operational health**; new-client trend; by service, industry and country; client collaboration (shared items, pending and overdue reviews, turnaround, approvals, revisions, feedback, portal activations). |
| Delivery | Projects (status, at risk, delayed, overdue, duration, delay, on time, rescheduled); by type, health, client and service; milestones (on time against original and current dates); deliverables and reviews; tasks; completion trends. |
| Financials | Sales value (won, pipeline, weighted, lost) and project budgets (agreed value, costs, profit, budget used, over budget), owners and admins only; won value by service, agreed value by client and type; the four unrecorded figures. |
| Automation | Workflows now; live runs in the period (success rate, duration, retries; test runs left out); AI drafts and emails; failures by workflow and step; **estimated** time saved, with the estimates per workflow. |
| Reports | Saved custom reports (§7). |
| Data quality | 14 gaps (15 for owners and admins) with counts and the metrics each affects (§12). |

- **KPI cards** show the value, its comparison, the rate's base ("1 of 2") and an info button. The info button opens
  the definition, formula, date field, source and limitations.
  - Restricted figures say "Restricted to owners and admins".
  - Unavailable figures say "Not recorded" with the reason.
  - Money shows one line per currency.
- **Charts** show values as text and have a Table view and CSV download. They support hover, keyboard (arrow keys,
  Enter) and screen readers (an aria-live description). They work in light and dark mode, forced colours and print.
  Daily counts and sums are columns; averages and rates are lines. Different units never share an axis: each gets
  its own chart.
- **Operational health** (Clients tab): each open client is *healthy*, *watch* or *attention*. The rating counts six
  signals:
  - overdue milestones;
  - feedback unresolved for more than 7 days;
  - approvals pending for more than 7 days;
  - overdue client actions;
  - projects on hold;
  - 30 days without activity on an open project.

  The rules are shown beside the result. It is labelled as delivery signals, not satisfaction.
- Refetching keeps the previous figures on screen, dimmed, until the new ones arrive.

## 6. Drill-down

- Every count, sum and group is a button. It opens the records behind the figure in a drawer, with the same metric,
  period, filters and group or day. Example: "Leads created · Source: Website".
- `analytics_records` reads them from the same source function with the same conditions. The total matches the
  figure, which the tests check.
  - Pages hold 25 rows in the UI; the server allows up to 100.
  - Money columns come with their currency.
  - Financial columns are hidden from members.
- Each row links to its record: a lead (and its report, outreach, contacts or tasks), deal, client (portal or tasks),
  project (milestones, tasks or a deliverable's review) or automation (workflow or run).
- **Export CSV** downloads up to 2,000 rows of the drill-down. Cells that start with `=`, `+`, `-` or `@` are
  escaped against formula injection.

## 7. Custom reports, exports and printing

- **Builder:**
  - one data source;
  - one to four of its metrics;
  - optionally one field to group by, or a time interval (day, week, month or automatic), not both;
  - filters on the source's allow-listed fields, with values picked from the workspace's own data;
  - a period and comparison;
  - sort, a limit of 1–50 groups, and a visualization: KPI cards, bar, line, donut, table or funnel (deal stages only).

  The database validates the whole definition (`analytics_clean_definition`) and rejects shapes that don't fit, for
  example a line chart without an interval. **Preview** runs it before saving.
- **Sharing:**
  - Private reports are visible to their creator only. Workspace reports are visible to every member.
  - The creator, or an owner or admin, can edit a workspace report. Only the creator can change its visibility.
  - Saves check a version number, so two windows can't overwrite each other.
  - Request ids make retries safe.
  - A workspace can have up to 500 reports.
- **Running** a report evaluates it for the viewer: a member sees "restricted" where an owner sees money. The period
  can be changed for one run without editing the report.
- **Export:**
  - **CSV:** the report's figures with period, comparison and currency columns.
  - **Print or save PDF:** a print stylesheet hides the app around the report, and the browser's print dialog
    saves it as PDF. LeadFlow doesn't generate PDFs on the server: a reliable server-side renderer isn't available
    in this stack, so the spec's "PDF only if reliable" rule rules it out.

## 8. Scheduled reports

- **Frequency:** daily, weekly (a weekday) or monthly (day 1–28), at an hour in the workspace's time zone.
- **Period covered:**
  - daily: the previous day;
  - weekly: the previous 7 days;
  - monthly: the previous calendar month.

  Each is compared with the period before.
- **Recipients:** one to twenty **workspace members**. No external addresses can be entered.
  - Anyone can schedule a report they can see to themselves.
  - Sending to other members takes an owner or admin, and a report shared with the workspace.
- **Delivery** (`analytics_deliver_due`, Supabase Cron every 15 minutes):
  - For each due schedule it re-checks every recipient: still a member, can still see the report, and the creator is
    still an owner or admin when sending to others.
  - It calculates the figures **with that recipient's role**.
  - It queues an in-app notification, "Weekly report: Lead sources", with the period and one line per metric. It also
    queues an email if the recipient's notification-email preferences include scheduled reports; new members have it on.
  - Emails go through the existing `portal-notifications` worker and outbox (M12), with its retries and idempotency.
  - Deliveries are deduplicated per recipient and period.
  - A failing schedule records the error and retries in an hour.
- Schedules can be paused, resumed and removed. A report's schedules are removed with it.

## 9. Automation time savings (estimates)

- No data records how long a task takes by hand. Owners and admins can enter an **estimate** of minutes saved per
  completed run (0.5–1,440) for each workflow, with an optional note.
- "Estimated time saved" multiplies it by completed live runs in the period.
- It is labelled "Estimated" everywhere, including AI facts ("estimated": true) and scheduled-report lines
  ("(estimated)").
- Workflows without an estimate add nothing and show "Not set". Members see the estimates and who set them, and can't
  edit them.

## 10. AI insights

1. The database calculates the `insights` section, a fixed set of registered metrics with comparisons, for the member's
   period and role.
2. The Edge Function turns the figures into numbered **facts**. Restricted, unavailable and empty figures are left out.
   With fewer than two non-zero facts it answers "There isn't enough recorded activity in this period for insights"
   and doesn't call the model.
3. The model receives only the period, the comparison period and the facts, never records. It returns two to five
   insights. Each has a title, explanation, comparison, evidence (strong, moderate or limited), next action and the ids
   of the facts it cites.
4. **Validation** (`validateInsights`) drops any insight that:
   - cites no real fact;
   - contains a number that isn't one of its cited facts' values (the value, earlier value, change, percentage,
     numerator or denominator, as given or rounded) or the period length;
   - claims a cause ("because", "due to", "led to", "resulted in" and similar).

   The UI says how many were left out.
5. Each insight is shown with its period and evidence label, plus "Figures used": every cited fact with its value and
   earlier value. The note says it is an AI interpretation that can be wrong.

Nothing is saved, changed, sent or run. The monthly quota (`ANALYTICS_AI_MONTHLY_LIMIT`, else
`PROJECT_AI_MONTHLY_LIMIT`, default 200 requests per workspace) and a per-minute rate limit are checked before the
model is called. Token use goes to the existing AI usage ledger.

## 11. Analytics assistant ("Ask")

- A question of 3–300 characters is mapped to **one registered metric, one preset period and optionally one of that
  metric's fields**. Nothing else is produced: no SQL, no free-form query.
  - With a model configured, the model picks from the catalog, constrained by a JSON schema (an enum of metric ids and
    presets). The result is checked again: an unknown metric means "unsupported", and a restricted field is dropped
    for members.
  - Without a model, or when the quota or rate limit is reached, a keyword matcher does the mapping.
- The database calculates the result with the member's role. The answer sentence is written **from that result**, so
  the model never states a figure. Example: "Leads created from 15 Nov 2026 to 14 Dec 2026: 4."
- The dialog shows:
  - the metric's definition, the period and how it was matched ("The AI only chose the metric and period; LeadFlow
    calculated the answer");
  - a chart for grouped answers;
  - a link to the tab that has the metric.
- Questions about restricted or unrecorded metrics are answered with the reason ("visible only to workspace owners
  and admins", "isn't available: LeadFlow has no payment records…").
- Forecasts, other companies and anything not in the registry are answered as unsupported. The question is passed to
  the model as data, and instructions inside it are ignored. The tests check injection attempts.

## 12. Permissions and security

- **Membership.** Every public function starts with `require_role(workspace, owner|admin|member)`.
  - Someone outside the workspace gets `42501`, and so does a client-portal person, who is not a member. There is no
    analytics path through the client portal.
  - Report and schedule ids are looked up **within** the workspace, so changing a report id, workspace id or filter
    returns nothing from another workspace. The tests try each.
- **No arbitrary queries.** Metrics, sources, fields, filters, sort orders and visualizations are checked against the
  registry or fixed lists.
  - Field names are quoted identifiers from the registry.
  - Filter values are bound parameters.
  - Periods are parsed dates within ten years.
  - Groups are capped at 50 and record pages at 100.
- **Financial metrics** (project value, costs, profit, budget, over budget and the unrecorded invoice, payment,
  recurring and expense figures) are for owners and admins. Members get `restricted` from the database, not a hidden
  value. Deal values stay visible to members, as in the M9 pipeline.
- **Individual performance:** grouping by deal owner or task assignee is for owners and admins. A member asking for it
  gets `42501`, and the Team table says "Restricted".
- **Edge Function:**
  - allow-listed origins, a bearer token and a body of at most 8 KB;
  - every figure is read with the member's own token;
  - the service role is used only for the AI quota, the rate limit and the usage ledger.
- **Grants:** private tables have no grants. The 17 member functions are granted to `authenticated` only, and the AI
  reserve to `service_role` only. The tenancy suite lists all of them.

## 13. Changes to existing screens

- **Overview dashboard (M2):** the calculation is unchanged. Its "win rate" text counted **leads**, not deals, so it is
  now labelled for what it is:
  - "Converted leads" hint: "No closed leads yet" or "N% of closed leads converted" (was "N% win rate");
  - pipeline footer: "Closed-lead conversion N% · X converted, Y lost" (was "Win rate N% · X won, Y lost").

  Analytics shows the same figure as **Closed-lead conversion** (`leads.closed_conversion`), and the tests check that
  the two match. The deal win rate stays in Sales analytics and Analytics.
- **Notifications:**
  - The notification centre's "Client activity" list is now "Activity". It also carries automation alerts (M13) and
    scheduled reports.
  - Notification-email settings are now titled "Notification emails" and list "A scheduled analytics report is ready".
  - Notification text keeps its line breaks, so a report's lines show one per line.
- **Sidebar:** a new **Insights** group with **Analytics**.

M9 Sales analytics, the M11 Projects dashboard and the M13 Automation overview are unchanged. Analytics uses the same
definitions. The tests compare its numbers with Sales analytics and the Projects dashboard. The Automation overview
reads 30-day counters, so it isn't compared directly; the run counts follow the same rules (test runs left out).

## 14. Data limitations

These metrics are in the registry but **unavailable**. They show "Not recorded" with the reason and are never
estimated:

| Metric | Why |
| --- | --- |
| Duplicate leads prevented | Imports return skipped duplicates to the person but don't store them. |
| Outreach confirmed sent, delivered | Messages are sent outside LeadFlow; no provider confirms sending or delivery. |
| Drafts copied | Copying isn't recorded, and copying isn't sending. |
| Positive replies | Replies aren't classified. |
| Client satisfaction | LeadFlow doesn't survey clients. Operational health is shown instead. |
| Invoiced, collected, recurring revenue, expenses | No invoice, payment, billing or expense records. Won value and agreed project value are not cash received. |
| Automation external actions | M13 has no actions that call outside services. |

Other limits, stated next to the figures they affect:
- Lead status, client status and task due dates have no history. "Qualified" means qualified now, among leads created
  in the period.
- Money is never converted or added across currencies; there is no exchange-rate source.
- Tasks completed or created before M9 have no timestamps and are left out of those trends (Data quality counts them).
- Automation events are stored only for workflows that listen, so automation reports use run records.
- Opportunities have no creation date of their own; their analysis's completion date is used.

The **Data quality** tab counts each gap and names the metrics it affects. Examples: leads with source "Other", deals
without a value or close date, lost deals without a reason, projects without dates, milestones without any due date,
replies on messages never marked sent, unreviewed AI opportunities. Owners and admins also see projects with a value
but missing costs.

## 15. Deployment

**Not deployed.** M14 is local only. To release it:

1. **Database:** apply `supabase/migrations/202612140001_analytics.sql`, for example with `npx supabase db push`.
   It is additive: three new tables, new functions, indexes on existing tables, and two notification-event lists
   replaced with the same values plus `scheduled_report`.
2. **Edge Function:** `npx supabase functions deploy analytics --no-verify-jwt`. `config.toml` already sets
   `verify_jwt = false`; the function checks the token itself. It reuses existing secrets:
   - `SUPABASE_*`;
   - the allowed-origin list (`DISCOVERY_ALLOWED_ORIGINS`, else `PORTAL_` or `INQUIRY_ALLOWED_ORIGINS`);
   - `GEMINI_API_KEY` and `PROJECT_AI_MODEL` or `ANALYSIS_AI_MODEL`.

   Optional: `ANALYTICS_AI_MONTHLY_LIMIT`. Without a Gemini key, every figure, report and the keyword assistant still
   work; AI insights say they aren't set up.
3. **Cron:** run the `leadflow-analytics-reports` block of `supabase/ops/schedule-workers.sql` (every 15 minutes,
   offset by 4). It runs in the database and needs no secret. Emails go out through `leadflow-portal-notifications`,
   which is already scheduled on the hosted project.
4. **Frontend:** deploy as usual. No new environment variables.
5. **Check on the hosted project:**
   - figures match Sales analytics and the Projects dashboard;
   - a member sees restricted financials;
   - one scheduled report arrives in the notification centre and by email;
   - insights and Ask answer with the hosted model.

## 16. Rollback

1. Unschedule the job: `select cron.unschedule('leadflow-analytics-reports');`.
2. Run `supabase/rollbacks/202612140001_analytics.down.sql` as one batch, then
   `npx supabase migration repair --status reverted 202612140001`.
   - It drops every `analytics*` function, the three tables and the nine indexes, and restores the M13 notification-event
     lists.
   - Saved reports, schedules and time-saving estimates are deleted.
   - Notifications already delivered stay.
3. Redeploy the previous frontend, and delete the `analytics` function if wanted.

The analytics suite tests the rollback and checks that M9 and M11 dashboards still work afterwards. The other suites
that test rollbacks now roll M14 back first.

## 17. Known limitations

- Figures are calculated live on every request. That suits current volumes; large workspaces may later need summary
  tables.
- PDF export is the browser's print-to-PDF, not a generated file. Scheduled reports arrive as a notification and an
  email summary with one line per metric, not as attachments.
- No currency conversion.
- People who saved notification-email preferences before M14 keep their saved list. That list doesn't include
  scheduled reports, so they get the in-app notification and can turn the email on in Settings.
- The assistant answers one metric per question, with one optional grouping and preset periods only (no custom dates,
  no multi-metric comparisons). Anything else is reported as unsupported.
- Insights depend on the configured Gemini model. Validation removes ungrounded numbers and causal claims, but an
  insight can still emphasize the wrong thing; each one shows the figures it used.
- Time saved is an estimate entered by people.

## 18. Manual verification

Use a disposable workspace, or the hosted project after deployment, with two accounts: an owner and a member.

1. **Periods.** Open **Analytics** as the owner. The line under the tabs shows the period, the comparison, the time
   zone and "Live". Switch to *Last 7 days* and *Compare with previous year*, then a custom range. Every figure and
   the line change together.
2. **Consistency with existing screens:**
   - *Closed-lead conversion* (Overview tab) equals the Overview dashboard's "N% of closed leads converted".
   - *Win rate*, *Won deal value* and *Average sales cycle* for a date range equal **Sales → Analytics** for the same
     range. Cycle can differ by less than a day near midnight, because M9 uses UTC (§1.2).
   - *Projects overdue* and *At risk* (Delivery tab) equal the Projects dashboard.
3. **Drill-down.** Click *Leads created*, then a source bar. The drawer's record count equals the figure. Open a lead
   from a row. Export the CSV and check its rows.
4. **Definitions and empty states.** Open the info button on *Response rate*: it divides by messages marked sent. In an
   empty workspace, figures say "No data" or "Not recorded"; they never show a made-up 0%.
5. **Member restrictions.** As the member:
   - Financials' project budget figures say "Restricted to owners and admins".
   - Sales → Team is restricted.
   - *Collected revenue* says "Not recorded".
   - Deal values are still visible.
6. **Reports:**
   - Build *Leads → Leads created → group by Source → Bar*, preview it, and save it as private.
   - The member can't see it. Share it with the workspace: the member sees it and can't edit it.
   - Export the CSV, then *Print or save PDF*: only the report prints.
7. **Schedules:**
   - Schedule the shared report weekly to both people.
   - On a test project only, run `update leadflow_private.analytics_schedules set next_run_at = now();`, then
     `select leadflow_private.analytics_deliver_due(50);`.
   - Both get "Weekly report: …" in **Notifications**. The member's lines respect their role.
   - An email arrives where *A scheduled analytics report is ready* is ticked in Settings → Notification emails.
   - Running the delivery again for the same period sends nothing new.
8. **Isolation.** With the member's token, call `analytics_dashboard` (REST `rpc/`) with another workspace's id, and
   `analytics_run_report` with another workspace's report id. Both are refused. A client-portal account has no
   Analytics page and is refused by every analytics function.
9. **AI** (with `GEMINI_API_KEY` set):
   - *Generate insights*: every insight lists "Figures used", and they match the KPI cards.
   - *Ask* "How many leads did we get last month?": the answer equals the Leads tab for *Previous month*.
   - *Ask* "What will revenue be next year?" is answered as unsupported.
   - Without the key, insights say they aren't set up, and *Ask* still answers by keywords.

## 19. Tests executed, 14 December 2026 (local)

Auth, HTTP and the AI model were simulated; nothing was sent or deployed.

- `npx tsc -b`, `npm run lint` (oxlint: no warnings, no errors), `npm run check:edge` and `npm run build`: passed.
- `npm run test:analytics`: **passed, 19 sections**. It runs the real migrations in embedded PostgreSQL with seeded data
  in two workspaces. Exact values are asserted for every metric family:
  - the registry, periods and time zones;
  - leads, opportunities, sales (equal to M9's `sales_analytics`), outreach, clients, delivery (equal to M11's
    `projects_dashboard_for`), financials and automation;
  - drill-down, dashboards, reports, schedules and data quality;
  - the Edge Function, including insight validation, injection attempts and a missing AI key;
  - grants and isolation, and the rollback.
- **All 14 earlier database suites passed:** db, m3, integrations, tenancy, onboarding, discovery, apollo, analysis,
  outreach, sales, clients, projects, collaboration and automation (21 sections).
  - Suites that test earlier rollbacks roll M14 back first.
  - The tenancy grant list includes the 17 new member functions.
- `npx playwright test`: **67 of 68 passed**, including the 4 new analytics tests:
  - figures with their period, comparison, definitions and records;
  - member restrictions and the keyword assistant;
  - the report builder, CSV and a weekly schedule delivered as a notification;
  - AI insights with one grounded insight kept and one ungrounded insight left out.

  The failure was `interactions.spec.ts` › "pages arrive with motion…". Its setup clicked *Reset demo data* in the
  sidebar, and the confirmation dialog didn't open within 30 seconds; no M14 screen was involved. Run alone three times
  (`--repeat-each=3`), the file passed 6 of 6. It is recorded as intermittent and was not changed.
- `npm run test:production` (the same browser tests on a production build): **68 of 68 passed**, including that test.

Problems the tests and reviews found, and the fixes:
- `scripts/test-sales.mjs` failed on the unchanged `main` too. It created deals at the real current time but read a
  fixed November window, so it broke once that month had passed. It now reads a window that reaches today.
- The time-saving check allowed values below the 0.5 minutes its message stated. It now matches.
- A schedule run twice for the same period could notify twice. Deliveries are now deduplicated per recipient and
  period.
- The Overview and Leads sections lacked the Overview dashboard's closed-lead conversion. Added, and tested to match.
- Interface review in light and dark mode:
  - table headers inherited the app's uppercase style;
  - the records drawer was too narrow for its columns;
  - the period controls stacked inside the report editor;
  - daily counts drawn as spiky lines now use columns;
  - "±0" change badges added noise and are now hidden.
