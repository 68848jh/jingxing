// node --test entry/src/test/bjz.test.mjs (Node 24+). Only load the business modules, never the network adapter.
import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { runInNewContext } from 'node:vm'

function harness() {
  const storage = new Map()
  const store = {
    getSync: (key, fallback) => storage.get(key) ?? fallback,
    putSync: (key, value) => storage.set(key, value),
    deleteSync: key => storage.delete(key),
    put: async (key, value) => { storage.set(key, value) },
    flush: async () => {}
  }
  const mock = { privacy: true, session: true, store, storage, requests: [], sent: [], cars: [],
    now: Date.parse('2026-12-14T15:59:59Z'), dates: [], qualification: { code: 200, data: true },
    receipt: { code: 200, data: { applyId: 'receipt' } } }
  const deps = {
    makeLogger: () => ({ i() {}, w() {}, evt() {} }),
    bjzSessionService: { hasSession: () => mock.session, ensureJjzToken: async () => {
      await mock.beforeRequest?.()
      return { ok: mock.session, token: '', needLogin: !mock.session }
    } },
    bjzPostJson: (url, raw) => mock.post(url, raw),
    privacyConsentService: { isAgreed: () => mock.privacy },
    preferences: { getPreferences: async () => store },
    AppStorage: { setOrCreate() {}, get() {} }, setTimeout: callback => callback(),
    Date: class extends Date { static now() { return mock.now } }
  }
  // Transform only imports and exports. Fail on any attempt to use the real HTTP layer.
  for (const path of ['config/BjzConfig', 'models/BjzModels', 'models/BjzTripSuggestions', 'services/BjzPermitService', 'services/BjzRenewService',
    'services/BjzSessionService']) {
    const source = readFileSync(new URL('../main/ets/' + path + '.ets', import.meta.url), 'utf8')
    const js = stripTypeScriptTypes(source, { mode: 'transform' })
    const names = [...source.matchAll(/^export (?:class|enum|function|const) (\w+)/gm)].map(m => m[1])
    const body = js.replace(/^import [^;]+;/gm, '').replace(/^export /gm, '')
    Object.assign(deps, runInNewContext(body + '\n;({' + names.join(',') + '})', { ...deps }))
  }
  const { BjzRenewService, todayStart, formatBjzDate, dayStartOffset } = deps
  const date = n => formatBjzDate(dayStartOffset(todayStart(), n))
  mock.dates = [date(2), date(-1), 'bad', date(1), date(0)]
  mock.post = async (url, raw) => {
    const path = url.slice(deps.BJZ_JJZ_BASE.length)
    mock.requests.push(path)
    let body
    if (path === deps.BJZ_PATH_STATE_LIST) body = { code: 200, data: { bzclxx: mock.cars } }
    else if (path === deps.BJZ_PATH_JSRXX) body = { code: 200, data: { jsrxm: 'Test', jszh: 'L', dabh: 'F' } }
    else if (path === deps.BJZ_PATH_CHECK_NUM) body = mock.qualification
    else if (path === deps.BJZ_PATH_CHECK_HANDLE) {
      assert.ok(['01', '02'].includes(JSON.parse(raw).jjzzl))
      body = { code: 200, data: { jjrqs: mock.dates } }
    } else if (path === deps.BJZ_PATH_INSERT_APPLY) {
      const payload = JSON.parse(raw)
      mock.sent.push(payload)
      assert.ok(['01', '02'].includes(payload.jjzzl))
      assert.ok(JSON.parse(storage.get('pendingApply')).some(p => p.plate === payload.hphm))
      if (!mock.receipt) return { ok: false, status: 0, body: '', error: 'timeout' }
      body = mock.receipt
    } else throw Error('Unexpected call')
    return { ok: true, body: JSON.stringify(body) }
  }
  const car = id => ({ vId: String(id), hpzl: '02', hphm: 'mock-' + id, bzxx: [], ecbzxx: [], listsComplete: true })
  const permit = (n, status) => ({ jjzzl: '02', yxqs: date(n - 6), yxqz: date(n), blztmc: status })
  const trip = { address: '模拟地址', district: '测试区', districtCode: 'test', longitude: 116, latitude: 40,
    mapLongitude: 116.006, mapLatitude: 40.006, roadName: '测试路', roadCode: 'R', reasonCode: 'T',
    reasonLabel: '测试', applyDate: date(0) }
  const init = async () => {
    const service = new BjzRenewService()
    await service.init({})
    return service
  }
  const ready = async () => {
    const service = await init()
    assert.ok(await service.resetAuthorization(true))
    return service
  }
  return { ...deps, mock, car, date, permit, trip, init, ready }
}

