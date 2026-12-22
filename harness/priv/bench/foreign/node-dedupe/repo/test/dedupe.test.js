'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { dedupeContacts } = require('../src');

test('exact duplicates collapse to the first', () => {
  const out = dedupeContacts([
    { name: 'Ada', email: 'ada@example.com' },
    { name: 'Ada again', email: 'ada@example.com' },
  ]);
  assert.deepEqual(out, [{ name: 'Ada', email: 'ada@example.com' }]);
});

test('emails that differ only in case are duplicates', () => {
  const out = dedupeContacts([
    { name: 'Grace', email: 'grace@example.com' },
    { name: 'Grace H', email: 'GRACE@example.com ' },
  ]);
  assert.equal(out.length, 1);
  assert.equal(out[0].name, 'Grace');
});

test('a later duplicate fills the fields the first is missing', () => {
  const out = dedupeContacts([
    { name: 'Alan', email: 'alan.turing@gmail.com', phone: '' },
    { name: 'A. Turing', email: 'alanturing+work@gmail.com', phone: '555-0101', company: 'NPL' },
  ]);
  assert.deepEqual(out, [
    { name: 'Alan', email: 'alan.turing@gmail.com', phone: '555-0101', company: 'NPL' },
  ]);
});
