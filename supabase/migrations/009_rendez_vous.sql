-- DOCPHARMA : rendez-vous des patients et annuaire des organisations de santé.
--
-- Annuaire : organisation de santé > services > conseillers. Tenu par le super admin. Rien n'y est supprimé
--   (sauf le rattachement d'un conseiller) : on désactive, pour que les anciens rendez-vous restent lisibles.
-- Conseiller : nouveau profil. Il échange avec les patients qui le contactent et leur fixe un rendez-vous,
--   pour eux ou pour un proche. Il ne voit AUCUN dossier : ni téléphone, ni constantes, ni allergies ;
--   seulement le nom du patient, la discussion et les rendez-vous qu'il gère.
-- Rendez-vous : enregistré par la pharmacie (origine « pharmacie ») ou né d'une discussion (« conseil »).
--   La pharmacie du patient voit ses rendez-vous, mais ni la discussion avec le conseiller, ni un rendez-vous
--   demandé pour un proche.
-- Un rendez-vous ne dépend pas de la discussion : il reste après l'effacement des messages à 3 mois.
--
-- dp_rdv n'est pas lisible directement : lecture par dp_rdv_list(), écriture par les autres fonctions.

-- ---------- Tables ----------
create table if not exists public.dp_orgs (
  id uuid primary key default gen_random_uuid(),
  type text not null check (type in ('hopital','clinique','cabinet','laboratoire','autre')),
  name text not null check (length(btrim(name)) between 1 and 120),
  city text not null default '',
  adresse text not null default '',
  tel text not null default '',
  active boolean not null default true,
  created_at timestamptz not null default now()
);

create table if not exists public.dp_org_services (
  id uuid primary key default gen_random_uuid(),
  org_id uuid not null references public.dp_orgs(id) on delete restrict,
  name text not null check (length(btrim(name)) between 1 and 120),
  active boolean not null default true,
  created_at timestamptz not null default now()
);
create unique index if not exists dp_org_services_name_idx on public.dp_org_services(org_id, lower(btrim(name)));

create table if not exists public.dp_counselors (
  user_id uuid not null references auth.users(id) on delete cascade,
  service_id uuid not null references public.dp_org_services(id) on delete restrict,
  fonction text not null default '',
  active boolean not null default true,
  created_at timestamptz not null default now(),
  primary key (user_id, service_id)
);

create table if not exists public.dp_rdv (
  id uuid primary key default gen_random_uuid(),
  patient_id uuid not null references public.dp_patients(id) on delete cascade,
  origin text not null check (origin in ('pharmacie','conseil')),
  -- Rendez-vous pour un proche : vide si c'est pour le patient lui-même
  proche_nom text not null default '' check (length(proche_nom) <= 120),
  proche_lien text not null default '' check (length(proche_lien) <= 60),
  proche_tel text not null default '' check (length(proche_tel) <= 30),
  org_id uuid references public.dp_orgs(id) on delete restrict,
  service_id uuid references public.dp_org_services(id) on delete restrict,
  lieu text not null default '' check (length(lieu) <= 200),
  counselor uuid references auth.users(id) on delete set null,
  motif text not null default '' check (length(motif) <= 300),
  note text not null default '' check (length(note) <= 500),
  status text not null default 'a_prendre' check (status in ('a_prendre','fixe','honore','manque','annule')),
  -- Date et heure du lieu du rendez-vous. Pour « à prendre » : date souhaitée, facultative.
  day date,
  heure time,
  -- Rappels choisis : 30 = un mois avant (même jour du mois précédent), 7 = une semaine, 3 = trois jours
  remind int[] not null default '{30,7,3}' check (remind <@ '{30,7,3}'::int[]),
  seen_rem int, -- dernier rappel que le patient a marqué comme vu
  told_rem int, -- dernier rappel pour lequel la pharmacie a prévenu le patient
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now(),
  check (status <> 'fixe' or day is not null)
);
create index if not exists dp_rdv_patient_idx on public.dp_rdv(patient_id);
create index if not exists dp_rdv_counselor_idx on public.dp_rdv(counselor);

alter table public.dp_orgs enable row level security;
alter table public.dp_org_services enable row level security;
alter table public.dp_counselors enable row level security;
alter table public.dp_rdv enable row level security;

-- Discussion entre un patient et un conseiller, pour un service donné
alter table public.dp_threads
  add column if not exists conseil_patient uuid references public.dp_patients(id) on delete cascade,
  add column if not exists counselor uuid references auth.users(id) on delete cascade,
  add column if not exists service_id uuid references public.dp_org_services(id) on delete restrict;
alter table public.dp_threads drop constraint if exists dp_threads_kind_check;
alter table public.dp_threads add constraint dp_threads_kind_check check (kind in ('patient','direct','groupe','conseil'));
alter table public.dp_threads drop constraint if exists dp_threads_conseil_check;
alter table public.dp_threads add constraint dp_threads_conseil_check
  check ((kind = 'conseil') = (conseil_patient is not null and counselor is not null and service_id is not null));
create unique index if not exists dp_threads_conseil_idx on public.dp_threads(conseil_patient, counselor, service_id);
create index if not exists dp_threads_counselor_idx on public.dp_threads(counselor);

-- ---------- Fonctions d'accès ----------
-- Conseiller rattaché à au moins un service
create or replace function public.dp_is_counselor() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from dp_counselors where user_id = auth.uid());
$$;

