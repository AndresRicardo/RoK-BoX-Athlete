-- kiosk_test.sql — Tests de la tablet del box (0033_kiosk.sql, D53): vinculación, consulta de membresía,
-- topes, PQRS, permisos de anon y vista de staff.
-- Ejecutar:  supabase db query --linked -f supabase/tests/kiosk_test.sql
-- Todo corre en una transacción que se revierte al final: no deja datos. Resumen en la última fila.
--
-- Usuarios del seed: coach 3333…, atleta 4444… (vinculado a "ZZTEST Atleta Dev"). Se crea un socio de prueba 7777….
-- Ojo: now() no avanza dentro de la transacción; las ventanas de los topes se prueban con filas fechadas a mano.

begin;

create schema zz_tests;
create table zz_tests.results (n serial primary key, name text not null, ok boolean not null, detail text);
create table zz_tests.ctx (key text primary key, val text);
grant usage on schema zz_tests to anon, authenticated;
grant all on all tables in schema zz_tests to anon, authenticated;
grant all on all sequences in schema zz_tests to anon, authenticated;

insert into auth.users (instance_id, id, aud, role, email, encrypted_password, created_at, updated_at)
values ('00000000-0000-0000-0000-000000000000', '77777777-7777-7777-7777-777777777777',
        'authenticated', 'authenticated', 'kiosk.socio.test@rokbox.co', '', now(), now());
insert into public.user_roles (user_id, role) values ('77777777-7777-7777-7777-777777777777', 'partner');
delete from public.notifications where type in ('pqrs_received', 'kiosk_paired');

-- Miembros de prueba (cédulas que empiezan por 000 para no chocar con las de DEV).
insert into public.members (document_id, full_name, source, is_active) values
  ('000990001', 'JUAN ZZTEST PEREZ', 'hikcentral', true),
  ('000990002', 'Ana ZZTEST Tiquetera', 'app', true),
  ('000990003', 'Bloq ZZTEST', 'app', true),
  ('000990004', 'Sinplan ZZTEST', 'app', true),
  ('000990005', 'Inactivo ZZTEST', 'app', false),
  ('000990006', 'Vencido ZZTEST', 'app', true),
  ('000990007', 'Sinclases ZZTEST', 'app', true),
  ('000990009', '💪 JUAN ZZTEST', 'app', false),
  ('000990010', 'O''NEIL ZZTEST', 'app', false);
insert into public.memberships (member_id, plan_name, plan_kind, valid_from, valid_until, access_enabled,
                                classes_total, classes_used)
select id, 'ZZ', k, now() - interval '10 days', now() + d, a, ct, cu
from (values
  ('000990001', 'period', interval '20 days', true, null::int, 0),
  ('000990002', 'class_pack', interval '20 days', true, 10, 3),
  ('000990003', 'period', interval '20 days', false, null, 0),
  ('000990005', 'period', interval '20 days', true, null, 0),
  ('000990006', 'period', interval '-3 days', true, null, 0),
  ('000990007', 'class_pack', interval '20 days', true, 5, 5)
) v(doc, k, d, a, ct, cu)
join public.members m on m.document_id = v.doc;
-- El atleta vinculado (perfil "Atleta") con una cédula conocida.
update public.members set document_id = '000990008'
where profile_id = '44444444-4444-4444-4444-444444444444';

insert into zz_tests.ctx values
  ('m_activo', (select id::text from public.members where document_id = '000990001'));

-- =====================================================================
-- PERMISOS DE ANON (sin token, solo la clave pública)
-- =====================================================================
insert into zz_tests.results (name, ok, detail)
select 'anon: solo ejecuta las 3 kiosk_*',
  has_function_privilege('anon', 'public.kiosk_pair(text)', 'execute')
  and has_function_privilege('anon', 'public.kiosk_membership_lookup(text,text)', 'execute')
  and has_function_privilege('anon', 'public.kiosk_submit_pqrs(text,uuid,text,text,text,timestamptz)', 'execute')
  and not has_function_privilege('anon', 'public.create_kiosk_pairing(text)', 'execute')
  and not has_function_privilege('anon', 'public.revoke_kiosk_device(uuid)', 'execute')
  and not has_function_privilege('anon', 'public.set_pqrs_status(uuid,boolean)', 'execute')
  and not has_function_privilege('authenticated', 'private.kiosk_device(text)', 'execute')
  and not has_function_privilege('authenticated', 'private.kiosk_first_name(text)', 'execute'),
  null;
