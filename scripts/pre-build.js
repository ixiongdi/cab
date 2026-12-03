import { spawnSync } from 'child_process';
import { existsSync, mkdirSync, copyFileSync, cpSync, rmSync } from 'fs';
import { join, dirname } from 'path';
import { fileURLToPath } from 'url';

const __dirname = dirname(fileURLToPath(import.meta.url));
const ROOT = join(__dirname, '..');
const IS_WINDOWS = process.platform === 'win32';

function run(cmd, args) {
  console.log(`Running: ${cmd} ${args.join(' ')}`);
  const res = spawnSync(cmd, args, { stdio: 'inherit', shell: true, cwd: ROOT });
  if (res.status !== 0) {
    console.error(`Command failed: ${cmd} ${args.join(' ')} (exit code ${res.status})`);
    process.exit(res.status || 1);
  }
}

// 1. Build the standalone Vue (Vapor) frontend assets
run('npm', ['run', 'build']);

// 2. Build the Rust release binary
const targetFlag = process.env.CAB_CARGO_TARGET ? ['--target', process.env.CAB_CARGO_TARGET] : [];
run('cargo', ['build', '--release', '-p', 'cab', ...targetFlag]);

// 3. Create the unified resources directories
const resourcesBinDir = join(ROOT, 'resources', 'bin');
const resourcesUiDir = join(ROOT, 'resources', 'ui');
if (!existsSync(resourcesBinDir)) {
  mkdirSync(resourcesBinDir, { recursive: true });
}

// 4. Determine cargo output directory (handles cross-compilation targets)
const cargoTarget = process.env.CAB_CARGO_TARGET || '';
const targetDir = cargoTarget
  ? join(ROOT, 'target', cargoTarget, 'release')
  : join(ROOT, 'target', 'release');

// 5. Copy the compiled binary to resources/bin
const ext = IS_WINDOWS ? '.exe' : '';
const cabSrc = join(targetDir, `cab${ext}`);
const cabDst = join(resourcesBinDir, `cab${ext}`);

console.log(`Copying ${cabSrc} to ${cabDst}`);
copyFileSync(cabSrc, cabDst);

// 6. Copy built frontend to resources/ui for `cab serve` to serve
const buildDir = join(ROOT, 'web', 'dist');
if (!existsSync(buildDir)) {
  console.error(`Frontend build directory missing: ${buildDir}`);
  process.exit(1);
}
if (existsSync(resourcesUiDir)) {
  rmSync(resourcesUiDir, { recursive: true, force: true });
}
console.log(`Copying ${buildDir} to ${resourcesUiDir}`);
cpSync(buildDir, resourcesUiDir, { recursive: true });

console.log('Pre-build steps completed successfully.');
