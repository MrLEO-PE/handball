-- Handball Class App: run once in Supabase, SQL Editor, New query, Run.
-- Tables are closed to the browser (RLS on, no policies). The app only calls the hb_ functions below,
-- which check the class code + student PIN or the teacher PIN. First teacher PIN: 1234 (change it in Setup).

create extension if not exists pgcrypto with schema extensions;

create table if not exists hb_settings(id int primary key default 1 check (id = 1), teacher_pin_hash text not null);
insert into hb_settings values (1, extensions.crypt('1234', extensions.gen_salt('bf'))) on conflict do nothing;

create table if not exists hb_classes(
  id uuid primary key default gen_random_uuid(), name text not null, code text not null,
  lesson_key text, lesson_date date,
  rel_diag boolean not null default false, rel_form boolean not null default false, rel_final boolean not null default false,
  ex jsonb not null default '{}');
create unique index if not exists hb_classes_code on hb_classes (upper(code));

create table if not exists hb_students(
  id uuid primary key default gen_random_uuid(), class_id uuid not null references hb_classes on delete cascade,
  name text not null, pin_hash text,
  diag_sub boolean not null default false, form_sub boolean not null default false, final_sub boolean not null default false,
  plan int, team text);

create table if not exists hb_assess(
  student_id uuid not null references hb_students on delete cascade, skill int not null check (skill between 1 and 5),
  self_diag int, teacher_diag int, self_form int, teacher_form int, self_final int, teacher_final int,
  primary key (student_id, skill));

create table if not exists hb_logs(
  id bigint generated always as identity primary key, student_id uuid not null references hb_students on delete cascade,
  kind text not null check (kind in ('exercise','match')), lesson_key text, level int,
  result text check (result in ('yes','nearly','no','won','draw','lost')), created_at timestamptz not null default now());

create table if not exists hb_team_lv(
  class_id uuid not null references hb_classes on delete cascade, team text not null, levels jsonb not null default '[]',
  primary key (class_id, team));

create table if not exists hb_bank_edits(id text primary key, edit jsonb not null);

alter table hb_settings enable row level security;
alter table hb_classes enable row level security;
alter table hb_students enable row level security;
alter table hb_assess enable row level security;
alter table hb_logs enable row level security;
alter table hb_team_lv enable row level security;
alter table hb_bank_edits enable row level security;

-- ---------- helpers (not callable from the app) ----------
create or replace function hb_tch(p_pin text) returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  if not exists (select 1 from hb_settings where teacher_pin_hash = crypt(coalesce(p_pin,''), teacher_pin_hash)) then
    raise exception 'Wrong teacher PIN'; end if;
end $$;

create or replace function hb_stu(p_code text, p_id uuid, p_pin text) returns hb_students language plpgsql security definer set search_path = public, extensions as $$
declare s hb_students;
begin
  select st.* into s from hb_students st join hb_classes c on c.id = st.class_id
   where st.id = p_id and upper(c.code) = upper(trim(p_code));
  if not found then raise exception 'Student not found in this class'; end if;
  if s.pin_hash is null then
    if coalesce(p_pin,'') !~ '^\d{4}$' then raise exception 'PIN must be 4 digits'; end if;
    update hb_students set pin_hash = crypt(p_pin, gen_salt('bf')) where id = p_id returning * into s;
  elsif s.pin_hash <> crypt(coalesce(p_pin,''), s.pin_hash) then raise exception 'Wrong PIN'; end if;
  return s;
end $$;

create or replace function hb_pub(s hb_students) returns jsonb language sql immutable as $$
  select jsonb_build_object('id', s.id, 'class_id', s.class_id, 'name', s.name, 'has_pin', s.pin_hash is not null,
    'diag_sub', s.diag_sub, 'form_sub', s.form_sub, 'final_sub', s.final_sub, 'plan', s.plan, 'team', s.team) $$;

create or replace function hb_my_lv(p_sid uuid) returns int language sql stable as $$
  select coalesce(self_final, self_form, self_diag) from hb_assess where student_id = p_sid and skill = 2 $$;

create or replace function hb_phase(p_key text) returns text language sql immutable as $$
  select case when p_key in ('diag','form','final') then p_key end $$;

-- ---------- student ----------
create or replace function hb_class_names(p_code text) returns jsonb language sql security definer set search_path = public as $$
  select coalesce(jsonb_agg(jsonb_build_object('id', s.id, 'name', s.name, 'has_pin', s.pin_hash is not null) order by s.name), '[]')
  from hb_students s join hb_classes c on c.id = s.class_id where upper(c.code) = upper(trim(p_code)) $$;