insert into zz_tests.results (name, ok, detail)
select 'anon: sin privilegios en las tablas nuevas',
  not has_table_privilege('anon', 'public.kiosk_devices', 'select,insert,update,delete')
  and not has_table_privilege('anon', 'public.kiosk_lookups', 'select,insert,update,delete')
  and not has_table_privilege('anon', 'public.pqrs', 'select,insert,update,delete')
  and not has_table_privilege('authenticated', 'public.pqrs', 'insert,update,delete')
  and not has_table_privilege('authenticated', 'public.kiosk_lookups', 'select')
  and not has_column_privilege('authenticated', 'public.kiosk_devices', 'token_hash', 'select')
  and not has_column_privilege('authenticated', 'public.kiosk_devices', 'pair_code_hash', 'select')
  and not has_table_privilege('anon', 'public.members', 'select')
  and not has_table_privilege('anon', 'public.memberships', 'select')
  and not has_table_privilege('anon', 'public.membership_status', 'select'),
  null;
insert into zz_tests.results (name, ok, detail)
select 'kiosk_lookups no guarda la cédula',
  array_agg(column_name::text order by column_name) = array['at', 'device_id', 'found'],
  string_agg(column_name::text, ',')
from information_schema.columns where table_schema = 'public' and table_name = 'kiosk_lookups';
insert into zz_tests.results (name, ok, detail)
select 'ninguna tabla nueva en Realtime', count(*) = 0, count(*)::text
from pg_publication_tables
where pubname = 'supabase_realtime' and tablename in ('kiosk_devices', 'kiosk_lookups', 'pqrs');

-- =====================================================================
-- VINCULACIÓN
-- =====================================================================
select set_config('request.jwt.claims', '{"sub":"33333333-3333-3333-3333-333333333333","role":"authenticated"}', true);
set local role authenticated;
do $$ begin
  perform public.create_kiosk_pairing('Tablet coach');
  insert into zz_tests.results (name, ok) values ('vincular: el coach no puede', false);
exception when sqlstate '42501' then
  insert into zz_tests.results (name, ok) values ('vincular: el coach no puede', true);
end $$;
reset role;

select set_config('request.jwt.claims', '{"sub":"77777777-7777-7777-7777-777777777777","role":"authenticated"}', true);
set local role authenticated;
do $$
declare v jsonb;
begin
  v := public.create_kiosk_pairing('  Tablet del box  ');
  insert into zz_tests.ctx values ('code', v->>'code'), ('dev', v->>'device_id');
  insert into zz_tests.results (name, ok, detail) values ('vincular: el socio saca un código de 8 dígitos (con la hora del servidor)',
    (v->>'code') ~ '^[0-9]{8}$' and (v->>'expires_at')::timestamptz > now() + interval '9 minutes'
    and (v->>'server_now')::timestamptz = now(), v->>'expires_at');
  v := public.create_kiosk_pairing('Se anula');
  perform public.revoke_kiosk_device((v->>'device_id')::uuid);
  insert into zz_tests.results (name, ok) values ('vincular: anular un código sin usar lo quita de la lista',
    not exists (select 1 from public.kiosk_devices where id = (v->>'device_id')::uuid));
  v := public.create_kiosk_pairing('Vence');
  insert into zz_tests.ctx values ('code_vence', v->>'code'), ('dev_vence', v->>'device_id');
  begin
    perform public.create_kiosk_pairing('');
    insert into zz_tests.results (name, ok) values ('vincular: sin nombre → 22023', false);
  exception when sqlstate '22023' then
    insert into zz_tests.results (name, ok) values ('vincular: sin nombre → 22023', true);
  end;
end $$;
insert into zz_tests.results (name, ok, detail)
select 'socio ve sus tablets sin los hashes', count(*) >= 2 and bool_or(name = 'Tablet del box'), count(*)::text
from public.kiosk_devices;
do $$ begin
  perform token_hash from public.kiosk_devices limit 1;
  insert into zz_tests.results (name, ok) values ('socio no puede leer token_hash', false);
exception when sqlstate '42501' then
  insert into zz_tests.results (name, ok) values ('socio no puede leer token_hash', true);
end $$;
reset role;

update public.kiosk_devices set pair_expires_at = now() - interval '1 second'
where id = (select val::uuid from zz_tests.ctx where key = 'dev_vence');

select set_config('request.jwt.claims', '{"role":"anon"}', true);
set local role anon;
do $$
declare
  v_code text := (select val from zz_tests.ctx where key = 'code');
  v_malo text := lpad(((v_code::bigint + 1) % 100000000)::text, 8, '0');
  v jsonb;
  v_todos_invalid boolean := true;
begin
  v := public.kiosk_pair((select val from zz_tests.ctx where key = 'code_vence'));
  insert into zz_tests.results (name, ok, detail) values ('vincular: código vencido → invalid', v->>'result' = 'invalid', v::text);
  -- 1 errado (el vencido) + 19 más = 20 → espera de 2 min para todos.
  for i in 1..19 loop
    v := public.kiosk_pair(v_malo);
    v_todos_invalid := v_todos_invalid and v->>'result' = 'invalid';
  end loop;
  insert into zz_tests.results (name, ok) values ('vincular: códigos errados → invalid', v_todos_invalid);
  v := public.kiosk_pair(v_code);
  insert into zz_tests.results (name, ok, detail) values ('vincular: 20 errados → espera de 2 min aunque llegue el bueno',
    v->>'result' = 'rate_limited' and (v->>'retry_seconds')::int between 110 and 120, v::text);
