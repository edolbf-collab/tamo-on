import assert from 'node:assert/strict';
import { sign } from 'node:crypto';
import { appendFileSync } from 'node:fs';

const app = '6830420681';
const { APP_VERSION: version, APP_BUILD: number } = process.env;
assert.equal(version, '1.0.181', 'Versão sem notas de lançamento aprovadas');
assert.equal(number, '188');
const notes = {
  pt: 'Grupos com preferência semanal podem confirmar a reserva avulsa até 24 horas antes do jogo. Mensalistas podem garantir seus horários ao aceitar a reserva e pagar até o quinto dia útil.',
  en: 'Groups with a preferred weekly time can confirm their booking up to 24 hours before the game. Monthly players can secure their time slots upon acceptance and pay by the fifth business day.',
};
const now = Math.floor(Date.now() / 1000);
const encode = obj => Buffer.from(JSON.stringify(obj)).toString('base64url');
const header = encode({ alg: 'ES256', kid: process.env.ASC_KEY_ID, typ: 'JWT' });
const claims = encode({ iss: process.env.ASC_ISSUER_ID, iat: now - 5, exp: now + 600, aud: 'appstoreconnect-v1' });
const message = header + '.' + claims;
const signature = sign('sha256', Buffer.from(message), {
  key: process.env.ASC_PRIVATE_KEY.replace(/\\n/g, '\n'), dsaEncoding: 'ieee-p1363',
}).toString('base64url');

async function api(path, method = 'GET', data) {
  const url = new URL(path, 'https://api.appstoreconnect.apple.com/v1/');
  assert.equal(url.origin, 'https://api.appstoreconnect.apple.com');
  const response = await fetch(url, {
    method, redirect: 'error',
    headers: { Authorization: 'Bearer ' + message + '.' + signature, 'Content-Type': 'application/json' },
    body: data === undefined ? undefined : JSON.stringify({ data }),
  });
  if (response.status === 204) return;
  const json = await response.json();
  if (!response.ok) {
    const errors = (json.errors ?? []).map(e => [e.code, e.detail, e.source?.pointer].filter(Boolean).join(' '));
    throw new Error([method, url.pathname, response.status, ...errors].join(' | '));
  }
  return json;
}
const resource = (type, id) => ({ type, id });
const rel = (type, id) => ({ data: resource(type, id) });
const query = params => new URLSearchParams(params).toString();
async function list(path) {
  const entries = [];
  do {
    const page = await api(path);
    entries.push(...page.data);
    path = page.links?.next;
  } while (path);
  return entries;
}
const builds = await api('builds?' + query({ 'filter[app]': app, 'filter[version]': number, include: 'preReleaseVersion' }));
const matching = builds.data.filter(b => builds.included?.some(v =>
  v.id === b.relationships.preReleaseVersion.data.id && v.type === 'preReleaseVersions' &&
  v.attributes.version === version && v.attributes.platform === 'IOS'));
