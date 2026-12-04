// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#import <Foundation/Foundation.h>

@class KernariumNativeScriptHost;

NS_ASSUME_NONNULL_BEGIN

// Consumes a connected stream descriptor, normally returned by the guest's
// vsock connector. RPC runs off the main thread; native operations and the
// disconnection completion run on it. close is idempotent and never waits on
// the main thread for an RPC or a native callback to finish.
@interface KernariumBridgeConnection : NSObject
- (instancetype)initWithHost:(KernariumNativeScriptHost *)host
             connectedSocket:(int)descriptor
                disconnected:(void (^)(NSError * _Nullable))completion;
- (void)close;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

NS_ASSUME_NONNULL_END