// Exercise the page's state transitions without a WebView or the ArkUI rendering DSL.
function pageHarness(overrides = {}) {
  const h = harness()
  const source = readFileSync(new URL('../main/ets/pages/PermitApplyPage.ets', import.meta.url), 'utf8')
  const fields = source.slice(source.indexOf('struct PermitApplyPage'), source.indexOf('  build() {'))
    .replace('struct PermitApplyPage', 'class PermitApplyPage').replace(/@(State|StorageProp|Watch)(\([^)]*\))? /g, '')
  const js = stripTypeScriptTypes(fields + '}', { mode: 'transform' })
  const page = runInNewContext(js + '\nnew PermitApplyPage()', {
    remoteConfigService: { isPermitHistoryEnabled: () => true, isPermitHistoryFilterEnabled: () => false },
    ...h, ...overrides, webview: { WebviewController: class {} }, extractSsoToken: () => 'unused',
    Scroller: class {}
  })
  return { ...h, page, source }
}

test('login form is inline and starts without authorization', () => {
  const { page, mock, source } = pageHarness()
  page.ready = true
  assert.equal(page.consent, false)
  assert.equal(page.autoRenew, false)
  assert.equal(page.loginMode, 'password')
  // 不再有弹层与 WebView：登录表单直接内联在授权卡里
  assert.doesNotMatch(source, /bindSheet|catchToken|OfficialAuthorization|LoginSheet/)
  assert.match(source, /LoginForm\(\)/)
  assert.equal(mock.storage.size, 0)
  assert.doesNotMatch(source.slice(source.indexOf('  AuthCard() {'), source.indexOf('  PermitCards() {')), /logout|退出授权/)
})

test('foreign person submits as no unless yes is selected', () => {
  const { page, source } = pageHarness()
  assert.equal(page.foreignPerson, 'no')
  assert.match(source, /是否港澳台及外籍人士/)
  assert.equal(page.dateLabel('2026-12-17'), '12月17日 星期四')
  page.foreignPerson = 'yes'
  assert.equal(page.foreignPerson, 'yes')
  page.foreignPerson = 'no'
  assert.equal(page.foreignPerson, 'no')
})