create or replace function hb_student_state(p_code text, p_id uuid, p_pin text) returns jsonb language plpgsql security definer set search_path = public as $$
declare s hb_students; c hb_classes; t jsonb := null; av numeric;
begin
  s := hb_stu(p_code, p_id, p_pin);
  select * into c from hb_classes where id = s.class_id;
  if s.team is not null then
    select avg(hb_my_lv(m.id)) into av from hb_students m where m.class_id = c.id and m.team = s.team;
    t := jsonb_build_object('name', s.team,
      'mates', (select jsonb_agg(m.name order by m.name) from hb_students m where m.class_id = c.id and m.team = s.team),
      'levels', coalesce((select levels from hb_team_lv where class_id = c.id and team = s.team), '[]'),
      'suggest', case when av is null then null else least(3, greatest(0, round(av) - 1)) end);
  end if;
  return jsonb_build_object(
    'student', hb_pub(s),
    'class', jsonb_build_object('name', c.name, 'lesson_key', c.lesson_key, 'lesson_date', c.lesson_date, 'ex', c.ex),
    'bank', (select coalesce(jsonb_object_agg(id, edit), '{}') from hb_bank_edits),
    'team', t,
    -- teacher marks reach the student only once shared and once the student has submitted that phase
    'assess', (select coalesce(jsonb_agg(jsonb_build_object('student_id', a.student_id, 'skill', a.skill,
        'self_diag', a.self_diag, 'self_form', a.self_form, 'self_final', a.self_final,
        'teacher_diag', case when c.rel_diag and s.diag_sub then a.teacher_diag end,
        'teacher_form', case when c.rel_form and s.form_sub then a.teacher_form end,
        'teacher_final', case when c.rel_final and s.final_sub then a.teacher_final end)), '[]')
      from hb_assess a where a.student_id = s.id),
    'logs', (select coalesce(jsonb_agg(jsonb_build_object('student_id', l.student_id, 'kind', l.kind, 'lesson_key', l.lesson_key,
        'level', l.level, 'result', l.result, 'created_at', l.created_at) order by l.id), '[]') from hb_logs l where l.student_id = s.id));
end $$;

create or replace function hb_student_team_level(p_code text, p_id uuid, p_pin text, p_drill int, p_level int) returns void language plpgsql security definer set search_path = public as $$
declare s hb_students; cur jsonb; nxt jsonb;
begin
  s := hb_stu(p_code, p_id, p_pin);
  if s.team is null then raise exception 'No team yet'; end if;
  -- warm-up drills have 4, 2 and 2 levels
  if p_drill is null or p_drill not between 0 and 2 or p_level is null or p_level < 0 or p_level >= (array[4,2,2])[p_drill + 1] then raise exception 'Bad level'; end if;
  select coalesce((select levels from hb_team_lv where class_id = s.class_id and team = s.team), '[]') into cur;
  select jsonb_agg(case when i = p_drill then to_jsonb(p_level) else cur -> i end order by i) into nxt
    from generate_series(0, greatest(p_drill, jsonb_array_length(cur) - 1)) i;
  insert into hb_team_lv values (s.class_id, s.team, nxt) on conflict (class_id, team) do update set levels = excluded.levels;
end $$;

create or replace function hb_student_log(p_code text, p_id uuid, p_pin text, p_kind text, p_lesson text, p_level int, p_result text) returns void language plpgsql security definer set search_path = public as $$
begin
  perform hb_stu(p_code, p_id, p_pin);
  if p_kind not in ('exercise','match') or length(coalesce(p_lesson,'')) > 30 then raise exception 'Bad log'; end if;
  insert into hb_logs (student_id, kind, lesson_key, level, result) values (p_id, p_kind, p_lesson, p_level, p_result);
end $$;

create or replace function hb_student_self(p_code text, p_id uuid, p_pin text, p_skill int, p_level int) returns void language plpgsql security definer set search_path = public as $$
declare s hb_students; c hb_classes; ph text;
begin
  s := hb_stu(p_code, p_id, p_pin);
  if p_skill not between 1 and 5 or p_level not between 1 and 4 then raise exception 'Bad level'; end if;
  select * into c from hb_classes where id = s.class_id;
  ph := hb_phase(c.lesson_key);
  if ph is null then raise exception 'Self-assessment is closed'; end if;
  if (ph = 'diag' and s.diag_sub) or (ph = 'form' and s.form_sub) or (ph = 'final' and s.final_sub) then raise exception 'Already submitted'; end if;
  insert into hb_assess (student_id, skill) values (s.id, p_skill) on conflict do nothing;
  update hb_assess set self_diag = case when ph = 'diag' then p_level else self_diag end,
    self_form = case when ph = 'form' then p_level else self_form end,
    self_final = case when ph = 'final' then p_level else self_final end
  where student_id = s.id and skill = p_skill;
