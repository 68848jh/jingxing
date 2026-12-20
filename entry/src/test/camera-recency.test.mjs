// node --test entry/src/test/camera-recency.test.mjs (Node 24+)
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { runInNewContext } from 'node:vm'

function harness() {
  const clock = { now: Date.parse('2026-12-19T15:59:59Z') }
  const deps = { Date: class extends Date { static now() { return clock.now } },
    taskpool: { execute: async (fn, ...args) => fn(...args) },
    setTimeout, clearTimeout, hilog: { info() {}, warn() {}, error() {} },
    mapCommon: { MapType: { STANDARD: 0 } },
    makeLogger: () => ({ i() {}, w() {}, e() {} }) }
  const theme = readFileSync(new URL('../main/ets/utils/AppTheme.ets', import.meta.url), 'utf8')
  for (const m of theme.matchAll(/^export const ((?:COLOR_CAMERA_|CANVAS_)\w+): string = '([^']+)'/gm)) {
    deps[m[1]] = m[2]
  }
  for (const path of ['models/RoadModel', 'models/CameraRecency', 'models/MapDataSource',
    'services/CameraJsonParseTask', 'services/CameraJsonService', 'map/MarkerThinning', 'map/MapIconRenderer', 'map/MapEngine', 'services/CameraDataUpdater']) {
    const source = readFileSync(new URL('../main/ets/' + path + '.ets', import.meta.url), 'utf8')
    const names = [...source.matchAll(/^export (?:async )?(?:class|enum|function|const) (\w+)/gm)].map(m => m[1])
    const js = stripTypeScriptTypes(source.replace(/^@Concurrent$/gm, ''), { mode: 'transform' })
      .replace(/^import [^;]+;/gm, '').replace(/^export \{[^;]+;/gm, '').replace(/^export /gm, '')
    Object.assign(deps, runInNewContext(js + '\n;({' + names.join(',') + '})', { ...deps }))
  }
  return { ...deps, clock }
}

function point(d, id, day = '2026-12-13', types = [d.EnforcementType.INNER_PERMIT]) {
  return { id: String(id), pointKey: '116.' + id + ',39.9', title: '同名路口', subtitle: '',
    position: { latitude: 39.9, longitude: 116 + Number(id) / 1000, coord: d.CoordSystem.GCJ02 },
    kind: d.MarkerKind.CAMERA, verifyStatus: d.VerifyStatus.PENDING, description: '',
    sourceLabel: '', updatedAt: 0, firstSeenAt: d.parseFirstSeenAt(day, 'observed'),
    enforcementTypes: types, pointStatus: d.CameraPointStatus.ACTIVE }
}

test('Beijing seven natural days expire at midnight, independently of local timezone', () => {
  const d = harness()
  const first = d.parseFirstSeenAt('2026-12-13', 'observed')
  assert.equal(d.isRecentlyAdded(first, Date.parse('2026-12-19T15:59:59.999Z')), true)
  assert.equal(d.isRecentlyAdded(first, Date.parse('2026-12-19T16:00:00Z')), false)
  assert.equal(d.formatFirstSeenDate(Date.parse('2026-12-17T16:01:00Z')), '2026-12-18')
  for (const tz of ['UTC', 'America/Los_Angeles', 'Asia/Shanghai']) {
    const original = process.env.TZ
    process.env.TZ = tz
    try { assert.equal(d.isRecentlyAdded(first, d.clock.now), true) }
    finally { if (original === undefined) delete process.env.TZ; else process.env.TZ = original }
  }
})

