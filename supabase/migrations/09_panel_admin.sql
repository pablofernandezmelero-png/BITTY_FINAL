-- Bitty · migración 009: panel de administración (ver, bloquear y borrar usuarios)
-- ADITIVA: crea un esquema privado (admin_private) y 6 funciones RPC. No modifica datos existentes.
--
-- Seguridad (todo se decide en la base de datos; la página /admin no guarda ningún secreto):
--   1. Los datos del panel (admins, clave, registro) viven en el esquema admin_private: sin permisos
--      para anon ni authenticated y fuera de la API REST. Solo las funciones SECURITY DEFINER lo leen.
--   2. Solo un admin con sesión AAL2 (2FA obligatorio, sin excepción) puede llamar a las funciones.
--   3. Bloquear y borrar exigen además una "clave de confirmación" propia, guardada con bcrypt.
--      5 fallos seguidos la bloquean 15 minutos (el contador se guarda: las funciones devuelven un
--      texto en vez de lanzar error, porque un error revertiría el contador).
--   4. Nadie puede bloquear ni borrar a un admin ni a sí mismo.
--   5. Cada acción (y cada intento fallido) queda en admin_private.log.
-- Los admins se dan de alta pidiendo un enlace de confirmación desde el SQL Editor (no se guardan correos en el repo):
--   select admin_private.request_admin('CORREO_DEL_ADMIN');   -- devuelve el enlace de un solo uso; el usuario lo confirma en /admin/#confirm=TOKEN

create extension if not exists pgcrypto with schema extensions;

create schema if not exists admin_private;
revoke all on schema admin_private from public, anon, authenticated;

create table if not exists admin_private.admins (
  user_id uuid primary key references auth.users (id) on delete cascade
);
create table if not exists admin_private.secret (
  id boolean primary key default true check (id),          -- una sola fila
  hash text not null,
  failed int not null default 0,
  locked_until timestamptz
);
create table if not exists admin_private.log (
  id bigserial primary key,
  at timestamptz not null default now(),
  admin_id uuid,
  action text not null,
  target_email text,
  result text not null
);
alter table admin_private.admins enable row level security;
alter table admin_private.secret enable row level security;
alter table admin_private.log enable row level security;
revoke all on all tables in schema admin_private from public, anon, authenticated;
revoke all on all sequences in schema admin_private from public, anon, authenticated;

-- ¿Quien llama es admin con 2FA completado? (AAL2 estricto: sin 2FA no hay panel)
create or replace function public.is_admin()
returns boolean
language sql
stable
security definer
set search_path = ''
as $$
  select coalesce(auth.jwt() ->> 'aal', 'aal1') = 'aal2'
     and exists (select 1 from admin_private.admins where user_id = auth.uid());
$$;
revoke all on function public.is_admin() from public, anon;
grant execute on function public.is_admin() to authenticated;

