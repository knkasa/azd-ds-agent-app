import { realpathSync } from 'node:fs';
import { fileURLToPath, pathToFileURL } from 'node:url';

// On Windows, c: and C: file URLs can create separate Vitest runner singletons.
// Normalize before loading any Vitest code, including the CLI's own module URL.
process.chdir(realpathSync.native(process.cwd()));
const cli = realpathSync.native(fileURLToPath(
  new URL('./vitest.mjs', import.meta.resolve('vitest/package.json')),
));
await import(pathToFileURL(cli).href);