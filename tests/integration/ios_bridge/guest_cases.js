// SPDX-License-Identifier: GPL-2.0-or-later
(function (root) {
  'use strict';
  const check = (condition, message) => { if (!condition) throw new Error(message); };
  async function rejects(action, expected) {
    try { await action(); } catch (error) {
      check(expected(error), `Unexpected error: ${error.stack}`);
      return;
    }
    throw new Error('The operation should have failed');
  }
  async function run(connect, fixture) {
    const ios = await connect();
    const other = await connect();
    try {
      const object = await ios.createFile(fixture);
      check(object === await object.same(), 'Reference identity was lost');
      check(object.then === undefined, 'Remote references became thenable');
      check(await object.$get('value') === 7, 'Constructor/property result');
      await object.$set('value', 12);
      check(await object.$get('value') === 12, 'Property mutation result');
      await object.$set('value', 7);
      for (const value of [null, undefined, true, false, 0, -0, NaN, Infinity, -Infinity,
        2n ** 80n, 'Календарь 📅\u0000' + 'é'.repeat(100000)]) {
        check(Object.is(await object.echo(value), value), 'Primitive value changed');
      }
      const date = await object.nativeDate();
      check(await date.$get('timeIntervalSince1970') === 42, 'Real Foundation object');
      check(await object.echo(date) === date, 'Reference argument lost identity');
      const records = await object.records();
      const snapshot = await ios.copy(records);
      check(snapshot[0].title === 'Календарь 📅' && snapshot[0].start === 42 &&
        Object.hasOwn(snapshot[0], 'optional') && snapshot[0].optional === undefined,
      'Snapshot lost record values');
      await rejects(() => ios.copy(date), error => error.name === 'CopyError');
      const cycle = await object.cycle();
      await rejects(() => ios.copy(cycle), error => error.name === 'CopyError');
      await rejects(() => object.$get('broken'), error => error.name === 'RangeError' &&
        error.remoteStack.includes('bridge-module.js') && error.localStack);
      await rejects(() => object.fail(), error => error.name === 'TypeError' &&
        error.cause.message === 'inner' && error.remoteStack.includes('bridge-module.js'));
      await rejects(() => object.nativeError(), error => error.domain === 'BridgeFixture' && error.code === '7');
      check(await object.callback(async value => object.echo(value * 2)) === 15,
        'Reentrant asynchronous callback failed');
      await rejects(() => object.callback(() => { throw new RangeError('guest failure'); }),
        error => error.name === 'RangeError' && error.message === 'guest failure' &&
          error.remoteStack.includes('guest_cases.js'));
      // The first reply waits on a guest callback while a later request
      // finishes. Each Promise must receive its own result.
      let entered;
      let release;
      const started = new Promise(resolve => { entered = resolve; });
      const gate = new Promise(resolve => { release = resolve; });
      const first = object.callback(async () => { entered(); await gate; return 20; });
      await started;
      check(await object.echo('second') === 'second', 'Concurrent reply mismatch');
      release();
      check(await first === 21, 'Earlier reply mismatch');
      const foreign = await other.createFile(fixture, [99]);
      await rejects(() => object.echo(foreign), error => /another bridge client/.test(error.message));
      await ios.release(date);
      await rejects(() => date.$get('description'), error => /released/.test(error.message));
      const pending = object.pending();
      // Attach rejection handling before close rejects the pending operation.
      const closed = rejects(() => pending, error => /closed/.test(error.message));
      ios.close();
      await closed;
      check(await foreign.$get('value') === 99, 'Closing one client affected another');
      await rejects(() => object.echo('late'), error => /released|closed/.test(error.message));
    } finally {
      ios.close();
      other.close();
    }
  }
  async function disconnect(connect, fixture, ready) {
    const ios = await connect();
    try {
      const object = await ios.createFile(fixture);
      const pending = object.pending();
      const rejected = rejects(() => pending, error => /disconnect|closed/i.test(error.message));
      await object.echo('The pending call was dispatched');
      ready();
      await rejected;
      await rejects(() => object.echo('late'), error => /released|closed/.test(error.message));
    } finally { ios.close(); }
  }
  async function calendar(connect, source, specification) {
    const ios = await connect();
    try {
      const object = await ios.createFile(source);
      await rejects(() => object.events(0, 0), error => error.name === 'RangeError');
      await rejects(() => object.day(2030, 2, 31), error => error.name === 'RangeError');
      const zone = await object.timeZone();
      check(new Intl.DateTimeFormat('en-US', { timeZone: zone }).resolvedOptions().timeZone === 'UTC',
        `The fixture timezone was not applied: ${zone}`);
      const remote = await object.day(2030, 1, 1);
      const snapshot = await ios.copy(remote);
      await ios.release(remote);
      const events = snapshot.filter(event => event.calendar === 'Kernarium Fixture');
      check(events.length === specification.events.length, 'EventKit fixture event count');
      for (let index = 0; index < events.length; index++) {
        check(typeof events[index].id === 'string' && events[index].id.length > 0, 'EventKit identifier');
        for (const [key, value] of Object.entries(specification.events[index])) {
          check(Object.is(events[index][key], value), `EventKit ${key}: ${events[index][key]}`);
        }
      }
    } finally { ios.close(); }
  }
  const api = { run, disconnect, calendar };
  if (typeof module !== 'undefined' && module.exports) module.exports = api;
  else root.KernariumBridgeCases = api;
})(globalThis);
