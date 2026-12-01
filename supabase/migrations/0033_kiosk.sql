-- 0033_kiosk.sql
-- Tablet del box (RöK BoX Kiosco, Android 4.1): credencial propia y revocable, consulta de membresía por cédula
-- con límite de frecuencia y PQRS (D53). Diseño: repo rokbox-kiosco, docs/egm/paso-09-athlete/.
--
-- La tablet llama a /rest/v1/rpc/kiosk_* con la clave anon (la misma pública de la PWA) y su token. El token solo
-- sirve en esas tres funciones: con él no se lee ninguna tabla (S2 del kiosco). Las tres responden siempre un JSON
-- con "result" (nunca lanzan errores controlados: así los contadores de intentos se guardan y la cédula no queda en
-- los registros de errores de Postgres):
--   found | not_found | saved | duplicate | paired  → éxito
--   rate_limited (+ retry_seconds)                  → esperar y reintentar
--   unauthorized                                    → token revocado o falso: vincular de nuevo en el admin
--   invalid (+ message)                             → descartar, no reintentar
-- Un HTTP 400 de PostgREST (id que no es UUID, fecha mal escrita, carácter nulo) también es "descartar": la tablet
-- valida antes de enviar y manda siempre POST (la cédula nunca va en la URL).
-- No modifica ninguna tabla anterior (salvo la lista de tipos de aviso).

create extension if not exists pgcrypto with schema extensions;

-- =====================================================================
-- 1. TABLETS
-- =====================================================================
-- Solo se guardan hashes: el token (32 bytes aleatorios) y el código de vinculación (8 dígitos, 10 min).
create table public.kiosk_devices (
  id              uuid primary key default gen_random_uuid(),
  name            text not null check (length(trim(name)) between 1 and 40),
  token_hash      bytea unique,
  pair_code_hash  bytea,
  pair_expires_at timestamptz,
  created_by      uuid references auth.users(id) on delete set null,
  created_at      timestamptz not null default now(),
  paired_at       timestamptz,
  last_seen_at    timestamptz,
  revoked_at      timestamptz,
  revoked_by      uuid references auth.users(id) on delete set null
);

create unique index kiosk_devices_pair_code_idx on public.kiosk_devices (pair_code_hash)
  where pair_code_hash is not null;
create index kiosk_devices_created_by_idx on public.kiosk_devices (created_by);
create index kiosk_devices_revoked_by_idx on public.kiosk_devices (revoked_by);

alter table public.kiosk_devices enable row level security;

-- Sin auditoría (audit_trigger copiaría los hashes a audit_log): created_by y revoked_by bastan.
revoke all on public.kiosk_devices from anon, authenticated;
grant select (id, name, created_at, created_by, paired_at, pair_expires_at, last_seen_at, revoked_at, revoked_by)
  on public.kiosk_devices to authenticated;

create policy "kiosk_devices: socio lee"
  on public.kiosk_devices for select to authenticated
  using ((select private.is_partner()));

-- Escritura solo por RPC.

-- Intentos fallidos de vinculación (globales: el código se escribe sin token). 20 errados en 10 min → 2 min de
-- espera para todos (menos que la vida del código, red team SEG9-1/CAO9-1). No anula el código del socio (si no,
-- cualquiera con la clave anon lo podría anular). Adivinar: ≤ ~120 intentos por código de 10 min entre 10^8.
create table private.kiosk_pair_guard (
  id           boolean primary key default true check (id),
  failures     int not null default 0,
  window_start timestamptz,
  locked_until timestamptz
);
insert into private.kiosk_pair_guard (id) values (true);
revoke all on private.kiosk_pair_guard from public, anon, authenticated;

-- La clave anon (pública) no necesita leer miembros ni membresías: hoy la RLS devuelve 0 filas, y sin el privilegio
-- un error futuro en una política tampoco los expondría (red team ABU9-10).
revoke all on public.members, public.memberships, public.membership_status from anon;

