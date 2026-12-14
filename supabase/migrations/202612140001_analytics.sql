-- M14: reporting, analytics and business intelligence. See docs/ANALYTICS.md.
-- A controlled reporting schema over the M1–M13 tables: one function per data source returns a fixed set of columns for
-- one workspace (dates as local dates in the workspace's timezone), a registry defines every metric once, and one engine
-- evaluates metrics by id from the registry only. Nothing here changes how earlier milestones record data.

-- ---------- Tables ----------

-- Saved custom reports. definition is validated by analytics_clean_definition: a source, registered metrics, one
-- dimension or time interval, allow-listed filters, a period and a visualization. private: only the creator sees it.
create table leadflow_private.analytics_reports (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id) on delete cascade,
  owner_id uuid references public.profiles(id) on delete set null,
  request_id uuid,
  name text not null check (length(btrim(name)) between 1 and 120 and name !~ '[[:cntrl:]]'),
  description text not null default '' check (length(description) <= 1000),
  visibility text not null default 'private' check (visibility in ('private','workspace')),
  definition jsonb not null check (jsonb_typeof(definition) = 'object' and octet_length(definition::text) <= 8000),
  version integer not null default 1,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (workspace_id, id),
  unique (workspace_id, request_id)
);
create index analytics_reports_list on leadflow_private.analytics_reports(workspace_id, updated_at desc);

-- A report emailed (and shown in the notification centre) to workspace members on a schedule, through the M12 member
-- notification path (queue_notification and the portal email outbox). One schedule per report and person who set it up.
create table leadflow_private.analytics_schedules (
  id uuid primary key default gen_random_uuid(),
  workspace_id uuid not null references public.workspaces(id) on delete cascade,
  report_id uuid not null,
  created_by uuid references public.profiles(id) on delete set null,
  frequency text not null check (frequency in ('daily','weekly','monthly')),
  -- ISO weekday (1 = Monday) for weekly schedules; day of month (1–28) for monthly ones. Hour is local to the workspace.
  weekday integer check (weekday between 1 and 7),
  month_day integer check (month_day between 1 and 28),
  hour integer not null default 8 check (hour between 0 and 23),
  recipients uuid[] not null check (cardinality(recipients) between 1 and 20),
  status text not null default 'active' check (status in ('active','paused')),
  next_run_at timestamptz not null,
  last_run_at timestamptz,
  last_period text check (length(last_period) <= 40),
  last_sent integer,
  last_error text check (length(last_error) <= 300),
  version integer not null default 1,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  unique (workspace_id, id),
  unique (report_id, created_by),
  check ((frequency = 'weekly') = (weekday is not null)),
  check ((frequency = 'monthly') = (month_day is not null)),
  foreign key (workspace_id, report_id) references leadflow_private.analytics_reports(workspace_id, id) on delete cascade
);
create index analytics_schedules_due on leadflow_private.analytics_schedules(next_run_at) where status = 'active';

-- Owner- or admin-entered estimates of manual minutes a successful run of a workflow replaces. Always shown as an
-- estimate, next to the actual run counts; never derived from runs.
create table leadflow_private.analytics_time_savings (
  workspace_id uuid not null,
  workflow_id uuid not null,
  minutes_per_run numeric(6,1) not null check (minutes_per_run > 0 and minutes_per_run <= 1440),
  note text not null default '' check (length(note) <= 300),
  updated_by uuid references public.profiles(id) on delete set null,
  updated_at timestamptz not null default now(),
  primary key (workspace_id, workflow_id),
  foreign key (workspace_id, workflow_id) references leadflow_private.automation_workflows(workspace_id, id) on delete cascade
);

alter table leadflow_private.analytics_reports enable row level security;
alter table leadflow_private.analytics_schedules enable row level security;
alter table leadflow_private.analytics_time_savings enable row level security;
revoke all on leadflow_private.analytics_reports, leadflow_private.analytics_schedules, leadflow_private.analytics_time_savings from public, anon, authenticated;

-- Workspace-first indexes for sources whose tables were only indexed by parent record.
create index if not exists client_activities_deadlines on leadflow_private.client_activities(workspace_id, entity_type, entity_id, at, id) where kind = 'deadline_changed';
create index if not exists business_opportunities_workspace on leadflow_private.business_opportunities(workspace_id);
create index if not exists outreach_drafts_workspace on leadflow_private.outreach_drafts(workspace_id, created_at);
create index if not exists project_milestones_workspace on leadflow_private.project_milestones(workspace_id);
create index if not exists project_deliverables_workspace on leadflow_private.project_deliverables(workspace_id);
create index if not exists deliverable_reviews_workspace on leadflow_private.deliverable_reviews(workspace_id, created_at);
create index if not exists deliverable_feedback_workspace on leadflow_private.deliverable_feedback(workspace_id, created_at);
create index if not exists automation_run_steps_workspace on leadflow_private.automation_run_steps(workspace_id, started_at);
create index if not exists deal_stage_history_workspace on leadflow_private.deal_stage_history(workspace_id, moved_at);

-- ---------- Helpers ----------

create function leadflow_private.analytics_tz(ws uuid) returns text language sql stable set search_path = '' as $$
  select coalesce((select s.timezone from public.workspace_settings s where s.workspace_id = ws), 'UTC')
$$;

-- A member's display name for owner and assignee breakdowns.
create function leadflow_private.analytics_member_name(member uuid) returns text language sql stable set search_path = '' as $$
  select case when member is null then 'Unassigned' else coalesce((select coalesce(nullif(p.display_name, ''), u.email::text, 'Member')
    from public.profiles p left join auth.users u on u.id = p.id where p.id = member), 'Former member') end
$$;

-- Original deadlines from the deadline-change log (M11 logs every change to a project's target date and a milestone's
-- due date, with from and to, and has no other write path). original: the date before the first logged change, or, when
-- the record had none then, the first date a change set. Records without a logged change keep their current date.
create function leadflow_private.analytics_original_deadlines(ws uuid, entity_kind text) returns table(entity_id text, original date, changed boolean)
language sql stable set search_path = '' as $$
  with c as (select a.entity_id as eid, a.at, a.id as aid,
      case when entity_kind = 'milestone' then a.detail->'from'->>'due' else a.detail->>'from' end as before_value,
      case when entity_kind = 'milestone' then a.detail->'to'->>'due' else a.detail->>'to' end as after_value
    from leadflow_private.client_activities a where a.workspace_id = ws and a.kind = 'deadline_changed' and a.entity_type = entity_kind)
  select c.eid, coalesce((array_agg(c.before_value order by c.at, c.aid))[1], (array_agg(c.after_value order by c.at, c.aid) filter (where c.after_value is not null))[1])::date,
    bool_or(c.before_value is distinct from c.after_value)
  from c group by c.eid
$$;

-- ---------- Data sources ----------
-- Every source returns id, label and a link (type, id, extra) for drill-down, then its reporting columns.

create function leadflow_private.analytics_src_leads(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, created_on date, status text, source text, service text, industry text, country text,
  region text, city text, origin text, provider text, analysis text, qualified boolean, disqualified boolean, converted boolean, closed boolean, has_website boolean,
  has_contacts boolean, has_opportunity boolean, has_deal boolean, has_won_deal boolean, has_client boolean, followup_open boolean, followup_due boolean)
language sql stable set search_path = '' as $$
  with an as (select distinct on (x.lead_id) x.lead_id, x.status from leadflow_private.business_analyses x where x.workspace_id = ws order by x.lead_id, x.created_at desc, x.id),
  op as (select distinct x.lead_id from leadflow_private.business_opportunities x where x.workspace_id = ws and x.status <> 'dismissed'),
  de as (select x.lead_id, bool_or(x.outcome = 'won') as won from leadflow_private.deals x where x.workspace_id = ws and x.archived_at is null group by x.lead_id),
  cl as (select distinct x.lead_id from leadflow_private.clients x where x.workspace_id = ws and x.lead_id is not null),
  ct as (select distinct x.lead_id from leadflow_private.lead_contacts x where x.workspace_id = ws),
  tk as (select x."leadId" as lead_id, bool_or(x.due <= today) as due from public.follow_up_tasks x
    where x.workspace_id = ws and x."leadId" is not null and not x.completed and not x.cancelled group by x."leadId")
  select l.id, coalesce(nullif(l.company, ''), l.name), 'lead', l.id, null::text, (l."createdAt" at time zone tz)::date, l.status, l.source, l.service,
    coalesce(nullif(l.industry, ''), 'Not recorded'), coalesce(nullif(l.country, ''), 'Not recorded'), coalesce(nullif(l.region, ''), 'Not recorded'),
    coalesce(nullif(l.city, ''), 'Not recorded'),
    case o.method when 'discovery' then 'Discovered' when 'csv' then 'Imported (CSV)' else 'Added directly' end, coalesce(o.provider, 'None'),
    case when an.status in ('completed','partial') then 'Analyzed' when an.status in ('failed','cancelled') then 'Analysis failed'
      when an.status is not null then 'Analysis running' when l.website <> '' then 'Awaiting analysis' else 'No website' end,
    l.status in ('Qualified','Converted'), l.status = 'Lost', l.status = 'Converted', l.status in ('Converted','Lost'), l.website <> '', ct.lead_id is not null,
    op.lead_id is not null, de.lead_id is not null, coalesce(de.won, false), cl.lead_id is not null, tk.lead_id is not null, coalesce(tk.due, false)
  from public.leads l
  left join leadflow_private.lead_origins o on o.workspace_id = ws and o.lead_id = l.id
  left join an on an.lead_id = l.id left join op on op.lead_id = l.id left join de on de.lead_id = l.id left join cl on cl.lead_id = l.id
  left join ct on ct.lead_id = l.id left join tk on tk.lead_id = l.id
  where l.workspace_id = ws
$$;

-- Opportunities of each lead's latest finished analysis, plus earlier ones a person acted on (accepted, dismissed or
-- turned into a deal), so re-running an analysis doesn't count the same opportunity twice.
create function leadflow_private.analytics_src_opportunities(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, identified_on date, type text, service text, priority text, confidence text,
  status text, review text, industry text, country text, has_deal boolean, has_won_deal boolean)
language sql stable set search_path = '' as $$
  with latest as (select distinct on (a.lead_id) a.lead_id, a.id from leadflow_private.business_analyses a
      where a.workspace_id = ws and a.status in ('completed','partial') order by a.lead_id, coalesce(a.completed_at, a.created_at) desc, a.id),
  de as (select d.opportunity_id, bool_or(d.outcome = 'won') as won from leadflow_private.deals d
    where d.workspace_id = ws and d.archived_at is null and d.opportunity_id is not null group by d.opportunity_id)
  select o.id::text, o.title, 'lead', o.lead_id, 'report', (coalesce(a.completed_at, a.created_at) at time zone tz)::date, o.opportunity_type,
    coalesce(nullif(o.service_name, ''), 'No matching service'), o.priority, o.confidence, o.status,
    case o.status when 'accepted' then 'Accepted by your team' when 'dismissed' then 'Dismissed by your team'
      when 'needs_verification' then 'AI suggestion: needs verification' else 'AI suggestion, not reviewed' end,
    coalesce(nullif(l.industry, ''), 'Not recorded'), coalesce(nullif(l.country, ''), 'Not recorded'), de.opportunity_id is not null, coalesce(de.won, false)
  from leadflow_private.business_opportunities o
  join leadflow_private.business_analyses a on a.id = o.analysis_id
  left join latest on latest.lead_id = o.lead_id
  left join de on de.opportunity_id = o.id
  left join public.leads l on l.workspace_id = ws and l.id = o.lead_id
  where o.workspace_id = ws and (a.id = latest.id or o.status in ('accepted','dismissed') or de.opportunity_id is not null)
$$;

create function leadflow_private.analytics_src_contacts(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, created_on date, kind text, role text, email_status text, has_email boolean,
  has_phone boolean, has_whatsapp boolean, has_linkedin boolean, industry text)
language sql stable set search_path = '' as $$
  select c.id::text, case when c.kind = 'person' then coalesce(nullif(c.full_name, ''), 'Unnamed contact') else coalesce(nullif(c.label, ''), 'Business contact') end,
    'lead', c.lead_id, 'contacts', (c.created_at at time zone tz)::date, c.kind, c.role, c.email_status, c.email <> '', c.phone <> '', c.whatsapp <> '', c.linkedin_url <> '',
    coalesce(nullif(l.industry, ''), 'Not recorded')
  from leadflow_private.lead_contacts c left join public.leads l on l.workspace_id = ws and l.id = c.lead_id
  where c.workspace_id = ws
$$;

-- Sent and replied are what a person marked (M8 has no sending provider); copying a draft isn't recorded.
create function leadflow_private.analytics_src_outreach(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, created_on date, sent_on date, replied_on date, channel text, angle text,
  status text, step text, service text, lead_source text, grounding text, marked_sent boolean, replied boolean, has_deal boolean, has_won_deal boolean)
language sql stable set search_path = '' as $$
  with de as (select d.source_draft_id, bool_or(d.outcome = 'won') as won from leadflow_private.deals d
    where d.workspace_id = ws and d.archived_at is null and d.source_draft_id is not null group by d.source_draft_id)
  select o.id::text, coalesce(nullif(o.subject, ''), left(o.body, 80)), 'lead', o.lead_id, 'outreach', (o.created_at at time zone tz)::date,
    (o.sent_at at time zone tz)::date, (o.replied_at at time zone tz)::date,
    case o.channel when 'email' then 'Email' when 'whatsapp' then 'WhatsApp' when 'linkedin_connection' then 'LinkedIn connection' else 'LinkedIn message' end,
    o.angle, o.status, case when o.sequence_step = 0 then 'First message' else 'Follow-up ' || o.sequence_step end,
    coalesce(s.name, nullif(o.opportunity_title, ''), 'No service'), coalesce(l.source, 'Lead removed'), o.grounding,
    o.sent_at is not null, o.replied_at is not null, de.source_draft_id is not null, coalesce(de.won, false)
  from leadflow_private.outreach_drafts o
  left join leadflow_private.agency_services s on s.id = o.service_id
  left join public.leads l on l.workspace_id = ws and l.id = o.lead_id
  left join de on de.source_draft_id = o.id
  where o.workspace_id = ws
$$;

-- Deals as M9 counts them: archived deals excluded; won value is the recorded won value, else the deal value.
create function leadflow_private.analytics_src_deals(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, created_on date, closed_on date, expected_close_on date, outcome text, stage text,
  stage_position integer, stage_category text, owner text, deal_source text, lead_source text, service text, lost_reason text, currency text, value numeric,
  won_amount numeric, probability integer, weighted numeric, cycle_days integer, days_in_stage integer, stale boolean, closing_soon boolean, close_overdue boolean,
  had_proposal boolean, has_value boolean, has_contact boolean, has_expected_close boolean, lead_exists boolean)
language sql stable set search_path = '' as $$
  select d.id::text, d.title, 'deal', d.id::text, null::text, (d.created_at at time zone tz)::date, d.actual_close_date, d.expected_close_date, d.outcome, st.name,
    st.position, st.category, leadflow_private.analytics_member_name(d.owner_id),
    case d.source when 'manual' then 'Added manually' when 'lead' then 'From a lead' when 'opportunity' then 'From an opportunity' when 'outreach' then 'From outreach'
      else 'Created on the board' end,
    coalesce(l.source, 'Lead removed'), coalesce(nullif(d.service_name, ''), nullif(d.opportunity_title, ''), 'No service linked'),
    case when d.outcome = 'lost' then coalesce(d.lost_reason, 'No reason recorded') end,
    d.currency, d.value, case when d.outcome = 'won' then coalesce(d.won_value, d.value) end, coalesce(d.probability, st.probability),
    case when d.outcome = 'open' then d.value * coalesce(d.probability, st.probability) / 100.0 end,
    case when d.outcome <> 'open' and d.actual_close_date is not null then greatest(d.actual_close_date - (d.created_at at time zone tz)::date, 0) end,
    case when d.outcome = 'open' then greatest(today - (d.stage_entered_at at time zone tz)::date, 0) end,
    d.outcome = 'open' and d.last_activity_at < now() - interval '14 days',
    d.outcome = 'open' and d.expected_close_date between today and today + 30,
    d.outcome = 'open' and d.expected_close_date < today,
    exists (select 1 from leadflow_private.deal_activities a where a.deal_id = d.id and a.kind = 'proposal_sent'),
    d.value is not null, d.contact_id is not null, d.expected_close_date is not null, l.id is not null
  from leadflow_private.deals d
  join leadflow_private.sales_stages st on st.id = d.stage_id
  left join public.leads l on l.workspace_id = ws and l.id = d.lead_id
  where d.workspace_id = ws and d.archived_at is null
$$;

-- Each stay of a deal in a stage, from the stage history. days is null while the deal is still there.
create function leadflow_private.analytics_src_stage_visits(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, entered_on date, stage text, stage_position integer, category text, days numeric,
  closed boolean, won boolean, deal_id text)
language sql stable set search_path = '' as $$
  select h.id::text, d.title, 'deal', d.id::text, null::text, (h.moved_at at time zone tz)::date, h.to_name, coalesce(st.position, 1000), h.to_category,
    round((extract(epoch from (lead(h.moved_at) over (partition by h.deal_id order by h.moved_at, h.id) - h.moved_at)) / 86400.0)::numeric, 1),
    d.outcome <> 'open', d.outcome = 'won', d.id::text
  from leadflow_private.deal_stage_history h
  join leadflow_private.deals d on d.id = h.deal_id
  left join leadflow_private.sales_stages st on st.id = h.to_stage_id
  where h.workspace_id = ws and d.archived_at is null
$$;

create function leadflow_private.analytics_src_meetings(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, scheduled_on date, status text, deal_source text, from_outreach boolean)
language sql stable set search_path = '' as $$
  select m.id::text, m.title, 'deal', d.id::text, null::text, (m.starts_at at time zone tz)::date, m.status,
    case d.source when 'manual' then 'Added manually' when 'lead' then 'From a lead' when 'opportunity' then 'From an opportunity' when 'outreach' then 'From outreach'
      else 'Created on the board' end, d.source = 'outreach'
  from leadflow_private.deal_meetings m join leadflow_private.deals d on d.id = m.deal_id
  where m.workspace_id = ws and d.archived_at is null
$$;

-- Clients. service: the first confirmed service (else proposed). Lifecycle gaps are whole days in the workspace timezone;
-- a project that started before onboarding finished counts as 0 days.
create function leadflow_private.analytics_src_clients(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, created_on date, status text, industry text, country text, owner text, service text,
  from_deal boolean, onboarded boolean, onboarded_on date, portal_people integer, won_to_client_days integer, days_to_onboard integer, onboard_to_project_days integer)
language sql stable set search_path = '' as $$
  select c.id::text, c.name, 'client', c.id::text, null::text, (c.created_at at time zone tz)::date, c.status, coalesce(nullif(c.industry, ''), 'Not recorded'),
    coalesce(nullif(c.country, ''), 'Not recorded'), leadflow_private.analytics_member_name(c.owner_id),
    coalesce((select s.name from leadflow_private.client_services s where s.client_id = c.id and s.status <> 'removed'
      order by (s.status = 'confirmed') desc, s.position, s.created_at limit 1), 'No service recorded'),
    c.deal_id is not null, oc.id is not null, (oc.completed_at at time zone tz)::date,
    (select count(*)::integer from leadflow_private.client_users u where u.client_id = c.id and u.status = 'active'),
    case when d.outcome = 'won' and d.actual_close_date is not null then greatest((c.created_at at time zone tz)::date - d.actual_close_date, 0) end,
    case when oc.id is not null then greatest((oc.completed_at at time zone tz)::date - (c.created_at at time zone tz)::date, 0) end,
    case when oc.id is not null and fp.first_start is not null then greatest(fp.first_start - (oc.completed_at at time zone tz)::date, 0) end
  from leadflow_private.clients c
  left join leadflow_private.client_onboarding_completions oc on oc.client_id = c.id
  left join leadflow_private.deals d on d.id = c.deal_id
  left join lateral (select min(p.start_date) as first_start from leadflow_private.projects p where p.client_id = c.id and p.status <> 'cancelled') fp on true
  where c.workspace_id = ws
$$;

-- Client people with portal access (M12). No email addresses.
create function leadflow_private.analytics_src_portal_people(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, activated_on date, client text, status text, role text, seen_recently boolean)
language sql stable set search_path = '' as $$
  select u.id::text, coalesce(nullif(u.name, ''), 'Client person'), 'client', u.client_id::text, 'portal', (u.activated_at at time zone tz)::date, c.name, u.status, u.role,
    coalesce(u.last_seen_at > now() - interval '30 days', false)
  from leadflow_private.client_users u join leadflow_private.clients c on c.id = u.client_id
  where u.workspace_id = ws
$$;

