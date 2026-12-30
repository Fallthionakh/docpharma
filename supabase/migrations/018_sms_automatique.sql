-- DOCPHARMA : SMS automatiques pour les personnes sans compte (rendez-vous « direct »), par l'API Orange SMS Senegal.
--
-- Rien ne part tant que dp_sms_config.enabled est faux. Pour ouvrir ou couper l'envoi :
--   update dp_sms_config set enabled = true;   -- ou false
-- Accord : dp_rdv.sms_tel garde le numéro pour lequel la personne a dit oui. Si le téléphone change, l'accord tombe.
-- Ce qui part : confirmation, changement de date ou d'heure, annulation, rappel 3 jours avant. Ni service ni motif.
-- Envoi : la base met en file, une tâche réveille chaque minute la fonction Edge « dp-sms », qui écrit le texte et
--   appelle Orange. Deux minutes d'attente laissent le temps de corriger une erreur de saisie.
-- Limites d'Orange : pas d'envoi de 22 h à 6 h (ici 7 h à 21 h), 3 SMS par jour et par personne.

create table if not exists public.dp_sms_config (
  one boolean primary key default true check (one),
  enabled boolean not null default false,
  daily_max int not null default 200 -- garde-fou contre une erreur coûteuse
);
insert into public.dp_sms_config default values on conflict do nothing;

create table if not exists public.dp_sms (
  id bigint generated always as identity primary key,
  rdv_id uuid not null references public.dp_rdv(id) on delete cascade,
  kind text not null check (kind in ('fixe','modifie','annule','rappel')),
  -- incertain : la réponse d'Orange n'est pas arrivée. On ne renvoie pas, pour ne pas écrire deux fois.
  status text not null default 'attente' check (status in ('attente','encours','envoye','echec','incertain')),
  error text not null default '',
  tries int not null default 0,
  created_at timestamptz not null default now(),
  not_before timestamptz not null default now() + interval '2 minutes',
  claimed_at timestamptz,
  sent_at timestamptz
);
create unique index if not exists dp_sms_wait_idx on public.dp_sms(rdv_id) where status = 'attente';
create index if not exists dp_sms_rdv_idx on public.dp_sms(rdv_id, id);

alter table public.dp_sms_config enable row level security;
alter table public.dp_sms enable row level security;
revoke all on public.dp_sms_config, public.dp_sms from anon, authenticated;

alter table public.dp_rdv add column if not exists sms_tel text;
alter table public.dp_rdv add column if not exists sms_inv boolean not null default false; -- accord pour l'invitation à s'inscrire

-- Mobile sénégalais au format 2217XXXXXXXX, sinon null : l'offre d'Orange n'envoie qu'au Sénégal
create or replace function public.dp_sms_norm(p text) returns text
language sql immutable set search_path = public as $$
  select case when d ~ '^7\d{8}$' then '221' || d when d ~ '^2217\d{8}$' then d end
    from (select regexp_replace(regexp_replace(coalesce(p, ''), '\D', '', 'g'), '^00', '') d) x;
$$;

create or replace function public.dp_sms_hours() returns boolean
language sql stable set search_path = public as $$
  select extract(hour from now() at time zone 'Africa/Dakar') between 7 and 20;
$$;

-- ---------- Mise en file ----------
create or replace function public.dp_sms_on_rdv() returns trigger
language plpgsql security definer set search_path = public as $$
declare v_was boolean; v_kind text; w dp_sms;
begin
  if new.origin <> 'direct' or not (select enabled from dp_sms_config) then return null; end if;
  if new.sms_tel is null or new.sms_tel is distinct from public.dp_sms_norm(new.proche_tel) or new.status not in ('fixe','annule') then
    delete from dp_sms where rdv_id = new.id and status = 'attente';
    return null;
  end if;
  v_was := old.status = 'fixe' and old.sms_tel is not distinct from new.sms_tel and public.dp_sms_norm(old.proche_tel) is not distinct from new.sms_tel;
  v_kind := case when new.status = 'annule' and old.status = 'fixe' then 'annule'
    when new.status = 'fixe' and not v_was then 'fixe'
    when new.status = 'fixe' and (new.day is distinct from old.day or new.heure is distinct from old.heure) then 'modifie' end;
  if v_kind is null then return null; end if;
  -- Un SMS attend déjà : on le remplace. Une confirmation jamais partie reste une confirmation, ou disparaît si on annule.
  select * into w from dp_sms where rdv_id = new.id and status = 'attente' for update;
  if w.id is not null then
    delete from dp_sms where id = w.id;
    if w.kind = 'fixe' then
      if v_kind = 'annule' then return null; end if;
      v_kind := 'fixe';
    end if;
  end if;
  if new.day >= current_date then insert into dp_sms(rdv_id, kind) values (new.id, v_kind); end if;
  return null;
