import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { runInNewContext } from 'node:vm'

function loadNormalizer() {
  const source = readFileSync(new URL('../main/ets/services/CameraJsonService.ets', import.meta.url), 'utf8')
  const start = source.indexOf('export function normalizeCameraIconType')
  const end = source.indexOf('\n}', start) + 2
  assert.ok(start >= 0 && end > start)
  const js = stripTypeScriptTypes(source.slice(start, end).replace('export function', 'function')
    + '\nnormalizeCameraIconType', { mode: 'transform' })
  return runInNewContext(js, { YANQING_DISTRICT_LABEL: '延庆区' })
}

test('Yanqing inner-permit points are normalized to outer-permit points', () => {
  const normalize = loadNormalizer()
  assert.equal(normalize('延庆区 劳动局路口北', '2'), '6')
  assert.equal(normalize('【六环外】延庆区 京藏高速', '2'), '6')
  assert.equal(normalize('延庆夏都大桥北', '2'), '6')
})

test('the policy mapping does not alter other districts or other types', () => {
  const normalize = loadNormalizer()
  assert.equal(normalize('昌平区 G6 辅路', '2'), '2')
  assert.equal(normalize('昌平区 延庆方向出口', '2'), '2')
  assert.equal(normalize('延庆区 某点位', '1'), '1')
  assert.equal(normalize('延庆区 某点位', '4'), '4')
  assert.equal(normalize('延庆区 某点位', '6'), '6')
})

test('bundled camera data contains no remaining Yanqing inner-permit records', () => {
  const points = JSON.parse(readFileSync(new URL('../main/resources/rawfile/cameras.json', import.meta.url), 'utf8'))
  const yanqing = points.filter(p => String(p.roadName || '').replace(/【[^】]*】/g, '').trim().startsWith('延庆'))
  assert.equal(yanqing.length, 92)
  assert.equal(yanqing.filter(p => p.iconType === '2').length, 0)
  assert.equal(yanqing.filter(p => p.iconType === '6').length, 92)
})
