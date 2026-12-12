#!/usr/bin/env node
// Verifica las fronteras de módulos de Kipo / Kipo Créditos (docs/creditos/PLAN.md §3.3):
//
//   - src/lending/**   solo puede importar de src/platform, src/ui, de sí mismo
//                      y de paquetes npm.
//   - src/platform/**  y src/ui/**  no pueden importar de src/domain, src/lending
//                      ni del resto de la app de Kipo.
//   - El código de Kipo (todo lo demás de src/ y app/ salvo app/creditos) no puede
//                      importar src/lending.
//   - app/creditos/** es pegamento de rutas: puede importar de lending, platform,
//                      ui y de Kipo (p. ej. la pantalla de login).
//
// Sin dependencias: recorre el código y resuelve los imports relativos a mano.
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const root = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const SRC = path.join(root, 'src');
const APP = path.join(root, 'app');
const EXTS = ['.ts', '.tsx', '.js', '.jsx', '.mjs', '.cjs'];

function walk(dir) {
  if (!fs.existsSync(dir)) return [];
  const out = [];
  for (const entry of fs.readdirSync(dir, { withFileTypes: true })) {
    const full = path.join(dir, entry.name);
    if (entry.isDirectory()) out.push(...walk(full));
    else if (EXTS.includes(path.extname(entry.name)) && !entry.name.endsWith('.d.ts')) out.push(full);
  }
  return out;
}

// Módulo al que pertenece un archivo.
function moduleOf(file) {
  const rel = path.relative(root, file).split(path.sep).join('/');
  if (rel.startsWith('src/lending/')) return 'lending';
  if (rel.startsWith('src/platform/')) return 'platform';
  if (rel.startsWith('src/ui/')) return 'ui';
  if (rel.startsWith('app/creditos/')) return 'creditos-routes';
  if (rel.startsWith('src/') || rel.startsWith('app/')) return 'kipo';
  return 'other';
}

// Quita comentarios para no detectar imports que solo aparecen en texto.
function stripComments(code) {
  return code.replace(/\/\*[\s\S]*?\*\//g, '').replace(/(^|[^:'"`\\])\/\/.*$/gm, '$1');
}

const IMPORT_RE =
  /(?:import|export)\s+(?:type\s+)?(?:[^'"`;]*?\sfrom\s+)?['"]([^'"]+)['"]|import\s*\(\s*['"]([^'"]+)['"]\s*\)|require\s*\(\s*['"]([^'"]+)['"]\s*\)/g;

function specifiers(code) {
  const found = [];
  const clean = stripComments(code);
  let m;
  while ((m = IMPORT_RE.exec(clean))) found.push(m[1] ?? m[2] ?? m[3]);
  return found;
}

function resolveSpecifier(fromFile, spec) {
  let base = null;
  if (spec.startsWith('.')) base = path.resolve(path.dirname(fromFile), spec);
  else if (spec.startsWith('@/')) base = path.join(SRC, spec.slice(2)); // alias de tsconfig
  else return null; // paquete npm (o alias externo): siempre permitido
  const candidates = [base, ...EXTS.map((e) => base + e), ...EXTS.map((e) => path.join(base, 'index' + e))];
  for (const c of candidates) {
    if (fs.existsSync(c) && fs.statSync(c).isFile()) return c;
  }
  return base; // no existe (p. ej. un asset); se clasifica por la ruta igualmente
}

// Qué módulos puede importar cada módulo (además de sí mismo).
const ALLOWED = {
  lending: new Set(['lending', 'platform', 'ui']),
  platform: new Set(['platform']),
  ui: new Set(['ui']),
  'creditos-routes': new Set(['creditos-routes', 'lending', 'platform', 'ui', 'kipo']),
  kipo: new Set(['kipo', 'platform', 'ui']),
};

const violations = [];
for (const file of [...walk(SRC), ...walk(APP)]) {
  const from = moduleOf(file);
  const allowed = ALLOWED[from];
  if (!allowed) continue;
  for (const spec of specifiers(fs.readFileSync(file, 'utf8'))) {
    const target = resolveSpecifier(file, spec);
    if (!target) continue;
    const to = moduleOf(target);
    if (to === 'other') {
      // Salir de src/ y app/ (assets, ../src/parsing compartido con la API) solo
      // está permitido al código de Kipo.
      if (from !== 'kipo' && from !== 'creditos-routes') {
        violations.push({ file, spec, from, to: 'fuera de src/app' });
      }
      continue;
    }
    if (!allowed.has(to)) violations.push({ file, spec, from, to });
  }
}

if (violations.length) {
  console.error('Fronteras de módulos violadas:\n');
  for (const v of violations) {
    console.error(`  ${path.relative(root, v.file)}\n    importa "${v.spec}"  (${v.from} -> ${v.to}, no permitido)`);
  }
  console.error(`\n${violations.length} violación(es). Ver docs/creditos/PLAN.md sección 3.3.`);
  process.exit(1);
}
console.log('Fronteras OK: lending <- platform/ui; Kipo no importa lending.');
