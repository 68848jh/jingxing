import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { runInNewContext } from 'node:vm'

const source = readFileSync(new URL('../main/ets/services/FontScaleService.ets', import.meta.url), 'utf8')
const body = stripTypeScriptTypes(source, { mode: 'transform' }).replace(/^import .*$/gm, '').replace(/^export /gm, '')

function launch(saved, fail = '') {
  const scales = []
  let observer
  let value = saved
  const prefs = {
    getSync: (_, fallback) => value ?? fallback,
    putSync: (_, next) => { value = next },
    flushSync() {
      if (fail === 'write') throw Error('write')
      saved = value
    }
  }
  const app = {
    onSystemConfigurationUpdated(callback) { observer = callback },
    setFontSizeScale(scale) {
      if (fail === 'apply') throw Error('apply')
      scales.push(scale)
    }
  }
  const service = runInNewContext(body + ';fontScaleService', {
    preferences: { getPreferencesSync: () => prefs }, makeLogger: () => ({ w() {} })
  })
  service.init({ config: { fontSizeScale: 1.1 }, getApplicationContext: () => app })
  return { service, scales, observer, saved: () => saved }
}

test('display follows system by default and restores the large font on restart', () => {
  const first = launch()
  assert.equal(first.service.enabled, false)
  assert.deepEqual(first.scales, [])
  assert.ok(first.service.setEnabled(true))
  assert.ok(first.service.setEnabled(true))
  assert.deepEqual(first.scales, [1.45])
  const second = launch(first.saved())
  assert.equal(second.service.enabled, true)
  assert.deepEqual(second.scales, [1.45])
  second.observer.onFontSizeScaleUpdated(1.2)
  assert.ok(second.service.setEnabled(false))
  second.observer.onFontSizeScaleUpdated(1.3)
  assert.deepEqual(second.scales, [1.45, 1.45, 1.2, 1.3])
  assert.equal(second.saved(), false)
})

for (const failure of ['write', 'apply']) {
  test('large font remains off on failure to ' + failure, () => {
    const run = launch(false, failure)
    assert.equal(run.service.setEnabled(true), false)
    assert.equal(run.service.enabled, false)
    assert.equal(run.saved(), false)
    assert.deepEqual(run.scales, [])
  })
}