test('first application only enables outer auto-renew after trip save and setting both succeed', async () => {
  const { BjzPermitType, BjzRenewOutcome, car, trip } = harness()
  const makePage = (type, saveResult, enableResult) => {
    const calls = []
    const dialogs = []
    let autoRenew = false
    const renewal = {
      submitFirstApplication: async (_car, _info, _confirmed, submittedType) => {
        calls.push(['submit', submittedType])
        return { outcome: BjzRenewOutcome.SUCCESS, reason: '申请已提交', plate: '' }
      },
      saveTrip: async () => {
        calls.push(['save'])
        return saveResult
      },
      setAutoRenew: async enabled => {
        calls.push(['enable', enabled])
        autoRenew = enableResult && enabled
        return enableResult
      },
      isAutoRenewEnabled: () => autoRenew,
      pendingDate: () => ''
    }
    const { page } = pageHarness({ bjzRenewService: renewal })
    page.applyType = type
    page.showResult = res => { page.tip = res.reason }
    page.cancelEditing = () => { page.editing = false }
    page.loadData = async () => {}
    page.runRenew = () => {}
    page.getUIContext = () => ({ showAlertDialog: dialog => { dialogs.push(dialog) } })
    return { page, calls, dialogs }
  }

  const manual = makePage(BjzPermitType.OUTER, true, true)
  manual.page.toggleRenew(true)
  assert.deepEqual(manual.calls, [])
  assert.match(manual.dialogs[0].message, /不会自动办理首次申请/)
  assert.match(manual.dialogs[0].message, /应用关闭期间不会定时办理/)
  manual.dialogs[0].secondaryButton.action()
  await new Promise(resolve => setImmediate(resolve))
  assert.deepEqual(manual.calls, [['enable', true]])
  assert.equal(manual.page.autoRenew, true)

  const declined = makePage(BjzPermitType.OUTER, true, true)
  declined.page.toggleRenew(true)
  declined.dialogs[0].primaryButton.action()
  assert.deepEqual(declined.calls, [])
  assert.equal(declined.page.autoRenew, false)

  const failedSave = makePage(BjzPermitType.OUTER, false, true)
  await failedSave.page.finishTrip(car(1), trip, true)
  assert.deepEqual(failedSave.calls.map(call => call[0]), ['submit', 'save'])
  assert.match(failedSave.page.tip, /续办行程保存失败/)
  assert.doesNotMatch(failedSave.page.tip, /已保存为续办行程并开启自动续办/)

  const failedEnable = makePage(BjzPermitType.OUTER, true, false)
  await failedEnable.page.finishTrip(car(1), trip, true)
  assert.deepEqual(failedEnable.calls.map(call => call[0]), ['submit', 'save', 'enable'])
  assert.match(failedEnable.page.tip, /自动续办开启失败/)

  const complete = makePage(BjzPermitType.OUTER, true, true)
  await complete.page.finishTrip(car(1), trip, true)
  assert.deepEqual(complete.calls.map(call => call[0]), ['submit', 'save', 'enable'])
  assert.equal(complete.page.autoRenew, true)
  assert.match(complete.page.tip, /已保存为续办行程并开启自动续办/)
  assert.match(complete.dialogs[0].message, /需保持进京证授权有效/)

  const inner = makePage(BjzPermitType.INNER, true, true)
  await inner.page.finishTrip(car(1), trip, true)
  assert.deepEqual(inner.calls, [['submit', BjzPermitType.INNER]])
  assert.match(inner.page.tip, /六环内申请不会开启六环外自动续办/)
})

test('login and SMS requests require explicit authorization acceptance', async () => {
  const { page, mock } = pageHarness()
  page.loginMobile = '13800000000'
  page.loginPassword = 'test-password'
  page.loginCaptcha = '1234'
  page.smsCode = '123456'
  assert.equal(page.authorizationAccepted, false)
  for (const mode of ['password', 'sms']) {
    page.loginMode = mode
    await page.doLogin()
    assert.equal(page.loginError, '请先阅读并同意授权说明与免责声明')
    assert.equal(page.renewing, false)
  }
  await page.doSendSms()
  assert.equal(page.loginError, '请先阅读并同意授权说明与免责声明')
  assert.equal(page.smsSending, false)
  assert.equal(mock.requests.length, 0)
  assert.equal(mock.storage.size, 0)
})

test('first application suggests a destination without populating the draft until selected', () => {
  const { page, car, date, suggestOuterTrip, suggestedRoad } = pageHarness()
  page.editTrip(car(1), true)
  assert.equal(page.entryDate, '')
  assert.ok(page.draft.every(x => x === ''))
  const candidate = page.suggestion
  assert.notEqual(suggestOuterTrip(candidate.address).address, candidate.address)
  assert.equal(suggestedRoad(candidate.district, candidate.address), candidate.roadName)
  page.chooseSuggestion()
  assert.equal(page.draft[0], candidate.district)
  assert.equal(page.draft[2], candidate.address)
  assert.equal(page.draft[3], String(candidate.longitude))
  assert.equal(page.draft[4], String(candidate.latitude))
  assert.equal(page.draft[5], String(candidate.mapLongitude))
  assert.equal(page.draft[6], String(candidate.mapLatitude))
  assert.equal(page.draft[7], candidate.reasonLabel)
  assert.equal(page.draft[8], candidate.reasonCode)
  assert.equal(page.draft[9], candidate.roadName)
  assert.equal(page.draft[10], candidate.roadCode)
  for (const i of [3, 4, 5, 6, 10]) page.editField(i, 'old')
  page.editField(2, 'another destination')
  for (const i of [3, 4, 5, 6, 9, 10]) assert.equal(page.draft[i], '')
  page.editTrip(car(1), false)
  assert.equal(page.suggestion, undefined)
  assert.equal(page.entryDate, '')
})