end $$;
reset role;

insert into zz_tests.results (name, ok, detail)
select 'vincular: la espera no anula el código del socio', pair_code_hash is not null, null
from public.kiosk_devices where id = (select val::uuid from zz_tests.ctx where key = 'dev');
update private.kiosk_pair_guard set locked_until = null, failures = 0, window_start = null;

select set_config('request.jwt.claims', '{"role":"anon"}', true);
set local role anon;
do $$
declare v jsonb;
begin
  v := public.kiosk_pair(' 1234 ');
  insert into zz_tests.results (name, ok, detail) values ('vincular: código corto → invalid', v->>'result' = 'invalid', v::text);
  v := public.kiosk_pair((select val from zz_tests.ctx where key = 'code'));
  insert into zz_tests.ctx values ('token', v->>'token');
  insert into zz_tests.results (name, ok, detail) values ('vincular: el código bueno da el token',
    v->>'result' = 'paired' and (v->>'token') ~ '^[A-Za-z0-9_-]{43}$' and v->>'device_name' = 'Tablet del box', v->>'result');
  v := public.kiosk_pair((select val from zz_tests.ctx where key = 'code'));
  insert into zz_tests.results (name, ok, detail) values ('vincular: el código no sirve dos veces', v->>'result' = 'invalid', v::text);
end $$;
reset role;

insert into zz_tests.results (name, ok, detail)
select 'vincular: aviso a los socios (no al coach)',
  exists (select 1 from public.notifications where type = 'kiosk_paired'
          and recipient_id = '77777777-7777-7777-7777-777777777777')
  and not exists (select 1 from public.notifications where type = 'kiosk_paired'
                  and recipient_id = '33333333-3333-3333-3333-333333333333'), null;
insert into zz_tests.results (name, ok, detail)
select 'vincular: solo se guarda el hash del token',
  token_hash = extensions.digest(convert_to((select val from zz_tests.ctx where key = 'token'), 'UTF8'), 'sha256')
  and pair_code_hash is null and paired_at is not null, null
from public.kiosk_devices where id = (select val::uuid from zz_tests.ctx where key = 'dev');
update private.kiosk_pair_guard set locked_until = null, failures = 0, window_start = null;

-- =====================================================================
-- CONSULTA DE MEMBRESÍA (como la tablet: anon + token)
-- =====================================================================
select set_config('request.jwt.claims', '{"role":"anon"}', true);
set local role anon;
do $$
declare
  t text := (select val from zz_tests.ctx where key = 'token');
  v jsonb;
begin
  v := public.kiosk_membership_lookup(t, '000990001');
  insert into zz_tests.results (name, ok, detail) values ('consulta: al día, solo las 5 llaves permitidas',
    (select array_agg(k order by k) from jsonb_object_keys(v) k) = array['classes_left', 'days_left', 'first_name', 'result', 'status']
    and v->>'result' = 'found' and v->>'status' = 'active' and v->>'first_name' = 'Juan'
    and (v->>'days_left')::int between 19 and 20 and v->'classes_left' = 'null'::jsonb, v::text);
  v := public.kiosk_membership_lookup(t, ' 000.990.002 ');
  insert into zz_tests.results (name, ok, detail) values ('consulta: tiquetera → clases restantes y sin días',
    v->>'status' = 'active' and (v->>'classes_left')::int = 7 and v->'days_left' = 'null'::jsonb, v::text);
  v := public.kiosk_membership_lookup(t, '000990003');
  insert into zz_tests.results (name, ok, detail) values ('consulta: bloqueado → reception sin números',
    v->>'status' = 'reception' and v->'days_left' = 'null'::jsonb and v->'classes_left' = 'null'::jsonb, v::text);
  v := public.kiosk_membership_lookup(t, '000990004');
  insert into zz_tests.results (name, ok, detail) values ('consulta: sin membresía → reception', v->>'status' = 'reception', v::text);
  v := public.kiosk_membership_lookup(t, '000990005');
  insert into zz_tests.results (name, ok, detail) values ('consulta: inactivo → reception con primer nombre',
    v->>'status' = 'reception' and v->>'first_name' = 'Inactivo', v::text);
  v := public.kiosk_membership_lookup(t, '000990006');
  insert into zz_tests.results (name, ok, detail) values ('consulta: vencido → overdue sin días',
    v->>'status' = 'overdue' and v->'days_left' = 'null'::jsonb, v::text);
  v := public.kiosk_membership_lookup(t, '000990007');
  insert into zz_tests.results (name, ok, detail) values ('consulta: tiquetera agotada → no_classes con 0',
    v->>'status' = 'no_classes' and (v->>'classes_left')::int = 0, v::text);
  v := public.kiosk_membership_lookup(t, '000990008');
  insert into zz_tests.results (name, ok, detail) values ('consulta: vinculado → nombre del perfil',
    v->>'first_name' = 'Atleta', v::text);
  v := public.kiosk_membership_lookup(t, '000990009');
  insert into zz_tests.results (name, ok, detail) values ('consulta: nombre con emoji → primera palabra con letras',
    v->>'first_name' = 'Juan', v::text);
  v := public.kiosk_membership_lookup(t, '000990010');
  insert into zz_tests.results (name, ok, detail) values ('consulta: nombre con apóstrofo',
    v->>'first_name' = 'O''neil', v::text);
