-- Despedida de Sanae · MIGRACIÓN: añade el rosco del pasapalabra (domingo) sin borrar nada.
-- Pegar en Supabase > SQL Editor > New query > Run. Se puede ejecutar más de una vez.
-- NO toca el progreso, los textos ni las fechas que ya hay. Después, ejecutar contenido-rosco.sql (privado).

alter table public.days add column if not exists kind text not null default 'words';

-- [ROSCO-TABLA-INICIO]
-- Rosco del pasapalabra: una fila por letra. Sin RLS para anon: solo se lee con app_state().
create table if not exists public.rosco (
  letter text primary key,
  pos int not null unique,
  mode text not null default 'empieza' check (mode in ('empieza', 'contiene')),  -- «Empieza por» / «Contiene la»
  clue text not null default '',
  answer text not null default '',                -- cómo se enseña la respuesta al final si falla
  accept text not null default '',                -- respuestas válidas separadas por |
  status text not null default 'pending' check (status in ('pending', 'correct', 'wrong')),
  skips int not null default 0                    -- veces que ha dicho «pasapalabra» en esta letra
);
alter table public.rosco enable row level security;
revoke all on public.rosco from anon;
grant all on public.rosco to authenticated;
drop policy if exists admin_rosco on public.rosco;
create policy admin_rosco on public.rosco for all to authenticated using (true) with check (true);

-- [ROSCO-FUNCIONES-INICIO]
-- Estado del rosco que ve Sanae: letras con su estado y SOLO la pista de la letra que le toca.
-- Las respuestas fallidas solo se enseñan cuando el rosco ha terminado.
create or replace function public.rosco_view() returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  cur public.rosco;
  n_ok int; n_bad int; n_pend int;
  letters jsonb; fin boolean;
begin
  select count(*) filter (where status = 'correct'), count(*) filter (where status = 'wrong'), count(*) filter (where status = 'pending')
    into n_ok, n_bad, n_pend from public.rosco;
  fin := n_pend = 0 and (n_ok + n_bad) > 0;
  select coalesce(jsonb_agg(jsonb_build_object('letter', letter, 'status', status) order by pos), '[]'::jsonb) into letters from public.rosco;
  select * into cur from public.rosco where status = 'pending' order by skips, pos limit 1;
  return jsonb_build_object(
    'letters', letters, 'ok', n_ok, 'bad', n_bad, 'pending', n_pend, 'total', n_ok + n_bad + n_pend, 'finished', fin,
    'current', case when cur.letter is null then null else jsonb_build_object('letter', cur.letter, 'mode', cur.mode, 'clue', cur.clue, 'round', cur.skips + 1) end,
    'missed', case when fin then (select coalesce(jsonb_agg(jsonb_build_object('letter', letter, 'answer', answer) order by pos), '[]'::jsonb) from public.rosco where status = 'wrong') else '[]'::jsonb end
  );
end $$;

-- Lo que ve Sanae. Las respuestas y lo bloqueado nunca salen de aquí.
create or replace function public.app_state() returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  d record;
  w record;
  words jsonb;
  ws jsonb;
  st text;
  prev_done boolean;
  all_solved boolean;
  out jsonb := '[]'::jsonb;
  is_open boolean;
  rv jsonb;
  is_fin boolean;
