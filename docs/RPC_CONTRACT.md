# Contrato de datos de gestión (Supabase)

Referencia para la app y el bridge. Los tipos completos generados están en
[`supabase/types/database.types.ts`](../supabase/types/database.types.ts) (regenerar con
`supabase gen types typescript --linked > supabase/types/database.types.ts`).

- Montos en COP, `numeric(12,2)`.
- Fechas `timestamptz`, con hora de negocio `America/Bogota`.
- Errores de los RPC:

  | `errcode` | Significado |
  |---|---|
  | `42501` | Permiso denegado |
  | `22023` | Dato inválido |
  | `P0002` | No encontrado |

  El `message` viene en español, listo para mostrar al usuario.

## Roles
- `user_roles`: `partner`, `coach`, `bridge`. Cada usuario lee sus propios roles; un socio lee todos.
- **Atleta** = usuario autenticado sin rol de gestión.

| RPC | Quién | Qué hace |
|---|---|---|
| `set_user_role(p_user_id, p_role, p_grant)` | socio | Da o quita un rol. No permite quitar el último socio. Quitar `partner` deja libre su socio (`partners.user_id = null`). |
| `assign_partner_account(p_partner_id, p_user_id)` | socio | Da el rol de socio a la cuenta y la asocia al socio. Si el socio tenía otra cuenta, esa pierde el rol de socio. Error 22023 si el socio no existe o está inactivo, si la cuenta ya es de otro socio o si quien llama intenta pasar su propio socio a otra cuenta. |
| `claim_role_invites()` | cualquiera | Aplica las invitaciones pendientes para el email del usuario. La app lo llama al iniciar sesión. |

`role_invites (email, roles[], partner_id)`: la escriben los socios. Se aplica sola cuando se crea la cuenta con ese email.

## Lecturas principales

| Vista / tabla | Contenido | Quién lee |
|---|---|---|
| `membership_status` | Una fila por miembro con el estado de su membresía. Ver detalle abajo. | Atleta: la suya. Staff: todas. |
| `debt_summary` | Deudas, más `member_name` y `status` (`pending`/`partial`/`paid`/`voided`) | Atleta: las suyas. Staff: todas. |
| `debtor_summary` | Una fila por miembro con saldo: `balance`, `open_debts`, `oldest_debt_at`, `phone`, `last_reminder_at`, `last_reminder_by`, `reminders_count` | Staff (un atleta solo vería su fila, sin recordatorios) |
| `app_settings` | Ajustes del box por clave: `debt_reminder_template`, `membership_reminder_template`, `payment_instructions`, `payment_whatsapp` | Lee el staff (los atletas vinculados, solo las dos de pago); escriben los socios |
| `membership_reminder_summary` | Una fila por miembro con membresía por vencer o vencida: `plan_name`, `valid_until`, `days_left`, `status`, `phone`, `debt_balance`, `last_reminder_at`, `last_reminder_by`, `reminded_this_period`, `push_sent_at` | Staff (un atleta solo vería su fila, sin recordatorios) |
| `payment_reports` | Pagos reportados por atletas (D52): `amount`, `covers_membership`, `covers_debt`, `payment_method`, `account_label`, `receipt_path` (bucket privado `payment-receipts`), `note`, `status` (`pending`/`approved`/`rejected`/`cancelled`), `review_note`, `renewal_id`, `membership_amount`, `debt_amount` | Atleta: los suyos. Staff: todos. Solo se escribe por RPC. |
| `payment_accounts` | Medios de pago del box: `label`, `account_number`, `holder_name`, `holder_document`, `notes`, `qr_path` (bucket privado `payment-qr`), `sort_order`, `is_active` | Staff: todos. Atletas vinculados: los activos. Escriben los socios (auditado). |
| `debt_items`, `debt_payments` | Detalle de cada deuda | Igual que `debt_summary` |
| `membership_renewals` | Historial, incluidas las pendientes de pago | Atleta: las suyas. Staff: todas. |
| `class_usages` | Consumos de tiquetera | Atleta: los suyos. Staff: todos. |
| `membership_plans`, `products` | Catálogos | Cualquier usuario autenticado |
| `partners` | Socios y porcentajes | Staff (para elegir quién recibe el dinero) |
| `expenses`, `incomes`, `partner_transfers`, `settlement_list`, `expense_categories`, `audit_log`, `role_invites` | Finanzas y administración | Solo socios |
| `access_commands`, `bridge_status` | Cola y estado del bridge | Staff y bridge |
| `notifications` | Avisos del usuario | El destinatario |