end $$;

create or replace function hb_student_submit(p_code text, p_id uuid, p_pin text) returns void language plpgsql security definer set search_path = public as $$
declare s hb_students; ph text; n int;
begin
  s := hb_stu(p_code, p_id, p_pin);
  select hb_phase(lesson_key) into ph from hb_classes where id = s.class_id;
  if ph is null then raise exception 'Self-assessment is closed'; end if;
  select count(*) into n from hb_assess where student_id = s.id
    and case ph when 'diag' then self_diag when 'form' then self_form else self_final end is not null;
  if n < 5 then raise exception 'Choose a level for all 5 skills first'; end if;
  update hb_students set diag_sub = diag_sub or ph = 'diag', form_sub = form_sub or ph = 'form', final_sub = final_sub or ph = 'final' where id = s.id;
end $$;

create or replace function hb_student_plan(p_code text, p_id uuid, p_pin text, p_skill int) returns void language plpgsql security definer set search_path = public as $$
begin
  perform hb_stu(p_code, p_id, p_pin);
  if p_skill not between 1 and 5 then raise exception 'Bad choice'; end if;
  update hb_students set plan = p_skill where id = p_id;
end $$;

-- ---------- teacher ----------
create or replace function hb_teacher_state(p_pin text) returns jsonb language plpgsql security definer set search_path = public as $$
begin
  perform hb_tch(p_pin);
  return jsonb_build_object(
    'classes', (select coalesce(jsonb_agg(to_jsonb(c) order by c.name), '[]') from hb_classes c),
    'students', (select coalesce(jsonb_agg(hb_pub(s) order by s.name), '[]') from hb_students s),
    'assess', (select coalesce(jsonb_agg(to_jsonb(a)), '[]') from hb_assess a),
    'logs', (select coalesce(jsonb_agg(jsonb_build_object('student_id', l.student_id, 'kind', l.kind, 'lesson_key', l.lesson_key,
        'level', l.level, 'result', l.result, 'created_at', l.created_at) order by l.id), '[]') from hb_logs l),
    'teamLv', (select coalesce(jsonb_object_agg(class_id::text || '|' || team, levels), '{}') from hb_team_lv),
    'bankEdits', (select coalesce(jsonb_object_agg(id, edit), '{}') from hb_bank_edits));
end $$;

create or replace function hb_teacher_pick_ex(p_pin text, p_cls uuid, p_slot text, p_ex text) returns void language plpgsql security definer set search_path = public as $$
begin
  perform hb_tch(p_pin);
  if p_slot !~ '^(mine:)?(pd|pos|shoot)$' or p_ex !~ '^[a-z0-9]{1,30}$' then raise exception 'Unknown exercise'; end if;
  update hb_classes set ex = ex || jsonb_build_object(p_slot, p_ex) where id = p_cls;
end $$;

create or replace function hb_teacher_edit_ex(p_pin text, p_ex text, p_edit jsonb) returns void language plpgsql security definer set search_path = public as $$
begin
  perform hb_tch(p_pin);
  if p_ex !~ '^[a-z0-9]{1,30}$' then raise exception 'Unknown exercise'; end if;
  if p_edit is null then delete from hb_bank_edits where id = p_ex; return; end if;
  if length(coalesce(p_edit->>'title','')) not between 1 and 80 or length(coalesce(p_edit->>'setup','')) not between 1 and 500
     or jsonb_typeof(p_edit->'v') <> 'array' or jsonb_array_length(p_edit->'v') <> 3
     or exists (select 1 from jsonb_array_elements(p_edit->'v') v where length(coalesce(v->>'how','')) not between 1 and 300 or length(coalesce(v->>'target','')) not between 1 and 200)
  then raise exception 'Fill in every box'; end if;
  insert into hb_bank_edits values (p_ex, jsonb_build_object('title', p_edit->'title', 'setup', p_edit->'setup',
    'v', (select jsonb_agg(jsonb_build_object('how', v->'how', 'target', v->'target')) from jsonb_array_elements(p_edit->'v') v)))
  on conflict (id) do update set edit = excluded.edit;
end $$;

create or replace function hb_teacher_set_lesson(p_pin text, p_cls uuid, p_key text, p_date date) returns void language plpgsql security definer set search_path = public as $$
begin
  perform hb_tch(p_pin);
  if p_key not in ('diag','pd','pos','shoot','form','mine','final') then raise exception 'Unknown lesson'; end if;
  update hb_classes set lesson_key = p_key, lesson_date = p_date where id = p_cls;
end $$;

