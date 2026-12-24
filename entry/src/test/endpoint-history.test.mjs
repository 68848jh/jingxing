import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { runInNewContext } from 'node:vm'

function harness() {
  const context = {
    makeLogger: () => ({ i() {} }),
    searchHistoryService: {
      suggest: query => ['北京西站', '陶然亭公园'].filter(text => text.includes(query)).map(text => ({ text, key: text })),
      record: async () => true,
      clear: async () => true
    },
    placeSearchService: { searchPlace: async () => ({ serviceOk: true, place: { name: '旧查询' } }) }
  }
  for (const file of ['MapSearchState', 'MapSearchActions', 'MapEndpointActions']) {
    const source = readFileSync(new URL('../main/ets/pages/' + file + '.ets', import.meta.url), 'utf8')
    const js = stripTypeScriptTypes(source, { mode: 'transform' }).replace(/^import [^;]+;/gm, '').replace(/^export /gm, '')
    const names = [...source.matchAll(/^export (?:async )?function ([a-zA-Z0-9_]+)/gm)].map(m => m[1])
    Object.assign(context, runInNewContext(js + ';({' + names.join(',') + '})', { ...context }))
  }
  const host = {
    endpointSeq: 0, searchText: '北京', searchExpanded: false, searchHistoryVisible: false, routePanelVisible: true,
    editingEnd: '', editingText: '',
    routeOriginOverride: null, routeDestinationName: '陶然亭公园', routeTarget: {}, currentCenter: {},
    getUIContext: () => ({ getHostContext: () => ({}) }),
    refreshSearchHistory() { context.refreshHistory(this) }
  }
  return { host, api: context }
}

test('clearing a collapsed map search on tab switch keeps history closed', () => {
  const { host, api } = harness()
  host.refreshSearchHistory()
  host.searchText = ''
  api.changeSearchText(host, host.searchText)
  assert.equal(host.searchHistoryVisible, false)
})

test('expanded map search filters history, hides empty matches and restores history on empty input', () => {
  const { host, api } = harness()
  host.searchExpanded = true
  api.changeSearchText(host, '北京')
  assert.equal(host.searchHistoryVisible, true)
  assert.deepEqual(host.searchHistoryItems.map(item => item.text), ['北京西站'])
  api.changeSearchText(host, '无匹配')
  assert.equal(host.searchHistoryVisible, false)
  api.changeSearchText(host, '')
  assert.equal(host.searchHistoryVisible, true)
  assert.equal(host.searchHistoryItems.length, 2)
})

test('a map text notification cannot replace the active endpoint suggestions', () => {
  const { host, api } = harness()
  api.beginEndpointEdit(host, 'destination')
  host.searchExpanded = true
  api.changeSearchText(host, '')
  assert.equal(host.searchHistoryVisible, false)
  assert.deepEqual(host.searchHistoryItems.map(item => item.text), ['陶然亭公园'])
})

test('endpoint history filters by active field and keeps the map query intact', async () => {
  const { host, api } = harness()
  api.beginEndpointEdit(host, 'origin')
  assert.equal(host.searchHistoryItems.length, 2)
  api.changeEndpointText(host, '陶然')
  assert.equal(host.searchHistoryItems[0].text, '陶然亭公园')
  assert.equal(host.searchHistoryVisible, false)
  api.cancelEndpointEdit(host)
  host.refreshSearchHistory()
  assert.equal(host.searchHistoryItems[0].text, '北京西站')
  api.beginEndpointEdit(host, 'destination')
  assert.equal(host.editingText, '陶然亭公园')
  api.clearSearchHistory(host)
  await new Promise(resolve => setImmediate(resolve))
  assert.equal(host.searchHistoryItems.length, 0)
  assert.equal(host.editingEnd, 'destination')
})

for (const action of ['cancel', 'type', 'switch']) {
  test('late history selection ignored after ' + action, async () => {
    const { host, api } = harness()
    api.beginEndpointEdit(host, 'origin')
    const pending = api.confirmEndpoint(host, 'origin', '北京西站')
    if (action === 'cancel') api.cancelEndpointEdit(host)
    if (action === 'type') api.changeEndpointText(host, '陶然')
    if (action === 'switch') api.beginEndpointEdit(host, 'destination')
    await pending
    assert.equal(host.routeOriginOverride, null)
    assert.equal(host.routeDestinationName, '陶然亭公园')
  })
}

test('echo of a selected place does not cancel its pending lookup', async () => {
  const { host, api } = harness()
  host.routeAwaitingConfirm = true
  api.beginEndpointEdit(host, 'origin')
  api.changeEndpointText(host, '北京西站')
  const pending = api.confirmEndpoint(host, 'origin', '北京西站')
  api.changeEndpointText(host, '北京西站')
  await pending
  assert.equal(host.editingEnd, '')
  assert.equal(host.routeOriginLabel, '旧查询')
})
