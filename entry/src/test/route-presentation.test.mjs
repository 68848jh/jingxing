import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { runInNewContext } from 'node:vm'

const read = path => readFileSync(new URL('../main/ets/' + path, import.meta.url), 'utf8')
function method(source, signature) {
  const start = source.indexOf(signature)
  const end = source.indexOf('\n  }', start)
  assert.ok(start >= 0 && end > start, signature)
  return source.slice(start, end + 4)
}

// 使用实际 collectHits/summarizeRoute/matchCamerasOnRoute；几何投影在此替身化，
// 专门检验道路分段、停拍过滤和清单传递，不声称覆盖完整地图几何。
function service() {
  const source = read('services/RouteService.ets')
  const methods = ['static summarizeRoute(', 'static matchCamerasOnRoute(',
    'private static collectHits(', 'private static wrapPolyline(']
    .map(name => method(source, '  ' + name)).join('\n')
  const Service = runInNewContext(stripTypeScriptTypes('class RouteService {\n' + methods
    + '\n}\nRouteService', { mode: 'transform' }), {
    ROUTE_CAMERA_THRESHOLD_M: 12, MATCH_POLYLINE_POOL_CLIP_RADIUS_M: 1000,
    MATCH_LONG_HAUL_LENGTH_M: 50000, MATCH_POLYLINE_LONG_HAUL_POINTS: 300,
    MATCH_POLYLINE_MAX_POINTS: 1500, shouldAvoidCamera: status => status !== 'inactive',
    clipPolylineToPool: line => line, decimatePolyline: line => line,
    buildPolylineChunks: line => line, analyzeRiskClusters: hits => hits, logi: () => {},
    CameraDirectionEngine: { captureReachM: () => 12 }
  })
  Object.assign(Service, {
    polylineLengthM: () => 1000, bboxOf: () => null,
    closestOnPolylineWithin: camera => ({ camera, point: camera, arclenM: camera.longitude,
      cameraOffsetM: 2, captureDirection: undefined }),
    isDirectionRelevant: () => true,
    sameCarriageway: (segments, _point, title) => !segments || segments[0].name === title
  })
  return Service
}

const line = [{ latitude: 39.9, longitude: 116.3 }, { latitude: 39.91, longitude: 116.31 }]
const candidate = (id, title = '主路', status = 'active') => ({
  data: { id, title, pointStatus: status }, aligned: line[0]
})
const route = (count = 0) => ({ polyline: line, cameraCount: count, distanceMeters: 1000,
  durationSeconds: 100, isAvoiding: false, avoidFailed: false })

function actions(RouteService = service(), extra = {}) {
  const source = read('pages/MapRouteActions.ets').replace(/^import .*$/gm, '')
  return runInNewContext(stripTypeScriptTypes(source.replace(/export /g, ''), { mode: 'transform' })
    + '\n({ pickAvoidBases, updateRouteCameraSummary, applyRouteSelection, describeSelectedRouteByCount })', {
    RouteService, makeLogger: () => ({ i() {}, e() {}, evt() {} }),
    yieldToUiIfDue: async () => {}, display: { getDefaultDisplaySync: () => ({ height: 1000 }) },
    ROUTE_PANEL_MAX_HEIGHT_RATIO: 0.5, ...extra
  })
}

const summary = count => ({ count, hits: Array.from({ length: count }, (_, id) => ({ id })),
  matchedCameras: Array.from({ length: count }, (_, id) => ({ data: { id } })) })
function host(items = [route()]) {
  return { routeItems: items, routeSelectedIndex: 0, routeCameraPool: [candidate('a')],
    routeAvoidPoints: [], routeCameras: [], routeFailedClusters: [], routeResultText: '',
    routeResultOk: false, routePlanSeq: 1, routeOriginOverride: null,
    engine: { showRouteLines: async () => true, showAvoidFailureCircles: async () => {},
      clearAvoidFailureCircles() {}, fitPolyline() {} } }
}
function presentationService() {
  const Service = service()
  Service.failedClustersFromHits = hits => hits
  return Service
}

test('summary count and list share road-name filtering and omit inactive cameras', () => {
  const Service = service()
  const plan = { ...route(), roadSegments: [{ name: '主路' }] }
  const pool = [candidate('main'), candidate('aux', '辅路'), candidate('stopped', '主路', 'inactive')]
  const result = Service.summarizeRoute(plan, pool)
  assert.equal(result.count, 1)
  assert.equal(result.hits.length, result.matchedCameras.length)
  assert.equal(result.matchedCameras[0].data.id, 'main')
  assert.equal(Service.matchCamerasOnRoute(line, pool, 12, plan.roadSegments).length, 1)
})

