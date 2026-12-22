// Turns Patrol's raw web coverage (PATROL_WEB_COVERAGE_DIR, one JSON per test)
// into the app's Dart functions that ran in each test:
//
//   node app.mjs [--partial] <app folder> <raw folder> <out file> [Playwright results.json]
//
// run from the wonderWhy checkout root; <app folder> is the app under test
// (flutter/apps/<app>). The out file:
//   { "<test title, or id>": { "flutter/apps/<app>/lib/x.dart": [12, 40] } }
// with the line of each function that ran; only files of the repo (not the Dart
// SDK, Flutter or pub packages). A test whose coverage is missing or unreadable
// has null there, never an empty list of files. <out file>.missing lists why
// anything is left out: [] when the result is whole. A reason's first line is
// also printed ("not whole: ..."); it holds counts and test names only, as the
// logs are public. File and library names go on the lines after it.
//
// Only coverage written with patrol.cjs in use (its .hooked file) is read:
// without it Patrol can leave scripts out and nothing shows it. Other raw files
// are deleted unread, so they do not fill the disk.
//
// Each raw file is deleted once read, as one is about 130 MB. --partial is the
// read while the tests still run: it leaves files it cannot read yet, and the
// last run (without it) merges with what it wrote.
//
// Exit 0: complete. 2: written, with something missing (named on stderr).
// 1: nothing to write (named on stderr).
import fs from 'node:fs'
import { SourceMap } from 'node:module'
import path from 'node:path'
import { fileURLToPath } from 'node:url'

const args = process.argv.slice(2)
const partial = args[0] === '--partial'
if (partial) args.shift()
const [appDir, rawDir, outFile, resultsFile] = args
const root = fs.realpathSync(process.cwd())

const readJson = file => JSON.parse(fs.readFileSync(file, 'utf8'))

// The repo's own apps, shared packages and patched third-party ones: folder, and
// package name to folder.
const folders = ['flutter/apps', 'flutter/packages', 'flutter/third_party'].flatMap(parent => {
  const dir = path.join(root, parent)
  return fs.existsSync(dir) ? fs.readdirSync(dir).map(name => `${parent}/${name}`) : []
})
const packages = new Map(folders.flatMap(folder => {
  const pubspec = path.join(root, folder, 'pubspec.yaml')
  const name = fs.existsSync(pubspec) && /^name:\s*(\S+)/m.exec(fs.readFileSync(pubspec, 'utf8'))?.[1]
  return name ? [[name, folder]] : []
}))

// The repo path of a source named in a source map, else undefined.
function repoFile (source, scriptUrl) {
  const url = new URL(source, scriptUrl)
  if (url.protocol === 'file:') {
    const file = fileURLToPath(url)
    return file.startsWith(`${root}/`) && /^flutter\/(apps|packages|third_party)\//.test(file.slice(root.length + 1))
      ? file.slice(root.length + 1)
      : undefined
  }
  const pathname = decodeURIComponent(url.pathname)
  const [, name, rest] = /(?:^|\/)packages\/([^/]+)\/(.+)$/.exec(pathname) ?? []
  if (name) return packages.has(name) ? `${packages.get(name)}/lib/${rest}` : undefined
  // A test or helper file outside lib/ is named by its path inside the app
  // under test. test_bundle.dart is the one Patrol writes there for the run.
  const file = path.posix.join(appDir, pathname)
  return pathname !== '/test_bundle.dart' && fs.existsSync(path.join(root, file)) ? file : undefined
}

// { repo file: [line of each function that ran] } of one raw coverage file.
function ranInTest ({ entries }) {
  const files = new Map()
  for (const { url, source, sourceMap, functions } of entries) {
    let map
    try {
      map = new SourceMap(JSON.parse(sourceMap))
    } catch (error) {
      // Plain JS such as flutter_bootstrap.js has no map, and the dev server
      // answers the request for one with its index.html.
      if (!/\.dart(\.lib)?\.js$/.test(url)) continue
      throw new Error(`no source map of ${url}: ${error.message}`)
    }
    const lineStarts = [0]
    for (let at = source.indexOf('\n'); at !== -1; at = source.indexOf('\n', at + 1)) lineStarts.push(at + 1)
    const lineOf = offset => {
      let low = 0
      let high = lineStarts.length - 1
      while (low < high) {
        const middle = Math.ceil((low + high) / 2)
        if (lineStarts[middle] <= offset) low = middle
        else high = middle - 1
      }
      return low
    }
    const known = new Map() // source in the map -> repo file or undefined
    for (const { functionName, ranges: [range] } of functions) {
      if (!range.count) continue
      // The script itself runs for every file that is loaded, used or not.
      if (!functionName && range.startOffset === 0 && range.endOffset >= source.length - 1) continue
      const line = lineOf(range.startOffset)
      const { originalSource, originalLine } = map.findEntry(line, range.startOffset - lineStarts[line])
      if (originalSource === undefined) continue
      if (!known.has(originalSource)) known.set(originalSource, repoFile(originalSource, url))
      const file = known.get(originalSource)
      if (!file) continue
      files.set(file, (files.get(file) ?? new Set()).add(originalLine + 1))
    }
  }
  return Object.fromEntries([...files.keys()].sort().map(file => [file, [...files.get(file)].sort((a, b) => a - b)]))
}