end $$;
reset role;

delete from public.kiosk_lookups;
select set_config('request.jwt.claims', '{"role":"anon"}', true);
set local role anon;
do $$
declare
  t text := (select val from zz_tests.ctx where key = 'token');
  v jsonb;
begin
  v := public.kiosk_membership_lookup(t, '000999999');
  insert into zz_tests.results (name, ok, detail) values ('consulta: no registrada → solo not_found', v = '{"result":"not_found"}'::jsonb, v::text);
  v := public.kiosk_membership_lookup(t, '12');
  insert into zz_tests.results (name, ok, detail) values ('consulta: cédula corta → not_found', v->>'result' = 'not_found', v::text);
  v := public.kiosk_membership_lookup('token-falso-token-falso-token-falso', '000990001');
  insert into zz_tests.results (name, ok, detail) values ('consulta: token falso → unauthorized', v = '{"result":"unauthorized"}'::jsonb, v::text);
  v := public.kiosk_membership_lookup(null, '000990001');
  insert into zz_tests.results (name, ok, detail) values ('consulta: sin token → unauthorized', v->>'result' = 'unauthorized', v::text);
  begin
    perform count(*) from public.kiosk_lookups;
    insert into zz_tests.results (name, ok) values ('anon no lee kiosk_lookups', false);
  exception when sqlstate '42501' then
    insert into zz_tests.results (name, ok) values ('anon no lee kiosk_lookups', true);
  end;
  begin
    perform count(*) from public.pqrs;
    insert into zz_tests.results (name, ok) values ('anon no lee pqrs', false);
  exception when sqlstate '42501' then
    insert into zz_tests.results (name, ok) values ('anon no lee pqrs', true);
  end;
end $$;
do $$ begin
  perform count(*) from public.members;
  insert into zz_tests.results (name, ok) values ('anon no lee members (sin privilegio)', false);
exception when sqlstate '42501' then
  insert into zz_tests.results (name, ok) values ('anon no lee members (sin privilegio)', true);
end $$;
do $$ begin
  perform count(*) from public.membership_status;
  insert into zz_tests.results (name, ok) values ('anon no lee membership_status (sin privilegio)', false);
exception when sqlstate '42501' then
  insert into zz_tests.results (name, ok) values ('anon no lee membership_status (sin privilegio)', true);
end $$;
reset role;

insert into zz_tests.results (name, ok, detail)
select 'consulta: se registran 2 no encontradas (las de token falso no)', count(*) = 2 and bool_and(not found), count(*)::text
from public.kiosk_lookups;

-- Topes (ventana deslizante, filas fechadas a mano)
delete from public.kiosk_lookups;
insert into public.kiosk_lookups (device_id, at, found)
select (select val::uuid from zz_tests.ctx where key = 'dev'), now() - interval '20 seconds', true
from generate_series(1, 10);
select set_config('request.jwt.claims', '{"role":"anon"}', true);
set local role anon;
do $$
declare v jsonb;
begin
  v := public.kiosk_membership_lookup((select val from zz_tests.ctx where key = 'token'), '000990001');
  insert into zz_tests.results (name, ok, detail) values ('tope: la 11.ª en un minuto → rate_limited (~40 s)',
    v->>'result' = 'rate_limited' and (v->>'retry_seconds')::int between 39 and 41, v::text);
end $$;
reset role;
insert into zz_tests.results (name, ok, detail)
select 'tope: la rechazada no se registra', count(*) = 10, count(*)::text from public.kiosk_lookups;

