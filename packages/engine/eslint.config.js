import js from '@eslint/js';
import esx from 'eslint-plugin-es-x';
import tseslint from 'typescript-eslint';

const forbiddenGlobals = [
  'setTimeout',
  'setInterval',
  'fetch',
  'crypto',
  'Intl',
  'process',
  'Buffer',
  'BigInt',
  'WeakRef',
  'FinalizationRegistry',
].map((name) => ({ name, message: `${name} is not available in every engine runtime (DESIGN 4.6, 9.3)` }));

export default tseslint.config(
  { ignores: ['node_modules', 'dist'] },
  js.configs.recommended,
  ...tseslint.configs.strict,
  {
    languageOptions: {
      parserOptions: {
        project: ['./tsconfig.json', './tsconfig.test.json'],
        tsconfigRootDir: import.meta.dirname,
      },
    },
    rules: {
      '@typescript-eslint/no-explicit-any': 'error',
      '@typescript-eslint/explicit-function-return-type': ['error', { allowExpressions: true }],
      '@typescript-eslint/no-floating-promises': 'error',
      '@typescript-eslint/consistent-type-imports': 'error',
      '@typescript-eslint/no-unused-vars': ['error', { argsIgnorePattern: '^_', varsIgnorePattern: '^_' }],
    },
  },
  {
    // engine sources: ES2020 ceiling, no ambient platform globals
    files: ['src/**/*.ts'],
    plugins: { 'es-x': esx },
    rules: {
      ...Object.fromEntries(
        [
          'no-bigint',
          'no-weakrefs',
          'no-regexp-lookbehind-assertions',
          'no-regexp-unicode-property-escapes-2021',
          'no-string-prototype-at',
          'no-regexp-d-flag',
          'no-regexp-v-flag',
          'no-array-prototype-at',
          'no-object-hasown',
          'no-string-prototype-replaceall',
          'no-array-prototype-findlast-findlastindex',
          'no-array-prototype-toreversed',
          'no-array-prototype-tosorted',
          'no-array-prototype-with',
          'no-object-groupby',
          'no-top-level-await',
          'no-class-static-block',
          'no-private-in',
          'no-error-cause',
        ].map((r) => [`es-x/${r}`, 'error']),
      ),
      'no-restricted-globals': ['error', ...forbiddenGlobals],
      'no-restricted-properties': [
        'error',
        { object: 'Date', property: 'parse', message: 'use the engine ISO parser (DESIGN 4.6)' },
      ],
    },
  },
  {
    files: ['test/**/*.ts', 'scripts/**/*.mjs', '*.config.ts'],
    rules: { '@typescript-eslint/no-explicit-any': 'off', '@typescript-eslint/no-non-null-assertion': 'off' },
  },
  {
    files: ['**/*.mjs', '**/*.js'],
    extends: [tseslint.configs.disableTypeChecked],
    languageOptions: { globals: { process: 'readonly', console: 'readonly', Buffer: 'readonly' } },
    rules: { '@typescript-eslint/explicit-function-return-type': 'off' },
  },
);