**Columnas de `membership_status`:**
- `status`: `active`, `expiring_soon`, `overdue`, `disabled`, `no_classes` o `no_membership`.
- `days_left` y `classes_left`.
- `debt_balance`.
- `has_pending_payment`.
- `hik_sync_pending`.

## Miembros y vínculo

| RPC | Quién | Notas |
|---|---|---|
| `upsert_member(p_id?, p_full_name, p_document_id, p_phone, p_email, p_notes)` | staff | Sin `p_id` crea un miembro; con `p_id` edita solo los campos que se envíen. Si el miembro está en HCAC, un cambio de cédula encola `update_person` (D48); allá solo se aceptan números, así que una cédula con letras falla con un mensaje claro. |
| `request_member_link(p_document)` | atleta | Normaliza la cédula. Falla si la cuenta ya está vinculada. |
| `review_member_link(p_request_id, p_approve, p_note?, p_member_id?)` | staff | Falla con un mensaje claro si la cédula o la cuenta ya están vinculadas. Con `p_member_id`, el miembro elegido recibe la cédula de la solicitud (y HCAC también, D48); falla si ya tiene otra cédula, otra cuenta o si la cédula es de otro miembro. Sin `p_member_id` y sin miembro con esa cédula, lo crea. |

## Membresías

| RPC | Quién | Notas |
|---|---|---|
| `renew_membership(p_member_id, p_plan_id, p_payment_method, p_received_by_partner, p_discount=0, p_discount_reason?, p_note?)` | staff | Si el plan sigue vigente, continúa desde el fin actual. Si hay descuento, exige el motivo. Exige el socio receptor cuando el monto es mayor que 0. Genera el ingreso y encola el comando para HikCentral. |
| `complete_pending_renewal(p_renewal_id, p_amount, p_payment_method, p_received_by_partner, p_plan_id?, p_note?)` | socio | Registra el pago de una renovación hecha en HikCentral y genera el ingreso. |
| `void_renewal(p_renewal_id, p_reason)` | socio | Anula la renovación y su ingreso, y recalcula la membresía sin ella: parte de `prev_membership` y vuelve a aplicar en orden las renovaciones activas posteriores (con `duration_months`/`duration_days`) y las clases descontadas, que cuentan mientras quepan en la tiquetera de ese momento; las demás se deshacen. Si hay una renovación activa posterior hecha en HikCentral, o falta la foto, solo anula el ingreso (D44, D45). |
| `set_membership_validity(p_member_id, p_valid_from, p_valid_until)` | socio | Corrección manual de fechas. |
| `set_member_access(p_member_id, p_enabled)` | socio | Bloquea o desbloquea el acceso. En HCAC, bloquear pone `EndDate` en el momento del bloqueo; desbloquear restaura la vigencia (D35). |
| `use_class(p_member_id)` / `undo_class_usage(p_usage_id)` | staff | Descuenta o devuelve una clase de la tiquetera. Al llegar a 0 encola el bloqueo en HikCentral. |

`payment_method`: `cash`, `nequi`, `daviplata`, `bre_b`, `transfer`, `card` u `other`.

## Deudas y ventas

