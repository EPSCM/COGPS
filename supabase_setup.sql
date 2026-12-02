-- ════════════════════════════════════════════════════════════
--  ORIENTATION — schéma Supabase (suivi en direct)
--  À coller dans : Supabase > SQL Editor > New query > Run
--
--  Principe de sécurité :
--   • Les tables sont fermées (RLS activée, aucune policy) : personne ne peut
--     lire ni écrire directement avec la clé publique.
--   • Les élèves passent par des fonctions qui ne savent qu'AJOUTER des données
--     (positions, postes validés) pour leur propre identifiant.
--   • L'enseignant lit les données uniquement via teacher_fetch(code, mot_de_passe).
-- ════════════════════════════════════════════════════════════

create extension if not exists pgcrypto with schema extensions;

-- ─── TABLES ─────────────────────────────────────────────────
create table if not exists public.sessions (
  code        text primary key,
  pin_hash    text not null,
  created_at  timestamptz not null default now()
);

create table if not exists public.students (
  id            uuid primary key,
  session_code  text not null references public.sessions(code) on delete cascade,
  prenom        text not null,
  nb_postes     int  not null check (nb_postes between 1 and 16),
  projet        jsonb not null default '[]'::jsonb,
  started_ms    bigint not null,
  finished      boolean not null default false,
  abandoned     boolean not null default false,
  complete      boolean not null default false,
  final_ms      bigint
);
create index if not exists students_session_idx on public.students(session_code);

create table if not exists public.points (
  id            bigint generated always as identity primary key,
  student_id    uuid not null references public.students(id) on delete cascade,
  session_code  text not null,
  lat           double precision not null,
  lng           double precision not null,
  acc           int,
  t_ms          bigint not null,          -- ms écoulées depuis le départ
  ts            bigint not null,          -- horodatage réel (epoch ms)
  unique (student_id, t_ms)
);
create index if not exists points_session_idx on public.points(session_code, id);

create table if not exists public.checkpoints (
  id            bigint generated always as identity primary key,
  student_id    uuid not null references public.students(id) on delete cascade,
  session_code  text not null,
  num           int  not null,
  time_ms       bigint not null,
  lat           double precision,
  lng           double precision,
  acc           int,
  answer        text not null default '',
  ts            bigint,
  unique (student_id, num)
);
create index if not exists checkpoints_session_idx on public.checkpoints(session_code);

-- ─── TABLES FERMÉES ─────────────────────────────────────────
alter table public.sessions    enable row level security;
alter table public.students    enable row level security;
alter table public.points      enable row level security;
alter table public.checkpoints enable row level security;

revoke all on public.sessions, public.students, public.points, public.checkpoints
  from anon, authenticated;

-- ─── FONCTIONS ÉLÈVE ────────────────────────────────────────
create or replace function public.session_exists(p_code text)
returns boolean
language sql security definer set search_path = public, extensions as $$
  select exists (select 1 from sessions where code = upper(p_code));
$$;

create or replace function public.student_start(
  p_id uuid, p_code text, p_prenom text, p_nb int, p_projet jsonb, p_started bigint
) returns void
language plpgsql security definer set search_path = public, extensions as $$
begin
  if not exists (select 1 from sessions where code = upper(p_code)) then
    raise exception 'session introuvable';
  end if;
  insert into students (id, session_code, prenom, nb_postes, projet, started_ms)
  values (p_id, upper(p_code), left(coalesce(p_prenom,'?'), 20),
          greatest(1, least(16, p_nb)), coalesce(p_projet, '[]'::jsonb), p_started)
  on conflict (id) do nothing;
end $$;

