// Panel de administración (migración 09) en PostgreSQL real embebido (PGlite):
// sin admins nadie entra; alta solo con enlace de un solo uso + AAL2; clave de confirmación con bloqueo por fallos;
// bloquear/borrar; un admin no puede actuar sobre otro admin ni sobre sí mismo; registro de acciones; esquema privado cerrado.
const { PGlite } = require("@electric-sql/pglite");
const { pgcrypto } = require("@electric-sql/pglite/contrib/pgcrypto");
const fs = require("fs"), path = require("path");
const dir = path.join(__dirname, "..", "supabase", "migrations");
let fails = 0, n = 0;
const ok = (c, m) => { n++; if (!c) { fails++; console.log("  FALLA: " + m); } };
const U = i => "00000000-0000-4000-8000-" + String(i).padStart(12, "0");

(async () => {
  const db = new PGlite({ extensions: { pgcrypto } });
  await db.exec(`
    create role anon nologin; create role authenticated nologin; create role service_role nologin;
    create schema auth; create schema extensions; create extension pgcrypto with schema extensions;
    create table auth.users (id uuid primary key, email text, created_at timestamptz default now(), email_confirmed_at timestamptz, last_sign_in_at timestamptz, banned_until timestamptz);
    create table auth.sessions (id uuid primary key default gen_random_uuid(), user_id uuid not null);
    create table auth.mfa_factors (id uuid primary key default gen_random_uuid(), user_id uuid not null, factor_type text not null, status text not null);
    create function auth.uid() returns uuid language sql stable as $$ select nullif(current_setting('request.jwt.claim.sub', true), '')::uuid $$;
    create function auth.jwt() returns jsonb language sql stable as $$ select coalesce(nullif(current_setting('request.jwt.claims', true), ''), '{}')::jsonb $$;
    grant usage on schema auth to anon, authenticated;
    grant usage on schema public to anon, authenticated, service_role;
    alter default privileges in schema public grant all on tables to anon, authenticated, service_role;
    alter default privileges in schema public grant all on functions to anon, authenticated, service_role;`);
  for (const f of fs.readdirSync(dir).filter(f => f.endsWith(".sql")).sort()) await db.exec(fs.readFileSync(path.join(dir, f), "utf8"));
  await db.exec(`insert into auth.users (id, email, email_confirmed_at) values
    ('${U(1)}','admin@x.test', now()), ('${U(2)}','otro@x.test', now()), ('${U(3)}','pendiente@x.test', null), ('${U(4)}','admin2@x.test', now());
    insert into auth.sessions (user_id) values ('${U(2)}'), ('${U(2)}');`);
  const as = async (role, uid, aal, sql, params) => {
    await db.exec(`reset role; select set_config('request.jwt.claim.sub','${uid || ""}',false); select set_config('request.jwt.claims','{"sub":"${uid || ""}","aal":"${aal || "aal1"}"}',false); set role ${role};`);
    try { return { r: (await db.query(sql, params)).rows }; } catch (e) { return { e: e.message || String(e) }; } finally { await db.exec("reset role;"); }
  };
  const val = r => r.r && Object.values(r.r[0])[0];

  // 1) sin admins, nadie entra (ni con AAL2)
  let r = await as("authenticated", U(1), "aal2", "select * from public.admin_list_users()");
  ok(r.e && /not_admin/.test(r.e), "sin admins dados de alta, nadie puede listar usuarios");
  ok(val(await as("authenticated", U(1), "aal2", "select public.is_admin()")) === false, "is_admin() es false para todos al inicio");
  r = await as("anon", null, "aal1", "select public.admin_list_users()");
  ok(r.e && /permission denied/.test(r.e), "anon no puede ejecutar las funciones del panel");

  // 2) esquema privado cerrado a la API
  for (const t of ["admins", "secret", "log", "pending"]) {
    r = await as("authenticated", U(1), "aal2", `select * from admin_private.${t}`);
    ok(r.e && /permission denied/.test(r.e), `authenticated no puede leer admin_private.${t}`);
  }
  r = await as("authenticated", U(1), "aal2", "select admin_private.request_admin('admin@x.test')");
  ok(r.e && /permission denied/.test(r.e), "authenticated no puede pedir un alta de admin (request_admin)");

  // 3) alta con enlace de un solo uso
  const tok = (await db.query("select admin_private.request_admin('admin@x.test') t")).rows[0].t;
  ok(/^[0-9a-f]{64}$/.test(tok), "el enlace de alta tiene 256 bits aleatorios");
  ok(!(await db.query("select 1 from admin_private.pending where token_hash = $1", [tok])).rows.length, "en la base solo se guarda el hash del enlace");
  r = await as("authenticated", U(1), "aal1", "select public.admin_confirm($1)", [tok]);
  ok(r.e && /mfa_required/.test(r.e), "confirmar el alta exige 2FA completado (AAL2)");
  ok(val(await as("authenticated", U(2), "aal2", "select public.admin_confirm($1)", [tok])) === "invalid", "el enlace no vale para otra cuenta");
  ok(val(await as("authenticated", U(1), "aal2", "select public.admin_confirm($1)", ["0".repeat(64)])) === "invalid", "un enlace falso no vale");
  await db.exec("update admin_private.pending set expires_at = now() - interval '1 second'");
  ok(val(await as("authenticated", U(1), "aal2", "select public.admin_confirm($1)", [tok])) === "invalid", "un enlace caducado no vale");
  const tok2 = (await db.query("select admin_private.request_admin('admin@x.test') t")).rows[0].t;
  ok(val(await as("authenticated", U(1), "aal2", "select public.admin_confirm($1)", [tok2])) === "ok", "enlace correcto + AAL2 + cuenta correcta: alta confirmada");
  ok(val(await as("authenticated", U(1), "aal2", "select public.admin_confirm($1)", [tok2])) === "invalid", "el enlace es de un solo uso");
  ok(val(await as("authenticated", U(1), "aal1", "select public.is_admin()")) === false, "un admin sin 2FA completado (AAL1) no es admin");
  ok(val(await as("authenticated", U(2), "aal2", "select public.is_admin()")) === false, "otra cuenta con AAL2 sigue sin ser admin");
  r = await as("authenticated", U(2), "aal2", "select public.admin_set_ban($1, true, 'x')", [U(3)]);
  ok(r.e && /not_admin/.test(r.e), "un no admin no puede bloquear");

  // 4) listado: incluye pendientes de confirmar
  r = await as("authenticated", U(1), "aal2", "select email, confirmed_at is not null as conf from public.admin_list_users()");
  ok(r.r && r.r.length === 4 && r.r.some(x => x.email === "pendiente@x.test" && x.conf === false), "lista a todos, también a los pendientes de confirmar");

  // 5) clave de confirmación
  ok(val(await as("authenticated", U(1), "aal2", "select public.admin_set_ban($1, true, 'abc')", [U(2)])) === "no_key", "sin clave creada no se puede bloquear");
  ok(val(await as("authenticated", U(1), "aal2", "select public.admin_set_key(null, 'corta')")) === "weak", "clave de menos de 12 caracteres rechazada");
  ok(val(await as("authenticated", U(1), "aal2", "select public.admin_set_key(null, 'clave-muy-larga-1')")) === "ok", "se crea la clave de confirmación");
  ok(/^\$2[aby]\$/.test((await db.query("select hash from admin_private.secret")).rows[0].hash), "la clave se guarda con bcrypt");
  ok(val(await as("authenticated", U(1), "aal2", "select public.admin_set_key('mala', 'otra-clave-larga-2')")) === "bad_key", "cambiar la clave exige la actual");

  // 6) bloquear / desbloquear / borrar
  ok(val(await as("authenticated", U(1), "aal2", "select public.admin_set_ban($1, true, 'mala')", [U(2)])) === "bad_key", "clave incorrecta: no bloquea");
  ok((await db.query("select failed from admin_private.secret")).rows[0].failed === 2, "los fallos (el del cambio de clave y este) quedan contados (no se revierte)");
  ok(val(await as("authenticated", U(1), "aal2", "select public.admin_set_ban($1, true, 'clave-muy-larga-1')", [U(2)])) === "ok", "clave correcta: bloquea");
  ok((await db.query("select banned_until > now() as b from auth.users where id=$1", [U(2)])).rows[0].b === true, "el usuario queda bloqueado con una fecha lejana real (no infinity)");
  ok((await db.query("select count(*)::int c from auth.sessions where user_id=$1", [U(2)])).rows[0].c === 0, "al bloquear se cierran sus sesiones");
  ok(val(await as("authenticated", U(1), "aal2", "select public.admin_set_ban($1, false, 'clave-muy-larga-1')", [U(2)])) === "ok", "desbloquea");
  ok((await db.query("select banned_until from auth.users where id=$1", [U(2)])).rows[0].banned_until === null, "el usuario queda desbloqueado");
  for (let i = 0; i < 5; i++) await as("authenticated", U(1), "aal2", "select public.admin_delete_user($1, 'mala')", [U(2)]);
  ok(val(await as("authenticated", U(1), "aal2", "select public.admin_delete_user($1, 'clave-muy-larga-1')", [U(2)])) === "locked", "tras 5 fallos queda bloqueado aunque la clave sea la buena");
  ok((await db.query("select count(*)::int c from auth.users where id=$1", [U(2)])).rows[0].c === 1, "estando bloqueado no se borra nada");
  await db.exec("update admin_private.secret set locked_until = now() - interval '1 second'");
  ok(val(await as("authenticated", U(1), "aal2", "select public.admin_delete_user($1, 'clave-muy-larga-1')", [U(2)])) === "ok", "pasado el bloqueo y con la clave buena, borra");
  ok((await db.query("select count(*)::int c from auth.users where id=$1", [U(2)])).rows[0].c === 0, "el usuario ya no existe");

  // 7) un admin no actúa sobre admins ni sobre sí mismo
  const t4 = (await db.query("select admin_private.request_admin('admin2@x.test') t")).rows[0].t;
  await as("authenticated", U(4), "aal2", "select public.admin_confirm($1)", [t4]);
  ok(val(await as("authenticated", U(1), "aal2", "select public.admin_delete_user($1, 'clave-muy-larga-1')", [U(4)])) === "forbidden", "no se puede borrar a otro admin");
  ok(val(await as("authenticated", U(1), "aal2", "select public.admin_set_ban($1, true, 'clave-muy-larga-1')", [U(1)])) === "forbidden", "no se puede bloquear a uno mismo");

  // 8) registro de acciones
  r = await as("authenticated", U(1), "aal2", "select action, target_email, result from public.admin_audit()");
  ok(r.r && r.r.some(x => x.action === "borrar" && x.target_email === "otro@x.test" && x.result === "ok"), "el borrado queda registrado con el correo");
  ok(r.r.some(x => x.result === "bad_key") && r.r.some(x => x.result === "locked"), "los intentos fallidos y el bloqueo quedan registrados");

  console.log(`admin.test: ${n - fails}/${n} comprobaciones correctas`);
  process.exit(fails ? 1 : 0);
})();
