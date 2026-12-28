-- DOCPHARMA : adresse détaillée et date de naissance estimée d'après l'âge
-- L'ancienne colonne « adresse » (texte libre) est conservée : elle devient la précision (rue, villa, repère).
alter table public.dp_patients
  add column if not exists region text not null default '',
  add column if not exists departement text not null default '',
  add column if not exists commune text not null default '',
  add column if not exists quartier text not null default '',
  add column if not exists dob_estimee boolean not null default false;