create or replace function public.student_push(
  p_id uuid, p_points jsonb, p_checkpoints jsonb, p_removed jsonb
) returns void
language plpgsql security definer set search_path = public, extensions as $$
declare v_code text;
begin
  select session_code into v_code from students where id = p_id;
  if v_code is null then raise exception 'eleve introuvable'; end if;

  -- 1) postes dé-validés par l'élève
  if jsonb_array_length(coalesce(p_removed, '[]'::jsonb)) > 0 then
    delete from checkpoints
     where student_id = p_id
       and num in (select (jsonb_array_elements_text(p_removed))::int);
  end if;

  -- 2) positions GPS (idempotent : un renvoi n'ajoute pas de doublon)
  insert into points (student_id, session_code, lat, lng, acc, t_ms, ts)
  select p_id, v_code, (x->>'lat')::float8, (x->>'lng')::float8,
         (x->>'acc')::int, (x->>'t')::bigint, (x->>'ts')::bigint
    from jsonb_array_elements(coalesce(p_points, '[]'::jsonb)) x
  on conflict (student_id, t_ms) do nothing;

  -- 3) postes validés + réponses
  insert into checkpoints (student_id, session_code, num, time_ms, lat, lng, acc, answer, ts)
  select p_id, v_code, (x->>'num')::int, (x->>'time')::bigint,
         (x->>'lat')::float8, (x->>'lng')::float8, (x->>'acc')::int,
         left(coalesce(x->>'answer', ''), 200), (x->>'ts')::bigint
    from jsonb_array_elements(coalesce(p_checkpoints, '[]'::jsonb)) x
  on conflict (student_id, num) do update
     set time_ms = excluded.time_ms, lat = excluded.lat, lng = excluded.lng,
         acc = excluded.acc, answer = excluded.answer, ts = excluded.ts;
end $$;

create or replace function public.student_finish(
  p_id uuid, p_final bigint, p_complete boolean, p_abandoned boolean
) returns void
language sql security definer set search_path = public, extensions as $$
  update students
     set finished = true, final_ms = p_final,
         complete = coalesce(p_complete, false), abandoned = coalesce(p_abandoned, false)
   where id = p_id;
$$;

-- ─── FONCTIONS ENSEIGNANT ───────────────────────────────────
create or replace function public.create_session(p_code text, p_pin text)
returns boolean
language plpgsql security definer set search_path = public, extensions as $$
begin
  if length(coalesce(p_code,'')) < 4 or length(coalesce(p_pin,'')) < 6 then
    raise exception 'parametres invalides';
  end if;
  insert into sessions (code, pin_hash)
  values (upper(p_code), crypt(p_pin, gen_salt('bf')));
  return true;
exception when unique_violation then
  return false;
end $$;

create or replace function public.teacher_fetch(p_code text, p_pin text, p_since bigint default 0)
returns jsonb
language plpgsql security definer set search_path = public, extensions as $$
declare
  v_hash text; v_students jsonb; v_cps jsonb; v_pts jsonb; v_max bigint;
begin
  select pin_hash into v_hash from sessions where code = upper(p_code);
  if v_hash is null or crypt(p_pin, v_hash) <> v_hash then
    raise exception 'acces refuse';
  end if;

  select coalesce(jsonb_agg(to_jsonb(s)), '[]'::jsonb) into v_students
    from students s where s.session_code = upper(p_code);

  select coalesce(jsonb_agg(to_jsonb(c)), '[]'::jsonb) into v_cps
    from checkpoints c where c.session_code = upper(p_code);

  select coalesce(jsonb_agg(jsonb_build_object(
           'id', p.id, 's', p.student_id, 'lat', p.lat, 'lng', p.lng,
           'acc', p.acc, 't', p.t_ms, 'ts', p.ts) order by p.id), '[]'::jsonb),
         coalesce(max(p.id), p_since)
    into v_pts, v_max
    from points p
   where p.session_code = upper(p_code) and p.id > p_since;

  return jsonb_build_object('students', v_students, 'checkpoints', v_cps,
                            'points', v_pts, 'max_id', v_max);
end $$;

create or replace function public.teacher_delete(p_code text, p_pin text)
returns boolean
language plpgsql security definer set search_path = public, extensions as $$
declare v_hash text;
begin
  select pin_hash into v_hash from sessions where code = upper(p_code);
  if v_hash is null or crypt(p_pin, v_hash) <> v_hash then
    raise exception 'acces refuse';
  end if;
  delete from sessions where code = upper(p_code);   -- cascade : élèves, positions, postes
  return true;
end $$;

grant execute on function
  public.session_exists(text),
  public.student_start(uuid, text, text, int, jsonb, bigint),
  public.student_push(uuid, jsonb, jsonb, jsonb),
  public.student_finish(uuid, bigint, boolean, boolean),
  public.create_session(text, text),
  public.teacher_fetch(text, text, bigint),
  public.teacher_delete(text, text)
to anon, authenticated;

-- ─── (OPTIONNEL) SUPPRESSION AUTOMATIQUE APRÈS 7 JOURS — RGPD ──
-- Activer d'abord l'extension : Database > Extensions > pg_cron
-- select cron.schedule('purge-orientation', '0 3 * * *',
--   $$ delete from public.sessions where created_at < now() - interval '7 days' $$);
