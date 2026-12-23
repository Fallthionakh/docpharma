-- DOCPHARMA : rendez-vous hors circuit. Le conseiller ajoute lui-même un rendez-vous pour une personne venue au service
-- ou qui a téléphoné, sans demande dans l'application et sans compte.
--
-- origin = 'direct' : patient_id est vide, proche_nom et proche_tel portent le nom et le téléphone de la personne.
-- Seul le conseiller voit ce rendez-vous. Il compte dans le maximum du service. Personne n'est prévenu automatiquement.

alter table public.dp_rdv alter column patient_id drop not null;
alter table public.dp_rdv drop constraint if exists dp_rdv_origin_check;
alter table public.dp_rdv add constraint dp_rdv_origin_check check (origin in ('pharmacie','conseil','direct'));
alter table public.dp_rdv drop constraint if exists dp_rdv_direct_check;
alter table public.dp_rdv add constraint dp_rdv_direct_check
  check ((origin = 'direct') = (patient_id is null) and (origin <> 'direct' or proche_nom <> ''));

-- Mêmes fonctions qu'en 009, 011 et 012, avec le cas « direct »
create or replace function public.dp_rdv_list()
returns table(id uuid, patient_id uuid, patient_name text, origin text, proche_nom text, proche_lien text, proche_tel text,
  org_id uuid, service_id uuid, lieu text, counselor uuid, counselor_name text, motif text, note text, status text,
  day date, heure text, remind int[], seen_rem int, told_rem int, created_at timestamptz, is_counselor boolean, files jsonb, lu boolean)
language sql stable security definer set search_path = public as $$
  select r.id, r.patient_id, case when r.origin = 'direct' then r.proche_nom else p.prenom || ' ' || p.nom end, r.origin,
    case when r.origin = 'direct' then '' else r.proche_nom end, r.proche_lien, r.proche_tel,
    r.org_id, r.service_id, r.lieu, r.counselor, coalesce(pr.full_name, ''), r.motif, r.note, r.status,
    r.day, coalesce(to_char(r.heure, 'HH24:MI'), ''), r.remind, r.seen_rem, r.told_rem, r.created_at, coalesce(public.dp_rdv_is_counselor(r), false),
    public.dp_rdv_files(r),
    case when public.dp_rdv_is_counselor(r) then
      (select coalesce((select d.last_id from dp_thread_reads d join dp_patient_accounts a on a.user_id = d.user_id and a.patient_id = r.patient_id
                         where d.thread_id = t.id), 0) >= max(m.id)
         from dp_threads t join dp_messages m on m.thread_id = t.id and m.at = r.updated_at and m.sender = r.counselor
        where t.conseil_patient = r.patient_id and t.counselor = r.counselor and t.service_id = r.service_id group by t.id) end
  from dp_rdv r left join dp_patients p on p.id = r.patient_id left join dp_profiles pr on pr.id = r.counselor
  where public.dp_is_own_patient(r.patient_id) or public.dp_rdv_is_counselor(r)
     or (r.proche_nom = '' and public.dp_can_read_patient(r.patient_id))
  order by r.day nulls first, r.heure nulls first, r.created_at;
$$;