| RPC / tabla | Quién | Notas |
|---|---|---|
| `create_debt(p_member_id, p_concept, p_items)` | staff | `p_items` es un arreglo de objetos `{product_id?, name?, quantity, unit_price?, delivery_status?, note?}`. Si viene `product_id`, el nombre y el precio salen del catálogo. |
| `void_debt(p_debt_id, p_reason)` | staff | Falla si la deuda tiene abonos activos. |
| `insert debt_payments {debt_id, amount, payment_method, received_by_partner, note?}` | staff | Rechaza abonos mayores al saldo. Genera el ingreso automáticamente. |
| `update debt_items / debt_payments set deleted_at` | staff | Borrado lógico. Recalcula los totales y anula el ingreso. |
| `register_sale(p_product_id, p_quantity, p_payment_method, p_received_by_partner, p_unit_price?, p_note?)` | staff | Venta de contado, registrada como ingreso `sale`. |
| `log_debt_reminder(p_member_id)` | staff | Registra un recordatorio por WhatsApp con el saldo calculado en el servidor (D41). Falla si el miembro no tiene saldo. `debt_reminders` no admite escritura directa. |
| `report_payment(p_amount, p_covers_membership, p_covers_debt, p_payment_method, p_payment_account_id, p_receipt_path, p_note?)` | atleta vinculado | Reporta un pago (D52). El comprobante debe estar subido en `payment-receipts/<uid>/…`; no acepta efectivo, comprobantes repetidos ni más de 3 en revisión. Avisa a socios y coaches (`payment_reported`). |
| `cancel_payment_report(p_report_id)` | el atleta que lo reportó | Cancela un reporte suyo en revisión. |
| `approve_payment_report(p_report_id, p_received_by_partner, p_payment_method, p_plan_id?, p_membership_amount?, p_debt_amount?, p_note?)` | staff | Con plan: `renew_membership` con descuento = precio − valor cobrado. Con abono: `debt_payments` de la deuda más antigua a la más reciente (no puede superar el saldo). Deja el reporte `approved` con `renewal_id`, `membership_amount` y `debt_amount`. |
| `reject_payment_report(p_report_id, p_reason)` | staff | Lo deja `rejected` y le envía el motivo al atleta (`payment_reviewed`). |
| `log_membership_reminder(p_member_id)` | staff | Registra un recordatorio de mensualidad por WhatsApp con la vigencia actual (D50). Falla (`22023`) si la membresía no está por vencer ni vencida. `membership_reminders` no admite escritura directa. |
| `upsert/delete app_settings {key: 'debt_reminder_template', value}` | socio | Plantilla del mensaje con `{nombre}`, `{total}` y `{detalle}`. Sin fila = plantilla por defecto de la app. Auditada. |

## Caja y cuadres (solo socios)
- **`expenses` e `incomes`:** se insertan y editan directamente. RLS solo permite tocar los propios y, en ingresos, solo los de `source` `manual` o `sale`. El borrado es `deleted_at = now()`.
- **`partner_transfers`:** entregas de dinero entre socios. Solo las edita quien entregó.

| RPC | Notas |
|---|---|
| `calculate_settlement(p_start date, p_end date, p_reserve_fund=0, p_declared_cash jsonb={})` | Devuelve `{total_income, box_expenses, reserve_fund, net_profit, partners[], transfers[], has_cash_differences}`. Ver detalle abajo. |
| `save_settlement(p_title?, p_start, p_end, p_reserve_fund, p_declared_cash, p_notes?)` | Guarda una foto inmutable del cuadre. |
| `set_settlement_transfer_paid(p_settlement_id, p_index, p_paid)` | Marca o desmarca un pago. Entre socios crea o anula un `partner_transfers` asociado al cuadre, que no afecta cuadres futuros. |
| `delete_settlement(p_settlement_id)` | Borrado lógico. |

Detalle de `calculate_settlement`:
- `p_declared_cash` es un objeto `{"<partner_id>": monto}`.
- Cada socio en `partners[]` trae: `income_collected`, `box_expenses_paid`, `personal_expenses`, `transfers_given`, `transfers_received`, `expected_cash`, `declared_cash`, `cash_difference`, `gross_share` y `net_balance`.
- Cada elemento de `transfers[]` trae: `from_partner_id`, `from_name`, `to_partner_id`, `to_name`, `to_reserve`, `amount` y `paid_at`.

`settlement_list` incluye `modified_after = true` si algún movimiento del periodo cambió después de guardar el cuadre.

### Cuadre manual (D42)

| RPC | Quién | Notas |
|---|---|---|
| `calculate_manual_settlement(p_start, p_end, p_reserve_fund, p_partners)` | socio | `p_partners` = `{"<partner_id>": {income_collected, box_expenses_paid, personal_expenses, transfers_given, transfers_received, declared_cash?}}`. Lo que falte cuenta como 0. Rechaza socios desconocidos o inactivos, campos desconocidos, textos y montos negativos. Devuelve lo mismo que `calculate_settlement` más `is_manual: true` y `transfers_mismatch`. |
| `save_manual_settlement(p_title, p_start, p_end, p_reserve_fund, p_partners, p_notes)` | socio | Guarda con `is_manual = true`. Título por defecto "Cuadre manual AAAA-MM-DD a AAAA-MM-DD". |

