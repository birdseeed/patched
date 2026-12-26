// Licensed under GPL-3.0-only. See LICENSE.
// Compares a translation with the text the Swift compiler finds in the app.
//   node scripts/check-translations.mjs <translation.json> <folder of .stringsdata files>
// A translation whose placeholders don't match its English text is refused: it could show the wrong value or
// crash. Text with no translation shows in English, and an unused translation does nothing, so those are listed only.
import { readFileSync, readdirSync } from 'node:fs';
import { join } from 'node:path';

const [translationPath, dataPath] = process.argv.slice(2);
if (!translationPath || !dataPath) {
  console.error('usage: check-translations.mjs <translation.json> <stringsdata-folder>');
  process.exit(2);
}
const translation = JSON.parse(readFileSync(translationPath, 'utf8'));

// ["@", "lld"] in argument order, whether or not the text numbers its placeholders.
function placeholders(text) {
  const found = [];
  let next = 0;
  for (const [, position, type] of text.matchAll(/%(?:(\d+)\$)?(@|l{0,2}[du]|l?f)/g)) {
    found[position ? Number(position) - 1 : next++] = type;
  }
  return Array.from(found, (type) => type ?? 'missing').join(' ');
}

const files = readdirSync(dataPath, { recursive: true }).filter((name) => name.endsWith('.stringsdata'));
const source = new Set();
for (const name of files) {
  const { tables = {} } = JSON.parse(readFileSync(join(dataPath, name), 'utf8'));
  for (const entry of tables.Localizable ?? []) source.add(entry.key);
}
if (source.size === 0) {
  console.error('The compiler reported no localisable text, so there is nothing to compare.');
  process.exit(1);
}

const wrong = Object.entries(translation).filter(([english, text]) => placeholders(english) !== placeholders(text));
const missing = [...source].filter((key) => !(key in translation)).sort();
const unused = Object.keys(translation).filter((key) => !source.has(key)).sort();
for (const key of missing) console.log(`Not translated, shows in English: ${JSON.stringify(key)}`);
for (const key of unused) console.log(`No longer in the app: ${JSON.stringify(key)}`);
for (const [key] of wrong) console.error(`Placeholders don't match: ${JSON.stringify(key)}`);
console.log(`${source.size} pieces of text, ${source.size - missing.length} translated, ${missing.length} not, ${unused.length} unused.`);
process.exit(wrong.length ? 1 : 0);
