// Records which backend functions ran, for a web journey run with recording on.
// compose.usage.yml preloads this in every Node process of the backend
// container; it does something only in the main thread of the vite dev server.
//
// It keeps V8 precise coverage on. When run_units.sh creates <name>.take in the
// results folder, it writes <name>.json:
//   { "src/a/b.ts": ["functionName", ...] }
// with the functions that ran since the take before. A <name>.boot take gets
// everything since the process started: what an earlier leg loaded or cached
// does not run again, but the next leg still depends on it.
// A file with an empty list: only its top level ran.
//
// recorder.id in the results folder changes when the backend starts again.
//
// A fault here is logged and never stops the backend.
'use strict'

const fs = require('node:fs')
const path = require('node:path')
const { fileURLToPath } = require('node:url')
const { isMainThread } = require('node:worker_threads')

const log = (what, error) => console.error(`[usage] ${what}: ${error?.message ?? error}`)

function isViteDevServer () {
  const script = process.argv[1] ?? ''
  return isMainThread &&
    /[\\/](\.bin[\\/]vite|vite[\\/]bin[\\/]vite\.js)$/.test(script) &&
    !['build', 'preview', 'optimize'].includes(process.argv[2])
}

function start () {
  const inspector = require('node:inspector')
  const src = path.join(process.env.E2E_USAGE_SRC ?? '/app/backend', '/')
  const out = process.env.E2E_USAGE_OUT ?? '/usage'
  const sinceStart = new Map() // file -> Set of function names

  const session = new inspector.Session()
  session.connect()
  const failed = what => error => { if (error) log(what, error) }
  session.post('Profiler.enable', failed('Profiler.enable'))
  session.post('Profiler.startPreciseCoverage', { callCount: true, detailed: false }, failed('startPreciseCoverage'))

  // The backend's own source file of a script, else undefined.
  const sourceFile = url => {
    const file = (url.startsWith('file://') ? fileURLToPath(url) : url).split('?')[0]
    if (!file.startsWith(src)) return
    const relative = file.slice(src.length)
    return relative.split('/').includes('node_modules') ? undefined : relative
  }

  const add = (files, file, names) => {
    const set = files.get(file) ?? new Set()
    for (const name of names) set.add(name)
    files.set(file, set)
  }

  const ran = scripts => {
    const files = new Map()
    for (const script of scripts) {
      const file = sourceFile(script.url)
      if (!file) continue
      const functions = script.functions.filter(f => f.ranges[0].count > 0)
      if (functions.length === 0) continue
      add(files, file, functions
        // The script itself and the async function vite wraps a module in
        // start at offsets 0 and 1.
        .filter(f => f.functionName || f.ranges[0].startOffset > 1)
        .map(f => f.functionName || `@${f.ranges[0].startOffset}`))
    }
    return files
  }

  const write = (name, files) => {
    const result = {}
    for (const file of [...files.keys()].sort()) result[file] = [...files.get(file)].sort()
    const target = path.join(out, `${name}.json`)
    fs.writeFileSync(`${target}.tmp`, JSON.stringify(result))
    fs.renameSync(`${target}.tmp`, target)
  }

  const take = name => {
    session.post('Profiler.takePreciseCoverage', (error, coverage) => {
      try {
        if (error) throw error
        const files = ran(coverage.result)
        for (const [file, names] of files) add(sinceStart, file, names)
        write(name, name.endsWith('.boot') ? sinceStart : files)
      } catch (fault) {
        log(`no snapshot ${name}`, fault)
      }
    })
  }

  let lastFault = ''
  const poll = () => {
    try {
      for (const entry of fs.readdirSync(out)) {
        if (!entry.endsWith('.take')) continue
        // Removed first: a request that fails is not tried for ever.
        fs.rmSync(path.join(out, entry))
        take(entry.slice(0, -'.take'.length))
      }
    } catch (fault) {
      if (fault.message !== lastFault) log(`cannot read ${out}`, fault)
      lastFault = fault.message
    }
  }

  try {
    fs.writeFileSync(path.join(out, 'recorder.id'), `${process.pid}-${Date.now()}`)
  } catch (fault) {
    log(`cannot write to ${out}`, fault)
  }
  setInterval(poll, 200).unref()
}

try {
  if (isViteDevServer()) start()
} catch (fault) {
  log('not recording', fault)
}
