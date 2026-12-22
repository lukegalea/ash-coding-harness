'use strict';

const test = require('node:test');
const assert = require('node:assert/strict');
const { normalizeEmail } = require('../src/normalize');
const { dedupeContacts } = require('../src');

test('googlemail is gmail', () => {
  assert.equal(normalizeEmail('a.b+x@GoogleMail.com'), 'ab@gmail.com');
});

test('other domains keep dots and plus tags', () => {
  assert.equal(normalizeEmail('First.Last+tag@Example.org'), 'first.last+tag@example.org');
});

test('exactly one @ with something on both sides', () => {
  assert.equal(normalizeEmail('a@b@c.com'), null);
  assert.equal(normalizeEmail('@example.com'), null);
  assert.equal(normalizeEmail('ada@'), null);
  assert.equal(normalizeEmail('   '), null);
  assert.equal(normalizeEmail(42), null);
});

test('contacts without a usable email are never merged', () => {
  const input = [
    { name: 'No Mail' },
    { name: 'No Mail' },
    { name: 'Bad', email: 'not-an-email' },
    { name: 'Bad', email: 'not-an-email' },
  ];
  assert.deepEqual(dedupeContacts(input), input);
});

test('first occurrence order is kept', () => {
  const out = dedupeContacts([
    { name: 'B', email: 'b@example.com' },
    { name: 'A', email: 'a@example.com' },
    { name: 'B2', email: 'B@example.com' },
    { name: 'C', email: 'c@example.com' },
  ]);
  assert.deepEqual(out.map((c) => c.name), ['B', 'A', 'C']);
});

test('first non-blank value wins, across several duplicates', () => {
  const out = dedupeContacts([
    { name: 'Kay', email: 'kay@example.com', phone: '  ' },
    { name: '', email: 'KAY@example.com', company: 'Acme' },
    { name: 'K', email: 'kay@example.com', phone: '555-0102', company: 'Other' },
  ]);
  assert.deepEqual(out, [
    { name: 'Kay', email: 'kay@example.com', phone: '555-0102', company: 'Acme' },
  ]);
});

test('input contacts are not mutated', () => {
  const first = { name: 'Lin', email: 'lin@example.com' };
  const second = { name: 'Lin', email: 'lin@example.com', phone: '555-0103' };
  const out = dedupeContacts([first, second]);
  assert.deepEqual(first, { name: 'Lin', email: 'lin@example.com' });
  assert.equal(out[0].phone, '555-0103');
});
