// node --test .github/e2e/usage/*.test.mjs
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { after, test } from 'node:test'
import { fileURLToPath } from 'node:url'

const HOOK = fileURLToPath(new URL('./patrol.cjs', import.meta.url))
const made = []
after(() => {
  for (const dir of made) fs.rmSync(dir, { recursive: true, force: true })
})

// Stands in for Playwright's client: coverage.js and fetch.js, and a run that
// takes the coverage and then asks for every map, as Patrol does.
const CLIENT = 'playwright-core/lib/client'
const FAKE = {
  // Playwright's server has a fetch.js too, and its getter throws while loading.
  'playwright-core/lib/server/fetch.js': 'Object.defineProperty(exports, "APIRequestContext", { get () { throw new ReferenceError("before initialization") } })\n',
  [`${CLIENT}/coverage.js`]: 'exports.Coverage = class { async stopJSCoverage () { return JSON.parse(process.env.ENTRIES) } }\n',
  [`${CLIENT}/fetch.js`]: `let active = 0
exports.most = 0
exports.tried = {}
exports.APIRequestContext = class {
  async get (url) {
    exports.tried[url] = (exports.tried[url] || 0) + 1
    exports.most = Math.max(exports.most, ++active)
    await new Promise(resolve => setTimeout(resolve, 5))
    active--
    if (url.includes('down')) throw new Error('ECONNRESET')
    if (url.includes('flaky') && exports.tried[url] < 3) return { ok: () => false }
    return { ok: () => true, text: async () => 'map of ' + url }
  }
}
`,
  'run.js': `require('./playwright-core/lib/server/fetch')
const { Coverage } = require('./playwright-core/lib/client/coverage')
const fetch = require('./playwright-core/lib/client/fetch')
;(async () => {
  const entries = await new Coverage().stopJSCoverage()
  const request = new fetch.APIRequestContext()
  const maps = await Promise.all(JSON.parse(process.env.MAPS).map(async url => (await request.get(url)).text()))
  process.stdout.write('\\n' + JSON.stringify({ entries, maps, most: fetch.most, tried: fetch.tried }))
})()
`,
}

function run (entries, maps = ['a.js.map']) {
  const dir = fs.mkdtempSync(path.join(os.tmpdir(), 'usage-patrol-'))
  made.push(dir)
  for (const [file, text] of Object.entries(FAKE)) {
    fs.mkdirSync(path.dirname(path.join(dir, file)), { recursive: true })
    fs.writeFileSync(path.join(dir, file), text)
  }
  const done = spawnSync(process.execPath, ['--require', HOOK, path.join(dir, 'run.js')], {
    encoding: 'utf8',
    env: { ...process.env, ENTRIES: JSON.stringify(entries), MAPS: JSON.stringify(maps), PATROL_WEB_COVERAGE_DIR: path.join(dir, 'raw'), E2E_USAGE_RETRY_MS: '1' },
  })
  assert.equal(done.status, 0, done.stderr)
  const lines = done.stdout.split('\n')
  return { ...JSON.parse(lines.at(-1)), log: lines.slice(0, -1).join('\n'), hooked: fs.existsSync(path.join(dir, 'raw/.hooked')) }
}

const script = (name, { defines = [], imports = [], count = 1 } = {}) => {
  const source = defines.map(d => `dartDevEmbedder.defineLibrary("${d}", function () {})\n`).join('') +
    imports.map(i => `dartDevEmbedder.importLibrary("${i}", function () {})\n`).join('')
  return {
    url: `http://localhost/${name}.dart.lib.js`,
    source,
    functions: [
      { functionName: '', ranges: [{ startOffset: 0, endOffset: source.length, count: 1 }] },
      { functionName: 'f', ranges: [{ startOffset: 3, endOffset: 9, count }] },
    ],
  }
}
const ENTRY = script('web_entrypoint', { defines: ['org-dartlang-app:///web_entrypoint.dart'], imports: ['package:a/x.dart', 'dart:core', 'dartx'] })
const X = script('packages/a/x', { defines: ['package:a/x.dart'] })
const IDLE = script('packages/a/idle', { defines: ['package:a/idle.dart'], count: 0 })

test('only the scripts that ran are handed on', () => {
  const r = run([ENTRY, X, IDLE, { url: '', source: 'x', functions: [] }])
  assert.deepEqual(r.entries.map(e => e.url), [ENTRY.url, X.url])
  assert.match(r.log, /coverage: 4 scripts, 2 ran$/m)
  assert.ok(r.hooked, 'app.mjs is told the hook was in use')
})

test('a list that is not whole gets an entry that cannot be read', () => {
  for (const [entries, reason] of [
    [[ENTRY, IDLE], /1 libraries missing, such as package:a\/x\.dart/],
    [[X], /no web_entrypoint/],
    [[ENTRY, X, { url: 'http://localhost/y.dart.lib.js', source: '', functions: [] }], /no source of .*y\.dart\.lib\.js/],
  ]) {
    const r = run(entries)
    assert.match(r.log, /ran, not whole$/m)
    assert.doesNotMatch(r.log, /package:|\.dart/, 'the log names no library')
    const last = r.entries.at(-1)
    assert.match(last.url, reason)
    assert.match(last.url, /\.dart\.lib\.js$/)
    assert.equal(last.source, '//# sourceMappingURL=data:,x')
  }
})

test('map requests are few at a time and tried again; one that never answers is not left out', () => {
  const maps = [...Array(60).keys()].map(i => `${i}.js.map`).concat('flaky.js.map', 'down.js.map')
  const r = run([ENTRY, X], maps)
  assert.equal(r.most, 16)
  assert.equal(r.maps.at(-2), 'map of flaky.js.map')
  assert.equal(r.maps.at(-1), 'unavailable')
  assert.deepEqual([r.tried['flaky.js.map'], r.tried['down.js.map']], [3, 4])
  assert.match(r.log, /no source map after 4 tries for 1 script/)
  assert.doesNotMatch(r.log, /down\.js/, 'the log names no script')
})
