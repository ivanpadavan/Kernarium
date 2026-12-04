// SPDX-License-Identifier: GPL-2.0-or-later
'use strict';
const { connect } = require(process.env.KERNARIUM_BRIDGE_TEST_PREFIX + '/guest/node.cjs');
const cases = require('./guest_cases.js');
const action = process.argv[3] === '--disconnect' ? cases.disconnect : cases.run;
async function main() {
  await action(connect, process.argv[2], () => console.log('IOS_BRIDGE_DISCONNECT_READY'));
  if (action === cases.run) {
    await cases.calendar(connect, process.env.KERNARIUM_BRIDGE_TEST_PREFIX + '/examples/calendar/calendar.ios.js',
      JSON.parse(require('node:fs').readFileSync(process.env.KERNARIUM_CALENDAR_FIXTURE, 'utf8')));
  }
}
main().then(() => console.log('IOS_BRIDGE_NODE_OK'), error => {
  console.error(error);
  process.exitCode = 1;
});