create or replace function public.dp_rdv_fix(p_id uuid, p_thread uuid, p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare r dp_rdv; t dp_threads; v_day date := nullif(p->>'day','')::date; v_h time := nullif(p->>'heure','')::time; v_old text;
 v_svc uuid := nullif(p->>'service_id','')::uuid; v_nom text; v_note text := btrim(coalesce(p->>'note','')); v_files jsonb;
begin
  if v_day is null then raise exception 'Indiquez la date du rendez-vous'; end if;
  if v_day < current_date then raise exception 'Cette date est déjà passée'; end if;
  if p_id is not null then
    select * into r from dp_rdv where id = p_id for update;
    if r.id is null or not coalesce(public.dp_rdv_is_counselor(r), false) then raise exception 'Rendez-vous introuvable'; end if;
    v_old := r.status;
  elsif p_thread is null and v_svc is not null then
    -- Hors circuit : ajouté par le conseiller, pour une personne sans compte ni dossier
    insert into dp_rdv(origin, proche_nom, org_id, service_id, counselor, created_by)
      select 'direct', left(btrim(coalesce(p->>'proche_nom','')), 120), s.org_id, s.id, auth.uid(), auth.uid()
        from dp_org_services s join dp_counselors c on c.service_id = s.id and c.user_id = auth.uid()
       where s.id = v_svc and btrim(coalesce(p->>'proche_nom','')) <> '' returning * into r;
    if r.id is null then raise exception 'Indiquez le nom de la personne et un de vos services'; end if;
  else
    select * into t from dp_threads where id = p_thread and kind = 'conseil' and counselor = auth.uid();
    if t.id is null or not public.dp_msg_can_post(t.id) then raise exception 'Discussion introuvable ou fermée'; end if;
    insert into dp_rdv(patient_id, origin, org_id, service_id, counselor, created_by)
      select t.conseil_patient, 'conseil', s.org_id, s.id, auth.uid(), auth.uid() from dp_org_services s where s.id = t.service_id returning * into r;
  end if;
  -- Un besoin noté par la pharmacie reste celui de son patient : il ne devient pas un rendez-vous pour un proche
  v_nom := case when r.origin = 'pharmacie' then '' else btrim(coalesce(p->>'proche_nom','')) end;
  if r.origin = 'direct' and v_nom = '' then raise exception 'Indiquez le nom de la personne'; end if;
  v_files := public.dp_rdv_files_set(r.files, p->'files', 'conseil');
  update dp_rdv set proche_nom = v_nom, files = v_files,
    proche_lien = case when v_nom = '' then '' else btrim(coalesce(p->>'proche_lien','')) end,
    proche_tel = case when v_nom = '' then '' else btrim(coalesce(p->>'proche_tel','')) end,
    motif = btrim(coalesce(p->>'motif','')), note = v_note, status = 'fixe', day = v_day, heure = v_h,
    remind = case when r.origin = 'direct' then '{}' else public.dp_rdv_remind(p->'remind') end, seen_rem = null, told_rem = null, updated_at = now()
   where id = r.id;
  if r.patient_id is null then return r.id; end if; -- personne à prévenir dans l'application
  perform public.dp_msg_add(public.dp_conseil_thread(r.patient_id, r.counselor, r.service_id),
    case when v_old = 'fixe' then 'Rendez-vous modifié : ' else 'Rendez-vous fixé : ' end || public.dp_rdv_when(v_day, v_h)
      || case when v_nom = '' then '' else E'\nPour : ' || v_nom end
      || case when v_note = '' then '' else E'\nÀ savoir : ' || v_note end, false,
    public.dp_rdv_files_added(r.files, v_files));
  return r.id;
end $$;

create or replace function public.dp_rdv_move(p_items jsonb, p_motif text default '') returns int
language plpgsql security definer set search_path = public as $$
declare x record; r dp_rdv; n int := 0; v_mot text := left(btrim(coalesce(p_motif,'')), 300);
begin
  if p_items is null or jsonb_typeof(p_items) <> 'array' or jsonb_array_length(p_items) = 0 then raise exception 'Choisissez au moins un rendez-vous'; end if;
  if jsonb_array_length(p_items) > 200 then raise exception '200 rendez-vous au maximum à la fois'; end if;
  for x in select distinct on (i.id) i.id, i.day, nullif(i.heure,'')::time as heure from jsonb_to_recordset(p_items) i(id uuid, day date, heure text) order by i.id loop
    select * into r from dp_rdv where id = x.id for update;
    if r.id is null or not coalesce(public.dp_rdv_is_counselor(r), false) then raise exception 'Rendez-vous introuvable'; end if;
    if r.status <> 'fixe' then raise exception 'Seul un rendez-vous fixé peut être reporté'; end if;
    if x.day is null or x.day < current_date then raise exception 'La nouvelle date est déjà passée'; end if;
    continue when x.day = r.day and x.heure is not distinct from r.heure;
    update dp_rdv set day = x.day, heure = x.heure, seen_rem = null, told_rem = null, updated_at = now() where id = r.id;
    n := n + 1;
    continue when r.patient_id is null;
    perform public.dp_msg_add(public.dp_conseil_thread(r.patient_id, r.counselor, r.service_id),
      'Rendez-vous reporté : ' || public.dp_rdv_when(x.day, x.heure) || E'\nAu lieu du : ' || public.dp_rdv_when(r.day, r.heure)
        || case when r.proche_nom = '' then '' else E'\nPour : ' || r.proche_nom end
        || case when v_mot = '' then '' else E'\nRaison : ' || v_mot end, false, '[]');
  end loop;
  return n;
end $$;

create or replace function public.dp_rdv_cancel(p_ids uuid[], p_motif text default '') returns int
language plpgsql security definer set search_path = public as $$
declare v_id uuid; r dp_rdv; n int := 0; v_mot text := left(btrim(coalesce(p_motif,'')), 300);
begin
  if coalesce(cardinality(p_ids), 0) = 0 then raise exception 'Choisissez au moins un rendez-vous'; end if;
  if cardinality(p_ids) > 200 then raise exception '200 rendez-vous au maximum à la fois'; end if;
  for v_id in select distinct u from unnest(p_ids) u order by u loop
    select * into r from dp_rdv where id = v_id for update;
    if r.id is null or not coalesce(public.dp_rdv_is_counselor(r), false) then raise exception 'Rendez-vous introuvable'; end if;
    if r.status not in ('a_prendre','fixe') then raise exception 'Un de ces rendez-vous est déjà clos'; end if;
    update dp_rdv set status = 'annule', updated_at = now() where id = r.id;
    n := n + 1;
    continue when r.patient_id is null;
    perform public.dp_msg_add(public.dp_conseil_thread(r.patient_id, r.counselor, r.service_id),
      case when r.status = 'fixe' then 'Rendez-vous annulé : ' || public.dp_rdv_when(r.day, r.heure) else 'Demande de rendez-vous annulée' end
        || case when r.proche_nom = '' then '' else E'\nPour : ' || r.proche_nom end
        || case when v_mot = '' then '' else E'\nRaison : ' || v_mot end, false, '[]');
  end loop;
  return n;
end $$;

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
  if p_status = 'annule' and r.patient_id is not null and r.counselor is not null and r.service_id is not null and (v_couns or v_own) then
    perform public.dp_msg_add(public.dp_conseil_thread(r.patient_id, r.counselor, r.service_id),
      case when r.status = 'fixe' then 'Rendez-vous annulé : ' || public.dp_rdv_when(r.day, r.heure) else 'Demande de rendez-vous annulée' end
        || case when r.proche_nom = '' then '' else E'\nPour : ' || r.proche_nom end, v_own, '[]');
  end if;
end $$;
