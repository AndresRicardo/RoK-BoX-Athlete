import { useCallback, useEffect, useState } from 'react';
import { Link } from 'react-router-dom';
import { Check, RotateCcw, UserX, User, Tablet, AlertTriangle } from 'lucide-react';
import useKioskStore, { PQRS_KINDS } from '../../stores/kioskStore';
import {
  ManageHeader, Card, Badge, Button, ErrorBox, Empty, Loading, Segmented, useAction,
} from '../../components/manage/ui';
import { formatDateTime } from '../../utils/dates';

const KIND_STYLE = {
  peticion: 'bg-sky-500/15 text-sky-400 border-sky-500/30',
  queja: 'bg-red-500/15 text-red-400 border-red-500/30',
  reclamo: 'bg-orange-500/15 text-orange-400 border-orange-500/30',
  sugerencia: 'bg-emerald-500/15 text-emerald-400 border-emerald-500/30',
  felicitacion: 'bg-yellow-500/15 text-yellow-400 border-yellow-500/30',
};

// Una PQRS que esperó en la tablet sin internet llega después de escrita.
const LATE_MS = 60 * 60 * 1000;

function Sender({ p }) {
  if (p.is_anonymous) {
    return (
      <span className="flex items-center gap-1.5 text-[11px] text-gray-400">
        <UserX className="w-3.5 h-3.5" /> Anónima
      </span>
    );
  }
  // La cédula la digita quien escribe: cualquiera puede poner la de otro (red team ABU9-2). Por eso "dice ser".
  return (
    <span className="flex flex-col gap-1 min-w-0 flex-1 basis-44">
      <span className="flex items-center gap-1.5 text-[11px] text-gray-400 min-w-0">
        <User className="w-3.5 h-3.5 shrink-0" />
        <span className="shrink-0">Dice ser</span>
        {p.members ? (
          <Link to={`/manage/members/${p.members.id}`} className="font-bold text-white truncate underline decoration-white/20">
            {p.members.full_name}
          </Link>
        ) : p.document_id ? (
          <span className="font-bold text-white truncate">cédula {p.document_id} (no registrada)</span>
        ) : (
          <span className="font-bold text-white truncate">un miembro que ya no está en la app</span>
        )}
      </span>
      <span className="flex items-center gap-1 text-[10px] font-bold text-amber-400">
        <AlertTriangle className="w-3 h-3 shrink-0" /> Sin verificar: confírmalo con la persona antes de actuar
      </span>
    </span>
  );
}

// Gestión → PQRS (D53): peticiones, quejas, reclamos, sugerencias y felicitaciones que llegan desde la tablet del box.
export default function Pqrs() {
  const { fetchPqrs, setPqrsStatus } = useKioskStore();
  const [rows, setRows] = useState(null);
  const [view, setView] = useState('new');
  const [busyId, setBusyId] = useState(null);
  const load = useAction();
  const action = useAction();

  const refresh = useCallback(async () => setRows(await fetchPqrs()), [fetchPqrs]);

  const loadRun = load.run;
  useEffect(() => {
    loadRun(refresh);
  }, [loadRun, refresh]);

  const toggle = async (p) => {
    setBusyId(p.id);
    await action.run(async () => {
      const updated = await setPqrsStatus(p.id, p.status !== 'attended');
      setRows((list) => list.map((r) => (r.id === p.id ? { ...r, ...updated } : r)));
    });
    setBusyId(null);
  };

  const newCount = rows ? rows.filter((r) => r.status === 'new').length : 0;
  const shown = rows ? rows.filter((r) => r.status === view) : [];

  return (
    <div className="flex flex-col gap-4 pb-8">
      <ManageHeader title="PQRS" subtitle="Gestión" />

      <Segmented
        options={[['new', `Nuevas${rows ? ` (${newCount})` : ''}`], ['attended', 'Atendidas']]}
        value={view}
        onChange={setView}
      />

      <ErrorBox error={load.error || action.error} />

      {!rows ? (
        load.error ? null : <Loading />
      ) : shown.length === 0 ? (
        <Empty title={view === 'new' ? 'No hay PQRS nuevas' : 'Aún no hay PQRS atendidas'}>
          {view === 'new' && 'Los atletas las dejan desde la tablet del box, anónimas o con su cédula.'}
        </Empty>
      ) : (
        <div className="flex flex-col gap-2">
          {shown.map((p) => {
            const late = new Date(p.received_at) - new Date(p.created_on_device) > LATE_MS;
            return (
              <Card key={p.id} className="flex flex-col gap-2">
                <div className="flex items-center justify-between gap-2">
                  <Badge className={KIND_STYLE[p.kind]}>{PQRS_KINDS[p.kind] || p.kind}</Badge>
                  <span className="text-[10px] text-gray-500 text-right">
                    {formatDateTime(p.created_on_device)}
                    {late && <span className="block">llegó {formatDateTime(p.received_at)}</span>}
                  </span>
                </div>
                <p className="text-sm text-white whitespace-pre-wrap break-words">{p.message}</p>
                <div className="flex flex-wrap items-end justify-between gap-2 pt-2 border-t border-white/5">
                  <Sender p={p} />
                  <Button
                    variant={p.status === 'attended' ? 'secondary' : 'primary'}
                    className="shrink-0"
                    disabled={busyId === p.id}
                    onClick={() => toggle(p)}
                  >
                    {p.status === 'attended'
                      ? <><RotateCcw className="w-3.5 h-3.5" /> Volver a nueva</>
                      : <><Check className="w-3.5 h-3.5" /> Marcar atendida</>}
                  </Button>
                </div>
                {p.status === 'attended' && p.attended_at && (
                  <span className="text-[10px] text-gray-500">Atendida el {formatDateTime(p.attended_at)}</span>
                )}
              </Card>
            );
          })}
        </div>
      )}

      <p className="flex items-center gap-1.5 text-[10px] text-gray-500">
        <Tablet className="w-3.5 h-3.5" /> Las anónimas no guardan ningún dato de quien las escribió.
      </p>
    </div>
  );
}