test('first application only accepts dates from the official available list', async () => {
  const { ready, car, date, mock, trip, BjzRenewOutcome } = harness()
  const s = await ready(), c = car(1)
  mock.cars = [c]
  mock.dates = [date(1)]
  // 过去日期：拒绝，不发请求
  const past = await s.submitFirstApplication(c, { ...trip, applyDate: date(-1) }, true)
  assert.equal(past.outcome, BjzRenewOutcome.FAILED)
  assert.equal(mock.requests.length, 0)
  // 不在官方可选日期里：选不到日期，不提交
  const notOffered = await s.submitFirstApplication(c, { ...trip, applyDate: date(2) }, true)
  assert.notEqual(notOffered.outcome, BjzRenewOutcome.SUCCESS)
  assert.equal(mock.sent.length, 0)
  // 官方可选的第 2 日：按用户选定日期提交，不擅自换日期
  const ok = await s.submitFirstApplication(c, { ...trip, applyDate: date(1) }, true)
  assert.equal(ok.outcome, BjzRenewOutcome.SUCCESS)
  assert.deepEqual(mock.sent.map(p => p.jjrq), [date(1)])
})

test('strict calendar and Beijing midnight', () => {
  const h = harness()
  for (const bad of ['', '2026-02-29', '2026-04-31', '2026-00-10', '2026-12-01x', '2026-12-01 24:00:00', null]) {
    assert.equal(h.parseBjzTime(bad), -1)
  }
  assert.equal(h.parseBjzTime('2024/02/29 23:59:59'), Date.parse('2024-02-28T16:00:00Z'))
  assert.equal(h.permitTypeOf(''), h.BjzPermitType.UNKNOWN)
  assert.equal(h.permitTypeCode(h.BjzPermitType.UNKNOWN), '')
})

test('no automatic first applications and no submission without both consents', async () => {
  const { init, mock, car, trip } = harness()
  const s = await init(), c = car(1)
  mock.cars = [c]
  await s.submitFirstApplication(c, trip, true)
  await s.resetAuthorization(true)
  mock.privacy = false
  await s.submitFirstApplication(c, trip, true)
  assert.equal(mock.requests.length, 0)
  mock.privacy = true
  await s.setAutoRenew(true)
  await s.autoRenewIfDue()
  await s.submitFirstApplication(c, trip, false)
  await s.submitFirstApplication(c, { ...trip, address: '' }, true)
  assert.equal(mock.sent.length, 0)
})

test('confirmed first application survives concurrent requests and stale state after restart', async () => {
  const { init, ready, mock, car, trip, BjzRenewOutcome } = harness()
  const s = await ready(), c = car(1)
  mock.cars = [c]
  assert.equal(s.isAutoRenewEnabled(), false)
  const send = () => s.submitFirstApplication(c, trip, true)
  const [r] = await Promise.all([send(), send(), s.autoRenewIfDue(true)])
  assert.equal(r.outcome, BjzRenewOutcome.SUCCESS)
  assert.equal(mock.sent[0].jjrq, trip.applyDate)
  assert.equal(mock.sent[0].jjlk, trip.roadCode)
  assert.equal(mock.sent[0].xxdz, trip.address)
  await (await init()).submitFirstApplication(c, trip, true)
  assert.equal(mock.sent.length, 1)
})

