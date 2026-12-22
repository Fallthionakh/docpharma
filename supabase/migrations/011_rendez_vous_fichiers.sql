-- DOCPHARMA : pièces jointes d'un rendez-vous (vocal, photo, fichier), au moment de le noter, de le demander ou de le fixer.
--
-- Mêmes fichiers, même espace privé et mêmes limites que la messagerie (007). dp_rdv.files garde leur liste :
--   [{path, name, type, size, dur, by}], by = 'pharmacie', 'patient' ou 'conseil' (qui l'a ajouté).
-- Le patient et le conseiller du rendez-vous voient tout. La pharmacie ne voit que ce qu'elle a joint :
--   ce que le patient confie au conseiller reste entre eux, comme leur discussion.
-- Conservation : 3 mois après la date du rendez-vous (ou après sa dernière modification si elle est plus tardive ou
--   s'il n'a pas de date), même si le message qui portait le fichier est effacé avant.

alter table public.dp_rdv add column if not exists files jsonb not null default '[]'::jsonb
  check (jsonb_typeof(files) = 'array' and jsonb_array_length(files) <= 10);
create index if not exists dp_rdv_files_idx on public.dp_rdv using gin (files jsonb_path_ops);

-- ---------- Fonctions internes ----------
-- Pièces jointes que le compte connecté peut voir
create or replace function public.dp_rdv_files(r public.dp_rdv) returns jsonb
language sql stable security definer set search_path = public as $$
  select case when r.files = '[]' then r.files
    when public.dp_is_own_patient(r.patient_id) or coalesce(public.dp_rdv_is_counselor(r), false) then r.files
    when r.proche_nom = '' and public.dp_can_read_patient(r.patient_id) then
      (select coalesce(jsonb_agg(f.v order by f.i), '[]') from jsonb_array_elements(r.files) with ordinality f(v, i) where f.v->>'by' = 'pharmacie')
    else '[]' end;
$$;

-- Les pièces jointes de ce rendez-vous sont encore à garder
create or replace function public.dp_rdv_keep(r public.dp_rdv) returns boolean
language sql stable set search_path = public as $$
  select greatest(r.day, r.updated_at::date) >= (now() - interval '3 months')::date;
$$;

-- Nouvelle liste : p_new = [{path, name, dur}]. Un fichier déjà joint est repris tel quel ; un autre doit avoir été
-- déposé par le compte connecté. Type et taille sont relus dans le stockage.
create or replace function public.dp_rdv_files_set(p_old jsonb, p_new jsonb, p_by text) returns jsonb
language plpgsql stable security definer set search_path = public as $$
declare v jsonb; n int;
begin
  if p_new is null or jsonb_typeof(p_new) <> 'array' then return p_old; end if;
  n := jsonb_array_length(p_new);
  if n > 10 then raise exception 'Dix fichiers au maximum par rendez-vous'; end if;
  select coalesce(jsonb_agg(coalesce(k.v, jsonb_build_object('path', o.name, 'name', left(coalesce(nullif(btrim(f.v->>'name'),''),'Fichier'), 150),
      'type', coalesce(o.metadata->>'mimetype','application/octet-stream'), 'size', coalesce((o.metadata->>'size')::bigint, 0),
      'dur', case when jsonb_typeof(f.v->'dur') = 'number' then round((f.v->>'dur')::numeric) end, 'by', p_by)) order by f.i), '[]') into v
    from jsonb_array_elements(p_new) with ordinality f(v, i)
    left join lateral (select x.v from jsonb_array_elements(p_old) x(v) where x.v->>'path' = f.v->>'path' limit 1) k on true
    left join storage.objects o on o.bucket_id = 'dp-msg-files' and o.name = f.v->>'path' and split_part(o.name, '/', 1) = auth.uid()::text
    where k.v is not null or o.name is not null;
  if jsonb_array_length(v) <> n then raise exception 'Un fichier joint est introuvable'; end if;
  return v;
end $$;

-- Fichiers de p_new absents de p_old
create or replace function public.dp_rdv_files_added(p_old jsonb, p_new jsonb) returns jsonb
language sql immutable set search_path = public as $$
  select coalesce(jsonb_agg(f.v order by f.i), '[]') from jsonb_array_elements(p_new) with ordinality f(v, i)
   where not exists(select 1 from jsonb_array_elements(p_old) x(v) where x.v->>'path' = f.v->>'path');
$$;

-- ---------- Accès aux fichiers ----------
create or replace function public.dp_msg_file_unsent(obj_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select split_part(obj_name, '/', 1) = auth.uid()::text
    and not exists(select 1 from dp_messages m where m.files @> jsonb_build_array(jsonb_build_object('path', obj_name)))
    and not exists(select 1 from dp_rdv r where r.files @> jsonb_build_array(jsonb_build_object('path', obj_name)));
$$;

create or replace function public.dp_msg_file_can_read(obj_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select public.dp_msg_file_unsent(obj_name)
    or exists(select 1 from dp_messages m where m.files @> jsonb_build_array(jsonb_build_object('path', obj_name)) and public.dp_msg_can_read(m.thread_id))
    or exists(select 1 from dp_rdv r where r.files @> jsonb_build_array(jsonb_build_object('path', obj_name))
              and public.dp_rdv_files(r) @> jsonb_build_array(jsonb_build_object('path', obj_name)));
$$;

-- ---------- Conservation ----------
create or replace function public.dp_msg_purge_files() returns setof text
language sql stable security definer set search_path = public as $$
  select o.name from storage.objects o where o.bucket_id = 'dp-msg-files' and o.created_at < now() - interval '1 day'
    and not exists(select 1 from dp_messages m where m.files @> jsonb_build_array(jsonb_build_object('path', o.name))
      and m.at >= now() - interval '3 months')
    and not exists(select 1 from dp_rdv r where r.files @> jsonb_build_array(jsonb_build_object('path', o.name)) and public.dp_rdv_keep(r))
  order by o.created_at limit 500;
$$;

create or replace function public.dp_msg_purge() returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  -- Un message attend que ses fichiers soient partis, sauf ceux qu'un rendez-vous garde encore
  delete from dp_messages m where m.at < now() - interval '3 months'
    and not exists(select 1 from jsonb_array_elements(m.files) f
      join storage.objects o on o.bucket_id = 'dp-msg-files' and o.name = f->>'path'
      where not exists(select 1 from dp_rdv r where r.files @> jsonb_build_array(jsonb_build_object('path', o.name)) and public.dp_rdv_keep(r)));
  get diagnostics n = row_count;
  delete from dp_threads t where t.last_at < now() - interval '3 months'
    and not exists(select 1 from dp_messages m where m.thread_id = t.id);
  update dp_rdv r set files = '[]' where r.files <> '[]' and not public.dp_rdv_keep(r)
    and not exists(select 1 from jsonb_array_elements(r.files) f
      join storage.objects o on o.bucket_id = 'dp-msg-files' and o.name = f->>'path');
  return n;
end $$;

-- ---------- Rendez-vous : mêmes fonctions qu'en 009, avec les pièces jointes ----------
drop function if exists public.dp_rdv_list();
create function public.dp_rdv_list()
returns table(id uuid, patient_id uuid, patient_name text, origin text, proche_nom text, proche_lien text, proche_tel text,
  org_id uuid, service_id uuid, lieu text, counselor uuid, counselor_name text, motif text, note text, status text,
  day date, heure text, remind int[], seen_rem int, told_rem int, created_at timestamptz, is_counselor boolean, files jsonb)
language sql stable security definer set search_path = public as $$
  select r.id, r.patient_id, p.prenom || ' ' || p.nom, r.origin, r.proche_nom, r.proche_lien, r.proche_tel,
    r.org_id, r.service_id, r.lieu, r.counselor, coalesce(pr.full_name, ''), r.motif, r.note, r.status,
    r.day, coalesce(to_char(r.heure, 'HH24:MI'), ''), r.remind, r.seen_rem, r.told_rem, r.created_at, coalesce(public.dp_rdv_is_counselor(r), false),
    public.dp_rdv_files(r)
  from dp_rdv r join dp_patients p on p.id = r.patient_id left join dp_profiles pr on pr.id = r.counselor
  where public.dp_is_own_patient(r.patient_id) or public.dp_rdv_is_counselor(r)
     or (r.proche_nom = '' and public.dp_can_read_patient(r.patient_id))
  order by r.day nulls first, r.heure nulls first, r.created_at;
$$;

-- p.files (facultatif) : liste complète des pièces jointes ; absent = inchangées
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
    remind = public.dp_rdv_remind(p->'remind'), files = public.dp_rdv_files_set(r.files, p->'files', 'pharmacie'),
    -- Nouvelle date : les rappels repartent de zéro
    seen_rem = case when day is distinct from v_day or heure is distinct from v_h then null else seen_rem end,
    told_rem = case when day is distinct from v_day or heure is distinct from v_h then null else told_rem end,
    updated_at = now()
   where id = r.id;
  return r.id;
end $$;

-- Un vocal seul suffit : le texte devient facultatif quand un fichier est joint
drop function if exists public.dp_rdv_ask(uuid, uuid, text, jsonb, uuid);
create function public.dp_rdv_ask(p_counselor uuid, p_service uuid, p_body text, p_rdv jsonb default null, p_need uuid default null,
  p_files jsonb default '[]') returns uuid
language plpgsql security definer set search_path = public as $$
declare v_pt uuid; v uuid; v_txt text := btrim(coalesce(p_body,''), E' \n\r\t'); v_nom text := btrim(coalesce(p_rdv->>'proche_nom',''));
  v_lien text := btrim(coalesce(p_rdv->>'proche_lien','')); v_org uuid; v_files jsonb;
begin
  select patient_id into v_pt from dp_patient_accounts where user_id = auth.uid();
  if v_pt is null then raise exception 'Réservé aux clients patients'; end if;
  if not public.dp_counselor_on(p_counselor, p_service) then raise exception 'Ce conseiller n''est plus joignable'; end if;
  v_files := public.dp_rdv_files_set('[]', p_files, 'patient');
  if v_txt = '' and v_files = '[]' then raise exception 'Écrivez votre message ou joignez un vocal'; end if;
  if length(v_txt) > 1500 then raise exception 'Le message dépasse 1500 caractères'; end if;
  v := public.dp_conseil_thread(v_pt, p_counselor, p_service);
  if p_rdv is not null then
    select org_id into v_org from dp_org_services where id = p_service;
    if p_need is not null and v_nom = '' then
      update dp_rdv set counselor = p_counselor, service_id = p_service, org_id = v_org, lieu = '', updated_at = now(),
        files = files || v_files
       where id = p_need and patient_id = v_pt and status = 'a_prendre' and counselor is null;
      if not found then raise exception 'Ce rendez-vous est déjà pris en charge'; end if;
    else
      if (select count(*) from dp_rdv where patient_id = v_pt and counselor = p_counselor and status = 'a_prendre') >= 5 then
        raise exception 'Vous avez déjà 5 demandes en attente auprès de ce conseiller'; end if;
      insert into dp_rdv(patient_id, origin, proche_nom, proche_lien, proche_tel, org_id, service_id, counselor, motif, files, created_by)
        values (v_pt, 'conseil', v_nom, case when v_nom = '' then '' else v_lien end,
          case when v_nom = '' then '' else btrim(coalesce(p_rdv->>'proche_tel','')) end, v_org, p_service, p_counselor, left(v_txt, 300), v_files, auth.uid());
    end if;
    v_txt := 'Demande de rendez-vous ' || case when v_nom = '' then 'pour moi' else 'pour ' || v_nom || case when v_lien = '' then '' else ' (' || v_lien || ')' end end
      || case when v_txt = '' then '' else E'\n' || v_txt end;
  end if;
  perform public.dp_msg_add(v, v_txt, true, v_files);
  return v;
end $$;

-- Les nouvelles pièces jointes partent aussi dans la discussion
create or replace function public.dp_rdv_fix(p_id uuid, p_thread uuid, p jsonb) returns uuid
language plpgsql security definer set search_path = public as $$
declare r dp_rdv; t dp_threads; v_day date := nullif(p->>'day','')::date; v_h time := nullif(p->>'heure','')::time; v_old text;
  v_nom text; v_note text := btrim(coalesce(p->>'note','')); v_files jsonb;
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
  v_files := public.dp_rdv_files_set(r.files, p->'files', 'conseil');
  update dp_rdv set proche_nom = v_nom, files = v_files,
    proche_lien = case when v_nom = '' then '' else btrim(coalesce(p->>'proche_lien','')) end,
    proche_tel = case when v_nom = '' then '' else btrim(coalesce(p->>'proche_tel','')) end,
    motif = btrim(coalesce(p->>'motif','')), note = v_note, status = 'fixe', day = v_day, heure = v_h,
    remind = public.dp_rdv_remind(p->'remind'), seen_rem = null, told_rem = null, updated_at = now()
   where id = r.id;
  perform public.dp_msg_add(public.dp_conseil_thread(r.patient_id, r.counselor, r.service_id),
    case when v_old = 'fixe' then 'Rendez-vous modifié : ' else 'Rendez-vous fixé : ' end || public.dp_rdv_when(v_day, v_h)
      || case when v_nom = '' then '' else E'\nPour : ' || v_nom end
      || case when v_note = '' then '' else E'\nÀ savoir : ' || v_note end, false,
    public.dp_rdv_files_added(r.files, v_files));
  return r.id;
end $$;

-- ---------- Droits ----------
revoke execute on function public.dp_rdv_files(public.dp_rdv), public.dp_rdv_keep(public.dp_rdv), public.dp_rdv_files_set(jsonb, jsonb, text),
  public.dp_rdv_files_added(jsonb, jsonb) from public, anon, authenticated;
revoke execute on function public.dp_rdv_list(), public.dp_rdv_ask(uuid, uuid, text, jsonb, uuid, jsonb) from public, anon;
grant execute on function public.dp_rdv_list(), public.dp_rdv_ask(uuid, uuid, text, jsonb, uuid, jsonb) to authenticated;
