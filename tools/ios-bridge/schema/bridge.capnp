# SPDX-License-Identifier: GPL-2.0-or-later
@0xfd6a0d09b0b23262;

using Cxx = import "/capnp/c++.capnp";
$Cxx.namespace("kernarium::bridge::wire");
$Cxx.allowCancellation;

# The generic JavaScript value envelope is UTF-8 JSON. Capabilities own the
# session and callback channel; no application class adds a wire schema.
interface Callback {
  invoke @0 (callback :UInt64, arguments :Text) -> (reply :Text);
}

interface Context {
  exchange @0 (request :Text) -> (reply :Text);
  close @1 ();
}

interface Host {
  open @0 (callbacks :Callback) -> (context :Context);
}

# The Apple host initiates the vsock connection to the guest and hands its
# host capability to this bootstrap before guest applications open contexts.
interface Guest {
  attach @0 (host :Host, version :UInt32) -> ();
}
