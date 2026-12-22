// node --test .github/e2e/usage/*.test.mjs
import assert from 'node:assert/strict'
import { spawnSync } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { after, test } from 'node:test'
import { fileURLToPath } from 'node:url'

const APP = fileURLToPath(new URL('./app.mjs', import.meta.url))
const made = []
after(() => {
  for (const dir of made) fs.rmSync(dir, { recursive: true, force: true })
})

const DIGITS = 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/'
const vlq = number => {
  let rest = number < 0 ? (-number << 1) | 1 : number << 1
  let out = ''
  do {
    let digit = rest & 31
    rest >>>= 5
    if (rest > 0) digit |= 32
    out += DIGITS[digit]
  } while (rest > 0)
  return out
}

// A compiled script of one function per line, mapped to [source, Dart line].
function coverage (functions) {
  const sources = [...new Set(functions.map(f => f.source))]
  let source = ''
  let previousSource = 0
  let previousLine = 0
  const mappings = []
  const ranges = []
  for (const [index, f] of functions.entries()) {
    const text = `function f${index}() {}`
    ranges.push({
      functionName: `f${index}`,
      ranges: [{ startOffset: source.length, endOffset: source.length + text.length, count: f.count ?? 1 }],
    })
    source += `${text}\n`
    const at = sources.indexOf(f.source)
    mappings.push(vlq(0) + vlq(at - previousSource) + vlq(f.line - 1 - previousLine) + vlq(0))
    previousSource = at
    previousLine = f.line - 1
  }
  // The script itself: it runs for every loaded file.
  ranges.unshift({ functionName: '', ranges: [{ startOffset: 0, endOffset: source.length, count: 1 }] })
  return {
    entries: [{
      url: 'http://localhost:80/packages/app_a/screens/home.dart.lib.js',
      scriptId: '1',
      source,
      sourceMap: JSON.stringify({ version: 3, sources, names: [], mappings: mappings.join(';') }),
      functions: ranges,
    }],
  }
}

function repo () {
  const root = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), 'usage-app-'))
  made.push(root)
  const write = (file, text) => {
    fs.mkdirSync(path.dirname(path.join(root, file)), { recursive: true })
    fs.writeFileSync(path.join(root, file), text)
  }
  write('flutter/apps/one/pubspec.yaml', 'name: app_a\n')
  write('flutter/apps/one/patrol_test/journey_test.dart', '')
  write('flutter/apps/one/test_bundle.dart', '')
  // Another app with a file of the same path, listed before the app under test.
  write('flutter/apps/another/pubspec.yaml', 'name: app_b\n')
  write('flutter/apps/another/patrol_test/journey_test.dart', '')
  write('flutter/packages/shared/pubspec.yaml', 'name: shared_ui\n')
  write('flutter/third_party/patched/pubspec.yaml', 'name: patched_lib\n')
  write('raw/.hooked', '')
  const run = (...flags) => spawnSync(process.execPath,
    [APP, ...flags, 'flutter/apps/one', 'raw', 'used.json', ...(flags.includes('--partial') ? [] : ['results.json'])],
    { cwd: root, encoding: 'utf8' })
  return {
    root,
    write,
    run,
    raw: (id, data) => write(`raw/${id}.json`, typeof data === 'string' ? data : JSON.stringify(data)),
    results: tests => write('results.json', JSON.stringify({
      suites: [{ suites: [{ specs: tests.map(([id, title, status = 'passed']) => ({ id, title, tests: [{ results: [{ status }] }] })) }] }],
    })),
    used: () => JSON.parse(fs.readFileSync(path.join(root, 'used.json'), 'utf8')),
    missing: () => JSON.parse(fs.readFileSync(path.join(root, 'used.json.missing'), 'utf8')),
    left: () => fs.readdirSync(path.join(root, 'raw')).filter(f => f !== '.hooked'),
  }
}

const HOME = { source: 'home.dart', line: 12 }
const NOT_REPO = [
  { source: '../../flutter/widgets.dart', line: 5 },
  { source: '../../dio/dio.dart', line: 6 },
  { source: 'org-dartlang-sdk:///dart-sdk/lib/core/list.dart', line: 7 },
]

test('keeps the functions that ran, only in the repo, by test title', () => {
  const r = repo()
  r.raw('t1', coverage([
    { source: 'home.dart', line: 40 },
    HOME,
    { source: 'home.dart', line: 90, count: 0 },
    { source: '../../shared_ui/button.dart', line: 3 },
    { source: '../../patched_lib/web.dart', line: 4 },
    { source: '../../../patrol_test/journey_test.dart', line: 1 },
    { source: '../../../test_bundle.dart', line: 2 },
    ...NOT_REPO,
  ]))
  r.results([['t1', 'opens home'], ['t2', 'skipped one', 'skipped']])
  const done = r.run()
  assert.equal(done.status, 0, done.stderr)
  assert.deepEqual(r.used(), {
    'opens home': {
      'flutter/apps/one/lib/screens/home.dart': [12, 40],
      'flutter/apps/one/patrol_test/journey_test.dart': [1],
      'flutter/packages/shared/lib/button.dart': [3],
      'flutter/third_party/patched/lib/web.dart': [4],
    },
  })
  assert.deepEqual(r.missing(), [], 'the result is whole')
  assert.deepEqual(r.left(), [], 'the raw file is deleted')
})

