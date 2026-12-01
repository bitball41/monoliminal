import test from 'node:test';
import assert from 'node:assert/strict';
import { readFile, readdir } from 'node:fs/promises';
import { PGlite } from '@electric-sql/pglite';
import { pgcrypto } from '@electric-sql/pglite/contrib/pgcrypto';
import vm from 'node:vm';

const file = name => readFile(new URL('../' + name, import.meta.url), 'utf8');
const CONNO_ID = 'bdb52c42-e826-4009-8c9f-294e903c7c57';

test('Conno-only shadowbans restrict history, live delivery and secondary message reads, without hiding members', async () => {
  const db = new PGlite({ extensions: { pgcrypto } });
  const ids = { connor: CONNO_ID, alice: '00000000-0000-4000-8000-000000000201',
    bob: '00000000-0000-4000-8000-000000000202', owner: '00000000-0000-4000-8000-000000000203',
    preston: '00000000-0000-4000-8000-000000000204' };
  const q = async (sql, params) => (await db.query(sql, params)).rows;
  const as = async name => {
    await db.exec('reset role');
    await db.query("select set_config('request.jwt.claim.sub',$1,false)", [ids[name] || '']);
    await db.exec('set role authenticated');
  };
  const broadcasts = async () => {
    await db.exec('reset role');
    const rows = await q('select topic,event,payload from realtime.messages');
    await db.exec('delete from realtime.messages');
    return rows;
  };
  const send = async (sender, content, extra = {}) => {
    await as(sender);
    return (await q('insert into public.messages(channel_id,sender,content,reply_to) values($1,$2,$3,$4) returning id',
      [extra.channel || 'general', sender, content, extra.reply || null]))[0].id;
  };
  try {
    await db.exec(await file('Backend/tests/authorization-fixture.sql'));
    for (const name of (await readdir(new URL('../Backend/migrations/', import.meta.url))).filter(x => x.endsWith('.sql')).sort()) {
      await db.exec(await file('Backend/migrations/' + name));
    }
    await db.exec("insert into public.channels(id,label,kind) values('general','General','chat'),('board','Board','forum')");
    await db.exec(await file('Backend/tests/authorization-triggers.sql'));
    for (const [name, id] of Object.entries(ids)) {
      await db.query('insert into auth.users(id) values($1)', [id]);
      await db.query('insert into public.profiles(username,display_name,user_id,staff_role,is_owner) values($1,$1,$2,$3,$4)',
        [name, id, ['connor','owner'].includes(name) ? 'owner' : name === 'preston' ? 'preston' : 'member', ['connor','owner'].includes(name)]);
    }
    await as('connor');
    const aliceMsg = await send('alice', 'secret @bob');
    const reply = await send('bob', 'a reply', { reply: { id: aliceMsg } });
    const normalMsg = await send('bob', 'ordinary message');
    await as('alice');
    const quote = (await q("select public.chat_post_quote($1,'classic') value", [aliceMsg]))[0].value;
    const thread = (await q("insert into public.forum_threads(channel_id,title,author,body) values('board','post','alice','forum text') returning id"))[0].id;
    const forumReply = await send('bob', 'reply in forum', { channel: 'forum:' + thread });
    await as('alice');
    const dm = (await q("insert into public.dms(participants) values(array['alice','bob']) returning id"))[0].id;
    const dmMsg = (await q("insert into public.dm_messages(dm_id,sender,content) values($1,'alice','private secret') returning id", [dm]))[0].id;
    await broadcasts();

    for (const actor of ['alice','bob','owner','preston',null]) {
      await as(actor);
      await assert.rejects(db.query("select public.chat_set_shadowban('alice',true)"), /Only Conno/);
      await assert.rejects(db.query('select public.chat_list_shadowbans()'), /Only Conno/);
      await assert.rejects(db.query('select * from private.chat_shadowbans'), /permission denied/);
    }
    await as('connor');
    assert.equal((await q("select public.chat_set_shadowban('ALICE',true) ok"))[0].ok, true);
    assert.deepEqual((await q('select public.chat_list_shadowbans() value'))[0].value, ['alice']);
    await assert.rejects(db.query("select public.chat_set_shadowban('connor',true)"), /cannot be shadowbanned/);
    await broadcasts();

    for (const actor of ['bob','owner','preston']) {
      await as(actor);
      assert.equal((await q('select id from public.messages where id=$1', [aliceMsg])).length, 0, actor);
      assert.equal((await q('select id from public.messages where id=$1', [quote.id])).length, 0, actor + ' quote');
      assert.equal((await q('select id from public.messages where id=$1', [reply])).length, 0, actor + ' reply preview');
      assert.equal((await q('select id from public.messages where id=$1', [forumReply])).length, 0, actor + ' forum reply');
      assert.equal((await q('select id from public.forum_threads where id=$1', [thread])).length, 0, actor + ' post');
      assert.equal((await q("select username from public.profiles where username='alice'")).length, 1, actor + ' sidebar');
      assert.equal((await q('select id from public.messages where id=$1', [normalMsg])).length, 1);
      assert.equal((await q("select id from public.messages where content ilike '%secret%'")).length, 0);
      assert.equal((await q('select * from public.chat_list_mentions(50)')).length, 0);
      assert.deepEqual((await q('select public.chat_visible_inbox_ids($1) value', [[aliceMsg,normalMsg]]))[0].value, [normalMsg]);
      await assert.rejects(db.query("select public.chat_post_quote($1,'classic')", [aliceMsg]), /Message not found/);
    }
    await as('bob');
    assert.equal((await q('select id from public.dm_messages where id=$1', [dmMsg])).length, 0);
    assert.equal((await q('select * from public.chat_list_conversations() where id=$1', [dm]))[0].last_id, null);
    await as('connor');
    assert.equal((await q('select id from public.messages where id=$1', [aliceMsg])).length, 1);
    assert.equal((await q('select id from public.messages where id=$1', [reply])).length, 1);
    assert.equal((await q('select id from public.dm_messages where id=$1', [dmMsg])).length, 0, 'shadowban must not grant private DM access');
    await as('alice');
    assert.equal((await q('select id from public.messages where id=$1', [aliceMsg])).length, 1);
    assert.equal((await q('select id from public.forum_threads where id=$1', [thread])).length, 1);
    assert.equal((await q('select id from public.dm_messages where id=$1', [dmMsg])).length, 1);

    // Sending and editing still succeed; public content is sent only on the
    // sender's and Conno's private topics, never on chat:live.
    const liveId = await send('alice', 'still sending');
    let rows = (await broadcasts()).filter(r => r.event === 'messages');
    assert.deepEqual(rows.map(r => r.topic).sort(), ['chat:user:alice','chat:user:connor']);
    await as('alice');
    await q("update public.messages set content='edited',edited=true where id=$1", [liveId]);
    rows = (await broadcasts()).filter(r => r.event === 'messages');
    assert.deepEqual(rows.map(r => r.topic).sort(), ['chat:user:alice','chat:user:connor']);
    await as('alice');
    await q("insert into public.dm_messages(dm_id,sender,content) values($1,'alice','still private')", [dm]);
    rows = (await broadcasts()).filter(r => r.event === 'dm_messages');
    assert.deepEqual(rows.map(r => r.topic), ['chat:user:alice']);
    await as('alice');
    await q("insert into public.forum_threads(channel_id,title,author) values('board','another post','alice')");
    rows = (await broadcasts()).filter(r => r.event === 'forum_threads');
    assert.deepEqual(rows.map(r => r.topic).sort(), ['chat:user:alice','chat:user:connor']);

    await as('connor');
    await q("select public.chat_set_shadowban('alice',false)");
    await as('bob');
    assert.equal((await q('select id from public.messages where id=$1', [aliceMsg])).length, 1);
    assert.equal((await q('select id from public.dm_messages where id=$1', [dmMsg])).length, 1);
    await broadcasts();
    await send('alice', 'public again');
    rows = (await broadcasts()).filter(r => r.event === 'messages');
    assert.deepEqual(rows.map(r => r.topic), ['chat:live']);
  } finally { await db.close(); }
});