exception when others then
  raise warning 'dp_sms_on_rdv : %', sqlerrm; -- un SMS raté ne doit jamais bloquer un rendez-vous
  return null;
end $$;
drop trigger if exists dp_rdv_sms on public.dp_rdv;
create trigger dp_rdv_sms after update on public.dp_rdv for each row execute function public.dp_sms_on_rdv();

-- Rappel 3 jours avant, sauf si un SMS a déjà été préparé aujourd'hui pour ce rendez-vous
create or replace function public.dp_sms_reminders() returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  delete from dp_sms where created_at < now() - interval '3 months';
  delete from cron.job_run_details d using cron.job j where j.jobid = d.jobid and j.jobname like 'dp-sms-%' and d.end_time < now() - interval '2 days';
  if not (select enabled from dp_sms_config) then return 0; end if;
  insert into dp_sms(rdv_id, kind, not_before)
    select r.id, 'rappel', now() from dp_rdv r
     where r.origin = 'direct' and r.status = 'fixe' and r.day = current_date + 3 and r.sms_tel = public.dp_sms_norm(r.proche_tel)
       and not exists(select 1 from dp_sms s where s.rdv_id = r.id and (s.status = 'attente' or s.created_at >= current_date))
    on conflict do nothing;
  get diagnostics n = row_count;
  return n;
end $$;

-- N'appelle rien si la file est vide, l'envoi coupé ou l'heure trop tardive. Clé publique, déjà visible dans index.html.
create or replace function public.dp_sms_tick() returns void
language plpgsql security definer set search_path = public as $$
begin
  if (select enabled from dp_sms_config) and public.dp_sms_hours()
     and exists(select 1 from dp_sms where (status = 'attente' and not_before <= now()) or (status = 'encours' and claimed_at < now() - interval '10 minutes')) then
    perform net.http_post(url := 'https://hglxyyqaouzjitaynfjq.supabase.co/functions/v1/dp-sms', body := '{}'::jsonb,
      headers := '{"Content-Type":"application/json","apikey":"sb_publishable_3iTH5E7Kfi5NcpwVPIqroA_eJg8IOst"}'::jsonb, timeout_milliseconds := 60000);
  end if;
end $$;

-- ---------- Appelées par l'application ----------
-- Comme dp_rdv_fix, avec l'accord pour les SMS, dans la même transaction
create or replace function public.dp_rdv_fix_sms(p_id uuid, p_thread uuid, p jsonb, p_sms boolean, p_inv boolean) returns uuid
language plpgsql security definer set search_path = public as $$
declare v_id uuid; v_tel text;
begin
  v_id := public.dp_rdv_fix(p_id, p_thread, p); -- vérifie les droits
  select public.dp_sms_norm(proche_tel) into v_tel from dp_rdv where id = v_id and origin = 'direct';
  if not found then return v_id; end if;
  if p_sms and v_tel is null then raise exception 'Pour les SMS, indiquez un numéro de mobile sénégalais'; end if;
  update dp_rdv set sms_tel = case when p_sms then v_tel end, sms_inv = coalesce(p_sms and p_inv, false) where id = v_id;
  return v_id;
end $$;

-- on : envoi ouvert ; items : accord et dernier SMS des rendez-vous « direct » du conseiller connecté
create or replace function public.dp_sms_state() returns jsonb
language sql stable security definer set search_path = public as $$
  select jsonb_build_object('on', (select enabled from dp_sms_config), 'items', coalesce((
    select jsonb_agg(jsonb_build_object('id', r.id, 'ok', r.sms_tel is not null and r.sms_tel is not distinct from public.dp_sms_norm(r.proche_tel),
        'inv', r.sms_inv, 'kind', s.kind, 'status', s.status, 'at', s.sent_at) order by r.id)
      from dp_rdv r left join lateral (select * from dp_sms x where x.rdv_id = r.id order by x.id desc limit 1) s on true
     where r.origin = 'direct' and (r.sms_tel is not null or s.id is not null) and public.dp_rdv_is_counselor(r)), '[]'::jsonb))
   where public.dp_is_user();
$$;

