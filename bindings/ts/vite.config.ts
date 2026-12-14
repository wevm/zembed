/**
 * Configures formatting, lint and integration tests against the wasm cells.
 * @module
 */
import * as Path from 'node:path'
import { defineConfig } from 'vite-plus'

const thresholds = { branches: 80, functions: 85, lines: 90, statements: 85 }

/** Check syntax here and types with tsc. */
export default defineConfig({
  fmt: {
    ignorePatterns: ['coverage/**', 'dist/**'],
    printWidth: 100,
    semi: false,
    singleQuote: true,
    sortPackageJson: false,
  },
  lint: {
    categories: { correctness: 'error' },
    ignorePatterns: ['coverage/**', 'dist/**'],
    options: { typeAware: false, typeCheck: false },
    rules: { 'no-unused-vars': 'error', 'typescript/no-explicit-any': 'error' },
  },
  test: {
    alias: {
      'zembed/lite': Path.resolve(import.meta.dirname, 'src/lite/index.ts'),
      'zembed/programs': Path.resolve(import.meta.dirname, 'src/programs/index.ts'),
      'zembed/stores': Path.resolve(import.meta.dirname, 'src/stores/index.ts'),
      zembed: Path.resolve(import.meta.dirname, 'src/index.ts'),
    },
    coverage: {
      // Chrome writes precise V8 ranges to the worker's subprocess coverage directory.
      autoAttachSubprocess: true,
      exclude: ['src/**/*.test*.ts'],
      include: ['src/**/*.ts'],
      provider: 'v8',
      reporter: ['text', 'json-summary'],
      thresholds: { ...thresholds, 'src/stores/IndexedDb.ts': thresholds },
    },
    globals: true,
    include: ['src/**/*.test.ts', 'test/**/*.test.ts'],
    // Keep the same type-stripped offsets as Chrome when Node loads the stores entrypoint.
    server: { deps: { external: [/\/stores\/IndexedDb\.ts$/] } },
  },
})
