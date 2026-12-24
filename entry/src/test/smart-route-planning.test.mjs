import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { runInNewContext } from 'node:vm'

function load(name, deps, names) {
  const source = readFileSync(new URL('../main/ets/services/' + name + '.ets', import.meta.url), 'utf8')
  const js = stripTypeScriptTypes(source, { mode: 'transform' })
    .replace(/^import [^;]+;/gm, '').replace(/^export /gm, '')
  return runInNewContext(js + '\n;({' + names + '})', { ...deps })
}

function harness() {
  const deps = { hilog: { info() {} } }
  Object.assign(deps, load('CameraDirectionEngine', deps, 'CameraDirectionEngine'))
  Object.assign(deps, load('CameraSpatialEngine', deps, 'CameraSpatialEngine'))
  Object.assign(deps, load('RouteEvaluationEngine', deps, 'RouteEvaluationEngine'))
  return load('SmartRoutePlanningEngine', deps, 'SmartRoutePlanningEngine,checkRouteWarp')
}

const p = (latitude, longitude = 116.3) => ({ latitude, longitude })
const origin = p(39.9), destination = p(39.902)
const candidate = (hitCount, riskCost, lengthM, clearM) => ({
  polyline: [origin, destination], evaluation: { hitCount, riskCost, lengthM, clearM }
})

test('candidate ranking prioritizes hit count, then risk, then substantial distance changes', () => {
  const { SmartRoutePlanningEngine: Engine } = harness()
  assert.equal(Engine.better(candidate(0, 100, 2000, 1), candidate(1, 0, 1000, 100)), true)
  assert.equal(Engine.better(candidate(1, 10, 2000, 1), candidate(1, 20, 1000, 100)), true)
  const short = candidate(0, 0, 1000, 10), long = candidate(0, 0, 1060, 100)
  assert.equal(Engine.better(short, long), true)
  assert.equal(Engine.better(long, short), false)
})

test('equivalent candidates do not outrank themselves and nearby lengths prefer clearance', () => {
  const { SmartRoutePlanningEngine: Engine } = harness()
  const a = candidate(0, 0, 1000, 10), b = candidate(0, 0, 1040, 20)
  assert.equal(Engine.better(a, a), false)
  assert.equal(Engine.better(b, a), true)
  assert.equal(Engine.better(a, b), false)
})

test('warp checks reject invalid coordinates, missing points, discontinuities and endpoint offsets', () => {
  const { checkRouteWarp } = harness()
  assert.equal(checkRouteWarp([origin, p(NaN)], origin, destination).reason, 'invalid_coordinate')
  assert.equal(checkRouteWarp([origin], origin, destination).reason, 'too_few_points')
  assert.equal(checkRouteWarp([origin, p(40)], origin, p(40)).reason, 'discontinuity')
  assert.equal(checkRouteWarp([p(39.91), p(39.912)], origin, destination).reason, 'endpoint_offset')
  assert.equal(checkRouteWarp([origin, destination], origin, destination).warped, false)
})

test('a long but continuous detour is not rejected only for its length ratio', () => {
  const { checkRouteWarp } = harness()
  const result = checkRouteWarp([origin, p(39.91), p(39.91, 116.31), destination], origin, destination)
  assert.equal(result.warped, false)
  assert.ok(result.lengthRatio > 10)
})

test('pickBest rejects only malformed candidates, not the whole batch', () => {
  const { SmartRoutePlanningEngine: Engine } = harness()
  const engine = Object.assign(Object.create(Engine.prototype), { origin, destination, stageMs: [] })
  const valid = candidate(0, 0, 224, 100)
  const invalid = { ...candidate(0, 0, 1, 1000), polyline: [origin, p(NaN)] }
  assert.equal(engine.pickBest([invalid, valid]), valid)
  assert.equal(engine.pickBest([invalid]), null)
})

test('missing or identical endpoint snaps never produce a straight-line graph candidate', async () => {
  const { SmartRoutePlanningEngine: Engine } = harness()
  for (const snaps of [[-1, 2], [1, -1], [1, 1]]) {
    const pending = snaps.slice()
    const engine = Object.assign(Object.create(Engine.prototype), {
      origin, destination, stageMs: [],
      graph: { nearestNode: () => pending.shift(), canReach: () => { throw Error('must skip search') } }
    })
    assert.equal((await engine.searchOnGraph(2, 300, false, [])).length, 0)
  }
})

test('disconnected endpoints skip candidate search and record the reason', async () => {
  const { SmartRoutePlanningEngine: Engine } = harness()
  const snaps = [0, 2]
  const engine = Object.assign(Object.create(Engine.prototype), {
    origin, destination, stageMs: [],
    graph: { nearestNode: () => snaps.shift(), canReach: () => false, nodeCount: () => 3, edgeCount: () => 1 }
  })
  assert.equal((await engine.searchOnGraph(2, 300, false, [])).length, 0)
  assert.match(engine.stageMs[0], /disconnected/)
})

test('same length and endpoints do not collapse distinct road sources', () => {
  const { SmartRoutePlanningEngine: Engine } = harness()
  const a = { polyline: [origin, p(39.901), destination], segments: [] }
  const engine = Object.assign(Object.create(Engine.prototype), { sources: [a] })
  assert.equal(engine.hasSourceLine(structuredClone(a)), true)
  assert.equal(engine.hasSourceLine({ ...a, polyline: [origin, p(39.901, 116.302), destination] }), false)
  assert.equal(engine.hasSourceLine({ ...a, segments: [{ name: '辅路' }] }), false)
})
