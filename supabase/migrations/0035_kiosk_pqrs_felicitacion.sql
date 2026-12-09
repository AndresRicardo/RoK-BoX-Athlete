-- 0035_kiosk_pqrs_felicitacion.sql — La tablet del box también recibe felicitaciones (pedido del dueño, 2026-12-09).
-- Nuevo tipo 'felicitacion' en public.pqrs y en kiosk_submit_pqrs. El resto de la función queda igual que en 0034.
-- Permisos: create or replace los conserva.

alter table public.pqrs drop constraint pqrs_kind_check;
alter table public.pqrs add constraint pqrs_kind_check
  check (kind in ('peticion', 'queja', 'reclamo', 'sugerencia', 'felicitacion'));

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

  if v_kind not in ('peticion', 'queja', 'reclamo', 'sugerencia', 'felicitacion') then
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

  if v_doc is not null then
    select id into v_member from public.members where document_id = v_doc;
  end if;

  -- Texto repetido en 10 min (doble envío desde la misma tablet): solo si también es la misma persona. Una anónima y
  -- otra "con mi cédula" con el mismo texto son dos PQRS distintas (red team CAO11-1: la segunda no se pierde).
  if exists (select 1 from public.pqrs
             where device_id = v_dev and kind = v_kind and message = v_message
               and is_anonymous = (v_doc is null)
               and member_id is not distinct from v_member
               and document_id is not distinct from (case when v_member is null then v_doc end)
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
                            when 'reclamo' then 'un reclamo' when 'felicitacion' then 'una felicitación'
                            else 'una sugerencia' end
      || '. Ábrela en Gestión → PQRS.',
    '/manage/pqrs', jsonb_build_object('pqrs_id', p_id));

  return jsonb_build_object('result', 'saved');
end;
$$;
