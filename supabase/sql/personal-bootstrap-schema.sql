-- =====================================================================
-- CloudCertPrep personal Supabase bootstrap (lucho-sosa/cloudcertprep fork)
--
-- Reconstructed from supabase/README.md's schema docs PLUS the exact
-- query/insert contracts found in the app's own code, since no canonical
-- migration file exists in this repo (see supabase/README.md, final
-- section: it was deliberately deleted upstream for having drifted from
-- production). Cross-checked against:
--   - src/hooks/useSpacedRepetition.ts   (question_mastery column list)
--   - src/lib/spacedRepetition.ts        (weight / exclusion semantics)
--   - src/lib/supabaseUtils.ts           (domain_progress upsert shape)
--   - src/pages/_DomainPractice.tsx      (attempt_questions insert shape)
--   - src/pages/_MockExam.tsx            (exam_attempts insert shape)
--   - src/pages/_Stats.tsx               (get_public_* RPC JSON shapes)
--
-- SCOPE: email/password auth only. No Google/GitHub OAuth, no Cloudflare
-- Turnstile -- those live in separate dashboards per CONTRIBUTING.md and
-- are NOT required for anything in this file. Email/password sign-up is
-- enabled by default on a new Supabase project.
--
-- Run this ONCE, in full, in the Supabase SQL Editor of a brand-new
-- project (Project -> SQL Editor -> New query -> paste -> Run). Safe to
-- re-run: every object uses IF NOT EXISTS / CREATE OR REPLACE / DROP ...
-- IF EXISTS, except the platform_stats singleton seed, which is an
-- idempotent upsert-style insert.
--
-- Section 6 (question_mastery) implements an ORIGINAL weighting formula,
-- not a byte-for-byte copy of whatever cloudcertprep.io production uses
-- (that was never published, and can't be, since the migration is gone).
-- It satisfies the only contract the client code actually depends on:
-- weight = NULL means "mastered and resting, don't draw this normally,
-- only use it as a last-resort backfill, oldest last_seen_at first".
-- Tune the thresholds freely, they're plain constants below.
--
-- Sections 4-5 (platform_stats + triggers) and section 7 (public stats
-- RPCs) back the /stats page only. Skip them if you don't care about
-- that page -- domain practice, spaced repetition, and mock exams don't
-- need them.
-- =====================================================================


-- ---------------------------------------------------------------------
-- 1. exam_attempts -- one row per completed mock exam
-- ---------------------------------------------------------------------
create table if not exists public.exam_attempts (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  cert_code text not null,
  attempted_at timestamptz not null default now(),
  score_percent numeric not null,
  scaled_score integer not null,
  passed boolean not null,
  time_taken_seconds integer not null,
  total_questions integer not null,
  correct_answers integer not null,
  domain_scores jsonb not null default '{}'::jsonb
);

create index if not exists idx_exam_attempts_user on public.exam_attempts (user_id);
create index if not exists idx_exam_attempts_user_cert on public.exam_attempts (user_id, cert_code);
create index if not exists idx_exam_attempts_attempted_at on public.exam_attempts (attempted_at);

alter table public.exam_attempts enable row level security;

drop policy if exists exam_attempts_owner on public.exam_attempts;
create policy exam_attempts_owner on public.exam_attempts
  for all
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);


-- ---------------------------------------------------------------------
-- 2. attempt_questions -- one row per question shown (exam or practice)
-- ---------------------------------------------------------------------
create table if not exists public.attempt_questions (
  id uuid primary key default gen_random_uuid(),
  attempt_id uuid references public.exam_attempts(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  cert_code text not null,
  question_id text not null,
  domain_id integer not null check (domain_id >= 1),
  user_answer text,
  correct_answer text not null,
  is_correct boolean not null,
  was_flagged boolean not null default false,
  created_at timestamptz not null default now()
);

create index if not exists idx_aq_attempt on public.attempt_questions (attempt_id);
create index if not exists idx_aq_user_domain_cert on public.attempt_questions (user_id, domain_id, cert_code);
create index if not exists idx_aq_user_created on public.attempt_questions (user_id, created_at desc)
  where user_id is not null;

alter table public.attempt_questions enable row level security;

drop policy if exists attempt_questions_owner on public.attempt_questions;
create policy attempt_questions_owner on public.attempt_questions
  for all
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);


-- ---------------------------------------------------------------------
-- 3. domain_progress -- one row per (user_id, cert_code, domain_id)
-- ---------------------------------------------------------------------
create table if not exists public.domain_progress (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  cert_code text not null,
  domain_id integer not null,
  questions_attempted integer not null default 0,
  questions_correct integer not null default 0,
  mastery_percent numeric not null default 0,
  updated_at timestamptz not null default now(),
  constraint domain_progress_unique unique (user_id, domain_id, cert_code)
);

