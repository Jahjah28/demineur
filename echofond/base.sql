-- Échofond : relais entre deux téléphones. Tout est isolé dans le schéma « echofond »,
-- non exposé par l'API ; seules les six fonctions publiques echofond_* y donnent accès.
create schema if not exists echofond;
create table echofond.parties (
  code text primary key,
  g jsonb not null,
  maj timestamptz not null default now()
);
alter table echofond.parties enable row level security;
revoke all on schema echofond from public;

-- Ce qu'un joueur a le droit de voir : jamais les créatures adverses avant la fin.
create function echofond.vue(c text, g jsonb, i int) returns jsonb
language sql stable set search_path = '' as $$
  select jsonb_build_object(
    'code', c, 'moi', i, 'phase', g->'phase', 'manche', g->'manche', 'tour', g->'tour',
    'premier', g->'premier', 'dernier', g->'dernier', 'gagnant', g->'gagnant',
    'nom', g->'p'->i->'nom', 'adv', g->'p'->(1-i)->'nom',
    'pret', g->'p'->i->'pieces' <> 'null'::jsonb, 'advPret', g->'p'->(1-i)->'pieces' <> 'null'::jsonb,
    'pieces', g->'p'->i->'pieces',
    'advPieces', case when g->>'phase' = 'fin' then g->'p'->(1-i)->'pieces' else 'null'::jsonb end,
    'log', g->'p'->i->'log', 'advLog', g->'p'->(1-i)->'log',
    'rev', g->'p'->i->'rev', 'advRev', g->'p'->(1-i)->'rev')
$$;

create function echofond.joueur(nom text, jeton text) returns jsonb
language sql immutable set search_path = '' as $$
  select jsonb_build_object('nom', left(coalesce(nullif(trim(nom), ''), 'Joueur'), 14), 'jeton', jeton,
    'pieces', null, 'rep', null, 'log', '[]'::jsonb, 'saute', false, 'rev', false)
$$;

-- Retrouve la place (0 ou 1) d'un joueur d'après son jeton secret.
create function echofond.place(g jsonb, jeton text) returns int
language plpgsql immutable set search_path = '' as $$
begin
  if g->'p'->0->>'jeton' = jeton then return 0; end if;
  if g->'p'->1->>'jeton' = jeton then return 1; end if;
  raise exception 'ACCES';
end $$;