test('a test with unreadable, missing or empty coverage is null and reported', () => {
  const r = repo()
  r.raw('t1', coverage([HOME]))
  r.raw('t2', '{"entries": [')
  r.raw('t3', coverage(NOT_REPO))
  r.results([['t1', 'good'], ['t2', 'broken'], ['t3', 'nothing'], ['t4', 'absent']])
  const done = r.run()
  assert.equal(done.status, 2, done.stderr)
  assert.match(done.stderr, /t2: unreadable coverage/)
  assert.match(done.stderr, /t3: no function of the repo/)
  assert.match(done.stderr, /"absent": Patrol wrote no coverage/)
  assert.deepEqual(Object.keys(r.used()).sort(), ['absent', 'broken', 'good', 'nothing'])
  assert.deepEqual([r.used().broken, r.used().nothing, r.used().absent], [null, null, null])
})

test('a script that is not Dart may lack its map, a Dart one may not', () => {
  const r = repo()
  const html = url => ({ url, source: 'load()', sourceMap: '<!DOCTYPE html>', functions: [] })
  const withScript = url => {
    const data = coverage([HOME])
    data.entries.push(html(url))
    return data
  }
  r.raw('t1', withScript('http://localhost:80/flutter_bootstrap.js'))
  r.raw('t2', withScript('http://localhost:80/packages/app_a/lost.dart.lib.js'))
  r.results([['t1', 'bootstrap'], ['t2', 'lost map']])
  const done = r.run()
  assert.equal(done.status, 2, done.stderr)
  assert.match(done.stderr, /^not whole: test t2: unreadable coverage$/m)
  assert.doesNotMatch(done.stderr, /\.dart/, 'the log names no file')
  assert.match(r.missing().join(), /t2: unreadable coverage\nno source map of .*lost\.dart\.lib\.js/)
  assert.deepEqual(r.used(), { bootstrap: { 'flutter/apps/one/lib/screens/home.dart': [12] }, 'lost map': null })
})

test('a partial read leaves a half-written file, and the last run merges', () => {
  const r = repo()
  r.raw('t1', coverage([HOME]))
  r.raw('t2', '{"entries": [')
  const early = r.run('--partial')
  assert.equal(early.status, 0, early.stderr)
  assert.equal(early.stderr, '')
  assert.deepEqual(r.left(), ['t2.json'])
  assert.deepEqual(Object.keys(r.used()), ['t1'])

  r.raw('t2', coverage([{ source: 'home.dart', line: 7 }]))
  r.results([['t1', 'same title'], ['t2', 'same title']])
  assert.equal(r.run().status, 0)
  assert.deepEqual(Object.keys(r.used()).sort(), ['same title', 'same title (t2)'])
})

test('no coverage at all writes no file', () => {
  for (const raws of [[], [['t1', 'garbage']]]) {
    const r = repo()
    for (const [id, data] of raws) r.raw(id, data)
    r.results([['t1', 'one']])
    const done = r.run()
    assert.equal(done.status, 1)
    assert.match(done.stderr, /no coverage from any test/)
    assert.ok(!fs.existsSync(path.join(r.root, 'used.json')))
  }
})

test('coverage written without the hook is deleted unused, also while tests run', () => {
  const r = repo()
  fs.rmSync(path.join(r.root, 'raw/.hooked'))
  r.raw('t1', coverage([HOME]))
  r.raw('t2', '{"entries": [')
  assert.equal(r.run('--partial').status, 0)
  assert.deepEqual(r.left(), [], 'no raw file is kept')
  r.results([['t1', 'one'], ['t2', 'two']])
  const done = r.run()
  assert.equal(done.status, 1)
  assert.match(done.stderr, /without patrol\.cjs in use/)
  assert.ok(!fs.existsSync(path.join(r.root, 'used.json')))
})

test('a whole file that cannot be used is deleted by a partial read, and its reason kept', () => {
  const r = repo()
  const lost = coverage([HOME])
  lost.entries[0].sourceMap = 'x'
  r.raw('t1', lost)
  r.raw('t2', coverage([HOME]))
  assert.equal(r.run('--partial').status, 0)
  assert.deepEqual(r.left(), [])
  r.results([['t1', 'lost'], ['t2', 'good']])
  const done = r.run()
  assert.equal(done.status, 2, done.stderr)
  assert.equal(r.used().lost, null)
  assert.match(r.missing().join('; '), /t1: unreadable coverage\nno source map of/)
})

test('without the list of tests the ids are used and that is said', () => {
  const r = repo()
  r.raw('t1', coverage([HOME]))
  const done = r.run()
  assert.equal(done.status, 2)
  assert.match(done.stderr, /the list of tests that ran/)
  assert.match(r.missing().join('; '), /the list of tests that ran/)
  assert.deepEqual(Object.keys(r.used()), ['t1'])
})
