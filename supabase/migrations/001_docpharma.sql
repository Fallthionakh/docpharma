-- DOCPHARMA : schéma, fonctions d'accès et règles RLS
create extension if not exists pgcrypto;

-- ---------- Tables ----------
create table public.dp_pharmacies (
  id uuid primary key default gen_random_uuid(),
  name text not null check (length(trim(name)) > 0),
  city text default '',
  tel text default '',
  thresholds jsonb,
  recontrole int not null default 30,
  created_at timestamptz not null default now()
);

create table public.dp_profiles (
  id uuid primary key references auth.users(id) on delete cascade,
  full_name text not null default '',
  email text not null default '',
  must_change_password boolean not null default false,
  created_at timestamptz not null default now()
);

create table public.dp_super_admins (
  user_id uuid primary key references auth.users(id) on delete cascade
);

create table public.dp_pharmacy_members (
  user_id uuid not null references auth.users(id) on delete cascade,
  pharmacy_id uuid not null references public.dp_pharmacies(id) on delete cascade,
  role text not null check (role in ('pharmacien','assistant')),
  created_at timestamptz not null default now(),
  primary key (user_id, pharmacy_id)
);

create sequence public.dp_patient_num_seq;

create table public.dp_patients (
  id uuid primary key default gen_random_uuid(),
  pharmacy_id uuid not null references public.dp_pharmacies(id) on delete restrict,
  num text unique,
  nom text not null,
  prenom text not null,
  sexe text not null check (sexe in ('F','M')),
  dob date,
  age int check (age between 0 and 120),
  tel text default '',
  urg_nom text default '',
  urg_lien text default '',
  urg_tel text default '',
  presc text default '',
  struct text default '',
  visite date default current_date,
  terr jsonb not null default '{}'::jsonb,
  autre text default '',
  allergies jsonb not null default '[]'::jsonb,
  photo_path text,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now(),
  updated_at timestamptz not null default now()
);

create table public.dp_patient_images (
  id uuid primary key default gen_random_uuid(),
  patient_id uuid not null references public.dp_patients(id) on delete cascade,
  path text not null,
  label text default '',
  by_name text default '',
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);

create table public.dp_vitals (
  id uuid primary key default gen_random_uuid(),
  patient_id uuid not null references public.dp_patients(id) on delete cascade,
  taken_at timestamptz not null default now(),
  poids numeric, taille numeric, sys int, dia int, pouls int,
  gly numeric, ctx text default 'jeun', temp numeric, notes text default '',
  by_name text default '',
  created_by uuid default auth.uid()
);

create table public.dp_alerts (
  id uuid primary key default gen_random_uuid(),
  patient_id uuid not null references public.dp_patients(id) on delete cascade,
  vital_id uuid references public.dp_vitals(id) on delete cascade,
  created_at timestamptz not null default now(),
  type text not null, level int not null check (level between 0 and 3),
  value text default '', msg text default '',
  status text not null default 'nouvelle' check (status in ('nouvelle','vue','traitée')),
  comment text default '',
  handled_by uuid
);

create table public.dp_patient_shares (
  id uuid primary key default gen_random_uuid(),
  patient_id uuid not null references public.dp_patients(id) on delete cascade,
  from_pharmacy uuid not null references public.dp_pharmacies(id) on delete cascade,
  to_pharmacy uuid not null references public.dp_pharmacies(id) on delete cascade,
  motif text not null default '',
  access text not null default 'r' check (access in ('r','rw')),
  expires date,
  revoked boolean not null default false,
  created_by uuid default auth.uid(),
  created_at timestamptz not null default now()
);

create table public.dp_audit_log (
  id bigserial primary key,
  patient_id uuid references public.dp_patients(id) on delete cascade,
  at timestamptz not null default now(),
  user_id uuid default auth.uid(),
  user_name text default '',
  pharmacy_name text default '',
  action text not null
);

create index on public.dp_patients(pharmacy_id);
create index on public.dp_vitals(patient_id, taken_at);
create index on public.dp_alerts(patient_id, status);
create index on public.dp_patient_shares(to_pharmacy) where not revoked;
create index on public.dp_patient_images(patient_id);
create index on public.dp_audit_log(patient_id);

-- ---------- Fonctions d'accès (SECURITY DEFINER pour éviter la récursion RLS) ----------
create or replace function public.dp_is_super_admin() returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from dp_super_admins where user_id = auth.uid());
$$;

