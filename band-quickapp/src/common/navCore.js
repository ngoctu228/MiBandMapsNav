// Pure JS navigation state formatter & storage helpers for Xiaomi Vela JS engine.

const STORAGE_NAV_KEY = 'miband_nav_state_v1'

export const DIR_META = {
  straight: { arrow: '↑', color: '#38bdf8', label: 'ĐI THẲNG' },
  turn_left: { arrow: '←', color: '#facc15', label: 'RẼ TRÁI' },
  turn_right: { arrow: '→', color: '#facc15', label: 'RẼ PHẢI' },
  slight_left: { arrow: '↖', color: '#a3e635', label: 'CHẾCH TRÁI' },
  slight_right: { arrow: '↗', color: '#a3e635', label: 'CHẾCH PHẢI' },
  sharp_left: { arrow: '↙', color: '#fb923c', label: 'NGOẶT TRÁI' },
  sharp_right: { arrow: '↘', color: '#fb923c', label: 'NGOẶT PHẢI' },
  u_turn: { arrow: '↺', color: '#f87171', label: 'QUAY ĐẦU' },
  roundabout: { arrow: '↻', color: '#fbbf24', label: 'VÒNG XUYẾN' },
  merge: { arrow: '⤴', color: '#38bdf8', label: 'NHẬP LÀN' },
  ramp: { arrow: '⤴', color: '#38bdf8', label: 'RẼ NHÁNH' },
  arrive: { arrow: '★', color: '#22c55e', label: 'TỚI ĐÍCH' }
}

export function formatDistance(meters) {
  const m = Math.max(0, Math.round(Number(meters) || 0))
  if (m >= 1000) {
    return `${(m / 1000).toFixed(1)} km`
  }
  return `${m} m`
}

export function createIdleNavState() {
  return {
    active: false,
    seq: 0,
    dir: 'straight',
    arrow: '↑',
    accentColor: '#38bdf8',
    dist: 0,
    distText: '--',
    act: 'CHỜ LỘ TRÌNH',
    road: 'Mở MiBand Nav trên iPhone',
    nextArrow: '',
    nextRoad: '',
    eta: '--',
    rem: 0,
    remText: '--',
    spd: 0,
    src: 'BLE',
    stepDist: 300,
    progressPct: 0,
    updatedAt: 0
  }
}

export function normalizeNavPayload(msg, prevState) {
  const prev = prevState || createIdleNavState()
  const dirKey = typeof msg.dir === 'string' && DIR_META[msg.dir] ? msg.dir : 'straight'
  const meta = DIR_META[dirKey]

  const nextDirKey = typeof msg.nextDir === 'string' && DIR_META[msg.nextDir] ? msg.nextDir : ''
  const nextMeta = nextDirKey ? DIR_META[nextDirKey] : null

  const dist = Math.max(0, Math.round(Number(msg.dist) || 0))
  const rem = Math.max(0, Math.round(Number(msg.rem) || 0))
  const spd = Math.max(0, Math.round(Number(msg.spd) || 0))
  const stepDist = Math.max(dist, Number(msg.stepDist) || prev.stepDist || 300, 50)
  const rawPct = Math.round(((stepDist - dist) / stepDist) * 100)
  const progressPct = Math.max(0, Math.min(100, rawPct))

  return {
    active: true,
    seq: Number(msg.seq || (prev.seq + 1)),
    dir: dirKey,
    arrow: meta.arrow,
    accentColor: meta.color,
    dist,
    distText: dirKey === 'arrive' && dist <= 15 ? 'ĐÍCH' : formatDistance(dist),
    act: String(msg.act || meta.label).slice(0, 18),
    road: String(msg.road || '').trim() || 'Đang dẫn đường',
    nextArrow: nextMeta ? nextMeta.arrow : '',
    nextRoad: String(msg.nextRoad || '').trim(),
    eta: String(msg.eta || '--'),
    rem,
    remText: rem > 0 ? formatDistance(rem) : '--',
    spd,
    src: String(msg.src || 'GPS'),
    stepDist,
    progressPct,
    updatedAt: Math.floor(Date.now() / 1000)
  }
}

export function getStorageKey() {
  return STORAGE_NAV_KEY
}