alter table public.domain_progress enable row level security;

drop policy if exists domain_progress_owner on public.domain_progress;
create policy domain_progress_owner on public.domain_progress
  for all
  using (auth.uid() = user_id)
  with check (auth.uid() = user_id);


-- ---------------------------------------------------------------------
-- 4. platform_stats (singleton) -- OPTIONAL, backs /stats footer only
-- ---------------------------------------------------------------------
create table if not exists public.platform_stats (
  id text primary key default 'singleton',
  total_users integer not null default 0,
  total_questions_answered integer not null default 0,
  total_exams_attempted integer not null default 0,
  total_exams_passed integer not null default 0
);

insert into public.platform_stats (id)
values ('singleton')
on conflict (id) do nothing;

alter table public.platform_stats enable row level security;

drop policy if exists platform_stats_read on public.platform_stats;
create policy platform_stats_read on public.platform_stats
  for select
  to anon, authenticated
  using (true);


-- ---------------------------------------------------------------------
-- 3b. Base table grants -- REQUIRED, separate from RLS
-- ---------------------------------------------------------------------
-- RLS policies only filter WHICH rows a role can see/touch once that role
-- already has the underlying table-level privilege. Postgres checks the
-- GRANT first; without it every request is rejected before RLS even runs
-- (PostgREST surfaces this as a flat 403, not an empty result set). New
-- tables grant nothing to `authenticated`/`anon` by default, so this step
-- is required, not optional, even though it's easy to forget since RLS
-- does all the interesting filtering work.
grant select, insert, update, delete on public.exam_attempts to authenticated;
grant select, insert, update, delete on public.attempt_questions to authenticated;
grant select, insert, update, delete on public.domain_progress to authenticated;


-- ---------------------------------------------------------------------
-- 5. increment_platform_stat() + triggers -- OPTIONAL (feeds section 4)
-- ---------------------------------------------------------------------
create or replace function public.increment_platform_stat(stat_name text, amount integer default 1)
returns void
language plpgsql
security definer
set search_path = public
as $$
begin
  if stat_name not in (
    'total_users', 'total_questions_answered',
    'total_exams_attempted', 'total_exams_passed'
  ) then
    raise exception 'unknown platform_stats column: %', stat_name;
  end if;

  execute format(
    'update public.platform_stats set %I = %I + $1 where id = ''singleton''',
    stat_name, stat_name
  ) using amount;
end;
$$;

revoke execute on function public.increment_platform_stat(text, integer) from public, anon, authenticated;

create or replace function public.on_exam_attempt_inserted()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.increment_platform_stat('total_exams_attempted', 1);
  if new.passed then
    perform public.increment_platform_stat('total_exams_passed', 1);
  end if;
  return new;
end;
$$;

drop trigger if exists trg_exam_attempts_stats on public.exam_attempts;
create trigger trg_exam_attempts_stats
  after insert on public.exam_attempts
  for each row execute function public.on_exam_attempt_inserted();

create or replace function public.on_attempt_question_inserted()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.increment_platform_stat('total_questions_answered', 1);
  return new;
end;
$$;

drop trigger if exists trg_attempt_questions_stats on public.attempt_questions;
create trigger trg_attempt_questions_stats
  after insert on public.attempt_questions
  for each row execute function public.on_attempt_question_inserted();

create or replace function public.on_auth_user_created()
returns trigger
language plpgsql
security definer
set search_path = public
as $$
begin
  perform public.increment_platform_stat('total_users', 1);
  return new;
end;
$$;

drop trigger if exists trg_auth_users_stats on auth.users;
create trigger trg_auth_users_stats
  after insert on auth.users
  for each row execute function public.on_auth_user_created();