test('incomplete state, conflict, unknown, active inner, unavailable dates and failed qualification block first applications', async () => {
  const { ready, mock, car, trip, permit, date } = harness()
  const s = await ready(), c = car(1)
  for (const row of [{ bzxx: null }, { ecbzxx: undefined }, { ecbzxx: [{}] }, { hphm: 'changed' },
    { bzxx: [permit(-1, '已失效')] }, { bzxx: [{ ...permit(0, '生效中'), jjzzl: '01' }] }]) {
    mock.cars = [{ ...c, ...row }]
    await s.submitFirstApplication(c, trip, true)
  }
  mock.cars = [c]
  await s.submitFirstApplication(c, { ...trip, applyDate: date(3) }, true)
  mock.qualification = { code: 200, data: false }
  await s.submitFirstApplication(c, trip, true)
  mock.qualification = { code: 403 }
  await s.submitFirstApplication(c, trip, true)
  assert.equal(mock.sent.length, 0)
})

test('multi-car renewal chooses earliest allowed day, skips active and malformed records', async () => {
  const { ready, mock, car, trip, permit, date } = harness()
  const s = await ready()
  const rows = [[permit(0, '生效中')], [permit(-1, '审核中')], [permit(-1, '已过期'), permit(3, '待生效')],
    [{ ...permit(-1, '已失效'), yxqz: '' }], [permit(-2, '已过期'), { ...permit(-1, '已过期'), bnbzyy: '不可办' }],
    [{ ...permit(-1, '已失效'), jjzzl: '03' }]]
  mock.cars = rows.map((ecbzxx, i) => ({ ...car(i), ecbzxx }))
  for (const c of mock.cars) assert.ok(await s.saveTrip(c, trip))
  await s.setAutoRenew(true)
  await s.autoRenewIfDue()
  // 只有车0（今天到期）可续且选次日；其余异常记录全部跳过
  assert.deepEqual(mock.sent.map(p => p.jjrq), [date(1)])
  await s.autoRenewIfDue(true)
  assert.equal(mock.sent.length, 1)
})

test('active permit on one vehicle blocks all other vehicles', async () => {
  const { ready, mock, car, trip, permit, crossVehicleBlock } = harness()
  const s = await ready()
  // 车0 有生效中证（2 天后到期），车1 的六环外证已过期——按跨车规则车1 也不能办
  const rows = [[permit(2, '生效中')], [permit(-1, '已过期')]]
  mock.cars = rows.map((ecbzxx, i) => ({ ...car(i), ecbzxx }))
  for (const c of mock.cars) assert.ok(await s.saveTrip(c, trip))
  await s.setAutoRenew(true)
  await s.autoRenewIfDue()
  assert.equal(mock.sent.length, 0)
  const active = { ...permit(2, '生效中'), vId: '0', status: '生效中' }
  const expired = { ...permit(-1, '已过期'), vId: '1', status: '已过期' }
  assert.notEqual(crossVehicleBlock([active, expired], car(1)), '')
  assert.equal(crossVehicleBlock([active], car(0)), '')
})

test('inner permit on one vehicle also blocks other vehicles', async () => {
  const { ready, mock, car, trip, permit, crossVehicleBlock } = harness()
  const s = await ready()
  // 车0 有生效中的六环内证（jjzzl=01），车1 不能办六环外
  const inner = { ...permit(2, '生效中'), jjzzl: '01', vId: '0', status: '生效中' }
  mock.cars = [{ ...car(0), bzxx: [inner] }, { ...car(1), ecbzxx: [] }]
  for (const c of mock.cars) assert.ok(await s.saveTrip(c, trip))
  await s.setAutoRenew(true)
  await s.autoRenewIfDue()
  assert.equal(mock.sent.length, 0)
  assert.notEqual(crossVehicleBlock([inner], car(1)), '')
})

test('timeout blocks same vehicle until exact official match even after logout', async () => {
  const { ready, mock, car, trip, permit, date, BjzRenewOutcome } = harness()
  const s = await ready(), c = car(1)
  mock.cars = [c]
  mock.receipt = null
  const res = await s.submitFirstApplication(c, trip, true)
  assert.equal(res.outcome, BjzRenewOutcome.PENDING_VERIFY)
  await s.resetAuthorization(false)
  await s.resetAuthorization(true)
  c.ecbzxx = [permit(5, '生效中')]
  await s.autoRenewIfDue(true)
  assert.equal(s.pendingDate(c), date(0))
  c.ecbzxx = [permit(6, '生效中')]
  await s.autoRenewIfDue(true)
  assert.equal(s.pendingDate(c), '')
  assert.equal(mock.sent.length, 1)
})