assert.equal(matching.length, 1, 'Build iOS não encontrado para a versão');
const build = matching[0];
assert.equal(build.attributes.processingState, 'VALID');
assert.notEqual(build.attributes.buildAudienceType, 'INTERNAL_ONLY');
console.log('Build validado pela Apple:', version, number);
const versions = await list('apps/' + app + '/appStoreVersions?' + query({ 'filter[platform]': 'IOS', limit: '200' }));
let target = versions.find(v => v.attributes.versionString === version);
if (!target) {
  const prior = versions.find(v => v.attributes.versionString === '1.0.180');
  assert.ok(prior, 'Versão anterior não encontrada');
  const attrs = { platform: 'IOS', versionString: version, releaseType: 'AFTER_APPROVAL' };
  if (prior.attributes.copyright) attrs.copyright = prior.attributes.copyright;
  target = (await api('appStoreVersions', 'POST', { type: 'appStoreVersions', attributes: attrs,
    relationships: { app: rel('apps', app) } })).data;
}
const path = 'appStoreVersions/' + target.id;
const versionRef = resource('appStoreVersions', target.id);
const submitted = ['WAITING_FOR_REVIEW', 'IN_REVIEW', 'PENDING_DEVELOPER_RELEASE', 'PROCESSING_FOR_DISTRIBUTION', 'READY_FOR_DISTRIBUTION', 'PROCESSING_FOR_APP_STORE', 'READY_FOR_SALE', 'PENDING_APPLE_RELEASE'];
const stateOf = v => v.attributes.appVersionState ?? v.attributes.appStoreState;
async function checkBuild() {
  const current = (await api(path + '/relationships/build')).data;
  if (current) assert.equal(current.id, build.id, 'Outro build já está associado à versão');
  return Boolean(current);
}
async function submit() {
  const attached = await checkBuild();
  if (submitted.includes(stateOf(target))) {
    assert.ok(attached);
    return;
  }
  assert.ok(['PREPARE_FOR_SUBMISSION', 'READY_FOR_REVIEW'].includes(stateOf(target)), 'Estado inesperado: ' + stateOf(target));
  if (!attached) await api(path + '/relationships/build', 'PATCH', resource('builds', build.id));
  const locales = await list(path + '/appStoreVersionLocalizations');
  assert.ok(locales.length, 'Nenhuma localização na ficha da versão');
  for (const loc of locales) {
    if (loc.attributes.whatsNew?.trim()) continue;
    const whatsNew = notes[loc.attributes.locale.split('-')[0]];
    assert.ok(whatsNew, 'Faltam notas para ' + loc.attributes.locale);
    await api('appStoreVersionLocalizations/' + loc.id, 'PATCH', {
      ...resource('appStoreVersionLocalizations', loc.id), attributes: { whatsNew },
    });
  }
  const drafts = await list('apps/' + app + '/reviewSubmissions?' + query({ 'filter[state]': 'READY_FOR_REVIEW', limit: '200' }));
  let selected;
  for (const draft of drafts.filter(d => !d.attributes.platform || d.attributes.platform === 'IOS')) {
    const items = await list('reviewSubmissions/' + draft.id + '/items?include=appStoreVersion');
    if (items.some(i => i.relationships?.appStoreVersion?.data?.id === target.id)) {
      assert.equal(items.length, 1, 'O rascunho também contém outros itens');
      selected = draft;
      break;
    }
    if (!items.length && draft.attributes.platform === 'IOS') selected ??= draft;
  }
  selected ??= (await api('reviewSubmissions', 'POST', { type: 'reviewSubmissions', attributes: { platform: 'IOS' },
    relationships: { app: rel('apps', app) } })).data;
  const itemsPath = 'reviewSubmissions/' + selected.id + '/items?include=appStoreVersion';
  if (!(await list(itemsPath)).length) {
    await api('reviewSubmissionItems', 'POST', { type: 'reviewSubmissionItems',
      relationships: { reviewSubmission: rel('reviewSubmissions', selected.id), appStoreVersion: { data: versionRef } } });
  }
  const items = await list(itemsPath);
  assert.equal(items.length, 1);
  assert.equal(items[0].relationships.appStoreVersion.data.id, target.id);
  await api('reviewSubmissions/' + selected.id, 'PATCH', {
    ...resource('reviewSubmissions', selected.id), attributes: { submitted: true },
  });
  console.log('Submissão:', selected.id);
}
await submit();
for (let n = 0; n < 8; n++) {
  const current = (await api(path)).data;
  const state = stateOf(current);
  console.log('Estado da versão:', state);
  if (submitted.includes(state)) {
    assert.ok(await checkBuild());
    appendFileSync(process.env.GITHUB_STEP_SUMMARY, ['Tâmo On iOS', version, '· build', number, '·', state, '\n'].join(' '));
    break;
  }
  if (n === 7) throw new Error('Aguardando confirmação da Apple: ' + state);
  await new Promise(resolve => setTimeout(resolve, 3000));
}
