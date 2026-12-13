-- Kipo Créditos — F1: bucket privado `lending-kyc` para los documentos de
-- identidad de los clientes (docs/creditos/PLAN.md, secciones 4.2 y 7.2 #10).
--
--   * Bucket PRIVADO (public = false): nada se sirve por URL pública; la app
--     lee con URLs firmadas de corta vida (createSignedUrl) y sube con URLs
--     firmadas de subida (createSignedUploadUrl).
--   * Límite de 10 MB por archivo y solo JPG / PNG / WEBP / PDF.
--   * Ruta obligatoria: {org_id}/{client_id}/{archivo}. Las políticas de
--     storage.objects miran el PRIMER segmento (org_id) y el rol del miembro:
--       - leer (y por tanto firmar URLs de lectura): owner/admin/officer de
--         esa organización (cajero y auditor no ven los documentos de identidad).
--       - subir: owner/admin/officer de esa organización, con sesión aal2 si la
--         organización exige MFA, y solo bajo un cliente que exista en ella.
--       - sin UPDATE ni DELETE para nadie desde la API (los archivos no se
--         sobrescriben ni se borran desde la app).
--   * Las políticas consultan lending.members / lending.organizations /
--     lending.clients directamente (authenticated ya tiene SELECT filtrado por
--     RLS) para no abrir funciones de `lending` a la API.
--
-- Se aplica a mano en el SQL Editor de Supabase. Idempotente.

insert into storage.buckets (id, name, public, file_size_limit, allowed_mime_types)
values (
  'lending-kyc', 'lending-kyc', false, 10485760,
  array['image/jpeg', 'image/png', 'image/webp', 'application/pdf']
)
on conflict (id) do update
  set public = false,
      file_size_limit = excluded.file_size_limit,
      allowed_mime_types = excluded.allowed_mime_types;

drop policy if exists lending_kyc_select on storage.objects;
create policy lending_kyc_select on storage.objects
  for select to authenticated
  using (
    bucket_id = 'lending-kyc'
    and exists (
      select 1 from lending.members m
      where m.org_id::text = (storage.foldername(name))[1]
        and m.auth_user_id = auth.uid()
        and m.status = 'active'
        and m.role in ('owner', 'admin', 'officer')
    )
  );

drop policy if exists lending_kyc_insert on storage.objects;
create policy lending_kyc_insert on storage.objects
  for insert to authenticated
  with check (
    bucket_id = 'lending-kyc'
    and array_length(storage.foldername(name), 1) = 2
    and exists (
      select 1 from lending.members m
      where m.org_id::text = (storage.foldername(name))[1]
        and m.auth_user_id = auth.uid()
        and m.status = 'active'
        and m.role in ('owner', 'admin', 'officer')
    )
    and exists (
      select 1 from lending.clients c
      where c.org_id::text = (storage.foldername(name))[1]
        and c.id::text = (storage.foldername(name))[2]
    )
    and (
      coalesce((
        select (o.settings ->> 'require_mfa')::boolean
        from lending.organizations o
        where o.id::text = (storage.foldername(name))[1]
      ), true) = false
      or coalesce(auth.jwt() ->> 'aal', '') = 'aal2'
    )
  );
