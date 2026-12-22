-- DOCPHARMA : profils (super admin, titulaire, assistant, client patient) et suspension d'une pharmacie.
-- Pharmacie suspendue = lecture seule : aucun ajout ni modification, par personne, sur ses dossiers.

-- ---------- Pharmacies : informations générales et statut ----------
alter table public.dp_pharmacies
  add column if not exists adresse text default '',
  add column if not exists email text default '',
  add column if not exists horaires text default '',
  add column if not exists active boolean not null default true;

-- Historique des suspensions et réactivations (motif visible par la pharmacie concernée et le super admin)
create table if not exists public.dp_pharmacy_status_log (
  id bigserial primary key,
  pharmacy_id uuid not null references public.dp_pharmacies(id) on delete cascade,
  at timestamptz not null default now(),
  active boolean not null,
  motif text not null default '',
  by_user uuid default auth.uid()
);
create index if not exists dp_status_log_ph_idx on public.dp_pharmacy_status_log(pharmacy_id, at desc);
alter table public.dp_pharmacy_status_log enable row level security;

-- ---------- Comptes des clients patients ----------
-- Un dossier = un compte dédié, dont l'identifiant est le n° de dossier (DP-AAAA-NNNNNN).
create table if not exists public.dp_patient_accounts (
  patient_id uuid primary key references public.dp_patients(id) on delete cascade,
  user_id uuid not null unique references auth.users(id) on delete cascade,
  created_by uuid,
  created_at timestamptz not null default now()
);
alter table public.dp_patient_accounts enable row level security;

