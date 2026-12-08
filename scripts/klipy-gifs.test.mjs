import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import { stripTypeScriptTypes } from 'node:module';
import { runInNewContext } from 'node:vm';
import test from 'node:test';

const source = stripTypeScriptTypes(readFileSync(
  new URL('../Backend/edge-functions/klipy-gifs/index.ts', import.meta.url),
  'utf8',
));
const project = 'https://project.supabase.co';
const gif = 'https://static.klipy.com/ii/sample.gif';
const preview = 'https://static1.klipy.com/ii/preview.gif';

function setup({ key = 'test-key', authStatus = 200, providerStatus = 200 } = {}) {
  const calls = [];
  let handler;
  const env = {
    SUPABASE_URL: project,
    SUPABASE_ANON_KEY: 'test-anon',
    KLIPY_API_KEY: key,
  };
  runInNewContext(source, {
    Deno: {
      env: { get: (name) => env[name] },
      serve: (callback) => { handler = callback; },
    },
    fetch: async (url, options) => {
      calls.push({ url: new URL(url), options });
      if (calls.at(-1).url.origin === project) {
        return Response.json({ id: 'test-user-id' }, { status: authStatus });
      }
      return Response.json({
        result: true,
        data: {
          data: [
            { file: { hd: { gif: { url: gif } }, xs: { gif: { url: preview } } } },
            { file: { hd: { gif: { url: 'https://example.org/invalid.gif' } } } },
          ],
          has_next: true,
        },
      }, { status: providerStatus });
    },
    AbortSignal, URL, URLSearchParams, Response, TextEncoder, crypto,
  });
  return {
    calls,
    request: (query = '', options = { headers: { authorization: 'Bearer test-user-token' } }) =>
      handler(new Request(project + '/functions/v1/klipy-gifs?' + query, options)),
  };
}

test('Klipy preflight works and unauthenticated callers never reach the provider', async () => {
  const { request, calls } = setup({ authStatus: 403 });
  const preflight = await request('', { method: 'OPTIONS', headers: { origin: 'null' } });
  assert.equal(preflight.status, 204);
  assert.equal(preflight.headers.get('Access-Control-Allow-Origin'), '*');
  assert.equal((await request('', {})).status, 401);
  assert.equal(calls.length, 0);
  assert.equal((await request()).status, 401);
  assert.deepEqual(calls.map(({ url }) => url.hostname), ['project.supabase.co']);
});

test('Klipy search and trending send bounded queries and return only picker-compatible GIFs', async () => {
  const { request, calls } = setup();
  const trending = await request();
  const search = await request('q=cat%20dance&page=2&per_page=500&locale=GB');
  assert.equal(trending.status, 200);
  assert.equal(search.status, 200);
  assert.deepEqual(await search.json(), { items: [{ url: gif, preview }], has_next: true });
  const [auth, trendingCall, , searchCall] = calls;
  assert.equal(auth.options.headers.authorization, 'Bearer test-user-token');
  assert.equal(trendingCall.url.pathname, '/api/v1/test-key/gifs/trending');
  assert.equal(searchCall.url.pathname, '/api/v1/test-key/gifs/search');
  assert.equal(searchCall.url.searchParams.get('q'), 'cat dance');
  assert.equal(searchCall.url.searchParams.get('page'), '2');
  assert.equal(searchCall.url.searchParams.get('per_page'), '50');
  assert.equal(searchCall.url.searchParams.get('locale'), 'gb');
  assert.equal(searchCall.url.searchParams.get('content_filter'), 'high');
  const customer = searchCall.url.searchParams.get('customer_id');
  assert.match(customer, /^[a-f0-9]{64}$/);
  assert.equal(trendingCall.url.searchParams.get('customer_id'), customer);
});

test('Klipy reports missing keys, rejected keys, and rate limits without exposing credentials', async () => {
  const missing = setup({ key: '' });
  const unconfigured = await missing.request();
  assert.equal(unconfigured.status, 503);
  assert.equal((await unconfigured.json()).error, 'klipy_key_missing');
  assert.equal(missing.calls.length, 1);

  const rejected = await setup({ providerStatus: 403 }).request();
  assert.equal(rejected.status, 502);
  assert.deepEqual(await rejected.json(), { error: 'klipy_key_rejected' });

  const limited = await setup({ providerStatus: 429 }).request();
  assert.equal(limited.status, 429);
  assert.deepEqual(await limited.json(), { error: 'klipy_rate_limited' });
});