-- Projects. original_target_on comes from the deadline-change log; on_time and delay compare the completion date with it.
-- Money columns are the amounts people entered, in the project's currency.
create function leadflow_private.analytics_src_projects(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, created_on date, start_on date, target_on date, original_target_on date,
  completed_on date, status text, health text, type text, client text, priority text, owner text, service text, open boolean, overdue boolean, rescheduled boolean,
  duration_days integer, delay_days integer, on_time boolean, has_dates boolean, currency text, agreed_value numeric, estimated_cost numeric, actual_cost numeric,
  estimated_profit numeric, actual_profit numeric, over_budget boolean)
language sql stable set search_path = '' as $$
  with od as (select * from leadflow_private.analytics_original_deadlines(ws, 'project'))
  select p.id::text, p.name, 'project', p.id::text, null::text, (p.created_at at time zone tz)::date, p.start_date, p.target_date, x.orig, p.completed_on,
    p.status, leadflow_private.project_health(p, today)->>'state', p.project_type, c.name, p.priority, leadflow_private.analytics_member_name(p.owner_id),
    coalesce((select cs.name from leadflow_private.project_services ps join leadflow_private.client_services cs on cs.id = ps.client_service_id
      where ps.project_id = p.id order by cs.position, cs.name limit 1), 'No service linked'),
    p.status not in ('completed','cancelled'), p.status not in ('completed','cancelled') and p.target_date < today, coalesce(od.changed, false),
    case when p.completed_on is not null and p.start_date is not null then p.completed_on - p.start_date end,
    case when p.completed_on is not null and x.orig is not null then p.completed_on - x.orig end,
    case when p.completed_on is not null and x.orig is not null then p.completed_on <= x.orig end,
    p.start_date is not null and p.target_date is not null,
    p.currency, p.agreed_value, p.estimated_cost, p.actual_cost, p.agreed_value - p.estimated_cost, p.agreed_value - p.actual_cost, p.actual_cost > p.estimated_cost
  from leadflow_private.projects p
  join leadflow_private.clients c on c.id = p.client_id
  left join od on od.entity_id = p.id::text
  cross join lateral (select coalesce(od.original, p.target_date) as orig) x
  where p.workspace_id = ws
$$;

create function leadflow_private.analytics_src_milestones(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, project text, client text, created_on date, due_on date, original_due_on date,
  completed_on date, status text, open boolean, overdue boolean, rescheduled boolean, on_time boolean, on_time_current boolean, delay_days integer)
language sql stable set search_path = '' as $$
  with od as (select * from leadflow_private.analytics_original_deadlines(ws, 'milestone'))
  select m.id::text, m.name, 'project', p.id::text, 'milestones', p.name, c.name, (m.created_at at time zone tz)::date, m.due_date, x.orig, x.done, m.status,
    m.status not in ('completed','cancelled') and p.status not in ('completed','cancelled'),
    m.status not in ('completed','cancelled') and p.status not in ('completed','cancelled') and m.due_date < today,
    coalesce(od.changed, false),
    case when x.done is not null and x.orig is not null then x.done <= x.orig end,
    case when x.done is not null and m.due_date is not null then x.done <= m.due_date end,
    case when x.done is not null and x.orig is not null then x.done - x.orig end
  from leadflow_private.project_milestones m
  join leadflow_private.projects p on p.id = m.project_id
  join leadflow_private.clients c on c.id = p.client_id
  left join od on od.entity_id = m.id::text
  cross join lateral (select coalesce(od.original, m.due_date) as orig, (m.completed_at at time zone tz)::date as done) x
  where m.workspace_id = ws
$$;

create function leadflow_private.analytics_src_deliverables(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, project text, client text, created_on date, due_on date, completed_on date,
  status text, review_status text, owner text, overdue boolean, shared boolean, versions integer, revision_requests integer, approved_on date)
language sql stable set search_path = '' as $$
  select dl.id::text, dl.title, 'project', p.id::text, 'deliverable:' || dl.id::text, p.name, c.name, (dl.created_at at time zone tz)::date, dl.due_date,
    (dl.completed_at at time zone tz)::date, dl.status, dl.review_status, leadflow_private.analytics_member_name(dl.owner_id),
    dl.status <> 'completed' and p.status not in ('completed','cancelled') and dl.due_date < today, dl.client_visible,
    (select count(*)::integer from leadflow_private.deliverable_versions v where v.deliverable_id = dl.id and v.published_at is not null),
    (select count(*)::integer from leadflow_private.deliverable_decisions x where x.deliverable_id = dl.id and x.decision = 'changes_requested'),
    (select (max(x.created_at) at time zone tz)::date from leadflow_private.deliverable_decisions x where x.deliverable_id = dl.id and x.decision = 'approved')
  from leadflow_private.project_deliverables dl
  join leadflow_private.projects p on p.id = dl.project_id
  join leadflow_private.clients c on c.id = p.client_id
  where dl.workspace_id = ws
$$;

-- Tasks of every kind (lead, deal, client and project follow-ups). created_on and completed_on are null on tasks saved
-- before M9 recorded them; those tasks are left out of date-filtered counts and reported under data quality.
create function leadflow_private.analytics_src_tasks(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, created_on date, due_on date, completed_on date, state text, work_status text,
  type text, priority text, related text, assignee text, open boolean, overdue boolean, blocked boolean, completed boolean, cancelled boolean, completion_missing boolean)
language sql stable set search_path = '' as $$
  select t.id, left(t.notes, 120),
    case when t."projectId" is not null then 'project' when t."clientId" is not null then 'client' when t."dealId" is not null then 'deal' else 'lead' end,
    coalesce(t."projectId"::text, t."clientId"::text, t."dealId"::text, t."leadId"), 'tasks',
    (t."createdAt" at time zone tz)::date, t.due, (t."completedAt" at time zone tz)::date,
    case when t.completed then 'Completed' when t.cancelled then 'Cancelled' else 'Open' end, t.status, t."taskType", t.priority,
    case when t."projectId" is not null then 'Project' when t."clientId" is not null then 'Client' when t."dealId" is not null then 'Deal' else 'Lead' end,
    leadflow_private.analytics_member_name(t."assigneeId"),
    not t.completed and not t.cancelled, not t.completed and not t.cancelled and t.due < today, not t.completed and not t.cancelled and t.status = 'blocked',
    t.completed, t.cancelled, t.completed and t."completedAt" is null
  from public.follow_up_tasks t
  where t.workspace_id = ws
$$;

-- Client reviews of deliverable versions (M12). Turnaround: request to decision, in hours; withdrawn reviews have none.
create function leadflow_private.analytics_src_reviews(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, project text, client text, requested_on date, closed_on date, status text,
  decision text, open boolean, overdue boolean, viewed boolean, pending_days integer, turnaround_hours numeric, approval_hours numeric)
language sql stable set search_path = '' as $$
  select r.id::text, dl.title || ' · v' || v.number, 'project', p.id::text, 'deliverable:' || dl.id::text, p.name, c.name, (r.created_at at time zone tz)::date,
    (r.closed_at at time zone tz)::date, r.status, coalesce(dd.decision, 'none'), r.status = 'open', r.status = 'open' and r.due_date < today, r.first_viewed_at is not null,
    case when r.status = 'open' then today - (r.created_at at time zone tz)::date end,
    case when r.status in ('approved','changes_requested','rejected') then round((extract(epoch from (r.closed_at - r.created_at)) / 3600.0)::numeric, 1) end,
    case when r.status = 'approved' then round((extract(epoch from (r.closed_at - r.created_at)) / 3600.0)::numeric, 1) end
  from leadflow_private.deliverable_reviews r
  join leadflow_private.project_deliverables dl on dl.id = r.deliverable_id
  join leadflow_private.deliverable_versions v on v.id = r.version_id
  join leadflow_private.projects p on p.id = r.project_id
  join leadflow_private.clients c on c.id = p.client_id
  left join leadflow_private.deliverable_decisions dd on dd.review_id = r.id
  where r.workspace_id = ws
$$;

create function leadflow_private.analytics_src_feedback(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, project text, client text, created_on date, category text, status text, open boolean)
language sql stable set search_path = '' as $$
  select f.id::text, f.title, 'project', p.id::text, 'deliverable:' || f.deliverable_id::text, p.name, c.name, (f.created_at at time zone tz)::date, f.category, f.status,
    f.status in ('open','acknowledged','clarification_requested')
  from leadflow_private.deliverable_feedback f
  join leadflow_private.projects p on p.id = f.project_id
  join leadflow_private.clients c on c.id = p.client_id
  where f.workspace_id = ws
$$;

-- Live automation runs (M13); test runs are left out, as in the Automation Center. failed includes runs that need
-- attention, which M13 also counts as failed.
create function leadflow_private.analytics_src_runs(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, workflow text, trigger text, created_on date, status text, outcome text,
  succeeded boolean, failed boolean, cancelled boolean, finished boolean, duration_seconds numeric, retries integer, error_code text, failed_step text, minutes_estimate numeric)
language sql stable set search_path = '' as $$
  select r.id::text, w.name, 'automation', r.id::text, 'run', w.name, r.trigger_type, (r.created_at at time zone tz)::date, r.status, coalesce(r.outcome, r.status),
    r.status = 'completed', r.status in ('failed','attention'), r.status = 'cancelled', r.status in ('completed','failed','cancelled','attention'),
    case when r.completed_at is not null and r.started_at is not null then round(extract(epoch from (r.completed_at - r.started_at))::numeric, 1) end,
    r.retry_count, coalesce(r.error_code, 'none'),
    coalesce((select coalesce(nullif(s.label, ''), s.action_type, s.node_type) from leadflow_private.automation_run_steps s where s.run_id = r.id and s.status = 'failed'
      order by s.sequence desc limit 1), 'none'),
    ts.minutes_per_run
  from leadflow_private.automation_runs r
  join leadflow_private.automation_workflows w on w.id = r.workflow_id
  left join leadflow_private.analytics_time_savings ts on ts.workspace_id = r.workspace_id and ts.workflow_id = r.workflow_id
  where r.workspace_id = ws and r.mode = 'live'
$$;

create function leadflow_private.analytics_src_steps(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, workflow text, action text, kind text, status text, started_on date, attempt integer,
  error_code text, emailed integer)
language sql stable set search_path = '' as $$
  select s.id::text, coalesce(nullif(s.label, ''), s.action_type, s.node_type), 'automation', r.id::text, 'run', w.name, coalesce(s.action_type, s.node_type), s.node_type,
    s.status, (s.started_at at time zone tz)::date, s.attempt, coalesce(s.error_code, 'none'),
    case when s.output->>'emailed' ~ '^[0-9]{1,6}$' then (s.output->>'emailed')::integer else 0 end
  from leadflow_private.automation_run_steps s
  join leadflow_private.automation_runs r on r.id = s.run_id
  join leadflow_private.automation_workflows w on w.id = r.workflow_id
  where s.workspace_id = ws and r.mode = 'live'
$$;

create function leadflow_private.analytics_src_workflows(ws uuid, today date, tz text)
returns table(id text, label text, link_type text, link_id text, link_extra text, created_on date, status text, trigger text, attention boolean, minutes_estimate numeric)
language sql stable set search_path = '' as $$
  select w.id::text, w.name, 'automation', w.id::text, 'workflow', (w.created_at at time zone tz)::date, w.status, coalesce(w.trigger_type, 'Not published'),
    w.attention_code is not null and w.status <> 'archived', ts.minutes_per_run
  from leadflow_private.automation_workflows w
  left join leadflow_private.analytics_time_savings ts on ts.workspace_id = w.workspace_id and ts.workflow_id = w.id
  where w.workspace_id = ws
$$;

-- ---------- Registry: data sources ----------
-- The controlled reporting schema. dimensions are the only columns a report can group or filter by; records are the
-- columns a drill-down shows (financial ones only to owners and admins). restricted: performance means grouping or
-- filtering by person, for owners and admins only.
create function leadflow_private.analytics_sources() returns jsonb language sql immutable set search_path = '' as $$
  select $json${
  "leads":{"label":"Leads","description":"Every lead in the workspace, with its current status and what has happened to it since.",
    "dates":{"created_on":"Lead created"},
    "dimensions":{"status":{"label":"Status"},"source":{"label":"Source"},"service":{"label":"Service asked for"},"industry":{"label":"Industry"},"country":{"label":"Country"},
      "region":{"label":"Region"},"city":{"label":"City"},"origin":{"label":"How it was added"},"provider":{"label":"Discovery provider"},"analysis":{"label":"Business report"}},
    "records":[["status","Status"],["source","Source"],["origin","Added"],["industry","Industry"],["country","Country"],["created_on","Created","date"]]},
  "opportunities":{"label":"Business opportunities","description":"Opportunities from AI business reports (M7): each lead's latest report, plus earlier ones your team acted on.",
    "dates":{"identified_on":"Report completed"},
    "dimensions":{"type":{"label":"Opportunity type"},"service":{"label":"Matched service"},"priority":{"label":"Priority"},"confidence":{"label":"Confidence"},
      "status":{"label":"Review status"},"review":{"label":"AI or reviewed"},"industry":{"label":"Industry"},"country":{"label":"Country"}},
    "records":[["type","Type"],["service","Service"],["confidence","Confidence"],["review","Review"],["identified_on","Identified","date"]]},
  "contacts":{"label":"Contacts","description":"Business contacts found or added for leads (M8).",
    "dates":{"created_on":"Contact added"},
    "dimensions":{"kind":{"label":"Kind"},"role":{"label":"Role"},"email_status":{"label":"Email status"},"industry":{"label":"Industry"}},
    "records":[["kind","Kind"],["role","Role"],["email_status","Email status"],["created_on","Added","date"]]},
  "outreach":{"label":"Outreach","description":"Outreach drafts (M8). Sent and replied are marked by a person; LeadFlow doesn't send these messages.",
    "dates":{"created_on":"Draft created","sent_on":"Marked as sent","replied_on":"Reply recorded"},
    "dimensions":{"channel":{"label":"Channel"},"angle":{"label":"Angle"},"status":{"label":"Status"},"step":{"label":"Sequence step"},"service":{"label":"Service"},
      "lead_source":{"label":"Lead source"},"grounding":{"label":"Grounding"}},
    "records":[["channel","Channel"],["status","Status"],["step","Step"],["created_on","Drafted","date"],["sent_on","Marked sent","date"],["replied_on","Reply","date"]]},
  "deals":{"label":"Deals","description":"Deals in the sales pipeline (M9), archived deals excluded.",
    "dates":{"created_on":"Deal created","closed_on":"Close date"},
    "dimensions":{"stage":{"label":"Stage","order":"stage_position"},"outcome":{"label":"Outcome"},"owner":{"label":"Owner","restricted":"performance"},
      "deal_source":{"label":"Deal source"},"lead_source":{"label":"Lead source"},"service":{"label":"Service"},"lost_reason":{"label":"Lost reason"},"currency":{"label":"Currency"}},
    "records":[["stage","Stage"],["outcome","Outcome"],["owner","Owner"],["value","Value","money"],["won_amount","Won value","money"],["currency","Currency"],
      ["created_on","Created","date"],["expected_close_on","Expected close","date"],["closed_on","Closed","date"]]},
  "stage_visits":{"label":"Stage history","description":"Each time a deal entered a stage, from the deal stage history (M9).",
    "dates":{"entered_on":"Entered stage"},
    "dimensions":{"stage":{"label":"Stage","order":"stage_position"},"category":{"label":"Stage type"}},
    "records":[["stage","Stage"],["entered_on","Entered","date"],["days","Days in stage","number"]]},
  "meetings":{"label":"Meetings","description":"Meetings recorded on deals (M9).",
    "dates":{"scheduled_on":"Meeting date"},
    "dimensions":{"status":{"label":"Status"},"deal_source":{"label":"Deal source"}},
    "records":[["status","Status"],["deal_source","Deal source"],["scheduled_on","Date","date"]]},
  "clients":{"label":"Clients","description":"Clients (M10) with their onboarding and project start dates.",
    "dates":{"created_on":"Client created","onboarded_on":"Onboarding completed"},
    "dimensions":{"status":{"label":"Status"},"industry":{"label":"Industry"},"country":{"label":"Country"},"owner":{"label":"Owner","restricted":"performance"},
      "service":{"label":"Main service"}},
    "records":[["status","Status"],["industry","Industry"],["service","Main service"],["created_on","Created","date"],["onboarded_on","Onboarded","date"]]},
  "portal_people":{"label":"Client portal people","description":"Client people invited to the client portal (M12).",
    "dates":{"activated_on":"Portal activated"},
    "dimensions":{"client":{"label":"Client"},"status":{"label":"Access"},"role":{"label":"Portal role"}},
    "records":[["client","Client"],["role","Role"],["status","Access"],["activated_on","Activated","date"]]},
  "projects":{"label":"Projects","description":"Client projects (M11). Original targets come from the deadline-change log.",
    "dates":{"created_on":"Project created","completed_on":"Project completed"},
    "dimensions":{"status":{"label":"Status"},"health":{"label":"Health"},"type":{"label":"Project type"},"client":{"label":"Client"},"priority":{"label":"Priority"},
      "owner":{"label":"Owner","restricted":"performance"},"service":{"label":"Main service"},"currency":{"label":"Currency"}},
    "records":[["client","Client"],["status","Status"],["health","Health"],["start_on","Start","date"],["original_target_on","Original target","date"],
      ["target_on","Current target","date"],["completed_on","Completed","date"],["agreed_value","Agreed value","money","financial"],
      ["estimated_cost","Estimated cost","money","financial"],["actual_cost","Recorded cost","money","financial"],["currency","Currency"]]},
  "milestones":{"label":"Milestones","description":"Project milestones (M11).",
    "dates":{"created_on":"Milestone created","completed_on":"Milestone completed"},
    "dimensions":{"project":{"label":"Project"},"client":{"label":"Client"},"status":{"label":"Status"}},
    "records":[["project","Project"],["status","Status"],["original_due_on","Original due","date"],["due_on","Current due","date"],["completed_on","Completed","date"]]},
  "deliverables":{"label":"Deliverables","description":"Project deliverables (M11) and their client reviews (M12).",
    "dates":{"created_on":"Deliverable created","completed_on":"Deliverable completed","approved_on":"Client approved"},
    "dimensions":{"project":{"label":"Project"},"client":{"label":"Client"},"status":{"label":"Status"},"review_status":{"label":"Review status"},
      "owner":{"label":"Owner","restricted":"performance"}},
    "records":[["project","Project"],["status","Status"],["review_status","Review"],["due_on","Due","date"],["completed_on","Completed","date"],
      ["revision_requests","Revision requests","number"]]},
  "tasks":{"label":"Tasks","description":"Follow-ups and tasks on leads, deals, clients and projects.",
    "dates":{"created_on":"Task created","due_on":"Task due","completed_on":"Task completed"},
    "dimensions":{"state":{"label":"State"},"work_status":{"label":"Work status"},"type":{"label":"Task type"},"priority":{"label":"Priority"},"related":{"label":"Related to"},
      "assignee":{"label":"Assignee","restricted":"performance"}},
    "records":[["related","Related to"],["state","State"],["type","Type"],["assignee","Assignee"],["due_on","Due","date"],["completed_on","Completed","date"]]},
  "reviews":{"label":"Client reviews","description":"Review requests sent to clients for deliverable versions (M12).",
    "dates":{"requested_on":"Review requested","closed_on":"Review closed"},
    "dimensions":{"project":{"label":"Project"},"client":{"label":"Client"},"status":{"label":"Status"},"decision":{"label":"Decision"}},
    "records":[["project","Project"],["status","Status"],["requested_on","Requested","date"],["closed_on","Closed","date"],["turnaround_hours","Turnaround (hours)","number"]]},
  "feedback":{"label":"Client feedback","description":"Feedback clients submitted on deliverables (M12).",
    "dates":{"created_on":"Feedback submitted"},
    "dimensions":{"project":{"label":"Project"},"client":{"label":"Client"},"category":{"label":"Category"},"status":{"label":"Status"}},
    "records":[["project","Project"],["category","Category"],["status","Status"],["created_on","Submitted","date"]]},
  "runs":{"label":"Automation runs","description":"Live workflow runs (M13); test runs excluded.",
    "dates":{"created_on":"Run started"},
    "dimensions":{"workflow":{"label":"Workflow"},"trigger":{"label":"Trigger"},"status":{"label":"Status"},"outcome":{"label":"Outcome"},"error_code":{"label":"Error"},
      "failed_step":{"label":"Failed step"}},
    "records":[["status","Status"],["outcome","Outcome"],["created_on","Started","date"],["duration_seconds","Duration (s)","number"],["retries","Retries","number"],
      ["failed_step","Failed step"]]},
  "steps":{"label":"Automation steps","description":"Steps of live workflow runs (M13).",
    "dates":{"started_on":"Step ran"},
    "dimensions":{"workflow":{"label":"Workflow"},"action":{"label":"Action"},"kind":{"label":"Step type"},"status":{"label":"Status"},"error_code":{"label":"Error"}},
    "records":[["workflow","Workflow"],["action","Action"],["status","Status"],["started_on","Ran","date"],["error_code","Error"]]},
  "workflows":{"label":"Workflows","description":"Automation workflows (M13).",
    "dates":{"created_on":"Workflow created"},
    "dimensions":{"status":{"label":"Status"},"trigger":{"label":"Trigger"}},
    "records":[["status","Status"],["trigger","Trigger"],["minutes_estimate","Estimated minutes per run","number"]]}
  }$json$::jsonb
