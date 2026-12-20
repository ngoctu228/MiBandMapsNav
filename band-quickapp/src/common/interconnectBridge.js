import interconnect from '@system.interconnect'
import storage from '@system.storage'
import vibrator from '@system.vibrator'
import { createIdleNavState, normalizeNavPayload, getStorageKey } from './navCore'

const APP_VERSION = '0.9.0-beta'

const _root = typeof globalThis !== 'undefined' ? globalThis : {}
const _shared = _root.__mibandNavBridge || (_root.__mibandNavBridge = {
  conn: null,
  connected: false,
  rxCount: 0,
  lastEvent: 'Sẵn sàng chờ iPhone',
  navState: createIdleNavState(),
  listeners: []
})

function emit(eventName, detail) {
  const list = _shared.listeners
  for (let i = 0; i < list.length; i++) {
    try {
      list[i](eventName, detail || {})
    } catch (e) {
      // Ignore individual listener errors.
    }
  }
}

export function subscribeNavEvents(listener) {
  if (typeof listener !== 'function') return () => {}
  const list = _shared.listeners
  if (list.indexOf(listener) === -1) {
    list.push(listener)
  }
  return () => {
    const idx = list.indexOf(listener)
    if (idx >= 0) list.splice(idx, 1)
  }
}

export function getBridgeSnapshot() {
  return {
    version: APP_VERSION,
    connected: _shared.connected,
    rxCount: _shared.rxCount,
    lastEvent: _shared.lastEvent,
    navState: _shared.navState
  }
}

export function loadSavedNavState() {
  return new Promise(resolve => {
    try {
      storage.get({
        key: getStorageKey(),
        success: val => {
          if (val) {
            try {
              const parsed = JSON.parse(val)
              if (parsed && typeof parsed === 'object') {
                _shared.navState = parsed
              }
            } catch (e) {
              // Ignore corrupt cached JSON.
            }
          }
          resolve(_shared.navState)
        },
        fail: () => resolve(_shared.navState)
      })
    } catch (e) {
      resolve(_shared.navState)
    }
  })
}

function persistNavState(state) {
  try {
    storage.set({
      key: getStorageKey(),
      value: JSON.stringify(state)
    })
  } catch (e) {
    // Ignore storage errors on simulator.
  }
}

// CRITICAL on Xiaomi Vela OS: conn.send({ data }) MUST receive a plain JS Object!
export function sendReply(obj) {
  if (!_shared.conn) return
  try {
    _shared.conn.send({
      data: obj,
      fail: (err, code) => {
        _shared.lastEvent = `Lỗi gửi BLE (${code})`
      }
    })
  } catch (e) {
    // Ignore simulator exception.
  }
}

export function sendPingToPhone() {
  sendReply({
    cmd: 'pong',
    version: APP_VERSION,
    rxCount: _shared.rxCount,
    active: _shared.navState.active
  })
}

function triggerVibration(level) {
  try {
    if (level === 2) {
      vibrator.vibrate({ mode: 'long' })
    } else if (level === 1) {
      vibrator.vibrate({ mode: 'short' })
    }
  } catch (e) {
    // Ignore vibrator errors.
  }
}

function handleMessage(rawData) {
  let msg = rawData
  if (typeof rawData === 'string') {
    try {
      msg = JSON.parse(rawData)
    } catch (e) {
      return
    }
  }
  if (!msg || typeof msg !== 'object' || !msg.cmd) return

  _shared.connected = true
  _shared.rxCount++

  if (msg.cmd === 'ping') {
    _shared.lastEvent = 'Đã bắt tay iPhone'
    sendReply({
      cmd: 'pong',
      version: APP_VERSION,
      rxCount: _shared.rxCount,
      active: _shared.navState.active
    })
    emit('status', { connected: true, lastEvent: _shared.lastEvent, rxCount: _shared.rxCount })
    return
  }

  if (msg.cmd === 'nav_update') {
    const nextState = normalizeNavPayload(msg, _shared.navState)
    _shared.navState = nextState
    _shared.lastEvent = `${nextState.act} (${nextState.distText})`
    persistNavState(nextState)

    const vib = Number(msg.vib || 0)
    if (vib > 0) {
      triggerVibration(vib)
    }

    sendReply({
      cmd: 'nav_ack',
      seq: nextState.seq
    })
    emit('nav_update', { navState: nextState, rxCount: _shared.rxCount })
    return
  }

  if (msg.cmd === 'nav_stop') {
    const idle = createIdleNavState()
    idle.road = String(msg.reason || 'Đã kết thúc dẫn đường')
    _shared.navState = idle
    _shared.lastEvent = 'Đã dừng dẫn đường'
    persistNavState(idle)
    sendReply({ cmd: 'nav_stop_ack' })
    emit('nav_update', { navState: idle, rxCount: _shared.rxCount })
  }
}

export function initInterconnect() {
  try {
    if (!_shared.conn) {
      _shared.conn = interconnect.instance()
    }
    const conn = _shared.conn
    conn.getReadyState({
      success: data => {
        const isOpen = !!(data && data.status === 1)
        _shared.connected = isOpen
        emit('status', { connected: isOpen, lastEvent: _shared.lastEvent, rxCount: _shared.rxCount })
      }
    })
    conn.onopen = () => {
      _shared.connected = true
      _shared.lastEvent = 'Đã kết nối iPhone'
      emit('status', { connected: true, lastEvent: _shared.lastEvent, rxCount: _shared.rxCount })
    }
    conn.onclose = () => {
      _shared.connected = false
      _shared.lastEvent = 'Mất kết nối iPhone'
      emit('status', { connected: false, lastEvent: _shared.lastEvent, rxCount: _shared.rxCount })
    }
    conn.onerror = () => {
      _shared.connected = false
      _shared.lastEvent = 'Lỗi kênh Interconnect'
      emit('status', { connected: false, lastEvent: _shared.lastEvent, rxCount: _shared.rxCount })
    }
    conn.onmessage = evt => {
      handleMessage(evt && evt.data !== undefined ? evt.data : evt)
    }
  } catch (e) {
    // Graceful fallback in non-Vela environments.
  }
  return _shared.conn
}
