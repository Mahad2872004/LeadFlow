-- Reverses 202612140001_analytics.sql. Run it as one batch, then:
--   npx supabase migration repair --status reverted 202612140001
-- Unschedule the leadflow-analytics-reports Cron job first (supabase/ops/schedule-workers.sql). Saved reports,
-- schedules and time-saving estimates are deleted. Notifications already delivered stay in the notification centre.

do $drop$
declare f record;
begin
  for f in select p.oid::regprocedure as sig from pg_proc p
    where p.proname like 'analytics%' and p.pronamespace in ('leadflow_private'::regnamespace, 'public'::regnamespace) loop
    execute format('drop function if exists %s cascade', f.sig);
  end loop;
end $drop$;

drop table if exists leadflow_private.analytics_schedules;
drop table if exists leadflow_private.analytics_reports;
drop table if exists leadflow_private.analytics_time_savings;

drop index if exists leadflow_private.client_activities_deadlines;
drop index if exists leadflow_private.business_opportunities_workspace;
drop index if exists leadflow_private.outreach_drafts_workspace;
drop index if exists leadflow_private.project_milestones_workspace;
drop index if exists leadflow_private.project_deliverables_workspace;
drop index if exists leadflow_private.deliverable_reviews_workspace;
drop index if exists leadflow_private.deliverable_feedback_workspace;
drop index if exists leadflow_private.automation_run_steps_workspace;
drop index if exists leadflow_private.deal_stage_history_workspace;

-- As in 202611270002_automation.sql. Saved preferences that include scheduled_report keep the value; it is ignored.
create or replace function leadflow_private.member_events() returns jsonb language sql immutable set search_path = '' as $$
  select '["client_activated","feedback_submitted","changes_requested","deliverable_approved","deliverable_rejected","client_commented","client_file_uploaded","automation_alert"]'::jsonb
$$;
create or replace function leadflow_private.member_email_defaults() returns jsonb language sql immutable set search_path = '' as $$
  select '["client_activated","feedback_submitted","changes_requested","deliverable_approved","deliverable_rejected","automation_alert"]'::jsonb
$$;