test('legacy baseline, missing, malformed, overflow and future dates never become new', () => {
  const d = harness()
  for (const value of ['', 'bad', '2027-02-30', '2026-13-01', '2026-12-12', '2026-12-12T23:59:59']) {
    assert.equal(d.parseFirstSeenAt(value), 0, value)
    if (value !== '2026-12-12' && value !== '2026-12-12T23:59:59') {
      assert.equal(d.parseFirstSeenAt(value, 'observed'), 0, value)
    }
  }
  assert.equal(d.parseFirstSeenAt('2026-12-19'), 0)
  assert.equal(d.parseFirstSeenAt('2026-12-19', 'legacy'), 0)
  for (const value of [undefined, 0, -1, NaN, Infinity, d.clock.now + 1]) {
    assert.equal(d.isRecentlyAdded(value, d.clock.now), false)
  }
  assert.equal(d.parseFirstSeenAt('2026-12-13T00:00:00', 'manual'), Date.parse('2026-12-12T16:00:00Z'))
  assert.equal(d.parseFirstSeenAt('2026-12-13T00:00:00+08:00', 'manual'), d.parseFirstSeenAt('2026-12-13', 'observed'))
})

test('all bundled points remain historical even when the seven day window covers the import date', () => {
  const d = harness()
  const top = JSON.parse(readFileSync(new URL('../main/resources/rawfile/cameras.json', import.meta.url)))
  const points = top.flat()
  assert.ok(points.length > 6000)
  assert.equal(points.filter(p => d.isRecentlyAdded(d.parseFirstSeenAt(p.firstSeenAt || '', p.firstSeenSource),
    Date.parse('2026-12-17T04:00:00Z'))).length, 0)
})

test('marker recency uses point record time before bulk-backfilled firstSeenAt and ignores edit time', async () => {
  const d = harness()
  const raw = { id: 1, roadName: '海淀区 测试路口', lng: 116.3, lat: 39.9, iconType: '2',
    captureDirection: '北向南', time: '2026-12-19', edittime: '2026-12-20',
    firstSeenAt: '2026-12-13', firstSeenSource: 'observed' }
  const parsed = await d.parseCameraJsonText(JSON.stringify([[raw, { ...raw, id: 2, firstSeenSource: 'legacy' },
    { ...raw, id: 3, firstSeenSource: 'manual' }]]))
  const markers = parsed.map(p => d.CameraJsonService.toMarkerData(p))
  assert.equal(markers[0].firstSeenAt, d.parseFirstSeenAt(raw.time, 'observed'))
  assert.equal(markers[1].firstSeenAt, d.parseFirstSeenAt(raw.time, 'observed'))
  assert.equal(markers[2].firstSeenAt, markers[0].firstSeenAt)
  assert.ok(markers[0].updatedAt > markers[0].firstSeenAt)
})

test('historical and recent points are classified by their record dates', () => {
  const d = harness()
  const historical = { id: 1, roadName: '旧点', lng: 116.3, lat: 39.9, iconType: '2',
    captureDirection: '', captureDirectionText: '', time: '2026-11-30', edittime: '2026-12-19',
    status: '',
    firstSeenAt: '2026-12-19', firstSeenSource: 'observed' }
  const recent = { ...historical, id: 2, time: '2026-12-16' }
  const oldMarker = d.CameraJsonService.toMarkerData(historical)
  const newMarker = d.CameraJsonService.toMarkerData(recent)
  assert.equal(d.isRecentlyAdded(oldMarker.firstSeenAt, d.clock.now), false)
  assert.equal(d.isRecentlyAdded(newMarker.firstSeenAt, d.clock.now), true)
})

test('recent filter intersects category filters, excludes hints/custom points, preserves nested LOD', async () => {
  const d = harness()
  const src = [point(d, 1), point(d, 2, '2026-12-13', [d.EnforcementType.PEAK_HOURS]),
    { ...point(d, 3), firstSeenAt: 0 }, { ...point(d, 4), kind: d.MarkerKind.CUSTOM },
    { ...point(d, 5), kind: d.MarkerKind.REGION_HINT }]
  const engine = new d.MapEngine()
  engine.setCameraFilter(d.CameraFilterKind.ENTRY_PERMIT)
  await engine.setRecentOnly(true)
  let tiers = engine.lodTiersFor(src)
  assert.deepEqual(Array.from(tiers[2], p => p.id), ['1'])
  assert.equal(engine.lodTiersFor(src), tiers)
  engine.setCameraFilter(d.CameraFilterKind.ALL)
  tiers = engine.lodTiersFor(src)
  assert.deepEqual(Array.from(tiers[2], p => p.id), ['1', '2'])
  for (const p of tiers[0]) assert.ok(tiers[1].includes(p))
  for (const p of tiers[1]) assert.ok(tiers[2].includes(p))
  await engine.setRecentOnly(false)
  assert.equal(engine.lodTiersFor(src)[2].length, 5)
})