-- =====================================================================
-- 2. REGISTRO DE CONSULTAS (para los topes; nunca la cédula)
-- =====================================================================
create table public.kiosk_lookups (
  device_id uuid not null references public.kiosk_devices(id) on delete cascade,
  at        timestamptz not null default now(),
  found     boolean not null
);

create index kiosk_lookups_device_at_idx on public.kiosk_lookups (device_id, at);

alter table public.kiosk_lookups enable row level security;
revoke all on public.kiosk_lookups from anon, authenticated;
-- Sin políticas: solo lo usan las funciones.

-- =====================================================================
-- 3. PQRS
-- =====================================================================
-- id = el que genera la tablet (R6: llega una sola vez aunque se reintente).
-- Anónima = sin miembro y sin cédula (S5). document_id solo si la cédula digitada no es de ningún miembro.
create table public.pqrs (
  id                uuid primary key,
  device_id         uuid references public.kiosk_devices(id) on delete set null,
  kind              text not null check (kind in ('peticion', 'queja', 'reclamo', 'sugerencia')),
  message           text not null check (char_length(message) between 10 and 1000),
  member_id         uuid references public.members(id) on delete set null,
  document_id       text check (document_id is null or document_id ~ '^[0-9A-Za-z-]{5,20}$'),
  -- Se guarda al recibirla (no se calcula): si luego se borra el miembro, sigue sin ser anónima (CAO9-5).
  is_anonymous      boolean not null,
  created_on_device timestamptz not null,
  received_at       timestamptz not null default now(),
  status            text not null default 'new' check (status in ('new', 'attended')),
  attended_by       uuid references auth.users(id) on delete set null,
  attended_at       timestamptz,
  constraint pqrs_attended check ((status = 'attended') = (attended_at is not null)),
  constraint pqrs_anonymous check (not is_anonymous or (member_id is null and document_id is null))
);

create index pqrs_status_idx on public.pqrs (status, received_at desc);
create index pqrs_member_idx on public.pqrs (member_id);
create index pqrs_device_received_idx on public.pqrs (device_id, received_at);
create index pqrs_attended_by_idx on public.pqrs (attended_by);

alter table public.pqrs enable row level security;
revoke all on public.pqrs from anon, authenticated;
grant select on public.pqrs to authenticated;

create policy "pqrs: staff lee"
  on public.pqrs for select to authenticated
  using ((select private.is_staff()));

-- Escritura solo por RPC (kiosk_submit_pqrs, set_pqrs_status).

-- =====================================================================
-- 4. AVISOS: TIPO NUEVO
-- =====================================================================
-- pqrs_received: a socios y coaches, sin el texto (el push pasa por Google/Apple).
-- kiosk_paired: a los socios, cuando se vincula una tablet (si no fue uno de ellos, la revocan; ABU9-5).
alter table public.notifications drop constraint if exists notifications_type_check;
alter table public.notifications add constraint notifications_type_check check (type in (
  'like', 'comment', 'follow',
  'membership_expiring', 'membership_renewed', 'classes_low',
  'debt_charged', 'debt_payment', 'debt_reminder',
  'link_reviewed',
  'renewal_pending', 'link_request', 'bridge_offline', 'access_command_failed', 'weekly_summary',
  'announcement',
  'payment_reported', 'payment_reviewed',
  'pqrs_received', 'kiosk_paired'
));

-- =====================================================================
-- 5. HELPERS
-- =====================================================================
create or replace function private.kiosk_hash(p_text text)
returns bytea
language sql immutable set search_path = ''
as $$
  select extensions.digest(convert_to(p_text, 'UTF8'), 'sha256');
$$;

-- Tablet dueña del token, o null. Bloquea su fila: los pedidos en paralelo de una misma tablet van en fila, así los
-- topes son exactos.
create or replace function private.kiosk_device(p_token text)
returns uuid
language plpgsql security definer set search_path = ''
as $$
declare
  v_id uuid;