test('failed local journal write aborts submission', async () => {
  const { ready, mock, car, trip } = harness()
  const s = await ready(), c = car(1)
  mock.cars = [c]
  mock.store.flush = async () => { throw Error('disk full') }
  await s.submitFirstApplication(c, trip, true)
  assert.equal(mock.sent.length, 0)
})

test('logout clears persisted credentials and reports failed flush', async () => {
  const { BjzSessionService, mock } = harness()
  const session = new BjzSessionService()
  for (const key of ['ssoToken', 'jjzToken', 'ssoSavedAt', 'jjzSavedAt']) mock.storage.set(key, 'fake')
  await session.init({})
  assert.equal(session.hasSession(), true)
  assert.equal(await session.clear(), true)
  assert.equal(session.hasSession(), false)
  assert.equal(mock.storage.size, 0)
  mock.store.flush = async () => { throw Error('disk full') }
  assert.equal(await session.clear(), false)
})

test('unrecognized submit receipts keep protection after restart', async () => {
  for (const receipt of [{ code: 200 }, { code: 0 }, { code: 409 }, { code: 503 }, {}]) {
    const { ready, init, mock, car, trip, BjzRenewOutcome } = harness()
    const s = await ready(), c = car(1)
    mock.cars = [c]
    mock.receipt = receipt
    const res = await s.submitFirstApplication(c, trip, true)
    assert.equal(res.outcome, BjzRenewOutcome.PENDING_VERIFY)
    await (await init()).submitFirstApplication(c, trip, true)
    assert.equal(mock.sent.length, 1)
  }
})

test('unrecognized driver qualification returns stop before date selection', async () => {
  const { ready, mock, car, trip, BJZ_PATH_CHECK_HANDLE } = harness()
  const s = await ready(), c = car(1)
  mock.cars = [c]
  for (const data of [undefined, null, 'false', 0, { eligible: false }]) {
    mock.qualification = { code: 200, data }
    await s.submitFirstApplication(c, trip, true)
  }
  assert.ok(!mock.requests.includes(BJZ_PATH_CHECK_HANDLE))
  assert.equal(mock.sent.length, 0)
})

test('only explicit rejection allows a fresh confirmed application', async () => {
  const { ready, mock, car, trip, permit } = harness()
  const s = await ready(), c = car(1)
  mock.cars = [c]
  for (const row of [{ blztmc: '审核中' }, { blztmc: '已驳回', jjzzlmc: '进京证(六环内)' }]) {
    c.ecbzxx = [{ jjzzl: '02', ...row }]
    await s.submitFirstApplication(c, trip, true)
  }
  assert.equal(mock.sent.length, 0)
  c.ecbzxx = [{ jjzzl: '02', blztmc: '已驳回' }]
  await s.submitFirstApplication(c, trip, true)
  assert.equal(mock.sent.length, 1)
  c.ecbzxx.push(permit(6, '审核通过(生效中)'))
  c.bzxx = null
  await s.autoRenewIfDue(true)
  assert.equal(s.pendingDate(c), trip.applyDate)
  c.bzxx = []
  await s.autoRenewIfDue(true)
  assert.equal(s.pendingDate(c), '')
})

test('renewal rejects malformed start dates and uncertain status', async () => {
  const { ready, mock, car, trip, permit } = harness()
  const s = await ready(), c = car(1)
  mock.cars = [c]
  await s.saveTrip(c, trip)
  await s.setAutoRenew(true)
  for (const row of [{ yxqs: '' }, { blztmc: '即将过期' }, { jjzzlmc: '六环内' }]) {
    c.ecbzxx = [{ ...permit(-1, '已失效'), ...row }]
    await s.autoRenewIfDue(true)
  }
  assert.equal(mock.sent.length, 0)
})

