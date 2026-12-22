-- DOCPHARMA : messagerie interne et contact WhatsApp de la pharmacie.
--
-- Trois types de discussion :
--   patient : le client patient et l'équipe de SA pharmacie (une seule discussion par dossier) ;
--   direct  : deux professionnels ;
--   groupe  : plusieurs professionnels.
-- Un envoi à plusieurs patients écrit dans la discussion de chacun : aucun patient ne voit les autres.
--
-- Qui peut écrire à qui (professionnels) : ses collègues de la même pharmacie, les super admins,
-- et entre titulaires de pharmacies différentes. Le super admin peut écrire à tous les professionnels,
-- mais ne lit pas les échanges entre une pharmacie et ses patients.
-- Pharmacie suspendue : échanges relisibles mais fermés ; son équipe peut seulement écrire au super admin.
--
-- Toute écriture passe par les fonctions dp_msg_* ; les tables sont en lecture seule pour l'application.
-- Un message envoyé ne peut être ni modifié ni supprimé (traçabilité).

alter table public.dp_pharmacies add column if not exists whatsapp text default '';

-- ---------- Tables ----------
create table if not exists public.dp_threads (
  id uuid primary key default gen_random_uuid(),
  kind text not null check (kind in ('patient','direct','groupe')),
  title text not null default '',
  patient_id uuid unique references public.dp_patients(id) on delete cascade,
  direct_key text unique,
  created_by uuid references auth.users(id) on delete set null,
  created_at timestamptz not null default now(),
  last_at timestamptz not null default now(),
  check ((kind = 'patient') = (patient_id is not null)),
  check ((kind = 'direct') = (direct_key is not null))
);