-- Comprueba la clave de confirmación. Devuelve 'ok' | 'bad_key' | 'locked' | 'no_key'.
create or replace function admin_private.check_key(k text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare s admin_private.secret;
begin
  select * into s from admin_private.secret where id;
  if not found then return 'no_key'; end if;
  if s.locked_until is not null and s.locked_until > now() then return 'locked'; end if;
  if k is not null and s.hash = extensions.crypt(k, s.hash) then
    update admin_private.secret set failed = 0, locked_until = null where id;
    return 'ok';
  end if;
  update admin_private.secret
     set failed = case when failed + 1 >= 5 then 0 else failed + 1 end,
         locked_until = case when failed + 1 >= 5 then now() + interval '15 minutes' else locked_until end
   where id;
  return 'bad_key';
end;
$$;
revoke all on function admin_private.check_key(text) from public, anon, authenticated;

create or replace function admin_private.write_log(act text, target uuid, res text)
returns void
language sql
security definer
set search_path = ''
as $$
  insert into admin_private.log (admin_id, action, target_email, result)
  values (auth.uid(), act, (select email::text from auth.users where id = target), res);
$$;
revoke all on function admin_private.write_log(text, uuid, text) from public, anon, authenticated;

-- Crear o cambiar la clave de confirmación (mínimo 12 caracteres). Devuelve 'ok' | 'weak' | 'bad_key' | 'locked'.
create or replace function public.admin_set_key(old_key text, new_key text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare r text;
begin
  if not public.is_admin() then
    raise exception 'not_admin' using errcode = '42501';
  end if;
  if new_key is null or length(new_key) < 12 then return 'weak'; end if;
  if exists (select 1 from admin_private.secret) then
    r := admin_private.check_key(old_key);
    if r <> 'ok' then
      perform admin_private.write_log('cambiar_clave', null, r);
      return r;
    end if;
  end if;
  insert into admin_private.secret (id, hash) values (true, extensions.crypt(new_key, extensions.gen_salt('bf', 12)))
  on conflict (id) do update set hash = excluded.hash, failed = 0, locked_until = null;
  perform admin_private.write_log('cambiar_clave', null, 'ok');
  return 'ok';
end;
$$;
revoke all on function public.admin_set_key(text, text) from public, anon;
grant execute on function public.admin_set_key(text, text) to authenticated;

create or replace function public.admin_list_users()
returns table (id uuid, email text, created_at timestamptz, confirmed_at timestamptz,
               last_sign_in_at timestamptz, banned_until timestamptz, is_admin boolean)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'not_admin' using errcode = '42501';
  end if;
  return query
    select u.id, u.email::text, u.created_at, u.email_confirmed_at, u.last_sign_in_at, u.banned_until,
           exists (select 1 from admin_private.admins a where a.user_id = u.id)
    from auth.users u
    order by u.created_at desc;
end;
$$;
revoke all on function public.admin_list_users() from public, anon;
grant execute on function public.admin_list_users() to authenticated;

-- Bloquear / desbloquear. Devuelve 'ok' | 'bad_key' | 'locked' | 'no_key' | 'forbidden'.
-- shortcut: el token de acceso ya emitido sigue valiendo hasta que caduca (≤1 h); la sesión y su renovación se cortan al momento.
create or replace function public.admin_set_ban(target uuid, ban boolean, key text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare r text; act text := case when ban then 'bloquear' else 'desbloquear' end;
begin
  if not public.is_admin() then
    raise exception 'not_admin' using errcode = '42501';
  end if;
  if target is null or target = auth.uid() or exists (select 1 from admin_private.admins where user_id = target) then
    perform admin_private.write_log(act, target, 'forbidden');
    return 'forbidden';
  end if;
  r := admin_private.check_key(key);
  if r <> 'ok' then
    perform admin_private.write_log(act, target, r);
    return r;
  end if;
  update auth.users set banned_until = case when ban then 'infinity'::timestamptz else null end where id = target;
  if ban then
    delete from auth.sessions where user_id = target;
  end if;
  perform admin_private.write_log(act, target, 'ok');
  return 'ok';
end;
$$;
revoke all on function public.admin_set_ban(uuid, boolean, text) from public, anon;
grant execute on function public.admin_set_ban(uuid, boolean, text) to authenticated;

-- Borrar para siempre. La cascada elimina progress, profiles, stats, xp_events y question_history del usuario.
create or replace function public.admin_delete_user(target uuid, key text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare r text;
begin
  if not public.is_admin() then
    raise exception 'not_admin' using errcode = '42501';
  end if;
  if target is null or target = auth.uid() or exists (select 1 from admin_private.admins where user_id = target) then
    perform admin_private.write_log('borrar', target, 'forbidden');
    return 'forbidden';
  end if;
  r := admin_private.check_key(key);
  if r <> 'ok' then
    perform admin_private.write_log('borrar', target, r);
    return r;
  end if;
  perform admin_private.write_log('borrar', target, 'ok');   -- antes de borrar: guarda el correo
  delete from auth.users where id = target;
  return 'ok';
end;
$$;
revoke all on function public.admin_delete_user(uuid, text) from public, anon;
grant execute on function public.admin_delete_user(uuid, text) to authenticated;

create or replace function public.admin_audit()
returns table (at timestamptz, action text, target_email text, result text)
language plpgsql
stable
security definer
set search_path = ''
as $$
begin
  if not public.is_admin() then
    raise exception 'not_admin' using errcode = '42501';
  end if;
  return query select l.at, l.action, l.target_email, l.result from admin_private.log l order by l.id desc limit 30;
end;
$$;
revoke all on function public.admin_audit() from public, anon;
grant execute on function public.admin_audit() to authenticated;

-- ===== Alta de administradores con confirmación por correo =====
-- Nadie es admin hasta que el propietario lo pide (request_admin, solo desde el SQL Editor) y el
-- usuario lo confirma con un enlace de un solo uso (caduca en 1 h) estando dentro con contraseña + 2FA.
-- En la base solo se guarda el hash del enlace; el enlace solo vale para la cuenta a la que se emitió.
create table if not exists admin_private.pending (
  user_id uuid primary key references auth.users (id) on delete cascade,
  token_hash text not null,
  expires_at timestamptz not null
);
alter table admin_private.pending enable row level security;
revoke all on admin_private.pending from public, anon, authenticated;

-- Devuelve el token en claro UNA vez (para mandarlo por correo). Sin permisos para ningún rol de la API.
create or replace function admin_private.request_admin(target_email text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare uid uuid; tok text;
begin
  select id into uid from auth.users where lower(email) = lower(target_email);
  if uid is null then raise exception 'user_not_found'; end if;
  tok := encode(extensions.gen_random_bytes(32), 'hex');
  insert into admin_private.pending (user_id, token_hash, expires_at)
  values (uid, encode(extensions.digest(tok, 'sha256'), 'hex'), now() + interval '1 hour')
  on conflict (user_id) do update set token_hash = excluded.token_hash, expires_at = excluded.expires_at;
  return tok;
end;
$$;
revoke all on function admin_private.request_admin(text) from public, anon, authenticated;

-- Confirmar el alta. Devuelve 'ok' | 'invalid'. Exige sesión AAL2 (2FA hecho) de la cuenta a la que se emitió.
create or replace function public.admin_confirm(token text)
returns text
language plpgsql
security definer
set search_path = ''
as $$
declare p admin_private.pending;
begin
  if auth.uid() is null or coalesce(auth.jwt() ->> 'aal', 'aal1') <> 'aal2' then
    raise exception 'mfa_required' using errcode = '42501';
  end if;
  select * into p from admin_private.pending where user_id = auth.uid();
  if not found or p.expires_at < now()
     or token is null or p.token_hash <> encode(extensions.digest(token, 'sha256'), 'hex') then
    perform admin_private.write_log('confirmar_admin', null, 'invalid');
    return 'invalid';
  end if;
  insert into admin_private.admins (user_id) values (auth.uid()) on conflict do nothing;
  delete from admin_private.pending where user_id = auth.uid();
  perform admin_private.write_log('confirmar_admin', null, 'ok');
  return 'ok';
end;
$$;
revoke all on function public.admin_confirm(text) from public, anon;
grant execute on function public.admin_confirm(text) to authenticated;
