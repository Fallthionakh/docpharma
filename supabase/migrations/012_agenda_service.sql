-- DOCPHARMA : agenda du service. Maximum de rendez-vous par jour, report et annulation d'un ou plusieurs rendez-vous.
--
-- Le maximum est propre au service, par jour de la semaine : il avertit le conseiller, il ne bloque pas
--   (le spécialiste peut accepter une urgence). Le décompte couvre tous les conseillers du service.
-- Report et annulation en masse : tout ou rien, et chaque patient reçoit un message dans sa discussion.

-- Lundi à dimanche ; null = pas de maximum, 0 = pas de consultation ce jour-là
alter table public.dp_org_services add column if not exists quota int[]
  check (quota is null or (cardinality(quota) = 7 and 0 <= all(array_remove(quota, null)) and 999 >= all(array_remove(quota, null))));
create index if not exists dp_rdv_service_day_idx on public.dp_rdv(service_id, day);

create or replace function public.dp_service_quota(p_service uuid, p_quota int[]) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not (public.dp_is_super_admin() or exists(select 1 from dp_counselors where user_id = auth.uid() and service_id = p_service)) then
    raise exception 'Vous ne gérez pas ce service'; end if;
  update dp_org_services set quota = case when cardinality(array_remove(p_quota, null)) = 0 then null else p_quota end where id = p_service;
end $$;

-- Rendez-vous fixés par jour dans mes services, collègues compris : un nombre, jamais les noms
create or replace function public.dp_rdv_counts()
returns table(service_id uuid, day date, n int)
language sql stable security definer set search_path = public as $$
  select r.service_id, r.day, count(*)::int from dp_rdv r
   where r.counselor is not null and r.day >= current_date - 62 and r.status in ('fixe','honore','manque')
     and exists(select 1 from dp_counselors c where c.user_id = auth.uid() and c.service_id = r.service_id)
   group by 1, 2;
$$;

-- Une colonne de plus, « lu » : le patient a ouvert le message annonçant la dernière modification (null si sans objet).
-- Ce message est écrit dans la même transaction que le rendez-vous : même horodatage.
drop function if exists public.dp_rdv_list();
create function public.dp_rdv_list()
returns table(id uuid, patient_id uuid, patient_name text, origin text, proche_nom text, proche_lien text, proche_tel text,
  org_id uuid, service_id uuid, lieu text, counselor uuid, counselor_name text, motif text, note text, status text,
  day date, heure text, remind int[], seen_rem int, told_rem int, created_at timestamptz, is_counselor boolean, files jsonb, lu boolean)
language sql stable security definer set search_path = public as $$
  select r.id, r.patient_id, p.prenom || ' ' || p.nom, r.origin, r.proche_nom, r.proche_lien, r.proche_tel,
    r.org_id, r.service_id, r.lieu, r.counselor, coalesce(pr.full_name, ''), r.motif, r.note, r.status,
    r.day, coalesce(to_char(r.heure, 'HH24:MI'), ''), r.remind, r.seen_rem, r.told_rem, r.created_at, coalesce(public.dp_rdv_is_counselor(r), false),
    public.dp_rdv_files(r),
    case when public.dp_rdv_is_counselor(r) then
      (select coalesce((select d.last_id from dp_thread_reads d join dp_patient_accounts a on a.user_id = d.user_id and a.patient_id = r.patient_id
                         where d.thread_id = t.id), 0) >= max(m.id)
         from dp_threads t join dp_messages m on m.thread_id = t.id and m.at = r.updated_at and m.sender = r.counselor
        where t.conseil_patient = r.patient_id and t.counselor = r.counselor and t.service_id = r.service_id group by t.id) end
  from dp_rdv r join dp_patients p on p.id = r.patient_id left join dp_profiles pr on pr.id = r.counselor
  where public.dp_is_own_patient(r.patient_id) or public.dp_rdv_is_counselor(r)
     or (r.proche_nom = '' and public.dp_can_read_patient(r.patient_id))
  order by r.day nulls first, r.heure nulls first, r.created_at;
$$;

-- Reporter : p_items = [{id, day, heure}] ; motif, consignes, rappels et pièces jointes sont gardés.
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
    perform public.dp_msg_add(public.dp_conseil_thread(r.patient_id, r.counselor, r.service_id),
      'Rendez-vous reporté : ' || public.dp_rdv_when(x.day, x.heure) || E'\nAu lieu du : ' || public.dp_rdv_when(r.day, r.heure)
        || case when r.proche_nom = '' then '' else E'\nPour : ' || r.proche_nom end
        || case when v_mot = '' then '' else E'\nRaison : ' || v_mot end, false, '[]');
    n := n + 1;
  end loop;
  return n;
end $$;

-- Annuler un ou plusieurs rendez-vous (ou demandes), avec une raison facultative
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
    perform public.dp_msg_add(public.dp_conseil_thread(r.patient_id, r.counselor, r.service_id),
      case when r.status = 'fixe' then 'Rendez-vous annulé : ' || public.dp_rdv_when(r.day, r.heure) else 'Demande de rendez-vous annulée' end
        || case when r.proche_nom = '' then '' else E'\nPour : ' || r.proche_nom end
        || case when v_mot = '' then '' else E'\nRaison : ' || v_mot end, false, '[]');
    n := n + 1;
  end loop;
  return n;
end $$;

-- ---------- Droits ----------
revoke execute on function public.dp_service_quota(uuid, int[]), public.dp_rdv_counts(), public.dp_rdv_list(),
  public.dp_rdv_move(jsonb, text), public.dp_rdv_cancel(uuid[], text) from public, anon;
grant execute on function public.dp_service_quota(uuid, int[]), public.dp_rdv_counts(), public.dp_rdv_list(),
  public.dp_rdv_move(jsonb, text), public.dp_rdv_cancel(uuid[], text) to authenticated;
