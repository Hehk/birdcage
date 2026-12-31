import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';

const module = new WebAssembly.Module(readFileSync(process.argv[2] ?? new URL('../../build/repl/interpreter.wasm', import.meta.url)));
assert.deepEqual(WebAssembly.Module.imports(module), [{ module: 'birdcage_v1', name: 'call_tool', kind: 'function' }]);
assert.deepEqual(WebAssembly.Module.exports(module).map(x => x.name).sort(), ['input_ptr', 'memory', 'run']);

const encoder = new TextEncoder();
const decoder = new TextDecoder('utf-8', { fatal: true });
const calls = [];
let reply = { text: 'a long hosted reply containing 雪' };
const { exports: wasm } = new WebAssembly.Instance(module, {
    birdcage_v1: {
        call_tool(ptr, len, dst, cap) {
            assert.equal(cap, 16384);
            const memory = new Uint8Array(wasm.memory.buffer);
            calls.push(JSON.parse(decoder.decode(memory.subarray(ptr, ptr + len))));
            const bytes = encoder.encode(reply.text);
            memory.set(bytes, dst);
            return reply.err ? ~bytes.length : bytes.length;
        },
    },
});

function run(role, source) {
    const bytes = typeof source === 'string' ? encoder.encode(source) : source;
    if (bytes.length <= 16384) new Uint8Array(wasm.memory.buffer).set(bytes, wasm.input_ptr());
    const [err, len, ptr] = unpack(wasm.run(role, bytes.length));
    return { err, text: decoder.decode(new Uint8Array(wasm.memory.buffer, ptr, len)) };
}

function unpack(raw) {
    return [raw < 0n, Number((raw >> 32n) & 0x7fffffffn), Number(raw & 0xffffffffn)];
}

function ok(role, body, text) {
    assert.deepEqual(run(role, body), { err: false, text });
}

function err(role, body, text) {
    const result = run(role, body);
    assert.equal(result.err, true, JSON.stringify(result));
    assert.match(result.text, text);
}

ok(0, 'nums = [1, 2, 3]\ntexts = nums.map(|n| U64.to_str(n * 2))\nOk(Str.join_with(texts, ","))', '2,4,6');
assert.deepEqual(run(0, 'Err(NotReady)'), { err: true, text: 'NotReady' });
err(0, '_ = Tools.read!("must not run")?\nOk(42)', /type mismatch/i);
err(0, 'Ok(missing)', /missing/);
err(0, 'Ok(', /PARSE|SYNTAX|EXPECTED|UNFINISHED/i);
assert.deepEqual(run(0, 'crash "stop here"'), { err: true, text: 'stop here' });
const failedExpect = { err: true, text: 'expect failed' };
const afterExpect = run(0, 'expect 1 == 2\nTools.write!("note", "after")');
assert.deepEqual(calls.splice(0), [], 'a failed expect must not dispatch tools');
assert.deepEqual(afterExpect, failedExpect);
assert.deepEqual(run(0, 'expect 1 == 2\ncrash "after expect"'), failedExpect);
assert.deepEqual(run(0, `expect 1 == 2
var $i = 0
while $i < 2 {
    $i = $i + 1
    if $i == 1 { crash "entered loop after expect" } else { {} }
}
Ok("after loop")`), failedExpect);
err(0, 'Tools.read!(Str.join_with(List.repeat("雪", 6000), ""))', /Tool request too large/);
err(0, 'Ok(Str.join_with(List.repeat("雪", 6000), ""))', /Result exceeds 16384 bytes/);
err(2, 'Ok("no")', /role/);
err(0, new Uint8Array([0xff]), /UTF-8/);
err(0, new Uint8Array(16385), /16384/);
err(0, 'Tools.sessions_list!()', /sessions_list/);
err(1, 'Tools.read!("role forbidden")', /read/);
assert.deepEqual(calls.splice(0), []);

ok(0, `path = "workspace/雪 and \\"quote\\".txt"
content = "line 1\\nline 2"
expect 1 == 1
_ = Tools.write!(path, content)?
_ = Tools.edit!(path, "line 1", "new text")?
_ = Tools.bash!("printf demo")?
_ = Tools.send_summary!(content)?
Tools.read!(path)`, reply.text);
assert.deepEqual(calls.splice(0), [
    { v: 1, tool: 'write', path: 'workspace/雪 and "quote".txt', content: 'line 1\nline 2' },
    { v: 1, tool: 'edit', path: 'workspace/雪 and "quote".txt', oldText: 'line 1', newText: 'new text' },
    { v: 1, tool: 'bash', command: 'printf demo' },
    { v: 1, tool: 'send_summary', text: 'line 1\nline 2' },
    { v: 1, tool: 'read', path: 'workspace/雪 and "quote".txt' },
]);

ok(1, `_ = Tools.sessions_list!()?
_ = Tools.sessions_search!("look here")?
_ = Tools.sessions_read!("session-1", "cursor-2")?
_ = Tools.create_session!("start work")?
Tools.send_to_session!("session-1", "continue work")`, reply.text);
assert.deepEqual(calls.splice(0), [
    { v: 1, tool: 'sessions_list' },
    { v: 1, tool: 'sessions_search', query: 'look here' },
    { v: 1, tool: 'sessions_read', session_id: 'session-1', cursor: 'cursor-2' },
    { v: 1, tool: 'create_session', text: 'start work' },
    { v: 1, tool: 'send_to_session', session_id: 'session-1', text: 'continue work' },
]);

ok(0, `path = Tools.read!("seed")?
_ = Tools.read!(path)?
Tools.write!(path, path)`, reply.text);
assert.deepEqual(calls.splice(0), [
    { v: 1, tool: 'read', path: 'seed' },
    { v: 1, tool: 'read', path: reply.text },
    { v: 1, tool: 'write', path: reply.text, content: reply.text },
]);

reply = { err: true, text: 'missing long hosted reply containing 雪' };
err(0, 'text = Tools.read!("missing")?\nTools.send_summary!(text)', /missing long hosted reply containing 雪/);
assert.deepEqual(calls.splice(0), [{ v: 1, tool: 'read', path: 'missing' }]);
reply = { text: '' };
ok(1, 'Tools.sessions_list!()', '');
ok(0, 'Ok("works after errors and role switches")', 'works after errors and role switches');
console.log('interpreter smoke checks passed');
