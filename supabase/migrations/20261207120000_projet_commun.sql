-- Pointeuse : déménagement vers le projet Supabase commun
-- (celui de l'Académie, d'Arcane Surge, FreshList…). Appliquée le 07/12/2026.
--
-- La Pointeuse n'utilise pas les comptes Supabase : chaque « compte » est
-- identifié par un code de synchro (stocké haché en SHA-256) et un code de
-- partage en lecture seule. Les tables vivent dans le schéma privé
-- `pointeuse` (non exposé par l'API) ; le site n'appelle que les fonctions
-- public.pointeuse_* (SECURITY DEFINER), autorisées au rôle anon.

create schema pointeuse;
revoke all on schema pointeuse from public, anon, authenticated;

-- ─── Tables ───────────────────────────────────────────────────────────────
create table pointeuse.comptes (
  id         uuid primary key default gen_random_uuid(),
  sync_hash  bytea not null unique,
  share_code text  not null unique,
  nom        text  not null default '' check (char_length(nom) <= 40),
  etat       jsonb not null default '{}'::jsonb,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);
create index comptes_created_at_idx on pointeuse.comptes (created_at);

create table pointeuse.jours (
  compte_id  uuid not null references pointeuse.comptes(id) on delete cascade,
  jour       date not null check (jour >= date '2000-01-01' and jour <= date '2100-01-01'),
  arr        bigint not null,
  dep        bigint,
  target     integer not null default 0 check (target >= 0 and target <= 1440),
  pause      integer not null default 0 check (pause >= 0 and pause <= 1440),
  updated_at timestamptz not null default now(),
  primary key (compte_id, jour),
  check (dep is null or dep >= arr)
);

alter table pointeuse.comptes enable row level security;
alter table pointeuse.jours   enable row level security;
revoke all on all tables in schema pointeuse from public, anon, authenticated;

-- ─── Fonctions internes ───────────────────────────────────────────────────
create function pointeuse.norm(p text)
 returns text language sql immutable set search_path to ''
as $function$
  select regexp_replace(upper(coalesce(p, '')), '\s', '', 'g')
$function$;

create function pointeuse.clean_etat(p jsonb)
 returns jsonb language plpgsql immutable set search_path to ''
as $function$
declare r jsonb := '{}'::jsonb;
begin
  if p is null or jsonb_typeof(p) <> 'object' then return r; end if;
  if jsonb_typeof(p->'d') = 'string' and (p->>'d') ~ '^\d{4}-\d{2}-\d{2}$' then
    r := r || jsonb_build_object('d', p->>'d');
  end if;
  if jsonb_typeof(p->'arr') = 'number' and (p->>'arr')::numeric between 0 and 99999999999999 then
    r := r || jsonb_build_object('arr', trunc((p->>'arr')::numeric)::bigint);
  end if;
  if jsonb_typeof(p->'dep') = 'number' and (p->>'dep')::numeric between 0 and 99999999999999 then
    r := r || jsonb_build_object('dep', trunc((p->>'dep')::numeric)::bigint);
  end if;
  if jsonb_typeof(p->'target') = 'number' and (p->>'target')::numeric between 0 and 1440 then
    r := r || jsonb_build_object('target', trunc((p->>'target')::numeric)::int);
  end if;
  if jsonb_typeof(p->'pause') = 'number' and (p->>'pause')::numeric between 0 and 1440 then
    r := r || jsonb_build_object('pause', trunc((p->>'pause')::numeric)::int);
  end if;
  return r;
end $function$;

create function pointeuse.gen_code()
 returns text language plpgsql set search_path to ''
as $function$
declare
  alphabet constant text := 'ABCDEFGHJKLMNPQRSTUVWXYZ23456789!@#$&*+=?';
  n constant int := 41;
  b bytea; c text; i int; v int;
begin
  loop
    b := extensions.gen_random_bytes(32);
    c := '';
    i := 0;
    while i < 32 and char_length(c) < 8 loop
      v := get_byte(b, i);
      if v < 246 then  -- rejet pour éviter le biais du modulo (246 = 6 * 41)
        c := c || substr(alphabet, (v % n) + 1, 1);
      end if;
      i := i + 1;
    end loop;
    if char_length(c) = 8 and c ~ '[A-Z]' and c ~ '[2-9]' and c ~ '[!@#$&*+=?]' then
      return c;
    end if;
  end loop;
end $function$;

create function pointeuse.compte_id(p_code text)
 returns uuid language sql stable set search_path to ''
as $function$
  select c.id from pointeuse.comptes c where c.sync_hash = extensions.digest(pointeuse.norm(p_code), 'sha256')
$function$;

create function pointeuse.jours_json(p_cid uuid, p_de date, p_a date)
 returns jsonb language sql stable set search_path to ''
as $function$
  select coalesce(jsonb_agg(jsonb_build_object('jour', j.jour, 'arr', j.arr, 'dep', j.dep, 'target', j.target, 'pause', j.pause) order by j.jour), '[]'::jsonb)
  from pointeuse.jours j
  where j.compte_id = p_cid and j.jour between p_de and least(p_a, p_de + 400)
$function$;

create function pointeuse.set_jour(p_cid uuid, p_jour date, p_etat jsonb)
 returns void language plpgsql set search_path to ''
as $function$
declare e jsonb := pointeuse.clean_etat(p_etat); a bigint; d bigint;
begin
  if p_jour is null or p_jour < date '2000-01-01' or p_jour > date '2100-01-01' then
    raise exception 'Date invalide.' using errcode = 'P0001';
  end if;
  a := (e->>'arr')::bigint; d := (e->>'dep')::bigint;
  if a is null then
    delete from pointeuse.jours j where j.compte_id = p_cid and j.jour = p_jour;
    return;
  end if;
  if d is not null and (d < a or d - a > 86400000) then d := null; end if;
  insert into pointeuse.jours as j (compte_id, jour, arr, dep, target, pause, updated_at)
  values (p_cid, p_jour, a, d, coalesce((e->>'target')::int, 0), coalesce((e->>'pause')::int, 0), now())
  on conflict (compte_id, jour) do update
    set arr = excluded.arr, dep = excluded.dep, target = excluded.target, pause = excluded.pause, updated_at = now();
end $function$;

revoke all on all functions in schema pointeuse from public, anon, authenticated;

-- ─── Fonctions appelées par le site (rôle anon) ───────────────────────────
create function public.pointeuse_creer(p_nom text, p_etat jsonb default '{}'::jsonb)
 returns table(code_synchro text, code_partage text, maj timestamp with time zone)
 language plpgsql security definer set search_path to ''
as $function$
declare s text; sh text; t timestamptz; cid uuid; e jsonb := pointeuse.clean_etat(p_etat);
begin
  if (select count(*) from pointeuse.comptes c where c.created_at > now() - interval '1 hour') >= 60 then
    raise exception 'Trop de comptes créés récemment, réessaie dans une heure.' using errcode = 'P0001';
  end if;
  loop
    s := pointeuse.gen_code();
    sh := pointeuse.gen_code();
    begin
      insert into pointeuse.comptes (sync_hash, share_code, nom, etat)
      values (extensions.digest(s, 'sha256'), sh, left(btrim(coalesce(p_nom, '')), 40), e)
      returning pointeuse.comptes.updated_at, pointeuse.comptes.id into t, cid;
      exit;
    exception when unique_violation then
    end;
  end loop;
  if e ? 'd' then perform pointeuse.set_jour(cid, (e->>'d')::date, e); end if;
  return query select s, sh, t;
end $function$;

create function public.pointeuse_ecrire(p_code text, p_nom text, p_etat jsonb)
 returns timestamp with time zone
 language plpgsql security definer set search_path to ''
as $function$
declare t timestamptz; cid uuid; e jsonb := pointeuse.clean_etat(p_etat);
begin
  update pointeuse.comptes c set
    nom = case when p_nom is null then c.nom else left(btrim(p_nom), 40) end,
    etat = e,
    updated_at = now()
  where c.sync_hash = extensions.digest(pointeuse.norm(p_code), 'sha256')
  returning c.updated_at, c.id into t, cid;
  if t is null then
    raise exception 'Code de synchro inconnu.' using errcode = 'P0002';
  end if;
  if e ? 'd' then perform pointeuse.set_jour(cid, (e->>'d')::date, e); end if;
  return t;
end $function$;

create function public.pointeuse_historique(p_code text, p_de date, p_a date)
 returns jsonb language sql stable security definer set search_path to ''
as $function$
  select pointeuse.jours_json(pointeuse.compte_id(p_code), p_de, p_a)
$function$;

create function public.pointeuse_jours_ecrire(p_code text, p_jours jsonb)
 returns timestamp with time zone
 language plpgsql security definer set search_path to ''
as $function$
declare cid uuid := pointeuse.compte_id(p_code); x jsonb; t timestamptz;
begin
  if cid is null then raise exception 'Code de synchro inconnu.' using errcode = 'P0002'; end if;
  if p_jours is null or jsonb_typeof(p_jours) <> 'array' or jsonb_array_length(p_jours) > 400 then
    raise exception 'Liste de jours invalide.' using errcode = 'P0001';
  end if;
  for x in select v from jsonb_array_elements(p_jours) as a(v) loop
    if jsonb_typeof(x->'jour') = 'string' and (x->>'jour') ~ '^\d{4}-\d{2}-\d{2}$' then
      perform pointeuse.set_jour(cid, (x->>'jour')::date, case when x->>'del' = 'true' then '{}'::jsonb else x end);
    end if;
  end loop;
  update pointeuse.comptes c set updated_at = now() where c.id = cid returning c.updated_at into t;
  return t;
end $function$;

create function public.pointeuse_lire(p_code text)
 returns table(nom text, code_partage text, etat jsonb, maj timestamp with time zone)
 language sql stable security definer set search_path to ''
as $function$
  select c.nom, c.share_code, c.etat, c.updated_at
  from pointeuse.comptes c
  where c.sync_hash = extensions.digest(pointeuse.norm(p_code), 'sha256')
$function$;

create function public.pointeuse_nouveau_partage(p_code text)
 returns text language plpgsql security definer set search_path to ''
as $function$
declare sh text;
begin
  loop
    sh := pointeuse.gen_code();
    begin
      update pointeuse.comptes c set share_code = sh, updated_at = now()
      where c.sync_hash = extensions.digest(pointeuse.norm(p_code), 'sha256');
      if not found then
        raise exception 'Code de synchro inconnu.' using errcode = 'P0002';
      end if;
      return sh;
    exception when unique_violation then
      -- collision : on régénère
    end;
  end loop;
end $function$;

create function public.pointeuse_suivi(p_partage text, p_de date, p_a date)
 returns jsonb language sql stable security definer set search_path to ''
as $function$
  select jsonb_build_object('nom', c.nom, 'etat', c.etat, 'maj', c.updated_at,
                            'jours', pointeuse.jours_json(c.id, p_de, least(p_a, p_de + 62)))
  from pointeuse.comptes c
  where c.share_code = pointeuse.norm(p_partage)
$function$;

create function public.pointeuse_supprimer(p_code text)
 returns boolean language plpgsql security definer set search_path to ''
as $function$
begin
  delete from pointeuse.comptes c where c.sync_hash = extensions.digest(pointeuse.norm(p_code), 'sha256');
  return found;
end $function$;

create function public.pointeuse_voir(p_codes text[])
 returns table(code_partage text, nom text, etat jsonb, maj timestamp with time zone)
 language sql stable security definer set search_path to ''
as $function$
  select c.share_code, c.nom, c.etat, c.updated_at
  from pointeuse.comptes c
  where c.share_code = any (
    select pointeuse.norm(x) from unnest(coalesce(p_codes, '{}'::text[])) with ordinality as u(x, o) where u.o <= 20
  )
$function$;

do $$
declare f text;
begin
  foreach f in array array[
    'pointeuse_creer(text, jsonb)', 'pointeuse_ecrire(text, text, jsonb)',
    'pointeuse_historique(text, date, date)', 'pointeuse_jours_ecrire(text, jsonb)',
    'pointeuse_lire(text)', 'pointeuse_nouveau_partage(text)',
    'pointeuse_suivi(text, date, date)', 'pointeuse_supprimer(text)', 'pointeuse_voir(text[])'
  ] loop
    execute format('revoke all on function public.%s from public', f);
    execute format('grant execute on function public.%s to anon, authenticated, service_role', f);
  end loop;
end $$;
