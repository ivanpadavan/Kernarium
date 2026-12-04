// SPDX-License-Identifier: GPL-2.0-or-later
import Gio from 'gi://Gio';
import GLib from 'gi://GLib';
import '../runtime/client.js';
import '../runtime/objects.js';

const NAME = 'org.kernarium.IOSBridge';
const ROOT = '/org/kernarium/IOSBridge';
const CALLBACK = `<node><interface name="${NAME}.Callback">
  <method name="Invoke"><arg type="t" direction="in"/><arg type="s" direction="in"/>
    <arg type="s" direction="out"/></method></interface></node>`;
Gio._promisify(Gio.DBusConnection.prototype, 'call', 'call_finish');
Gio._promisify(Gio.File.prototype, 'load_contents_async', 'load_contents_finish');

export async function connect() {
  const bus = Gio.DBus.session;
  const callbackPath = ROOT + '/callbacks/' + GLib.uuid_string_random().replaceAll('-', '');
  const cancellable = new Gio.Cancellable();
  let client;
  let context;
  let exported;
  let signal;
  let watch;
  let finished = false;
  const call = (destination, path, iface, member, parameters, type, cancel = cancellable) =>
    bus.call(destination, path, iface, member, parameters, new GLib.VariantType(type),
      Gio.DBusCallFlags.NONE, 125000, cancel);
  const finish = error => {
    if (finished) return;
    finished = true;
    client?.close(error);
    cancellable.cancel();
    if (signal) bus.signal_unsubscribe(signal);
    if (watch) Gio.bus_unwatch_name(watch);
    exported?.unexport();
  };
  try {
    const [owner] = (await call('org.freedesktop.DBus', '/org/freedesktop/DBus',
      'org.freedesktop.DBus', 'GetNameOwner', new GLib.Variant('(s)', [NAME]), '(s)')).deepUnpack();
    exported = Gio.DBusExportedObject.wrapJSObject(CALLBACK, {
      async InvokeAsync([id, argumentsJSON], invocation) {
        if (invocation.get_sender() !== owner) {
          invocation.return_dbus_error(NAME + '.AccessDenied', 'Callback belongs to the bridge agent');
          return;
        }
        let reply;
        try {
          reply = { result: await client.callback(id, JSON.parse(argumentsJSON)) };
        } catch (error) { reply = { error: globalThis.KernariumBridgeObjects.failure(error) }; }
        invocation.return_value(new GLib.Variant('(s)', [JSON.stringify(reply)]));
      },
    });
    exported.export(bus, callbackPath);
    [context] = (await call(owner, ROOT, NAME, 'Open', new GLib.Variant('(o)', [callbackPath]), '(o)')).deepUnpack();
    client = globalThis.KernariumBridgeClient.createClient({
      async request(message) {
        const [reply] = (await call(owner, context, NAME + '.Context', 'Exchange',
          new GLib.Variant('(s)', [JSON.stringify(message)]), '(s)')).deepUnpack();
        return JSON.parse(reply);
      },
      close() {
        // Use a fresh call: cancellation of pending requests must not cancel
        // the context's own cleanup. GJS shares its session-bus connection.
        if (finished) return;
        call(owner, context, NAME + '.Context', 'Close', null, '()', null).catch(() => {});
        finish();
      },
    });
    signal = bus.signal_subscribe(owner, NAME + '.Context', 'Closed', context, null,
      Gio.DBusSignalFlags.NONE, (_bus, _sender, _path, _iface, _member, parameters) => {
        finish(new Error(parameters.deepUnpack()[0]));
      });
    watch = Gio.bus_watch_name_on_connection(bus, owner, Gio.BusNameWatcherFlags.NONE,
      null, () => finish(new Error('The iOS bridge agent disconnected')));
    return Object.assign(client, {
      async createFile(path, args = [], exportName = '') {
        const [contents] = await Gio.File.new_for_path(path).load_contents_async(cancellable);
        const source = new TextDecoder().decode(contents);
        const key = GLib.compute_checksum_for_string(GLib.ChecksumType.SHA256, source, -1);
        return client.create(key, source, args, exportName);
      },
    });
  } catch (error) {
    finish(error);
    throw error;
  }
}
