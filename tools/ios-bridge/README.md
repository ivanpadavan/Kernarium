<!-- SPDX-License-Identifier: GPL-2.0-or-later -->

# iOS bridge

The bridge's JavaScript object layer runs on the host. A client creates
CommonJS module instances, calls their methods, reads and writes properties,
and receives asynchronous results. Module dependencies must be bundled before
loading; a module key identifies immutable source within one context.

Results use primitives by value and objects by reference. `copy` snapshots
plain records and arrays without invoking accessors. Arguments accept plain
data, existing remote references and callbacks. Errors retain their remote
stack, cause and native error fields. Closing a client rejects its pending
calls and invalidates its references. References cannot cross client contexts;
application objects own any explicit native resource cleanup.

`runtime/objects.js` and `runtime/client.js` have no Node-specific dependencies.
They expose globals when loaded as scripts and CommonJS exports when required.
The host-only protocol checks cross a serialization boundary and exercise
identity, asynchronous results, callbacks, snapshots and failure delivery.
They are registered as `ios-bridge-objects` when Node.js is available in
the [tooling workflow](../../docs/testing.md).

The [native adapter](../../GuestHost/NativeBridge/README.md) embeds the pinned
NativeScript runtime and SDK metadata. `schema/bridge.capnp` owns the host/guest
RPC contract. The iOS host initiates a vsock connection to `guest/agent.py`,
which publishes the service on the Linux user's session D-Bus. Each SDK client
owns a context and callback endpoint; the agent binds both to its authenticated
unique bus name. Application exit, explicit close and host disconnect release
the context. Cap'n Proto and D-Bus own message framing and reply correlation.

`guest/node.cjs` and `guest/gjs.js` expose `connect`, then the shared client's
operations and `createFile` for loading a bundled CommonJS class. The Node
adapter consumes the private locked npm inputs; GJS uses GIO's D-Bus support.
The agent requires the pinned pycapnp wheel and Debian's `python3-dbus-fast`.
The agent and the Apple application must run as one trusted native API domain;
uploaded modules execute with the application's native permissions.

`install-guest.py` installs the framework and its authenticated Python/Node
closure into a fresh Debian 13 arm64 producer root without network access.
It also installs the user service; the image producer enables that service in
the single guest user session that owns the host's vsock link. GJS, Python,
`python3-dbus-fast` and the session bus come from the guest's Debian packages.

The Simulator interoperability probe runs both guest SDKs in Debian against
real Foundation objects through the production RPC adapters. Its test-only TCP
socket replaces vsock; it does not qualify UML boot or the device IPA. See the
[testing contract](../../docs/testing.md) and
[framework plan](../../research/native-ios-bridge.md).
