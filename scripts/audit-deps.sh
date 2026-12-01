#!/usr/bin/env bash
# Reachability-aware dependency audit.
#
# pnpm audit reports every advisory in the install graph, including packages that
# exist only for local dev tooling. What ships is the production dependency
# closure, so that is what this gate fails on: an advisory is blocking only when
# a chain of real lockfile edges reaches it from a production dependency of a
# workspace importer.
#
# Dev-only advisories are counted and reported, never hidden. Fix them anyway —
# they are the ones developers execute. --strict fails on those too.
#
# Exit 0 = no blocking advisory. Exit 1 = at least one. Exit 2 = the lockfile
# could not be parsed (the audit did not happen, so it must not pass).
set -euo pipefail

SCRIPT_DIR="$(cd "$(dirname "$0")" && pwd)"
cd "$SCRIPT_DIR/.."

if ! command -v node >/dev/null; then
  echo "audit-deps: node is required" >&2
  exit 2
fi

AUDIT_JSON="$(mktemp)"
trap 'rm -f "$AUDIT_JSON"' EXIT
pnpm audit --json >"$AUDIT_JSON" 2>/dev/null || true

node - "$AUDIT_JSON" "$@" <<'NODE'
const fs = require('fs')

const audit = JSON.parse(fs.readFileSync(process.argv[2], 'utf8'))
const strict = process.argv.slice(3).includes('--strict')
const lockLines = fs.readFileSync('pnpm-lock.yaml', 'utf8').split('\n')

const importersStart = lockLines.findIndex(l => l === 'importers:')
const packagesStart = lockLines.findIndex(l => l === 'packages:')
const snapshotsStart = lockLines.findIndex(l => l === 'snapshots:')
if (importersStart < 0 || packagesStart < 0 || snapshotsStart < 0) {
  console.error('audit-deps: unexpected pnpm-lock.yaml layout')
  process.exit(2)
}

// nameOf("nuxt@4.7.1(peer@1.2.3)") -> "nuxt"
const nameOf = (key) => {
  const base = key.includes('(') ? key.slice(0, key.indexOf('(')) : key
  const at = base.lastIndexOf('@')
  return at > 0 ? base.slice(0, at) : base
}

// A direct-dependency key is a quoted or bare package name alone on its line.
function directKeyOf (raw) {
  if (!raw.endsWith(':')) return null
  let key = raw.slice(0, -1)
  if (key.startsWith("'")) return key.endsWith("'") ? key.slice(1, -1) : null
  return key.includes("'") || key.includes(' ') ? null : key
}

// Direct dependency names per importer, split prod vs dev.
const prodDirect = new Set()
const devDirect = new Set()
{
  let section = null
  for (let i = importersStart + 1; i < packagesStart; i++) {
    const line = lockLines[i]
    const header = line.match(/^ {4}(\w+):$/)
    if (header) { section = /^dev/i.test(header[1]) ? 'dev' : 'prod'; continue }
    if (/^ {2}\S/.test(line)) { section = null; continue }
    if (section !== 'prod' && section !== 'dev') continue
    if (!/^ {6}\S/.test(line)) continue
    const key = directKeyOf(line.trim())
    if (key) (section === 'dev' ? devDirect : prodDirect).add(key)
  }
}
if (!prodDirect.size) {
  console.error('audit-deps: no production dependencies parsed from pnpm-lock.yaml importers')
  process.exit(2)
}

// Resolved edges, read from the snapshots section: resolved key -> resolved children.
const edges = new Map()
{
  let current = null
  let inDeps = false
  for (let i = snapshotsStart + 1; i < lockLines.length; i++) {
    const line = lockLines[i]
    if (/^  \S/.test(line)) {
      current = line.replace(/:$/, '').trim().replace(/^'|'$/g, '')
      edges.set(current, new Set())
      inDeps = false
      continue
    }
    if (!current) continue
    if (/^    \w+:$/.test(line)) { inDeps = /^(dependencies|optionalDependencies):$/.test(line.slice(4)); continue }
    if (!inDeps) continue
    const dep = line.match(/^      '?(\S+?)'?: (\S+)$/)
    if (dep) edges.get(current).add(dep[2])
  }
}

const byName = new Map()
for (const key of edges.keys()) {
  const name = nameOf(key)
  if (!byName.has(name)) byName.set(name, [])
  byName.get(name).push(key)
}

// Prod closure: reachable from prod entries without entering a dev-only entry.
const prodReachable = new Set()
{
  const queue = []
  for (const name of prodDirect) for (const key of byName.get(name) || []) queue.push(key)
  while (queue.length) {
    const key = queue.pop()
    if (prodReachable.has(key)) continue
    prodReachable.add(key)
    for (const child of edges.get(key) || []) queue.push(child)
  }
}

// An audit path reaches production when it resolves, edge by edge, inside the prod
// closure. Paths begin with importer labels ("frontend>", ".>") that are not
// packages, and may name packages pnpm never installed; neither can ship.
function pathReachesProd (raw) {
  const chain = raw.split('>').map(s => s.trim()).filter(s => byName.has(s))
  if (!chain.length) return false
  let key = null
  for (const name of chain) {
    if (devDirect.has(name) && !prodDirect.has(name)) return false
    if (key === null) {
      key = (byName.get(name) || []).find(k => prodReachable.has(k)) || null
      if (!key) return false
      continue
    }
    const child = [...(edges.get(key) || [])].find(k => nameOf(k) === name)
    if (!child) return false
    key = child
  }
  return prodReachable.has(key)
}

const rank = { low: 0, moderate: 1, high: 2, critical: 3 }
const advisories = Object.values(audit.advisories || {})
const blocking = []
const devOnly = []
for (const adv of advisories) {
  const paths = (adv.findings || []).flatMap(f => f.paths || []).map(String)
  if (paths.some(pathReachesProd)) blocking.push(adv)
  else devOnly.push(adv)
}

const summarize = (adv) => ({
  severity: adv.severity,
  name: adv.module_name,
  version: (adv.findings || [])[0]?.version,
  patched: adv.patched_versions,
  via: ((adv.findings || [])[0]?.paths || [''])[0],
})
const dedupe = (list) => [...new Map(list.map(summarize)
  .map(e => [`${e.name}@${e.version}|${e.severity}`, e])).values()]
  .sort((a, b) => rank[b.severity] - rank[a.severity] || String(a.name).localeCompare(String(b.name)))

const blockingU = dedupe(blocking)
const devOnlyU = dedupe(devOnly)
console.log(`audit-deps: ${blockingU.length} blocking, ${devOnlyU.length} dev-only (of ${advisories.length} advisories in the install graph)`)

if (devOnlyU.length) {
  console.log(`\nDev-only — reachable only through dev tooling, not in the shipped artifact (${devOnlyU.length}):`)
  for (const e of devOnlyU) console.log(`  ${e.severity.padEnd(8)} ${e.name}@${e.version}  fix: ${e.patched}`)
}

if (blockingU.length) {
  console.log('\nBLOCKING — reaches a production dependency:')
  for (const e of blockingU) {
    console.log(`  ${e.severity.padEnd(8)} ${e.name}@${e.version}  fix: ${e.patched}`)
    console.log(`           via ${String(e.via).replace(/^frontend>/, '').slice(0, 150)}`)
  }
  process.exit(1)
}
if (strict && devOnlyU.length) {
  console.log('\n--strict: dev-only advisories treated as failures.')
  process.exit(1)
}
console.log('\nOK: no advisory reaches a production dependency.')
NODE
