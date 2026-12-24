import { test } from 'node:test'
import assert from 'node:assert/strict'
import { readFileSync } from 'node:fs'
import { stripTypeScriptTypes } from 'node:module'
import { runInNewContext } from 'node:vm'

const source = readFileSync(new URL('../main/ets/pages/MapRouteState.ets', import.meta.url), 'utf8')
  .replace(/^import[\s\S]*?from ['"][^'"]+['"];?\s*/gm, '')
  .replace(/^export /gm, '')
const routePanelTransitions = runInNewContext(
  stripTypeScriptTypes(source, { mode: 'transform' })
    + '\n({ collapseRoutePanelForMarker, restoreRoutePanelAfterMarker })'
)

test('collapsing for a marker preserves the route and restoring it reopens the panel', () => {
  const routeItems = [{ polyline: [{ latitude: 39.9, longitude: 116.3 }] }]
  const routeTarget = { id: 'destination' }
  const state = {
    routePanelVisible: true,
    routePanelCollapsed: false,
    routeItems,
    routeTarget
  }

  routePanelTransitions.collapseRoutePanelForMarker(state)
  assert.equal(state.routePanelVisible, false)
  assert.equal(state.routePanelCollapsed, true)
  assert.strictEqual(state.routeItems, routeItems)
  assert.strictEqual(state.routeTarget, routeTarget)

  routePanelTransitions.restoreRoutePanelAfterMarker(state)
  assert.equal(state.routePanelVisible, true)
  assert.equal(state.routePanelCollapsed, false)
  assert.strictEqual(state.routeItems, routeItems)
  assert.strictEqual(state.routeTarget, routeTarget)
})
