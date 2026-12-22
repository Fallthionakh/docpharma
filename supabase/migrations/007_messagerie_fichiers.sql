-- DOCPHARMA : pièces jointes de la messagerie (fichiers de tout type, images, messages vocaux).
--
-- Fichiers dans l'espace privé « dp-msg-files », rangés par expéditeur : <compte>/<uuid>.<ext>.
-- Un fichier n'est lisible que par les personnes qui peuvent lire un message auquel il est joint.
-- Un envoi groupé partage un seul fichier entre les discussions (rien n'est copié).
--
-- L'espace de stockage est partagé avec les autres applications du projet : pour ne jamais les bloquer,
-- 10 Mo par fichier, 200 Mo au total pour la messagerie et 40 Mo par client patient.

insert into storage.buckets (id, name, public, file_size_limit) values ('dp-msg-files', 'dp-msg-files', false, 10485760)
  on conflict (id) do update set public = false, file_size_limit = excluded.file_size_limit;

alter table public.dp_messages add column if not exists files jsonb not null default '[]'::jsonb;
alter table public.dp_messages drop constraint if exists dp_messages_body_check;
alter table public.dp_messages add constraint dp_messages_body_check
  check (length(body) <= 2000 and jsonb_typeof(files) = 'array' and (length(btrim(body)) > 0 or jsonb_array_length(files) > 0));
create index if not exists dp_messages_files_idx on public.dp_messages using gin (files jsonb_path_ops);

-- ---------- Accès aux fichiers ----------
create or replace function public.dp_msg_file_can_add(obj_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select auth.uid() is not null and split_part(obj_name, '/', 1) = auth.uid()::text
    and (public.dp_is_staff() or exists(select 1 from dp_patient_accounts where user_id = auth.uid()))
    and (select coalesce(sum((o.metadata->>'size')::bigint), 0) from storage.objects o where o.bucket_id = 'dp-msg-files') < 200 * 1048576
    and (public.dp_is_staff() or (select coalesce(sum((o.metadata->>'size')::bigint), 0) from storage.objects o
           where o.bucket_id = 'dp-msg-files' and o.name like auth.uid()::text || '/%') < 40 * 1048576);
$$;

-- Fichier déposé par moi et pas encore envoyé
create or replace function public.dp_msg_file_unsent(obj_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select split_part(obj_name, '/', 1) = auth.uid()::text
    and not exists(select 1 from dp_messages m where m.files @> jsonb_build_array(jsonb_build_object('path', obj_name)));
$$;

create or replace function public.dp_msg_file_can_read(obj_name text) returns boolean
language sql stable security definer set search_path = public as $$
  select public.dp_msg_file_unsent(obj_name)
    or exists(select 1 from dp_messages m where m.files @> jsonb_build_array(jsonb_build_object('path', obj_name)) and public.dp_msg_can_read(m.thread_id));
$$;

drop policy if exists dp_mf_select on storage.objects;
create policy dp_mf_select on storage.objects for select to authenticated using (bucket_id = 'dp-msg-files' and public.dp_msg_file_can_read(name));
drop policy if exists dp_mf_insert on storage.objects;
create policy dp_mf_insert on storage.objects for insert to authenticated with check (bucket_id = 'dp-msg-files' and public.dp_msg_file_can_add(name));
-- Un fichier envoyé ne se supprime pas, comme un message ; un envoi abandonné, si.
drop policy if exists dp_mf_delete on storage.objects;
create policy dp_mf_delete on storage.objects for delete to authenticated using (bucket_id = 'dp-msg-files' and public.dp_msg_file_unsent(name));

-- ---------- Envoi : mêmes fonctions qu'avant, avec p_files facultatif ----------
drop function if exists public.dp_msg_add(uuid, text, boolean);
drop function if exists public.dp_msg_send(uuid, text);
drop function if exists public.dp_msg_to_pharmacy(text);
drop function if exists public.dp_msg_to_patients(uuid[], text);
drop function if exists public.dp_msg_to_staff(uuid[], text, boolean, text);

-- p_files : [{path, name, dur}]. Type et taille sont relus dans le stockage, pas pris chez l'appelant.
create function public.dp_msg_add(p_thread uuid, p_body text, p_from_patient boolean, p_files jsonb) returns void
language plpgsql security definer set search_path = public as $$
declare v_body text := btrim(coalesce(p_body,''), E' \n\r\t'); v_name text; v_id bigint; v_files jsonb := '[]'; n int := 0;
begin
  if p_files is not null and jsonb_typeof(p_files) = 'array' then n := jsonb_array_length(p_files); end if;
  if n > 10 then raise exception 'Dix fichiers au maximum par message'; end if;
  if n > 0 then
    select coalesce(jsonb_agg(jsonb_build_object('path', o.name, 'name', left(coalesce(nullif(btrim(f.v->>'name'),''),'Fichier'), 150),
        'type', coalesce(o.metadata->>'mimetype','application/octet-stream'), 'size', coalesce((o.metadata->>'size')::bigint, 0),
        'dur', case when jsonb_typeof(f.v->'dur') = 'number' then round((f.v->>'dur')::numeric) end) order by f.i), '[]') into v_files
      from jsonb_array_elements(p_files) with ordinality f(v, i)
      join storage.objects o on o.bucket_id = 'dp-msg-files' and o.name = f.v->>'path' and split_part(o.name, '/', 1) = auth.uid()::text;
    if jsonb_array_length(v_files) <> n then raise exception 'Un fichier joint est introuvable'; end if;
  end if;
  if v_body = '' and n = 0 then raise exception 'Le message est vide'; end if;
  if length(v_body) > 2000 then raise exception 'Le message dépasse 2000 caractères'; end if;
  select coalesce(nullif(full_name,''), 'Compte') into v_name from dp_profiles where id = auth.uid();
  insert into dp_messages(thread_id, sender, sender_name, from_patient, body, files)
    values (p_thread, auth.uid(), coalesce(v_name,'Compte'), p_from_patient, v_body, v_files) returning id into v_id;
  update dp_threads set last_at = now() where id = p_thread;
  insert into dp_thread_reads(thread_id, user_id, last_id) values (p_thread, auth.uid(), v_id)
    on conflict (thread_id, user_id) do update set last_id = excluded.last_id;
end $$;

create function public.dp_msg_send(p_thread uuid, p_body text, p_files jsonb default '[]') returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.dp_msg_can_post(p_thread) then raise exception 'Vous ne pouvez pas écrire dans cette discussion'; end if;
  perform public.dp_msg_add(p_thread, p_body,
    coalesce((select public.dp_is_own_patient(patient_id) from dp_threads where id = p_thread), false), p_files);
end $$;

create function public.dp_msg_to_pharmacy(p_body text, p_files jsonb default '[]') returns uuid
language plpgsql security definer set search_path = public as $$
declare v_pt uuid; v_ph uuid; v uuid;
begin
  select p.id, p.pharmacy_id into v_pt, v_ph from dp_patient_accounts a join dp_patients p on p.id = a.patient_id where a.user_id = auth.uid();
  if v_pt is null then raise exception 'Réservé aux clients patients'; end if;
  if not public.dp_ph_active(v_ph) then raise exception 'La messagerie de votre pharmacie est fermée pour le moment'; end if;
  v := public.dp_msg_patient_thread(v_pt);
  perform public.dp_msg_add(v, p_body, true, p_files);
  return v;
end $$;

create function public.dp_msg_to_patients(p_patients uuid[], p_body text, p_files jsonb default '[]') returns int
language plpgsql security definer set search_path = public as $$
declare v_pt uuid; n int := 0;
begin
  if coalesce(cardinality(p_patients), 0) = 0 then raise exception 'Choisissez au moins un destinataire'; end if;
  if cardinality(p_patients) > 2000 then raise exception 'Trop de destinataires'; end if;
  for v_pt in select distinct u from unnest(p_patients) u loop
    if not exists(select 1 from dp_patients p join dp_patient_accounts a on a.patient_id = p.id
                  where p.id = v_pt and public.dp_is_member(p.pharmacy_id) and public.dp_ph_active(p.pharmacy_id)) then
      raise exception 'Un destinataire n''est pas joignable : dossier d''une autre pharmacie, sans accès patient, ou pharmacie suspendue';
    end if;
    perform public.dp_msg_add(public.dp_msg_patient_thread(v_pt), p_body, false, p_files);
    n := n + 1;
  end loop;
  return n;
end $$;

create function public.dp_msg_to_staff(p_users uuid[], p_body text, p_group boolean default false, p_title text default '', p_files jsonb default '[]') returns uuid
language plpgsql security definer set search_path = public as $$
declare v_users uuid[]; u uuid; v uuid; k text;
begin
  select array_agg(distinct x) into v_users from unnest(p_users) x where x is not null and x <> auth.uid();
  if coalesce(cardinality(v_users), 0) = 0 then raise exception 'Choisissez au moins un destinataire'; end if;
  if cardinality(v_users) > 500 then raise exception 'Trop de destinataires'; end if;
  if exists(select 1 from unnest(v_users) x where not public.dp_can_contact(auth.uid(), x)) then
    raise exception 'Vous ne pouvez pas écrire à l''un de ces destinataires';
  end if;
  if coalesce(p_group, false) and cardinality(v_users) > 1 then
    if not (public.dp_is_super_admin() or exists(select 1 from dp_pharmacy_members x where x.user_id = auth.uid() and public.dp_ph_active(x.pharmacy_id))) then
      raise exception 'Pharmacie suspendue : vous pouvez seulement écrire au super admin';
    end if;
    insert into dp_threads(kind, title, created_by) values ('groupe', left(btrim(coalesce(p_title,'')), 80), auth.uid()) returning id into v;
    insert into dp_thread_members(thread_id, user_id) select v, x from unnest(v_users || auth.uid()) x;
    perform public.dp_msg_add(v, p_body, false, p_files);
    return v;
  end if;
  foreach u in array v_users loop
    k := least(u::text, auth.uid()::text) || ':' || greatest(u::text, auth.uid()::text);
    insert into dp_threads(kind, direct_key, created_by) values ('direct', k, auth.uid()) on conflict (direct_key) do nothing;
    select id into v from dp_threads where direct_key = k;
    insert into dp_thread_members(thread_id, user_id) values (v, u), (v, auth.uid()) on conflict do nothing;
    perform public.dp_msg_add(v, p_body, false, p_files);
  end loop;
  return v;
end $$;

-- Aperçu d'un message sans texte dans la liste des discussions
create or replace function public.dp_msg_preview(p_body text, p_files jsonb) returns text
language sql immutable set search_path = public as $$
  select case when p_body <> '' then left(p_body, 140)
    when jsonb_array_length(p_files) > 1 then jsonb_array_length(p_files) || ' fichiers'
    when p_files->0->>'type' like 'audio/%' then 'Message vocal'
    when p_files->0->>'type' like 'image/%' then 'Photo'
    else left(p_files->0->>'name', 140) end;
$$;

create or replace function public.dp_msg_threads()
returns table(id uuid, kind text, title text, patient_id uuid, pharmacy_id uuid, members jsonb, last_at timestamptz,
  last_body text, last_name text, last_mine boolean, unread int, can_post boolean)
language sql stable security definer set search_path = public as $$
  select t.id, t.kind, t.title, t.patient_id, p.pharmacy_id,
    coalesce((select jsonb_agg(jsonb_build_object('id', m.user_id, 'name', coalesce(nullif(pr.full_name,''),'Compte')) order by pr.full_name)
      from dp_thread_members m left join dp_profiles pr on pr.id = m.user_id where m.thread_id = t.id), '[]'::jsonb),
    t.last_at, public.dp_msg_preview(l.body, l.files), l.sender_name, l.sender is not distinct from auth.uid(),
    (select count(*)::int from dp_messages x where x.thread_id = t.id and x.sender is distinct from auth.uid()
      and x.id > coalesce((select r.last_id from dp_thread_reads r where r.thread_id = t.id and r.user_id = auth.uid()), 0)
      and (t.kind <> 'patient' or x.from_patient <> public.dp_is_own_patient(t.patient_id))),
    public.dp_msg_can_post(t.id)
  from dp_threads t left join dp_patients p on p.id = t.patient_id
  left join lateral (select * from dp_messages x where x.thread_id = t.id order by x.id desc limit 1) l on true
  where t.id in (
      select m.thread_id from dp_thread_members m where m.user_id = auth.uid()
      union all select t2.id from dp_threads t2 join dp_patients p2 on p2.id = t2.patient_id
        join dp_pharmacy_members pm on pm.pharmacy_id = p2.pharmacy_id and pm.user_id = auth.uid()
      union all select t3.id from dp_threads t3 join dp_patient_accounts a on a.patient_id = t3.patient_id and a.user_id = auth.uid())
    and public.dp_msg_can_read(t.id)
  order by t.last_at desc limit 300;
$$;

-- ---------- Droits ----------
revoke execute on function public.dp_msg_add(uuid, text, boolean, jsonb), public.dp_msg_preview(text, jsonb) from public, anon, authenticated;
revoke execute on function public.dp_msg_file_can_add(text), public.dp_msg_file_unsent(text), public.dp_msg_file_can_read(text),
  public.dp_msg_send(uuid, text, jsonb), public.dp_msg_to_pharmacy(text, jsonb), public.dp_msg_to_patients(uuid[], text, jsonb),
  public.dp_msg_to_staff(uuid[], text, boolean, text, jsonb) from public, anon;
grant execute on function public.dp_msg_file_can_add(text), public.dp_msg_file_unsent(text), public.dp_msg_file_can_read(text),
  public.dp_msg_send(uuid, text, jsonb), public.dp_msg_to_pharmacy(text, jsonb), public.dp_msg_to_patients(uuid[], text, jsonb),
  public.dp_msg_to_staff(uuid[], text, boolean, text, jsonb) to authenticated;
