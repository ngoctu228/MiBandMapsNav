import test from 'node:test'
import assert from 'node:assert/strict'
import {
  formatDistance,
  createIdleNavState,
  normalizeNavPayload
} from '../src/common/navCore.js'

test('formatDistance formats meters and kilometers cleanly', () => {
  assert.equal(formatDistance(0), '0 m')
  assert.equal(formatDistance(150), '150 m')
  assert.equal(formatDistance(999), '999 m')
  assert.equal(formatDistance(1250), '1.3 km')
})

test('normalizeNavPayload builds compact Band 8 Pro state for Vietnamese streets', () => {
  const idle = createIdleNavState()
  const next = normalizeNavPayload({
    seq: 5,
    dir: 'turn_left',
    dist: 150,
    stepDist: 300,
    act: 'RẼ TRÁI',
    road: 'Lê Văn Lương',
    nextDir: 'turn_right',
    nextRoad: 'Khuất Duy Tiến',
    eta: '7 phút',
    rem: 1850,
    spd: 42,
    src: 'OSRM'
  }, idle)

  assert.equal(next.active, true)
  assert.equal(next.arrow, '←')
  assert.equal(next.distText, '150 m')
  assert.equal(next.act, 'RẼ TRÁI')
  assert.equal(next.road, 'Lê Văn Lương')
  assert.equal(next.nextArrow, '→')
  assert.equal(next.nextRoad, 'Khuất Duy Tiến')
  assert.equal(next.remText, '1.9 km')
  assert.equal(next.spd, 42)
  assert.equal(next.progressPct, 50)
})

test('normalizeNavPayload handles arrival cleanly', () => {
  const state = normalizeNavPayload({
    dir: 'arrive',
    dist: 10,
    road: 'Chợ Bến Thành'
  })
  assert.equal(state.arrow, '★')
  assert.equal(state.distText, 'ĐÍCH')
  assert.equal(state.road, 'Chợ Bến Thành')
})