-- Participants des discussions entre professionnels (pour un patient, l'accès suit la pharmacie du dossier)
create table if not exists public.dp_thread_members (
  thread_id uuid not null references public.dp_threads(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  primary key (thread_id, user_id)
);
create index if not exists dp_thread_members_user_idx on public.dp_thread_members(user_id);

create table if not exists public.dp_messages (
  id bigint generated always as identity primary key,
  thread_id uuid not null references public.dp_threads(id) on delete cascade,
  sender uuid references auth.users(id) on delete set null,
  sender_name text not null default '',
  from_patient boolean not null default false,
  body text not null check (length(btrim(body)) between 1 and 2000),
  at timestamptz not null default now()
);
create index if not exists dp_messages_thread_idx on public.dp_messages(thread_id, id desc);

create table if not exists public.dp_thread_reads (
  thread_id uuid not null references public.dp_threads(id) on delete cascade,
  user_id uuid not null references auth.users(id) on delete cascade,
  last_id bigint not null default 0,
  primary key (thread_id, user_id)
);

alter table public.dp_threads enable row level security;
alter table public.dp_thread_members enable row level security;
alter table public.dp_messages enable row level security;
alter table public.dp_thread_reads enable row level security;

-- ---------- Règles d'accès ----------
-- Fonction interne : a et b sont deux professionnels autorisés à s'écrire.
create or replace function public.dp_can_contact(a uuid, b uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select a is not null and b is not null and a <> b and (
    (exists(select 1 from dp_super_admins where user_id = a)
      and (exists(select 1 from dp_super_admins where user_id = b) or exists(select 1 from dp_pharmacy_members where user_id = b)))
    or (exists(select 1 from dp_super_admins where user_id = b) and exists(select 1 from dp_pharmacy_members where user_id = a))
    or exists(select 1 from dp_pharmacy_members x join dp_pharmacy_members y on y.user_id = b
              join dp_pharmacies px on px.id = x.pharmacy_id join dp_pharmacies py on py.id = y.pharmacy_id
              where x.user_id = a and px.active and py.active
                and (x.pharmacy_id = y.pharmacy_id or (x.role = 'pharmacien' and y.role = 'pharmacien'))));
$$;

create or replace function public.dp_msg_can_read(p_thread uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from dp_threads t left join dp_patients p on p.id = t.patient_id where t.id = p_thread and (
    (t.kind = 'patient' and (public.dp_is_own_patient(t.patient_id) or public.dp_is_member(p.pharmacy_id)))
    or (t.kind <> 'patient' and public.dp_is_staff()
        and exists(select 1 from dp_thread_members m where m.thread_id = t.id and m.user_id = auth.uid()))));
$$;

create or replace function public.dp_msg_can_post(p_thread uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.dp_msg_can_read(p_thread) and exists(select 1 from dp_threads t left join dp_patients p on p.id = t.patient_id
    where t.id = p_thread and case t.kind
      when 'patient' then public.dp_ph_active(p.pharmacy_id)
      when 'direct' then exists(select 1 from dp_thread_members m where m.thread_id = t.id and public.dp_can_contact(auth.uid(), m.user_id))
      else (public.dp_is_super_admin() or exists(select 1 from dp_pharmacy_members x where x.user_id = auth.uid() and public.dp_ph_active(x.pharmacy_id)))
        and exists(select 1 from dp_thread_members m where m.thread_id = t.id and public.dp_can_contact(auth.uid(), m.user_id))
    end);
$$;

create policy th_select on public.dp_threads for select to authenticated using (public.dp_msg_can_read(id));
create policy tm_select on public.dp_thread_members for select to authenticated using (public.dp_msg_can_read(thread_id));
create policy ms_select on public.dp_messages for select to authenticated using (public.dp_msg_can_read(thread_id));
create policy tr_select on public.dp_thread_reads for select to authenticated using (user_id = auth.uid());

-- Un compte retiré d'une pharmacie quitte les groupes dont il ne peut plus joindre le créateur
-- (ou, s'il en est le créateur, dont il ne peut plus joindre personne).
create or replace function public.dp_msg_leave_groups() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  delete from dp_thread_members m using dp_threads t
   where m.user_id = old.user_id and t.id = m.thread_id and t.kind = 'groupe'
     and case when t.created_by = old.user_id or t.created_by is null
       then not exists(select 1 from dp_thread_members o where o.thread_id = t.id and public.dp_can_contact(old.user_id, o.user_id))
       else not public.dp_can_contact(old.user_id, t.created_by) end;
  return null;
end $$;
drop trigger if exists dp_members_leave_groups on public.dp_pharmacy_members;
create trigger dp_members_leave_groups after delete on public.dp_pharmacy_members
  for each row execute function public.dp_msg_leave_groups();

-- ---------- Fonctions internes ----------
create or replace function public.dp_msg_add(p_thread uuid, p_body text, p_from_patient boolean) returns void
language plpgsql security definer set search_path = public as $$
declare v_body text := btrim(coalesce(p_body,''), E' \n\r\t'); v_name text; v_id bigint;
begin
  if v_body = '' then raise exception 'Le message est vide'; end if;
  if length(v_body) > 2000 then raise exception 'Le message dépasse 2000 caractères'; end if;
  select coalesce(nullif(full_name,''), 'Compte') into v_name from dp_profiles where id = auth.uid();
  insert into dp_messages(thread_id, sender, sender_name, from_patient, body)
    values (p_thread, auth.uid(), coalesce(v_name,'Compte'), p_from_patient, v_body) returning id into v_id;
  update dp_threads set last_at = now() where id = p_thread;
  insert into dp_thread_reads(thread_id, user_id, last_id) values (p_thread, auth.uid(), v_id)
    on conflict (thread_id, user_id) do update set last_id = excluded.last_id;
end $$;

create or replace function public.dp_msg_patient_thread(p_patient uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  insert into dp_threads(kind, patient_id, created_by) values ('patient', p_patient, auth.uid()) on conflict (patient_id) do nothing;
  select id into v from dp_threads where patient_id = p_patient;
  return v;
end $$;

-- ---------- Fonctions appelées par l'application ----------
-- Professionnels que je peux joindre
create or replace function public.dp_msg_contacts()
returns table(user_id uuid, full_name text, role text, pharmacy_id uuid, pharmacy_name text)
language sql stable security definer set search_path = public as $$
  select s.user_id, coalesce(nullif(pr.full_name,''),'Administrateur'), 'super_admin', null::uuid, ''
    from dp_super_admins s left join dp_profiles pr on pr.id = s.user_id
   where public.dp_can_contact(auth.uid(), s.user_id)
  union all
  select m.user_id, coalesce(nullif(pr.full_name,''),'Compte'), m.role, m.pharmacy_id, f.name
    from dp_pharmacy_members m join dp_pharmacies f on f.id = m.pharmacy_id left join dp_profiles pr on pr.id = m.user_id
   where public.dp_can_contact(auth.uid(), m.user_id)
     and not exists(select 1 from dp_super_admins s where s.user_id = m.user_id)
     and (public.dp_is_super_admin() or public.dp_is_member(m.pharmacy_id) or m.role = 'pharmacien')
   order by 5, 2;
$$;

-- Mes discussions, avec le dernier message et le nombre de non lus.
-- Côté pharmacie, seuls les messages du patient comptent comme non lus (pas les réponses d'un collègue).
create or replace function public.dp_msg_threads()
returns table(id uuid, kind text, title text, patient_id uuid, pharmacy_id uuid, members jsonb, last_at timestamptz,
  last_body text, last_name text, last_mine boolean, unread int, can_post boolean)
language sql stable security definer set search_path = public as $$
  select t.id, t.kind, t.title, t.patient_id, p.pharmacy_id,
    coalesce((select jsonb_agg(jsonb_build_object('id', m.user_id, 'name', coalesce(nullif(pr.full_name,''),'Compte')) order by pr.full_name)
      from dp_thread_members m left join dp_profiles pr on pr.id = m.user_id where m.thread_id = t.id), '[]'::jsonb),
    t.last_at, left(l.body, 140), l.sender_name, l.sender is not distinct from auth.uid(),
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

-- Répondre dans une discussion existante
create or replace function public.dp_msg_send(p_thread uuid, p_body text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.dp_msg_can_post(p_thread) then raise exception 'Vous ne pouvez pas écrire dans cette discussion'; end if;
  perform public.dp_msg_add(p_thread, p_body,
    coalesce((select public.dp_is_own_patient(patient_id) from dp_threads where id = p_thread), false));
end $$;

-- Le client patient écrit à sa pharmacie
create or replace function public.dp_msg_to_pharmacy(p_body text) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_pt uuid; v_ph uuid; v uuid;
begin
  select p.id, p.pharmacy_id into v_pt, v_ph from dp_patient_accounts a join dp_patients p on p.id = a.patient_id where a.user_id = auth.uid();
  if v_pt is null then raise exception 'Réservé aux clients patients'; end if;
  if not public.dp_ph_active(v_ph) then raise exception 'La messagerie de votre pharmacie est fermée pour le moment'; end if;
  v := public.dp_msg_patient_thread(v_pt);
  perform public.dp_msg_add(v, p_body, true);
  return v;
end $$;

-- La pharmacie écrit à un ou plusieurs de ses patients : chacun reçoit le message dans sa propre discussion.
create or replace function public.dp_msg_to_patients(p_patients uuid[], p_body text) returns int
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
    perform public.dp_msg_add(public.dp_msg_patient_thread(v_pt), p_body, false);
    n := n + 1;
  end loop;
  return n;
end $$;

-- Écrire à un ou plusieurs professionnels. p_group : une discussion commune ; sinon un message séparé à chacun.
-- Renvoie la discussion ouverte (la dernière si envois séparés).
create or replace function public.dp_msg_to_staff(p_users uuid[], p_body text, p_group boolean default false, p_title text default '') returns uuid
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
    perform public.dp_msg_add(v, p_body, false);
    return v;
  end if;
  foreach u in array v_users loop
    k := least(u::text, auth.uid()::text) || ':' || greatest(u::text, auth.uid()::text);
    insert into dp_threads(kind, direct_key, created_by) values ('direct', k, auth.uid()) on conflict (direct_key) do nothing;
    select id into v from dp_threads where direct_key = k;
    insert into dp_thread_members(thread_id, user_id) values (v, u), (v, auth.uid()) on conflict do nothing;
    perform public.dp_msg_add(v, p_body, false);
  end loop;
  return v;
end $$;

-- Marquer lu jusqu'au message affiché
create or replace function public.dp_msg_read(p_thread uuid, p_last bigint) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.dp_msg_can_read(p_thread) then return; end if;
  insert into dp_thread_reads(thread_id, user_id, last_id)
    values (p_thread, auth.uid(), least(p_last, (select coalesce(max(id), 0) from dp_messages where thread_id = p_thread)))
    on conflict (thread_id, user_id) do update set last_id = greatest(dp_thread_reads.last_id, excluded.last_id);
end $$;

-- ---------- Droits ----------
revoke all on public.dp_threads, public.dp_thread_members, public.dp_messages, public.dp_thread_reads from anon, authenticated;
grant select on public.dp_threads, public.dp_thread_members, public.dp_messages, public.dp_thread_reads to authenticated;
revoke execute on function public.dp_can_contact(uuid, uuid), public.dp_msg_leave_groups(), public.dp_msg_add(uuid, text, boolean),
  public.dp_msg_patient_thread(uuid) from public, anon, authenticated;
revoke execute on function public.dp_msg_can_read(uuid), public.dp_msg_can_post(uuid), public.dp_msg_contacts(), public.dp_msg_threads(),
  public.dp_msg_send(uuid, text), public.dp_msg_to_pharmacy(text), public.dp_msg_to_patients(uuid[], text),
  public.dp_msg_to_staff(uuid[], text, boolean, text), public.dp_msg_read(uuid, bigint) from public, anon;
grant execute on function public.dp_msg_can_read(uuid), public.dp_msg_can_post(uuid), public.dp_msg_contacts(), public.dp_msg_threads(),
  public.dp_msg_send(uuid, text), public.dp_msg_to_pharmacy(text), public.dp_msg_to_patients(uuid[], text),
  public.dp_msg_to_staff(uuid[], text, boolean, text), public.dp_msg_read(uuid, bigint) to authenticated;
