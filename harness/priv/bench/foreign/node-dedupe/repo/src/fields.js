'use strict';

// The fields a contact carries, in the order exports list them.
const FIELDS = ['name', 'email', 'phone', 'company'];

function isBlank(value) {
  return value === undefined || value === null || String(value).trim() === '';
}

module.exports = { FIELDS, isBlank };
