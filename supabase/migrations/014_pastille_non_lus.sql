-- DOCPHARMA : nombre de messages non lus, joint à chaque notification pour l'afficher sur l'icône de l'application.
-- C'est un nombre seul : rien de plus n'apparaît sur l'écran verrouillé.

-- Même compte que la colonne « unread » de dp_msg_threads(), pour un compte donné. Fonction interne.
create or replace function public.dp_msg_unread(p_user uuid) returns int
language sql stable security definer set search_path = public as $$
  with th as (
    select t.id, true as pt, true as own from dp_threads t join dp_patient_accounts a on a.patient_id = t.patient_id where a.user_id = p_user
    union select t.id, true, false from dp_threads t join dp_patients p on p.id = t.patient_id
      join dp_pharmacy_members m on m.pharmacy_id = p.pharmacy_id where m.user_id = p_user
        and not exists(select 1 from dp_patient_accounts a where a.user_id = p_user and a.patient_id = t.patient_id)
    union select t.id, false, false from dp_threads t join dp_patient_accounts a on a.patient_id = t.conseil_patient where a.user_id = p_user
    union select t.id, false, false from dp_threads t join dp_counselors c on c.user_id = t.counselor and c.service_id = t.service_id where t.counselor = p_user
    union select t.id, false, false from dp_threads t join dp_thread_members m on m.thread_id = t.id where m.user_id = p_user and t.kind in ('direct','groupe')
      and (exists(select 1 from dp_pharmacy_members x where x.user_id = p_user) or exists(select 1 from dp_super_admins x where x.user_id = p_user)))
  select count(*)::int from th join dp_messages x on x.thread_id = th.id
    left join dp_thread_reads r on r.thread_id = th.id and r.user_id = p_user
   where x.sender is distinct from p_user and x.id > coalesce(r.last_id, 0) and (not th.pt or x.from_patient <> th.own);
$$;

-- Une colonne de plus : unread
drop function if exists public.dp_push_claim();
create function public.dp_push_claim() returns table(id bigint, sub_id uuid, kind text, endpoint text, p256dh text, auth text, unread int)
language plpgsql security definer set search_path = public as $$
begin
  delete from dp_push_queue q where q.tries >= 5 and q.claimed_at < now() - interval '4 minutes';
  return query with c as (
    update dp_push_queue q set claimed_at = now(), tries = q.tries + 1
     where q.id in (select w.id from dp_push_queue w where (w.claimed_at is null or w.claimed_at < now() - interval '4 minutes')
                      and w.created_at > now() - interval '1 day' order by w.id limit 200 for update skip locked)
    returning q.id, q.sub_id, q.kind)
  select c.id, s.id, c.kind, s.endpoint, s.p256dh, s.auth, public.dp_msg_unread(s.user_id) from c join dp_push_subs s on s.id = c.sub_id
   where exists(select 1 from auth.sessions x where x.id = s.session_id);
end $$;

revoke execute on function public.dp_msg_unread(uuid), public.dp_push_claim() from public, anon, authenticated;
grant execute on function public.dp_push_claim() to service_role;
