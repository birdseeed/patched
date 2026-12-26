// Licensed under GPL-3.0-only. See LICENSE.
// Keeps the files in docs/organisations/ true to the app: the same managed keys everywhere, values the app accepts, and
// the Team ID, code requirement and package identifier Patched is really built with.
//   node scripts/check-organisation-kit.mjs <folder holding each profile converted to JSON, as NAME.json>
import { existsSync, readFileSync } from 'node:fs';
import { join } from 'node:path';

const jsonFolder = process.argv[2];
if (!jsonFolder) { console.error('usage: check-organisation-kit.mjs <folder of converted profiles>'); process.exit(2); }
const root = join(import.meta.dirname, '..');
const text = (path) => readFileSync(join(root, path), 'utf8');
const profile = (name) => JSON.parse(readFileSync(join(jsonFolder, `${name}.json`), 'utf8'));
const problems = [];
const need = (ok, message) => { if (!ok) problems.push(message); };
const same = (a, b) => JSON.stringify([...a].sort()) === JSON.stringify([...b].sort());

const list = text('Sources/UpdateSources/ManagedPreferences.swift').match(/enum ManagedPreferenceKeys \{[\s\S]*?\[([\s\S]*?)\]/)?.[1] ?? '';
const keys = [...list.matchAll(/"([^"]+)"/g)].map((m) => m[1]);
need(keys.length > 0, 'No keys found in ManagedPreferenceKeys.');

const settings = profile('patched-settings'), permissions = profile('patched-permissions'), selfService = profile('patched-self-service');
const forced = (p) => p.PayloadContent[0].PayloadContent['im.patched.app'].Forced[0].mcx_preference_settings;
const values = { ...forced(settings), ...forced(selfService) };
need(same(Object.keys(values), keys), `The profiles set ${Object.keys(values)}, but the app reads ${keys}.`);

const schema = JSON.parse(text('docs/organisations/patched-jamf-schema.json'));
need(schema.__preferencedomain === 'im.patched.app', 'The Jamf Pro form is for the wrong preference domain.');
need(same(Object.keys(schema.properties), keys), `The Jamf Pro form has ${Object.keys(schema.properties)}, but the app reads ${keys}.`);
const typeOf = (v) => (Array.isArray(v) ? 'array' : Number.isInteger(v) ? 'integer' : typeof v);
for (const [key, rule] of Object.entries(schema.properties)) {
  for (const [where, value] of [['profile', values[key]], ['form default', rule.default]]) {
    if (value === undefined) continue;
    need(typeOf(value) === rule.type, `${key}: the ${where} is ${typeOf(value)}, not ${rule.type}.`);
    if (rule.type === 'integer') need(value >= rule.minimum && value <= rule.maximum, `${key}: the ${where} is out of range.`);
    if (rule.pattern) need(new RegExp(rule.pattern).test(value), `${key}: the ${where} has the wrong form.`);
  }
}
const guide = text('docs/organisations/README.md');
for (const key of keys) need(guide.includes(`\`${key}\``), `The guide does not mention ${key}.`);
for (const name of ['patched-settings.mobileconfig', 'patched-permissions.mobileconfig', 'patched-self-service.mobileconfig', 'patched-jamf-schema.json']) {
  need(guide.includes(`](${name})`), `The guide does not link ${name}.`);
}

// The public export turns the draft into the root README.
const readme = existsSync(join(root, 'docs/README-draft.md')) ? 'docs/README-draft.md' : 'README.md';
const team = text(readme).match(/Team ID `([A-Z0-9]{10})`/)?.[1];
const template = text('Sources/UpdateInstaller/SelfUpdate.swift').match(/requirementTemplate = "(.*)"\n/)?.[1].replaceAll('\\"', '"');
need(team && template?.endsWith(' and notarized'), 'Could not read the Team ID or the release requirement.');
const requirement = (identifier) => template.replace(/.IDENTIFIER./, identifier).replace(/.TEAM./, team).replace(/ and notarized$/, '');
const payload = (type) => permissions.PayloadContent.find((p) => p.PayloadType === type) ?? {};
const rule = payload('com.apple.servicemanagement').Rules?.[0];
need(rule?.RuleType === 'TeamIdentifier' && rule.RuleValue === team, 'The login items rule does not name the release Team ID.');
const allowed = payload('com.apple.TCC.configuration-profile-policy').Services?.SystemPolicyAppBundles ?? [];
need(allowed.length === 2 && allowed.every((entry) => entry.Authorization === 'Allow'), 'App Management must allow the app and its helper.');
need(allowed[0]?.CodeRequirement === requirement('im.patched.app'), "The app's code requirement differs from the release one.");
need(allowed[1]?.CodeRequirement === requirement('im.patched.helper'), "The helper's code requirement differs from the release one.");

const identifiers = [settings, permissions, selfService].flatMap((p) => [p, ...p.PayloadContent]);
need(new Set(identifiers.map((p) => p.PayloadUUID)).size === identifiers.length, 'Two payloads share a UUID.');
need(new Set(identifiers.map((p) => p.PayloadIdentifier)).size === identifiers.length, 'Two payloads share an identifier.');

const packageID = text('scripts/release.sh').match(/--identifier (\S+) /)?.[1];
need(packageID, 'release.sh names no package identifier.');
need(guide.includes(`\`${packageID}\``), 'The guide does not name the package identifier.');

for (const problem of problems) console.error(problem);
if (problems.length) process.exit(1);
console.log(`Organisation kit: ${keys.length} managed keys agree in the app, the profiles, the Jamf Pro form and the guide.`);