test('manual review follows a re-bound plate, never a reused id with a different plate', async () => {
  const { ready, mock, car, trip, init } = harness()
  const s = await ready(), c = car(1)
  mock.cars = [c]
  await s.submitFirstApplication(c, trip, true)
  assert.equal(await s.clearAfterReview({ ...c, hphm: 'other' }, trip.applyDate), false)
  const rebound = { ...c, vId: 'changed' }
  assert.equal(s.pendingDate(rebound), trip.applyDate)
  assert.equal(await s.clearAfterReview(rebound, trip.applyDate), true)
  assert.equal((await init()).pendingDate(c), '')
})

test('foreground checks coalesce within a minute and resume at Beijing midnight', async () => {
  const { ready, mock, car, permit, trip, date } = harness()
  const s = await ready(), c = car(1)
  c.ecbzxx = [permit(1, '生效中')]
  mock.cars = [c]
  await s.saveTrip(c, trip)
  await s.setAutoRenew(true)
  await s.autoRenewIfDue()
  await s.autoRenewIfDue()
  assert.equal(mock.requests.length, 1)
  mock.now += 1000
  await s.autoRenewIfDue()
  assert.deepEqual(mock.sent.map(p => p.jjrq), [date(1)])
})

test('cancellation or date rollover just before transmission prevents sending', async () => {
  for (const action of ['midnight', 'revoke', 'disable']) {
    const { ready, mock, car, trip, permit } = harness()
    const s = await ready(), c = car(1)
    c.ecbzxx = [permit(-1, '已失效')]
    mock.cars = [c]
    await s.saveTrip(c, trip)
    await s.setAutoRenew(true)
    mock.beforeRequest = async () => {
      if (!s.pendingDate(c)) return
      if (action === 'midnight') mock.now += 1000
      if (action === 'revoke') await s.resetAuthorization(false)
      if (action === 'disable') await s.setAutoRenew(false)
    }
    await s.autoRenewIfDue()
    assert.equal(mock.sent.length, 0)
    assert.equal(s.pendingDate(c), '')
    assert.equal(mock.requests.length, 4)
  }
})

test('inner permit expiry day allows applying outer or inner', async () => {
  const { ready, car, date, applicationBlock, BjzPermitType } = harness()
  const c = car(1)
  const rec = (offset, status, type) => ({
    vId: '1', hphm: 'mock-1', hpzl: '02',
    jjzzl: type === BjzPermitType.INNER ? '01' : '02',
    permitType: type, permitTypeName: '', applyId: '',
    effectiveTime: date(offset - 6), expireTime: date(offset),
    status, canRenew: true, blockReason: ''
  })
  const innerToday = rec(0, '生效中', BjzPermitType.INNER)
  // 六环内证今天到期：可办六环外，也可办六环内
  assert.equal(applicationBlock([innerToday], c, true, BjzPermitType.OUTER), '')
  assert.equal(applicationBlock([innerToday], c, true, BjzPermitType.INNER), '')
  // 六环内证生效中未到期（明天到期）：两个都拦
  const innerActive = rec(1, '生效中', BjzPermitType.INNER)
  assert.notEqual(applicationBlock([innerActive], c, true, BjzPermitType.OUTER), '')
  assert.notEqual(applicationBlock([innerActive], c, true, BjzPermitType.INNER), '')
})

test('inner application submits jjzzl=01 with day-2 date', async () => {
  const { ready, mock, car, trip, date, BjzPermitType, BjzRenewOutcome } = harness()
  const s = await ready(), c = car(1)
  mock.cars = [c]
  mock.dates = [date(1), date(2), date(3)]
  const res = await s.submitFirstApplication(c, { ...trip, applyDate: date(1) }, true, BjzPermitType.INNER)
  assert.equal(res.outcome, BjzRenewOutcome.SUCCESS)
  assert.equal(mock.sent.length, 1)
  assert.equal(mock.sent[0].jjzzl, '01')
  assert.equal(mock.sent[0].jjrq, date(1))
})