$$;

-- ---------- Registry: metrics ----------
-- Every metric is defined once, here. date: the source column the reporting period filters (null: the current state,
-- not filtered by period and not comparable). agg: count, sum, avg, custom or ratio (100 × num ÷ den, with numWhere
-- marking the rows counted in num). perCurrency: amounts grouped by currency, never added across currencies.
-- available false: the data doesn't exist in LeadFlow, so the metric is listed with the reason instead of a value.
create function leadflow_private.analytics_metrics() returns jsonb language sql immutable set search_path = '' as $$
  select $a$[
  {"id":"leads.created","label":"Leads created","source":"leads","date":"created_on","unit":"count","agg":"count","value":"count(*)","better":"up",
   "description":"Leads added to the workspace, by any method.","formula":"Count of leads whose creation date is in the period."},
  {"id":"leads.total","label":"All leads","source":"leads","date":null,"unit":"count","agg":"count","value":"count(*)",
   "description":"Every lead in the workspace now.","formula":"Count of all leads (current)."},
  {"id":"leads.discovered","label":"Leads discovered","source":"leads","date":"created_on","unit":"count","agg":"count","value":"count(*)","where":"r.origin = 'Discovered'","better":"up",
   "description":"Leads found with lead discovery (directory search or Apollo).","formula":"Leads created in the period with a discovery origin record.",
   "limitations":["A discovered lead is a business that matched a search, not a confirmed sales opportunity."]},
  {"id":"leads.imported","label":"Leads imported","source":"leads","date":"created_on","unit":"count","agg":"count","value":"count(*)","where":"r.origin = 'Imported (CSV)'",
   "description":"Leads imported from a CSV file.","formula":"Leads created in the period with a CSV origin record."},
  {"id":"leads.added_directly","label":"Leads added directly","source":"leads","date":"created_on","unit":"count","agg":"count","value":"count(*)","where":"r.origin = 'Added directly'",
   "description":"Leads added by a person, a website form or an integration.","formula":"Leads created in the period without a discovery or CSV origin record.",
   "limitations":["LeadFlow doesn't record whether these came from a person, a form or an integration; the Source field is what the lead says."]},
  {"id":"leads.qualified","label":"Qualified leads","source":"leads","date":"created_on","unit":"count","agg":"count","value":"count(*)","where":"r.qualified","better":"up",
   "description":"Leads created in the period that are now Qualified or Converted.","formula":"Count of leads created in the period whose current status is Qualified or Converted.",
   "limitations":["Lead status history isn't recorded, so this is the current status of leads created in the period (a cohort), not qualifications made in the period."]},
  {"id":"leads.disqualified","label":"Disqualified leads","source":"leads","date":"created_on","unit":"count","agg":"count","value":"count(*)","where":"r.disqualified",
   "description":"Leads created in the period that are now marked Lost.","formula":"Count of leads created in the period whose current status is Lost.",
   "limitations":["Uses the current status (no status history)."]},
  {"id":"leads.qualification_rate","label":"Qualification rate","source":"leads","date":"created_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.qualified)","den":"count(*)","numWhere":"r.qualified","better":"up",
   "description":"Share of leads created in the period that are now qualified.","formula":"Qualified (Qualified or Converted now) ÷ all leads created in the period × 100.",
   "limitations":["Cohort by creation date using the current status."]},
  {"id":"leads.conversion_rate","label":"Lead conversion rate","source":"leads","date":"created_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.converted)","den":"count(*)","numWhere":"r.converted","better":"up",
   "description":"Share of leads created in the period that are now marked Converted.","formula":"Leads created in the period with status Converted ÷ all leads created in the period × 100.",
   "limitations":["Cohort by creation date using the current status. Recent leads have had less time to convert."]},
  {"id":"leads.closed_conversion","label":"Closed-lead conversion","source":"leads","date":null,"unit":"percent","agg":"ratio","num":"count(*) filter (where r.converted)","den":"count(*)","where":"r.closed","numWhere":"r.converted","better":"up",
   "description":"Of all leads now Converted or Lost, the share converted. The Overview dashboard shows this figure.","formula":"Converted ÷ (Converted + Lost) × 100, by current status, all leads."},
  {"id":"leads.with_website","label":"Leads with a website","source":"leads","date":"created_on","unit":"count","agg":"count","value":"count(*)","where":"r.has_website",
   "description":"Leads created in the period that have a website recorded.","formula":"Count of leads created in the period with a website."},
  {"id":"leads.with_contacts","label":"Leads with contacts","source":"leads","date":"created_on","unit":"count","agg":"count","value":"count(*)","where":"r.has_contacts",
   "description":"Leads created in the period with at least one business contact.","formula":"Count of leads created in the period with one or more contacts."},
  {"id":"leads.with_opportunity","label":"Leads with opportunities","source":"leads","date":"created_on","unit":"count","agg":"count","value":"count(*)","where":"r.has_opportunity",
   "description":"Leads created in the period whose business report found an opportunity that wasn't dismissed.","formula":"Count of leads created in the period with an opportunity not dismissed."},
  {"id":"leads.awaiting_analysis","label":"Leads awaiting analysis","source":"leads","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.analysis = 'Awaiting analysis'","better":"down",
   "description":"Leads with a website and no business report yet.","formula":"Count of leads (current) with a website and no business report run."},
  {"id":"leads.awaiting_followup","label":"Leads awaiting follow-up","source":"leads","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.followup_due","better":"down",
   "description":"Leads with an open follow-up due today or earlier.","formula":"Count of leads (current) with an open follow-up whose due date is today or earlier."},
  {"id":"leads.with_deal","label":"Leads with a deal","source":"leads","date":"created_on","unit":"count","agg":"count","value":"count(*)","where":"r.has_deal","better":"up",
   "description":"Leads created in the period that now have at least one deal.","formula":"Count of leads created in the period with a deal (archived deals excluded)."},
  {"id":"leads.to_deal_rate","label":"Lead-to-deal rate","source":"leads","date":"created_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.has_deal)","den":"count(*)","numWhere":"r.has_deal","better":"up",
   "description":"Share of leads created in the period that now have a deal.","formula":"Leads created in the period with a deal ÷ leads created in the period × 100."},
  {"id":"leads.to_client_rate","label":"Lead-to-client rate","source":"leads","date":"created_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.has_client)","den":"count(*)","numWhere":"r.has_client","better":"up",
   "description":"Share of leads created in the period that became a client.","formula":"Leads created in the period linked to a client ÷ leads created in the period × 100."},
  {"id":"leads.qualified_to_deal","label":"Qualified-to-deal rate","source":"leads","date":"created_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.has_deal)","den":"count(*)","where":"r.qualified","numWhere":"r.has_deal","better":"up",
   "description":"Of qualified leads created in the period, the share that now have a deal.","formula":"Qualified leads created in the period with a deal ÷ qualified leads created in the period × 100.",
   "limitations":["Qualified means qualified now (no status history)."]},
  {"id":"leads.duplicates_prevented","label":"Duplicate leads prevented","source":"leads","available":false,"unit":"count",
   "reason":"Imports skip duplicates and show them to the person importing, but skipped rows aren't stored, so there is nothing to count."},

  {"id":"opportunities.identified","label":"Opportunities identified","source":"opportunities","date":"identified_on","unit":"count","agg":"count","value":"count(*)",
   "description":"Opportunities found by AI business reports completed in the period.","formula":"Count of opportunities whose report completed in the period.",
   "limitations":["An identified opportunity is an AI suggestion from a website, not evidence that the business wants or bought the service."]},
  {"id":"opportunities.accepted","label":"Opportunities accepted","source":"opportunities","date":"identified_on","unit":"count","agg":"count","value":"count(*)","where":"r.status = 'accepted'","better":"up",
   "description":"Opportunities a person in your team accepted.","formula":"Count of opportunities identified in the period whose status is Accepted."},
  {"id":"opportunities.dismissed","label":"Opportunities dismissed","source":"opportunities","date":"identified_on","unit":"count","agg":"count","value":"count(*)","where":"r.status = 'dismissed'",
   "description":"Opportunities a person in your team dismissed.","formula":"Count of opportunities identified in the period whose status is Dismissed."},
  {"id":"opportunities.unreviewed","label":"AI suggestions not reviewed","source":"opportunities","date":"identified_on","unit":"count","agg":"count","value":"count(*)","where":"r.status in ('suggested','needs_verification')",
   "description":"Opportunities still as the AI suggested them, not yet accepted or dismissed.","formula":"Count of opportunities identified in the period with status Suggested or Needs verification."},
  {"id":"opportunities.acceptance_rate","label":"Opportunity acceptance rate","source":"opportunities","date":"identified_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.status = 'accepted')","den":"count(*)","where":"r.status in ('accepted','dismissed')","numWhere":"r.status = 'accepted'",
   "description":"Of the opportunities your team reviewed, the share accepted.","formula":"Accepted ÷ (accepted + dismissed) × 100, opportunities identified in the period."},
  {"id":"opportunities.with_deal","label":"Opportunities with a deal","source":"opportunities","date":"identified_on","unit":"count","agg":"count","value":"count(*)","where":"r.has_deal","better":"up",
   "description":"Opportunities that a deal was created from.","formula":"Count of opportunities identified in the period linked to a deal."},
  {"id":"opportunities.with_won_deal","label":"Opportunities with a won deal","source":"opportunities","date":"identified_on","unit":"count","agg":"count","value":"count(*)","where":"r.has_won_deal","better":"up",
   "description":"Opportunities linked to a deal that was won.","formula":"Count of opportunities identified in the period linked to a won deal."},

  {"id":"contacts.added","label":"Contacts added","source":"contacts","date":"created_on","unit":"count","agg":"count","value":"count(*)",
   "description":"Business contacts found or added for leads.","formula":"Count of contacts added in the period."},
  {"id":"contacts.verified_email","label":"Contacts with a verified email","source":"contacts","date":"created_on","unit":"count","agg":"count","value":"count(*)","where":"r.email_status = 'verified'",
   "description":"Contacts added in the period whose email was verified.","formula":"Count of contacts added in the period with email status Verified."},

  {"id":"outreach.drafts","label":"Drafts created","source":"outreach","date":"created_on","unit":"count","agg":"count","value":"count(*)",
   "description":"Outreach drafts written (by AI or duplicated) in the period.","formula":"Count of drafts created in the period.",
   "limitations":["A draft is not a sent message."]},
  {"id":"outreach.ready","label":"Ready to send","source":"outreach","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.status = 'ready'",
   "description":"Drafts a person marked ready to send and hasn't marked sent yet.","formula":"Count of drafts (current) with status Ready.",
   "limitations":["Only the current status is kept, so drafts approved earlier and since sent aren't counted here."]},
  {"id":"outreach.marked_sent","label":"Marked as sent","source":"outreach","date":"sent_on","unit":"count","agg":"count","value":"count(*)","where":"r.marked_sent","better":"up",
   "description":"Messages a person marked as sent.","formula":"Count of drafts whose marked-sent date is in the period.",
   "limitations":["LeadFlow doesn't send outreach. Sending is recorded when a person marks it; copying a draft is never counted."]},
  {"id":"outreach.replies","label":"Replies recorded","source":"outreach","date":"replied_on","unit":"count","agg":"count","value":"count(*)","where":"r.replied","better":"up",
   "description":"Replies a person recorded on outreach.","formula":"Count of drafts whose reply date is in the period.",
   "limitations":["Replies are recorded by a person and aren't classified as positive or negative."]},
  {"id":"outreach.response_rate","label":"Response rate","source":"outreach","date":"sent_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.replied)","den":"count(*)","where":"r.marked_sent","numWhere":"r.replied","better":"up",
   "description":"Of messages marked as sent in the period, the share with a recorded reply.","formula":"Messages marked sent in the period with a reply ÷ messages marked sent in the period × 100. Drafts are never the denominator.",
   "limitations":["Depends on people marking sends and replies. Recent sends have had less time to get a reply."]},
  {"id":"outreach.deals","label":"Deals from outreach","source":"deals","date":"created_on","unit":"count","agg":"count","value":"count(*)","where":"r.deal_source = 'From outreach'","better":"up",
   "description":"Deals created from an outreach draft.","formula":"Count of deals created in the period whose source is outreach."},
  {"id":"outreach.deals_won","label":"Won deals from outreach","source":"deals","date":"closed_on","unit":"count","agg":"count","value":"count(*)","where":"r.deal_source = 'From outreach' and r.outcome = 'won'","better":"up",
   "description":"Deals created from outreach and won.","formula":"Count of deals with source outreach won in the period (close date).",
   "limitations":["Only deals created from a draft are attributed to outreach; outreach that preceded a deal created another way isn't."]},
  {"id":"outreach.won_value","label":"Won value from outreach","source":"deals","date":"closed_on","unit":"money","perCurrency":true,"agg":"sum","value":"sum(r.won_amount)","where":"r.deal_source = 'From outreach' and r.outcome = 'won' and r.won_amount is not null","better":"up",
   "description":"Won deal value of deals created from outreach, per currency.","formula":"Sum of won value (else deal value) of outreach deals won in the period, per currency.",
   "limitations":["Won deal value is not collected revenue."]},
  {"id":"outreach.meetings","label":"Meetings from outreach","source":"meetings","date":"scheduled_on","unit":"count","agg":"count","value":"count(*)","where":"r.from_outreach and r.status in ('scheduled','completed')","better":"up",
   "description":"Meetings on deals created from outreach.","formula":"Count of scheduled or held meetings in the period on deals whose source is outreach."},
  {"id":"outreach.confirmed_sent","label":"Provider-confirmed sends","source":"outreach","available":false,"unit":"count",
   "reason":"LeadFlow doesn't send outreach through a provider, so no send confirmations exist. Use Marked as sent."},
  {"id":"outreach.delivered","label":"Delivered","source":"outreach","available":false,"unit":"count",
   "reason":"Delivery isn't tracked: outreach is sent outside LeadFlow."},
  {"id":"outreach.copied","label":"Drafts copied","source":"outreach","available":false,"unit":"count",
   "reason":"Copying a draft isn't recorded, and copying is never treated as sending."},
  {"id":"outreach.positive_replies","label":"Positive replies","source":"outreach","available":false,"unit":"count",
   "reason":"Replies aren't classified as positive or negative."},

  {"id":"sales.open_deals","label":"Open deals","source":"deals","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.outcome = 'open'",
   "description":"Deals in an open stage now.","formula":"Count of open deals (current, archived excluded). Same as Sales analytics."},
  {"id":"sales.pipeline_value","label":"Open pipeline value","source":"deals","date":null,"unit":"money","perCurrency":true,"agg":"sum","value":"sum(r.value)","where":"r.outcome = 'open' and r.value is not null",
   "description":"Total value of open deals, per currency.","formula":"Sum of deal value of open deals with a value (current), per currency. Same as Sales analytics.",
   "limitations":["Pipeline value is potential business, not revenue. Open deals without a value aren't included."]},
  {"id":"sales.weighted_pipeline","label":"Weighted pipeline","source":"deals","date":null,"unit":"money","perCurrency":true,"agg":"sum","value":"sum(r.weighted)","where":"r.outcome = 'open' and r.weighted is not null",
   "description":"Open deal value × probability, per currency.","formula":"Sum of value × probability ÷ 100 of open deals (the deal's probability, else its stage's), per currency.",
   "limitations":["Probabilities are your team's estimates. Deals without a value or probability are left out."]},
  {"id":"sales.deals_created","label":"Deals created","source":"deals","date":"created_on","unit":"count","agg":"count","value":"count(*)","better":"up",
   "description":"Deals created in the period.","formula":"Count of deals whose creation date is in the period."},
  {"id":"sales.won_deals","label":"Deals won","source":"deals","date":"closed_on","unit":"count","agg":"count","value":"count(*)","where":"r.outcome = 'won'","better":"up",
   "description":"Deals won with a close date in the period.","formula":"Count of won deals whose close date is in the period."},
  {"id":"sales.lost_deals","label":"Deals lost","source":"deals","date":"closed_on","unit":"count","agg":"count","value":"count(*)","where":"r.outcome = 'lost'","better":"down",
   "description":"Deals lost with a close date in the period.","formula":"Count of lost deals whose close date is in the period."},
  {"id":"sales.won_value","label":"Won deal value","source":"deals","date":"closed_on","unit":"money","perCurrency":true,"agg":"sum","value":"sum(r.won_amount)","where":"r.outcome = 'won' and r.won_amount is not null","better":"up",
   "description":"Value of deals won in the period, per currency.","formula":"Sum of the won value (else the deal value) of deals won in the period, per currency. Same as Sales analytics.",
   "limitations":["A won deal is not collected revenue: LeadFlow has no invoices or payments."]},
  {"id":"sales.lost_value","label":"Lost deal value","source":"deals","date":"closed_on","unit":"money","perCurrency":true,"agg":"sum","value":"sum(r.value)","where":"r.outcome = 'lost' and r.value is not null","better":"down",
   "description":"Value of deals lost in the period, per currency.","formula":"Sum of deal value of deals lost in the period, per currency."},
  {"id":"sales.win_rate","label":"Win rate","source":"deals","date":"closed_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.outcome = 'won')","den":"count(*)","where":"r.outcome in ('won','lost')","numWhere":"r.outcome = 'won'","better":"up",
   "description":"Of deals closed in the period, the share won.","formula":"Won ÷ (won + lost) × 100, deals closed in the period. Open deals are never included. Same as Sales analytics."},
  {"id":"sales.loss_rate","label":"Loss rate","source":"deals","date":"closed_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.outcome = 'lost')","den":"count(*)","where":"r.outcome in ('won','lost')","numWhere":"r.outcome = 'lost'","better":"down",
   "description":"Of deals closed in the period, the share lost.","formula":"Lost ÷ (won + lost) × 100, deals closed in the period."},
  {"id":"sales.avg_won_value","label":"Average won deal value","source":"deals","date":"closed_on","unit":"money","perCurrency":true,"agg":"avg","value":"round(avg(r.won_amount), 2)","where":"r.outcome = 'won' and r.won_amount is not null","better":"up",
   "description":"Average value of deals won in the period, per currency.","formula":"Average won value (else deal value) of deals won in the period, per currency. Same as Sales analytics."},
  {"id":"sales.avg_cycle_days","label":"Average sales cycle","source":"deals","date":"closed_on","unit":"days","agg":"avg","value":"round(avg(r.cycle_days)::numeric, 1)","where":"r.outcome = 'won' and r.cycle_days is not null","better":"down",
   "description":"Average days from a deal's creation to its close, for deals won in the period.","formula":"Average of (close date − creation date) in whole days, deals won in the period.",
   "limitations":["Creation dates use the workspace timezone; Sales analytics uses UTC, so the two can differ by under a day."]},
  {"id":"sales.closing_soon","label":"Closing in 30 days","source":"deals","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.closing_soon",
   "description":"Open deals expected to close in the next 30 days.","formula":"Count of open deals whose expected close date is today to today + 30."},
  {"id":"sales.overdue_close","label":"Past expected close","source":"deals","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.close_overdue","better":"down",
   "description":"Open deals whose expected close date has passed.","formula":"Count of open deals with an expected close date before today."},
  {"id":"sales.stale_deals","label":"Deals with no recent activity","source":"deals","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.stale","better":"down",
   "description":"Open deals with no recorded activity for 14 days.","formula":"Count of open deals whose last activity is more than 14 days ago."},
  {"id":"sales.proposal_win_rate","label":"Proposal-to-won rate","source":"deals","date":"closed_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.outcome = 'won')","den":"count(*)","where":"r.had_proposal and r.outcome in ('won','lost')","numWhere":"r.outcome = 'won'","better":"up",
   "description":"Of deals with a recorded proposal that closed in the period, the share won.","formula":"Won ÷ (won + lost) × 100, deals closed in the period with a Proposal sent activity.",
   "limitations":["Only proposals recorded as a deal activity count."]},
  {"id":"sales.stage_entries","label":"Deals entering stage","source":"stage_visits","date":"entered_on","unit":"count","agg":"count","value":"count(distinct r.deal_id)",
   "description":"Deals that entered a stage in the period.","formula":"Count of distinct deals with a stage-history entry in the period."},
  {"id":"sales.avg_days_in_stage","label":"Average days in stage","source":"stage_visits","date":"entered_on","unit":"days","agg":"avg","value":"round(avg(r.days), 1)","where":"r.days is not null and r.category = 'open'","better":"down",
   "description":"Average time deals spent in an open stage before moving on.","formula":"Average days between entering a stage and the next stage change, for stays that started in the period and have ended.",
   "limitations":["Deals still in a stage aren't included until they move."]},
  {"id":"sales.stage_win_rate","label":"Stage-to-won rate","source":"stage_visits","date":"entered_on","unit":"percent","agg":"ratio","num":"count(distinct r.deal_id) filter (where r.won)","den":"count(distinct r.deal_id)","where":"r.closed and r.category = 'open'","numWhere":"r.won","better":"up",
   "description":"Of deals that passed through a stage and have since closed, the share won.","formula":"Distinct won deals ÷ distinct closed deals × 100, among deals that entered the stage in the period.",
   "limitations":["Open deals are left out until they close."]},
  {"id":"sales.meetings_held","label":"Meetings held","source":"meetings","date":"scheduled_on","unit":"count","agg":"count","value":"count(*)","where":"r.status = 'completed'","better":"up",
   "description":"Deal meetings marked as held.","formula":"Count of meetings dated in the period with status Completed."}
  ]$a$::jsonb ||
  $b$[
  {"id":"clients.total","label":"Clients","source":"clients","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.status <> 'archived'",
   "description":"Clients that aren't archived.","formula":"Count of clients (current) with any status except Archived."},
  {"id":"clients.new","label":"New clients","source":"clients","date":"created_on","unit":"count","agg":"count","value":"count(*)","better":"up",
   "description":"Clients created in the period.","formula":"Count of clients whose creation date is in the period."},
  {"id":"clients.onboarding","label":"Clients onboarding","source":"clients","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.status = 'onboarding'",
   "description":"Clients in onboarding now.","formula":"Count of clients (current) with status Onboarding."},
  {"id":"clients.active","label":"Active clients","source":"clients","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.status = 'active'",
   "description":"Clients with status Active now.","formula":"Count of clients (current) with status Active."},
  {"id":"clients.paused","label":"Paused clients","source":"clients","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.status = 'paused'",
   "description":"Clients with status Paused now.","formula":"Count of clients (current) with status Paused."},
  {"id":"clients.completed","label":"Completed engagements","source":"clients","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.status = 'completed'",
   "description":"Clients whose engagement is marked completed.","formula":"Count of clients (current) with status Completed."},
  {"id":"clients.archived","label":"Archived clients","source":"clients","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.status = 'archived'",
   "description":"Archived clients.","formula":"Count of clients (current) with status Archived."},
  {"id":"clients.onboarding_rate","label":"Onboarding completion rate","source":"clients","date":"created_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.onboarded)","den":"count(*)","numWhere":"r.onboarded","better":"up",
   "description":"Of clients created in the period, the share whose onboarding is complete.","formula":"Clients created in the period with onboarding completed ÷ clients created in the period × 100.",
   "limitations":["Recent clients have had less time to finish onboarding."]},
  {"id":"clients.onboardings_completed","label":"Onboardings completed","source":"clients","date":"onboarded_on","unit":"count","agg":"count","value":"count(*)","where":"r.onboarded","better":"up",
   "description":"Client onboardings completed in the period.","formula":"Count of clients whose onboarding was completed in the period."},
  {"id":"clients.avg_won_to_client_days","label":"Deal won to client","source":"clients","date":"created_on","unit":"days","agg":"avg","value":"round(avg(r.won_to_client_days)::numeric, 1)","where":"r.won_to_client_days is not null","better":"down",
   "description":"Average days from winning a deal to creating its client.","formula":"Average of (client creation date − deal close date), clients created in the period from a won deal.",
   "limitations":["Only clients converted from a won deal have both dates."]},
  {"id":"clients.avg_days_to_onboard","label":"Client to onboarded","source":"clients","date":"onboarded_on","unit":"days","agg":"avg","value":"round(avg(r.days_to_onboard)::numeric, 1)","where":"r.days_to_onboard is not null","better":"down",
   "description":"Average days from creating a client to completing its onboarding.","formula":"Average of (onboarding completion date − client creation date), onboardings completed in the period."},
  {"id":"clients.avg_onboard_to_project_days","label":"Onboarded to project start","source":"clients","date":"onboarded_on","unit":"days","agg":"avg","value":"round(avg(r.onboard_to_project_days)::numeric, 1)","where":"r.onboard_to_project_days is not null","better":"down",
   "description":"Average days from onboarding completion to the client's first project start date.","formula":"Average of (first project start date − onboarding completion date), floored at 0, onboardings completed in the period.",
   "limitations":["Projects without a start date are left out. A project that started before onboarding finished counts as 0 days."]},
  {"id":"clients.portal_activations","label":"Portal activations","source":"portal_people","date":"activated_on","unit":"count","agg":"count","value":"count(*)","better":"up",
   "description":"Client people who activated client portal access.","formula":"Count of client portal people activated in the period."},
  {"id":"clients.portal_people_active","label":"Client people with portal access","source":"portal_people","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.status = 'active'",
   "description":"Client people whose portal access is active now.","formula":"Count of client portal people (current) with active access."},
  {"id":"clients.satisfaction","label":"Client satisfaction","source":"clients","available":false,"unit":"percent",
   "reason":"LeadFlow doesn't run satisfaction surveys, so there is no satisfaction score. See operational health for delivery signals."},

  {"id":"projects.total","label":"All projects","source":"projects","date":null,"unit":"count","agg":"count","value":"count(*)",
   "description":"Every project.","formula":"Count of all projects (current)."},
  {"id":"projects.created","label":"Projects created","source":"projects","date":"created_on","unit":"count","agg":"count","value":"count(*)",
   "description":"Projects created in the period.","formula":"Count of projects whose creation date is in the period."},
  {"id":"projects.active","label":"Active projects","source":"projects","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.status in ('not_started','in_progress','at_risk')",
   "description":"Projects not started, in progress or at risk. Same as the Projects dashboard.","formula":"Count of projects (current) with status Not started, In progress or At risk."},
  {"id":"projects.planning","label":"Projects in planning","source":"projects","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.status = 'planning'",
   "description":"Projects being planned.","formula":"Count of projects (current) with status Planning."},
  {"id":"projects.on_hold","label":"Paused projects","source":"projects","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.status = 'on_hold'",
   "description":"Projects on hold.","formula":"Count of projects (current) with status On hold."},
  {"id":"projects.completed","label":"Projects completed","source":"projects","date":"completed_on","unit":"count","agg":"count","value":"count(*)","where":"r.status = 'completed'","better":"up",
   "description":"Projects completed in the period.","formula":"Count of projects whose completion date is in the period."},
  {"id":"projects.at_risk","label":"Projects at risk","source":"projects","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.health = 'at_risk'","better":"down",
   "description":"Projects whose health is At risk (M11 health rules).","formula":"Count of projects (current) with health At risk."},
  {"id":"projects.delayed","label":"Delayed projects","source":"projects","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.health = 'delayed'","better":"down",
   "description":"Projects whose health is Delayed (M11 health rules).","formula":"Count of projects (current) with health Delayed."},
  {"id":"projects.overdue","label":"Overdue projects","source":"projects","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.overdue","better":"down",
   "description":"Open projects past their target date. Same as the Projects dashboard.","formula":"Count of projects not completed or cancelled whose current target date is before today."},
  {"id":"projects.avg_duration_days","label":"Average project duration","source":"projects","date":"completed_on","unit":"days","agg":"avg","value":"round(avg(r.duration_days)::numeric, 1)","where":"r.duration_days is not null",
   "description":"Average days from start to completion, projects completed in the period.","formula":"Average of (completion date − start date), projects completed in the period with a start date.",
   "limitations":["Projects without a start date are left out."]},
  {"id":"projects.avg_delay_days","label":"Average completion delay","source":"projects","date":"completed_on","unit":"days","agg":"avg","value":"round(avg(r.delay_days)::numeric, 1)","where":"r.delay_days is not null","better":"down",
   "description":"Average days completed after (positive) or before (negative) the original target date.","formula":"Average of (completion date − original target date), projects completed in the period."},
  {"id":"projects.on_time_rate","label":"On-time project completion","source":"projects","date":"completed_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.on_time)","den":"count(*)","where":"r.on_time is not null","numWhere":"r.on_time","better":"up",
   "description":"Of projects completed in the period, the share completed by their original target date.","formula":"Completed on or before the original target date ÷ completed with a target date × 100.",
   "limitations":["The original target is the first date the project had, from the deadline-change log; moved deadlines don't count as met."]},
  {"id":"projects.rescheduled","label":"Open projects rescheduled","source":"projects","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.rescheduled and r.open","better":"down",
   "description":"Open projects whose target date has been moved.","formula":"Count of open projects with at least one logged target-date change."},
  {"id":"milestones.total","label":"Milestones","source":"milestones","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.status <> 'cancelled'",
   "description":"Milestones that aren't cancelled.","formula":"Count of milestones (current) except cancelled ones."},
  {"id":"milestones.completed","label":"Milestones completed","source":"milestones","date":"completed_on","unit":"count","agg":"count","value":"count(*)","where":"r.completed_on is not null","better":"up",
   "description":"Milestones completed in the period.","formula":"Count of milestones whose completion date is in the period."},
  {"id":"milestones.overdue","label":"Overdue milestones","source":"milestones","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.overdue","better":"down",
   "description":"Open milestones of open projects past their due date.","formula":"Count of open milestones (in open projects) whose current due date is before today."},
  {"id":"milestones.on_time_rate","label":"On-time milestone completion","source":"milestones","date":"completed_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.on_time)","den":"count(*)","where":"r.on_time is not null","numWhere":"r.on_time","better":"up",
   "description":"Of milestones completed in the period, the share completed by their original due date.","formula":"Completed on or before the original due date ÷ completed with a due date × 100.",
   "limitations":["The original due date is the first due date the milestone had, from the deadline-change log. Milestones that never had a due date are left out."]},
  {"id":"milestones.on_time_rate_current","label":"On time against the current due date","source":"milestones","date":"completed_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.on_time_current)","den":"count(*)","where":"r.on_time_current is not null","numWhere":"r.on_time_current",
   "description":"Same, compared with the due date as it is now (after any moves).","formula":"Completed on or before the current due date ÷ completed with a due date × 100.",
   "limitations":["Moving a deadline makes a milestone count as on time here; use the original-date rate to judge delivery."]},
  {"id":"milestones.rescheduled","label":"Milestones rescheduled","source":"milestones","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.rescheduled and r.status <> 'cancelled'","better":"down",
   "description":"Milestones whose due date has been moved at least once.","formula":"Count of milestones (current, not cancelled) with a logged due-date change."},
  {"id":"deliverables.total","label":"Deliverables","source":"deliverables","date":null,"unit":"count","agg":"count","value":"count(*)",
   "description":"Every deliverable.","formula":"Count of deliverables (current)."},
  {"id":"deliverables.completed","label":"Deliverables completed","source":"deliverables","date":"completed_on","unit":"count","agg":"count","value":"count(*)","where":"r.completed_on is not null","better":"up",
   "description":"Deliverables completed in the period.","formula":"Count of deliverables whose completion date is in the period."},
  {"id":"deliverables.overdue","label":"Overdue deliverables","source":"deliverables","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.overdue","better":"down",
   "description":"Unfinished deliverables of open projects past their due date.","formula":"Count of deliverables not completed, in open projects, with a due date before today."},
  {"id":"deliverables.shared","label":"Shared deliverables","source":"deliverables","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.shared",
   "description":"Deliverables shared with the client on the portal.","formula":"Count of deliverables (current) visible to the client."},
  {"id":"deliverables.approved","label":"Deliverables approved","source":"deliverables","date":"approved_on","unit":"count","agg":"count","value":"count(*)","where":"r.approved_on is not null","better":"up",
   "description":"Deliverables a client approved in the period.","formula":"Count of deliverables whose latest client approval is in the period."},
  {"id":"deliverables.avg_revisions","label":"Revision requests per approval","source":"deliverables","date":"approved_on","unit":"number","agg":"avg","value":"round(avg(r.revision_requests)::numeric, 1)","where":"r.approved_on is not null","better":"down",
   "description":"Average change requests a deliverable had before the client approved it.","formula":"Average count of Changes requested decisions, deliverables approved in the period."},
  {"id":"reviews.requested","label":"Reviews requested","source":"reviews","date":"requested_on","unit":"count","agg":"count","value":"count(*)",
   "description":"Client review requests sent in the period.","formula":"Count of review requests created in the period."},
  {"id":"reviews.pending","label":"Pending client reviews","source":"reviews","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.open","better":"down",
   "description":"Review requests waiting for the client's decision.","formula":"Count of open review requests (current)."},
  {"id":"reviews.overdue","label":"Overdue client reviews","source":"reviews","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.overdue","better":"down",
   "description":"Open review requests past the due date you set.","formula":"Count of open review requests with a due date before today."},
  {"id":"reviews.approvals","label":"Approvals","source":"reviews","date":"closed_on","unit":"count","agg":"count","value":"count(*)","where":"r.status = 'approved'","better":"up",
   "description":"Reviews the client approved in the period.","formula":"Count of reviews closed as Approved in the period."},
  {"id":"reviews.changes_requested","label":"Revision requests","source":"reviews","date":"closed_on","unit":"count","agg":"count","value":"count(*)","where":"r.status = 'changes_requested'",
   "description":"Reviews where the client asked for changes.","formula":"Count of reviews closed as Changes requested in the period."},
  {"id":"reviews.avg_turnaround_hours","label":"Average review turnaround","source":"reviews","date":"closed_on","unit":"hours","agg":"avg","value":"round(avg(r.turnaround_hours), 1)","where":"r.turnaround_hours is not null","better":"down",
   "description":"Average hours from a review request to the client's decision.","formula":"Average of (decision time − request time) in hours, reviews decided in the period. Withdrawn reviews are left out."},
  {"id":"reviews.avg_approval_hours","label":"Average time to approval","source":"reviews","date":"closed_on","unit":"hours","agg":"avg","value":"round(avg(r.approval_hours), 1)","where":"r.approval_hours is not null","better":"down",
   "description":"Average hours from a review request to approval.","formula":"Average of (approval time − request time) in hours, reviews approved in the period."},
  {"id":"feedback.submitted","label":"Feedback submitted","source":"feedback","date":"created_on","unit":"count","agg":"count","value":"count(*)",
   "description":"Feedback items clients submitted.","formula":"Count of client feedback submitted in the period."},
  {"id":"feedback.open","label":"Unresolved feedback","source":"feedback","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.open","better":"down",
   "description":"Client feedback not yet addressed or declined.","formula":"Count of feedback (current) that is open, acknowledged or awaiting clarification."},
  {"id":"tasks.open","label":"Open tasks","source":"tasks","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.open",
   "description":"Tasks not completed or cancelled.","formula":"Count of open tasks (current), of every kind."},
  {"id":"tasks.overdue","label":"Overdue tasks","source":"tasks","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.overdue","better":"down",
   "description":"Open tasks due before today.","formula":"Count of open tasks (current) whose due date is before today."},
  {"id":"tasks.blocked","label":"Blocked tasks","source":"tasks","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.blocked","better":"down",
   "description":"Open tasks marked blocked.","formula":"Count of open tasks (current) with work status Blocked."},
  {"id":"tasks.created","label":"Tasks created","source":"tasks","date":"created_on","unit":"count","agg":"count","value":"count(*)",
   "description":"Tasks created in the period.","formula":"Count of tasks whose creation date is in the period.",
   "limitations":["Tasks saved before creation dates were recorded have none and aren't counted."]},
  {"id":"tasks.completed","label":"Tasks completed","source":"tasks","date":"completed_on","unit":"count","agg":"count","value":"count(*)","where":"r.completed","better":"up",
   "description":"Tasks completed in the period.","formula":"Count of tasks whose completion date is in the period.",
   "limitations":["Tasks completed before completion dates were recorded have none and aren't counted."]},
  {"id":"tasks.completion_rate","label":"Task completion rate","source":"tasks","date":"due_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.completed)","den":"count(*)","where":"not r.cancelled","numWhere":"r.completed","better":"up",
   "description":"Of tasks due in the period, the share completed.","formula":"Completed ÷ (due in the period and not cancelled) × 100."},

  {"id":"finance.agreed_value","label":"Agreed project value","source":"projects","date":"created_on","unit":"money","perCurrency":true,"agg":"sum","value":"sum(r.agreed_value)","where":"r.agreed_value is not null and r.status <> 'cancelled'","restricted":"financial",
   "description":"Value agreed with clients for projects created in the period, per currency.","formula":"Sum of agreed value, projects created in the period (cancelled excluded), per currency.",
   "limitations":["Agreed value is what was entered on the project, not an invoice or a payment."]},
  {"id":"finance.estimated_cost","label":"Estimated cost","source":"projects","date":"created_on","unit":"money","perCurrency":true,"agg":"sum","value":"sum(r.estimated_cost)","where":"r.estimated_cost is not null and r.status <> 'cancelled'","restricted":"financial",
   "description":"Estimated costs entered on projects created in the period, per currency.","formula":"Sum of estimated cost, projects created in the period (cancelled excluded), per currency."},
  {"id":"finance.actual_cost","label":"Recorded cost","source":"projects","date":"created_on","unit":"money","perCurrency":true,"agg":"sum","value":"sum(r.actual_cost)","where":"r.actual_cost is not null and r.status <> 'cancelled'","restricted":"financial",
   "description":"Actual costs people recorded on projects created in the period, per currency.","formula":"Sum of actual cost, projects created in the period (cancelled excluded), per currency.",
   "limitations":["Only the single cost figure entered on each project; LeadFlow doesn't track expenses or time."]},
  {"id":"finance.estimated_profit","label":"Estimated gross profit","source":"projects","date":"created_on","unit":"money","perCurrency":true,"agg":"sum","value":"sum(r.estimated_profit)","where":"r.estimated_profit is not null and r.status <> 'cancelled'","restricted":"financial",
   "description":"Agreed value minus estimated cost, projects with both, per currency.","formula":"Sum of (agreed value − estimated cost), projects created in the period with both values, per currency.",
   "limitations":["An estimate: neither figure is an accounting record."]},
  {"id":"finance.actual_profit","label":"Gross profit from recorded cost","source":"projects","date":"created_on","unit":"money","perCurrency":true,"agg":"sum","value":"sum(r.actual_profit)","where":"r.actual_profit is not null and r.status <> 'cancelled'","restricted":"financial",
   "description":"Agreed value minus recorded cost, projects with both, per currency.","formula":"Sum of (agreed value − recorded actual cost), projects created in the period with both values, per currency.",
   "limitations":["Uses agreed value, not payments received; not accounting profit."]},
  {"id":"finance.budget_used","label":"Budget used","source":"projects","date":"created_on","unit":"percent","perCurrency":true,"agg":"custom","value":"round(100.0 * sum(r.actual_cost) / nullif(sum(r.estimated_cost), 0), 1)","where":"r.actual_cost is not null and r.estimated_cost is not null and r.status <> 'cancelled'","restricted":"financial","better":"down",
   "description":"Recorded cost as a share of estimated cost, projects with both, per currency.","formula":"Sum of recorded cost ÷ sum of estimated cost × 100, projects created in the period with both values, per currency."},
  {"id":"finance.over_budget","label":"Projects over budget","source":"projects","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.over_budget and r.status <> 'cancelled'","restricted":"financial","better":"down",
   "description":"Projects whose recorded cost is above the estimate.","formula":"Count of projects (current, not cancelled) with recorded cost greater than estimated cost."},
  {"id":"finance.invoiced","label":"Invoiced amount","source":"projects","available":false,"unit":"money","restricted":"financial",
   "reason":"LeadFlow has no invoices."},
  {"id":"finance.collected","label":"Collected revenue","source":"projects","available":false,"unit":"money","restricted":"financial",
   "reason":"LeadFlow has no payment records. Won deal value and agreed project value are not cash received."},
  {"id":"finance.recurring","label":"Recurring revenue","source":"projects","available":false,"unit":"money","restricted":"financial",
   "reason":"LeadFlow has no recurring billing records."},
  {"id":"finance.expenses","label":"Recorded expenses","source":"projects","available":false,"unit":"money","restricted":"financial",
   "reason":"LeadFlow doesn't track expenses; only one actual-cost figure per project."},

  {"id":"automation.active_workflows","label":"Active workflows","source":"workflows","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.status = 'active'",
   "description":"Published workflows that are on.","formula":"Count of workflows (current) with status Active."},
  {"id":"automation.paused_workflows","label":"Paused workflows","source":"workflows","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.status = 'paused'",
   "description":"Workflows that are paused.","formula":"Count of workflows (current) with status Paused."},
  {"id":"automation.attention_workflows","label":"Workflows needing attention","source":"workflows","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.attention","better":"down",
   "description":"Workflows flagged by a safety pause, throttling or repeated failures.","formula":"Count of workflows (current, not archived) with an attention flag."},
  {"id":"automation.runs","label":"Executions","source":"runs","date":"created_on","unit":"count","agg":"count","value":"count(*)",
   "description":"Live workflow runs started in the period.","formula":"Count of live runs started in the period. Test runs are excluded."},
  {"id":"automation.succeeded","label":"Successful executions","source":"runs","date":"created_on","unit":"count","agg":"count","value":"count(*)","where":"r.succeeded","better":"up",
   "description":"Runs that completed.","formula":"Count of live runs started in the period with status Completed (including runs whose conditions weren't met)."},
  {"id":"automation.failed","label":"Failed executions","source":"runs","date":"created_on","unit":"count","agg":"count","value":"count(*)","where":"r.failed","better":"down",
   "description":"Runs that failed or need attention.","formula":"Count of live runs started in the period with status Failed or Needs attention."},
  {"id":"automation.cancelled","label":"Cancelled executions","source":"runs","date":"created_on","unit":"count","agg":"count","value":"count(*)","where":"r.cancelled",
   "description":"Runs a person or a pause cancelled.","formula":"Count of live runs started in the period with status Cancelled."},
  {"id":"automation.waiting","label":"Waiting executions","source":"runs","date":null,"unit":"count","agg":"count","value":"count(*)","where":"r.status = 'waiting'",
   "description":"Runs waiting for a delay or an event now.","formula":"Count of live runs (current) with status Waiting."},
  {"id":"automation.success_rate","label":"Workflow success rate","source":"runs","date":"created_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.succeeded)","den":"count(*)","where":"r.succeeded or r.failed","numWhere":"r.succeeded","better":"up",
   "description":"Of finished runs, the share that completed.","formula":"Completed ÷ (completed + failed + needs attention) × 100, live runs started in the period. Cancelled and unfinished runs are left out."},
  {"id":"automation.failure_rate","label":"Failure rate","source":"runs","date":"created_on","unit":"percent","agg":"ratio","num":"count(*) filter (where r.failed)","den":"count(*)","where":"r.succeeded or r.failed","numWhere":"r.failed","better":"down",
   "description":"Of finished runs, the share that failed or need attention.","formula":"(Failed + needs attention) ÷ (completed + failed + needs attention) × 100, live runs started in the period."},
  {"id":"automation.avg_duration_seconds","label":"Average execution time","source":"runs","date":"created_on","unit":"seconds","agg":"avg","value":"round(avg(r.duration_seconds), 1)","where":"r.duration_seconds is not null","better":"down",
   "description":"Average seconds from a run's start to its end, including delays and waits.","formula":"Average of (completion time − start time), finished live runs started in the period.",
   "limitations":["Includes delays and waits a workflow is built with, so long values can be by design."]},
  {"id":"automation.retries","label":"Retries","source":"runs","date":"created_on","unit":"count","agg":"sum","value":"coalesce(sum(r.retries), 0)","better":"down",
   "description":"Step retries across runs.","formula":"Sum of retry counts of live runs started in the period."},
  {"id":"automation.failed_steps","label":"Failed steps","source":"steps","date":"started_on","unit":"count","agg":"count","value":"count(*)","where":"r.status = 'failed'","better":"down",
   "description":"Workflow steps that failed.","formula":"Count of failed steps of live runs, by the day the step ran."},
  {"id":"automation.ai_actions","label":"AI actions","source":"steps","date":"started_on","unit":"count","agg":"count","value":"count(*)","where":"r.action = 'outreach.generate_draft' and r.status = 'completed'",
   "description":"AI-written drafts created by workflows.","formula":"Count of completed Generate an outreach draft steps of live runs."},
  {"id":"automation.email_notifications","label":"Emails from workflows","source":"steps","date":"started_on","unit":"count","agg":"sum","value":"coalesce(sum(r.emailed), 0)","where":"r.action = 'notify.members' and r.status = 'completed'",
   "description":"Notification emails workflows queued for members.","formula":"Sum of emails queued by completed Notify members steps of live runs.",
   "limitations":["Counts emails queued; delivery is handled by the email worker."]},
  {"id":"automation.external_actions","label":"External actions","source":"steps","available":false,"unit":"count",
   "reason":"M13 workflows have no actions that call outside services (incoming webhooks are triggers, not actions)."},
  {"id":"automation.estimated_minutes_saved","label":"Estimated time saved","source":"runs","date":"created_on","unit":"minutes","agg":"sum","value":"coalesce(sum(r.minutes_estimate), 0)","where":"r.succeeded and r.minutes_estimate is not null","estimated":true,"better":"up",
   "description":"Successful runs × the minutes per run your team estimated for each workflow.","formula":"Sum over completed live runs started in the period of the workflow's estimated minutes per run.",
   "limitations":["An estimate entered by your team, not a measurement. Workflows without an estimate count as 0."]}
  ]$b$::jsonb
