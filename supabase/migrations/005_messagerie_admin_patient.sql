-- DOCPHARMA : le super admin peut écrire aux clients patients qui ont un accès actif.
-- Ces échanges vivent dans des discussions à part (type « admin ») : la pharmacie ne les voit pas,
-- et le super admin ne voit toujours pas les échanges entre un patient et sa pharmacie.
-- Le patient peut y répondre, mais pas ouvrir lui-même une discussion avec l'administration.
-- La suspension d'une pharmacie ne ferme pas ces discussions (utile pour informer ses patients).

alter table public.dp_threads add column if not exists admin_patient uuid references public.dp_patients(id) on delete cascade;
alter table public.dp_threads drop constraint if exists dp_threads_kind_check;
alter table public.dp_threads add constraint dp_threads_kind_check check (kind in ('patient','direct','groupe','admin'));
alter table public.dp_threads drop constraint if exists dp_threads_admin_check;
alter table public.dp_threads add constraint dp_threads_admin_check check ((kind = 'admin') = (admin_patient is not null));
-- Une discussion par couple super admin / patient
create unique index if not exists dp_threads_admin_idx on public.dp_threads(admin_patient, created_by) where kind = 'admin';

create or replace function public.dp_msg_can_read(p_thread uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from dp_threads t left join dp_patients p on p.id = t.patient_id where t.id = p_thread and case t.kind
    when 'patient' then public.dp_is_own_patient(t.patient_id) or public.dp_is_member(p.pharmacy_id)
    when 'admin' then public.dp_is_own_patient(t.admin_patient) or (t.created_by = auth.uid() and public.dp_is_super_admin())
    else public.dp_is_staff() and exists(select 1 from dp_thread_members m where m.thread_id = t.id and m.user_id = auth.uid())
    end);
$$;

create or replace function public.dp_msg_can_post(p_thread uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.dp_msg_can_read(p_thread) and exists(select 1 from dp_threads t left join dp_patients p on p.id = t.patient_id
    where t.id = p_thread and case t.kind
      when 'patient' then public.dp_ph_active(p.pharmacy_id)
      when 'admin' then exists(select 1 from dp_patient_accounts a where a.patient_id = t.admin_patient)
        and exists(select 1 from dp_super_admins s where s.user_id = t.created_by)
      when 'direct' then exists(select 1 from dp_thread_members m where m.thread_id = t.id and public.dp_can_contact(auth.uid(), m.user_id))
      else (public.dp_is_super_admin() or exists(select 1 from dp_pharmacy_members x where x.user_id = auth.uid() and public.dp_ph_active(x.pharmacy_id)))
        and exists(select 1 from dp_thread_members m where m.thread_id = t.id and public.dp_can_contact(auth.uid(), m.user_id))
    end);
$$;

-- Fonction interne : ma discussion de super admin avec ce patient
create or replace function public.dp_msg_admin_thread(p_patient uuid) returns uuid
language plpgsql security definer set search_path = public as $$
declare v uuid;
begin
  insert into dp_threads(kind, admin_patient, created_by) values ('admin', p_patient, auth.uid())
    on conflict (admin_patient, created_by) where kind = 'admin' do nothing;
  select id into v from dp_threads where kind = 'admin' and admin_patient = p_patient and created_by = auth.uid();
  insert into dp_thread_members(thread_id, user_id) values (v, auth.uid()) on conflict do nothing;
  return v;
end $$;

create or replace function public.dp_msg_threads()
returns table(id uuid, kind text, title text, patient_id uuid, pharmacy_id uuid, members jsonb, last_at timestamptz,
  last_body text, last_name text, last_mine boolean, unread int, can_post boolean)
language sql stable security definer set search_path = public as $$
  select t.id, t.kind, t.title, p.id, p.pharmacy_id,
    coalesce((select jsonb_agg(jsonb_build_object('id', m.user_id, 'name', coalesce(nullif(pr.full_name,''),'Compte')) order by pr.full_name)
      from dp_thread_members m left join dp_profiles pr on pr.id = m.user_id where m.thread_id = t.id), '[]'::jsonb),
    t.last_at, left(l.body, 140), l.sender_name, l.sender is not distinct from auth.uid(),
    (select count(*)::int from dp_messages x where x.thread_id = t.id and x.sender is distinct from auth.uid()
      and x.id > coalesce((select r.last_id from dp_thread_reads r where r.thread_id = t.id and r.user_id = auth.uid()), 0)
      and (t.kind <> 'patient' or x.from_patient <> public.dp_is_own_patient(t.patient_id))),
    public.dp_msg_can_post(t.id)
  from dp_threads t left join dp_patients p on p.id = coalesce(t.patient_id, t.admin_patient)
  left join lateral (select * from dp_messages x where x.thread_id = t.id order by x.id desc limit 1) l on true
  where t.id in (
      select m.thread_id from dp_thread_members m where m.user_id = auth.uid()
      union all select t2.id from dp_threads t2 join dp_patients p2 on p2.id = t2.patient_id
        join dp_pharmacy_members pm on pm.pharmacy_id = p2.pharmacy_id and pm.user_id = auth.uid()
      union all select t3.id from dp_threads t3 join dp_patient_accounts a on a.patient_id in (t3.patient_id, t3.admin_patient) and a.user_id = auth.uid())
    and public.dp_msg_can_read(t.id)
  order by t.last_at desc limit 300;
$$;

create or replace function public.dp_msg_send(p_thread uuid, p_body text) returns void
language plpgsql security definer set search_path = public as $$
begin
  if not public.dp_msg_can_post(p_thread) then raise exception 'Vous ne pouvez pas écrire dans cette discussion'; end if;
  perform public.dp_msg_add(p_thread, p_body,
    coalesce((select public.dp_is_own_patient(coalesce(patient_id, admin_patient)) from dp_threads where id = p_thread), false));
end $$;

-- Un membre de la pharmacie écrit au nom de la pharmacie ; un super admin qui n'en est pas membre, en son nom.
create or replace function public.dp_msg_to_patients(p_patients uuid[], p_body text) returns int
language plpgsql security definer set search_path = public as $$
declare v_pt uuid; v_ph uuid; v uuid; n int := 0;
begin
  if coalesce(cardinality(p_patients), 0) = 0 then raise exception 'Choisissez au moins un destinataire'; end if;
  if cardinality(p_patients) > 2000 then raise exception 'Trop de destinataires'; end if;
  for v_pt in select distinct u from unnest(p_patients) u loop
    select p.pharmacy_id into v_ph from dp_patients p join dp_patient_accounts a on a.patient_id = p.id where p.id = v_pt;
    if v_ph is not null and public.dp_is_member(v_ph) and public.dp_ph_active(v_ph) then
      v := public.dp_msg_patient_thread(v_pt);
    elsif v_ph is not null and public.dp_is_super_admin() then
      v := public.dp_msg_admin_thread(v_pt);
    else
      raise exception 'Un destinataire n''est pas joignable : dossier d''une autre pharmacie, sans accès patient, ou pharmacie suspendue';
    end if;
    perform public.dp_msg_add(v, p_body, false);
    n := n + 1;
  end loop;
  return n;
end $$;

revoke execute on function public.dp_msg_admin_thread(uuid) from public, anon, authenticated;