`calculate_settlement` también devuelve `is_manual: false` y `transfers_mismatch`. En `settlement_list`, `modified_after` siempre es falso para un cuadre manual.

## Bridge (solo el rol `bridge`)

| RPC | Notas |
|---|---|
| `claim_next_access_command()` | Toma el comando pendiente más antiguo (`skip locked`). Devuelve una fila con `id` nulo si no hay. |
| `complete_access_command(p_command_id, p_ok, p_error?)` | Con `p_ok` y `set_validity`, registra el estado confirmado en HCAC (`hik_*`). Si falla, reintenta hasta 5 veces y luego queda `failed`, con aviso a los socios que dice qué no llegó. |
| `bridge_heartbeat(p_agent_version?, p_hik_version?, p_persons_count?, p_error?)` | Señal de vida. |
| `bridge_sync_persons(p_persons jsonb, p_full_snapshot=true)` | Recibe un arreglo de `{hik_person_id, person_code, full_name, phone, valid_from, valid_until}`. Devuelve `{created, adopted, extended, changed, skipped, deactivated}`. |

Payloads de los comandos que entrega `claim_next_access_command`:

| `command` | `payload` |
|---|---|
| `set_validity` | `{valid_from, valid_until}` |
| `update_person` | `{document_id}`: el bridge lo escribe en el campo personalizado "Cc" de la persona (D48). |

El bloqueo también se aplica como `set_validity`, con `valid_until` igual al momento del bloqueo (D35). La app no crea personas en HikCentral (D36): un miembro sin `hik_person_id` no genera comandos hasta que el pull lo vincule por cédula, y entonces se le envía la vigencia que tiene en la app.

`update_person` se encola solo cuando staff cambia la cédula de un miembro con `hik_person_id` (la que el bridge trae de HCAC no se devuelve). Un cambio pendiente se actualiza en vez de duplicarse, y los barridos que reemplazan la vigencia pendiente no lo cancelan.

## Notificaciones push

| RPC / tabla | Quién | Notas |
|---|---|---|
| `register_push_subscription(p_endpoint, p_p256dh, p_auth, p_user_agent?)` | cualquier usuario | Registra el dispositivo a nombre del usuario actual. Si el endpoint era de otra cuenta (mismo teléfono), pasa a la actual. |
| `delete push_subscriptions where endpoint = …` | el dueño | Desactivar en este teléfono o cerrar sesión. |
| `notification_preferences (user_id, disabled_types[])` | el dueño | Tipos apagados: no se crean en la campana (avisos del sistema) y no se envían por push. Los sociales (`like`, `comment`, `follow`) siguen en la campana y solo se apaga su push. |
| `claim_push_batch(p_limit)` | solo `service_role` (send-push) | Marca `pushed_at` y devuelve los avisos a enviar; descarta los de más de un día. |

## Comunicados (D49)

| RPC / tabla | Quién | Notas |
|---|---|---|
| `announcements` (select) | todos | La RLS devuelve los publicados y vigentes de la audiencia del usuario (`all`, o `active_members` si su membresía está vigente). A staff le devuelve todos (programados, vencidos y borrados); la app filtra. |
| `announcement_list` (vista) | staff | Comunicados con `author_name`, `seen_count` y `status` (`scheduled`, `active`, `expired`, `deleted`). |
| `save_announcement(p_id?, p_kind, p_title, p_body, p_event_at?, p_visible_until?, p_audience, p_publish_at?, p_notify, p_remind)` | staff | Sin `p_id` crea; con `p_id` edita. `p_kind`: `notice`, `event`, `schedule`. Título 3–80 y mensaje 1–500 caracteres. Si la hora de envío ya llegó, publica en el acto: avisos `announcement` a los destinatarios (menos el autor y el bridge; socios y coaches siempre). `p_visible_until` por defecto: fin del día del evento o 7 días. `p_remind` exige `p_event_at`. Editar uno enviado corrige el texto en la campana y no reenvía. |
| `delete_announcement(p_id)` | staff | Borrado lógico; quita sus avisos de la campana de todos. |
| `mark_announcements_seen(p_ids)` | cualquier usuario | Registra que los vio (una vez por usuario), solo los que puede ver. |


## Tablet del box — RöK BoX Kiosco (D53)

