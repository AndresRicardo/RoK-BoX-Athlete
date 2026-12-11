import { useEffect, useState } from 'react';
import useManageStore from '../../stores/manageStore';
import useProfileStore from '../../stores/profileStore';
import {
  Sheet, Field, Select, TextInput, TextArea, MoneyInput, PaymentMethodSelect, PartnerSelect,
  Button, ErrorBox, Money, Segmented, useAction, inputClass,
} from './ui';
import { bogotaDate, formatDate, periodEndDate } from '../../utils/dates';

export function planDuration(plan) {
  if (!plan) return '';
  const parts = [];
  if (plan.duration_months) parts.push(`${plan.duration_months} ${plan.duration_months === 1 ? 'mes' : 'meses'}`);
  if (plan.duration_days) parts.push(`${plan.duration_days} ${plan.duration_days === 1 ? 'día' : 'días'}`);
  const duration = parts.join(' y ');
  return plan.kind === 'class_pack' ? `${plan.class_count} clases · vigencia máx. ${duration}` : duration;
}

// Renovar la membresía de un miembro (renew_membership). El ingreso y el comando
// hacia HikCentral se generan en la base. El inicio se elige (D54): hoy, el vencimiento
// actual o fechas a mano (solo socios).
export default function RenewSheet({ open, status, onClose, onDone }) {
  const { plans, partners, myPartnerId, renewMembership } = useManageStore();
  const isPartner = useProfileStore((state) => state.isPartner);
  const activePlans = plans.filter((p) => p.is_active);
  const [planId, setPlanId] = useState('');
  const [discount, setDiscount] = useState('');
  const [discountReason, setDiscountReason] = useState('');
  const [method, setMethod] = useState('cash');
  const [partnerId, setPartnerId] = useState('');
  const [note, setNote] = useState('');
  const [startMode, setStartMode] = useState('today');
  const [customFrom, setCustomFrom] = useState('');
  const [customUntil, setCustomUntil] = useState('');
  const { run, busy, error } = useAction();

  const today = bogotaDate();
  const expiryDate = status?.valid_until ? bogotaDate(status.valid_until) : null;
  const isValid = Boolean(status?.valid_until) && new Date(status.valid_until) > new Date();

  useEffect(() => {
    if (!open) return;
    const current = activePlans.find((p) => p.id === status?.plan_id);
    setPlanId(current?.id || activePlans[0]?.id || '');
    setDiscount('');
    setDiscountReason('');
    setMethod('cash');
    setPartnerId(myPartnerId || partners.find((p) => p.is_active)?.id || '');
    setNote('');
    // Por defecto, lo de siempre: si sigue vigente, continúa desde el vencimiento; si no, hoy.
    setStartMode(isValid ? 'expiry' : 'today');
    setCustomFrom('');
    setCustomUntil('');
    // eslint-disable-next-line react-hooks/exhaustive-deps
  }, [open]);

  const plan = plans.find((p) => p.id === planId);
  const price = Number(plan?.price || 0);
  const amount = Math.max(0, price - Number(discount || 0));

  // Misma cuenta que el servidor (private.period_end): la vigencia llega hasta las 23:59:59
  // del día final. Es solo una vista previa: las fechas definitivas las calcula la base.
  const planEnd = (from) => (plan ? periodEndDate(from, plan.duration_months, plan.duration_days) : '');
  const startOn = startMode === 'custom' ? customFrom : startMode === 'expiry' ? expiryDate : today;
  const endOn = startMode === 'custom' ? customUntil : startOn ? planEnd(startOn) : '';
  const datesError = !startOn || !endOn
    ? 'Elige las fechas.'
    : endOn < startOn
      ? 'La fecha final es anterior a la inicial.'
      : null;
  // Pago atrasado (D54): el periodo pagado ya terminó y la membresía sigue vencida.
  const coversPastPeriod = !datesError && endOn < today;

  const modeOptions = [
    ['today', 'Desde hoy'],
    ...(expiryDate ? [['expiry', 'Desde vencimiento']] : []),
    ...(isPartner ? [['custom', 'Elegir fechas']] : []),
  ];

  const changeMode = (mode) => {
    if (mode === 'custom' && !customFrom) {
      // Arranca con las fechas que se estaban viendo, para ajustarlas.
      setCustomFrom(startOn || today);
      setCustomUntil(endOn || planEnd(today));
    }
    setStartMode(mode);
  };

  const submit = () => run(async () => {
    if (!planId) throw new Error('Elige un plan.');
    if (datesError) throw new Error(datesError);
    if (Number(discount || 0) > price) throw new Error('El descuento no puede superar el precio.');
    if (Number(discount || 0) > 0 && !discountReason.trim()) throw new Error('Escribe el motivo del descuento.');
    if (amount > 0 && !partnerId) throw new Error('Elige el socio que recibe el dinero.');
    await renewMembership({
      memberId: status.member_id,
      planId,
      paymentMethod: method,
      partnerId: amount > 0 ? partnerId : null,
      discount: Number(discount || 0),
      discountReason,
      note,
      startMode,
      startOn,
      endOn,
    });
    onDone?.();
    onClose();
  });

  return (
    <Sheet
      open={open}
      title={`Renovar · ${status?.full_name || ''}`}
      onClose={onClose}
      footer={(
        <Button className="w-full py-3" disabled={busy || !planId || Boolean(datesError)} onClick={submit}>
          {busy ? 'Renovando...' : <>Renovar por <Money value={amount} /></>}
        </Button>
      )}
    >
      <Field label="Plan" hint={planDuration(plan)}>
        <Select value={planId} onChange={(e) => setPlanId(e.target.value)}>
          {activePlans.length === 0 && <option value="">No hay planes activos</option>}
          {activePlans.map((p) => (
            <option key={p.id} value={p.id}>
              {p.name} · {new Intl.NumberFormat('es-CO').format(p.price)}
            </option>
          ))}
        </Select>
      </Field>

      <Field label="Inicio de la vigencia">
        <Segmented options={modeOptions} value={startMode} onChange={changeMode} />
      </Field>

      {startMode === 'custom' && (
        <div className="grid grid-cols-2 gap-3">
          <Field label="Desde">
            <input type="date" value={customFrom} onChange={(e) => setCustomFrom(e.target.value)} className={`${inputClass} text-xs`} />
          </Field>
          <Field label="Vence">
            <input type="date" value={customUntil} onChange={(e) => setCustomUntil(e.target.value)} className={`${inputClass} text-xs`} />
          </Field>
        </div>
      )}

      <div className="p-3 rounded-xl bg-[#0A0A0C] border border-white/5 text-xs text-gray-300 space-y-1">
        {datesError ? (
          <p className="text-orange-400">{datesError}</p>
        ) : (
          <p>
            Del <strong className="text-white">{formatDate(startOn, { withYear: true })}</strong> al{' '}
            <strong className="text-white">{formatDate(endOn, { withYear: true })}</strong>.
          </p>
        )}
        {status?.valid_until && (
          <p className="text-gray-400">
            {isValid ? 'Vigente' : 'Vencida'} hasta el {formatDate(expiryDate, { withYear: true })}.
            {startMode === 'today' && isValid && ' La nueva vigencia reemplaza la actual.'}
            {startMode === 'expiry' && !isValid && ' Los días vencidos cuentan dentro del plan.'}
            {startMode === 'custom' && isValid && endOn && endOn < expiryDate && ' Termina antes que la vigencia actual.'}
          </p>
        )}
        {coversPastPeriod && (
          <p className="text-orange-400">
            Pago atrasado: este periodo ya terminó, así que la membresía seguirá vencida (desde el{' '}
            {formatDate(endOn, { withYear: true })}). Para ponerla al día, renueva otra vez desde el vencimiento.
          </p>
        )}
      </div>

      <div className="grid grid-cols-2 gap-3">
        <Field label="Descuento">
          <MoneyInput value={discount} onChange={setDiscount} />
        </Field>
        <Field label="A pagar">
          <div className="px-3.5 py-2.5 rounded-xl bg-[#0A0A0C] border border-white/5">
            <Money value={amount} className="text-sm text-[#FFC815]" />
          </div>
        </Field>
      </div>
      {Number(discount || 0) > 0 && (
        <Field label="Motivo del descuento *">
          <TextInput value={discountReason} onChange={(e) => setDiscountReason(e.target.value)} placeholder="Ej. Precio especial familiar" />
        </Field>
      )}

      {amount > 0 && (
        <div className="grid grid-cols-2 gap-3">
          <Field label="Medio de pago">
            <PaymentMethodSelect value={method} onChange={setMethod} />
          </Field>
          <Field label="Recibe el dinero">
            <PartnerSelect partners={partners} value={partnerId} onChange={setPartnerId} allowEmpty />
          </Field>
        </div>
      )}

      <Field label="Nota">
        <TextArea value={note} onChange={(e) => setNote(e.target.value)} />
      </Field>

      {!status?.hik_person_id && (
        <p className="text-[11px] text-orange-400">
          Este miembro aún no está en HikCentral: la vigencia se enviará al torniquete cuando lo registren allá con su cédula.
        </p>
      )}
      <ErrorBox error={error} />
    </Sheet>
  );
}