$$;

create function leadflow_private.analytics_metric(metric_id text) returns jsonb language sql immutable set search_path = '' as $$
  select x from jsonb_array_elements(leadflow_private.analytics_metrics()) x where x->>'id' = metric_id
$$;

-- The definition shown to people: no SQL, with the date field's label and whether this role can see it.
create function leadflow_private.analytics_public_metric(m jsonb, actor_role text) returns jsonb language sql immutable set search_path = '' as $$
  select (m - 'value' - 'num' - 'den' - 'where' - 'numWhere') || jsonb_build_object(
    'dateLabel', leadflow_private.analytics_sources()->(m->>'source')->'dates'->>(m->>'date'),
    'sourceLabel', leadflow_private.analytics_sources()->(m->>'source')->>'label',
    'available', coalesce((m->>'available')::boolean, true),
    'access', case when m->>'restricted' = 'financial' and actor_role not in ('owner','admin') then 'restricted' else 'ok' end,
    'limitations', coalesce(m->'limitations', '[]'::jsonb))
$$;

-- ---------- Periods ----------

-- Shifts a period back by whole months; a period ending on a month's last day ends on the earlier month's last day.
create function leadflow_private.analytics_shift(period_from date, period_to date, months integer) returns date[] language sql immutable set search_path = '' as $$
  select array[(period_from - make_interval(months => months))::date,
    case when period_to = (date_trunc('month', period_to) + interval '1 month - 1 day')::date
      then (date_trunc('month', period_to - make_interval(months => months)) + interval '1 month - 1 day')::date
      else (period_to - make_interval(months => months))::date end]