test('idle midnight refresh invalidates rendering and filtered LOD, editing never resets recency', async () => {
  const d = harness()
  const marker = point(d, 1)
  marker.updatedAt = d.clock.now
  const src = [marker]
  const engine = new d.MapEngine()
  engine.ctrl = { getCameraPosition: () => ({ zoom: 14 }) }
  engine.provider = { fetchMarkers: async () => ({ markers: src, available: true }) }
  const frames = []
  engine.syncMarkers = async (_, list, __, badges) => {
    frames.push({ ids: Array.from(list, p => p.id), badges }); return true
  }
  await engine.setRecentOnly(true)
  assert.equal(frames.length, 1)
  await engine.refreshRecentDay()
  assert.equal(frames.length, 1)
  d.clock.now = Date.parse('2026-12-19T16:00:00Z')
  marker.updatedAt = d.clock.now
  await engine.refreshRecentDay()
  assert.deepEqual(frames.at(-1).ids, [])
  await engine.setRecentOnly(false)
  assert.deepEqual(frames.at(-1).ids, ['1'])
  assert.equal(d.isRecentlyAdded(marker.firstSeenAt, d.clock.now), false)
})

test('recent badges render at overview zoom and retain class drawing order', async () => {
  const d = harness()
  const engine = new d.MapEngine()
  const p = point(d, 1)
  let zoom = 9
  const rendered = []
  engine.ctrl = { getCameraPosition: () => ({ zoom }) }
  engine.provider = { fetchMarkers: async () => ({ markers: [p], available: true }) }
  engine.syncMarkers = async (_, list, __, badges) => {
    rendered.push({ tier: engine.currentLodTier, ids: Array.from(list, item => item.id), badges })
    return true
  }
  await engine.renderMarkers()
  assert.equal(rendered[0].badges, true)
  assert.deepEqual(rendered[0].ids, ['1'])
  assert.equal(engine.currentLodTier, 0)
  zoom = 14
  await engine.renderMarkers()
  assert.equal(rendered[1].badges, true)
  assert.equal(engine.currentLodTier, 2)
})

test('icon buckets retain class drawing order for recent points', async () => {
  const d = harness()
  const engine = new d.MapEngine()
  const p = point(d, 1)
  const keys = []
  engine.getMarkerIcon = (color, glyph, recent) => { keys.push(d.markerStyleKey(color, glyph, recent)); return {} }
  const ctrl = { addMassPointOverlay: async options => {
    assert.equal(options.anchorU, 0.5); assert.equal(options.anchorV, 0.5)
    return { remove() {}, setItems() {} }
  } }
  engine.ctrl = ctrl
  await engine.syncMarkers(ctrl, [p], 0, false)
  assert.ok(keys.every(k => !k.endsWith('#new')))
  await engine.syncMarkers(ctrl, [p], 0, true)
  assert.ok(keys.some(k => k.endsWith('#new')))
  assert.ok(d.ORDERED_STYLE_KEYS.indexOf(d.COLOR_CAMERA_STOPPED + '#cam#new')
    < d.ORDERED_STYLE_KEYS.indexOf(d.COLOR_CAMERA_INNER_PERMIT + '#cam'))
})