begin
  if p_token is null or length(p_token) < 20 or length(p_token) > 100 then
    return null;
  end if;
  select id into v_id from public.kiosk_devices
  where token_hash = private.kiosk_hash(p_token) and revoked_at is null
  for update;
  if v_id is not null then
    update public.kiosk_devices set last_seen_at = now() where id = v_id;
  end if;
  return v_id;
end;
$$;

-- Segundos hasta que la más vieja de la ventana salga de ella (mínimo 1).
create or replace function private.kiosk_retry(p_oldest timestamptz, p_window interval)
returns int
language sql stable set search_path = ''
as $$
  select greatest(1, ceil(extract(epoch from (p_oldest + p_window - now())))::int);
$$;

create or replace function private.kiosk_document(p_document text)
returns text
language sql immutable set search_path = ''
as $$
  select regexp_replace(coalesce(p_document, ''), '[^0-9A-Za-z-]', '', 'g');
$$;

-- Primera palabra con letras, solo letras, apóstrofo y guion, en mayúscula inicial y de máx. 20 caracteres.
-- "JUAN PÉREZ" → "Juan"; "💪 JUAN" → "Juan"; "O'NEIL" → "O'neil"; sin letras → null.
create or replace function private.kiosk_first_name(p_name text)
returns text
language sql immutable set search_path = ''
as $$
  select nullif(left(initcap((regexp_match(coalesce(p_name, ''), '[[:alpha:]][[:alpha:]''-]*'))[1]), 20), '');
$$;

-- Texto de una PQRS: sin caracteres de control (salvo el salto de línea) ni invisibles (ancho cero, dirección del
-- texto, BOM, rellenos hangul, braille en blanco); el tabulador y los espacios especiales pasan a espacio normal.
-- Además el mensaje debe tener al menos 5 letras o números (red team SEG9-8, CAO9-17).
create or replace function private.kiosk_clean_text(p_text text)
returns text
language sql immutable set search_path = ''
as $$
  select btrim(regexp_replace(
    regexp_replace(
      regexp_replace(coalesce(p_text, ''), '[\x01-\x08\x0B-\x1F\x7F\u00AD\u061C\u115F\u1160\u180E\u200B-\u200F\u202A-\u202E\u2060-\u2064\u2066-\u2069\u2800\u3164\uFEFF]', '', 'g'),
      '[\x09\u00A0\u1680\u2000-\u200A\u2028\u2029\u202F\u205F\u3000]', ' ', 'g'),
    '\n{3,}', E'\n\n', 'g'), E' \n');
$$;

-- =====================================================================
-- 6. RPC DE LOS SOCIOS (PWA)
-- =====================================================================
-- Crea una tablet pendiente de vincular y devuelve su código de 8 dígitos (se muestra una sola vez).
create or replace function public.create_kiosk_pairing(p_name text)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_name    text := trim(coalesce(p_name, ''));
  v_code    text;
  v_expires timestamptz := now() + interval '10 minutes';
  v_id      uuid;
begin
  if not private.is_partner() then
    raise exception 'Permiso denegado: solo los socios vinculan tablets' using errcode = '42501';
  end if;
  if length(v_name) < 1 or length(v_name) > 40 then
    raise exception 'Escribe un nombre de hasta 40 caracteres' using errcode = '22023';
  end if;

  -- Los códigos vencidos dejan de ocupar su valor.
  update public.kiosk_devices set pair_code_hash = null
  where pair_code_hash is not null and pair_expires_at <= now();

  for i in 1..5 loop
    -- 4 bytes aleatorios mod 10^8 (el sesgo del módulo es despreciable).
    v_code := lpad(((('x' || encode(extensions.gen_random_bytes(4), 'hex'))::bit(32)::bigint) % 100000000)::text,
                   8, '0');
    begin
      insert into public.kiosk_devices (name, pair_code_hash, pair_expires_at, created_by)
      values (v_name, private.kiosk_hash(v_code), v_expires, auth.uid())
      returning id into v_id;
      exit;
    exception when unique_violation then
      v_id := null;  -- otro código pendiente igual: se genera otro
    end;
  end loop;
  if v_id is null then
    raise exception 'No se pudo generar el código, intenta de nuevo' using errcode = '22023';
  end if;

  -- server_now: la PWA calcula la cuenta regresiva con la hora del servidor, no la del celular (CAO9-9).
  return jsonb_build_object('device_id', v_id, 'code', v_code, 'expires_at', v_expires, 'server_now', now());