test('selection publishes count, list, conclusion and failure circles together', () => {
  const { updateRouteCameraSummary } = actions(presentationService())
  const page = host([route(0), route(6)])
  for (const index of [1, 0, 1, 0, 1]) {
    page.routeSelectedIndex = index
    updateRouteCameraSummary(page, summary(index === 1 ? 6 : 0), true)
    assert.equal(page.routeItems[index].cameraCount, page.routeCameras.length)
    assert.equal(page.routeResultOk, index === 0)
    assert.equal(page.routeFailedClusters.length, page.routeCameras.length)
    if (index === 1) assert.match(page.routeResultText, /6 处/)
  }
})

test('zero cameras cannot erase an explicit failed delivery validation', () => {
  const { updateRouteCameraSummary } = actions(presentationService())
  const page = host([{ ...route(), deliveryVerified: false }])
  updateRouteCameraSummary(page, summary(0), true)
  assert.equal(page.routeResultOk, false)
  assert.match(page.routeResultText, /尚未通过交付验证/)
})

test('empty camera pool is unknown, not a successful zero-camera result', () => {
  const { updateRouteCameraSummary } = actions(presentationService())
  const page = host()
  page.routeCameraPool = []
  updateRouteCameraSummary(page, summary(0), true)
  assert.equal(page.routeItems[0].cameraCount, -1)
  assert.equal(page.routeResultOk, false)
  assert.match(page.routeResultText, /尚未完成核对/)
})

test('an unsafe route invalidates a previously successful conclusion', () => {
  const { updateRouteCameraSummary } = actions(presentationService())
  const page = host()
  page.routeResultOk = true
  updateRouteCameraSummary(page, summary(1))
  assert.equal(page.routeResultOk, false)
  assert.match(page.routeResultText, /1 处/)
})

test('camera coordinate alignment failure cannot produce a successful empty result', () => {
  const { updateRouteCameraSummary } = actions(presentationService())
  const page = host()
  page.routeCameraPool = [{ data: { id: 'unaligned' }, aligned: null }]
  updateRouteCameraSummary(page, summary(0), true)
  assert.equal(page.routeItems[0].cameraCount, -1)
  assert.equal(page.routeResultOk, false)
})

test('clear camera list cannot hide a remaining manually avoided point', () => {
  const Service = presentationService()
  Service.summarizeRoute = () => summary(1)
  const { updateRouteCameraSummary } = actions(Service, {
    CoordSystem: { GCJ02: 'gcj02' }, MarkerKind: { CUSTOM: 'custom' },
    VerifyStatus: { VERIFIED: 'verified' }, CameraPointStatus: { ACTIVE: 'active' }
  })
  const page = host()
  page.routeAvoidPoints = [line[0]]
  updateRouteCameraSummary(page, summary(0), true)
  assert.equal(page.routeResultOk, false)
  assert.equal(page.routeItems[0].cameraCount, 0)
  assert.match(page.routeResultText, /1 处避让点未避开/)
})

test('drawing reuses the supplied summary and does not run a second matcher', async () => {
  const Service = presentationService()
  Service.summarizeRoute = () => { throw new Error('unexpected second scan') }
  const { applyRouteSelection } = actions(Service)
  const page = host()
  await applyRouteSelection(page, false, 1, summary(4))
  assert.equal(page.routeItems[0].cameraCount, 4)
  assert.equal(page.routeCameras.length, 4)
})

test('stale drawing completion cannot overwrite the latest selected camera list', async () => {
  const { applyRouteSelection } = actions(presentationService())
  const page = host()
  let finish
  page.engine.showRouteLines = () => new Promise(resolve => { finish = resolve })
  const pending = applyRouteSelection(page, false, 1, summary(4))
  page.routePlanSeq = 2
  const latest = [{ data: { id: 'latest' } }]
  page.routeCameras = latest
  finish(true)
  await pending
  assert.equal(page.routeCameras, latest)
})

function mapPageMethod(signature, deps) {
  const source = read('pages/MapPage.ets')
  return runInNewContext(stripTypeScriptTypes('class Page {\n' + method(source, signature)
    + '\n}\nPage', { mode: 'transform' }), deps)
}

test('camera row click is wired through the panel to map focus', () => {
  // ArkUI 不能在 Node 运行；这里只验证组件绑定，真实触摸仍需模拟器/真机复测。
  assert.match(read('components/RouteCameraListRow.ets'), /\.onClick\(\(\) => this\.onSelect\(\)\)/)
  assert.match(read('components/RoutePanel.ets'), /onSelect: \(\) => this\.onSelectCamera\(item\)/)
  assert.match(read('pages/MapPage.ets'), /this\.focusRouteCamera\(item\)/)
})

