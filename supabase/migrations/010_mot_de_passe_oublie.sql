-- DOCPHARMA : mot de passe oublié.
-- La personne fait sa demande depuis l'écran de connexion ; un responsable la voit dans l'application,
-- vérifie son identité puis génère un mot de passe provisoire. Aucun email : les clients patients n'en ont pas,
-- et les réglages d'authentification du projet sont communs aux autres applications.

-- Une seule demande en attente par compte ; la ligne disparaît une fois la demande traitée ou classée.
create table if not exists public.dp_password_requests (
  user_id uuid primary key references auth.users(id) on delete cascade,
  patient_id uuid references public.dp_patients(id) on delete cascade, -- renseigné pour un client patient
  requested_at timestamptz not null default now()
);
alter table public.dp_password_requests enable row level security;
revoke all on public.dp_password_requests from anon, authenticated;
grant select, delete on public.dp_password_requests to authenticated;

-- Demande d'un client patient : titulaire de sa pharmacie (active) ou super admin.
-- Demande d'un professionnel : super admin seulement, car le compte peut servir à d'autres applications.
create or replace function public.dp_can_handle_password_request(p_patient uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.dp_is_super_admin()
    or exists(select 1 from dp_patients p where p.id = p_patient and public.dp_is_manager(p.pharmacy_id));
$$;

drop policy if exists pq_select on public.dp_password_requests;
create policy pq_select on public.dp_password_requests for select to authenticated
  using (user_id = auth.uid() or public.dp_can_handle_password_request(patient_id));
-- Classer une demande ; chacun peut aussi annuler la sienne (mot de passe retrouvé).
drop policy if exists pq_delete on public.dp_password_requests;
create policy pq_delete on public.dp_password_requests for delete to authenticated
  using (user_id = auth.uid() or public.dp_can_handle_password_request(patient_id));

-- Appelée sans être connecté. Ne renvoie rien, que le compte existe ou non : on ne peut pas s'en servir
-- pour savoir qui a un compte. Seuls les comptes DOCPHARMA sont pris en compte.
create or replace function public.dp_request_password_reset(p_login text) returns void
language plpgsql security definer set search_path = public as $$
declare v_login text := lower(btrim(coalesce(p_login, ''))); m text[]; v_user uuid; v_patient uuid;
begin
  if length(v_login) > 254 then return; end if;
  m := regexp_match(v_login, '^dp[\s-]*(\d{4})[\s-]*(\d{6,})$');
  if m is not null then
    select a.user_id, a.patient_id into v_user, v_patient
      from dp_patient_accounts a join dp_patients p on p.id = a.patient_id
      where p.num = 'DP-' || m[1] || '-' || m[2];
  else
    select u.id into v_user from auth.users u
      where lower(u.email) = v_login
        and (exists(select 1 from dp_pharmacy_members where user_id = u.id)
          or exists(select 1 from dp_counselors where user_id = u.id)
          or exists(select 1 from dp_super_admins where user_id = u.id));
  end if;
  if v_user is null then return; end if;
  insert into dp_password_requests(user_id, patient_id) values (v_user, v_patient) on conflict (user_id) do nothing;
end $$;

-- Un mot de passe provisoire vient d'être créé, ou la personne vient de choisir le sien : demande terminée.
create or replace function public.dp_password_request_done() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  delete from dp_password_requests where user_id = new.id;
  return null;
end $$;
drop trigger if exists dp_profiles_password_done on public.dp_profiles;
create trigger dp_profiles_password_done after update of must_change_password on public.dp_profiles
  for each row execute function public.dp_password_request_done();

revoke execute on function public.dp_request_password_reset(text), public.dp_can_handle_password_request(uuid),
  public.dp_password_request_done() from public, anon, authenticated;
grant execute on function public.dp_request_password_reset(text) to anon, authenticated;
grant execute on function public.dp_can_handle_password_request(uuid) to authenticated;