end;
$$;

-- Quita el acceso a una tablet (S4). No toca a ningún otro usuario. Una vinculación que nunca se usó (código
-- pendiente o vencido) se borra de la lista.
create or replace function public.revoke_kiosk_device(p_device_id uuid)
returns void
language plpgsql security definer set search_path = ''
as $$
begin
  if not private.is_partner() then
    raise exception 'Permiso denegado' using errcode = '42501';
  end if;
  delete from public.kiosk_devices
  where id = p_device_id and paired_at is null and token_hash is null and revoked_at is null;
  if found then
    return;
  end if;
  update public.kiosk_devices
  set revoked_at = now(), revoked_by = auth.uid(), token_hash = null, pair_code_hash = null
  where id = p_device_id and revoked_at is null;
  if not found then
    raise exception 'La tablet no existe o ya no tiene acceso' using errcode = 'P0002';
  end if;
end;
$$;

-- Staff marca una PQRS como atendida (o la vuelve a nueva).
create or replace function public.set_pqrs_status(p_id uuid, p_attended boolean)
returns public.pqrs
language plpgsql security definer set search_path = ''
as $$
declare
  v_row public.pqrs;
begin
  if not private.is_staff() then
    raise exception 'Permiso denegado' using errcode = '42501';
  end if;
  select * into v_row from public.pqrs where id = p_id for update;
  if not found then
    raise exception 'PQRS no encontrada' using errcode = 'P0002';
  end if;
  -- Ya está como se pide (dos personas tocaron a la vez): no se pisa quién ni cuándo (CAO9-11).
  if (v_row.status = 'attended') = coalesce(p_attended, false) then
    return v_row;
  end if;
  update public.pqrs
  set status      = case when p_attended then 'attended' else 'new' end,
      attended_by = case when p_attended then auth.uid() end,
      attended_at = case when p_attended then now() end
  where id = p_id
  returning * into v_row;
  return v_row;
end;
$$;

-- =====================================================================
-- 7. RPC DE LA TABLET (anon + token)
-- =====================================================================
-- Cambia el código de 8 dígitos por el token de la tablet (una sola vez).
create or replace function public.kiosk_pair(p_code text)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_guard private.kiosk_pair_guard;
  v_code  text := regexp_replace(coalesce(p_code, ''), '[^0-9]', '', 'g');
  v_dev   public.kiosk_devices;
  v_token text;