test('only the verified Conno account gets shadowban controls', async () => {
  const chat = await file('Chat/chat.html');
  const start = chat.indexOf('    const CONNO_ACCOUNT_ID');
  const end = chat.indexOf('    // A timeout from Conno sticks', start);
  const ctx = vm.createContext({ me: null, isConno: () => !!ctx.me && ctx.me.username === 'connor' && ctx.me.staff_role === 'owner',
    Set, String, sb: { rpc: async () => ({ data: ['alice'] }) } });
  vm.runInContext(chat.slice(start,end),ctx);
  for (const me of [{username:'owner',staff_role:'owner',user_id:CONNO_ID},
    {username:'connor',staff_role:'owner',user_id:'wrong'}, {username:'preston',staff_role:'preston',user_id:'other'}]) {
    ctx.me=me;
    await vm.runInContext('loadShadowbans()',ctx);
    assert.equal(vm.runInContext("canShadowbanUser('alice')",ctx),false);
  }
  ctx.me={username:'connor',staff_role:'owner',user_id:CONNO_ID};
  await vm.runInContext('loadShadowbans()',ctx);
  assert.equal(vm.runInContext("canShadowbanUser('alice')",ctx),true);
  assert.equal(vm.runInContext("canShadowbanUser('connor')",ctx),false);
  assert.equal(vm.runInContext("canShadowbanUser('QuoteBot')",ctx),false);
});