delete from public.kiosk_lookups;
insert into public.kiosk_lookups (device_id, at, found)
select (select val::uuid from zz_tests.ctx where key = 'dev'), now() - interval '5 minutes', false
from generate_series(1, 20);
select set_config('request.jwt.claims', '{"role":"anon"}', true);
set local role anon;
do $$
declare v jsonb;
begin
  v := public.kiosk_membership_lookup((select val from zz_tests.ctx where key = 'token'), '000990001');
  insert into zz_tests.results (name, ok, detail) values ('tope: 20 no encontradas no bloquean al que sí es miembro',
    v->>'result' = 'found', v::text);
  v := public.kiosk_membership_lookup((select val from zz_tests.ctx where key = 'token'), '000990002');
  insert into zz_tests.results (name, ok, detail) values ('tope: modo lento, la 2.ª en el minuto pasa',
    v->>'result' = 'found', v::text);
  v := public.kiosk_membership_lookup((select val from zz_tests.ctx where key = 'token'), '000990003');
  insert into zz_tests.results (name, ok, detail) values ('tope: modo lento, la 3.ª en el minuto espera',
    v->>'result' = 'rate_limited' and (v->>'retry_seconds')::int between 59 and 60, v::text);
end $$;
reset role;

-- El modo lento se pasa solo: 20 no encontradas de hace 20 min ya no frenan (red team ABU10-3).
delete from public.kiosk_lookups;
insert into public.kiosk_lookups (device_id, at, found)
select (select val::uuid from zz_tests.ctx where key = 'dev'), now() - interval '20 minutes', false
from generate_series(1, 20);
insert into public.kiosk_lookups (device_id, at, found)
select (select val::uuid from zz_tests.ctx where key = 'dev'), now() - interval '10 seconds', true
from generate_series(1, 3);
select set_config('request.jwt.claims', '{"role":"anon"}', true);
set local role anon;
do $$
declare v jsonb;
begin
  v := public.kiosk_membership_lookup((select val from zz_tests.ctx where key = 'token'), '000990001');
  insert into zz_tests.results (name, ok, detail) values ('tope: el modo lento se pasa a los 15 min',
    v->>'result' = 'found', v::text);
end $$;
reset role;

delete from public.kiosk_lookups;
insert into public.kiosk_lookups (device_id, at, found)
select (select val::uuid from zz_tests.ctx where key = 'dev'), now() - interval '30 minutes', true
from generate_series(1, 200);
select set_config('request.jwt.claims', '{"role":"anon"}', true);
set local role anon;
do $$
declare v jsonb;
begin
  v := public.kiosk_membership_lookup((select val from zz_tests.ctx where key = 'token'), '000990001');
  insert into zz_tests.results (name, ok, detail) values ('tope: 200 en la hora → rate_limited (~30 min, no un día)',
    v->>'result' = 'rate_limited' and (v->>'retry_seconds')::int between 1795 and 1805, v::text);
end $$;
reset role;
delete from public.kiosk_lookups;

-- =====================================================================
-- PQRS
-- =====================================================================
insert into zz_tests.ctx values
  ('q1', gen_random_uuid()::text), ('q2', gen_random_uuid()::text), ('q3', gen_random_uuid()::text),
  ('q4', gen_random_uuid()::text), ('q5', gen_random_uuid()::text), ('q6', gen_random_uuid()::text),
  ('q7', gen_random_uuid()::text);
select set_config('request.jwt.claims', '{"role":"anon"}', true);
set local role anon;
do $$
declare
  t text := (select val from zz_tests.ctx where key = 'token');
  q1 uuid := (select val::uuid from zz_tests.ctx where key = 'q1');
  v jsonb;