create or replace function hb_teacher_assess(p_pin text, p_sid uuid, p_skill int, p_phase text, p_level int) returns void language plpgsql security definer set search_path = public as $$
begin
  perform hb_tch(p_pin);
  if p_skill not between 1 and 5 or hb_phase(p_phase) is null or (p_level is not null and p_level not between 1 and 4) then raise exception 'Bad level'; end if;
  insert into hb_assess (student_id, skill) values (p_sid, p_skill) on conflict do nothing;
  update hb_assess set teacher_diag = case when p_phase = 'diag' then p_level else teacher_diag end,
    teacher_form = case when p_phase = 'form' then p_level else teacher_form end,
    teacher_final = case when p_phase = 'final' then p_level else teacher_final end
  where student_id = p_sid and skill = p_skill;
end $$;

create or replace function hb_teacher_release(p_pin text, p_cls uuid, p_phase text, p_on boolean) returns void language plpgsql security definer set search_path = public as $$
begin
  perform hb_tch(p_pin);
  update hb_classes set rel_diag = case when p_phase = 'diag' then p_on else rel_diag end,
    rel_form = case when p_phase = 'form' then p_on else rel_form end,
    rel_final = case when p_phase = 'final' then p_on else rel_final end where id = p_cls;
end $$;

create or replace function hb_teacher_reopen(p_pin text, p_sid uuid, p_phase text) returns void language plpgsql security definer set search_path = public as $$
begin
  perform hb_tch(p_pin);
  update hb_students set diag_sub = diag_sub and p_phase <> 'diag', form_sub = form_sub and p_phase <> 'form',
    final_sub = final_sub and p_phase <> 'final' where id = p_sid;
end $$;

create or replace function hb_teacher_add_class(p_pin text, p_name text, p_code text) returns void language plpgsql security definer set search_path = public as $$
begin
  perform hb_tch(p_pin);
  if length(trim(coalesce(p_name,''))) = 0 or length(trim(coalesce(p_code,''))) = 0 then raise exception 'Name and code needed'; end if;
  if exists (select 1 from hb_classes where upper(code) = upper(trim(p_code))) then raise exception 'Class code already used'; end if;
  insert into hb_classes (name, code) values (trim(p_name), trim(p_code));
end $$;

create or replace function hb_teacher_add_students(p_pin text, p_cls uuid, p_names text[]) returns void language plpgsql security definer set search_path = public as $$
begin
  perform hb_tch(p_pin);
  insert into hb_students (class_id, name) select p_cls, trim(n) from unnest(p_names) n where length(trim(n)) > 0;
end $$;

create or replace function hb_teacher_set_team(p_pin text, p_sid uuid, p_team text) returns void language plpgsql security definer set search_path = public as $$
begin
  perform hb_tch(p_pin);
  update hb_students set team = nullif(trim(coalesce(p_team,'')), '') where id = p_sid;
end $$;

-- balanced teams: rank by diagnostic total (teacher mark, else self), then snake draft
create or replace function hb_teacher_auto_teams(p_pin text, p_cls uuid, p_n int) returns void language plpgsql security definer set search_path = public as $$
begin
  perform hb_tch(p_pin);
  if p_n not between 2 and 8 then raise exception 'Choose 2 to 8 teams'; end if;
  with r as (
    select s.id, row_number() over (order by coalesce((select sum(coalesce(a.teacher_diag, a.self_diag, 0)) from hb_assess a where a.student_id = s.id), 0) desc) - 1 as i
    from hb_students s where s.class_id = p_cls)
  update hb_students s set team = 'Team ' || (1 + case when (r.i / p_n) % 2 = 1 then p_n - 1 - r.i % p_n else r.i % p_n end)
  from r where r.id = s.id;
end $$;

create or replace function hb_teacher_reset_pin(p_pin text, p_sid uuid) returns void language plpgsql security definer set search_path = public as $$
begin perform hb_tch(p_pin); update hb_students set pin_hash = null where id = p_sid; end $$;

create or replace function hb_teacher_remove_student(p_pin text, p_sid uuid) returns void language plpgsql security definer set search_path = public as $$
begin perform hb_tch(p_pin); delete from hb_students where id = p_sid; end $$;

create or replace function hb_teacher_set_pin(p_pin text, p_new text) returns void language plpgsql security definer set search_path = public, extensions as $$
begin
  perform hb_tch(p_pin);
  if coalesce(p_new,'') !~ '^\d{4,8}$' then raise exception 'PIN must be 4 to 8 digits'; end if;
  update hb_settings set teacher_pin_hash = crypt(p_new, gen_salt('bf'));
end $$;

-- helpers stay private; the other hb_ functions keep Supabase's default execute grant for the app
revoke execute on function hb_tch(text), hb_stu(text,uuid,text), hb_pub(hb_students), hb_my_lv(uuid), hb_phase(text) from public, anon, authenticated;