-- ---------- Fonctions d'accès ----------
create or replace function public.dp_ph_active(ph uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select coalesce((select active from dp_pharmacies where id = ph), false);
$$;

-- Membre d'au moins une pharmacie, ou super admin
create or replace function public.dp_is_staff() returns boolean
language sql stable security definer set search_path = public as $$
  select public.dp_is_super_admin() or exists(select 1 from dp_pharmacy_members where user_id = auth.uid());
$$;

-- Le dossier est celui du client patient connecté
create or replace function public.dp_is_own_patient(pid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from dp_patient_accounts where user_id = auth.uid() and patient_id = pid);
$$;

create or replace function public.dp_is_own_pharmacy(ph uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from dp_patient_accounts a join dp_patients p on p.id = a.patient_id
                where a.user_id = auth.uid() and p.pharmacy_id = ph);
$$;

-- Le titulaire ne gère sa pharmacie que si elle est active ; le super admin toujours.
create or replace function public.dp_is_manager(ph uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.dp_is_super_admin()
    or (public.dp_ph_active(ph) and exists(select 1 from dp_pharmacy_members
        where user_id = auth.uid() and pharmacy_id = ph and role = 'pharmacien'));
$$;

-- Écriture dans un dossier : la pharmacie du dossier doit être active, et celle qui écrit aussi.
create or replace function public.dp_can_write_patient(pid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from dp_patients p where p.id = pid and public.dp_ph_active(p.pharmacy_id) and (
    public.dp_is_super_admin()
    or public.dp_is_member(p.pharmacy_id)
    or exists(select 1 from dp_patient_shares s where s.patient_id = pid and not s.revoked and s.access = 'rw'
              and (s.expires is null or s.expires >= current_date)
              and public.dp_is_member(s.to_pharmacy) and public.dp_ph_active(s.to_pharmacy))));
$$;

-- Fichiers : le client patient peut lire les siens, jamais écrire.
create or replace function public.dp_file_access(obj_name text, want_write boolean) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare f text := (storage.foldername(obj_name))[1];
begin
  if f is null or f !~* '^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}$' then return false; end if;
  if want_write then return public.dp_can_write_patient(f::uuid); end if;
  return public.dp_can_read_patient(f::uuid) or public.dp_is_own_patient(f::uuid);
end $$;

-- ---------- Garde-fous ----------
-- Seul le super admin change le statut d'une pharmacie.
create or replace function public.dp_pharmacy_guard() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if new.active is distinct from old.active and auth.uid() is not null and not public.dp_is_super_admin() then
    raise exception 'Seul le super admin peut activer ou suspendre une pharmacie';
  end if;
  return new;
end $$;
drop trigger if exists dp_pharmacies_guard on public.dp_pharmacies;
create trigger dp_pharmacies_guard before update on public.dp_pharmacies
  for each row execute function public.dp_pharmacy_guard();

-- Un dossier ne change pas de pharmacie (sauf super admin) : évite qu'un partage permette de se l'approprier.
create or replace function public.dp_patient_defaults() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    new.num := 'DP-' || to_char(now(), 'YYYY') || '-' || lpad(nextval('dp_patient_num_seq')::text, 6, '0');
  else
    new.num := old.num;
    if new.pharmacy_id is distinct from old.pharmacy_id and auth.uid() is not null and not public.dp_is_super_admin() then
      raise exception 'Un dossier ne peut pas changer de pharmacie';
    end if;
  end if;
  new.updated_at := now();
  return new;
end $$;

-- Activer / suspendre avec motif et trace
create or replace function public.dp_set_pharmacy_status(p_pharmacy uuid, p_active boolean, p_motif text default '')
returns void language plpgsql security definer set search_path = public as $$
begin
  if not public.dp_is_super_admin() then raise exception 'Action réservée au super admin'; end if;
  if p_active is null then raise exception 'Statut manquant'; end if;
  if not p_active and btrim(coalesce(p_motif,'')) = '' then raise exception 'Le motif de la suspension est obligatoire'; end if;
  update dp_pharmacies set active = p_active where id = p_pharmacy and active is distinct from p_active;
  if found then
    insert into dp_pharmacy_status_log(pharmacy_id, active, motif) values (p_pharmacy, p_active, btrim(coalesce(p_motif,'')));
  end if;
end $$;

-- ---------- Règles RLS ----------
-- Le personnel voit la liste des pharmacies (partage) ; le patient seulement la sienne.
drop policy if exists ph_select on public.dp_pharmacies;
create policy ph_select on public.dp_pharmacies for select to authenticated
  using ((select public.dp_is_staff()) or public.dp_is_own_pharmacy(id));

drop policy if exists pt_insert on public.dp_patients;
create policy pt_insert on public.dp_patients for insert to authenticated
  with check (public.dp_ph_active(pharmacy_id) and (public.dp_is_member(pharmacy_id) or public.dp_is_super_admin()));
drop policy if exists pt_delete on public.dp_patients;
create policy pt_delete on public.dp_patients for delete to authenticated
  using (public.dp_ph_active(pharmacy_id) and public.dp_is_manager(pharmacy_id));

drop policy if exists sh_insert on public.dp_patient_shares;
create policy sh_insert on public.dp_patient_shares for insert to authenticated with check (
  public.dp_ph_active(from_pharmacy) and public.dp_is_manager(from_pharmacy)
  and exists(select 1 from dp_patients p where p.id = patient_id and p.pharmacy_id = from_pharmacy));

-- Client patient : lecture de son dossier, de ses constantes et de ses images uniquement.
-- Alertes internes, commentaires, partages et journal restent réservés aux pharmacies.
drop policy if exists pt_select_own on public.dp_patients;
create policy pt_select_own on public.dp_patients for select to authenticated using (public.dp_is_own_patient(id));
drop policy if exists vi_select_own on public.dp_vitals;
create policy vi_select_own on public.dp_vitals for select to authenticated using (public.dp_is_own_patient(patient_id));
drop policy if exists im_select_own on public.dp_patient_images;
create policy im_select_own on public.dp_patient_images for select to authenticated using (public.dp_is_own_patient(patient_id));

-- Comptes patients : créés et supprimés par la fonction serveur seulement.
drop policy if exists pa_select on public.dp_patient_accounts;
create policy pa_select on public.dp_patient_accounts for select to authenticated
  using (user_id = auth.uid() or public.dp_can_read_patient(patient_id));

drop policy if exists sl_select on public.dp_pharmacy_status_log;
create policy sl_select on public.dp_pharmacy_status_log for select to authenticated
  using (public.dp_is_super_admin() or public.dp_is_member(pharmacy_id));

-- ---------- Droits ----------
revoke all on public.dp_patient_accounts, public.dp_pharmacy_status_log from anon, authenticated;
grant select on public.dp_patient_accounts, public.dp_pharmacy_status_log to authenticated;
revoke execute on function public.dp_ph_active(uuid), public.dp_is_staff(), public.dp_is_own_patient(uuid),
  public.dp_is_own_pharmacy(uuid), public.dp_set_pharmacy_status(uuid, boolean, text) from public, anon;
grant execute on function public.dp_ph_active(uuid), public.dp_is_staff(), public.dp_is_own_patient(uuid),
  public.dp_is_own_pharmacy(uuid), public.dp_set_pharmacy_status(uuid, boolean, text) to authenticated;
revoke execute on function public.dp_pharmacy_guard() from public, anon, authenticated;
