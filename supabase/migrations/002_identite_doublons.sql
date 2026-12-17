-- DOCPHARMA : pièces d'identité, adresse, identifiant unique protégé, recherche de doublons
alter table public.dp_patients
  add column if not exists cin text default '',
  add column if not exists passeport text default '',
  add column if not exists adresse text default '';

-- Au moins un moyen d'identification : téléphone, CIN ou passeport
alter table public.dp_patients drop constraint if exists dp_patients_ident_chk;
alter table public.dp_patients add constraint dp_patients_ident_chk
  check (coalesce(btrim(tel),'') <> '' or coalesce(btrim(cin),'') <> '' or coalesce(btrim(passeport),'') <> '');

-- Normalisation (minuscules, sans accents, sans espaces ni ponctuation)
create or replace function public.dp_norm(t text) returns text
language sql immutable set search_path = public as $$
  select regexp_replace(translate(lower(coalesce(t,'')),
    'àâäáãåçéèêëíìîïñóòôöõúùûüýÿœæ', 'aaaaaaceeeeiiiinooooouuuuyyoa'), '[^a-z0-9]', '', 'g')
$$;
create or replace function public.dp_norm_tel(t text) returns text
language sql immutable set search_path = public as $$
  select right(regexp_replace(coalesce(t,''), '\D', '', 'g'), 9)
$$;

create index if not exists dp_patients_cin_idx on public.dp_patients (public.dp_norm(cin)) where coalesce(cin,'') <> '';
create index if not exists dp_patients_pass_idx on public.dp_patients (public.dp_norm(passeport)) where coalesce(passeport,'') <> '';
create index if not exists dp_patients_tel_idx on public.dp_patients (public.dp_norm_tel(tel));
create index if not exists dp_patients_nom_idx on public.dp_patients (public.dp_norm(nom));

-- L'identifiant unique (num) est attribué à la création et ne peut plus changer
create or replace function public.dp_patient_defaults() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    new.num := 'DP-' || to_char(now(), 'YYYY') || '-' || lpad(nextval('dp_patient_num_seq')::text, 6, '0');
  else
    new.num := old.num;
  end if;
  new.updated_at := now();
  return new;
end $$;

-- Recherche de patients semblables dans TOUTES les pharmacies.
-- Ne renvoie que le minimum pour reconnaître un doublon ; téléphone et pièces masqués
-- quand l'appelant n'a pas accès à la fiche.
create or replace function public.dp_find_similar(
  p_nom text, p_prenom text, p_tel text, p_cin text, p_passeport text, p_adresse text, p_exclude uuid default null)
returns table (id uuid, num text, nom text, prenom text, sexe text, age int, pharmacy text,
               tel text, can_read boolean, score int, raisons text[])
language plpgsql stable security definer set search_path = public as $$
#variable_conflict use_column
declare n text := dp_norm(p_nom); pr text := dp_norm(p_prenom); t text := dp_norm_tel(p_tel);
        c text := dp_norm(p_cin); pa text := dp_norm(p_passeport); ad text := dp_norm(p_adresse);
begin
  if auth.uid() is null or not (dp_is_super_admin() or exists(select 1 from dp_pharmacy_members m where m.user_id = auth.uid())) then
    return;
  end if;
  return query
  with cand as (
    select p.*,
      (case when c <> '' and dp_norm(p.cin) = c then 100 else 0 end) s_cin,
      (case when pa <> '' and dp_norm(p.passeport) = pa then 100 else 0 end) s_pa,
      (case when length(t) >= 7 and dp_norm_tel(p.tel) = t then 60 else 0 end) s_tel,
      (case when n <> '' and dp_norm(p.nom) = n then 30
            when length(n) >= 4 and left(dp_norm(p.nom),4) = left(n,4) then 15 else 0 end) s_nom,
      (case when pr <> '' and dp_norm(p.prenom) = pr then 30
            when length(pr) >= 4 and left(dp_norm(p.prenom),4) = left(pr,4) then 15 else 0 end) s_pre,
      (case when length(ad) >= 4 and dp_norm(p.adresse) = ad then 15 else 0 end) s_ad
    from dp_patients p
    where (p_exclude is null or p.id <> p_exclude)
      and ((c <> '' and dp_norm(p.cin) = c) or (pa <> '' and dp_norm(p.passeport) = pa)
        or (length(t) >= 7 and dp_norm_tel(p.tel) = t)
        or (n <> '' and (dp_norm(p.nom) = n or (length(n) >= 4 and left(dp_norm(p.nom),4) = left(n,4)))))
  )
  select x.id, x.num, x.nom, x.prenom, x.sexe,
         coalesce(x.age, extract(year from age(x.dob))::int),
         ph.name,
         case when dp_can_read_patient(x.id) then x.tel
              when coalesce(x.tel,'') = '' then '' else '••• ' || right(regexp_replace(x.tel,'\D','','g'), 2) end,
         dp_can_read_patient(x.id),
         least(100, x.s_cin + x.s_pa + x.s_tel + x.s_nom + x.s_pre + x.s_ad)::int,
         array_remove(array[
           case when x.s_cin > 0 then 'CIN' end, case when x.s_pa > 0 then 'passeport' end,
           case when x.s_tel > 0 then 'téléphone' end,
           case when x.s_nom = 30 then 'nom' when x.s_nom > 0 then 'nom proche' end,
           case when x.s_pre = 30 then 'prénom' when x.s_pre > 0 then 'prénom proche' end,
           case when x.s_ad > 0 then 'adresse' end], null)
  from cand x join dp_pharmacies ph on ph.id = x.pharmacy_id
  where x.s_cin + x.s_pa + x.s_tel + x.s_nom + x.s_pre + x.s_ad >= 45
  order by 10 desc, x.created_at desc
  limit 8;
end $$;
revoke all on function public.dp_find_similar(text,text,text,text,text,text,uuid) from public, anon;
grant execute on function public.dp_find_similar(text,text,text,text,text,text,uuid) to authenticated;