begin
  select * into v_guard from private.kiosk_pair_guard where id for update;
  if v_guard.locked_until > now() then
    return jsonb_build_object('result', 'rate_limited',
      'retry_seconds', private.kiosk_retry(v_guard.locked_until, interval '0'));
  end if;

  if length(v_code) = 8 then
    select * into v_dev from public.kiosk_devices
    where pair_code_hash = private.kiosk_hash(v_code)
      and pair_expires_at > now() and revoked_at is null and token_hash is null
    for update;
  end if;

  if v_dev.id is null then
    if v_guard.window_start is null or v_guard.window_start < now() - interval '10 minutes' then
      update private.kiosk_pair_guard set failures = 1, window_start = now() where id;
    elsif v_guard.failures + 1 >= 20 then
      update private.kiosk_pair_guard
      set failures = 0, window_start = null, locked_until = now() + interval '2 minutes' where id;
    else
      update private.kiosk_pair_guard set failures = failures + 1 where id;
    end if;
    return jsonb_build_object('result', 'invalid', 'message', 'Código no válido o vencido');
  end if;

  -- 32 bytes en base64url (43 caracteres, sin relleno).
  v_token := translate(rtrim(encode(extensions.gen_random_bytes(32), 'base64'), '='), '+/', '-_');
  update public.kiosk_devices
  set token_hash = private.kiosk_hash(v_token), pair_code_hash = null, pair_expires_at = null,
      paired_at = now(), last_seen_at = now()
  where id = v_dev.id;
  update private.kiosk_pair_guard set failures = 0, window_start = null where id;

  perform private.notify(private.role_user_ids(array['partner']), 'kiosk_paired',
    'Tablet vinculada',
    '"' || v_dev.name || '" ya consulta membresías y envía PQRS. Si no fuiste tú ni otro socio, quítale el acceso.',
    '/manage/settings/kiosk', jsonb_build_object('device_id', v_dev.id));

  return jsonb_build_object('result', 'paired', 'token', v_token, 'device_name', v_dev.name);
end;
$$;

-- Cédula → primer nombre, estado y días/clases (S1, S3, R1, R1b). Topes por tablet en ventana deslizante:
-- 10 por minuto y 200 por hora (antes 1000 por día: dejaba al box ~22 h sin consulta, red team ABU10-2). Con 20 no
-- encontradas en los últimos 15 min pasa a "modo lento": máx. 2 por minuto. No se bloquea (un atleta que digita
-- cédulas falsas no deja al box sin consulta; ABU9-1), sí se frena, y se recupera solo a los 15 min (ABU10-3). La
-- tablet ya frena a 5 por minuto (CA1.5). Las rechazadas por tope no se registran.
create or replace function public.kiosk_membership_lookup(p_token text, p_document text)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_dev    uuid;
  v_doc    text;
  v_retry  int := 0;
  v_count  int;
  v_oldest timestamptz;
  v_misses int;
  v_cap    int;
  v_row    record;
  v_found  boolean := false;
  v_status text;
begin
  v_dev := private.kiosk_device(p_token);
  if v_dev is null then
    return jsonb_build_object('result', 'unauthorized');
  end if;

  select count(*) into v_misses from public.kiosk_lookups l
  where l.device_id = v_dev and not l.found and l.at > now() - interval '15 minutes';
  -- Por minuto: 10, o 2 en modo lento. retry = cuando salga de la ventana la que deja pasar a la siguiente.
  v_cap := case when v_misses >= 20 then 2 else 10 end;
  select count(*), min(at) into v_count, v_oldest from (
    select at from public.kiosk_lookups
    where device_id = v_dev and at > now() - interval '1 minute'
    order by at desc limit v_cap
  ) w;
  if v_count >= v_cap then
    v_retry := greatest(v_retry, private.kiosk_retry(v_oldest, interval '1 minute'));
  end if;
  select count(*), min(at) into v_count, v_oldest from public.kiosk_lookups
  where device_id = v_dev and at > now() - interval '1 hour';
  if v_count >= 200 then
    v_retry := greatest(v_retry, private.kiosk_retry(v_oldest, interval '1 hour'));
  end if;
  if v_retry > 0 then
    return jsonb_build_object('result', 'rate_limited', 'retry_seconds', v_retry);
  end if;

  v_doc := private.kiosk_document(p_document);
  if length(v_doc) between 5 and 20 then
    select s.full_name, s.is_active, s.status, s.days_left, s.classes_total, s.classes_left,
           p.first_name as profile_first_name
    into v_row
    from public.membership_status s
    left join public.profiles p on p.id = s.profile_id
    where s.document_id = v_doc;
    v_found := found;
  end if;

  insert into public.kiosk_lookups (device_id, found) values (v_dev, v_found);

  if not v_found then
    return jsonb_build_object('result', 'not_found');
  end if;

  v_status := case
    when not v_row.is_active or v_row.status in ('no_membership', 'disabled') then 'reception'
    else v_row.status
  end;

  return jsonb_build_object(
    'result', 'found',
    -- En HikCentral el nombre va primero (decisión del dueño, D53).
    'first_name', coalesce(private.kiosk_first_name(v_row.profile_first_name),
                           private.kiosk_first_name(v_row.full_name)),
    'status', v_status,
    'days_left', case when v_status in ('active', 'expiring_soon') and v_row.classes_total is null
                      then greatest(v_row.days_left, 0) end,
    'classes_left', case when v_status in ('active', 'expiring_soon', 'no_classes') and v_row.classes_total is not null
                         then v_row.classes_left end
  );