$$;

-- Resolves { preset, from, to, compare } against the workspace's today. Presets: today, yesterday, last_7_days,
-- last_30_days, last_90_days, this_month, previous_month, this_quarter, previous_quarter, this_year, previous_year, custom.
-- compare: none, previous_period (the same number of days just before), previous_month, previous_quarter, previous_year.
create function leadflow_private.analytics_resolve_period(spec jsonb, today date) returns jsonb language plpgsql immutable set search_path = '' as $$
declare preset text := coalesce(nullif(spec->>'preset', ''), 'last_30_days'); compare_mode text := coalesce(nullif(spec->>'compare', ''), 'previous_period');
  p_from date; p_to date; c date[];
begin
  if spec is not null and jsonb_typeof(spec) <> 'object' then raise exception 'Choose a reporting period.' using errcode = '22023'; end if;
  case preset
    when 'today' then p_from := today; p_to := today;
    when 'yesterday' then p_from := today - 1; p_to := today - 1;
    when 'last_7_days' then p_from := today - 6; p_to := today;
    when 'last_30_days' then p_from := today - 29; p_to := today;
    when 'last_90_days' then p_from := today - 89; p_to := today;
    when 'this_month' then p_from := date_trunc('month', today)::date; p_to := today;
    when 'previous_month' then p_from := (date_trunc('month', today) - interval '1 month')::date; p_to := (date_trunc('month', today) - interval '1 day')::date;
    when 'this_quarter' then p_from := date_trunc('quarter', today)::date; p_to := today;
    when 'previous_quarter' then p_from := (date_trunc('quarter', today) - interval '3 months')::date; p_to := (date_trunc('quarter', today) - interval '1 day')::date;
    when 'this_year' then p_from := date_trunc('year', today)::date; p_to := today;
    when 'previous_year' then p_from := (date_trunc('year', today) - interval '1 year')::date; p_to := (date_trunc('year', today) - interval '1 day')::date;
    when 'custom' then
      begin p_from := (spec->>'from')::date; p_to := (spec->>'to')::date;
      exception when others then raise exception 'Enter the custom period as two dates.' using errcode = '22023'; end;
      if p_from is null or p_to is null then raise exception 'Enter the custom period as two dates.' using errcode = '22023'; end if;
    else raise exception 'Unknown reporting period.' using errcode = '22023';
  end case;
  if p_from > p_to then raise exception 'The period starts after it ends.' using errcode = '22023'; end if;
  if p_to - p_from > 3660 then raise exception 'Choose a period of up to ten years.' using errcode = '22023'; end if;
  if p_from < date '1990-01-01' or p_to > date '2200-01-01' then raise exception 'Choose dates between 1990 and 2200.' using errcode = '22023'; end if;
  c := case compare_mode
    when 'none' then null
    when 'previous_period' then array[p_from - (p_to - p_from + 1), p_from - 1]
    when 'previous_month' then leadflow_private.analytics_shift(p_from, p_to, 1)
    when 'previous_quarter' then leadflow_private.analytics_shift(p_from, p_to, 3)
    when 'previous_year' then leadflow_private.analytics_shift(p_from, p_to, 12)
  end;
  if compare_mode not in ('none','previous_period','previous_month','previous_quarter','previous_year') then raise exception 'Unknown comparison.' using errcode = '22023'; end if;
  return jsonb_build_object('preset', preset, 'from', p_from, 'to', p_to, 'days', p_to - p_from + 1, 'today', today,
    'compare', case when c is null then null else jsonb_build_object('mode', compare_mode, 'from', c[1], 'to', c[2]) end);
end $$;

-- ---------- Engine ----------

