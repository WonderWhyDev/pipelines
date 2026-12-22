// Preloaded into a recorded leg's Playwright run (NODE_OPTIONS, run_units.sh):
// makes the web coverage Patrol writes complete, or marks it as not.
//
// Patrol fetches the source map of every script the page loaded (6000 in a
// debug build) all at once, and silently leaves out each script whose fetch
// fails. So here: Patrol gets only the scripts that ran, map requests are few
// at a time and retried, and a test whose scripts are not all there gets an
// entry app.mjs cannot read, which makes its coverage null.
//
// The logs of this public repo name no file or library: those reasons reach
// app.mjs in that entry, and from there the encrypted result.
//
// The .hooked file in the coverage folder tells app.mjs that both patches were
// in use: after a Playwright upgrade that moves them, nothing is recorded.
'use strict'
const fs = require('node:fs')
const Module = require('node:module')
const path = require('node:path')

const AT_ONCE = 16
const TRIES = 4
const RETRY_MS = Number(process.env.E2E_USAGE_RETRY_MS || 500)

// What shows the list of scripts is not whole, else undefined. A debug build
// has a script per library (or a few), loaded at start with all it imports.
function lack (scripts) {
  const bare = scripts.find(s => !s.source)
  if (bare) return `no source of ${bare.url}`
  if (!scripts.some(s => s.url.endsWith('.dart.lib.js'))) {
    return scripts.some(s => s.url.endsWith('.dart.js')) ? undefined : 'no Dart script'
  }
  if (!scripts.some(s => s.url.endsWith('/web_entrypoint.dart.lib.js'))) return 'no web_entrypoint.dart.lib.js'
  const defined = new Set()
  const imported = new Set()
  for (const { source } of scripts) {
    for (const [, name] of source.matchAll(/defineLibrary\("([^"]+)"/g)) defined.add(name)
    for (const [, name] of source.matchAll(/importLibrary\("((?:package|org-dartlang-app|file):[^"]+)"/g)) imported.add(name)
  }
  const lost = [...imported].filter(name => !defined.has(name))
  return lost.length > 0 ? `${lost.length} libraries missing, such as ${lost[0]}` : undefined
}

// Some function of the script ran; the script itself runs when it is loaded.
const ran = ({ source, functions }) => functions.some(({ functionName, ranges: [range] }) =>
  range.count && (functionName || range.startOffset !== 0 || range.endOffset < source.length - 1))

let coverageWrapped = false

function wrapCoverage (prototype) {
  const stop = prototype.stopJSCoverage
  prototype.stopJSCoverage = async function (...args) {
    const entries = await stop.apply(this, args)
    let keep = []
    let reason
    try {
      const scripts = entries.filter(s => s.url)
      reason = lack(scripts)
      keep = scripts.filter(s => s.source && ran(s))
    } catch (error) {
      reason = error.message
    }
    console.log(`[usage] coverage: ${entries.length} scripts, ${keep.length} ran${reason ? ', not whole' : ''}`)
    if (!reason) return keep
    // Its "source map" is the text x: app.mjs reports the url and nulls the test.
    return [...keep, { url: `not whole (${reason}).dart.lib.js`, scriptId: '', source: '//# sourceMappingURL=data:,x', functions: [] }]
  }
  coverageWrapped = true
}

let free = AT_ONCE
let unfetched = 0
const waiting = []

function hooked () {
  const dir = process.env.PATROL_WEB_COVERAGE_DIR
  if (!dir || !coverageWrapped) return
  try {
    fs.mkdirSync(dir, { recursive: true })
    fs.writeFileSync(path.join(dir, '.hooked'), '')
  } catch (error) {
    console.log(`[usage] cannot write to ${dir}: ${error.message}`)
  }
}

function wrapGet (prototype) {
  const get = prototype.get
  prototype.get = async function (url, options) {
    if (!/\.map($|\?)/.test(url)) return get.call(this, url, options)
    hooked()
    if (free > 0) free--
    else await new Promise(resolve => waiting.push(resolve))
    try {
      for (let attempt = 1; attempt <= TRIES; attempt++) {
        try {
          const response = await get.call(this, url, options)
          if (response.ok()) return response
        } catch {
          // Tried again below.
        }
        if (attempt < TRIES) await new Promise(resolve => setTimeout(resolve, attempt * RETRY_MS))
      }
      console.log(`[usage] no source map after ${TRIES} tries for ${++unfetched} script(s)`)
      // Not a failure, or Patrol would leave the script out without a trace.
      return { ok: () => true, text: async () => 'unavailable' }
    } finally {
      const next = waiting.shift()
      if (next) next()
      else free++
    }
  }
}

// Playwright's client classes, patched as they are loaded. Its server has files
// of the same names, which are left alone. A fault here must not stop the run:
// without the patches there is no .hooked file, and app.mjs says so.
const CLIENT = [
  [/playwright-core[\\/]lib[\\/]client[\\/]coverage\.js$/, 'Coverage', 'stopJSCoverage', wrapCoverage],
  [/playwright-core[\\/]lib[\\/]client[\\/]fetch\.js$/, 'APIRequestContext', 'get', wrapGet],
]
const patched = new WeakSet()
const load = Module._load
Module._load = function (request, ...rest) {
  const exports = load.call(this, request, ...rest)
  if (!/(^|\/)(coverage|fetch)(\.js)?$/.test(request)) return exports
  try {
    const file = Module._resolveFilename(request, ...rest)
    for (const [where, name, method, wrap] of CLIENT) {
      if (!where.test(file)) continue
      const prototype = exports[name]?.prototype
      if (prototype?.[method] && !patched.has(prototype)) {
        wrap(prototype)
        patched.add(prototype)
      }
    }
  } catch {
    // Still loading (a circular require): patched at its next require.
  }
  return exports
}
