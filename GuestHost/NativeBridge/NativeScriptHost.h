// SPDX-License-Identifier: GPL-2.0-or-later
#pragma once

#import <Foundation/Foundation.h>
#include <stdint.h>

NS_ASSUME_NONNULL_BEGIN

typedef void (^KernariumBridgeReply)(NSString *json);
typedef void (^KernariumBridgeCallback)(uint64_t callback, NSString *argumentsJSON,
                                       KernariumBridgeReply completion);

// One host per process. Creation and all public operations belong to the main
// thread, as do the native APIs that the JavaScript modules may use. Callbacks
// may complete on any thread. Resources contain objects.js, native-host.js and
// the pinned runtime's metadata-arm64.bin.
@interface KernariumNativeScriptHost : NSObject
- (nullable instancetype)initWithResources:(NSURL *)directory error:(NSError **)error;
- (uint64_t)openContextWithCallback:(KernariumBridgeCallback)callback;
- (void)requestJSON:(NSString *)request context:(uint64_t)context
             reply:(KernariumBridgeReply)reply;
- (void)closeContext:(uint64_t)context;
- (instancetype)init NS_UNAVAILABLE;
+ (instancetype)new NS_UNAVAILABLE;
@end

NS_ASSUME_NONNULL_END