test('focusing a listed camera uses aligned coordinates and keeps route mode', async () => {
  const Page = mapPageMethod('  private async focusRouteCamera(', { CoordSystem: { GCJ02: 'gcj02' } })
  const page = new Page()
  page.routePlanSeq = 1
  page.pageDisposed = false
  let moved, selected
  page.engine = { moveCameraTo: async p => { moved = p; return true }, showSearchHighlight: async () => {} }
  page.selectMarker = (...args) => { selected = args }
  const item = { data: { id: 'a' }, alignedPosition: line[0] }
  await page.focusRouteCamera(item)
  assert.equal(moved.latitude, line[0].latitude)
  assert.equal(moved.coord, 'gcj02')
  assert.equal(selected[0], item.data)
  assert.equal(selected[3], true)
})

test('restored favorite rebuilds camera pool and replaces old successful summary', async () => {
  const Service = presentationService()
  const { updateRouteCameraSummary } = actions(Service)
  const snap = { flat: line.flatMap(p => [p.latitude, p.longitude]), distanceMeters: 1000,
    durationSeconds: 100, cameraCount: 0, summary: '旧的无拍摄点结论', destName: '公共地点' }
  const Page = mapPageMethod('  private async onPendingRouteNavChanged(', {
    AppStorage: { setOrCreate() {} }, PENDING_ROUTE_NAV: 'nav',
    routeSnapshotService: { load: async () => snap }, RouteService: { summarizeRoute: () => summary(4) },
    updateRouteCameraSummary, logw: () => {}, sv: String
  })
  const page = Object.assign(new Page(), host())
  page.pendingRouteNav = JSON.stringify({ snapshotId: 'a' })
  page.stopNav = () => {}
  page.buildRouteCameraPool = async () => [candidate('a')]
  page.engine.clearAvoidPointMarkers = () => {}
  page.engine.clearViaWaypointMarkers = () => {}
  page.applyRouteSelection = async () => {}
  let started = false
  page.startNav = async () => { started = true }
  page.showToast = message => assert.fail(message)
  await page.onPendingRouteNavChanged()
  assert.equal(page.routeItems[0].cameraCount, 4)
  assert.equal(page.routeCameras.length, 4)
  assert.equal(page.routeResultOk, false)
  assert.match(page.routeResultText, /4 处/)
  assert.equal(page.routeLoading, false)
  assert.equal(started, true)
})

test('a clean variant outside the first three gets validated before detouring', async () => {
  const items = [route(1), route(3), route(2), route(0)]
  const cached = new Map(items.map(r => [r, summary(r.cameraCount)]))
  const bases = await actions().pickAvoidBases(items, [], cached)
  assert.equal(bases[0], items[3])
  assert.equal(bases[1], items[0])
  assert.equal(bases.length, 3)
})

test('notice bar yields only while route panel or nonempty history is visible', () => {
  const source = read('pages/MapPage.ets')
  const guard = source.split('this.NoticeBar()')[0].trimEnd().split('\n').pop().trim().slice(4, -3)
  for (const [routePanelVisible, searchHistoryVisible, length, expected] of [
    [false, true, 1, false], [false, false, 1, true], [false, true, 0, true], [true, false, 0, false]
  ]) {
    assert.equal(runInNewContext(guard, { routePanelVisible, searchHistoryVisible, searchHistoryItems: { length } }), expected)
  }
})

test('route failure copy keeps waypoint and degradation reasons consistent with displayed count', () => {
  const js = stripTypeScriptTypes(read('pages/MapAvoidResult.ets'), { mode: 'transform' })
    .replace(/^import [^;]+;/gm, '').replace(/^export /gm, '')
  const format = runInNewContext(js + '\navoidFailureText', {
    AVOID_WAYPOINT_LIMIT: 5, RouteFailureReason: { SEARCH_TRUNCATED: 'partial' }
  })
  const degraded = { degradedReason: '仅展示基础路线' }
  assert.doesNotMatch(format(degraded, '常规', 0, 1, 0, false, false), /仍有 0|红圈/)
  const via = format(degraded, '常规', 2, 1, 5, true, true)
  assert.match(via, /已保留原途经点路线.*2 处在拍点位.避让点.*占满 5/)
  assert.match(format({ failureReason: 'partial' }, '常规', 3, 2, 0, false, false), /搜索未完成.*3 处.*2 条/)
})

test('route overview thins background icons, restores street detail and respects hysteresis', () => {
  const js = stripTypeScriptTypes(read('map/MarkerThinning.ets'), { mode: 'transform' })
    .replace(/^import [^;]+;/gm, '').replace(/^export /gm, '')
  const tier = runInNewContext(js + '\nresolveLodTier')
  assert.equal(tier(12.6, -1), 2)
  assert.equal(tier(12.6, 2, true), 0)
  assert.equal(tier(14, 0, true), 1)
  assert.equal(tier(14.7, 1, true), 1)
  assert.equal(tier(15, 1, true), 2)
  assert.equal(tier(12.6, 0, false), 2)
})