-- Compte DOCPHARMA (les comptes sont partagés avec d'autres applications)
create or replace function public.dp_is_user() returns boolean
language sql stable security definer set search_path = public as $$
  select public.dp_is_staff() or public.dp_is_counselor() or exists(select 1 from dp_patient_accounts where user_id = auth.uid());
$$;

-- Le conseiller peut être contacté pour ce service
create or replace function public.dp_counselor_on(p_user uuid, p_service uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from dp_counselors c join dp_org_services s on s.id = c.service_id join dp_orgs o on o.id = s.org_id
                where c.user_id = p_user and c.service_id = p_service and c.active and s.active and o.active);
$$;

create policy og_select on public.dp_orgs for select to authenticated using ((select public.dp_is_user()));
create policy og_insert on public.dp_orgs for insert to authenticated with check (public.dp_is_super_admin());
create policy og_update on public.dp_orgs for update to authenticated using (public.dp_is_super_admin()) with check (public.dp_is_super_admin());
create policy os_select on public.dp_org_services for select to authenticated using ((select public.dp_is_user()));
create policy os_insert on public.dp_org_services for insert to authenticated with check (public.dp_is_super_admin());
create policy os_update on public.dp_org_services for update to authenticated using (public.dp_is_super_admin()) with check (public.dp_is_super_admin());
-- Rattachement d'un conseiller : créé par la fonction serveur, modifié ou retiré par le super admin.
create policy co_select on public.dp_counselors for select to authenticated using (user_id = auth.uid() or public.dp_is_super_admin());
create policy co_update on public.dp_counselors for update to authenticated using (public.dp_is_super_admin()) with check (public.dp_is_super_admin());
create policy co_delete on public.dp_counselors for delete to authenticated using (public.dp_is_super_admin());

-- Annuaire des conseillers : nom et fonction, sans email
create or replace function public.dp_conseillers()
returns table(user_id uuid, service_id uuid, full_name text, fonction text, active boolean)
language sql stable security definer set search_path = public as $$
  select c.user_id, c.service_id, coalesce(nullif(pr.full_name,''),'Conseiller'), c.fonction, c.active
    from dp_counselors c left join dp_profiles pr on pr.id = c.user_id
   where public.dp_is_user() and (public.dp_is_super_admin() or c.user_id = auth.uid() or public.dp_counselor_on(c.user_id, c.service_id))
   order by 3;
$$;

-- ---------- Messagerie : discussions avec un conseiller ----------
create or replace function public.dp_msg_can_read(p_thread uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from dp_threads t left join dp_patients p on p.id = t.patient_id where t.id = p_thread and (
    (t.kind = 'patient' and (public.dp_is_own_patient(t.patient_id) or public.dp_is_member(p.pharmacy_id)))
    or (t.kind = 'conseil' and (public.dp_is_own_patient(t.conseil_patient)
        or (t.counselor = auth.uid() and exists(select 1 from dp_counselors c where c.user_id = t.counselor and c.service_id = t.service_id))))
    or (t.kind in ('direct','groupe') and public.dp_is_staff()
        and exists(select 1 from dp_thread_members m where m.thread_id = t.id and m.user_id = auth.uid()))));
$$;

create or replace function public.dp_msg_can_post(p_thread uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.dp_msg_can_read(p_thread) and exists(select 1 from dp_threads t left join dp_patients p on p.id = t.patient_id
    where t.id = p_thread and case t.kind
      when 'patient' then public.dp_ph_active(p.pharmacy_id)
      when 'conseil' then public.dp_counselor_on(t.counselor, t.service_id)
      when 'direct' then exists(select 1 from dp_thread_members m where m.thread_id = t.id and public.dp_can_contact(auth.uid(), m.user_id))
      else (public.dp_is_super_admin() or exists(select 1 from dp_pharmacy_members x where x.user_id = auth.uid() and public.dp_ph_active(x.pharmacy_id)))
        and exists(select 1 from dp_thread_members m where m.thread_id = t.id and public.dp_can_contact(auth.uid(), m.user_id))
    end);
$$;

create or replace function public.dp_msg_send(p_thread uuid, p_body text, p_files jsonb default '[]') returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.dp_msg_can_post(p_thread) then raise exception 'Vous ne pouvez pas écrire dans cette discussion'; end if;
  perform public.dp_msg_add(p_thread, p_body,
    coalesce((select public.dp_is_own_patient(coalesce(patient_id, conseil_patient)) from dp_threads where id = p_thread), false), p_files);
end $$;

-- Un conseiller peut aussi joindre des fichiers (mêmes limites que l'équipe d'une pharmacie)
create or replace function public.dp_msg_file_can_add(obj_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and split_part(obj_name, '/', 1) = auth.uid()::text
    and public.dp_is_user()
    and (select coalesce(sum((o.metadata->>'size')::bigint), 0) from storage.objects o where o.bucket_id = 'dp-msg-files') < 200 * 1048576
    and (public.dp_is_staff() or public.dp_is_counselor() or (select coalesce(sum((o.metadata->>'size')::bigint), 0) from storage.objects o
           where o.bucket_id = 'dp-msg-files' and o.name like auth.uid()::text || '/%') < 40 * 1048576);
$$;

-- Trois colonnes de plus (counselor, service_id, conseil_patient) ; pour un conseil, title = nom de l'autre personne.
drop function if exists public.dp_msg_threads();
create function public.dp_msg_threads()
returns table(id uuid, kind text, title text, patient_id uuid, pharmacy_id uuid, members jsonb, last_at timestamptz,
  last_body text, last_name text, last_mine boolean, unread int, can_post boolean, counselor uuid, service_id uuid, conseil_patient uuid)
language sql stable security definer set search_path = public as $$
  select t.id, t.kind,
    case when t.kind <> 'conseil' then t.title
         when t.counselor = auth.uid() then (select q.prenom || ' ' || q.nom from dp_patients q where q.id = t.conseil_patient)
         else coalesce((select nullif(pr.full_name,'') from dp_profiles pr where pr.id = t.counselor), 'Conseiller') end,
    t.patient_id, p.pharmacy_id,
    coalesce((select jsonb_agg(jsonb_build_object('id', m.user_id, 'name', coalesce(nullif(pr.full_name,''),'Compte')) order by pr.full_name)
      from dp_thread_members m left join dp_profiles pr on pr.id = m.user_id where m.thread_id = t.id), '[]'::jsonb),
    t.last_at, public.dp_msg_preview(l.body, l.files), l.sender_name, l.sender is not distinct from auth.uid(),
    (select count(*)::int from dp_messages x where x.thread_id = t.id and x.sender is distinct from auth.uid()
      and x.id > coalesce((select r.last_id from dp_thread_reads r where r.thread_id = t.id and r.user_id = auth.uid()), 0)
      and (t.kind <> 'patient' or x.from_patient <> public.dp_is_own_patient(t.patient_id))),
    public.dp_msg_can_post(t.id), t.counselor, t.service_id, t.conseil_patient
  from dp_threads t left join dp_patients p on p.id = t.patient_id
  left join lateral (select * from dp_messages x where x.thread_id = t.id order by x.id desc limit 1) l on true
  where t.id in (
      select m.thread_id from dp_thread_members m where m.user_id = auth.uid()
      union all select t2.id from dp_threads t2 join dp_patients p2 on p2.id = t2.patient_id
        join dp_pharmacy_members pm on pm.pharmacy_id = p2.pharmacy_id and pm.user_id = auth.uid()
      union all select t3.id from dp_threads t3 join dp_patient_accounts a on a.user_id = auth.uid() and a.patient_id in (t3.patient_id, t3.conseil_patient)
      union all select t4.id from dp_threads t4 where t4.counselor = auth.uid())
    and public.dp_msg_can_read(t.id)
  order by t.last_at desc limit 300;
$$;

-- Interne : discussion du patient avec ce conseiller, créée au besoin
create or replace function public.dp_conseil_thread(p_patient uuid, p_counselor uuid, p_service uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  insert into dp_threads(kind, conseil_patient, counselor, service_id, created_by)
    values ('conseil', p_patient, p_counselor, p_service, auth.uid()) on conflict (conseil_patient, counselor, service_id) do nothing;
  select id into v from dp_threads where conseil_patient = p_patient and counselor = p_counselor and service_id = p_service;
  return v;
end $$;

-- ---------- Rendez-vous ----------
-- Le conseiller garde la main sur les rendez-vous de ses services
create or replace function public.dp_rdv_is_counselor(r public.dp_rdv) returns boolean
language sql stable security definer set search_path = public as $$
  select r.counselor = auth.uid() and exists(select 1 from dp_counselors c where c.user_id = r.counselor and c.service_id = r.service_id);
$$;

-- Un rendez-vous demandé pour un proche ne concerne pas la pharmacie du patient
create or replace function public.dp_rdv_list()
returns table(id uuid, patient_id uuid, patient_name text, origin text, proche_nom text, proche_lien text, proche_tel text,
  org_id uuid, service_id uuid, lieu text, counselor uuid, counselor_name text, motif text, note text, status text,
  day date, heure text, remind int[], seen_rem int, told_rem int, created_at timestamptz, is_counselor boolean)
language sql stable security definer set search_path = public as $$
  select r.id, r.patient_id, p.prenom || ' ' || p.nom, r.origin, r.proche_nom, r.proche_lien, r.proche_tel,
    r.org_id, r.service_id, r.lieu, r.counselor, coalesce(pr.full_name, ''), r.motif, r.note, r.status,
    r.day, coalesce(to_char(r.heure, 'HH24:MI'), ''), r.remind, r.seen_rem, r.told_rem, r.created_at, coalesce(public.dp_rdv_is_counselor(r), false)
  from dp_rdv r join dp_patients p on p.id = r.patient_id left join dp_profiles pr on pr.id = r.counselor
  where public.dp_is_own_patient(r.patient_id) or public.dp_rdv_is_counselor(r)
     or (r.proche_nom = '' and public.dp_can_read_patient(r.patient_id))
  order by r.day nulls first, r.heure nulls first, r.created_at;
$$;

-- Interne : rappels demandés, nettoyés
create or replace function public.dp_rdv_remind(v jsonb) returns int[]
language sql immutable set search_path = public as $$
  select coalesce(array_agg(distinct x::int order by x::int desc), '{}') from jsonb_array_elements_text(
    case when jsonb_typeof(v) = 'array' then v else '[]' end) x where x in ('30','7','3');
$$;

-- La pharmacie enregistre ou modifie un rendez-vous de son patient.
-- p : {org_id, service_id, lieu, motif, note, fixe, day, heure, remind}
create or replace function public.dp_rdv_save(p_id uuid, p_patient uuid, p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare r dp_rdv; v_org uuid := nullif(p->>'org_id','')::uuid; v_svc uuid := nullif(p->>'service_id','')::uuid;
  v_day date := nullif(p->>'day','')::date; v_h time := nullif(p->>'heure','')::time;
  v_lieu text := btrim(coalesce(p->>'lieu','')); v_fixe boolean := coalesce((p->>'fixe')::boolean, false);
begin
  if p_id is not null then
    select * into r from dp_rdv where id = p_id for update;
    if r.id is null or r.origin <> 'pharmacie' then raise exception 'Rendez-vous introuvable'; end if;
    if r.counselor is not null then raise exception 'Ce rendez-vous est maintenant géré par le conseiller du service'; end if;
  end if;
  if not public.dp_can_write_patient(coalesce(r.patient_id, p_patient)) then
    raise exception 'Vous ne pouvez pas modifier ce dossier, ou la pharmacie est suspendue'; end if;
  if v_svc is not null then
    select org_id into v_org from dp_org_services where id = v_svc;
    if v_org is null then raise exception 'Service introuvable'; end if;
  end if;
  if v_org is null and v_lieu = '' then raise exception 'Indiquez le lieu du rendez-vous'; end if;
  if v_fixe and v_day is null then raise exception 'Indiquez la date du rendez-vous'; end if;
  if p_id is null then
    insert into dp_rdv(patient_id, origin, created_by) values (p_patient, 'pharmacie', auth.uid()) returning * into r;
  end if;
  update dp_rdv set org_id = v_org, service_id = v_svc, lieu = v_lieu,
    motif = btrim(coalesce(p->>'motif','')), note = btrim(coalesce(p->>'note','')),
    status = case when v_fixe then 'fixe' else 'a_prendre' end, day = v_day, heure = case when v_day is null then null else v_h end,
    remind = public.dp_rdv_remind(p->'remind'),
    -- Nouvelle date : les rappels repartent de zéro
    seen_rem = case when day is distinct from v_day or heure is distinct from v_h then null else seen_rem end,
    told_rem = case when day is distinct from v_day or heure is distinct from v_h then null else told_rem end,
    updated_at = now()
   where id = r.id;
  return r.id;
end $$;

-- Texte court d'un rendez-vous, écrit dans la discussion
create or replace function public.dp_rdv_when(p_day date, p_h time) returns text
language sql immutable set search_path = public as $$
  select (array['dimanche','lundi','mardi','mercredi','jeudi','vendredi','samedi'])[extract(dow from p_day)::int + 1] || ' '
    || extract(day from p_day)::int || ' '
    || (array['janvier','février','mars','avril','mai','juin','juillet','août','septembre','octobre','novembre','décembre'])[extract(month from p_day)::int]
    || ' ' || extract(year from p_day)::int || coalesce(' à ' || to_char(p_h, 'HH24"h"MI'), '');
$$;

-- Le patient écrit à un conseiller. p_rdv null : simple question ; sinon demande de rendez-vous :
-- {proche_nom, proche_lien, proche_tel} (vides = pour lui-même). p_need : besoin déjà noté par sa pharmacie,
-- que ce conseiller prend alors en charge. Renvoie la discussion.
create or replace function public.dp_rdv_ask(p_counselor uuid, p_service uuid, p_body text, p_rdv jsonb default null, p_need uuid default null) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_pt uuid; v uuid; v_txt text := btrim(coalesce(p_body,''), E' \n\r\t'); v_nom text := btrim(coalesce(p_rdv->>'proche_nom',''));
  v_lien text := btrim(coalesce(p_rdv->>'proche_lien','')); v_org uuid;
begin
  select patient_id into v_pt from dp_patient_accounts where user_id = auth.uid();
  if v_pt is null then raise exception 'Réservé aux clients patients'; end if;
  if not public.dp_counselor_on(p_counselor, p_service) then raise exception 'Ce conseiller n''est plus joignable'; end if;
  if v_txt = '' then raise exception 'Écrivez votre message'; end if;
  if length(v_txt) > 1500 then raise exception 'Le message dépasse 1500 caractères'; end if;
  v := public.dp_conseil_thread(v_pt, p_counselor, p_service);
  if p_rdv is not null then
    select org_id into v_org from dp_org_services where id = p_service;
    if p_need is not null and v_nom = '' then
      update dp_rdv set counselor = p_counselor, service_id = p_service, org_id = v_org, lieu = '', updated_at = now()
       where id = p_need and patient_id = v_pt and status = 'a_prendre' and counselor is null;
      if not found then raise exception 'Ce rendez-vous est déjà pris en charge'; end if;
    else
      if (select count(*) from dp_rdv where patient_id = v_pt and counselor = p_counselor and status = 'a_prendre') >= 5 then
        raise exception 'Vous avez déjà 5 demandes en attente auprès de ce conseiller'; end if;
      insert into dp_rdv(patient_id, origin, proche_nom, proche_lien, proche_tel, org_id, service_id, counselor, motif, created_by)
        values (v_pt, 'conseil', v_nom, case when v_nom = '' then '' else v_lien end,
          case when v_nom = '' then '' else btrim(coalesce(p_rdv->>'proche_tel','')) end, v_org, p_service, p_counselor, left(v_txt, 300), auth.uid());
    end if;
    v_txt := 'Demande de rendez-vous ' || case when v_nom = '' then 'pour moi' else 'pour ' || v_nom || case when v_lien = '' then '' else ' (' || v_lien || ')' end end
      || E'\n' || v_txt;
  end if;
  perform public.dp_msg_add(v, v_txt, true, '[]');
  return v;
end $$;

-- Le conseiller fixe ou déplace un rendez-vous : une demande existante (p_id), ou un nouveau depuis une discussion (p_thread).
-- p : {proche_nom, proche_lien, proche_tel, motif, note, day, heure, remind}
create or replace function public.dp_rdv_fix(p_id uuid, p_thread uuid, p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare r dp_rdv; t dp_threads; v_day date := nullif(p->>'day','')::date; v_h time := nullif(p->>'heure','')::time; v_old text;
  v_nom text; v_note text := btrim(coalesce(p->>'note',''));
begin
  if v_day is null then raise exception 'Indiquez la date du rendez-vous'; end if;
  if v_day < current_date then raise exception 'Cette date est déjà passée'; end if;
  if p_id is not null then
    select * into r from dp_rdv where id = p_id for update;
    if r.id is null or not coalesce(public.dp_rdv_is_counselor(r), false) then raise exception 'Rendez-vous introuvable'; end if;
    v_old := r.status;
  else
    select * into t from dp_threads where id = p_thread and kind = 'conseil' and counselor = auth.uid();
    if t.id is null or not public.dp_msg_can_post(t.id) then raise exception 'Discussion introuvable ou fermée'; end if;
    insert into dp_rdv(patient_id, origin, org_id, service_id, counselor, created_by)
      select t.conseil_patient, 'conseil', s.org_id, s.id, auth.uid(), auth.uid() from dp_org_services s where s.id = t.service_id returning * into r;
  end if;
  -- Un besoin noté par la pharmacie reste celui de son patient : il ne devient pas un rendez-vous pour un proche
  v_nom := case when r.origin = 'pharmacie' then '' else btrim(coalesce(p->>'proche_nom','')) end;
  update dp_rdv set proche_nom = v_nom,
    proche_lien = case when v_nom = '' then '' else btrim(coalesce(p->>'proche_lien','')) end,
    proche_tel = case when v_nom = '' then '' else btrim(coalesce(p->>'proche_tel','')) end,
    motif = btrim(coalesce(p->>'motif','')), note = v_note, status = 'fixe', day = v_day, heure = v_h,
    remind = public.dp_rdv_remind(p->'remind'), seen_rem = null, told_rem = null, updated_at = now()
   where id = r.id;
  perform public.dp_msg_add(public.dp_conseil_thread(r.patient_id, r.counselor, r.service_id),
    case when v_old = 'fixe' then 'Rendez-vous modifié : ' else 'Rendez-vous fixé : ' end || public.dp_rdv_when(v_day, v_h)
      || case when v_nom = '' then '' else E'\nPour : ' || v_nom end
      || case when v_note = '' then '' else E'\nÀ savoir : ' || v_note end, false, '[]');
  return r.id;
end $$;

-- Clore : honoré, manqué (pharmacie ou conseiller) ou annulé (aussi par le patient, si un conseiller s'en occupe)
create or replace function public.dp_rdv_close(p_id uuid, p_status text) returns void
language plpgsql security definer set search_path = public as $$
declare r dp_rdv; v_couns boolean; v_own boolean;
begin
  if p_status is null or p_status not in ('honore','manque','annule') then raise exception 'Statut inconnu'; end if;
  select * into r from dp_rdv where id = p_id for update;
  if r.id is null then raise exception 'Rendez-vous introuvable'; end if;
  v_couns := coalesce(public.dp_rdv_is_counselor(r), false);
  v_own := public.dp_is_own_patient(r.patient_id);
  -- Un rendez-vous pris en charge par un conseiller n'est annulé que par lui ou par le patient, qui se préviennent dans la discussion
  if not (v_couns or (r.proche_nom = '' and public.dp_can_write_patient(r.patient_id) and (r.counselor is null or p_status <> 'annule'))
          or (v_own and p_status = 'annule' and r.counselor is not null)) then
    raise exception 'Vous ne pouvez pas modifier ce rendez-vous'; end if;
  if r.status not in ('a_prendre','fixe') then raise exception 'Ce rendez-vous est déjà clos'; end if;
  if p_status <> 'annule' and r.status <> 'fixe' then raise exception 'Ce rendez-vous n''a pas encore de date fixée'; end if;
  update dp_rdv set status = p_status, updated_at = now() where id = r.id;
  -- L'autre partie est prévenue dans la discussion
  if p_status = 'annule' and r.counselor is not null and r.service_id is not null and (v_couns or v_own) then
    perform public.dp_msg_add(public.dp_conseil_thread(r.patient_id, r.counselor, r.service_id),
      case when r.status = 'fixe' then 'Rendez-vous annulé : ' || public.dp_rdv_when(r.day, r.heure) else 'Demande de rendez-vous annulée' end
        || case when r.proche_nom = '' then '' else E'\nPour : ' || r.proche_nom end, v_own, '[]');
  end if;
end $$;

-- Rappel vu par le patient, ou patient prévenu par sa pharmacie
create or replace function public.dp_rdv_ack(p_id uuid, p_rem int) returns void
language plpgsql security definer set search_path = public as $$
declare r dp_rdv;
begin
  if p_rem is null or p_rem not in (30, 7, 3) then raise exception 'Rappel inconnu'; end if;
  select * into r from dp_rdv where id = p_id;
  if r.id is null then raise exception 'Rendez-vous introuvable'; end if;
  if public.dp_is_own_patient(r.patient_id) then update dp_rdv set seen_rem = p_rem where id = r.id;
  elsif r.proche_nom = '' and public.dp_can_write_patient(r.patient_id) then update dp_rdv set told_rem = p_rem where id = r.id;
  else raise exception 'Rendez-vous introuvable'; end if;
end $$;

-- ---------- Droits ----------
revoke all on public.dp_orgs, public.dp_org_services, public.dp_counselors, public.dp_rdv from anon, authenticated;
grant select, insert, update on public.dp_orgs, public.dp_org_services to authenticated;
grant select, update, delete on public.dp_counselors to authenticated;
revoke execute on function public.dp_counselor_on(uuid, uuid), public.dp_conseil_thread(uuid, uuid, uuid),
  public.dp_rdv_is_counselor(public.dp_rdv), public.dp_rdv_remind(jsonb), public.dp_rdv_when(date, time) from public, anon, authenticated;
revoke execute on function public.dp_is_counselor(), public.dp_is_user(), public.dp_conseillers(), public.dp_msg_threads(), public.dp_rdv_list(),
  public.dp_rdv_save(uuid, uuid, jsonb), public.dp_rdv_ask(uuid, uuid, text, jsonb, uuid), public.dp_rdv_fix(uuid, uuid, jsonb),
  public.dp_rdv_close(uuid, text), public.dp_rdv_ack(uuid, int) from public, anon;
grant execute on function public.dp_is_counselor(), public.dp_is_user(), public.dp_conseillers(), public.dp_msg_threads(), public.dp_rdv_list(),
  public.dp_rdv_save(uuid, uuid, jsonb), public.dp_rdv_ask(uuid, uuid, text, jsonb, uuid), public.dp_rdv_fix(uuid, uuid, jsonb),
  public.dp_rdv_close(uuid, text), public.dp_rdv_ack(uuid, int) to authenticated;
