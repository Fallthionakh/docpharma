-- DOCPHARMA : notifications sur le téléphone ou l'ordinateur, même application fermée (Web Push).
--
-- Ce qui prévient : un nouveau message ; un rendez-vous fixé, modifié, reporté ou annulé ; les rappels
--   (1 mois, 1 semaine, 3 jours avant), envoyés chaque matin même si personne n'ouvre l'application.
-- Confidentialité : la file ne contient qu'un type (« message », « rappel7 »…). Le texte affiché sur l'écran
--   verrouillé est toujours le même : ni nom, ni lieu, ni service, ni motif, ni contenu du message.
-- Appareil partagé : un abonnement est lié à la session de connexion. Session fermée = plus aucun envoi,
--   même si l'appareil était hors ligne à la déconnexion.
-- Envoi : la base met en file puis appelle la fonction Edge « dp-push », qui vide la file. Celle-ci crée sa clé
--   d'envoi au premier appel ; la partie privée est chiffrée dans Vault et n'est écrite nulle part ailleurs.

create extension if not exists pg_net with schema extensions;
create extension if not exists pg_cron;

-- ---------- Tables (aucun accès direct depuis l'application) ----------
create table if not exists public.dp_push_config (
  one boolean primary key default true check (one),
  public_key text not null,
  secret_id uuid not null -- clé privée, dans vault.secrets
);

create table if not exists public.dp_push_subs (
  id uuid primary key default gen_random_uuid(),
  user_id uuid not null references auth.users(id) on delete cascade,
  session_id uuid not null,
  -- Seuls les services d'envoi des navigateurs sont acceptés : le serveur n'appelle aucune autre adresse
  endpoint text not null unique check (length(endpoint) <= 1000 and endpoint ~
    '^https://(fcm\.googleapis\.com|([a-z0-9-]+\.)*push\.services\.mozilla\.com|([a-z0-9-]+\.)*push\.apple\.com|([a-z0-9-]+\.)*notify\.windows\.com)/'),
  p256dh text not null check (length(p256dh) between 80 and 100),
  auth text not null check (length(auth) between 16 and 40),
  created_at timestamptz not null default now()
);
create index if not exists dp_push_subs_user_idx on public.dp_push_subs(user_id);

create table if not exists public.dp_push_queue (
  id bigint generated always as identity primary key,
  sub_id uuid not null references public.dp_push_subs(id) on delete cascade,
  kind text not null,
  created_at timestamptz not null default now(),
  claimed_at timestamptz,
  tries int not null default 0
);
-- Dix messages d'affilée font une seule notification en attente par appareil
create unique index if not exists dp_push_queue_wait_idx on public.dp_push_queue(sub_id, kind) where claimed_at is null;

alter table public.dp_push_config enable row level security;
alter table public.dp_push_subs enable row level security;
alter table public.dp_push_queue enable row level security;
revoke all on public.dp_push_config, public.dp_push_subs, public.dp_push_queue from anon, authenticated;

-- Dernier jour où un rappel est parti pour ce rendez-vous
alter table public.dp_rdv add column if not exists pushed_on date;

-- ---------- Mise en file ----------
-- Réveille la fonction d'envoi, une fois par transaction. L'appel part après l'enregistrement.
-- La clé est la clé publique de l'application, déjà visible dans index.html.
create or replace function public.dp_push_kick() returns void
language plpgsql security definer set search_path = public as $$
begin
  if coalesce(current_setting('dp.push_kick', true), '') = '1' then return; end if;
  perform net.http_post(url := 'https://hglxyyqaouzjitaynfjq.supabase.co/functions/v1/dp-push', body := '{}'::jsonb,
    headers := '{"Content-Type":"application/json","apikey":"sb_publishable_3iTH5E7Kfi5NcpwVPIqroA_eJg8IOst"}'::jsonb, timeout_milliseconds := 30000);
  perform set_config('dp.push_kick', '1', true);
end $$;

create or replace function public.dp_push_add(p_users uuid[], p_kind text) returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  insert into dp_push_queue(sub_id, kind) select s.id, p_kind from dp_push_subs s where s.user_id = any(p_users) on conflict do nothing;
  get diagnostics n = row_count;
  if n > 0 then perform public.dp_push_kick(); end if;
  return n;
end $$;

-- Nouveau message : mêmes destinataires que le compteur de non lus. Les messages écrits par dp_rdv_fix, dp_rdv_move,
-- dp_rdv_cancel et dp_rdv_close annoncent un rendez-vous : leur début donne le type.
create or replace function public.dp_push_on_message() returns trigger
language plpgsql security definer set search_path = public as $$
declare t dp_threads; v_to uuid[]; v_kind text := 'message';
begin
  select * into t from dp_threads where id = new.thread_id;
  if t.kind in ('patient','conseil') and not new.from_patient then
    select array_agg(a.user_id) into v_to from dp_patient_accounts a where a.patient_id = coalesce(t.patient_id, t.conseil_patient);
  elsif t.kind = 'patient' then
    select array_agg(m.user_id) into v_to from dp_patients p join dp_pharmacy_members m on m.pharmacy_id = p.pharmacy_id where p.id = t.patient_id;
  elsif t.kind = 'conseil' then
    v_to := array[t.counselor];
  else
    select array_agg(m.user_id) into v_to from dp_thread_members m where m.thread_id = t.id
      and (exists(select 1 from dp_pharmacy_members x where x.user_id = m.user_id) or exists(select 1 from dp_super_admins x where x.user_id = m.user_id));
  end if;
  if t.kind = 'conseil' then
    v_kind := case when new.body like 'Rendez-vous fixé : %' then 'rdv_fixe'
      when new.body like 'Rendez-vous modifié : %' or new.body like 'Rendez-vous reporté : %' then 'rdv_modifie'
      when new.body like 'Rendez-vous annulé : %' or new.body like 'Demande de rendez-vous annulée%' then 'rdv_annule'
      when new.from_patient and new.body like 'Demande de rendez-vous %' then 'rdv_demande' else 'message' end;
  end if;
  perform public.dp_push_add(array_remove(v_to, new.sender), v_kind);
  return null;
exception when others then
  raise warning 'dp_push_on_message : %', sqlerrm; -- une notification ratée ne doit jamais bloquer un message
  return null;
end $$;
drop trigger if exists dp_messages_push on public.dp_messages;
create trigger dp_messages_push after insert on public.dp_messages for each row execute function public.dp_push_on_message();

-- Rendez-vous tenu par la pharmacie : il n'y a pas de message, le patient est prévenu d'ici
create or replace function public.dp_push_on_rdv() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_kind text;
begin
  if new.counselor is not null or new.origin <> 'pharmacie' then return null; end if;
  v_kind := case when new.status = 'fixe' and old.status <> 'fixe' then 'rdv_fixe'
    when new.status = 'fixe' and (new.day is distinct from old.day or new.heure is distinct from old.heure
      or new.org_id is distinct from old.org_id or new.service_id is distinct from old.service_id or new.lieu <> old.lieu) then 'rdv_modifie'
    when old.status = 'fixe' and new.status in ('annule','a_prendre') then 'rdv_annule' end;
  if v_kind is not null and (new.day >= current_date or old.day >= current_date) then
    perform public.dp_push_add((select array_agg(a.user_id) from dp_patient_accounts a where a.patient_id = new.patient_id and a.user_id is distinct from auth.uid()), v_kind);
  end if;
  return null;
exception when others then
  raise warning 'dp_push_on_rdv : %', sqlerrm;
  return null;
end $$;
drop trigger if exists dp_rdv_push on public.dp_rdv;
create trigger dp_rdv_push after update on public.dp_rdv for each row execute function public.dp_push_on_rdv();

-- Rappels du jour. Lancée deux fois chaque matin : la seconde ne sert que si la première n'a pas pu tourner.
create or replace function public.dp_push_reminders() returns int
language plpgsql security definer set search_path = public as $$
declare r record; n int := 0;
begin
  -- Ménage : appareils dont la session est fermée, envois périmés, historique des tâches
  delete from dp_push_subs s where not exists(select 1 from auth.sessions x where x.id = s.session_id);
  delete from dp_push_queue where created_at < now() - interval '1 day';
  delete from cron.job_run_details d using cron.job j where j.jobid = d.jobid and j.jobname like 'dp-push-%' and d.end_time < now() - interval '7 days';
  for r in select v.id, v.patient_id, v.status, k from dp_rdv v cross join lateral unnest(v.remind) k
            where v.status in ('a_prendre','fixe') and v.day >= current_date and v.pushed_on is distinct from current_date
              and (case when k = 30 then (v.day - interval '1 month')::date else v.day - k end) = current_date
              and (v.seen_rem is null or v.seen_rem > k) loop
    update dp_rdv set pushed_on = current_date where id = r.id;
    n := n + public.dp_push_add((select array_agg(a.user_id) from dp_patient_accounts a where a.patient_id = r.patient_id),
      case when r.status = 'fixe' then 'rappel' else 'prendre' end || r.k);
  end loop;
  return n;
end $$;

-- Reprise des envois ratés ; n'appelle rien quand la file est vide
create or replace function public.dp_push_retry() returns void
language plpgsql security definer set search_path = public as $$
begin
  if exists(select 1 from dp_push_queue where claimed_at is null or claimed_at < now() - interval '4 minutes') then perform public.dp_push_kick(); end if;
end $$;

-- ---------- Appelées par l'application ----------
create or replace function public.dp_push_key() returns text
language sql stable security definer set search_path = public as $$
  select public_key from dp_push_config where public.dp_is_user();
$$;

-- Active les notifications sur cet appareil pour le compte connecté ; un appareil n'a qu'un compte à la fois.
create or replace function public.dp_push_on(p_endpoint text, p_p256dh text, p_auth text) returns void
language plpgsql security definer set search_path = public as $$
declare v_ses uuid := (auth.jwt()->>'session_id')::uuid;
begin
  if not public.dp_is_user() or v_ses is null then raise exception 'Réservé aux comptes DOCPHARMA'; end if;
  -- Changement de compte : les envois en attente pour le précédent partent avec son abonnement
  delete from dp_push_subs where endpoint = p_endpoint and user_id <> auth.uid();
  insert into dp_push_subs(user_id, session_id, endpoint, p256dh, auth) values (auth.uid(), v_ses, p_endpoint, p_p256dh, p_auth)
    on conflict (endpoint) do update set session_id = excluded.session_id, p256dh = excluded.p256dh, auth = excluded.auth;
  delete from dp_push_subs where user_id = auth.uid() and id not in
    (select id from dp_push_subs where user_id = auth.uid() order by (endpoint = p_endpoint) desc, created_at desc limit 10);
end $$;

create or replace function public.dp_push_off(p_endpoint text) returns void
language sql security definer set search_path = public as $$
  delete from dp_push_subs where endpoint = p_endpoint and user_id = auth.uid();
$$;

-- Notification d'essai, sur cet appareil seulement
create or replace function public.dp_push_test(p_endpoint text) returns void
language plpgsql security definer set search_path = public as $$
begin
  insert into dp_push_queue(sub_id, kind) select id, 'essai' from dp_push_subs where endpoint = p_endpoint and user_id = auth.uid() on conflict do nothing;
  if not found then raise exception 'Un essai est déjà en cours, ou les notifications ne sont pas activées sur cet appareil'; end if;
  perform public.dp_push_kick();
end $$;

-- ---------- Appelées par la fonction Edge dp-push ----------
-- Clés d'envoi : renvoie celles qui existent, sinon enregistre celles proposées
create or replace function public.dp_push_vapid(p_public text default null, p_private text default null) returns table(public_key text, private_key text)
language plpgsql security definer set search_path = public as $$
begin
  perform pg_advisory_xact_lock(hashtext('dp_push_vapid'));
  if p_public is not null and p_private is not null and not exists(select 1 from dp_push_config) then
    insert into dp_push_config(public_key, secret_id)
      values (p_public, vault.create_secret(p_private, 'dp_push_private_key', 'DOCPHARMA : clé privée des notifications'));
  end if;
  return query select c.public_key, s.decrypted_secret from dp_push_config c join vault.decrypted_secrets s on s.id = c.secret_id;
end $$;

-- Prend un lot d'envois. Une session fermée ne reçoit rien. Cinq essais au plus, sur une journée.
create or replace function public.dp_push_claim() returns table(id bigint, sub_id uuid, kind text, endpoint text, p256dh text, auth text)
language plpgsql security definer set search_path = public as $$
begin
  delete from dp_push_queue q where q.tries >= 5 and q.claimed_at < now() - interval '4 minutes';
  return query with c as (
    update dp_push_queue q set claimed_at = now(), tries = q.tries + 1
     where q.id in (select w.id from dp_push_queue w where (w.claimed_at is null or w.claimed_at < now() - interval '4 minutes')
                      and w.created_at > now() - interval '1 day' order by w.id limit 200 for update skip locked)
    returning q.id, q.sub_id, q.kind)
  select c.id, s.id, c.kind, s.endpoint, s.p256dh, s.auth from c join dp_push_subs s on s.id = c.sub_id
   where exists(select 1 from auth.sessions x where x.id = s.session_id);
end $$;

-- p_done : envois terminés ; p_gone : appareils qui n'existent plus
create or replace function public.dp_push_done(p_done bigint[], p_gone uuid[]) returns void
language sql security definer set search_path = public as $$
  delete from dp_push_queue where id = any(p_done);
  delete from dp_push_subs where id = any(p_gone);
$$;

-- ---------- Droits ----------
revoke execute on function public.dp_push_kick(), public.dp_push_add(uuid[], text), public.dp_push_on_message(), public.dp_push_on_rdv(),
  public.dp_push_reminders(), public.dp_push_retry(), public.dp_push_vapid(text, text), public.dp_push_claim(),
  public.dp_push_done(bigint[], uuid[]) from public, anon, authenticated;
grant execute on function public.dp_push_vapid(text, text), public.dp_push_claim(), public.dp_push_done(bigint[], uuid[]) to service_role;
revoke execute on function public.dp_push_key(), public.dp_push_on(text, text, text), public.dp_push_off(text), public.dp_push_test(text) from public, anon;
grant execute on function public.dp_push_key(), public.dp_push_on(text, text, text), public.dp_push_off(text), public.dp_push_test(text) to authenticated;

-- ---------- Tâches automatiques (heure de Dakar = UTC) ----------
select cron.schedule('dp-push-rappels', '0 8,10 * * *', 'select public.dp_push_reminders()');
select cron.schedule('dp-push-reprise', '*/5 * * * *', 'select public.dp_push_retry()');
