-- DOCPHARMA : groupe sanguin du patient (système ABO et rhésus). Vide (null) = non renseigné.
alter table public.dp_patients
  add column if not exists groupe_sanguin text
  constraint dp_patients_groupe_sanguin_check check (groupe_sanguin in ('A+','A-','B+','B-','AB+','AB-','O+','O-'));
