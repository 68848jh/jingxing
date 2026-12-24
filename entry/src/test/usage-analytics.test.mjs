import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { runInNewContext } from 'node:vm'

const source = readFileSync(new URL('../main/ets/services/UsageAnalytics.ets', import.meta.url), 'utf8')
const body = stripTypeScriptTypes(source, { mode: 'transform' }).replace(/^import [^;]+;/gm, '').replace(/^export /gm, '')
const tick = () => new Promise(resolve => setImmediate(resolve))

function app(disk = new Map()) {
  const state = { agreed: true, enabled: true, active: true, now: Date.parse('2026-12-23T15:59:59Z'),
    code: 1000102, name: '1.0.1', status: 200, requests: [], disk, opens: 0 }
  const timers = new Map()
  let serial = 0
  const deps = {
    Date: class extends Date { static now() { return state.now } },
    remoteConfigService: {isAnalyticsEnabled: () => state.enabled},
    privacyConsentService: {isAgreed: () => state.agreed},
    AppStorage: {get: () => state.active},
    preferences: {getPreferences: async () => {
      state.opens++
      return {getSync:(k, fallback) => disk.get(k) ?? fallback, putSync:(k,v) => disk.set(k,v), flush:async()=>{}}
    }},
    bundleManager: {BundleFlag:{}, getBundleInfoForSelf:async()=>({ versionCode:state.code, versionName:state.name })},
    util: {generateRandomUUID: () => '3c0f9549-8250-4f13-8fd4-0354ef8e7ca3'},
    CAMERA_DATA_BASE_URL: 'https://example.invalid',
    http: {RequestMethod:{POST:'POST'}, HttpDataType:{}, createHttp:()=>({
      async request(url, options) {
        assert.equal(url,'https://example.invalid/api/analytics/report')
        assert.equal(options.method,'POST')
        state.requests.push(JSON.parse(options.extraData))
        if (state.wait) await state.wait
        if (!state.status) throw Error('offline')
        return {responseCode:state.status}
      }, destroy() {}
    })},
    setTimeout(fn, ms) { timers.set(++serial,{fn,ms}); return serial },
    clearTimeout(id) { timers.delete(id) }
  }
  const { usageAnalytics: service, UsageAction: action } = runInNewContext(body+';({usageAnalytics,UsageAction})',deps)
  async function start() { service.foreground({}); await tick() }
  async function fire(ms) {
    const timer = [...timers].find(([,item])=>item.ms === ms)
    assert.ok(timer,'missing timer '+ms)
    timers.delete(timer[0]);timer[1].fn();await tick()
  }
  return { state, service, action, start, fire, timers }
}

test('no identifier, preference access or network before consent and remote enablement', async () => {
  for (const field of ['agreed','enabled','active']) {
    const {state,service,action,start,timers} = app()
    state[field]=false
    await start();service.record(action.SEARCH);service.background();await tick()
    assert.equal(state.opens,0);assert.equal(timers.size,0);assert.equal(state.requests.length,0)
  }
})

test('six allowed actions are batched, persist across restarts and contain no event details', async () => {
  const {state,service,action,start,fire} = app()
  await start();await fire(800)
  for (const k of Object.values(action)) service.record(k)
  service.record(action.SEARCH)
  assert.equal(state.requests.length,1)
  await fire(10000)
  assert.deepEqual(state.requests[1],{installId:state.disk.get('install'),versionCode:1000102,versionName:'1.0.1',
    day:'2026-12-23',counts:{search:2,plan:1,navigate:1,permit:1,favorite:1,largeFont:1}})
  const next=app(state.disk);await next.start();next.service.record(action.PLAN);next.service.background();await tick()
  assert.equal(next.state.requests[0].counts.plan,2)
  assert.equal(next.state.requests[0].installId,state.requests[0].installId)
})

test('Beijing midnight rolls the day, retries an offline previous day and keeps its original version', async () => {
  const first=app();await first.start();first.state.status=0
  first.service.record(first.action.SEARCH);await first.fire(800)
  const next=app(first.state.disk);next.state.now+=2000;next.state.code++;next.state.name='1.0.2'
  await next.start();await next.fire(800);await next.fire(800)
  assert.deepEqual(next.state.requests[0],first.state.requests[0])
  assert.equal(next.state.requests[1].day,'2026-12-24')
  assert.equal(next.state.requests[1].versionName,'1.0.2')
  assert.deepEqual(next.state.requests[1].counts,{})
})

test('in-flight completion never loses newer clicks and disabling stops queued uploads', async () => {
  const {service,action,state,start,fire}=app();await start()
  let finish;state.wait=new Promise(resolve=>{finish=resolve})
  await fire(800);service.record(action.PLAN);finish();await tick();await fire(10000)
  assert.deepEqual(state.requests[1].counts,{plan:1})
  service.record(action.SEARCH);state.enabled=false;await fire(10000);service.background();await tick()
  assert.equal(state.requests.length,2)
})

test('server stop signal cancels scheduled retries even with cached enabled config', async () => {
  const {service,action,state,start,fire,timers}=app();state.status=403;await start();await fire(800)
  service.record(action.PLAN);service.background();await tick()
  assert.equal(timers.size,0);assert.equal(state.requests.length,1)
})
