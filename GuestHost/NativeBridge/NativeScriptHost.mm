// SPDX-License-Identifier: GPL-2.0-or-later
#import "NativeScriptHost.h"
#import <nativescript/NativeScript.h>

#include <exception>

namespace {
constexpr NSUInteger maxMessageBytes = 16 * 1024 * 1024;
constexpr uint64_t maxTicket = (UINT64_C(1) << 53) - 1;
__weak KernariumNativeScriptHost *activeHost;

NSString *json(id object) {
    if (!object || ![NSJSONSerialization isValidJSONObject:object]) return nil;
    NSData *data = [NSJSONSerialization dataWithJSONObject:object options:0 error:nil];
    return data ? [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding] : nil;
}

NSString *failure(NSString *name, NSString *message) {
    return json(@{@"error": @{@"name": name, @"message": message, @"stack": @""}});
}

NSDictionary *parse(NSString *value) {
    NSData *data = [value dataUsingEncoding:NSUTF8StringEncoding];
    if (!data || data.length > maxMessageBytes) return nil;
    id result = [NSJSONSerialization JSONObjectWithData:data options:0 error:nil];
    return [result isKindOfClass:NSDictionary.class] ? result : nil;
}
} // namespace

@implementation KernariumNativeScriptHost {
    NativeScript *_runtime;
    NSData *_metadata;
    id _observer;
    NSMutableDictionary<NSNumber *, KernariumBridgeCallback> *_contexts;
    NSMutableDictionary<NSNumber *, NSDictionary *> *_requests;
    uint64_t _nextContext;
    uint64_t _nextRequest;
}

- (instancetype)initWithResources:(NSURL *)directory error:(NSError **)error {
    NSAssert(NSThread.isMainThread, @"NativeScript belongs to the main thread");
    self = [super init];
    if (!self) return nil;
    NSString *problem = nil;
    if (activeHost) problem = @"A NativeScript host is already active";
    _metadata = [NSData dataWithContentsOfURL:[directory URLByAppendingPathComponent:@"metadata-arm64.bin"]];
    NSString *objects = [NSString stringWithContentsOfURL:[directory URLByAppendingPathComponent:@"objects.js"]
                                               encoding:NSUTF8StringEncoding error:nil];
    NSString *host = [NSString stringWithContentsOfURL:[directory URLByAppendingPathComponent:@"native-host.js"]
                                            encoding:NSUTF8StringEncoding error:nil];
    if (!_metadata.length || !objects || !host) problem = @"NativeScript bridge resources are incomplete";
    if (!problem) {
        _contexts = [NSMutableDictionary dictionary];
        _requests = [NSMutableDictionary dictionary];
        _nextContext = 1;
        _nextRequest = 1;
        Config *config = [Config new];
        config.BaseDir = directory.path;
        config.MetadataPtr = const_cast<void *>(_metadata.bytes);
        config.IsDebug = NO;
        config.LogToSystemConsole = YES;
        @try {
            try {
                _runtime = [[NativeScript alloc] initWithConfig:config];
                [_runtime runScriptString:objects runLoop:NO];
                [_runtime runScriptString:host runLoop:NO];
            } catch (...) {
                problem = @"NativeScript bridge initialization failed";
            }
        } @catch (NSException *exception) {
            problem = exception.reason ?: @"NativeScript bridge initialization failed";
        }
    }
    if (problem) {
        if (error) *error = [NSError errorWithDomain:@"KernariumNativeBridge" code:1
                                          userInfo:@{NSLocalizedDescriptionKey: problem}];
        return nil;
    }
    activeHost = self;
    __weak KernariumNativeScriptHost *weakSelf = self;
    _observer = [NSNotificationCenter.defaultCenter
        addObserverForName:@"Kernarium.NativeBridge.Message" object:nil queue:nil
        usingBlock:^(NSNotification *notification) {
            if (![notification.object isKindOfClass:NSString.class]) return;
            NSDictionary *message = parse(notification.object);
            if (!message) return;
            // Do not reenter V8 while its notification call is on the stack.
            dispatch_async(dispatch_get_main_queue(), ^{ [weakSelf receive:message]; });
        }];
    return self;
}