end;
$$;

-- PQRS desde la tablet (R6, S5). Orden: tablet → repetida → validar → tope → guardar.
-- La respuesta no dice si la cédula es de un miembro. Una cédula que no sirve (menos de 5 o más de 20 caracteres
-- tras limpiarla) no hace perder la PQRS: se guarda como anónima (CAO9-2). El mismo texto de la misma tablet en
-- 10 min → duplicate (ABU9-3). Al staff le llega a lo sumo un aviso cada 15 min (las demás se ven en la lista).
create or replace function public.kiosk_submit_pqrs(
  p_token      text,
  p_id         uuid,
  p_kind       text,
  p_message    text,
  p_document   text default null,
  p_created_at timestamptz default null
)
returns jsonb
language plpgsql security definer set search_path = ''
as $$
declare
  v_dev     uuid;
  v_kind    text := lower(trim(coalesce(p_kind, '')));
  v_message text;
  v_doc     text;
  v_member  uuid;
  v_retry   int := 0;
  v_count   int;
  v_oldest  timestamptz;
  v_id      uuid;
  v_created timestamptz;
begin
  v_dev := private.kiosk_device(p_token);
  if v_dev is null then
    return jsonb_build_object('result', 'unauthorized');
  end if;

  if p_id is null then
    return jsonb_build_object('result', 'invalid', 'message', 'Falta el identificador de la PQRS');
  end if;
  if exists (select 1 from public.pqrs where id = p_id) then
    return jsonb_build_object('result', 'duplicate');
  end if;

  if v_kind not in ('peticion', 'queja', 'reclamo', 'sugerencia') then
    return jsonb_build_object('result', 'invalid', 'message', 'Tipo de PQRS no válido');
  end if;
  v_message := private.kiosk_clean_text(p_message);
  if char_length(v_message) < 10 or char_length(v_message) > 1000
     or char_length(regexp_replace(v_message, '[^[:alnum:]]', '', 'g')) < 5 then
    return jsonb_build_object('result', 'invalid', 'message', 'El mensaje debe tener entre 10 y 1000 caracteres');
  end if;
  v_doc := private.kiosk_document(p_document);
  if length(v_doc) < 5 or length(v_doc) > 20 then
    v_doc := null;
  end if;

  if exists (select 1 from public.pqrs
             where device_id = v_dev and kind = v_kind and message = v_message
               and received_at > now() - interval '10 minutes') then
    return jsonb_build_object('result', 'duplicate');
  end if;

  select count(*), min(received_at) into v_count, v_oldest from public.pqrs
  where device_id = v_dev and received_at > now() - interval '1 hour';
  if v_count >= 30 then
    v_retry := greatest(v_retry, private.kiosk_retry(v_oldest, interval '1 hour'));
  end if;
  select count(*), min(received_at) into v_count, v_oldest from public.pqrs
  where device_id = v_dev and received_at > now() - interval '1 day';
  if v_count >= 100 then
    v_retry := greatest(v_retry, private.kiosk_retry(v_oldest, interval '1 day'));
  end if;
  if v_retry > 0 then
    return jsonb_build_object('result', 'rate_limited', 'retry_seconds', v_retry);
  end if;

  if v_doc is not null then
    select id into v_member from public.members where document_id = v_doc;
  end if;

  -- Fecha de la tablet: en el futuro (más de 5 min) o de hace más de 30 días → ahora (reloj desajustado).
  v_created := case when p_created_at is null or p_created_at > now() + interval '5 minutes'
                         or p_created_at < now() - interval '30 days' then now()
                    else p_created_at end;
  insert into public.pqrs (id, device_id, kind, message, member_id, document_id, is_anonymous, created_on_device)
  values (p_id, v_dev, v_kind, v_message, v_member, case when v_member is null then v_doc end, v_doc is null,
          v_created)
  on conflict (id) do nothing
  returning id into v_id;
  if v_id is null then
    return jsonb_build_object('result', 'duplicate');
  end if;

  if exists (select 1 from public.notifications
             where type = 'pqrs_received' and created_at > now() - interval '15 minutes') then
    return jsonb_build_object('result', 'saved');
  end if;
  perform private.notify(private.role_user_ids(array['partner', 'coach']), 'pqrs_received',
    'Nueva PQRS desde la tablet',
    'Llegó ' || case v_kind when 'peticion' then 'una petición' when 'queja' then 'una queja'
                            when 'reclamo' then 'un reclamo' else 'una sugerencia' end
      || '. Ábrela en Gestión → PQRS.',
    '/manage/pqrs', jsonb_build_object('pqrs_id', p_id));

  return jsonb_build_object('result', 'saved');
