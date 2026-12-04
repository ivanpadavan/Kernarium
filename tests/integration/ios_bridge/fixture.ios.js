// SPDX-License-Identifier: GPL-2.0-or-later
module.exports = class Counter {
  constructor(value = 7) { this.value = value; }
  same() { return this; }
  echo(value) { return value; }
  nativeDate() { return NSDate.dateWithTimeIntervalSince1970(42); }
  records() { return [{ title: 'Календарь 📅', start: 42, optional: undefined }]; }
  async callback(fn) { return (await fn(this.value)) + 1; }
  nativeError() { throw NSError.errorWithDomainCodeUserInfo('BridgeFixture', 7, null); }
  fail() { throw new TypeError('outer', { cause: new Error('inner') }); }
  get broken() { throw new RangeError('getter failed'); }
  cycle() { const value = {}; value.self = value; return value; }
  pending() { return new Promise(() => {}); }
};