-- ---------------------------------------------------------------------
-- 6. question_mastery view -- REQUIRED for spaced repetition
-- ---------------------------------------------------------------------
-- Tunable constants (inline below, change the literals if you want a
-- different pace): mastered at correct_streak >= 3; a mastered question
-- rests for 3 days after its last attempt before re-entering rotation.
create or replace view public.question_mastery
with (security_invoker = true) as
with last_attempt as (
  select distinct on (user_id, cert_code, domain_id, question_id)
    user_id,
    cert_code,
    domain_id,
    question_id,
    is_correct as last_is_correct,
    created_at as last_seen_at
  from public.attempt_questions
  order by user_id, cert_code, domain_id, question_id, created_at desc
),
ranked as (
  select
    aq.user_id,
    aq.cert_code,
    aq.domain_id,
    aq.question_id,
    aq.is_correct,
    row_number() over (
      partition by aq.user_id, aq.cert_code, aq.domain_id, aq.question_id
      order by aq.created_at desc
    ) as rn
  from public.attempt_questions aq
),
first_miss as (
  select
    user_id, cert_code, domain_id, question_id, rn,
    min(case when not is_correct then rn end) over (
      partition by user_id, cert_code, domain_id, question_id
    ) as first_miss_rn
  from ranked
),
streaks as (
  -- correct_streak = how many of the most-recent attempts are correct,
  -- before hitting the first (most recent) wrong answer.
  select
    user_id, cert_code, domain_id, question_id,
    count(*) as correct_streak
  from first_miss
  where first_miss_rn is null or rn < first_miss_rn
  group by user_id, cert_code, domain_id, question_id
)
select
  la.user_id,
  la.cert_code,
  la.domain_id,
  la.question_id,
  coalesce(s.correct_streak, 0) as correct_streak,
  not la.last_is_correct as last_was_wrong,
  la.last_seen_at,
  coalesce(s.correct_streak, 0) >= 3 as is_mastered,
  (coalesce(s.correct_streak, 0) >= 3 and la.last_seen_at > now() - interval '3 days') as in_exclusion_window,
  case
    when coalesce(s.correct_streak, 0) >= 3 and la.last_seen_at > now() - interval '3 days' then null
    when not la.last_is_correct then 10
    when coalesce(s.correct_streak, 0) = 0 then 8
    when coalesce(s.correct_streak, 0) = 1 then 5
    when coalesce(s.correct_streak, 0) = 2 then 3
    else 1
  end as weight
from last_attempt la
left join streaks s
  on s.user_id = la.user_id
  and s.cert_code = la.cert_code
  and s.domain_id = la.domain_id
  and s.question_id = la.question_id;

grant select on public.question_mastery to authenticated;


-- ---------------------------------------------------------------------
-- 7. get_public_totals() / get_public_exam_stats() -- OPTIONAL, /stats page
-- ---------------------------------------------------------------------
create or replace function public.get_public_totals()
returns json
language sql
security definer
set search_path = ''
as $$
  select json_build_object(
    'total_users', (select count(*) from auth.users),
    'total_questions_answered', (select count(*) from public.attempt_questions)
  );
$$;

grant execute on function public.get_public_totals() to anon, authenticated;

create or replace function public.get_public_exam_stats()
returns json
language sql
security definer
set search_path = public
as $$
  select json_build_object(
    'cert_stats', coalesce(json_agg(cert_row), '[]'::json)
  )
  from (
    select json_build_object(
      'cert_code', ea.cert_code,
      'total_attempts', count(*),
      'total_passes', count(*) filter (where ea.passed),
      'avg_score', round(avg(ea.score_percent)::numeric, 1),
      'avg_time_minutes', round((avg(ea.time_taken_seconds) / 60.0)::numeric, 1),
      'fastest_pass_seconds', min(ea.time_taken_seconds) filter (where ea.passed),
      'domain_stats', (
        select coalesce(json_agg(json_build_object(
          'domain_id', d.domain_id,
          'avg_score', round(d.avg_score::numeric, 1)
        )), '[]'::json)
        from (
          select
            (kv.key)::int as domain_id,
            avg((kv.value)::numeric) as avg_score
          from public.exam_attempts ea2
          cross join lateral jsonb_each_text(ea2.domain_scores) as kv(key, value)
          where ea2.cert_code = ea.cert_code
          group by kv.key
        ) d
      ),
      'recent_passes', (
        select coalesce(json_agg(json_build_object(
          'passed_at', rp.attempted_at,
          'scaled_score', rp.scaled_score,
          'cert_code', rp.cert_code,
          'time_taken_seconds', rp.time_taken_seconds
        ) order by rp.attempted_at desc), '[]'::json)
        from (
          select attempted_at, scaled_score, cert_code, time_taken_seconds
          from public.exam_attempts
          where cert_code = ea.cert_code and passed
          order by attempted_at desc
          limit 5
        ) rp
      )
    ) as cert_row
    from public.exam_attempts ea
    group by ea.cert_code
  ) sub;
$$;

grant execute on function public.get_public_exam_stats() to anon, authenticated;

-- =====================================================================
-- Done. Next steps (outside this file):
--   1. Project Settings -> Data API: copy the Project URL + anon public
--      key into this repo's .env as VITE_SUPABASE_URL / VITE_SUPABASE_ANON_KEY.
--   2. Leave VITE_TURNSTILE_SITE_KEY blank (disables the captcha widget
--      locally; email/password sign-up still works).
--   3. Authentication -> Providers -> Email is enabled by default: nothing
--      else to configure for email/password-only auth.
--   4. Restart `npm run dev`, sign up on /login, then retry domain
--      practice -- progress and spaced repetition should now persist.
-- =====================================================================
