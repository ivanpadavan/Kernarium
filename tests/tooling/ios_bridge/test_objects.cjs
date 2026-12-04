// SPDX-License-Identifier: GPL-2.0-or-later
const assert = require("node:assert/strict");
const { test } = require("node:test");
const { createRuntime } = require("../../../tools/ios-bridge/runtime/objects.js");
const { createClient } = require("../../../tools/ios-bridge/runtime/client.js");

const source = `module.exports = class Counter {
  constructor(value = 0) { this.value = value; this.items = [{ title: 'Meeting' }]; }
  add(value) { this.value += value; return this.value; }
  async delayed(value) { await Promise.resolve(); return this.add(value); }
  same() { return this; }
  echo(value) { return value; }
  getItems() { return this.items; }
  async callBack(fn) { return (await fn(this.value)) + 1; }
  fail() { throw new TypeError('outer', { cause: new Error('inner') }); }
  async reject() { throw new Error('async failure'); }
  nativeError() { throw { domain: 'Fixture', code: 7, localizedDescription: 'native failure' }; }
  cyclic() { const value = {}; value.self = value; return value; }
  accessor(array) {
    const value = array ? [] : {};
    Object.defineProperty(value, array ? '0' : 'title', {
      enumerable: true, get: () => { this.value++; return 'unexpected'; }
    });
    return value;
  }
}`;

function connection() {
  let client;
  const runtime = createRuntime({ callback: (id, args) => client.callback(id, args) });
  client = createClient({
    // Both endpoints cross a serialization boundary, even in host-only tests.
    request: async request => JSON.parse(JSON.stringify(
      await runtime.receive(JSON.parse(JSON.stringify(request)))
    )),
    close: () => runtime.close(),
  });
  return { client, runtime };
}

test("construct, await, property access, receiver and reference identity", async () => {
  const { client } = connection();
  try {
    const counter = await client.create("counter", source, [3]);
    assert.equal(await counter.add(2), 5);
    assert.equal(await counter.delayed(4), 9);
    assert.equal(await counter.$get("value"), 9);
    await counter.$set("value", 12);
    assert.equal(await counter.same(), counter);
    assert.equal(await counter.add(1), 13);
    assert.equal(counter.then, undefined);
    assert.throws(() => { counter.value = 2; }, /\$set/);
  } finally { client.close(); }
});

test("all primitive results survive transport without precision or sign loss", async () => {
  const { client } = connection();
  try {
    const counter = await client.create("counter", source);
    for (const value of [undefined, null, false, true, "hello", 4.25, -0, NaN, Infinity, -Infinity, 2n ** 80n]) {
      assert.ok(Object.is(await counter.echo(value), value));
    }
  } finally { client.close(); }
});

test("arrays remain references and explicit copy produces independent data", async () => {
  const { client } = connection();
  try {
    const counter = await client.create("counter", source);
    const items = await counter.getItems();
    assert.equal(await items.$get("length"), 1);
    const event = await items.at(0);
    assert.equal(await event.$get("title"), "Meeting");
    const data = await client.copy(items);
    assert.deepEqual(data, [{ title: "Meeting" }]);
    data[0].title = "Local";
    assert.equal(await event.$get("title"), "Meeting");
    await assert.rejects(client.copy(await counter.cyclic()), { name: "CopyError" });
    await assert.rejects(client.copy(counter), { name: "CopyError" });
    for (const array of [false, true]) {
      await assert.rejects(client.copy(await counter.accessor(array)), { name: "CopyError" });
    }
    assert.equal(await counter.$get("value"), 0);
  } finally { client.close(); }
});

test("references from another client cannot become plain argument data", async () => {
  const first = connection().client;
  const second = connection().client;
  try {
    const one = await first.create("counter", source);
    const two = await second.create("counter", source);
    await assert.rejects(one.echo(two), /another bridge client/);
    await assert.rejects(one.echo({ nested: two }), /another bridge client/);
    assert.equal(await one.add(1), 1);
  } finally { first.close(); second.close(); }
});

test("exceptions preserve both stacks, causes and native error fields", async () => {
  const { client } = connection();
  try {
    const counter = await client.create("counter", source);
    await assert.rejects(counter.fail(), error => {
      assert.equal(error.name, "TypeError");
      assert.equal(error.message, "outer");
      assert.equal(error.cause.message, "inner");
      assert.match(error.remoteStack, /bridge-module.js/);
      assert.match(error.localStack, /test_objects.cjs/);
      return true;
    });
    await assert.rejects(counter.reject(), /async failure/);
    await assert.rejects(counter.nativeError(), error => {
      assert.equal(error.domain, "Fixture");
      assert.equal(error.code, "7");
      assert.equal(error.message, "native failure");
      return true;
    });
    assert.equal(await counter.add(1), 1);
  } finally { client.close(); }
});

test("callbacks, reference arguments and module cache", async () => {
  const { client } = connection();
  try {
    const counter = await client.create("counter", source, [7]);
    assert.equal(await counter.callBack(async value => value * 2), 15);
    assert.equal(await counter.echo(counter), counter);
    const other = await client.create("counter", source);
    assert.notEqual(other, counter);
    await assert.rejects(client.create("counter", source + "\n"), { name: "ModuleVersionError" });
    await assert.rejects(counter.callBack(() => { throw new Error("guest callback failed"); }), /guest callback failed/);
  } finally { client.close(); }
});

test("release and disconnection invalidate references and pending results", async () => {
  const { client, runtime } = connection();
  const counter = await client.create("counter", source);
  await client.release(counter);
  await assert.rejects(counter.add(1), /released/);
  const other = await client.create("counter", source);
  const pending = other.delayed(1);
  runtime.close();
  await assert.rejects(pending, { name: "ContextClosedError" });
  client.close();
  await assert.rejects(other.add(1), /released/);
  await assert.rejects(client.create("counter", source), /closed/);
});

test("concurrent loads evaluate once and a failed load can be retried", async () => {
  let evaluations = 0;
  const runtime = createRuntime({ evaluate: async (code, module) => {
    evaluations++;
    await Promise.resolve();
    if (evaluations === 1) throw new Error("loader failed");
    module.exports = class {};
  } });
  const request = { op: "load", key: "fixture", source: "fixture" };
  try {
    const failed = await Promise.all([runtime.receive(request), runtime.receive(request)]);
    assert.equal(evaluations, 1);
    assert.equal(failed[0].error.message, "loader failed");
    assert.equal(failed[1].error.message, "loader failed");
    const loaded = await Promise.all([runtime.receive(request), runtime.receive(request)]);
    assert.equal(evaluations, 2);
    assert.deepEqual(loaded[0].result, loaded[1].result);
  } finally { runtime.close(); }
});

test("closing the client rejects an unanswered call and ignores a late reply", async () => {
  const runtime = createRuntime();
  let answer;
  let hold = false;
  const client = createClient({ request: request => hold
    ? new Promise(resolve => { answer = resolve; })
    : runtime.receive(request) });
  try {
    const counter = await client.create("counter", source);
    hold = true;
    const pending = counter.add(1);
    await Promise.resolve();
    assert.equal(typeof answer, "function");
    const disconnected = new Error("The transport disconnected");
    client.close(disconnected);
    await assert.rejects(pending, error => error === disconnected);
    answer({ result: { kind: "reference", id: 100, callable: false } });
    await assert.rejects(counter.add(2), /released/);
    await assert.rejects(client.create("other", source), /closed/);
  } finally { client.close(); runtime.close(); }
});