create function public.echofond_creer(p_nom text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c text; j text := gen_random_uuid()::text; v jsonb; k int := 0;
begin
  delete from echofond.parties where maj < now() - interval '14 days';
  if (select count(*) from echofond.parties) > 5000 then raise exception 'PLEIN'; end if;
  v := jsonb_build_object('phase', 'attente', 'manche', 1, 'premier', floor(random()*2)::int, 'tour', 0,
    'dernier', false, 'gagnant', null, 'p', jsonb_build_array(echofond.joueur(p_nom, j), null));
  loop
    select string_agg(substr('ABCDEFGHJKLMNPQRSTUVWXYZ', 1 + floor(random()*24)::int, 1), '') into c from generate_series(1, 5);
    begin
      insert into echofond.parties(code, g) values (c, v); exit;
    exception when unique_violation then k := k + 1; if k > 20 then raise; end if;
    end;
  end loop;
  return jsonb_build_object('jeton', j, 'etat', echofond.vue(c, v, 0));
end $$;

create function public.echofond_rejoindre(p_code text, p_nom text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare c text := upper(trim(p_code)); j text := gen_random_uuid()::text; v jsonb;
begin
  select t.g into v from echofond.parties t where t.code = c for update;
  if v is null then raise exception 'INCONNU'; end if;
  if v->>'phase' <> 'attente' then raise exception 'COMPLET'; end if;
  v := jsonb_set(v, '{p,1}', echofond.joueur(p_nom, j));
  v := v || jsonb_build_object('phase', 'pose', 'tour', v->'premier');
  update echofond.parties t set g = v, maj = now() where t.code = c;
  return jsonb_build_object('jeton', j, 'etat', echofond.vue(c, v, 1));
end $$;

create function public.echofond_etat(p_code text, p_jeton text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v jsonb;
begin
  select t.g into v from echofond.parties t where t.code = p_code;
  if v is null then raise exception 'INCONNU'; end if;
  return echofond.vue(p_code, v, echofond.place(v, p_jeton));
end $$;

-- Dépose ses créatures, avec les réponses à toutes les questions possibles (s : signaux, d : drones).
create function public.echofond_poser(p_code text, p_jeton text, p_pieces jsonb, p_rep jsonb) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v jsonb; i int;
begin
  select t.g into v from echofond.parties t where t.code = p_code for update;
  if v is null then raise exception 'INCONNU'; end if;
  i := echofond.place(v, p_jeton);
  if v->>'phase' = 'pose' and v->'p'->i->'pieces' = 'null'::jsonb then
    if jsonb_typeof(p_pieces) is distinct from 'object' or length(p_pieces::text) > 800 or length(p_rep::text) > 6000
      or jsonb_array_length(p_rep->'s') is distinct from 32 or jsonb_array_length(p_rep->'d') is distinct from 49
      then raise exception 'INVALIDE'; end if;
    v := jsonb_set(jsonb_set(v, array['p', i::text, 'pieces'], p_pieces), array['p', i::text, 'rep'], p_rep);
    if v->'p'->(1-i)->'pieces' <> 'null'::jsonb then v := v || '{"phase":"jeu"}'; end if;
    update echofond.parties t set g = v, maj = now() where t.code = p_code;
  end if;
  return echofond.vue(p_code, v, i);
end $$;

-- Un tour : type 's' (signal), 'd' (drone) ou 'p' (proposition). p_n = nombre de coups déjà joués,
-- pour qu'un envoi répété par un réseau capricieux ne compte qu'une fois.
create function public.echofond_jouer(p_code text, p_jeton text, p_n int, p_type text, p_cible int,
  p_pieces jsonb default null, p_rep jsonb default null) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v jsonb; i int; o int; adv jsonb; coup jsonb; juste boolean := false; bons int; suite int;
begin
  select t.g into v from echofond.parties t where t.code = p_code for update;
  if v is null then raise exception 'INCONNU'; end if;
  i := echofond.place(v, p_jeton); o := 1 - i; adv := v->'p'->o;
  if v->>'phase' <> 'jeu' or (v->>'tour')::int <> i or jsonb_array_length(v->'p'->i->'log') <> p_n
    then return echofond.vue(p_code, v, i); end if;
  if p_type in ('s', 'd') and p_cible >= 0 and p_cible < (case p_type when 's' then 32 else 49 end) then
    coup := jsonb_build_object('t', p_type, 'c', p_cible, 'r', adv->'rep'->p_type->p_cible);
  elsif p_type = 'p' and jsonb_typeof(p_pieces) = 'object' and length(p_pieces::text) <= 800 and length(p_rep::text) <= 6000 then
    juste := p_rep = adv->'rep';
    select count(*) into bons from jsonb_each(adv->'pieces') e where p_pieces->e.key = e.value;
    coup := jsonb_build_object('t', 'p', 'ok', juste, 'r', bons, 'pieces', p_pieces);
  else raise exception 'INVALIDE'; end if;
  v := jsonb_set(v, array['p', i::text, 'log'], (v->'p'->i->'log') || jsonb_build_array(coup));

  if (v->>'dernier')::boolean then            -- dernière chance du second joueur
    v := v || jsonb_build_object('phase', 'fin', 'gagnant', case when juste then 2 else o end);
  elsif juste and (i <> (v->>'premier')::int or (adv->>'saute')::boolean) then
    v := v || jsonb_build_object('phase', 'fin', 'gagnant', i);
  elsif juste then
    v := v || jsonb_build_object('dernier', true, 'tour', o);
  else
    if p_type = 'p' then v := jsonb_set(v, array['p', i::text, 'saute'], 'true'); end if;
    suite := o;
    if (v->'p'->o->>'saute')::boolean then     -- l'autre purge son tour perdu
      v := jsonb_set(v, array['p', o::text, 'saute'], 'false'); suite := i;
      if p_type = 'p' then v := jsonb_set(v, array['p', i::text, 'saute'], 'false'); suite := o; end if;
    end if;
    v := v || jsonb_build_object('tour', suite);
  end if;
  update echofond.parties t set g = v, maj = now() where t.code = p_code;
  return echofond.vue(p_code, v, i);
end $$;

create function public.echofond_revanche(p_code text, p_jeton text) returns jsonb
language plpgsql security definer set search_path = '' as $$
declare v jsonb; i int; k int; pr int;
begin
  select t.g into v from echofond.parties t where t.code = p_code for update;
  if v is null then raise exception 'INCONNU'; end if;
  i := echofond.place(v, p_jeton);
  if v->>'phase' = 'fin' then
    v := jsonb_set(v, array['p', i::text, 'rev'], 'true');
    if (v->'p'->(1-i)->>'rev')::boolean then
      for k in 0..1 loop
        v := jsonb_set(v, array['p', k::text], (v->'p'->k) || '{"pieces":null,"rep":null,"log":[],"saute":false,"rev":false}');
      end loop;
      pr := 1 - (v->>'premier')::int;
      v := v || jsonb_build_object('phase', 'pose', 'manche', (v->>'manche')::int + 1, 'premier', pr, 'tour', pr, 'dernier', false, 'gagnant', null);
    end if;
    update echofond.parties t set g = v, maj = now() where t.code = p_code;
  end if;
  return echofond.vue(p_code, v, i);
end $$;

revoke execute on all functions in schema echofond from public;
do $$ declare f text; begin
  foreach f in array array['creer(text)', 'rejoindre(text,text)', 'etat(text,text)', 'poser(text,text,jsonb,jsonb)',
    'jouer(text,text,int,text,int,jsonb,jsonb)', 'revanche(text,text)'] loop
    execute 'revoke execute on function public.echofond_' || f || ' from public';
    execute 'grant execute on function public.echofond_' || f || ' to anon, authenticated';
  end loop;
end $$;
