// node --test entry/src/test/route-validation.test.mjs
// 只覆盖路线验收的纯逻辑边界，不依赖 ArkUI 或真实地图 SDK。
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { runInNewContext } from 'node:vm'

function loadValidation() {
  const source = readFileSync(new URL('../main/ets/services/RouteValidationEngine.ets', import.meta.url), 'utf8')
  const js = stripTypeScriptTypes(source, { mode: 'transform' })
    .replace(/^import [^;]+;/gm, '')
    .replace(/^export /gm, '')
  return runInNewContext(js + '\n;({RouteValidationEngine, RouteValidationStatus, RoutePruneVerdict})', {
    mapCommon: {}, CameraSpatialEngine: class {}, RouteEvaluationEngine: class {}
  })
}

const point = (latitude, longitude) => ({ latitude, longitude })

test('route validation rejects malformed and zero-length polylines', () => {
  const { RouteValidationEngine, RouteValidationStatus } = loadValidation()
  const index = { isEmpty: () => false }
  const evaluator = { evaluate: () => ({ hitCount: 0, hitIds: [] }) }
  const engine = new RouteValidationEngine(evaluator, index)

  assert.equal(engine.validate([point(39.9, 116.3)]).status, RouteValidationStatus.INVALID_ROUTE)
  assert.equal(engine.validate([point(39.9, 116.3), point(39.9, 116.3)]).status,
    RouteValidationStatus.INVALID_ROUTE)
  assert.equal(engine.validate([point(39.9, 116.3), point(NaN, 116.3)]).invalidCoordinateCount, 1)
})

test('route validation keeps search truncation informational', () => {
  const { RouteValidationEngine, RouteValidationStatus } = loadValidation()
  const index = { isEmpty: () => false }
  const evaluator = { evaluate: () => ({ hitCount: 0, hitIds: [] }) }
  const engine = new RouteValidationEngine(evaluator, index)
  const result = engine.validate([point(39.9, 116.3), point(39.901, 116.301)], true)

  assert.equal(result.status, RouteValidationStatus.PASSED)
  assert.equal(result.passed, true)
  assert.equal(result.searchTruncated, true)
})

test('route validation distinguishes insufficient camera data from a clean route', () => {
  const { RouteValidationEngine, RouteValidationStatus } = loadValidation()
  const evaluator = { evaluate: () => ({ hitCount: 0, hitIds: [] }) }
  const engine = new RouteValidationEngine(evaluator, { isEmpty: () => true })
  const result = engine.validate([point(39.9, 116.3), point(39.901, 116.301)])

  assert.equal(result.status, RouteValidationStatus.INSUFFICIENT_DATA)
  assert.equal(result.passed, false)
})

test('route validation reports remaining camera ids without changing the pass rule', () => {
  const { RouteValidationEngine, RouteValidationStatus } = loadValidation()
  const engine = new RouteValidationEngine(
    { evaluate: () => ({ hitCount: 2, hitIds: ['cam-a', 'cam-b'] }) },
    { isEmpty: () => false }
  )
  const result = engine.validate([point(39.9, 116.3), point(39.901, 116.301)])

  assert.equal(result.status, RouteValidationStatus.HAS_REMAINING_RISK)
  assert.equal(result.passed, false)
  assert.deepEqual(result.hitCameraIds, ['cam-a', 'cam-b'])
})

test('route assess keeps improving candidates and prunes regressions', () => {
  const { RouteValidationEngine, RoutePruneVerdict } = loadValidation()
  const line = [point(39.9, 116.3), point(39.901, 116.301)]
  const index = { isEmpty: () => false }
  const evaluator = { evaluate: () => ({ hitCount: 1, hitIds: ['cam-a'], clearM: 80 }) }
  const engine = new RouteValidationEngine(evaluator, index)

  assert.equal(engine.assess(line, 2).verdict, RoutePruneVerdict.KEEP)
  assert.equal(engine.assess(line, 0).verdict, RoutePruneVerdict.PRUNE)
  assert.equal(engine.assess(line, 1, { maxHits: 1, pruneWeakTie: true, minClearM: 100 }).verdict,
    RoutePruneVerdict.PRUNE)
})
