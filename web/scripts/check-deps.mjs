#!/usr/bin/env node
/**
 * Enforce the frontend dependency policy: application code may only import
 * Vue first-party packages (`vue`, `vue/*`, `@vue/*`) plus files inside this
 * project. Build/test tooling (Vite, Vitest, TypeScript) is not app code.
 *
 * Run: npm run check:deps
 */
import { readFileSync, readdirSync, statSync } from 'node:fs';
import { dirname, extname, join, relative } from 'node:path';
import { fileURLToPath } from 'node:url';

const packageRoot = join(dirname(fileURLToPath(import.meta.url)), '..');
const root = join(packageRoot, 'src');
const sourceExts = new Set(['.ts', '.js', '.mjs', '.vue']);
const allowed = /^(vue(?:\/.*)?|@vue\/[^/]+(?:\/.*)?)$/;

function walk(dir, out = []) {
  for (const name of readdirSync(dir)) {
    const path = join(dir, name);
    const stat = statSync(path);
    if (stat.isDirectory()) {
      if (name === 'node_modules') continue;
      walk(path, out);
    } else if (sourceExts.has(extname(path))) {
      out.push(path);
    }
  }
  return out;
}

function isTestFile(path) {
  return /\.(test|spec)\.[cm]?[jt]s$/.test(path) || path.endsWith('.d.ts');
}

function importsOf(code) {
  const specifiers = [];
  const patterns = [
    /\bimport\s+(?:type\s+)?(?:[^'"]*?\s+from\s+)?['"]([^'"]+)['"]/g,
    /\bexport\s+(?:type\s+)?(?:[^'"]*?\s+from\s+)['"]([^'"]+)['"]/g,
    /\bimport\s*\(\s*['"]([^'"]+)['"]\s*\)/g,
    /\brequire\s*\(\s*['"]([^'"]+)['"]\s*\)/g,
  ];
  for (const pattern of patterns) {
    for (const match of code.matchAll(pattern)) specifiers.push(match[1]);
  }
  return specifiers;
}

const violations = [];

// Runtime dependencies must also be Vue first-party only.
const pkg = JSON.parse(readFileSync(join(packageRoot, 'package.json'), 'utf8'));
for (const [name, version] of Object.entries({
  ...pkg.dependencies,
  ...pkg.optionalDependencies,
  ...pkg.peerDependencies,
})) {
  if (!allowed.test(name)) {
    violations.push(`package.json dependency: ${name}@${version}`);
  }
}
for (const path of walk(root)) {
  if (isTestFile(path)) continue;
  const code = readFileSync(path, 'utf8');
  for (const specifier of importsOf(code)) {
    if (specifier.startsWith('.') || specifier.startsWith('/') || specifier.startsWith('@/')) {
      continue;
    }
    if (!allowed.test(specifier)) {
      violations.push(`${relative(join(root, '..'), path)}: ${specifier}`);
    }
  }
}

if (violations.length > 0) {
  console.error('Frontend dependency policy violation: only Vue first-party packages are allowed.');
  for (const violation of violations) console.error(`  ${violation}`);
  process.exit(1);
}

console.log('Frontend dependency policy OK: application imports are Vue-first-party only.');