La tablet (Android 4.1) llama por **POST** a `/rest/v1/rpc/kiosk_*` con la cabecera `apikey` (la clave pública, la misma
de la PWA) y su **token**. El token solo sirve en esas tres funciones: con él no se lee ninguna tabla. `anon` no tiene
privilegios en `members`, `memberships` ni `membership_status`.

| RPC | Quién | Qué hace |
|---|---|---|
| `kiosk_pair(p_code)` | tablet (anon) | Cambia el código de 8 dígitos (un solo uso, 10 min) por el token (43 caracteres base64url; solo se guarda su SHA-256). 20 códigos errados en 10 min (de cualquiera) → `rate_limited` 2 min para todos, sin anular el código. Avisa `kiosk_paired` a los socios. |
| `kiosk_membership_lookup(p_token, p_document)` | tablet | Cédula (se dejan solo `0-9A-Za-z-`) → `{result:"found", first_name, status, days_left, classes_left}` o `{result:"not_found"}`. Ver tabla de estados abajo. Topes por tablet (ventana deslizante): 10 por minuto y 200 por hora; con 20 no encontradas en los últimos 15 min, "modo lento" de 2 por minuto (se pasa solo). La tablet espera lo que pide `retry_seconds`, como máximo 15 min, y vuelve a preguntar. El registro de consultas (`kiosk_lookups`) no guarda la cédula y se borra a los 2 días. |
| `kiosk_submit_pqrs(p_token, p_id, p_kind, p_message, p_document?, p_created_at?)` | tablet | `p_id` = UUID generado en la tablet (R6). `p_kind`: `peticion`, `queja`, `reclamo`, `sugerencia`. Mensaje de 10–1000 caracteres tras limpiar control e invisibles (y ≥ 5 no blancos). Cédula válida → miembro (o la cédula si no es de nadie); vacía o mal escrita → anónima. Mismo tipo, texto y persona (la misma cédula, o anónima) de la misma tablet en 10 min → `duplicate` (0034). Las anónimas llegan con la hora redondeada (la tablet la redondea). `p_created_at` (ISO con desfase) se usa si no es futuro ni de hace más de 30 días. Topes: 30 por hora, 100 por día. Aviso `pqrs_received` a socios y coaches, máximo uno cada 15 min, sin el texto. La respuesta no dice si la cédula existe. |
| `create_kiosk_pairing(p_name)` | socio | `{device_id, code, expires_at, server_now}`. El código se muestra una sola vez. |
| `revoke_kiosk_device(p_device_id)` | socio | Quita el acceso (el token deja de servir al instante). Una vinculación nunca usada se borra de la lista. |
| `set_pqrs_status(p_id, p_attended)` | staff | Marca o desmarca atendida. Si ya estaba así, no cambia quién ni cuándo. |
| `kiosk_devices` (select) | socio | Solo las columnas `id, name, created_at, created_by, paired_at, pair_expires_at, last_seen_at, revoked_at, revoked_by` (nunca `select *`: los hashes no se conceden). |
| `pqrs` (select) | staff | Con `members(full_name)`. `is_anonymous` se guarda al recibirla. La cédula "con mi cédula" **no está verificada**. |

**Respuestas de la tablet:** siempre HTTP 200 con `result`.

| `result` | Qué hace la tablet |
|---|---|
| `found`, `not_found`, `saved`, `duplicate`, `paired` | Éxito |
| `rate_limited` + `retry_seconds` | Espera y reintenta |
| `unauthorized` | Token revocado o falso: deja de reintentar y pide vincular otra vez en el modo admin |
| `invalid` + `message` | Descarta, no reintenta |
| HTTP 400 de PostgREST (id que no es UUID, fecha mal escrita, `\u0000`) | Descarta (la tablet valida antes de enviar) |
| Otro error HTTP o de red | Transitorio: reintenta |

**Estados de la consulta (R1, R1b):**

| `status` | Cuándo | Números |
|---|---|---|
| `active` / `expiring_soon` | vigente | `days_left` (≥ 0), o `classes_left` si es tiquetera |
| `overdue` | vencida | ninguno |
| `no_classes` | tiquetera sin clases | `classes_left` = 0 |
| `reception` | sin membresía, bloqueado o miembro inactivo | ninguno (sí `first_name`) |

`first_name`: del perfil de la app si está vinculado; si no, la primera palabra con letras de `full_name` (en HikCentral
el nombre va primero, D53), máximo 20 caracteres.