- (BOOL)send:(NSDictionary *)message {
    NSString *encoded = json(message);
    if (!encoded) return NO;
    @try {
        try {
            [_runtime runScriptString:[NSString stringWithFormat:@"KernariumNativeHost.dispatch(%@);", encoded]
                             runLoop:NO];
            return YES;
        } catch (...) {
            return NO;
        }
    } @catch (NSException *) {
        return NO;
    }
}

- (uint64_t)openContextWithCallback:(KernariumBridgeCallback)callback {
    NSAssert(NSThread.isMainThread, @"NativeScript belongs to the main thread");
    if (_nextContext > maxTicket) return 0;
    const uint64_t context = _nextContext++;
    _contexts[@(context)] = [callback copy];
    if (![self send:@{@"op": @"open", @"context": @(context)}]) {
        [_contexts removeObjectForKey:@(context)];
        return 0;
    }
    return context;
}

- (void)requestJSON:(NSString *)request context:(uint64_t)context reply:(KernariumBridgeReply)reply {
    NSAssert(NSThread.isMainThread, @"NativeScript belongs to the main thread");
    if (!_contexts[@(context)]) {
        reply(failure(@"ContextClosedError", @"The bridge context is closed"));
        return;
    }
    NSDictionary *payload = parse(request);
    if (!payload || _nextRequest > maxTicket) {
        reply(failure(@"ProtocolError", @"Invalid or oversized bridge request"));
        return;
    }
    const uint64_t ticket = _nextRequest++;
    _requests[@(ticket)] = @{@"context": @(context), @"reply": [reply copy]};
    if (![self send:@{@"op": @"request", @"context": @(context), @"id": @(ticket), @"payload": payload}]) {
        [_requests removeObjectForKey:@(ticket)];
        reply(failure(@"NativeRuntimeError", @"NativeScript execution failed"));
    }
}

- (void)receive:(NSDictionary *)message {
    NSNumber *context = message[@"context"];
    NSNumber *ticket = message[@"id"];
    if (![context isKindOfClass:NSNumber.class] || ![ticket isKindOfClass:NSNumber.class]) return;
    if ([message[@"type"] isEqual:@"reply"]) {
        NSDictionary *entry = _requests[ticket];
        if (![entry[@"context"] isEqual:context]) return;
        KernariumBridgeReply reply = entry[@"reply"];
        [_requests removeObjectForKey:ticket];
        reply(json(message[@"payload"]) ?: failure(@"ProtocolError", @"Invalid NativeScript reply"));
    } else if ([message[@"type"] isEqual:@"callback"]) {
        KernariumBridgeCallback callback = _contexts[context];
        if (!callback) return;
        NSString *arguments = json(message[@"args"]);
        NSNumber *identifier = message[@"callback"];
        if (!arguments || ![identifier isKindOfClass:NSNumber.class]) return;
        __weak KernariumNativeScriptHost *weakSelf = self;
        callback(identifier.unsignedLongLongValue, arguments, ^(NSString *response) {
            NSDictionary *payload = parse(response);
            if (!payload) payload = parse(failure(@"ProtocolError", @"Invalid guest callback reply"));
            dispatch_async(dispatch_get_main_queue(), ^{
                KernariumNativeScriptHost *owner = weakSelf;
                if (!owner || !owner->_contexts[context]) return;
                [owner send:@{@"op": @"callbackReply", @"context": context,
                              @"id": ticket, @"payload": payload}];
            });
        });
    }
}

- (void)closeContext:(uint64_t)context {
    NSAssert(NSThread.isMainThread, @"NativeScript belongs to the main thread");
    [_contexts removeObjectForKey:@(context)];
    [self send:@{@"op": @"close", @"context": @(context)}];
    for (NSNumber *ticket in _requests.allKeys) {
        NSDictionary *entry = _requests[ticket];
        if (![entry[@"context"] isEqual:@(context)]) continue;
        KernariumBridgeReply reply = entry[@"reply"];
        [_requests removeObjectForKey:ticket];
        reply(failure(@"ContextClosedError", @"The bridge context is closed"));
    }
}

- (void)dealloc {
    if (_observer) [NSNotificationCenter.defaultCenter removeObserver:_observer];
    if (_runtime) [_runtime shutdownRuntime];
}
@end