test('inBeijing trip uses stay address and jingState=1', async () => {
  const { car, trip, date, validTrip, buildOuterPayload } = harness()
  const c = car(1)
  const driver = { name: '张三', licenseNo: '110101199001011234', fileNo: '' }
  const inBj = { ...trip, inBeijing: true, stayAddress: '北京市朝阳区某小区', roadName: '', roadCode: '' }
  assert.equal(validTrip(inBj), true)
  const payload = buildOuterPayload(c, driver, inBj, date(1))
  assert.equal(payload.jingState, '1')
  assert.equal(payload.zjxxdz, '北京市朝阳区某小区')
  // 在京但无在京地址 → 无效
  assert.equal(validTrip({ ...inBj, stayAddress: '' }), false)
  // 不在京只要求道路名称，不要求手填道路代码
  assert.equal(validTrip({ ...trip, roadCode: '' }), true)
})

test('apply payload carries rylx (港澳台) and empty dabh', async () => {
  const { ready, car, mock, trip, date, BjzRenewOutcome, buildOuterPayload } = harness()
  const s = await ready(), c = car(1)
  mock.cars = [c]
  mock.dates = [date(1)]
  const res = await s.submitFirstApplication(c, { ...trip, applyDate: date(1), foreignPerson: 'no' }, true)
  assert.equal(res.outcome, BjzRenewOutcome.SUCCESS)
  assert.equal(mock.sent[0].rylx, '0')
  assert.equal(mock.sent[0].dabh, 'F')
  // 选「是」→ rylx=1（直接用 buildOuterPayload 验证，避免二次提交被防重拦截）
  const payloadYes = buildOuterPayload(car(1),
    { name: '张三', licenseNo: 'L', fileNo: 'F', foreignPerson: 'yes' },
    { ...trip, applyDate: date(1), foreignPerson: 'yes' }, date(1))
  assert.equal(payloadYes.rylx, '1')
})

test('permit history isolates vehicles, merges duplicates, sorts valid dates first without new requests', () => {
  const { permitHistory, car, mock } = harness()
  const vehicle = car(1)
  const a = { ...vehicle, applyId: '1', effectiveTime: '2026-01-01' }
  const b = { ...a, applyId: '2', effectiveTime: '2026-12-01' }
  const rows = [a, { ...a, hphm: 'other' }, b, { ...a, vId: 'other' }, { ...a },
    { ...a, applyId: '3', effectiveTime: '' }]
  assert.deepEqual(Array.from(permitHistory(rows, vehicle), p => p.applyId), ['2', '1', '3'])
  assert.equal(rows.length, 6)
  assert.equal(mock.requests.length, 0)
})

test('permit type filters isolate vehicles and retain unknown permits in all records', () => {
  const { permitHistory, BjzPermitType: type, car, mock } = harness()
  const vehicle = car(1)
  const rows = [type.INNER, type.OUTER, type.UNKNOWN].map(permitType =>
    ({ ...vehicle, permitType, effectiveTime: '2026-12-20' }))
  rows.push({ ...rows[0], vId: 'other' })
  assert.equal(permitHistory(rows, vehicle).length, 3)
  for (const kind of [type.INNER, type.OUTER]) {
    assert.deepEqual(Array.from(permitHistory(rows, vehicle, kind), r => r.permitType), [kind])
  }
  assert.equal(mock.requests.length, 0)
})

test('remote rollback clears a stale type and collapses hidden history', () => {
  let enabled = true, filter = true
  const { page, source, BjzPermitType } = pageHarness({ remoteConfigService: {
    isPermitHistoryEnabled: () => enabled, isPermitHistoryFilterEnabled: () => filter
  } })
  const start = source.indexOf('  private refreshHistoryConfig()')
  const body = source.slice(start, source.indexOf('  @Builder', start))
  const refresh = runInNewContext(stripTypeScriptTypes('class Page {' + body + '} Page.prototype.refreshHistoryConfig',
    { mode: 'transform' }), { remoteConfigService: {
    isPermitHistoryEnabled: () => enabled, isPermitHistoryFilterEnabled: () => filter
  } })
  page.historyType = BjzPermitType.INNER
  page.expandedHistory = 'vehicle'
  filter = false
  refresh.call(page)
  assert.equal(page.historyType, undefined)
  assert.equal(page.expandedHistory, 'vehicle')
  enabled = false
  refresh.call(page)
  assert.equal(page.expandedHistory, '')
})
