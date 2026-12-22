-- DOCPHARMA : la messagerie est conservée 3 mois, puis effacée définitivement (texte, fichiers, images, vocaux).
--
-- L'effacement est fait par la fonction « dp-msg-purge », appelée à chaque ouverture de l'application, par n'importe
-- quel compte, pour toutes les pharmacies. Les fichiers partent d'abord, par l'API de stockage (effacer leur ligne
-- en SQL laisserait le fichier en place) ; un message n'est effacé qu'une fois ses fichiers partis.

create index if not exists dp_messages_at_idx on public.dp_messages(at);

-- Fichiers à effacer : ceux dont tous les messages ont plus de 3 mois, et ceux jamais envoyés depuis un jour.
create or replace function public.dp_msg_purge_files() returns setof text
language sql stable security definer set search_path = public as $$
  select o.name from storage.objects o where o.bucket_id = 'dp-msg-files' and o.created_at < now() - interval '1 day'
    and not exists(select 1 from dp_messages m where m.files @> jsonb_build_array(jsonb_build_object('path', o.name))
      and m.at >= now() - interval '3 months')
  order by o.created_at limit 500;
$$;

create or replace function public.dp_msg_purge() returns int
language plpgsql security definer set search_path = public as $$
declare n int;
begin
  delete from dp_messages m where m.at < now() - interval '3 months'
    and not exists(select 1 from jsonb_array_elements(m.files) f
      join storage.objects o on o.bucket_id = 'dp-msg-files' and o.name = f->>'path');
  get diagnostics n = row_count;
  delete from dp_threads t where t.last_at < now() - interval '3 months'
    and not exists(select 1 from dp_messages m where m.thread_id = t.id);
  return n;
end $$;

revoke execute on function public.dp_msg_purge_files(), public.dp_msg_purge() from public, anon, authenticated;
grant execute on function public.dp_msg_purge_files(), public.dp_msg_purge() to service_role;