begin
  v := public.kiosk_submit_pqrs(t, q1, 'Queja', 'Las pesas quedan tiradas en el piso', null, now() - interval '2 hours');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: anónima se guarda', v = '{"result":"saved"}'::jsonb, v::text);
  v := public.kiosk_submit_pqrs(t, q1, 'queja', 'Las pesas quedan tiradas en el piso');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: el mismo id otra vez → duplicate', v->>'result' = 'duplicate', v::text);
  v := public.kiosk_submit_pqrs(t, (select val::uuid from zz_tests.ctx where key = 'q2'), 'sugerencia',
    'Más clases los sábados por favor', ' 000990001 ');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: con cédula de miembro → saved (sin decir si existe)', v = '{"result":"saved"}'::jsonb, v::text);
  v := public.kiosk_submit_pqrs(t, (select val::uuid from zz_tests.ctx where key = 'q3'), 'peticion',
    E'Hola\x07 quiero\r\nun casillero', '000997777', now() + interval '1 day');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: con cédula desconocida → saved', v = '{"result":"saved"}'::jsonb, v::text);
  v := public.kiosk_submit_pqrs(t, gen_random_uuid(), 'otro', 'Un mensaje suficientemente largo');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: tipo malo → invalid', v->>'result' = 'invalid' and v ? 'message', v::text);
  v := public.kiosk_submit_pqrs(t, 'f0f0f0f0-0000-4000-8000-000000000035', 'Felicitacion',
    'Gracias coach por la clase de hoy');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: felicitación → saved (0035)', v = '{"result":"saved"}'::jsonb, v::text);
  v := public.kiosk_submit_pqrs(t, gen_random_uuid(), 'queja', '   corto   ');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: mensaje corto → invalid', v->>'result' = 'invalid', v::text);
  v := public.kiosk_submit_pqrs(t, gen_random_uuid(), 'queja', repeat('x', 1001));
  insert into zz_tests.results (name, ok, detail) values ('pqrs: mensaje de 1001 → invalid', v->>'result' = 'invalid', v::text);
  v := public.kiosk_submit_pqrs(t, (select val::uuid from zz_tests.ctx where key = 'q6'), 'reclamo',
    'La cédula me quedó mal escrita', '1 2 3', now() - interval '40 days');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: cédula mal escrita → se guarda igual (anónima)', v->>'result' = 'saved', v::text);
  v := public.kiosk_submit_pqrs(t, gen_random_uuid(), 'queja', 'Las pesas quedan tiradas en el piso');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: mismo texto de la misma tablet en 10 min → duplicate', v->>'result' = 'duplicate', v::text);
  v := public.kiosk_submit_pqrs(t, (select val::uuid from zz_tests.ctx where key = 'q5'), 'queja',
    'Las pesas quedan tiradas en el piso', '000990001');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: mismo texto pero con cédula (otra persona) → saved (CAO11-1)', v->>'result' = 'saved', v::text);
  v := public.kiosk_submit_pqrs(t, gen_random_uuid(), 'queja', 'Las pesas quedan tiradas en el piso', '000990001');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: la misma persona y el mismo texto en 10 min → duplicate', v->>'result' = 'duplicate', v::text);
  v := public.kiosk_submit_pqrs(t, gen_random_uuid(), 'queja', repeat(chr(160), 12));
  insert into zz_tests.results (name, ok, detail) values ('pqrs: solo espacios especiales → invalid', v->>'result' = 'invalid', v::text);
  v := public.kiosk_submit_pqrs(t, gen_random_uuid(), 'queja', repeat(chr(8203), 12) || 'ab' || repeat(E'\n', 12));
  insert into zz_tests.results (name, ok, detail) values ('pqrs: ancho cero y saltos de línea no cuentan → invalid', v->>'result' = 'invalid', v::text);
  v := public.kiosk_submit_pqrs(t, gen_random_uuid(), 'queja', repeat(chr(12644), 12) || repeat(chr(10240), 4) || '!!!');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: rellenos invisibles (hangul, braille) → invalid', v->>'result' = 'invalid', v::text);
  v := public.kiosk_submit_pqrs(t, (select val::uuid from zz_tests.ctx where key = 'q7'), 'sugerencia',
    E'\u202Eotxet\u202C con\u00A0espacio\u200B raro\ty más');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: con caracteres invisibles → se guarda limpia', v->>'result' = 'saved', v::text);
  v := public.kiosk_submit_pqrs(t, null, 'queja', 'Un mensaje suficientemente largo');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: sin id → invalid', v->>'result' = 'invalid', v::text);
  v := public.kiosk_submit_pqrs('token-falso-token-falso-token-falso', gen_random_uuid(), 'queja', 'Un mensaje suficientemente largo');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: token falso → unauthorized', v->>'result' = 'unauthorized', v::text);
end $$;
reset role;
delete from public.pqrs where id = (select val::uuid from zz_tests.ctx where key = 'q5'); -- no cuenta para los topes
insert into zz_tests.results (name, ok, detail)
select 'pqrs: la felicitación queda con tipo felicitacion', coalesce(max(kind), '') = 'felicitacion', max(kind)
from public.pqrs where id = 'f0f0f0f0-0000-4000-8000-000000000035';
delete from public.pqrs where id = 'f0f0f0f0-0000-4000-8000-000000000035'; -- tampoco

insert into zz_tests.results (name, ok, detail)
select 'pqrs: anónima sin miembro ni cédula (S5)', member_id is null and document_id is null and is_anonymous
  and created_on_device = now() - interval '2 hours', null
from public.pqrs where id = (select val::uuid from zz_tests.ctx where key = 'q1');
insert into zz_tests.results (name, ok, detail)
select 'pqrs: con cédula de miembro guarda el miembro, no la cédula',
  member_id = (select val::uuid from zz_tests.ctx where key = 'm_activo') and document_id is null and not is_anonymous, null
from public.pqrs where id = (select val::uuid from zz_tests.ctx where key = 'q2');
insert into zz_tests.results (name, ok, detail)
select 'pqrs: cédula desconocida se guarda; sin caracteres de control; fecha futura → ahora',
  member_id is null and document_id = '000997777' and message = E'Hola quiero\nun casillero' and created_on_device = now(),
  message
