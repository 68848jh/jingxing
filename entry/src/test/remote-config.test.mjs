// node --test entry/src/test/remote-config.test.mjs (Node 24+).
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { runInNewContext } from 'node:vm'

function serviceHarness() {
  const source = readFileSync(new URL('../main/ets/services/RemoteConfigService.ets', import.meta.url), 'utf8')
  const js = stripTypeScriptTypes(source, { mode: 'transform' })
  const names = [...source.matchAll(/^export (?:class|enum|function|const) (\w+)/gm)].map(match => match[1])
  const body = js.replace(/^import [^;]+;/gm, '').replace(/^export /gm, '')
  const deps = {
    APP_DISPLAY_NAME: '京行',
    APP_TAGLINE: '',
    COPYRIGHT_YEAR: '2026',
    ICP_LICENSE: '',
    ICP_LICENSE_URL: '',
    COMMUNITY_NOTES: [],
    QQ_GROUP_NUMBER: '',
    FixedConfig: { ROUTE_LEARNING_REMOTE_ENABLED: false, ROUTE_LEARNING_BASE_URL: '' },
    makeLogger: () => ({ evt() {} }),
    FEEDBACK_DESC_MAX: 500,
    FEEDBACK_EMAIL: 'test@example.invalid',
    FEEDBACK_SUBJECT_PREFIX: '反馈',
    FEEDBACK_TYPES: [],
    SHOT_CACHE_MAX_COUNT: 20,
    SHOT_TIMEOUT_MS: 1000,
    SHOT_TTL_MS: 60000,
    ALLOW_CELLULAR_DOWNLOAD: false,
    CAMERA_DATA_BASE_URL: 'https://example.invalid',
    CHECK_TIMEOUT_MS: 1000,
    DOWNLOAD_TIMEOUT_MS: 5000,
    hilog: { info() {}, warn() {} }
  }
  Object.assign(deps, runInNewContext(body + '\n;({' + names.join(',') + '})', deps))
  const service = new deps.RemoteConfigService()
  service.appVersionCode = 1010001
  return service
}

test('reward menu defaults off and follows remote enabled flag', () => {
  const service = serviceHarness()
  assert.equal(service.isRewardEnabled(), false)

  const enabled = service.parseConfig(JSON.stringify({
    configVersion: 1,
    reward: { enabled: true }
  }))
  assert.ok(enabled)
  service.current = enabled
  assert.equal(service.isRewardEnabled(), true)

  const disabled = service.parseConfig(JSON.stringify({
    configVersion: 2,
    reward: { enabled: false }
  }))
  assert.ok(disabled)
  service.current = disabled
  assert.equal(service.isRewardEnabled(), false)
})

test('reward menu stays off when remote section is missing, invalid, or outside version range', () => {
  const service = serviceHarness()
  for (const config of [
    { configVersion: 1 },
    { configVersion: 2, reward: { enabled: 'true' } },
    { configVersion: 3, reward: { enabled: true, minVersionCode: 1010002 } }
  ]) {
    const parsed = service.parseConfig(JSON.stringify(config))
    assert.ok(parsed)
    service.current = parsed
    assert.equal(service.isRewardEnabled(), false)
  }
})