-- The where clause of a metric: its own condition, the period on its date field, and allow-listed filters. Column names
-- come from the registry and are quoted with %I; filter values are passed as the parameter $6, never spliced in.
create function leadflow_private.analytics_where(m jsonb, filters jsonb, actor_role text, with_period boolean) returns text
language plpgsql immutable set search_path = '' as $$
declare dims jsonb := leadflow_private.analytics_sources()->(m->>'source')->'dimensions'; conds text[] := '{}'; f record;
begin
  if m->>'where' is not null then conds := conds || ('(' || (m->>'where') || ')'); end if;
  if with_period and m->>'date' is not null then conds := conds || format('r.%I between $4 and $5', m->>'date'); end if;
  if filters is not null and filters <> '{}'::jsonb and filters <> 'null'::jsonb then
    if jsonb_typeof(filters) <> 'object' then raise exception 'Filters must be an object.' using errcode = '22023'; end if;
    if (select count(*) from jsonb_object_keys(filters)) > 6 then raise exception 'Use up to six filters.' using errcode = '22023'; end if;
    for f in select x.key, x.value from jsonb_each(filters) x loop
      if not dims ? f.key then raise exception 'You can’t filter % by “%”.', lower(leadflow_private.analytics_sources()->(m->>'source')->>'label'), left(f.key, 40) using errcode = '22023'; end if;
      if dims->f.key->>'restricted' = 'performance' and actor_role not in ('owner','admin') then
        raise exception 'Only workspace owners and admins can filter or group by person.' using errcode = '42501'; end if;
      if jsonb_typeof(f.value) <> 'array' or jsonb_array_length(f.value) not between 1 and 25
        or exists (select 1 from jsonb_array_elements(f.value) e where jsonb_typeof(e) <> 'string' or length(e #>> '{}') > 200) then
        raise exception 'Each filter takes 1 to 25 values.' using errcode = '22023'; end if;
      conds := conds || format('coalesce(r.%I::text, %L) = any(array(select jsonb_array_elements_text($6->%L)))', f.key, 'Not recorded', f.key);
    end loop;
  end if;
  return case when cardinality(conds) = 0 then '' else ' where ' || array_to_string(conds, ' and ') end;
end $$;

-- Evaluates one registered metric for one workspace: a value (with numerator and denominator for rates), amounts per
-- currency, groups by one dimension, or a time series. The only SQL that runs is assembled from the registry.
create function leadflow_private.analytics_eval(ws uuid, actor_role text, metric_id text, period_from date, period_to date, filters jsonb, group_by text,
  bucket text, max_groups integer, sort_order text, today date, tz text) returns jsonb
language plpgsql stable set search_path = '' as $$
declare m jsonb := leadflow_private.analytics_metric(metric_id); dims jsonb; from_sql text; where_sql text; value_sql text; num_sql text := 'null::numeric';
  den_sql text := 'null::numeric'; per_currency boolean; zero_fill boolean; date_col text; order_col text; sort_sql text; stmt text; output jsonb; points integer;
begin
  if m is null then raise exception 'Unknown metric “%”.', left(coalesce(metric_id, ''), 60) using errcode = '22023'; end if;
  if not coalesce((m->>'available')::boolean, true) then return jsonb_build_object('available', false, 'reason', m->>'reason'); end if;
  if m->>'restricted' = 'financial' and actor_role not in ('owner','admin') then
    return jsonb_build_object('restricted', true, 'reason', 'Financial figures are visible to workspace owners and admins.'); end if;
  dims := leadflow_private.analytics_sources()->(m->>'source')->'dimensions';
  date_col := m->>'date';
  per_currency := coalesce((m->>'perCurrency')::boolean, false);
  zero_fill := m->>'agg' in ('count','sum');
  if date_col is not null and (period_from is null or period_to is null) then raise exception 'Choose a reporting period.' using errcode = '22023'; end if;
  from_sql := format(' from leadflow_private.%I($1, $2, $3) r', 'analytics_src_' || (m->>'source'));
  where_sql := leadflow_private.analytics_where(m, filters, actor_role, true);
  if m->>'agg' = 'ratio' then
    num_sql := m->>'num'; den_sql := m->>'den';
    value_sql := format('round(100.0 * (%s) / nullif((%s), 0), 1)', num_sql, den_sql);
  else value_sql := m->>'value';
  end if;
  max_groups := least(greatest(coalesce(max_groups, 10), 1), 50);

  if group_by is not null and bucket is not null then raise exception 'Group by a field or by time, not both.' using errcode = '22023'; end if;
  if group_by is not null then
    if not dims ? group_by then raise exception 'You can’t group % by “%”.', lower(leadflow_private.analytics_sources()->(m->>'source')->>'label'), left(group_by, 40) using errcode = '22023'; end if;
    if dims->group_by->>'restricted' = 'performance' and actor_role not in ('owner','admin') then
      return jsonb_build_object('restricted', true, 'reason', 'Only workspace owners and admins can compare people.'); end if;
    order_col := coalesce(dims->group_by->>'order', group_by);
    sort_sql := case coalesce(sort_order, 'value_desc') when 'value_asc' then 'value asc nulls last, key' when 'label' then 'key'
      when 'natural' then 'ord, key' when 'value_desc' then 'value desc nulls last, key' else null end;
    if sort_sql is null then raise exception 'Unknown sort order.' using errcode = '22023'; end if;
    stmt := format('select coalesce(jsonb_agg(jsonb_build_object(''key'', g.key, ''currency'', g.currency, ''value'', g.value, ''numerator'', g.num, ''denominator'', g.den, ''count'', g.n) order by g.pos), ''[]'') from (
      select x.*, row_number() over () as pos from (select coalesce(r.%I::text, ''Not recorded'') as key, %s as currency, %s as value, %s as num, %s as den, count(*) as n, min(r.%I) as ord
        %s %s group by 1, 2 order by %s limit %s) x) g',
      group_by, case when per_currency then 'r.currency' else 'null::text' end, value_sql, num_sql, den_sql, order_col, from_sql, where_sql, sort_sql, max_groups);
    execute stmt into output using ws, today, tz, period_from, period_to, filters;
    return jsonb_build_object('groups', output, 'groupBy', group_by);
  end if;

  if bucket is not null then
    if date_col is null then raise exception 'This metric is the current state; it has no history to chart over time.' using errcode = '22023'; end if;
    if bucket not in ('day','week','month') then raise exception 'Choose day, week or month.' using errcode = '22023'; end if;
    points := case bucket when 'day' then period_to - period_from + 1 when 'week' then (period_to - period_from) / 7 + 2
      else (extract(year from period_to)::integer - extract(year from period_from)::integer) * 12 + extract(month from period_to)::integer - extract(month from period_from)::integer + 1 end;
    if points > 400 then raise exception 'That is too many points to chart: choose weeks or months.' using errcode = '22023'; end if;
    stmt := format('with s as (select generate_series(date_trunc(%1$L, $4::timestamp), date_trunc(%1$L, $5::timestamp), %2$L::interval)::date as b),
      v as (select date_trunc(%1$L, r.%3$I::timestamp)::date as b, %4$s as currency, %5$s as value, %6$s as num, %7$s as den, count(*) as n %8$s %9$s group by 1, 2),
      cur as (select distinct v.currency from v union select null::text where not %10$s)
      select coalesce(jsonb_agg(jsonb_build_object(''bucket'', s.b, ''currency'', cur.currency, ''value'', %11$s, ''numerator'', v.num, ''denominator'', v.den, ''count'', coalesce(v.n, 0))
        order by cur.currency nulls first, s.b), ''[]'') from s cross join cur left join v on v.b = s.b and v.currency is not distinct from cur.currency',
      bucket, '1 ' || bucket, date_col, case when per_currency then 'r.currency' else 'null::text' end, value_sql, num_sql, den_sql, from_sql, where_sql,
      case when per_currency then 'true' else 'false' end, case when zero_fill then 'coalesce(v.value, 0)' else 'v.value' end);
    execute stmt into output using ws, today, tz, period_from, period_to, filters;
    return jsonb_build_object('series', output, 'interval', bucket);
  end if;

  if per_currency then
    stmt := format('select coalesce(jsonb_agg(jsonb_build_object(''currency'', t.currency, ''value'', t.value, ''count'', t.n) order by t.currency), ''[]'') from (
      select r.currency as currency, %s as value, count(*) as n %s %s group by r.currency) t', value_sql, from_sql, where_sql);
    execute stmt into output using ws, today, tz, period_from, period_to, filters;
    return jsonb_build_object('byCurrency', output);
  end if;
  stmt := format('select jsonb_build_object(''value'', %s, ''numerator'', %s, ''denominator'', %s, ''count'', count(*)) %s %s', value_sql, num_sql, den_sql, from_sql, where_sql);
  execute stmt into output using ws, today, tz, period_from, period_to, filters;
  return output;
end $$;

-- Change between two values: absolute and, when the earlier value isn't zero, percent.
create function leadflow_private.analytics_change(current_value numeric, earlier numeric) returns jsonb language sql immutable set search_path = '' as $$
  select case when current_value is null or earlier is null then null else jsonb_build_object('change', current_value - earlier,
    'changePct', case when earlier <> 0 then round((current_value - earlier) / abs(earlier) * 100, 1) end) end
$$;

-- One query: { metric, groupBy, interval ('auto' picks day, week or month from the period's length), filters, sort, limit },
-- for a resolved period, with the comparison period when the metric has a date field and the query isn't a time series.
create function leadflow_private.analytics_run(ws uuid, actor_role text, query jsonb, period jsonb, today date, tz text) returns jsonb
language plpgsql stable set search_path = '' as $$
declare metric_id text := query->>'metric'; m jsonb := leadflow_private.analytics_metric(query->>'metric'); bucket text := nullif(query->>'interval', '');
  group_by text := nullif(query->>'groupBy', ''); result jsonb; earlier jsonb; output jsonb; p_from date := (period->>'from')::date; p_to date := (period->>'to')::date;
begin
  if m is null then raise exception 'Unknown metric “%”.', left(coalesce(metric_id, ''), 60) using errcode = '22023'; end if;
  if bucket = 'auto' then bucket := case when p_to - p_from <= 31 then 'day' when p_to - p_from <= 190 then 'week' else 'month' end; end if;
  if query->'limit' is not null and jsonb_typeof(query->'limit') not in ('number','null') then raise exception 'The limit must be a number.' using errcode = '22023'; end if;
  result := leadflow_private.analytics_eval(ws, actor_role, metric_id, p_from, p_to, query->'filters', group_by, bucket, (query->>'limit')::integer, query->>'sort', today, tz);
  output := jsonb_build_object('metric', leadflow_private.analytics_public_metric(m, actor_role), 'result', result,
    'scope', case when m->>'date' is null then 'current' else 'period' end);
  if period->'compare' is not null and period->'compare' <> 'null'::jsonb and m->>'date' is not null and bucket is null
    and not (result ? 'restricted') and not (result ? 'available') then
    earlier := leadflow_private.analytics_eval(ws, actor_role, metric_id, (period->'compare'->>'from')::date, (period->'compare'->>'to')::date, query->'filters', group_by, null,
      50, query->>'sort', today, tz);
    output := output || jsonb_build_object('compare', earlier);
    if result ? 'value' then
      output := output || jsonb_build_object('change', leadflow_private.analytics_change((result->>'value')::numeric, (earlier->>'value')::numeric));
    elsif result ? 'byCurrency' then
      output := output || jsonb_build_object('changeByCurrency', coalesce((select jsonb_agg(jsonb_build_object('currency', c.currency) ||
          coalesce(leadflow_private.analytics_change(coalesce(cur.v, 0), coalesce(old.v, 0)), '{}')) from
        (select x->>'currency' as currency from jsonb_array_elements(result->'byCurrency') x union select x->>'currency' from jsonb_array_elements(earlier->'byCurrency') x) c
        left join lateral (select (x->>'value')::numeric as v from jsonb_array_elements(result->'byCurrency') x where x->>'currency' = c.currency) cur on true
        left join lateral (select (x->>'value')::numeric as v from jsonb_array_elements(earlier->'byCurrency') x where x->>'currency' = c.currency) old on true), '[]'));
    elsif result ? 'groups' then
      output := jsonb_set(output, '{result,groups}', coalesce((select jsonb_agg(g || jsonb_build_object('compareValue',
          (select e->'value' from jsonb_array_elements(earlier->'groups') e where e->>'key' = g->>'key' and e->>'currency' is not distinct from g->>'currency' limit 1)) order by i)
        from jsonb_array_elements(result->'groups') with ordinality as x(g, i)), '[]'));
    end if;
  end if;
  return output;
end $$;

-- ---------- Sections ----------
-- What each Analytics Center section shows: [key, metric, groupBy, interval, limit, sort]. The screens lay these out by
-- key; every number comes from the engine.
create function leadflow_private.analytics_sections() returns jsonb language sql immutable set search_path = '' as $$
  select $json${
  "overview":[["leads_created","leads.created"],["leads_discovered","leads.discovered"],["leads_qualified","leads.qualified"],["leads_followup","leads.awaiting_followup"],
    ["leads_conversion","leads.conversion_rate"],["leads_closed_conversion","leads.closed_conversion"],["leads_by_source","leads.created","source",null,6],["leads_trend","leads.created",null,"auto"],
    ["open_deals","sales.open_deals"],["pipeline","sales.pipeline_value"],["weighted","sales.weighted_pipeline"],["won_value","sales.won_value"],["lost_value","sales.lost_value"],
    ["win_rate","sales.win_rate"],["avg_won","sales.avg_won_value"],["cycle","sales.avg_cycle_days"],
    ["clients_total","clients.total"],["clients_active","clients.active"],["clients_new","clients.new"],["clients_paused","clients.paused"],["clients_completed","clients.completed"],
    ["onboarding_rate","clients.onboarding_rate"],
    ["projects_active","projects.active"],["projects_completed","projects.completed"],["projects_overdue","projects.overdue"],["projects_at_risk","projects.at_risk"],
    ["deliverables_completed","deliverables.completed"],["tasks_overdue","tasks.overdue"],["milestones_on_time","milestones.on_time_rate"],
    ["workflows_active","automation.active_workflows"],["runs","automation.runs"],["runs_succeeded","automation.succeeded"],["runs_failed","automation.failed"],
    ["success_rate","automation.success_rate"],["top_workflows","automation.runs","workflow",null,5]],
  "leads":[["created","leads.created"],["discovered","leads.discovered"],["imported","leads.imported"],["direct","leads.added_directly"],["qualified","leads.qualified"],
    ["disqualified","leads.disqualified"],["qualification_rate","leads.qualification_rate"],["with_website","leads.with_website"],["with_opportunity","leads.with_opportunity"],
    ["with_contacts","leads.with_contacts"],["awaiting_analysis","leads.awaiting_analysis"],["with_deal","leads.with_deal"],["closed_conversion","leads.closed_conversion"],["to_deal","leads.to_deal_rate"],
    ["to_client","leads.to_client_rate"],["duplicates","leads.duplicates_prevented"],
    ["trend","leads.created",null,"auto"],["qualification_trend","leads.qualification_rate",null,"auto"],
    ["by_status","leads.created","status",null,10,"natural"],["by_industry","leads.created","industry",null,10],["by_country","leads.created","country",null,10],
    ["by_origin","leads.created","origin",null,5],
    ["source_leads","leads.created","source",null,20],["source_qualified","leads.qualified","source",null,20],["source_deals","sales.deals_created","lead_source",null,20],
    ["source_won","sales.won_deals","lead_source",null,20],["source_won_value","sales.won_value","lead_source",null,40],
    ["opp_identified","opportunities.identified"],["opp_accepted","opportunities.accepted"],["opp_dismissed","opportunities.dismissed"],["opp_unreviewed","opportunities.unreviewed"],
    ["opp_acceptance","opportunities.acceptance_rate"],["opp_with_deal","opportunities.with_deal"],["opp_with_won","opportunities.with_won_deal"],
    ["opp_by_type","opportunities.identified","type",null,14],["opp_by_industry","opportunities.identified","industry",null,10],["opp_by_country","opportunities.identified","country",null,10],
    ["opp_by_confidence","opportunities.identified","confidence",null,3],["opp_by_review","opportunities.identified","review",null,4],
    ["service_identified","opportunities.identified","service",null,20],["service_accepted","opportunities.accepted","service",null,20],
    ["service_deals","sales.deals_created","service",null,20],["service_won","sales.won_deals","service",null,20],["service_won_value","sales.won_value","service",null,40]],
  "sales":[["open_deals","sales.open_deals"],["pipeline","sales.pipeline_value"],["weighted","sales.weighted_pipeline"],["created","sales.deals_created"],["won","sales.won_deals"],
    ["lost","sales.lost_deals"],["won_value","sales.won_value"],["lost_value","sales.lost_value"],["win_rate","sales.win_rate"],["loss_rate","sales.loss_rate"],
    ["avg_won","sales.avg_won_value"],["cycle","sales.avg_cycle_days"],["closing_soon","sales.closing_soon"],["overdue_close","sales.overdue_close"],["stale","sales.stale_deals"],
    ["proposal_win","sales.proposal_win_rate"],["lead_to_deal","leads.to_deal_rate"],["qualified_to_deal","leads.qualified_to_deal"],["meetings","sales.meetings_held"],
    ["stage_count","sales.open_deals","stage",null,20,"natural"],["stage_value","sales.pipeline_value","stage",null,40,"natural"],
    ["stage_entries","sales.stage_entries","stage",null,20,"natural"],["stage_days","sales.avg_days_in_stage","stage",null,20,"natural"],
    ["stage_win","sales.stage_win_rate","stage",null,20,"natural"],
    ["won_trend","sales.won_value",null,"auto"],["created_trend","sales.deals_created",null,"auto"],["lost_trend","sales.lost_deals",null,"auto"],
    ["lost_reasons","sales.lost_deals","lost_reason",null,20],["lost_reason_value","sales.lost_value","lost_reason",null,40],["lost_by_service","sales.lost_deals","service",null,10],
    ["lost_by_source","sales.lost_deals","lead_source",null,10],
    ["owner_created","sales.deals_created","owner",null,20],["owner_won","sales.won_deals","owner",null,20],["owner_lost","sales.lost_deals","owner",null,20],
    ["owner_win_rate","sales.win_rate","owner",null,20],["owner_avg","sales.avg_won_value","owner",null,40],["owner_cycle","sales.avg_cycle_days","owner",null,20],
    ["owner_pipeline","sales.pipeline_value","owner",null,40]],
  "outreach":[["drafts","outreach.drafts"],["ready","outreach.ready"],["sent","outreach.marked_sent"],["replies","outreach.replies"],["response_rate","outreach.response_rate"],
    ["deals","outreach.deals"],["deals_won","outreach.deals_won"],["won_value","outreach.won_value"],["meetings","outreach.meetings"],
    ["confirmed","outreach.confirmed_sent"],["delivered","outreach.delivered"],["copied","outreach.copied"],["positive","outreach.positive_replies"],
    ["channel_drafts","outreach.drafts","channel",null,6],["channel_sent","outreach.marked_sent","channel",null,6],["channel_replies","outreach.replies","channel",null,6],
    ["channel_rate","outreach.response_rate","channel",null,6],["by_service","outreach.marked_sent","service",null,10],["by_source","outreach.marked_sent","lead_source",null,10],
    ["drafts_trend","outreach.drafts",null,"auto"],["sent_trend","outreach.marked_sent",null,"auto"],["replies_trend","outreach.replies",null,"auto"]],
  "clients":[["total","clients.total"],["new","clients.new"],["onboarding","clients.onboarding"],["active","clients.active"],["paused","clients.paused"],["completed","clients.completed"],
    ["archived","clients.archived"],["onboarding_rate","clients.onboarding_rate"],["onboarded","clients.onboardings_completed"],["won_to_client","clients.avg_won_to_client_days"],
    ["to_onboard","clients.avg_days_to_onboard"],["to_project","clients.avg_onboard_to_project_days"],["project_duration","projects.avg_duration_days"],
    ["satisfaction","clients.satisfaction"],
    ["by_industry","clients.total","industry",null,10],["by_country","clients.total","country",null,10],["by_service","clients.total","service",null,10],
    ["new_trend","clients.new",null,"auto"],
    ["shared","deliverables.shared"],["pending_reviews","reviews.pending"],["overdue_reviews","reviews.overdue"],["turnaround","reviews.avg_turnaround_hours"],
    ["feedback","feedback.submitted"],["open_feedback","feedback.open"],["revisions","reviews.changes_requested"],["approvals","reviews.approvals"],
    ["activations","clients.portal_activations"],["portal_people","clients.portal_people_active"]],
  "delivery":[["total","projects.total"],["active","projects.active"],["planning","projects.planning"],["on_hold","projects.on_hold"],["completed","projects.completed"],
    ["at_risk","projects.at_risk"],["delayed","projects.delayed"],["overdue","projects.overdue"],["duration","projects.avg_duration_days"],["delay","projects.avg_delay_days"],
    ["on_time","projects.on_time_rate"],["rescheduled","projects.rescheduled"],
    ["by_type","projects.total","type",null,11],["by_client","projects.total","client",null,10],["by_service","projects.total","service",null,10],["by_health","projects.total","health",null,8],
    ["milestones","milestones.total"],["milestones_completed","milestones.completed"],["milestones_overdue","milestones.overdue"],["milestones_on_time","milestones.on_time_rate"],
    ["milestones_on_time_current","milestones.on_time_rate_current"],["milestones_rescheduled","milestones.rescheduled"],
    ["deliverables","deliverables.total"],["deliverables_completed","deliverables.completed"],["deliverables_overdue","deliverables.overdue"],
    ["deliverables_approved","deliverables.approved"],["revisions","deliverables.avg_revisions"],["pending_reviews","reviews.pending"],["approval_time","reviews.avg_approval_hours"],
    ["revision_requests","reviews.changes_requested"],
    ["tasks_open","tasks.open"],["tasks_overdue","tasks.overdue"],["tasks_blocked","tasks.blocked"],["tasks_completed","tasks.completed"],["task_rate","tasks.completion_rate"],
    ["tasks_trend","tasks.completed",null,"auto"],["milestones_trend","milestones.completed",null,"auto"]],
  "finance":[["won_value","sales.won_value"],["pipeline","sales.pipeline_value"],["weighted","sales.weighted_pipeline"],["lost_value","sales.lost_value"],
    ["agreed","finance.agreed_value"],["estimated_cost","finance.estimated_cost"],["actual_cost","finance.actual_cost"],["estimated_profit","finance.estimated_profit"],
    ["actual_profit","finance.actual_profit"],["budget_used","finance.budget_used"],["over_budget","finance.over_budget"],
    ["invoiced","finance.invoiced"],["collected","finance.collected"],["recurring","finance.recurring"],["expenses","finance.expenses"],
    ["won_by_service","sales.won_value","service",null,40],["agreed_by_client","finance.agreed_value","client",null,40],["agreed_by_type","finance.agreed_value","type",null,40],
    ["won_trend","sales.won_value",null,"auto"]],
  "automation":[["active","automation.active_workflows"],["paused","automation.paused_workflows"],["attention","automation.attention_workflows"],["runs","automation.runs"],
    ["succeeded","automation.succeeded"],["failed","automation.failed"],["cancelled","automation.cancelled"],["waiting","automation.waiting"],["success_rate","automation.success_rate"],
    ["duration","automation.avg_duration_seconds"],["retries","automation.retries"],["ai","automation.ai_actions"],["emails","automation.email_notifications"],
    ["external","automation.external_actions"],["saved","automation.estimated_minutes_saved"],
    ["by_workflow","automation.runs","workflow",null,10],["failed_by_workflow","automation.failed","workflow",null,10],["failure_rate_by_workflow","automation.failure_rate","workflow",null,10],
    ["retries_by_workflow","automation.retries","workflow",null,10],["duration_by_workflow","automation.avg_duration_seconds","workflow",null,10],
    ["failed_steps","automation.failed_steps","action",null,10],["errors","automation.failed","error_code",null,10],["saved_by_workflow","automation.estimated_minutes_saved","workflow",null,10],
    ["runs_trend","automation.runs",null,"auto"],["failed_trend","automation.failed",null,"auto"]],
  "insights":[["leads_created","leads.created"],["leads_qualified","leads.qualified"],["qualification_rate","leads.qualification_rate"],["leads_by_source","leads.created","source",null,5],
    ["qualified_by_source","leads.qualified","source",null,5],["deals_won","sales.won_deals"],["won_value","sales.won_value"],["win_rate","sales.win_rate"],
    ["pipeline","sales.pipeline_value"],["stale_deals","sales.stale_deals"],["stage_days","sales.avg_days_in_stage","stage",null,10,"natural"],
    ["lost_reasons","sales.lost_deals","lost_reason",null,5],["opportunities_by_type","opportunities.identified","type",null,5],["replies","outreach.replies"],
    ["response_rate","outreach.response_rate"],["pending_reviews","reviews.pending"],["approval_time","reviews.avg_approval_hours"],["projects_overdue","projects.overdue"],
    ["projects_delayed","projects.delayed"],["delay_by_type","projects.avg_delay_days","type",null,5],["milestones_on_time","milestones.on_time_rate"],
    ["tasks_overdue","tasks.overdue"],["runs","automation.runs"],["failure_rate","automation.failure_rate"],["failed_by_workflow","automation.failed","workflow",null,5]]
  }$json$::jsonb
$$;

-- ---------- Member functions ----------

-- The registry for the report builder, the assistant and metric tooltips, without SQL.
create function public.analytics_catalog(target_workspace uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin','member']);
begin
  return jsonb_build_object('role', actor_role, 'timezone', leadflow_private.analytics_tz(target_workspace), 'today', leadflow_private.project_today(target_workspace),
    'sources', (select jsonb_object_agg(s.key, jsonb_build_object('label', s.value->'label', 'description', s.value->'description', 'dates', s.value->'dates',
      'dimensions', s.value->'dimensions', 'records', s.value->'records')) from jsonb_each(leadflow_private.analytics_sources()) s),
    'metrics', (select jsonb_agg(leadflow_private.analytics_public_metric(m, actor_role) order by i) from jsonb_array_elements(leadflow_private.analytics_metrics()) with ordinality x(m, i)),
    'presets', '["today","yesterday","last_7_days","last_30_days","last_90_days","this_month","previous_month","this_quarter","previous_quarter","this_year","previous_year","custom"]'::jsonb,
    'compares', '["previous_period","previous_month","previous_quarter","previous_year","none"]'::jsonb);
end $$;

-- One metric for a period: { metric, period, groupBy, interval, filters, sort, limit }.
create function public.analytics_query(target_workspace uuid, query jsonb) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin','member']); today date := leadflow_private.project_today(target_workspace);
  tz text := leadflow_private.analytics_tz(target_workspace); period jsonb;
begin
  if query is null or jsonb_typeof(query) <> 'object' then raise exception 'Send a query object.' using errcode = '22023'; end if;
  period := leadflow_private.analytics_resolve_period(query->'period', today);
  return leadflow_private.analytics_run(target_workspace, actor_role, query, period, today, tz)
    || jsonb_build_object('period', period, 'timezone', tz, 'generatedAt', now(), 'freshness', 'live');
end $$;

-- A whole Analytics Center section in one round trip.
create function public.analytics_dashboard(target_workspace uuid, section text, period_spec jsonb) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin','member']); today date := leadflow_private.project_today(target_workspace);
  tz text := leadflow_private.analytics_tz(target_workspace); period jsonb; items jsonb := leadflow_private.analytics_sections()->section; item jsonb; output jsonb := '{}';
begin
  if items is null then raise exception 'Unknown analytics section.' using errcode = '22023'; end if;
  period := leadflow_private.analytics_resolve_period(period_spec, today);
  for item in select x from jsonb_array_elements(items) x loop
    output := output || jsonb_build_object(item->>0, leadflow_private.analytics_run(target_workspace, actor_role,
      jsonb_build_object('metric', item->>1, 'groupBy', item->>2, 'interval', item->>3, 'limit', item->4, 'sort', item->>5), period, today, tz));
  end loop;
  return jsonb_build_object('section', section, 'role', actor_role, 'period', period, 'timezone', tz, 'generatedAt', now(), 'freshness', 'live', 'items', output);
end $$;

-- The records behind a metric, a group or a time bucket, a page at a time: { metric, period, filters, groupBy, groupKey,
-- interval, bucket, page, pageSize }. Financial columns are left out for members.
create function public.analytics_records(target_workspace uuid, query jsonb) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin','member']); today date := leadflow_private.project_today(target_workspace);
  tz text := leadflow_private.analytics_tz(target_workspace); period jsonb; m jsonb := leadflow_private.analytics_metric(query->>'metric'); src jsonb; where_sql text;
  group_by text := nullif(query->>'groupBy', ''); bucket text := nullif(query->>'interval', ''); page_size integer; page_number integer; columns jsonb; values_sql text;
  stmt text; output jsonb; sort_col text;
begin
  if m is null then raise exception 'Unknown metric.' using errcode = '22023'; end if;
  if not coalesce((m->>'available')::boolean, true) then raise exception '%', m->>'reason' using errcode = '22023'; end if;
  if m->>'restricted' = 'financial' and actor_role not in ('owner','admin') then raise exception 'Financial figures are visible to workspace owners and admins.' using errcode = '42501'; end if;
  src := leadflow_private.analytics_sources()->(m->>'source');
  period := leadflow_private.analytics_resolve_period(query->'period', today);
  where_sql := leadflow_private.analytics_where(m, query->'filters', actor_role, true);
  if group_by is not null then
    if not src->'dimensions' ? group_by then raise exception 'Unknown field.' using errcode = '22023'; end if;
    if src->'dimensions'->group_by->>'restricted' = 'performance' and actor_role not in ('owner','admin') then raise exception 'Only workspace owners and admins can compare people.' using errcode = '42501'; end if;
    where_sql := where_sql || case when where_sql = '' then ' where ' else ' and ' end || format('coalesce(r.%I::text, %L) = $7', group_by, 'Not recorded');
  end if;
  if bucket is not null then
    if m->>'date' is null or bucket not in ('day','week','month') then raise exception 'Unknown interval.' using errcode = '22023'; end if;
    where_sql := where_sql || case when where_sql = '' then ' where ' else ' and ' end || format('date_trunc(%L, r.%I::timestamp)::date = $8', bucket, m->>'date');
  end if;
  page_size := least(greatest(coalesce((query->>'pageSize')::integer, 25), 1), 100);
  page_number := greatest(coalesce((query->>'page')::integer, 0), 0);
  select jsonb_agg(jsonb_build_object('key', c->>0, 'label', c->>1, 'type', coalesce(c->>2, 'text')) order by i) into columns
    from jsonb_array_elements(src->'records') with ordinality x(c, i) where c->>3 is distinct from 'financial' or actor_role in ('owner','admin');
  select string_agg(format('%L, r.%I', c->>'key', c->>'key'), ', ') into values_sql from jsonb_array_elements(columns) c;
  sort_col := coalesce(m->>'date', 'label');
  stmt := format('select jsonb_build_object(''total'', coalesce(max(t.total), 0), ''rows'', coalesce(jsonb_agg(t.row order by t.pos), ''[]'')) from (
    select jsonb_build_object(''id'', r.id, ''label'', r.label, ''link'', jsonb_build_object(''type'', r.link_type, ''id'', r.link_id, ''extra'', r.link_extra), ''values'', jsonb_build_object(%s)) as row,
      count(*) over () as total, row_number() over (order by r.%I desc nulls last, r.label, r.id) as pos %s %s order by r.%I desc nulls last, r.label, r.id offset %s limit %s) t',
    values_sql, sort_col, format(' from leadflow_private.%I($1, $2, $3) r', 'analytics_src_' || (m->>'source')), where_sql, sort_col, page_number * page_size, page_size);
  execute stmt into output using target_workspace, today, tz, (period->>'from')::date, (period->>'to')::date, query->'filters', query->>'groupKey',
    case when query->>'bucket' ~ '^\d{4}-\d{2}-\d{2}$' then (query->>'bucket')::date end;
  return output || jsonb_build_object('columns', columns, 'page', page_number, 'pageSize', page_size, 'metric', leadflow_private.analytics_public_metric(m, actor_role),
    'period', period, 'scope', case when m->>'date' is null then 'current' else 'period' end, 'generatedAt', now());
end $$;

-- Values present in one dimension of a source, for the report builder's filters.
create function public.analytics_dimension_values(target_workspace uuid, source_key text, dimension text) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin','member']); src jsonb := leadflow_private.analytics_sources()->source_key; output jsonb;
begin
  if src is null or not src->'dimensions' ? dimension then raise exception 'Unknown field.' using errcode = '22023'; end if;
  if src->'dimensions'->dimension->>'restricted' = 'performance' and actor_role not in ('owner','admin') then raise exception 'Only workspace owners and admins can compare people.' using errcode = '42501'; end if;
  execute format('select coalesce(jsonb_agg(v order by v), ''[]'') from (select distinct coalesce(r.%I::text, %L) as v from leadflow_private.%I($1, $2, $3) r limit 200) t',
    dimension, 'Not recorded', 'analytics_src_' || source_key)
    into output using target_workspace, leadflow_private.project_today(target_workspace), leadflow_private.analytics_tz(target_workspace);
  return output;
end $$;

-- Operational client health: measurable delivery signals per client, not satisfaction. Rules are returned with the result.
create function public.analytics_client_health(target_workspace uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin','member']); today date := leadflow_private.project_today(target_workspace);
  rows_out jsonb;
begin
  with c as (select x.* from leadflow_private.clients x where x.workspace_id = target_workspace and x.status in ('onboarding','active','paused')),
  sig as (select c.id, c.name, c.status,
    (select count(*) from leadflow_private.project_milestones m join leadflow_private.projects p on p.id = m.project_id
      where p.client_id = c.id and p.status not in ('completed','cancelled') and m.status not in ('completed','cancelled') and m.due_date < today) as overdue_milestones,
    (select count(*) from leadflow_private.deliverable_feedback f join leadflow_private.projects p on p.id = f.project_id
      where p.client_id = c.id and f.status in ('open','acknowledged','clarification_requested') and f.created_at < now() - interval '7 days') as unresolved_feedback,
    (select count(*) from leadflow_private.deliverable_reviews r join leadflow_private.projects p on p.id = r.project_id
      where p.client_id = c.id and r.status = 'open' and r.created_at < now() - interval '7 days') as long_pending_approvals,
    (select count(*) from leadflow_private.deliverable_reviews r join leadflow_private.projects p on p.id = r.project_id
      where p.client_id = c.id and r.status = 'open' and r.due_date < today)
      + (select count(*) from leadflow_private.onboarding_requests o where o.workspace_id = target_workspace and o.client_id = c.id and o.status = 'active' and o.due_date < today) as overdue_client_actions,
    (select count(*) from leadflow_private.projects p where p.client_id = c.id and p.status = 'on_hold') as projects_on_hold,
    case when exists (select 1 from leadflow_private.projects p where p.client_id = c.id and p.status not in ('completed','cancelled'))
      and not exists (select 1 from leadflow_private.client_activities a where a.client_id = c.id and a.at > now() - interval '30 days') then 1 else 0 end as inactive
    from c),
  scored as (select s.*, (s.overdue_milestones > 0)::integer + (s.unresolved_feedback > 0)::integer + (s.long_pending_approvals > 0)::integer
    + (s.overdue_client_actions > 0)::integer + (s.projects_on_hold > 0)::integer + s.inactive as signals from sig s)
  select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'name', s.name, 'status', s.status, 'signals', s.signals,
      'state', case when s.signals = 0 then 'healthy' when s.signals = 1 then 'watch' else 'attention' end,
      'detail', jsonb_build_object('overdueMilestones', s.overdue_milestones, 'unresolvedFeedback', s.unresolved_feedback, 'longPendingApprovals', s.long_pending_approvals,
        'overdueClientActions', s.overdue_client_actions, 'projectsOnHold', s.projects_on_hold, 'inactive', s.inactive = 1)) order by s.signals desc, s.name), '[]')
  into rows_out from scored s;
  return jsonb_build_object('generatedAt', now(), 'freshness', 'live', 'label', 'Operational health',
    'note', 'Measured from delivery signals in LeadFlow. It is not a satisfaction score: LeadFlow doesn''t survey clients.',
    'rules', jsonb_build_array(
      jsonb_build_object('key', 'overdueMilestones', 'label', 'Overdue milestones', 'rule', 'Open milestones of open projects past their due date.'),
      jsonb_build_object('key', 'unresolvedFeedback', 'label', 'Unresolved feedback', 'rule', 'Client feedback open, acknowledged or awaiting clarification for more than 7 days.'),
      jsonb_build_object('key', 'longPendingApprovals', 'label', 'Long-pending approvals', 'rule', 'Review requests open for more than 7 days.'),
      jsonb_build_object('key', 'overdueClientActions', 'label', 'Overdue client actions', 'rule', 'Open reviews past their due date, plus active onboarding requests past their due date.'),
      jsonb_build_object('key', 'projectsOnHold', 'label', 'Projects on hold', 'rule', 'Projects with status On hold.'),
      jsonb_build_object('key', 'inactive', 'label', 'Inactivity', 'rule', 'Open projects but no recorded client activity for 30 days.')),
    'states', jsonb_build_object('healthy', 'No signals', 'watch', 'One signal', 'attention', 'Two or more signals'),
    'summary', jsonb_build_object('healthy', (select count(*) from jsonb_array_elements(rows_out) x where x->>'state' = 'healthy'),
      'watch', (select count(*) from jsonb_array_elements(rows_out) x where x->>'state' = 'watch'),
      'attention', (select count(*) from jsonb_array_elements(rows_out) x where x->>'state' = 'attention')),
    'clients', (select coalesce(jsonb_agg(x), '[]') from (select x from jsonb_array_elements(rows_out) x limit 100) t));
end $$;

-- Gaps that make some reports incomplete, with the metrics they affect.
create function public.analytics_data_quality(target_workspace uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin','member']); ws uuid := target_workspace; items jsonb := '[]';
begin
  items := jsonb_build_array(
    jsonb_build_object('id', 'leads_unattributed', 'label', 'Leads with source “Other”', 'detail', 'Their acquisition source isn''t known, so source reports group them as Other.',
      'count', (select count(*) from public.leads l where l.workspace_id = ws and l.source = 'Other'), 'total', (select count(*) from public.leads l where l.workspace_id = ws),
      'affects', '["leads.created","sales.won_value"]'::jsonb),
    jsonb_build_object('id', 'deals_no_value', 'label', 'Open or won deals without a value', 'detail', 'Left out of pipeline and won value totals.',
      'count', (select count(*) from leadflow_private.deals d where d.workspace_id = ws and d.archived_at is null and d.outcome in ('open','won') and d.value is null and (d.outcome = 'open' or d.won_value is null)),
      'total', (select count(*) from leadflow_private.deals d where d.workspace_id = ws and d.archived_at is null and d.outcome in ('open','won')),
      'affects', '["sales.pipeline_value","sales.weighted_pipeline","sales.won_value"]'::jsonb),
    jsonb_build_object('id', 'deals_no_close_date', 'label', 'Open deals without an expected close date', 'detail', 'They can''t appear in closing-soon or overdue-close counts.',
      'count', (select count(*) from leadflow_private.deals d where d.workspace_id = ws and d.archived_at is null and d.outcome = 'open' and d.expected_close_date is null),
      'total', (select count(*) from leadflow_private.deals d where d.workspace_id = ws and d.archived_at is null and d.outcome = 'open'),
      'affects', '["sales.closing_soon","sales.overdue_close"]'::jsonb),
    jsonb_build_object('id', 'deals_no_contact', 'label', 'Deals without a contact', 'detail', 'Who the deal is with isn''t recorded.',
      'count', (select count(*) from leadflow_private.deals d where d.workspace_id = ws and d.archived_at is null and d.contact_id is null),
      'total', (select count(*) from leadflow_private.deals d where d.workspace_id = ws and d.archived_at is null), 'affects', '[]'::jsonb),
    jsonb_build_object('id', 'deals_lead_removed', 'label', 'Deals whose lead was deleted', 'detail', 'Their lead source is unknown, so they are grouped as “Lead removed” and not credited to any source.',
      'count', (select count(*) from leadflow_private.deals d where d.workspace_id = ws and d.archived_at is null and not exists (select 1 from public.leads l where l.workspace_id = ws and l.id = d.lead_id)),
      'total', (select count(*) from leadflow_private.deals d where d.workspace_id = ws and d.archived_at is null), 'affects', '["sales.won_deals","sales.won_value"]'::jsonb),
    jsonb_build_object('id', 'lost_no_reason', 'label', 'Lost deals without a reason', 'detail', 'Shown as “No reason recorded” in lost-reason reports; no reason is inferred.',
      'count', (select count(*) from leadflow_private.deals d where d.workspace_id = ws and d.archived_at is null and d.outcome = 'lost' and d.lost_reason is null),
      'total', (select count(*) from leadflow_private.deals d where d.workspace_id = ws and d.archived_at is null and d.outcome = 'lost'), 'affects', '["sales.lost_deals"]'::jsonb),
    jsonb_build_object('id', 'projects_no_dates', 'label', 'Open projects without a start or target date', 'detail', 'They can''t be judged overdue or on time, and have no duration.',
      'count', (select count(*) from leadflow_private.projects p where p.workspace_id = ws and p.status not in ('completed','cancelled') and (p.start_date is null or p.target_date is null)),
      'total', (select count(*) from leadflow_private.projects p where p.workspace_id = ws and p.status not in ('completed','cancelled')),
      'affects', '["projects.overdue","projects.on_time_rate","projects.avg_duration_days"]'::jsonb),
    jsonb_build_object('id', 'milestones_no_due', 'label', 'Milestones without any due date', 'detail', 'Left out of on-time and overdue milestone figures.',
      'count', (select count(*) from leadflow_private.project_milestones m where m.workspace_id = ws and m.status <> 'cancelled' and m.due_date is null
        and not exists (select 1 from leadflow_private.client_activities a where a.workspace_id = ws and a.kind = 'deadline_changed' and a.entity_type = 'milestone' and a.entity_id = m.id::text)),
      'total', (select count(*) from leadflow_private.project_milestones m where m.workspace_id = ws and m.status <> 'cancelled'),
      'affects', '["milestones.on_time_rate","milestones.overdue"]'::jsonb),
    jsonb_build_object('id', 'tasks_no_completion_time', 'label', 'Completed tasks without a completion date', 'detail', 'Completed before completion dates were recorded; left out of completion trends.',
      'count', (select count(*) from public.follow_up_tasks t where t.workspace_id = ws and t.completed and t."completedAt" is null),
      'total', (select count(*) from public.follow_up_tasks t where t.workspace_id = ws and t.completed), 'affects', '["tasks.completed"]'::jsonb),
    jsonb_build_object('id', 'tasks_no_created_time', 'label', 'Tasks without a creation date', 'detail', 'Saved before creation dates were recorded; left out of tasks-created counts.',
      'count', (select count(*) from public.follow_up_tasks t where t.workspace_id = ws and t."createdAt" is null),
      'total', (select count(*) from public.follow_up_tasks t where t.workspace_id = ws), 'affects', '["tasks.created"]'::jsonb),
    jsonb_build_object('id', 'outreach_replied_unsent', 'label', 'Replies on messages never marked as sent', 'detail', 'They count as replies but not in the response rate, which needs a sent date.',
      'count', (select count(*) from leadflow_private.outreach_drafts o where o.workspace_id = ws and o.replied_at is not null and o.sent_at is null),
      'total', (select count(*) from leadflow_private.outreach_drafts o where o.workspace_id = ws and o.replied_at is not null), 'affects', '["outreach.response_rate"]'::jsonb),
    jsonb_build_object('id', 'outreach_delivery', 'label', 'Outreach delivery isn''t tracked', 'detail', 'Messages are sent outside LeadFlow, so delivery and provider confirmation are unavailable for every message marked sent.',
      'count', (select count(*) from leadflow_private.outreach_drafts o where o.workspace_id = ws and o.sent_at is not null),
      'total', (select count(*) from leadflow_private.outreach_drafts o where o.workspace_id = ws and o.sent_at is not null), 'affects', '["outreach.delivered","outreach.confirmed_sent"]'::jsonb),
    jsonb_build_object('id', 'opportunities_unreviewed', 'label', 'AI opportunities not reviewed', 'detail', 'Still AI suggestions: counted as identified, never as accepted.',
      'count', (select count(*) from leadflow_private.business_opportunities o where o.workspace_id = ws and o.status in ('suggested','needs_verification')),
      'total', (select count(*) from leadflow_private.business_opportunities o where o.workspace_id = ws), 'affects', '["opportunities.acceptance_rate"]'::jsonb),
    jsonb_build_object('id', 'automation_events', 'label', 'Automation events are stored only for workflows that listen', 'detail', 'There is no complete event history; automation reports use run records.',
      'count', null, 'total', null, 'affects', '[]'::jsonb));
  if actor_role in ('owner','admin') then
    items := items || jsonb_build_array(jsonb_build_object('id', 'projects_incomplete_money', 'label', 'Projects with an agreed value but missing a cost',
      'detail', 'Profit and budget figures only use projects with both values.',
      'count', (select count(*) from leadflow_private.projects p where p.workspace_id = ws and p.status <> 'cancelled' and p.agreed_value is not null and (p.estimated_cost is null or p.actual_cost is null)),
      'total', (select count(*) from leadflow_private.projects p where p.workspace_id = ws and p.status <> 'cancelled' and p.agreed_value is not null),
      'affects', '["finance.estimated_profit","finance.actual_profit","finance.budget_used"]'::jsonb));
  end if;
  return jsonb_build_object('generatedAt', now(), 'freshness', 'live', 'indicators', items);
end $$;

-- ---------- Custom reports ----------

-- Validates and normalizes a report definition: one source, 1–4 of its available metrics, one dimension or one time
-- interval, allow-listed filters, a period and a visualization that suits the shape of the data.
create function leadflow_private.analytics_clean_definition(def jsonb, actor_role text) returns jsonb
language plpgsql stable set search_path = '' as $$
declare source_key text := def->>'source'; src jsonb; metric_ids text[]; m jsonb; group_by text := nullif(def->>'groupBy', ''); bucket text := nullif(def->>'interval', '');
  viz text := coalesce(nullif(def->>'visualization', ''), 'table'); sort_order text := coalesce(nullif(def->>'sort', ''), 'value_desc'); lim integer; metric_key text;
begin
  if def is null or jsonb_typeof(def) <> 'object' then raise exception 'Choose what the report shows.' using errcode = '22023'; end if;
  src := leadflow_private.analytics_sources()->source_key;
  if src is null then raise exception 'Choose a data source.' using errcode = '22023'; end if;
  if jsonb_typeof(def->'metrics') <> 'array' or jsonb_array_length(def->'metrics') not between 1 and 4 then raise exception 'Choose one to four metrics.' using errcode = '22023'; end if;
  select array_agg(distinct x) into metric_ids from jsonb_array_elements_text(def->'metrics') x;
  foreach metric_key in array metric_ids loop
    m := leadflow_private.analytics_metric(metric_key);
    if m is null or m->>'source' <> source_key then raise exception 'Choose metrics of %.', lower(src->>'label') using errcode = '22023'; end if;
    if not coalesce((m->>'available')::boolean, true) then raise exception '“%” isn''t available: %', m->>'label', m->>'reason' using errcode = '22023'; end if;
    if bucket is not null and m->>'date' is null then raise exception '“%” is the current state and can''t be charted over time.', m->>'label' using errcode = '22023'; end if;
  end loop;
  if group_by is not null and bucket is not null then raise exception 'Group by a field or by time, not both.' using errcode = '22023'; end if;
  if group_by is not null and not src->'dimensions' ? group_by then raise exception 'You can’t group % by that field.', lower(src->>'label') using errcode = '22023'; end if;
  if group_by is not null and src->'dimensions'->group_by->>'restricted' = 'performance' and actor_role not in ('owner','admin') then
    raise exception 'Only workspace owners and admins can compare people.' using errcode = '42501'; end if;
  if bucket is not null and bucket not in ('auto','day','week','month') then raise exception 'Choose day, week or month.' using errcode = '22023'; end if;
  perform leadflow_private.analytics_where(jsonb_build_object('source', source_key), coalesce(def->'filters', '{}'), actor_role, false);
  perform leadflow_private.analytics_resolve_period(def->'period', current_date);
  if sort_order not in ('value_desc','value_asc','label','natural') then raise exception 'Unknown sort order.' using errcode = '22023'; end if;
  begin lim := coalesce((def->>'limit')::integer, 10); exception when others then raise exception 'The limit must be a whole number.' using errcode = '22023'; end;
  if lim not between 1 and 50 then raise exception 'Show between 1 and 50 groups.' using errcode = '22023'; end if;
  if viz not in ('kpi','bar','line','donut','table','funnel') then raise exception 'Unknown visualization.' using errcode = '22023'; end if;
  if viz = 'line' and bucket is null then raise exception 'A line chart needs a time interval.' using errcode = '22023'; end if;
  if viz in ('bar','donut','funnel') and group_by is null then raise exception 'This chart needs a field to group by.' using errcode = '22023'; end if;
  if viz = 'funnel' and (group_by <> 'stage' or source_key not in ('deals','stage_visits')) then raise exception 'A funnel needs deal stages, in order.' using errcode = '22023'; end if;
  if viz = 'kpi' and (group_by is not null or bucket is not null) then raise exception 'KPI cards show totals: remove the grouping.' using errcode = '22023'; end if;
  return jsonb_build_object('source', source_key, 'metrics', (select jsonb_agg(x) from jsonb_array_elements_text(def->'metrics') x where x = any(metric_ids)),
    'groupBy', group_by, 'interval', bucket, 'filters', coalesce(nullif(def->'filters', 'null'::jsonb), '{}'), 'period', coalesce(def->'period', '{"preset":"last_30_days","compare":"previous_period"}'),
    'sort', sort_order, 'limit', lim, 'visualization', viz);
end $$;

create function leadflow_private.analytics_report_json(r leadflow_private.analytics_reports, actor uuid, actor_role text) returns jsonb language sql stable set search_path = '' as $$
  select jsonb_build_object('id', r.id, 'name', r.name, 'description', r.description, 'visibility', r.visibility, 'definition', r.definition, 'version', r.version,
    'ownerId', r.owner_id, 'ownerName', leadflow_private.analytics_member_name(r.owner_id), 'mine', coalesce(r.owner_id = actor, false),
    'canEdit', coalesce(r.owner_id = actor, false) or (r.visibility = 'workspace' and actor_role in ('owner','admin')),
    'createdAt', r.created_at, 'updatedAt', r.updated_at,
    'schedules', coalesce((select jsonb_agg(jsonb_build_object('id', s.id, 'frequency', s.frequency, 'weekday', s.weekday, 'monthDay', s.month_day, 'hour', s.hour,
        'recipients', to_jsonb(s.recipients), 'status', s.status, 'nextRunAt', s.next_run_at, 'lastRunAt', s.last_run_at, 'lastPeriod', s.last_period, 'lastSent', s.last_sent,
        'lastError', s.last_error, 'createdBy', s.created_by, 'createdByName', leadflow_private.analytics_member_name(s.created_by), 'mine', s.created_by = actor) order by s.created_at)
      from leadflow_private.analytics_schedules s where s.report_id = r.id and (s.created_by = actor or actor_role in ('owner','admin'))), '[]'))
$$;

-- A report the actor may see: shared with the workspace, or their own. Anything else is "not found".
create function leadflow_private.analytics_visible_report(ws uuid, report uuid, actor uuid, for_update boolean default false) returns leadflow_private.analytics_reports
language plpgsql stable set search_path = '' as $$
declare r leadflow_private.analytics_reports;
begin
  select * into r from leadflow_private.analytics_reports x where x.workspace_id = ws and x.id = report and (x.visibility = 'workspace' or x.owner_id = actor);
  if not found then raise exception 'Report not found.' using errcode = 'P0002'; end if;
  return r;
end $$;

create function public.analytics_reports_for(target_workspace uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin','member']); actor uuid := leadflow_private.valid_actor();
begin
  return jsonb_build_object('role', actor_role, 'reports', coalesce((select jsonb_agg(leadflow_private.analytics_report_json(r, actor, actor_role) order by r.updated_at desc, r.id)
    from leadflow_private.analytics_reports r where r.workspace_id = target_workspace and (r.visibility = 'workspace' or r.owner_id = actor)), '[]'));
end $$;

-- Creates (report_id null) or edits a report. Only its creator can make it private or shared; owners and admins can edit
-- shared reports. request_id makes a repeated create return the same report.
create function public.analytics_save_report(target_workspace uuid, report_id uuid, report jsonb, expected_version integer, request_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin','member'], true); actor uuid := leadflow_private.valid_actor();
  r leadflow_private.analytics_reports; clean jsonb; report_name text := btrim(coalesce(report->>'name', '')); report_description text := btrim(coalesce(report->>'description', ''));
  report_visibility text := coalesce(nullif(report->>'visibility', ''), 'private');
begin
  if report is null or jsonb_typeof(report) <> 'object' then raise exception 'Send the report.' using errcode = '22023'; end if;
  if length(report_name) not between 1 and 120 or report_name ~ '[[:cntrl:]]' then raise exception 'Name the report (up to 120 characters).' using errcode = '22023'; end if;
  if length(report_description) > 1000 then raise exception 'Keep the description under 1,000 characters.' using errcode = '22023'; end if;
  if report_visibility not in ('private','workspace') then raise exception 'Choose private or shared with the workspace.' using errcode = '22023'; end if;
  clean := leadflow_private.analytics_clean_definition(report->'definition', actor_role);
  if report_id is null then
    if request_id is null then raise exception 'Reload the page and try again.' using errcode = '22023'; end if;
    select * into r from leadflow_private.analytics_reports x where x.workspace_id = target_workspace and x.request_id = analytics_save_report.request_id;
    if found then return leadflow_private.analytics_report_json(r, actor, actor_role); end if;
    if (select count(*) from leadflow_private.analytics_reports x where x.workspace_id = target_workspace) >= 500 then raise exception 'A workspace can have up to 500 reports.' using errcode = '54000'; end if;
    insert into leadflow_private.analytics_reports(workspace_id, owner_id, request_id, name, description, visibility, definition)
      values (target_workspace, actor, analytics_save_report.request_id, report_name, report_description, report_visibility, clean) returning * into r;
    return leadflow_private.analytics_report_json(r, actor, actor_role);
  end if;
  r := leadflow_private.analytics_visible_report(target_workspace, report_id, actor);
  if not (r.owner_id = actor or (r.visibility = 'workspace' and actor_role in ('owner','admin'))) then raise exception 'Only the report''s creator, or an owner or admin for shared reports, can edit it.' using errcode = '42501'; end if;
  if report_visibility <> r.visibility and r.owner_id is distinct from actor and not (r.owner_id is null and actor_role in ('owner','admin')) then
    raise exception 'Only the report''s creator can change who sees it.' using errcode = '42501'; end if;
  if expected_version is null or expected_version <> r.version then raise exception 'This report was changed in another window. Reload and try again.' using errcode = '40001'; end if;
  update leadflow_private.analytics_reports x set name = report_name, description = report_description, visibility = report_visibility, definition = clean, version = x.version + 1,
    updated_at = now() where x.id = r.id returning * into r;
  -- A report made private keeps only its creator's own schedule to themselves.
  if r.visibility = 'private' then
    delete from leadflow_private.analytics_schedules s where s.report_id = r.id and (s.created_by is distinct from r.owner_id or s.recipients <> array[r.owner_id]);
  end if;
  return leadflow_private.analytics_report_json(r, actor, actor_role);
end $$;

create function public.analytics_delete_report(target_workspace uuid, report_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin','member'], true); actor uuid := leadflow_private.valid_actor();
  r leadflow_private.analytics_reports;
begin
  r := leadflow_private.analytics_visible_report(target_workspace, report_id, actor);
  if not (r.owner_id = actor or (r.visibility = 'workspace' and actor_role in ('owner','admin'))) then raise exception 'Only the report''s creator, or an owner or admin for shared reports, can delete it.' using errcode = '42501'; end if;
  delete from leadflow_private.analytics_reports x where x.id = r.id;
end $$;

-- Copies a report the actor can see into a new private report of theirs.
create function public.analytics_duplicate_report(target_workspace uuid, report_id uuid, request_id uuid) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin','member'], true); actor uuid := leadflow_private.valid_actor();
  r leadflow_private.analytics_reports;
begin
  r := leadflow_private.analytics_visible_report(target_workspace, report_id, actor);
  return public.analytics_save_report(target_workspace, null, jsonb_build_object('name', left('Copy of ' || r.name, 120), 'description', r.description, 'visibility', 'private',
    'definition', r.definition), null, request_id);
end $$;

-- Runs a saved report for its period, or for period_spec when given. Restricted metrics come back as restricted.
create function public.analytics_run_report(target_workspace uuid, report_id uuid, period_spec jsonb) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin','member']); actor uuid := leadflow_private.valid_actor();
  today date := leadflow_private.project_today(target_workspace); tz text := leadflow_private.analytics_tz(target_workspace); r leadflow_private.analytics_reports; def jsonb;
  period jsonb; results jsonb := '[]'; metric_id text;
begin
  r := leadflow_private.analytics_visible_report(target_workspace, report_id, actor);
  def := r.definition;
  period := leadflow_private.analytics_resolve_period(coalesce(nullif(period_spec, 'null'::jsonb), def->'period'), today);
  for metric_id in select x from jsonb_array_elements_text(def->'metrics') x loop
    results := results || jsonb_build_array(leadflow_private.analytics_run(target_workspace, actor_role, jsonb_build_object('metric', metric_id, 'groupBy', def->>'groupBy',
      'interval', def->>'interval', 'filters', def->'filters', 'sort', def->>'sort', 'limit', def->'limit'), period, today, tz));
  end loop;
  return jsonb_build_object('report', leadflow_private.analytics_report_json(r, actor, actor_role), 'period', period, 'timezone', tz, 'results', results,
    'generatedAt', now(), 'freshness', 'live');
end $$;

-- ---------- Scheduled reports ----------

-- The next time at the schedule's local hour after "after": every day, on an ISO weekday, or on a day of the month.
create function leadflow_private.analytics_next_run(frequency text, weekday integer, month_day integer, at_hour integer, tz text, after timestamptz) returns timestamptz
language plpgsql stable set search_path = '' as $$
declare local_now timestamp := after at time zone tz; first_day date := (after at time zone tz)::date; candidate timestamp; i integer;
begin
  for i in 0..62 loop
    candidate := (first_day + i) + make_time(at_hour, 0, 0);
    if candidate > local_now and (frequency = 'daily' or (frequency = 'weekly' and extract(isodow from first_day + i) = weekday)
      or (frequency = 'monthly' and extract(day from first_day + i) = month_day)) then
      return candidate at time zone tz;
    end if;
  end loop;
  raise exception 'Could not schedule the report.' using errcode = '22023';
end $$;

create function leadflow_private.analytics_number(value numeric) returns text language sql immutable set search_path = '' as $$
  select rtrim(rtrim(to_char(value, 'FM999,999,999,999,990.99'), '0'), '.')
$$;

-- One summary line per metric of a report, for a scheduled email (totals only, with the change against the previous period).
create function leadflow_private.analytics_summary_lines(ws uuid, actor_role text, def jsonb, period jsonb, today date, tz text) returns text[]
language plpgsql stable set search_path = '' as $$
declare lines text[] := '{}'; metric_id text; out jsonb; m jsonb; unit_suffix text; shown text;
begin
  for metric_id in select x from jsonb_array_elements_text(def->'metrics') x loop
    out := leadflow_private.analytics_run(ws, actor_role, jsonb_build_object('metric', metric_id, 'filters', def->'filters'), period, today, tz);
    m := out->'metric';
    unit_suffix := case m->>'unit' when 'percent' then '%' when 'days' then ' days' when 'hours' then ' h' when 'seconds' then ' s' when 'minutes' then ' min' else '' end;
    shown := case
      when out->'result' ? 'restricted' then 'restricted to owners and admins'
      when out->'result' ? 'available' then 'not available'
      when out->'result' ? 'byCurrency' then coalesce((select string_agg((x->>'currency') || ' ' || leadflow_private.analytics_number((x->>'value')::numeric), ', ' order by x->>'currency')
        from jsonb_array_elements(out->'result'->'byCurrency') x), 'none')
      when out->'result'->>'value' is null then 'no data'
      else leadflow_private.analytics_number((out->'result'->>'value')::numeric) || unit_suffix
        || case when out->'change' is not null and out->'change' <> 'null'::jsonb then ' (' || case when (out->'change'->>'change')::numeric > 0 then '+' else '' end
          || leadflow_private.analytics_number((out->'change'->>'change')::numeric) || ' vs previous period)' else '' end end;
    lines := lines || (left(m->>'label', 60) || case when (m->>'estimated')::boolean then ' (estimated)' else '' end || ': ' || shown);
  end loop;
  return lines;
end $$;

-- Saves the actor's schedule for a report. Anyone can schedule a report they can see to themselves; sending to other
-- members takes an owner or admin and a report shared with the workspace.
create function public.analytics_save_schedule(target_workspace uuid, report_id uuid, schedule jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin','member'], true); actor uuid := leadflow_private.valid_actor();
  r leadflow_private.analytics_reports; freq text := schedule->>'frequency'; wd integer; md integer; hr integer; people uuid[]; state text := coalesce(nullif(schedule->>'status', ''), 'active');
begin
  r := leadflow_private.analytics_visible_report(target_workspace, report_id, actor);
  if freq not in ('daily','weekly','monthly') then raise exception 'Choose daily, weekly or monthly.' using errcode = '22023'; end if;
  begin
    wd := case when freq = 'weekly' then coalesce((schedule->>'weekday')::integer, 1) end;
    md := case when freq = 'monthly' then coalesce((schedule->>'monthDay')::integer, 1) end;
    hr := coalesce((schedule->>'hour')::integer, 8);
    select array_agg(distinct x::uuid) into people from jsonb_array_elements_text(coalesce(schedule->'recipients', jsonb_build_array(actor))) x;
  exception when others then raise exception 'Check the schedule''s day, hour and recipients.' using errcode = '22023';
  end;
  if wd is not null and wd not between 1 and 7 or md is not null and md not between 1 and 28 or hr not between 0 and 23 then raise exception 'Check the schedule''s day and hour.' using errcode = '22023'; end if;
  if state not in ('active','paused') then raise exception 'Unknown schedule status.' using errcode = '22023'; end if;
  if people is null or cardinality(people) not between 1 and 20 then raise exception 'Choose one to twenty recipients.' using errcode = '22023'; end if;
  if exists (select 1 from unnest(people) p where not exists (select 1 from public.workspace_memberships m where m.workspace_id = target_workspace and m.user_id = p)) then
    raise exception 'Reports can only be sent to members of this workspace.' using errcode = '22023'; end if;
  if people <> array[actor] then
    if actor_role not in ('owner','admin') then raise exception 'Only owners and admins can send reports to other members.' using errcode = '42501'; end if;
    if r.visibility <> 'workspace' then raise exception 'Share the report with the workspace before sending it to other members.' using errcode = '22023'; end if;
  end if;
  insert into leadflow_private.analytics_schedules as s(workspace_id, report_id, created_by, frequency, weekday, month_day, hour, recipients, status, next_run_at)
    values (target_workspace, r.id, actor, freq, wd, md, hr, people, state,
      leadflow_private.analytics_next_run(freq, wd, md, hr, leadflow_private.analytics_tz(target_workspace), now()))
    on conflict on constraint analytics_schedules_report_id_created_by_key do update set frequency = excluded.frequency, weekday = excluded.weekday, month_day = excluded.month_day, hour = excluded.hour,
      recipients = excluded.recipients, status = excluded.status, next_run_at = excluded.next_run_at, last_error = null, version = s.version + 1, updated_at = now();
  return leadflow_private.analytics_report_json(r, actor, actor_role);
end $$;

create function public.analytics_set_schedule_status(target_workspace uuid, schedule_id uuid, new_status text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin','member'], true); actor uuid := leadflow_private.valid_actor();
  s leadflow_private.analytics_schedules; r leadflow_private.analytics_reports;
begin
  if new_status not in ('active','paused') then raise exception 'Unknown schedule status.' using errcode = '22023'; end if;
  select * into s from leadflow_private.analytics_schedules x where x.workspace_id = target_workspace and x.id = schedule_id and (x.created_by = actor or actor_role in ('owner','admin'));
  if not found then raise exception 'Schedule not found.' using errcode = 'P0002'; end if;
  update leadflow_private.analytics_schedules x set status = new_status, last_error = null, updated_at = now(), version = x.version + 1,
    next_run_at = case when new_status = 'active' then leadflow_private.analytics_next_run(x.frequency, x.weekday, x.month_day, x.hour, leadflow_private.analytics_tz(target_workspace), now())
      else x.next_run_at end where x.id = s.id;
  select * into r from leadflow_private.analytics_reports x where x.id = s.report_id;
  return leadflow_private.analytics_report_json(r, actor, actor_role);
end $$;

create function public.analytics_delete_schedule(target_workspace uuid, schedule_id uuid) returns void
language plpgsql security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin','member'], true); actor uuid := leadflow_private.valid_actor();
begin
  delete from leadflow_private.analytics_schedules x where x.workspace_id = target_workspace and x.id = schedule_id and (x.created_by = actor or actor_role in ('owner','admin'));
  if not found then raise exception 'Schedule not found.' using errcode = 'P0002'; end if;
end $$;

-- Sends due scheduled reports (Supabase Cron, every 15 minutes; supabase/ops/schedule-workers.sql). For each recipient
-- the database re-checks membership and access to the report, computes the figures with that recipient's role, and
-- queues one notification (and an email if their preferences include scheduled reports) through queue_notification.
-- The dedupe key (schedule, period, person) means overlapping runs can't deliver a period twice.
create function leadflow_private.analytics_deliver_due(max_count integer default 20) returns integer
language plpgsql security definer set search_path = '' as $$
declare s leadflow_private.analytics_schedules; r leadflow_private.analytics_reports; tz text; run_day date; p jsonb; member uuid; member_role text; creator_role text;
  sent integer := 0; delivered integer; title text; body text; wanted jsonb; address text; period_key text;
begin
  for s in select x.* from leadflow_private.analytics_schedules x where x.status = 'active' and x.next_run_at <= now() order by x.next_run_at
    for update skip locked limit greatest(coalesce(max_count, 20), 1) loop
    begin
      select * into r from leadflow_private.analytics_reports x where x.id = s.report_id;
      tz := leadflow_private.analytics_tz(s.workspace_id);
      run_day := (s.next_run_at at time zone tz)::date;
      p := leadflow_private.analytics_resolve_period(case s.frequency
        when 'daily' then jsonb_build_object('preset', 'custom', 'from', run_day - 1, 'to', run_day - 1, 'compare', 'previous_period')
        when 'weekly' then jsonb_build_object('preset', 'custom', 'from', run_day - 7, 'to', run_day - 1, 'compare', 'previous_period')
        else jsonb_build_object('preset', 'custom', 'from', (date_trunc('month', run_day) - interval '1 month')::date, 'to', (date_trunc('month', run_day) - interval '1 day')::date,
          'compare', 'previous_period') end, run_day);
      period_key := (p->>'from') || '_' || (p->>'to');
      select m.role into creator_role from public.workspace_memberships m where m.workspace_id = s.workspace_id and m.user_id = s.created_by;
      delivered := 0;
      foreach member in array s.recipients loop
        member_role := null;
        select m.role into member_role from public.workspace_memberships m where m.workspace_id = s.workspace_id and m.user_id = member;
        continue when member_role is null;
        continue when r.visibility <> 'workspace' and r.owner_id is distinct from member;
        -- Someone who set up a schedule for others and is no longer an owner or admin only keeps their own copy.
        continue when member is distinct from s.created_by and coalesce(creator_role, '') not in ('owner','admin');
        -- Already delivered for this period (an overlapping or repeated run).
        continue when exists (select 1 from leadflow_private.portal_notifications n where n.user_id = member and n.dedupe_key = 'analytics:' || s.id::text || ':' || period_key);
        title := left(initcap(s.frequency) || ' report: ' || r.name, 200);
        body := left(to_char((p->>'from')::date, 'DD Mon YYYY') || case when p->>'from' <> p->>'to' then ' – ' || to_char((p->>'to')::date, 'DD Mon YYYY') else '' end
          || E'\n' || array_to_string(leadflow_private.analytics_summary_lines(s.workspace_id, member_role, r.definition, p, run_day, tz), E'\n'), 500);
        select coalesce((select q.email_events from leadflow_private.portal_member_preferences q where q.workspace_id = s.workspace_id and q.user_id = member),
          leadflow_private.member_email_defaults()) into wanted;
        address := case when wanted ? 'scheduled_report' then (select u.email from auth.users u where u.id = member) end;
        perform leadflow_private.queue_notification(s.workspace_id, 'member', member, null, 'scheduled_report', null, null, title, body, '',
          'analytics:' || s.id::text || ':' || period_key, address);
        delivered := delivered + 1;
      end loop;
      update leadflow_private.analytics_schedules x set last_run_at = now(), last_period = period_key, last_sent = delivered, last_error = null, updated_at = now(),
        next_run_at = leadflow_private.analytics_next_run(s.frequency, s.weekday, s.month_day, s.hour, tz, greatest(now(), s.next_run_at)) where x.id = s.id;
      sent := sent + delivered;
    exception when others then
      update leadflow_private.analytics_schedules x set last_error = left(sqlerrm, 300), next_run_at = now() + interval '1 hour', updated_at = now() where x.id = s.id;
    end;
  end loop;
  return sent;
end $$;

-- Scheduled reports are a member notification event, on by default (people can turn the email off in Settings).
create or replace function leadflow_private.member_events() returns jsonb language sql immutable set search_path = '' as $$
  select '["client_activated","feedback_submitted","changes_requested","deliverable_approved","deliverable_rejected","client_commented","client_file_uploaded","automation_alert","scheduled_report"]'::jsonb
$$;
create or replace function leadflow_private.member_email_defaults() returns jsonb language sql immutable set search_path = '' as $$
  select '["client_activated","feedback_submitted","changes_requested","deliverable_approved","deliverable_rejected","automation_alert","scheduled_report"]'::jsonb
$$;

-- ---------- Automation time savings (estimates) ----------

create function public.analytics_time_savings_for(target_workspace uuid) returns jsonb
language plpgsql stable security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin','member']);
begin
  return jsonb_build_object('canEdit', actor_role in ('owner','admin'), 'workflows', coalesce((select jsonb_agg(jsonb_build_object('workflowId', w.id, 'name', w.name, 'status', w.status,
      'minutesPerRun', ts.minutes_per_run, 'note', coalesce(ts.note, ''), 'updatedAt', ts.updated_at, 'updatedByName', case when ts.workflow_id is not null then leadflow_private.analytics_member_name(ts.updated_by) end)
      order by w.name) from leadflow_private.automation_workflows w
      left join leadflow_private.analytics_time_savings ts on ts.workspace_id = w.workspace_id and ts.workflow_id = w.id
      where w.workspace_id = target_workspace and w.status <> 'archived'), '[]'));
end $$;

-- Records (or clears, with null minutes) an owner's or admin's estimate of the manual minutes a successful run replaces.
create function public.analytics_save_time_saving(target_workspace uuid, workflow_id uuid, minutes numeric, note text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare actor_role text := leadflow_private.require_role(target_workspace, array['owner','admin'], true);
begin
  if not exists (select 1 from leadflow_private.automation_workflows w where w.workspace_id = target_workspace and w.id = workflow_id) then raise exception 'Workflow not found.' using errcode = 'P0002'; end if;
  if minutes is null then
    delete from leadflow_private.analytics_time_savings x where x.workspace_id = target_workspace and x.workflow_id = analytics_save_time_saving.workflow_id;
  else
    if minutes < 0.5 or minutes > 1440 then raise exception 'Enter between 0.5 and 1,440 minutes per run.' using errcode = '22023'; end if;
    if length(coalesce(note, '')) > 300 then raise exception 'Keep the note under 300 characters.' using errcode = '22023'; end if;
    insert into leadflow_private.analytics_time_savings as x(workspace_id, workflow_id, minutes_per_run, note, updated_by)
      values (target_workspace, analytics_save_time_saving.workflow_id, round(minutes, 1), coalesce(btrim(note), ''), leadflow_private.valid_actor())
      on conflict on constraint analytics_time_savings_pkey do update set minutes_per_run = excluded.minutes_per_run, note = excluded.note, updated_by = excluded.updated_by, updated_at = now();
  end if;
  return public.analytics_time_savings_for(target_workspace);
end $$;

-- ---------- AI usage (service role, from the analytics Edge Function) ----------

create function public.analytics_ai_reserve(target_workspace uuid, actor uuid, monthly_limit integer) returns integer
language plpgsql security definer set search_path = '' as $$
declare used integer;
begin
  if not exists (select 1 from public.workspace_memberships m where m.workspace_id = target_workspace and m.user_id = actor) then
    raise exception 'Workspace not found or access denied.' using errcode = '42501'; end if;
  perform pg_advisory_xact_lock(hashtext('analytics_ai:' || target_workspace::text));
  select count(*) into used from leadflow_private.outreach_usage u where u.workspace_id = target_workspace and u.operation = 'analytics_ai' and u.unit = 'requests'
    and u.at >= date_trunc('month', now());
  if used >= greatest(coalesce(monthly_limit, 0), 0) then raise exception 'This workspace has used its % AI analytics requests for this month.', monthly_limit using errcode = 'P0429'; end if;
  insert into leadflow_private.outreach_usage(workspace_id, provider, operation, quantity, unit, status, actor) values (target_workspace, 'gemini', 'analytics_ai', 1, 'requests', 'ok', actor);
  return greatest(coalesce(monthly_limit, 0), 0) - used - 1;
end $$;

-- ---------- Grants ----------

do $grants$
declare f record;
begin
  for f in select p.oid::regprocedure as sig, p.pronamespace::regnamespace::text as ns, p.proname from pg_proc p
    where (p.pronamespace = 'leadflow_private'::regnamespace and p.proname like 'analytics%') or (p.pronamespace = 'public'::regnamespace and p.proname like 'analytics%') loop
    execute format('revoke all on function %s from public, anon, authenticated', f.sig);
    if f.ns = 'public' and f.proname = 'analytics_ai_reserve' then execute format('grant execute on function %s to service_role', f.sig);
    elsif f.ns = 'public' then execute format('grant execute on function %s to authenticated', f.sig);
    end if;
  end loop;
end $grants$;