from public.pqrs where id = (select val::uuid from zz_tests.ctx where key = 'q3');
insert into zz_tests.results (name, ok, detail)
select 'pqrs: cédula mal escrita → anónima; fecha de hace 40 días → ahora',
  is_anonymous and member_id is null and document_id is null and created_on_device = now(), null
from public.pqrs where id = (select val::uuid from zz_tests.ctx where key = 'q6');
insert into zz_tests.results (name, ok, detail)
select 'pqrs: se quitan los caracteres invisibles', message = 'otxet con espacio raro y más', message
from public.pqrs where id = (select val::uuid from zz_tests.ctx where key = 'q7');
insert into zz_tests.results (name, ok, detail)
select 'pqrs: 5 guardadas, ninguna repetida', count(*) = 5, count(*)::text from public.pqrs
where device_id = (select val::uuid from zz_tests.ctx where key = 'dev');
insert into zz_tests.results (name, ok, detail)
select 'pqrs: un solo aviso al coach en 15 min, sin el texto del mensaje',
  count(*) = 1 and bool_and(link = '/manage/pqrs' and body not ilike '%pesas%'
                            and data->>'pqrs_id' = (select val from zz_tests.ctx where key = 'q1')),
  string_agg(body, ' | ')
from public.notifications
where recipient_id = '33333333-3333-3333-3333-333333333333' and type = 'pqrs_received';

-- Tope de PQRS: 25 más hace 10 min → 30 en la hora.
insert into public.pqrs (id, device_id, kind, message, is_anonymous, created_on_device, received_at)
select gen_random_uuid(), (select val::uuid from zz_tests.ctx where key = 'dev'), 'sugerencia', 'Mensaje de relleno',
       true, now(), now() - interval '10 minutes'
from generate_series(1, 25);
select set_config('request.jwt.claims', '{"role":"anon"}', true);
set local role anon;
do $$
declare
  t text := (select val from zz_tests.ctx where key = 'token');
  v jsonb;
begin
  v := public.kiosk_submit_pqrs(t, (select val::uuid from zz_tests.ctx where key = 'q4'), 'queja', 'Un mensaje suficientemente largo');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: la 31.ª en la hora → rate_limited',
    v->>'result' = 'rate_limited' and (v->>'retry_seconds')::int between 3000 and 3001, v::text);
  v := public.kiosk_submit_pqrs(t, (select val::uuid from zz_tests.ctx where key = 'q1'), 'queja', 'Las pesas quedan tiradas en el piso');
  insert into zz_tests.results (name, ok, detail) values ('pqrs: reintento de una guardada con el tope lleno → duplicate (R6)',
    v->>'result' = 'duplicate', v::text);
end $$;
reset role;
delete from public.pqrs where message = 'Mensaje de relleno';

-- =====================================================================
-- STAFF
-- =====================================================================
select set_config('request.jwt.claims', '{"sub":"44444444-4444-4444-4444-444444444444","role":"authenticated"}', true);
set local role authenticated;
insert into zz_tests.results (name, ok, detail)
select 'atleta no ve PQRS ni tablets',
  (select count(*) from public.pqrs) = 0 and (select count(*) from public.kiosk_devices) = 0, null;
do $$ begin
  perform public.set_pqrs_status((select val::uuid from zz_tests.ctx where key = 'q1'), true);
  insert into zz_tests.results (name, ok) values ('atleta no marca PQRS', false);
exception when sqlstate '42501' then
  insert into zz_tests.results (name, ok) values ('atleta no marca PQRS', true);
end $$;
reset role;

select set_config('request.jwt.claims', '{"sub":"33333333-3333-3333-3333-333333333333","role":"authenticated"}', true);
set local role authenticated;
insert into zz_tests.results (name, ok, detail)
select 'coach ve las PQRS (con el nombre del miembro) y no las tablets',
  (select count(*) from public.pqrs where device_id = (select val::uuid from zz_tests.ctx where key = 'dev')) = 5
  and (select m.full_name from public.pqrs q join public.members m on m.id = q.member_id
       where q.id = (select val::uuid from zz_tests.ctx where key = 'q2')) = 'JUAN ZZTEST PEREZ'
  and (select count(*) from public.kiosk_devices) = 0, null;