-- ---------- Appelées par la fonction Edge dp-sms ----------
-- Prend un lot. Tout est revérifié ici : accord, statut, date, limites.
create or replace function public.dp_sms_claim() returns table(id bigint, kind text, tel text, nom text, org text, day date, heure text, inv boolean)
language plpgsql security definer set search_path = public as $$
begin
  if not (select enabled from dp_sms_config) or not public.dp_sms_hours() then return; end if;
  perform pg_advisory_xact_lock(hashtext('dp_sms_claim'));
  update dp_sms s set status = 'incertain', error = 'sans réponse' where s.status = 'encours' and s.claimed_at < now() - interval '10 minutes';
  delete from dp_sms s using dp_rdv r where r.id = s.rdv_id and s.status = 'attente'
    and (r.sms_tel is null or r.sms_tel is distinct from public.dp_sms_norm(r.proche_tel) or r.status <> case when s.kind = 'annule' then 'annule' else 'fixe' end);
  update dp_sms s set status = 'echec', error = 'date passée' from dp_rdv r where r.id = s.rdv_id and s.status = 'attente'
    and (r.day + coalesce(r.heure, time '23:59')) at time zone 'Africa/Dakar' < now();
  update dp_sms s set status = 'echec', error = 'trop d''essais' where s.status = 'attente' and s.tries >= 5;
  update dp_sms s set status = 'echec', error = 'limite du jour'
    from (select w.id, row_number() over (partition by r.sms_tel order by w.id) + (select count(*) from dp_sms y join dp_rdv z on z.id = y.rdv_id
                 where z.sms_tel = r.sms_tel and y.claimed_at >= current_date and y.status in ('encours','envoye','incertain')) as rang
            from dp_sms w join dp_rdv r on r.id = w.rdv_id where w.status = 'attente' and w.not_before <= now()) q
   where s.id = q.id and q.rang > 3;
  return query with c as (
    update dp_sms s set status = 'encours', claimed_at = now(), tries = s.tries + 1
     where s.id in (select w.id from dp_sms w where w.status = 'attente' and w.not_before <= now() order by w.id
       limit greatest(0, least(20, (select daily_max from dp_sms_config)
         - (select count(*) from dp_sms y where y.claimed_at >= current_date and y.status in ('encours','envoye','incertain')))))
    returning s.id, s.kind, s.rdv_id)
  select c.id, c.kind, r.sms_tel, r.proche_nom, coalesce(o.name, ''), r.day, coalesce(to_char(r.heure, 'HH24"h"MI'), ''), r.sms_inv
    from c join dp_rdv r on r.id = c.rdv_id left join dp_orgs o on o.id = r.org_id order by c.id;
end $$;

-- p_status : envoye, echec, incertain, ou attente pour réessayer dans 15 minutes
create or replace function public.dp_sms_done(p_id bigint, p_status text, p_error text default '') returns void
language sql security definer set search_path = public as $$
  -- Un changement est arrivé pendant l'essai : il a son propre SMS, l'ancien ne repart pas
  update dp_sms s set status = case when p_status = 'attente' and exists(select 1 from dp_sms x where x.rdv_id = s.rdv_id and x.status = 'attente') then 'echec' else p_status end,
    error = left(p_error, 200), sent_at = case when p_status = 'envoye' then now() end,
    not_before = case when p_status = 'attente' then now() + interval '15 minutes' else s.not_before end
   where s.id = p_id and s.status = 'encours';
$$;

-- ---------- Droits ----------
revoke execute on function public.dp_sms_norm(text), public.dp_sms_hours(), public.dp_sms_on_rdv(), public.dp_sms_reminders(), public.dp_sms_tick(),
  public.dp_sms_claim(), public.dp_sms_done(bigint, text, text) from public, anon, authenticated;
grant execute on function public.dp_sms_claim(), public.dp_sms_done(bigint, text, text) to service_role;
revoke execute on function public.dp_rdv_fix_sms(uuid, uuid, jsonb, boolean, boolean), public.dp_sms_state() from public, anon;
grant execute on function public.dp_rdv_fix_sms(uuid, uuid, jsonb, boolean, boolean), public.dp_sms_state() to authenticated;

-- ---------- Tâches automatiques (heure de Dakar = UTC) ----------
select cron.schedule('dp-sms-rappels', '0 9,10 * * *', 'select public.dp_sms_reminders()');
select cron.schedule('dp-sms-envoi', '* * * * *', 'select public.dp_sms_tick()');