create or replace function public.dp_is_member(ph uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select exists(select 1 from dp_pharmacy_members where user_id = auth.uid() and pharmacy_id = ph);
$$;

create or replace function public.dp_is_manager(ph uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.dp_is_super_admin() or exists(select 1 from dp_pharmacy_members where user_id = auth.uid() and pharmacy_id = ph and role = 'pharmacien');
$$;

create or replace function public.dp_can_read_patient(pid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.dp_is_super_admin()
    or exists(select 1 from dp_patients p where p.id = pid and public.dp_is_member(p.pharmacy_id))
    or exists(select 1 from dp_patient_shares s where s.patient_id = pid and not s.revoked
              and (s.expires is null or s.expires >= current_date) and public.dp_is_member(s.to_pharmacy));
$$;

create or replace function public.dp_can_write_patient(pid uuid) returns boolean
language sql stable security definer set search_path = public as $$
  select public.dp_is_super_admin()
    or exists(select 1 from dp_patients p where p.id = pid and public.dp_is_member(p.pharmacy_id))
    or exists(select 1 from dp_patient_shares s where s.patient_id = pid and not s.revoked and s.access = 'rw'
              and (s.expires is null or s.expires >= current_date) and public.dp_is_member(s.to_pharmacy));
$$;

-- ---------- Déclencheurs ----------
create or replace function public.dp_patient_defaults() returns trigger
language plpgsql security definer set search_path = public as $$
begin
  if tg_op = 'INSERT' then
    new.num := 'DP-' || to_char(now(), 'YYYY') || '-' || lpad(nextval('dp_patient_num_seq')::text, 6, '0');
  end if;
  new.updated_at := now();
  return new;
end $$;
create trigger dp_patients_defaults before insert or update on public.dp_patients
  for each row execute function public.dp_patient_defaults();

-- ---------- RLS ----------
alter table public.dp_pharmacies enable row level security;
alter table public.dp_profiles enable row level security;
alter table public.dp_super_admins enable row level security;
alter table public.dp_pharmacy_members enable row level security;
alter table public.dp_patients enable row level security;
alter table public.dp_patient_images enable row level security;
alter table public.dp_vitals enable row level security;
alter table public.dp_alerts enable row level security;
alter table public.dp_patient_shares enable row level security;
alter table public.dp_audit_log enable row level security;

-- Pharmacies : tout compte connecté voit la liste (pour choisir à qui partager) ; seul le super admin crée ou supprime ; le titulaire modifie la sienne.
create policy ph_select on public.dp_pharmacies for select to authenticated using (true);
create policy ph_insert on public.dp_pharmacies for insert to authenticated with check (public.dp_is_super_admin());
create policy ph_update on public.dp_pharmacies for update to authenticated using (public.dp_is_manager(id)) with check (public.dp_is_manager(id));
create policy ph_delete on public.dp_pharmacies for delete to authenticated using (public.dp_is_super_admin());

-- Profils : chacun voit le sien, ceux de ses collègues ; le super admin voit tout.
create policy pr_select on public.dp_profiles for select to authenticated using (
  id = auth.uid() or public.dp_is_super_admin()
  or exists(select 1 from dp_pharmacy_members m where m.user_id = dp_profiles.id and public.dp_is_member(m.pharmacy_id)));
create policy pr_update on public.dp_profiles for update to authenticated using (id = auth.uid() or public.dp_is_super_admin());

create policy sa_select on public.dp_super_admins for select to authenticated using (user_id = auth.uid() or public.dp_is_super_admin());

-- Membres : lecture par les membres de la pharmacie ; gestion par le titulaire ou le super admin.
create policy pm_select on public.dp_pharmacy_members for select to authenticated using (user_id = auth.uid() or public.dp_is_member(pharmacy_id) or public.dp_is_super_admin());
create policy pm_insert on public.dp_pharmacy_members for insert to authenticated with check (public.dp_is_manager(pharmacy_id));
create policy pm_update on public.dp_pharmacy_members for update to authenticated using (public.dp_is_manager(pharmacy_id));
create policy pm_delete on public.dp_pharmacy_members for delete to authenticated using (public.dp_is_manager(pharmacy_id) and user_id <> auth.uid());

-- Patients
create policy pt_select on public.dp_patients for select to authenticated using (public.dp_is_member(pharmacy_id) or public.dp_can_read_patient(id));
create policy pt_insert on public.dp_patients for insert to authenticated with check (public.dp_is_member(pharmacy_id) or public.dp_is_super_admin());
create policy pt_update on public.dp_patients for update to authenticated using (public.dp_can_write_patient(id)) with check (public.dp_can_write_patient(id));
create policy pt_delete on public.dp_patients for delete to authenticated using (public.dp_is_manager(pharmacy_id));

-- Données rattachées à un patient
create policy im_select on public.dp_patient_images for select to authenticated using (public.dp_can_read_patient(patient_id));
create policy im_write on public.dp_patient_images for insert to authenticated with check (public.dp_can_write_patient(patient_id));
create policy im_update on public.dp_patient_images for update to authenticated using (public.dp_can_write_patient(patient_id));
create policy im_delete on public.dp_patient_images for delete to authenticated using (public.dp_can_write_patient(patient_id));

create policy vi_select on public.dp_vitals for select to authenticated using (public.dp_can_read_patient(patient_id));
create policy vi_insert on public.dp_vitals for insert to authenticated with check (public.dp_can_write_patient(patient_id));

create policy al_select on public.dp_alerts for select to authenticated using (public.dp_can_read_patient(patient_id));
create policy al_insert on public.dp_alerts for insert to authenticated with check (public.dp_can_write_patient(patient_id));
create policy al_update on public.dp_alerts for update to authenticated using (public.dp_can_write_patient(patient_id));

create policy sh_select on public.dp_patient_shares for select to authenticated using (public.dp_is_member(from_pharmacy) or public.dp_is_member(to_pharmacy) or public.dp_is_super_admin());
create policy sh_insert on public.dp_patient_shares for insert to authenticated with check (
  public.dp_is_manager(from_pharmacy) and exists(select 1 from dp_patients p where p.id = patient_id and p.pharmacy_id = from_pharmacy));
create policy sh_update on public.dp_patient_shares for update to authenticated using (public.dp_is_manager(from_pharmacy));

create policy lg_select on public.dp_audit_log for select to authenticated using (public.dp_can_read_patient(patient_id));
create policy lg_insert on public.dp_audit_log for insert to authenticated with check (public.dp_can_read_patient(patient_id) and user_id = auth.uid());

-- ---------- Stockage des photos (privé) ----------
insert into storage.buckets (id, name, public) values ('dp-patient-files', 'dp-patient-files', false)
  on conflict (id) do nothing;

create or replace function public.dp_file_access(obj_name text, want_write boolean) returns boolean
language plpgsql stable security definer set search_path = public as $$
declare f text := (storage.foldername(obj_name))[1];
begin
  if f is null or f !~ '^[0-9a-fA-F-]{36}$' then return false; end if;
  if want_write then return public.dp_can_write_patient(f::uuid); end if;
  return public.dp_can_read_patient(f::uuid);
end $$;
revoke execute on function public.dp_file_access(text, boolean) from public, anon;
grant execute on function public.dp_file_access(text, boolean) to authenticated;

create policy dp_pf_select on storage.objects for select to authenticated
  using (bucket_id = 'dp-patient-files' and public.dp_file_access(name, false));
create policy dp_pf_insert on storage.objects for insert to authenticated
  with check (bucket_id = 'dp-patient-files' and public.dp_file_access(name, true));
create policy dp_pf_delete on storage.objects for delete to authenticated
  using (bucket_id = 'dp-patient-files' and public.dp_file_access(name, true));

-- Fonctions accessibles aux seuls comptes connectés
revoke execute on function public.dp_is_super_admin(), public.dp_is_member(uuid), public.dp_is_manager(uuid),
  public.dp_can_read_patient(uuid), public.dp_can_write_patient(uuid) from public, anon;
grant execute on function public.dp_is_super_admin(), public.dp_is_member(uuid), public.dp_is_manager(uuid),
  public.dp_can_read_patient(uuid), public.dp_can_write_patient(uuid) to authenticated;

-- Recherche d'un compte par email : réservée à la fonction serveur (service_role)
create or replace function public.dp_user_id_by_email(p_email text) returns uuid
language sql stable security definer set search_path = public, auth as $$
  select id from auth.users where lower(email) = lower(p_email) limit 1;
$$;
revoke execute on function public.dp_user_id_by_email(text) from public, anon, authenticated;
grant execute on function public.dp_user_id_by_email(text) to service_role;
revoke execute on function public.dp_patient_defaults() from public, anon, authenticated;