do $$
declare v public.pqrs;
begin
  v := public.set_pqrs_status((select val::uuid from zz_tests.ctx where key = 'q1'), true);
  insert into zz_tests.results (name, ok, detail) values ('coach marca atendida',
    v.status = 'attended' and v.attended_by = '33333333-3333-3333-3333-333333333333' and v.attended_at is not null, v.status);
  v := public.set_pqrs_status((select val::uuid from zz_tests.ctx where key = 'q1'), false);
  insert into zz_tests.results (name, ok, detail) values ('coach la vuelve a nueva',
    v.status = 'new' and v.attended_by is null and v.attended_at is null, v.status);
  v := public.set_pqrs_status((select val::uuid from zz_tests.ctx where key = 'q2'), true);
  begin
    update public.pqrs set status = 'attended' where id = (select val::uuid from zz_tests.ctx where key = 'q1');
    insert into zz_tests.results (name, ok) values ('coach no edita PQRS a mano', false);
  exception when sqlstate '42501' then
    insert into zz_tests.results (name, ok) values ('coach no edita PQRS a mano', true);
  end;
  begin
    perform public.revoke_kiosk_device((select val::uuid from zz_tests.ctx where key = 'dev'));
    insert into zz_tests.results (name, ok) values ('coach no revoca tablets', false);
  exception when sqlstate '42501' then
    insert into zz_tests.results (name, ok) values ('coach no revoca tablets', true);
  end;
end $$;
reset role;

-- =====================================================================
-- REVOCAR (S4)
-- =====================================================================
select set_config('request.jwt.claims', '{"sub":"77777777-7777-7777-7777-777777777777","role":"authenticated"}', true);
set local role authenticated;
do $$
declare v public.pqrs;
begin
  v := public.set_pqrs_status((select val::uuid from zz_tests.ctx where key = 'q2'), true);
  insert into zz_tests.results (name, ok, detail) values ('marcar atendida otra vez no pisa quién la atendió',
    v.attended_by = '33333333-3333-3333-3333-333333333333', v.attended_by::text);
end $$;
do $$ begin
  perform public.revoke_kiosk_device((select val::uuid from zz_tests.ctx where key = 'dev'));
  insert into zz_tests.results (name, ok) values ('socio revoca la tablet', true);
  begin
    perform public.revoke_kiosk_device((select val::uuid from zz_tests.ctx where key = 'dev'));
    insert into zz_tests.results (name, ok) values ('revocar dos veces → P0002', false);
  exception when sqlstate 'P0002' then
    insert into zz_tests.results (name, ok) values ('revocar dos veces → P0002', true);
  end;
end $$;
reset role;

select set_config('request.jwt.claims', '{"role":"anon"}', true);
set local role anon;
do $$
declare
  t text := (select val from zz_tests.ctx where key = 'token');
  v jsonb;
begin
  v := public.kiosk_membership_lookup(t, '000990001');
  insert into zz_tests.results (name, ok, detail) values ('revocada: la consulta → unauthorized', v->>'result' = 'unauthorized', v::text);
  v := public.kiosk_submit_pqrs(t, (select val::uuid from zz_tests.ctx where key = 'q5'), 'queja', 'Un mensaje suficientemente largo');
  insert into zz_tests.results (name, ok, detail) values ('revocada: la PQRS → unauthorized', v->>'result' = 'unauthorized', v::text);
end $$;
reset role;

-- =====================================================================
-- AVISOS Y LIMPIEZA
-- =====================================================================
do $$ begin
  insert into public.notifications (recipient_id, type, title, body)
  values ('44444444-4444-4444-4444-444444444444', 'payment_reviewed', 'x', 'x'),
         ('44444444-4444-4444-4444-444444444444', 'like', 'x', 'x');
  insert into zz_tests.results (name, ok) values ('los tipos de aviso anteriores siguen valiendo', true);
exception when check_violation then
  insert into zz_tests.results (name, ok) values ('los tipos de aviso anteriores siguen valiendo', false);
end $$;

insert into public.kiosk_lookups (device_id, at, found)
values ((select val::uuid from zz_tests.ctx where key = 'dev'), now() - interval '3 days', true),
       ((select val::uuid from zz_tests.ctx where key = 'dev'), now() - interval '1 hour', true);
update public.kiosk_devices set pair_expires_at = now() - interval '2 days'
where id = (select val::uuid from zz_tests.ctx where key = 'dev_vence');
select private.job_kiosk_cleanup();
insert into zz_tests.results (name, ok, detail)
select 'limpieza: borra consultas viejas y vinculaciones sin usar',
  (select count(*) from public.kiosk_lookups) = 1
  and not exists (select 1 from public.kiosk_devices where id = (select val::uuid from zz_tests.ctx where key = 'dev_vence'))
  and exists (select 1 from public.kiosk_devices where id = (select val::uuid from zz_tests.ctx where key = 'dev')), null;
insert into zz_tests.results (name, ok, detail)
select 'cron de limpieza programado', count(*) = 1, null from cron.job where jobname = 'rokbox-kiosk-cleanup';

-- =====================================================================
-- RESULTADO
-- =====================================================================
select n, ok, name, detail from zz_tests.results
union all
select 999, bool_and(ok), 'RESUMEN: ' || count(*) filter (where ok) || '/' || count(*) || ' ok', null
from zz_tests.results
order by 1;

rollback;
