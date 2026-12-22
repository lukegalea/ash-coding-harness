'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { normalizeEmail } = require('../src/normalize');

test('case and surrounding whitespace do not matter', () => {
  assert.equal(normalizeEmail('  Ada@Example.COM '), 'ada@example.com');
});

test('gmail ignores dots and plus tags in the local part', () => {
  assert.equal(normalizeEmail('Ada.Lovelace+news@gmail.com'), 'adalovelace@gmail.com');
});

test('not an email', () => {
  assert.equal(normalizeEmail('ada'), null);
  assert.equal(normalizeEmail(''), null);
  assert.equal(normalizeEmail(undefined), null);
});
