import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { runInNewContext } from 'node:vm'

function load(path, deps, exports) {
  const source = readFileSync(new URL('../main/ets/services/' + path + '.ets', import.meta.url), 'utf8')
  const js = stripTypeScriptTypes(source, { mode: 'transform' })
    .replace(/^import [^;]+;/gm, '').replace(/^export /gm, '')
  return runInNewContext(js + '\n;({' + exports + '})', { ...deps })
}

function harness(maxExpand = 100, connected = true) {
  const { CameraDirectionEngine } = load('CameraDirectionEngine', {}, 'CameraDirectionEngine')
  const { distanceBetweenM, pointToSegmentDistanceM } = load('RouteGeometry', {},
    'distanceBetweenM,pointToSegmentDistanceM')
  const { RouteSearchEngine } = load('RouteSearchEngine', {
    CameraDirectionEngine,
    RoadNetworkEngine: { planeDistM: distanceBetweenM },
    pointToSegmentDistanceM,
    yieldToUiIfDue: async () => {}
  }, 'RouteSearchEngine')
  const nodes = [
    { position: { latitude: 39.9, longitude: 116.3 }, outEdges: [0] },
    { position: { latitude: 39.901, longitude: 116.3 }, outEdges: [1] },
    { position: { latitude: 39.902, longitude: 116.3 }, outEdges: [] }
  ]
  const edges = [0, 1].map(id => ({ id, from: id, to: id + 1, lengthM: 112, roadName: '测试路' }))
  const graph = {
    nodeCount: () => nodes.length, edgeCount: () => edges.length,
    node: id => nodes[id], edge: id => edges[id], edgeSpeedMps: () => 8,
    canReach: () => connected
  }
  const index = { queryRadius: () => [], queryBox: () => [] }
  return new RouteSearchEngine(graph, index, { hardAvoid: false, maxExpand, bannedCameraIds: [] })
}

test('A* returns a continuous path with consistent distance and time', async () => {
  const result = await harness().searchKShortest(0, 2, 1)
  assert.equal(result.reason, 'found')
  assert.equal(result.truncated, false)
  assert.deepEqual(Array.from(result.paths[0].nodes), [0, 1, 2])
  assert.equal(result.paths[0].lengthM, 224)
  assert.equal(result.paths[0].durationS, 28)
})

test('first A* budget exhaustion is partial, not a proven no-path result', async () => {
  const result = await harness(1).searchKShortest(0, 2, 1)
  assert.equal(result.paths.length, 0)
  assert.equal(result.expandedNodes, 1)
  assert.equal(result.truncated, true)
  assert.equal(result.reason, 'partial')
})

test('disconnected graph stops before expanding nodes', async () => {
  const result = await harness(100, false).searchKShortest(0, 2, 1)
  assert.equal(result.reason, 'no_path')
  assert.equal(result.expandedNodes, 0)
  assert.equal(result.truncated, false)
})

test('invalid K does not start search', async () => {
  const result = await harness().searchKShortest(0, 2, 0)
  assert.equal(result.reason, 'invalid')
  assert.equal(result.expandedNodes, 0)
})

test('unknown camera direction respects the shared capture radius, not the 150m advisory zone', () => {
  const { CameraDirectionEngine: d } = load('CameraDirectionEngine', {}, 'CameraDirectionEngine')
  const reach = d.captureReachM(undefined, 150)
  assert.equal(reach, 12)
  assert.equal(d.isCaptured(undefined, 0, 1, 0, 1, reach - 0.001, 150), true)
  assert.equal(d.isCaptured(undefined, 0, 1, 0, 1, reach, 150), true)
  assert.equal(d.isCaptured(undefined, 0, 1, 0, 1, reach + 0.001, 150), false)
  assert.equal(d.isCaptured(undefined, 0, 1, 0, 1, 150, 150), false)
})

test('sector and travel direction boundaries remain independent', () => {
  const { CameraDirectionEngine: d } = load('CameraDirectionEngine', {}, 'CameraDirectionEngine')
  const vector = deg => [Math.sin(deg * Math.PI / 180), Math.cos(deg * Math.PI / 180)]
  const inside = vector(34.999), outside = vector(35.001)
  assert.equal(d.isCaptured('南向北', 0, 1, ...inside, 10, 150), true)
  assert.equal(d.isCaptured('南向北', 0, 1, ...outside, 10, 150), false)
  const aligned = vector(59.999), misaligned = vector(60.001)
  assert.equal(d.isCaptured('南向北', ...aligned, 0, 1, 10, 150), true)
  assert.equal(d.isCaptured('南向北', ...misaligned, 0, 1, 10, 150), false)
  assert.equal(d.isCaptured('南向北', 0, -1, 0, 1, 10, 150), false)
})

