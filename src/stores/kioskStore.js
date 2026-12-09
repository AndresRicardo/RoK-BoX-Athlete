import { create } from 'zustand';
import { supabase } from '../supabase/client';

// Tablet del box (RöK BoX Kiosco, D53): PQRS que llegan desde la tablet y las tablets vinculadas.
// Los permisos viven en la base: el staff lee las PQRS; solo los socios ven y manejan las tablets.

async function rpc(name, args) {
  const { data, error } = await supabase.rpc(name, args);
  if (error) throw new Error(error.message);
  return data;
}

async function query(builder) {
  const { data, error } = await builder;
  if (error) throw new Error(error.message);
  return data || [];
}

export const PQRS_KINDS = {
  peticion: 'Petición',
  queja: 'Queja',
  reclamo: 'Reclamo',
  sugerencia: 'Sugerencia',
  felicitacion: 'Felicitación',
};

// Nunca select('*'): token_hash y pair_code_hash no se le dan a nadie (la consulta fallaría).
const DEVICE_COLUMNS = 'id, name, created_at, paired_at, pair_expires_at, last_seen_at, revoked_at';

const useKioskStore = create(() => ({
  // Todas las nuevas (para que el número coincida con el de Gestión) y las últimas 200 atendidas.
  fetchPqrs: async () => {
    const select = '*, members(id, full_name)';
    const [fresh, attended] = await Promise.all([
      query(supabase.from('pqrs').select(select).eq('status', 'new').order('received_at', { ascending: false }).limit(1000)),
      query(supabase.from('pqrs').select(select).eq('status', 'attended').order('attended_at', { ascending: false }).limit(200)),
    ]);
    return [...fresh, ...attended];
  },

  countNewPqrs: async () => {
    const { count, error } = await supabase.from('pqrs').select('id', { count: 'exact', head: true }).eq('status', 'new');
    if (error) throw new Error(error.message);
    return count || 0;
  },

  setPqrsStatus: async (id, attended) => rpc('set_pqrs_status', { p_id: id, p_attended: attended }),

  fetchDevices: async () =>
    query(supabase.from('kiosk_devices').select(DEVICE_COLUMNS).order('created_at', { ascending: false })),

  createPairing: async (name) => rpc('create_kiosk_pairing', { p_name: name }),

  revokeDevice: async (id) => rpc('revoke_kiosk_device', { p_device_id: id }),
}));

export default useKioskStore;
