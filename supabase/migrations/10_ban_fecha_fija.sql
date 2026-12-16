-- Bitty · migración 010: bloquear con una fecha lejana fija en vez de 'infinity'
-- 'infinity' no lo leen bien ni el panel ni GoTrue/Supabase al listar usuarios. Misma lógica y mismos permisos que la 009.
-- Idempotente: reemplaza la función y convierte los bloqueos 'infinity' que existan.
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
  update auth.users set banned_until = case when ban then '2999-12-31 00:00:00+00'::timestamptz else null end where id = target;
  if ban then
    delete from auth.sessions where user_id = target;
  end if;
  perform admin_private.write_log(act, target, 'ok');
  return 'ok';
end;
$$;
revoke all on function public.admin_set_ban(uuid, boolean, text) from public, anon;
grant execute on function public.admin_set_ban(uuid, boolean, text) to authenticated;

update auth.users set banned_until = '2999-12-31 00:00:00+00' where banned_until = 'infinity';