test('bidirectional cameras keep their axis and unknown direction falls back conservatively', () => {
  const { CameraDirectionEngine: d } = load('CameraDirectionEngine', {}, 'CameraDirectionEngine')
  assert.equal(d.isCaptured('南北双向', 0, -1, 0, -1, 10, 150), true)
  assert.equal(d.isCaptured('南北双向', 1, 0, 1, 0, 10, 150), false)
  assert.equal(d.isCaptured('双向', 1, 0, 1, 0, 10, 150), true)
})

test('graph planning retains truncated state across multiple searches without location telemetry', () => {
  const { SmartRoutePlanningEngine } = load('SmartRoutePlanningEngine', {}, 'SmartRoutePlanningEngine')
  const engine = Object.create(SmartRoutePlanningEngine.prototype)
  engine.stageMs = []
  engine.searchDiagnostics = []
  assert.equal(engine.wasSearchTruncated(), false)
  engine.searchDiagnostics.push({ truncated: true, reason: 'partial', searchMs: 12 })
  engine.searchDiagnostics.push({ truncated: false, reason: 'found', searchMs: 6 })
  assert.equal(engine.wasSearchTruncated(), true)
  assert.match(engine.stageReport(), /graphDiagnostics=/)
})

function network({ branch = true, blocked = false, roadName = '测试路' } = {}) {
  const deps = { yieldToUiIfDue: async () => {}, shouldAvoidCamera: status => status !== 'inactive',
    hilog: { info() {} }, analyzeRiskClusters: hits => hits }
  Object.assign(deps, load('RouteGeometry', deps, 'distanceBetweenM,pointToSegmentDistanceM'))
  for (const name of ['CameraDirectionEngine', 'CameraSpatialEngine', 'RoadNetworkEngine',
    'RouteSearchEngine', 'RouteEvaluationEngine', 'RouteValidationEngine']) {
    Object.assign(deps, load(name, deps, name))
  }
  const { RouteService, AvoidRound } = load('RouteService', deps, 'RouteService,AvoidRound')
  const p = (latitude, longitude = 116.3) => ({ latitude, longitude })
  const points = [p(39.9), p(39.901), p(39.902), p(39.901, 116.302)]
  const nodes = points.map(position => ({ position, outEdges: [] }))
  const links = [[0, 1], [1, 2], [1, 0]]
  if (branch) links.push([0, 3], [3, 2], [3, 0])
  const edges = links.map(([from, to], id) => {
    nodes[from].outEdges.push(id)
    return { id, from, to, roadName, lengthM: deps.distanceBetweenM(points[from], points[to]) }
  })
  const graph = { nodeCount: () => nodes.length, edgeCount: () => edges.length,
    node: id => nodes[id], edge: id => edges[id], edgeSpeedMps: () => 8, canReach: () => true }
  const pool = blocked ? ['a', 'b', 'off'].map((id, i) => ({ aligned: p(39.9005 + 0.0002 * i),
    data: { id, title: i === 2 ? '测试路辅路' : '测试路', pointStatus: i === 2 ? 'inactive' : 'active' } })) : []
  const index = new deps.CameraSpatialEngine(pool)
  const evaluator = new deps.RouteEvaluationEngine((line, roads, subset) => RouteService.matchCamerasOnRoute(line, subset ?? pool, 12, roads))
  const validator = new deps.RouteValidationEngine(evaluator, index)
  const search = new deps.RouteSearchEngine(graph, index, { hardAvoid: blocked, edgeHit: evaluator.edgeHit.bind(evaluator), maxExpand: 100, bannedCameraIds: [] })
  return { search, points, pool, evaluator, validator, RouteService, AvoidRound }
}

test('Yen returns unique loopless paths in cost order when fewer than K exist', async () => {
  const { paths } = await network().search.searchKShortest(0, 2, 5)
  assert.equal(paths.length, 2)
  assert.equal(new Set(paths.map(p => p.nodes.join(','))).size, 2)
  assert.ok(paths[0].totalCost < paths[1].totalCost)
  for (const path of paths) assert.equal(new Set(path.nodes).size, path.nodes.length)
})

test('hard avoidance rejects the only blocked path and accepts a clean alternative', async () => {
  const none = await network({ branch: false, blocked: true }).search.searchKShortest(0, 2, 3)
  assert.equal(none.reason, 'no_path')
  assert.equal(none.paths.length, 0)
  const { search, points, validator } = network({ blocked: true })
  const result = await search.searchKShortest(0, 2, 3)
  assert.equal(result.paths.length, 1)
  assert.deepEqual(Array.from(result.paths[0].nodes), [0, 3, 2])
  assert.equal(validator.validate(result.paths[0].nodes.map(i => points[i])).passed, true)
})

