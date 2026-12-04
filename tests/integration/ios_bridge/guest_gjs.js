// SPDX-License-Identifier: GPL-2.0-or-later
import GLib from 'gi://GLib';
import Gio from 'gi://Gio';
import './guest_cases.js';
const { connect } = await import(Gio.File.new_for_path(
  GLib.getenv('KERNARIUM_BRIDGE_TEST_PREFIX') + '/guest/gjs.js').get_uri());
const action = ARGV[1] === '--disconnect'
  ? globalThis.KernariumBridgeCases.disconnect : globalThis.KernariumBridgeCases.run;
await action(connect, ARGV[0], () => print('IOS_BRIDGE_DISCONNECT_READY'));
print('IOS_BRIDGE_GJS_OK');
