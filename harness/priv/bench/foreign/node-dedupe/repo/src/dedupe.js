'use strict';

// Contacts with the same email are one person: keep the first.
function dedupeContacts(contacts) {
  const seen = new Set();
  const out = [];
  for (const contact of contacts) {
    if (seen.has(contact.email)) continue;
    seen.add(contact.email);
    out.push(contact);
  }
  return out;
}

module.exports = { dedupeContacts };
