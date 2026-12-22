// node --test .github/e2e/usage/*.test.mjs
import assert from 'node:assert/strict'
import { spawn } from 'node:child_process'
import fs from 'node:fs'
import os from 'node:os'
import path from 'node:path'
import { after, test } from 'node:test'
import { setTimeout as sleep } from 'node:timers/promises'
import { fileURLToPath } from 'node:url'

const RECORDER = fileURLToPath(new URL('./backend.cjs', import.meta.url))
const made = []
const children = []
after(() => {
  for (const child of children) child.kill()
  for (const dir of made) fs.rmSync(dir, { recursive: true, force: true })
})

// A process that loads modules as vite's server does (an async function whose
// sourceURL is the file) and calls what the test tells it to.
const SERVER = `
const fs = require('node:fs')
const path = require('node:path')
const AsyncFunction = async () => {}
const loaded = {}
process.on('message', async ({ load, call }) => {
  if (load) {
    const file = path.join(process.env.ROOT, load)
    const exported = {}
    await new AsyncFunction.constructor('exports', fs.readFileSync(file, 'utf8') + '\\n//# sourceURL=' + file)(exported)
    loaded[load] = exported
  } else loaded[call[0]][call[1]]()
  process.send('done')
})
process.send('ready')
`

function project (entry = 'node_modules/.bin/vite') {
  const root = fs.mkdtempSync(path.join(fs.realpathSync(os.tmpdir()), 'usage-'))
  made.push(root)
  const write = (file, text) => {
    fs.mkdirSync(path.dirname(path.join(root, file)), { recursive: true })
    fs.writeFileSync(path.join(root, file), text)
  }
  write(entry, SERVER)
  write('backend/src/a/b.js', `
exports.used = function used () { return [1].map(x => x) }
exports.other = function other () { return 2 }
exports.unused = function unused () { return 3 }
`)
  write('backend/src/constants.js', 'exports.limit = 5\n')
  write('backend/src/node_modules/pkg.js', 'exports.hidden = function hidden () {}\n')
  write('outside.js', 'exports.hidden = function hidden () {}\n')
  fs.mkdirSync(path.join(root, 'usage'))
  return { root, entry, out: path.join(root, 'usage') }
}

async function start ({ root, entry, out }, args = []) {
  const child = spawn(process.execPath, ['--require', RECORDER, path.join(root, entry), ...args], {
    env: { ...process.env, ROOT: path.join(root, 'backend'), E2E_USAGE_SRC: path.join(root, 'backend'), E2E_USAGE_OUT: out },
    stdio: ['ignore', 'ignore', 'pipe', 'ipc'],
  })
  children.push(child)
  let stderr = ''
  child.stderr.on('data', chunk => { stderr += chunk })
  const answer = () => new Promise((resolve, reject) => {
    child.once('message', resolve)
    child.once('exit', code => reject(new Error(`exited ${code}: ${stderr}`)))
  })
  await answer()
  const send = async message => {
    child.send(message)
    await answer()
    child.removeAllListeners('exit')
  }
  return { child, send, stderr: () => stderr }
}

async function take (out, name, waitMs = 5000) {
  fs.writeFileSync(path.join(out, `${name}.take`), '')
  for (let waited = 0; waited < waitMs; waited += 50) {
    const file = path.join(out, `${name}.json`)
    if (fs.existsSync(file)) return JSON.parse(fs.readFileSync(file, 'utf8'))
    await sleep(50)
  }
  return undefined
}

test('a snapshot holds the functions that ran since the one before; .boot all since the start', async () => {
  const p = project()
  const server = await start(p)
  assert.ok(fs.existsSync(path.join(p.out, 'recorder.id')))
  for (const load of ['src/a/b.js', 'src/constants.js', 'src/node_modules/pkg.js', '../outside.js']) {
    await server.send({ load })
  }
  await server.send({ call: ['src/a/b.js', 'used'] })

  const boot = await take(p.out, 'leg.boot')
  assert.deepEqual(Object.keys(boot).sort(), ['src/a/b.js', 'src/constants.js'])
  // The two wrappers around a module are left out; a callback is named by its offset.
  const [callback, ...named] = [...boot['src/a/b.js']].sort()
  assert.match(callback, /^@\d\d+$/)
  assert.deepEqual(named, ['used'])
  assert.deepEqual(boot['src/constants.js'], [], 'loaded, no function ran')
  assert.ok(!fs.existsSync(path.join(p.out, 'leg.boot.take')))

  await server.send({ call: ['src/a/b.js', 'other'] })
  assert.deepEqual(await take(p.out, 'leg.leg'), { 'src/a/b.js': ['other'] })
  assert.deepEqual(await take(p.out, 'idle.leg'), {})

  const since = await take(p.out, 'next.boot')
  assert.ok(since['src/a/b.js'].includes('used') && since['src/a/b.js'].includes('other'))
  assert.ok(!since['src/a/b.js'].includes('unused'))
})

test('a process that is not the vite dev server is not recorded', async () => {
  for (const [entry, args] of [['script.js', []], ['node_modules/.bin/vite', ['build']]]) {
    const p = project(entry)
    const server = await start(p, args)
    assert.equal(await take(p.out, 'leg.boot', 600), undefined, `${entry} ${args}`)
    assert.deepEqual(fs.readdirSync(p.out), ['leg.boot.take'])
    assert.equal(server.stderr(), '')
  }
})

test('a broken result folder is logged and the process goes on', async () => {
  const atStart = project()
  fs.rmdirSync(atStart.out)
  fs.writeFileSync(atStart.out, 'a file, not a folder')
  const first = await start(atStart)
  await first.send({ load: 'src/a/b.js' })
  await first.send({ call: ['src/a/b.js', 'used'] })
  assert.match(first.stderr(), /\[usage\] cannot write to/)

  const later = project()
  const second = await start(later)
  fs.rmSync(later.out, { recursive: true })
  await sleep(600)
  await second.send({ load: 'src/a/b.js' })
  assert.match(second.stderr(), /\[usage\] cannot read/)
  assert.equal(second.stderr().match(/cannot read/g).length, 1, 'said once, not on every poll')
})
