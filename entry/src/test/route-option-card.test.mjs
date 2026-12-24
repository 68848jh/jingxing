import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { runInNewContext } from 'node:vm'

// 只加载实际展示计算，不把 ArkUI DSL 当作 TypeScript 编译。
function card(route) {
  const source = readFileSync(new URL('../main/ets/components/RouteOptionCard.ets', import.meta.url), 'utf8')
  const formatters = source.slice(source.indexOf('function formatDistanceM'), source.indexOf('/** 路线方案卡'))
  const start = source.indexOf('  private detourText()')
  const end = source.indexOf('  @Builder', start)
  assert.ok(start >= 0 && end > start)
  const js = stripTypeScriptTypes(formatters + '\nclass Card {\n' + source.slice(start, end) + '\n}',
    { mode: 'transform' })
  const Card = runInNewContext(js + '\nCard')
  return Object.assign(new Card(), { route })
}

test('ordinary routes and missing baselines do not claim a detour', () => {
  assert.equal(card({ isAvoiding: false, baselineDistanceMeters: 1000, distanceMeters: 2000 }).detourText(), '')
  assert.equal(card({ isAvoiding: true, distanceMeters: 2000 }).detourText(), '')
})

test('route card explains distance and time relative to its baseline', () => {
  assert.equal(card({ isAvoiding: true, baselineDistanceMeters: 1000, distanceMeters: 1500,
    baselineDurationSeconds: 600, durationSeconds: 720 }).detourText(),
  '为避开拍摄点：多绕 500米 · 多花 2分钟')
})

test('sub-minute detours never say zero minutes', () => {
  for (const extra of [1, 29, 59]) {
    assert.match(card({ isAvoiding: true, baselineDistanceMeters: 9400, distanceMeters: 9200,
      baselineDurationSeconds: 1020, durationSeconds: 1020 + extra }).detourText(), /多花 不到1分钟/)
  }
})

test('shorter routes do not show negative detour values', () => {
  assert.equal(card({ isAvoiding: true, baselineDistanceMeters: 1000, distanceMeters: 900,
    baselineDurationSeconds: 600, durationSeconds: 720 }).detourText(),
  '为避开拍摄点：未增加距离 · 多花 2分钟')
  assert.equal(card({ isAvoiding: true, baselineDistanceMeters: 1000, distanceMeters: 900,
    baselineDurationSeconds: 600, durationSeconds: 500 }).detourText(), '')
})