end;
$$;

-- =====================================================================
-- 8. LIMPIEZA DIARIA
-- =====================================================================
create or replace function private.job_kiosk_cleanup()
returns void
language sql security definer set search_path = ''
as $$
  delete from public.kiosk_lookups where at < now() - interval '2 days';
  -- Vinculaciones que nunca se usaron.
  delete from public.kiosk_devices
  where token_hash is null and paired_at is null and revoked_at is null
    and pair_expires_at < now() - interval '1 day';
$$;

select cron.schedule('rokbox-kiosk-cleanup', '0 9 * * *', 'select private.job_kiosk_cleanup()');

-- =====================================================================
-- 9. PERMISOS
-- =====================================================================
-- Supabase concede EXECUTE a anon y authenticated por defecto: se quita todo y se da solo lo previsto.
revoke all on function private.kiosk_hash(text) from public, anon, authenticated;
revoke all on function private.kiosk_device(text) from public, anon, authenticated;
revoke all on function private.kiosk_retry(timestamptz, interval) from public, anon, authenticated;
revoke all on function private.kiosk_document(text) from public, anon, authenticated;
revoke all on function private.kiosk_first_name(text) from public, anon, authenticated;
revoke all on function private.kiosk_clean_text(text) from public, anon, authenticated;
revoke all on function private.job_kiosk_cleanup() from public, anon, authenticated;

revoke all on function public.create_kiosk_pairing(text) from public, anon, authenticated;
revoke all on function public.revoke_kiosk_device(uuid) from public, anon, authenticated;
revoke all on function public.set_pqrs_status(uuid, boolean) from public, anon, authenticated;
grant execute on function public.create_kiosk_pairing(text) to authenticated;
grant execute on function public.revoke_kiosk_device(uuid) to authenticated;
grant execute on function public.set_pqrs_status(uuid, boolean) to authenticated;

revoke all on function public.kiosk_pair(text) from public, anon, authenticated;
revoke all on function public.kiosk_membership_lookup(text, text) from public, anon, authenticated;
revoke all on function public.kiosk_submit_pqrs(text, uuid, text, text, text, timestamptz)
  from public, anon, authenticated;
grant execute on function public.kiosk_pair(text) to anon, authenticated;
grant execute on function public.kiosk_membership_lookup(text, text) to anon, authenticated;
grant execute on function public.kiosk_submit_pqrs(text, uuid, text, text, text, timestamptz) to anon, authenticated;