test('real projection: evaluation, validation and list agree on 2 vs 0, including cache and inactive points', () => {
  const { points, pool, evaluator, validator, RouteService } = network({ blocked: true })
  const line = points.slice(0, 3)
  for (const [name, expected] of [['测试路', 2], ['测试路辅路', 0]]) {
    const roads = [{ name, start: line[0], end: line[2], action: '' }]
    const summary = RouteService.summarizeRoute({ polyline: line, roadSegments: roads }, pool)
    const ev = evaluator.evaluate(line, roads)
    const verdict = validator.validate(line, false, roads)
    assert.equal(summary.count, expected)
    assert.deepEqual(Array.from(ev.hitIds), Array.from(summary.matchedCameras, m => m.data.id))
    assert.equal(verdict.hitCount, expected)
    assert.equal(verdict.passed, expected === 0)
  }
  assert.equal(evaluator.cacheHits(), 2)
  assert.equal(evaluator.evaluate([points[0], points[3], points[2]]).hitCount, 0)
})

test('fill cache isolates route flags, waypoint order and planning rounds; errors are retried', async () => {
  const { points, RouteService, AvoidRound } = network()
  const service = new RouteService()
  let calls = 0
  service.planDrivingRoute = async () => ++calls === 1 ? { serviceOk: false, routes: [] } :
    { serviceOk: true, routes: [{ isAvoiding: false, polyline: points }] }
  const round = new AvoidRound()
  const run = (via, session = round) => service.planFill(session, {}, points[0], points[2], via)
  const via = [points[1], points[3]]
  assert.equal((await run(via)).serviceOk, false)
  const first = await run(via)
  first.routes[0].isAvoiding = true
  assert.equal((await run(via)).routes[0].isAvoiding, false)
  assert.equal(round.fillReuse, 1)
  await run(via.slice().reverse())
  await run(via, new AvoidRound())
  assert.equal(calls, 4)
})

test('hard search does not close an auxiliary road because of main-road cameras', async () => {
  const { search, points, validator } = network({ branch: false, blocked: true, roadName: '测试路辅路' })
  const result = await search.searchKShortest(0, 2, 1)
  assert.equal(result.reason, 'found')
  assert.ok(Number.isFinite(result.paths[0].totalCost))
  const roads = [{ name: '测试路辅路', start: points[0], end: points[2] }]
  assert.ok(validator.validate(points.slice(0, 3), false, roads).passed)
})


test('invalid endpoints and fractional K never enter reachability or A*', async () => {
  const search = harness()
  search.graph.canReach = () => assert.fail('unexpected traversal')
  for (const args of [[-1, 2, 1], [0, 3, 1], [0, 1.5, 1], [0, 2, NaN], [0, 2, 1.5]]) {
    assert.equal((await search.searchKShortest(...args)).reason, 'invalid')
  }
})

function corridor(size, fork) {
  const search = harness(size * 3)
  const nodes = Array.from({ length: size + 2 }, (_, id) => ({
    position: { latitude: 39.9 + id * 0.0001, longitude: 116.3 }, outEdges: []
  }))
  const edges = []
  function add(from, to, lengthM) {
    const id = edges.length
    nodes[from].outEdges.push(id)
    edges.push({ id, from, to, lengthM, roadName: '测试路' })
  }
  for (let i = 0; i < size; i++) add(i, i + 1, 12)
  if (fork) {
    nodes[size + 1].position = { latitude: 39.9001, longitude: 116.3001 }
    add(1, size + 1, 13)
    add(size + 1, 2, 17)
  }
  const stats = { radius: 0, box: 0, reach: 0 }
  const graph = { nodeCount: () => nodes.length, edgeCount: () => edges.length,
    node: i => nodes[i], edge: i => edges[i], edgeSpeedMps: () => 8,
    canReach: () => { stats.reach++; return true } }
  const index = { queryRadius: () => { stats.radius++; return [] }, queryBox: () => { stats.box++; return [] } }
  return { engine: new search.constructor(graph, index, search.options), stats }
}

test('spur search charges the incoming turn and evaluates only complete paths', async () => {
  const { engine, stats } = corridor(4, true)
  const original = engine.edgeCost.bind(engine)
  const arrivals = []
  engine.edgeCost = (edge, prev) => {
    if (edge.id === 4) arrivals.push(prev)
    return original(edge, prev)
  }
  const result = await engine.searchKShortest(0, 4, 2)
  assert.equal(result.paths.length, 2)
  assert.deepEqual(Array.from(result.paths[1].nodes), [0, 1, 5, 2, 3, 4])
  assert.equal(result.paths[1].lengthM, 66)
  assert.deepEqual(arrivals, [0, 0])
  assert.equal(stats.box, 2)
})

test('a single corridor does not spend the spur budget or falsely report truncation', async () => {
  const { engine, stats } = corridor(500, false)
  const result = await engine.searchKShortest(0, 500, 3)
  assert.equal(result.paths.length, 1)
  assert.equal(result.reason, 'found')
  assert.equal(stats.reach, 1)
  assert.equal(stats.radius, 1000)
})