// id -> title of every test Playwright ran (skipped ones have no coverage).
function testsRun (file) {
  const tests = new Map()
  const walk = suite => {
    for (const spec of suite.specs ?? []) {
      const ran = spec.tests.some(t => t.results.some(r => r.status !== 'skipped'))
      if (ran) tests.set(spec.id, spec.title)
    }
    for (const child of suite.suites ?? []) walk(child)
  }
  for (const suite of readJson(file).suites) walk(suite)
  return tests
}

// Kept in a file: a partial read deletes the raw file a reason is about.
const missingFile = `${outFile}.missing`
const missing = fs.existsSync(missingFile) ? readJson(missingFile) : []
const lacks = (what, detail) => {
  const reason = detail ? `${what}\n${detail}` : what
  if (!missing.includes(reason)) missing.push(reason)
}
const found = fs.existsSync(outFile) ? readJson(outFile) : {}

const replace = (file, data) => {
  fs.writeFileSync(`${file}.tmp`, JSON.stringify(data))
  fs.renameSync(`${file}.tmp`, file)
}
const write = tests => {
  replace(missingFile, missing)
  replace(outFile, tests)
}

const rawFiles = fs.existsSync(rawDir) ? fs.readdirSync(rawDir).filter(f => f.endsWith('.json') && !f.startsWith('.')) : []
// Asked after the listing: patrol.cjs writes it before Patrol writes a file.
const hooked = fs.existsSync(path.join(rawDir, '.hooked'))

for (const name of rawFiles) {
  const file = path.join(rawDir, name)
  const id = name.slice(0, -'.json'.length)
  const unreadable = error => lacks(`test ${id}: unreadable coverage`, error.message.slice(0, 300))
  let files = null
  if (!hooked) {
    lacks("Patrol's coverage was written without patrol.cjs in use, so it may lack scripts")
  } else {
    let raw
    try {
      raw = readJson(file)
    } catch (error) {
      if (partial) continue // most likely still being written
      unreadable(error)
    }
    try {
      if (raw) {
        files = ranInTest(raw)
        if (Object.keys(files).length === 0) {
          lacks(`test ${id}: no function of the repo found in its coverage`)
          files = null
        }
      }
    } catch (error) {
      unreadable(error)
    }
  }
  found[id] = files
  write(found) // before the delete, so a stop in between loses nothing
  fs.rmSync(file)
}

if (!partial) {
  let run = new Map()
  if (resultsFile) {
    try {
      run = testsRun(resultsFile)
    } catch (error) {
      lacks('the list of tests that ran is unreadable: a test without coverage is not seen', error.message.slice(0, 300))
    }
  }
  for (const [id, title] of run) {
    if (!(id in found)) {
      lacks(`test "${title}": Patrol wrote no coverage`)
      found[id] = null
    }
  }
  const byTitle = {}
  for (const [id, files] of Object.entries(found)) {
    const title = run.get(id) ?? id
    byTitle[title in byTitle ? `${title} (${id})` : title] = files
    if (files === null && !missing.some(m => m.includes(id) || m.includes(`"${title}"`))) {
      lacks(`test "${title}": no coverage`)
    }
  }
  if (Object.values(byTitle).every(files => files === null)) {
    lacks('no coverage from any test')
    fs.rmSync(outFile, { force: true })
    process.exitCode = 1
  } else {
    write(byTitle)
    if (missing.length > 0) process.exitCode = 2
  }
  if (missing.length > 0) console.error(`not whole: ${missing.map(reason => reason.split('\n')[0]).join('; ')}`)
}
