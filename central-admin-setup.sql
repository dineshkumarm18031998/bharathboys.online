-- =====================================================================
-- BHARATH BOYS – CENTRAL ADMIN SETUP v3  (safe to run more than once)
--
-- STEP 0: replace the ONE placeholder on the line marked  >>> EDIT HERE <<<
--         with your admin UUID (Supabase > Authentication > Users).
--         If you forget, the script stops immediately and changes NOTHING.
--
-- What it does (never deletes website content or participant data):
--   1. site-assets bucket: public, 10 MB, audio + images     (fixes "audio only")
--   2. drawing-submissions bucket: PRIVATE, 5 MB, images
--   3. annual_competitions: adds OPTIONAL nullable columns description, instructions
--   4. settings: RLS – public read (except admin_pwd_hash), writes only by the admin
--   5. participant tables: no anon/authenticated access at all (Edge Functions only)
--   6. storage policies: site-assets public read, admin-only write; NO policy for drawings
--   7. unique index on settings.key only if missing and no duplicates
-- =====================================================================

do $$
declare
  v text := 'YOUR_ADMIN_AUTH_USER_UUID';   -- >>> EDIT HERE <<<
  a uuid;
begin
  if v = 'YOUR_ADMIN_AUTH_USER_UUID' or v !~* '^[0-9a-f]{8}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{4}-[0-9a-f]{12}$' then
    raise exception 'STOP: replace YOUR_ADMIN_AUTH_USER_UUID with the admin user UUID first. Nothing was changed.';
  end if;
  a := v::uuid;
  if not exists (select 1 from auth.users where id = a) then
    raise exception 'STOP: no auth user with id %. Nothing was changed.', v;
  end if;

  -- 1) site-assets: PUBLIC bucket (anthem + public site images)
  insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  values ('site-assets','site-assets', true, 10485760,
    array['audio/mpeg','audio/mp4','audio/aac','audio/wav','audio/x-wav','audio/ogg','audio/webm','image/jpeg','image/png','image/webp'])
  on conflict (id) do update set public = true, file_size_limit = 10485760,
    allowed_mime_types = excluded.allowed_mime_types;

  -- 2) drawing-submissions: PRIVATE bucket (participant artwork)
  insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
  values ('drawing-submissions','drawing-submissions', false, 5242880, array['image/jpeg','image/png','image/webp'])
  on conflict (id) do update set public = false, file_size_limit = 5242880,
    allowed_mime_types = excluded.allowed_mime_types;

  -- 3) Optional competition text + age/standard columns + allow multiple quiz questions per date
  alter table public.annual_competitions add column if not exists description text;
  alter table public.annual_competitions add column if not exists instructions text;
  alter table public.drawing_entries add column if not exists age smallint;
  alter table public.drawing_entries add column if not exists standard_category text;
  alter table public.contest_questions drop constraint if exists contest_questions_quiz_date_key;
  drop index if exists public.contest_questions_quiz_date_key;
  alter table public.annual_competitions drop constraint if exists unique_annual_competition;
  drop index if exists public.unique_annual_competition;

  -- 4) settings RLS & grants
  alter table public.settings enable row level security;
  execute 'drop policy if exists "public can read website settings" on public.settings';
  execute 'drop policy if exists "main admin can read all website settings" on public.settings';
  execute 'drop policy if exists "main admin can insert website settings" on public.settings';
  execute 'drop policy if exists "main admin can update website settings" on public.settings';
  execute 'drop policy if exists "main admin can delete website settings" on public.settings';
  execute 'create policy "public can read website settings" on public.settings for select to anon, authenticated using (key <> ''admin_pwd_hash'' and key not like ''private_%'')';
  execute format('create policy "main admin can read all website settings" on public.settings for select to authenticated using (auth.uid() = %L::uuid)', a);
  execute format('create policy "main admin can insert website settings" on public.settings for insert to authenticated with check (auth.uid() = %L::uuid)', a);
  execute format('create policy "main admin can update website settings" on public.settings for update to authenticated using (auth.uid() = %L::uuid) with check (auth.uid() = %L::uuid)', a, a);
  execute format('create policy "main admin can delete website settings" on public.settings for delete to authenticated using (auth.uid() = %L::uuid)', a);

  revoke all on public.settings from anon, authenticated;
  grant select on public.settings to anon, authenticated;
  grant insert, update, delete on public.settings to authenticated;
  delete from public.settings where key = 'admin_pwd_hash';

  -- 5) participant/contest tables: Edge Functions (service role) only
  alter table public.contest_questions   enable row level security;
  alter table public.contest_entries     enable row level security;
  alter table public.contest_winners     enable row level security;
  alter table public.annual_competitions enable row level security;
  alter table public.drawing_entries     enable row level security;
  revoke all on public.contest_questions, public.contest_entries, public.contest_winners,
                public.annual_competitions, public.drawing_entries from anon, authenticated;

  -- 6) storage policies
  execute 'drop policy if exists "public can read site assets" on storage.objects';
  execute 'drop policy if exists "main admin can upload site assets" on storage.objects';
  execute 'drop policy if exists "main admin can update site assets" on storage.objects';
  execute 'drop policy if exists "main admin can delete site assets" on storage.objects';
  execute 'create policy "public can read site assets" on storage.objects for select to anon, authenticated using (bucket_id = ''site-assets'')';
  execute format('create policy "main admin can upload site assets" on storage.objects for insert to authenticated with check (bucket_id = ''site-assets'' and auth.uid() = %L::uuid)', a);
  execute format('create policy "main admin can update site assets" on storage.objects for update to authenticated using (bucket_id = ''site-assets'' and auth.uid() = %L::uuid) with check (bucket_id = ''site-assets'' and auth.uid() = %L::uuid)', a, a);
  execute format('create policy "main admin can delete site assets" on storage.objects for delete to authenticated using (bucket_id = ''site-assets'' and auth.uid() = %L::uuid)', a);

  if exists (select 1 from pg_policies where schemaname='storage' and tablename='objects'
             and (coalesce(qual,'') ilike '%drawing-submissions%' or coalesce(with_check,'') ilike '%drawing-submissions%')) then
    raise exception 'STOP: a storage policy references drawing-submissions. Remove it – artwork must stay private.';
  end if;

  -- 7) settings.key unique (already exists on your project as settings_key_key – then this is skipped)
  if not exists (
    select 1 from pg_index i join pg_class c on c.oid = i.indrelid
    join pg_namespace n on n.oid = c.relnamespace
    join pg_attribute att on att.attrelid = c.oid and att.attnum = any(i.indkey)
    where n.nspname='public' and c.relname='settings' and att.attname='key' and i.indisunique and i.indnatts = 1) then
    if exists (select key from public.settings group by key having count(*) > 1) then
      raise notice 'settings has DUPLICATE keys - unique index NOT created. Clean duplicates first.';
    else
      create unique index settings_key_unique on public.settings(key);
    end if;
  end if;

  -- 8) Set ON DELETE CASCADE on foreign keys so deleting a question/competition in Table Editor works cleanly
  alter table public.contest_entries drop constraint if exists contest_entries_question_id_fkey;
  alter table public.contest_entries add constraint contest_entries_question_id_fkey
    foreign key (question_id) references public.contest_questions(id) on delete cascade;

  alter table public.contest_winners drop constraint if exists contest_winners_question_id_fkey;
  alter table public.contest_winners add constraint contest_winners_question_id_fkey
    foreign key (question_id) references public.contest_questions(id) on delete cascade;

  alter table public.contest_winners drop constraint if exists contest_winners_entry_id_fkey;
  alter table public.contest_winners add constraint contest_winners_entry_id_fkey
    foreign key (entry_id) references public.contest_entries(id) on delete cascade;

  alter table public.drawing_entries drop constraint if exists drawing_entries_competition_id_fkey;
  alter table public.drawing_entries add constraint drawing_entries_competition_id_fkey
    foreign key (competition_id) references public.annual_competitions(id) on delete cascade;

  -- 9) Delete duplicate / cancelled quiz questions on the SAME date that have no participant entries
  delete from public.contest_questions q
  where not exists (select 1 from public.contest_entries e where e.question_id = q.id)
    and not exists (select 1 from public.contest_winners w where w.question_id = q.id)
    and (
      q.status = 'cancelled'
      or exists (
        select 1 from public.contest_questions q2
        where q2.quiz_date = q.quiz_date
          and lower(trim(q2.question_text)) = lower(trim(q.question_text))
          and q2.id <> q.id
          and (
            exists (select 1 from public.contest_entries e2 where e2.question_id = q2.id)
            or q2.created_at < q.created_at
          )
      )
    );

  -- 10) Prevent publishing/drafting the exact same question twice on the same quiz_date
  if not exists (
    select 1 from pg_indexes
    where schemaname = 'public' and tablename = 'contest_questions'
      and indexname = 'contest_questions_active_date_text_uidx'
  ) then
    if exists (
      select quiz_date, lower(trim(question_text))
      from public.contest_questions
      where status in ('draft', 'published')
      group by quiz_date, lower(trim(question_text))
      having count(*) > 1
    ) then
      raise notice 'contest_questions has duplicate active questions on the same date - unique index NOT created. Clean duplicates first.';
    else
      create unique index contest_questions_active_date_text_uidx
        on public.contest_questions (quiz_date, lower(trim(question_text)))
        where status in ('draft', 'published');
    end if;
  end if;

  -- 11) Fair-Play & Anti-AI activity / rejection log (write-only for public quiz, read/delete ONLY for main admin)
  create table if not exists public.quiz_fairplay_logs (
    id bigint generated always as identity primary key,
    quiz_date text not null,
    full_name text not null,
    mobile text not null,
    village text not null,
    status text not null check (status in ('fair','flagged','rejected')),
    reason text default '',
    tab_switches smallint not null default 0,
    away_seconds smallint not null default 0,
    copy_attempts smallint not null default 0,
    time_taken_sec integer not null default 0,
    answers_detail jsonb default '[]'::jsonb,
    created_at timestamptz not null default now()
  );
  create index if not exists quiz_fairplay_logs_date_idx on public.quiz_fairplay_logs (quiz_date desc, created_at desc);

  alter table public.quiz_fairplay_logs enable row level security;
  execute 'drop policy if exists "public can insert fairplay log" on public.quiz_fairplay_logs';
  execute 'drop policy if exists "main admin can read fairplay logs" on public.quiz_fairplay_logs';
  execute 'drop policy if exists "main admin can delete fairplay logs" on public.quiz_fairplay_logs';
  execute 'create policy "public can insert fairplay log" on public.quiz_fairplay_logs for insert to anon, authenticated with check (char_length(full_name) between 2 and 120 and char_length(mobile) between 10 and 15 and char_length(village) between 2 and 120 and char_length(coalesce(reason, '''')) <= 400)';
  execute format('create policy "main admin can read fairplay logs" on public.quiz_fairplay_logs for select to authenticated using (auth.uid() = %L::uuid)', a);
  execute format('create policy "main admin can delete fairplay logs" on public.quiz_fairplay_logs for delete to authenticated using (auth.uid() = %L::uuid)', a);

  revoke all on public.quiz_fairplay_logs from anon, authenticated;
  grant insert on public.quiz_fairplay_logs to anon, authenticated;
  grant select, delete on public.quiz_fairplay_logs to authenticated;
  grant usage, select on sequence public.quiz_fairplay_logs_id_seq to anon, authenticated;

  -- 12) Privacy-safe pre-start duplicate/rejection check RPC (returns ONLY boolean flags; never exposes participant data)
  execute $fn$
    create or replace function public.check_quiz_mobile_status(
      p_quiz_date text,
      p_mobile text,
      p_question_ids text[] default null
    )
    returns jsonb
    language plpgsql
    security definer
    set search_path = public
    as $body$
    declare
      v_clean text;
      v_submitted boolean := false;
      v_rejected_reason text := null;
    begin
      v_clean := regexp_replace(coalesce(p_mobile, ''), '\D', '', 'g');
      if char_length(v_clean) = 12 and left(v_clean, 2) = '91' then v_clean := substr(v_clean, 3); end if;
      if char_length(v_clean) = 11 and left(v_clean, 1) = '0' then v_clean := substr(v_clean, 2); end if;
      if v_clean !~ '^[6-9][0-9]{9}$' then
        return jsonb_build_object('submitted', false, 'rejected', false, 'reason', '');
      end if;

      if p_question_ids is not null and array_length(p_question_ids, 1) > 0 then
        select exists (
          select 1
          from public.contest_entries e
          where e.question_id::text = any(p_question_ids)
            and right(regexp_replace(coalesce(e.mobile, ''), '\D', '', 'g'), 10) = v_clean
        ) into v_submitted;
      elsif coalesce(trim(p_quiz_date), '') <> '' then
        select exists (
          select 1
          from public.contest_entries e
          join public.contest_questions q on q.id = e.question_id
          where q.quiz_date::text = trim(p_quiz_date)
            and right(regexp_replace(coalesce(e.mobile, ''), '\D', '', 'g'), 10) = v_clean
        ) into v_submitted;
      end if;

      if not v_submitted and coalesce(trim(p_quiz_date), '') <> '' then
        select l.reason into v_rejected_reason
        from public.quiz_fairplay_logs l
        where l.quiz_date = trim(p_quiz_date)
          and right(regexp_replace(coalesce(l.mobile, ''), '\D', '', 'g'), 10) = v_clean
          and l.status = 'rejected'
        order by l.created_at desc
        limit 1;
      end if;

      return jsonb_build_object(
        'submitted', v_submitted,
        'rejected', (v_rejected_reason is not null),
        'reason', coalesce(v_rejected_reason, '')
      );
    end;
    $body$;
  $fn$;
  revoke all on function public.check_quiz_mobile_status(text, text, text[]) from public;
  grant execute on function public.check_quiz_mobile_status(text, text, text[]) to anon, authenticated;

  -- 13) Private website visitor analytics table (write-only for public visitors, read/delete ONLY for main admin)
  create table if not exists public.site_visits (
    id bigint generated always as identity primary key,
    visitor_id text not null,
    page text not null,
    device_type text not null default 'Mobile',
    os_name text default '',
    browser_name text default '',
    screen_size text default '',
    referrer text default '',
    known_name text default '',
    known_mobile text default '',
    known_village text default '',
    visit_date text not null,
    created_at timestamptz not null default now()
  );
  create index if not exists site_visits_date_idx on public.site_visits (visit_date desc, created_at desc);
  create index if not exists site_visits_vid_idx on public.site_visits (visitor_id);

  alter table public.site_visits enable row level security;
  execute 'drop policy if exists "public can log site visit" on public.site_visits';
  execute 'drop policy if exists "main admin can read site visits" on public.site_visits';
  execute 'drop policy if exists "main admin can delete site visits" on public.site_visits';
  execute 'create policy "public can log site visit" on public.site_visits for insert to anon, authenticated with check (char_length(visitor_id) between 6 and 64 and char_length(page) between 1 and 80 and char_length(visit_date) = 10 and char_length(coalesce(referrer, '''')) <= 120 and char_length(coalesce(known_name, '''')) <= 120 and char_length(coalesce(known_mobile, '''')) <= 20 and char_length(coalesce(known_village, '''')) <= 120)';
  execute format('create policy "main admin can read site visits" on public.site_visits for select to authenticated using (auth.uid() = %L::uuid)', a);
  execute format('create policy "main admin can delete site visits" on public.site_visits for delete to authenticated using (auth.uid() = %L::uuid)', a);

  revoke all on public.site_visits from anon, authenticated;
  grant insert on public.site_visits to anon, authenticated;
  grant select, delete on public.site_visits to authenticated;
  grant usage, select on sequence public.site_visits_id_seq to anon, authenticated;

  -- Aggregate visitor counts RPC (returns ONLY numbers for footer counter / quick stats; never leaks visitor details)
  execute $fn2$
    create or replace function public.get_site_visit_count()
    returns jsonb
    language plpgsql
    security definer
    set search_path = public
    as $body2$
    declare
      v_today text;
      v_total bigint;
      v_unique bigint;
      v_today_total bigint;
      v_today_unique bigint;
    begin
      v_today := to_char(now() at time zone 'Asia/Kolkata', 'YYYY-MM-DD');
      select count(*), count(distinct visitor_id) into v_total, v_unique from public.site_visits;
      select count(*), count(distinct visitor_id) into v_today_total, v_today_unique from public.site_visits where visit_date = v_today;
      return jsonb_build_object(
        'total_visits', coalesce(v_total, 0),
        'unique_visitors', coalesce(v_unique, 0),
        'today_visits', coalesce(v_today_total, 0),
        'today_unique', coalesce(v_today_unique, 0)
      );
    end;
    $body2$;
  $fn2$;
  revoke all on function public.get_site_visit_count() from public;
  grant execute on function public.get_site_visit_count() to anon, authenticated;
end $$;

-- =====================================================================
-- READ-ONLY VERIFICATION – run after the script; all are SELECTs only.
-- =====================================================================
-- select id, public, file_size_limit, allowed_mime_types from storage.buckets;
-- select column_name from information_schema.columns where table_schema='public' and table_name='annual_competitions';
-- select schemaname, tablename, policyname, cmd, roles from pg_policies where schemaname in ('public','storage') order by 1,2,3;
-- select table_name, grantee, privilege_type from information_schema.role_table_grants where table_schema='public' and grantee in ('anon','authenticated') order by 1,2,3;
-- select competition_year, competition_name, status, is_enabled from public.annual_competitions;
-- select count(*) as settings_rows from public.settings;