test('badge pixels preserve the point center and class color at every icon density', () => {
  const d = harness()
  for (const size of [24, 60, 72, 192]) {
    const color = d.parseHexColor(d.COLOR_CAMERA_INNER_PERMIT)
    const base = new Uint8Array(d.buildIconPixels(size, color, d.IconGlyph.CAMERA))
    const output = d.recentIconSize(size)
    const pad = (output - size) / 2
    const recent = new Uint8Array(d.buildRecentIconPixels(size, color, d.IconGlyph.CAMERA))
    assert.equal(recent.length, output * output * 4)
    for (let y = Math.ceil(size / 2); y < size; y++) {
      for (let x = 0; x < Math.floor(size / 2); x++) {
        const a = (y * size + x) * 4, b = ((y + pad) * output + x + pad) * 4
        assert.deepEqual(recent.slice(b, b + 4), base.slice(a, a + 4))
      }
    }
  }
})

test('update list retains distinct stable coordinate keys for duplicate road names', () => {
  const prev = [{ lng: 116.1, lat: 39.9, roadName: '旧点', id: 1 }]
  const next = [...prev.map(p => ({ ...p, id: 99 })),
    { lng: 116.2, lat: 39.9, roadName: '同名路口' }, { lng: 116.3, lat: 39.9, roadName: '同名路口' }]
  const source = readFileSync(new URL('../main/ets/services/CameraDataUpdater.ets', import.meta.url), 'utf8')
  const js = stripTypeScriptTypes(source, { mode: 'transform' }).replace(/^import [^;]+;/gm, '').replace(/^export /gm, '')
  const { CameraDataUpdater } = runInNewContext(js + '\n;({CameraDataUpdater})', {
    makeLogger: () => ({ w() {} }), util: { TextDecoder: { create: () => ({
      decodeToString: bytes => new TextDecoder().decode(bytes)
    }) } }
  })
  CameraDataUpdater.readPrevText = () => JSON.stringify(prev)
  const diff = CameraDataUpdater.diffAgainstPrev({}, new TextEncoder().encode(JSON.stringify([next])).buffer)
  assert.equal(diff.added, 2)
  assert.equal(diff.removed, 0)
  assert.deepEqual(Array.from(diff.points, p => p.pointKey), ['116.200000,39.900000', '116.300000,39.900000'])
})

test('list click opens the exact current marker; unavailable map and removed point keep the list open', async () => {
  const d = harness()
  const text = readFileSync(new URL('../main/ets/pages/MapPage.ets', import.meta.url), 'utf8')
  const start = text.indexOf('  private async locateAddedPoint(')
  const end = text.indexOf('  private readUpdateNotice()', start)
  const js = stripTypeScriptTypes('class LocateHarness {\n' + text.slice(start, end) + '\n}', { mode: 'transform' })
  const Type = runInNewContext(js + '\nLocateHarness', d)
  const a = point(d, 1), b = point(d, 2)
  const page = new Type()
  const events = []
  Object.assign(page, { pageDisposed: false, recentOnly: true, layerPanelVisible: true,
    markerProvider: { fetchMarkers: async () => ({ markers: [a, b] }) },
    engine: { moveCameraTo: async p => { events.push(['move', p]); return true },
      showSearchHighlight: async p => { events.push(['highlight', p]) } },
    dismissStartupNotice: () => events.push(['dismiss']),
    selectMarker: p => events.push(['select', p]), showToast: msg => events.push(['toast', msg]) })
  await page.locateAddedPoint({ pointKey: b.pointKey, name: '旧名称' })
  assert.equal(events.find(e => e[0] === 'select')[1], b)
  assert.equal(events.find(e => e[0] === 'highlight')[1], b.position)
  assert.equal(page.recentOnly, true)
  events.length = 0
  page.engine.moveCameraTo = async () => false
  await page.locateAddedPoint({ pointKey: a.pointKey, name: a.title })
  assert.deepEqual(events.map(e => e[0]), ['toast'])
  events.length = 0
  await page.locateAddedPoint({ pointKey: 'missing', name: a.title })
  assert.deepEqual(events.map(e => e[0]), ['toast'])
})