begin
  for d in select * from public.days order by pos loop
    is_open := public.day_open(d.force_open, d.opens_at);
    words := '[]'::jsonb;
    prev_done := true;
    all_solved := true;
    rv := null;
    if d.kind = 'rosco' then
      all_solved := false;
      if is_open then rv := public.rosco_view(); end if;
    else
      for w in select * from public.words where day = d.id order by pos loop
        if w.solved then
          st := 'solved';
        elsif w.fails >= 3 then
          st := 'blown';
        elsif d.seq then
          st := case when prev_done then 'active' else 'locked' end;
        else
          st := case when w.unlocked then 'active' else 'locked' end;
        end if;
        if st <> 'solved' then all_solved := false; end if;
        prev_done := prev_done and st in ('solved', 'blown');
        ws := jsonb_build_object('id', w.id, 'pos', w.pos, 'status', st, 'fails', w.fails);
        if st in ('active', 'blown') then ws := ws || jsonb_build_object('riddle', w.riddle); end if;
        if st = 'solved' then ws := ws || jsonb_build_object('label', w.label, 'clue', w.clue); end if;
        words := words || ws;
      end loop;
    end if;
    if d.kind = 'rosco' then
      is_fin := is_open and coalesce((rv->>'finished')::boolean, false);
    else
      is_fin := is_open and not exists (select 1 from jsonb_array_elements(words) e where e->>'status' in ('active', 'locked')) and jsonb_array_length(words) > 0;
    end if;
    out := out || jsonb_build_array(jsonb_build_object(
      'id', d.id, 'title', d.title, 'kicker', d.kicker, 'open', is_open, 'kind', d.kind,
      'intro', case when is_open then d.intro else '' end,
      'words', case when is_open then words else '[]'::jsonb end,
      'rosco', rv,
      'finished', is_fin,
      'all_solved', is_open and all_solved and jsonb_array_length(words) > 0,
      'plan_title', case when is_open and ((all_solved and jsonb_array_length(words) > 0) or d.plan_force) then d.plan_title else null end,
      'plan_body', case when is_open and ((all_solved and jsonb_array_length(words) > 0) or d.plan_force) then d.plan_body else null end
    ));
  end loop;
  return jsonb_build_object('days', out);
end $$;

-- Una respuesta del rosco. «letter» es la letra que Sanae ve en pantalla: si ya no es la que toca
-- (doble toque, otro móvil), no se cuenta. Devuelve {ok, letter}. Acierto o fallo cierran la letra.
create or replace function public.app_rosco_try(letter text, guess text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  d public.days;
  r public.rosco;
  g text := public.norm_word(guess);
  hit boolean;
begin
  select * into d from public.days where kind = 'rosco' order by pos limit 1;
  if not found or not public.day_open(d.force_open, d.opens_at) then return jsonb_build_object('ok', false, 'error', 'closed'); end if;
  select * into r from public.rosco where status = 'pending' order by skips, pos limit 1 for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'done'); end if;
  if r.letter is distinct from letter then return jsonb_build_object('ok', false, 'error', 'stale'); end if;
  if g = '' then return jsonb_build_object('ok', false, 'error', 'empty'); end if;
  select exists (select 1 from unnest(string_to_array(r.accept, '|')) a where public.norm_word(a) = g) into hit;
  update public.rosco set status = case when hit then 'correct' else 'wrong' end where rosco.letter = r.letter;
  return jsonb_build_object('ok', hit, 'letter', r.letter);
end $$;

-- «Pasapalabra»: deja la letra para la siguiente vuelta.
create or replace function public.app_rosco_pass(letter text) returns jsonb
language plpgsql security definer set search_path = public as $$
declare
  d public.days;
  r public.rosco;
begin
  select * into d from public.days where kind = 'rosco' order by pos limit 1;
  if not found or not public.day_open(d.force_open, d.opens_at) then return jsonb_build_object('ok', false, 'error', 'closed'); end if;
  select * into r from public.rosco where status = 'pending' order by skips, pos limit 1 for update;
  if not found then return jsonb_build_object('ok', false, 'error', 'done'); end if;
  if r.letter is distinct from letter then return jsonb_build_object('ok', false, 'error', 'stale'); end if;
  update public.rosco set skips = skips + 1 where rosco.letter = r.letter;
  return jsonb_build_object('ok', true, 'letter', r.letter);
end $$;

revoke all on function public.app_state(), public.rosco_view(), public.app_rosco_try(text, text), public.app_rosco_pass(text) from public;
grant execute on function public.app_state(), public.app_rosco_try(text, text), public.app_rosco_pass(text) to anon, authenticated;
