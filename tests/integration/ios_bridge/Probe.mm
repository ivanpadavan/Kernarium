// SPDX-License-Identifier: GPL-2.0-or-later
#import "NativeScriptHost.h"
#import "BridgeConnection.h"
#import "CalendarFixture.h"
#import <UIKit/UIKit.h>
#include <arpa/inet.h>
#include <cstdio>
#include <cstdlib>
#include <sys/socket.h>
#include <unistd.h>

namespace {
NSString *encode(id value) {
    NSData *data = [NSJSONSerialization dataWithJSONObject:value options:0 error:nil];
    return [[NSString alloc] initWithData:data encoding:NSUTF8StringEncoding];
}
id decode(NSString *value) {
    return [NSJSONSerialization JSONObjectWithData:[value dataUsingEncoding:NSUTF8StringEncoding]
                                         options:0 error:nil];
}
NSDictionary *number(NSString *value) { return @{@"kind": @"number", @"value": value}; }
NSDictionary *reference(NSNumber *identifier, BOOL callable = NO) {
    return @{@"kind": @"reference", @"id": identifier, @"callable": @(callable)};
}
NSDictionary *call(NSString *member, NSArray *args = @[]) {
    return @{@"op": @"call", @"target": @2, @"member": member, @"args": args};
}
void fail(NSString *message) {
    std::fprintf(stderr, "IOS_BRIDGE_NATIVE_FAILED: %s\n", message.UTF8String);
    std::exit(1);
}
} // namespace

@interface KernariumBridgeProbeScene : UIResponder <UIWindowSceneDelegate>
@property(nonatomic, strong) UIWindow *window;
@end
@implementation KernariumBridgeProbeScene
- (void)scene:(UIScene *)scene willConnectToSession:(UISceneSession *)session
      options:(UISceneConnectionOptions *)options {
    (void)session;
    (void)options;
    self.window = [[UIWindow alloc] initWithWindowScene:(UIWindowScene *)scene];
    self.window.rootViewController = [UIViewController new];
    self.window.rootViewController.view.backgroundColor = UIColor.systemBackgroundColor;
    [self.window makeKeyAndVisible];
}
@end

@interface ProbeHost : KernariumNativeScriptHost
@property(nonatomic, readonly) NSUInteger activeContexts;
@end
@implementation ProbeHost {
    NSMutableSet<NSNumber *> *_contexts;
}
- (uint64_t)openContextWithCallback:(KernariumBridgeCallback)callback {
    uint64_t identifier = [super openContextWithCallback:callback];
    if (!_contexts) _contexts = [NSMutableSet new];
    if (identifier) [_contexts addObject:@(identifier)];
    return identifier;
}
- (void)closeContext:(uint64_t)identifier {
    [super closeContext:identifier];
    [_contexts removeObject:@(identifier)];
}
- (NSUInteger)activeContexts { return _contexts.count; }
@end

@interface KernariumBridgeProbe : UIResponder <UIApplicationDelegate>
@end
@implementation KernariumBridgeProbe {
    ProbeHost *_host;
    KernariumBridgeConnection *_connection;
    KernariumCalendarFixture *_calendarFixture;
    NSArray<NSDictionary *> *_cases;
    uint64_t _context;
}

- (BOOL)application:(UIApplication *)application didFinishLaunchingWithOptions:(NSDictionary *)options {
    std::fprintf(stderr, "IOS_BRIDGE_PROBE_START\n");
    (void)application;
    (void)options;
    NSError *error = nil;
    NSURL *resources = [NSBundle.mainBundle.resourceURL URLByAppendingPathComponent:@"bridge"];
    KernariumNativeScriptHost *missing = [[KernariumNativeScriptHost alloc]
        initWithResources:[resources URLByAppendingPathComponent:@"missing"] error:&error];
    if (missing || !error) fail(@"Missing resources did not fail cleanly");
    _host = [[ProbeHost alloc] initWithResources:resources error:&error];
    if (!_host) fail(error.localizedDescription);
    KernariumNativeScriptHost *duplicate = [[KernariumNativeScriptHost alloc]
        initWithResources:resources error:&error];
    if (duplicate) fail(@"A second NativeScript host was accepted");
    NSArray<NSString *> *arguments = NSProcessInfo.processInfo.arguments;
    NSUInteger rpc = [arguments indexOfObject:@"--rpc-port"];
    if (rpc != NSNotFound) {
        if (rpc + 1 >= arguments.count) fail(@"Missing test RPC port");
        const NSInteger port = arguments[rpc + 1].integerValue;
        if (port <= 0 || port > 65535) fail(@"Invalid test RPC port");
        _calendarFixture = [KernariumCalendarFixture new];
        if (![_calendarFixture prepare:[resources URLByAppendingPathComponent:@"calendar-fixture.json"] error:&error])
            fail(error.localizedDescription);
        // Only this test fixture uses TCP. Production consumes the runtime's
        // connected vsock descriptor through the same connection adapter.
        dispatch_async(dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            int descriptor = ::socket(AF_INET, SOCK_STREAM, 0);
            if (descriptor < 0) fail(@"Could not create fixture socket");
            timeval bound{10, 0};
            ::setsockopt(descriptor, SOL_SOCKET, SO_SNDTIMEO, &bound, sizeof(bound));
            sockaddr_in address{};
            address.sin_family = AF_INET;
            address.sin_port = htons(static_cast<uint16_t>(port));
            address.sin_addr.s_addr = htonl(INADDR_LOOPBACK);
            if (::connect(descriptor, reinterpret_cast<sockaddr *>(&address), sizeof(address)))
                fail(@"Could not connect to Linux RPC fixture");
            dispatch_async(dispatch_get_main_queue(), ^{
                _connection = [[KernariumBridgeConnection alloc] initWithHost:_host
                    connectedSocket:descriptor disconnected:^(NSError *failure) {
                        if (failure) fail(failure.localizedDescription);
                        dispatch_async(dispatch_get_main_queue(), ^{
                            if (_host.activeContexts) fail(@"Native contexts survived the RPC disconnect");
                            NSError *error = nil;
                            if (![_calendarFixture remove:&error]) fail(error.localizedDescription);
                            std::puts("IOS_BRIDGE_RPC_OK");
                            std::fflush(stdout);
                            std::exit(0);
                        });
                    }];
            });
        });
        return YES;
    }
    _context = [_host openContextWithCallback:^(uint64_t callback, NSString *args,
                                               KernariumBridgeReply completion) {
        if (![decode(args) isEqual:@[number(@"7")]]) fail(@"Wrong callback arguments");
        if (callback == 1) completion(encode(@{@"result": number(@"14")}));
        else if (callback == 2) completion(encode(@{@"error": @{
            @"name": @"RangeError", @"message": @"guest callback failed", @"stack": @"guest-stack"}}));
        else fail(@"Wrong callback identifier");
    }];
    if (!_context) fail(@"Could not open a bridge context");
    NSString *source = @"module.exports = class Counter {"
        " constructor() { this.value = 7; }"
        " nativeDate() { return NSDate.dateWithTimeIntervalSince1970(42); }"
        " same() { return this; }"
        " echo(value) { return value; }"
        " async callback(fn) { return (await fn(this.value)) + 1; }"
        " nativeError() { throw NSError.errorWithDomainCodeUserInfo('BridgeFixture', 7, null); }"
        " fail() { throw new TypeError('outer', { cause: new Error('inner') }); }"
        " records() { return [{ title: 'Meeting' }]; }"
        " pending() { return new Promise(() => {}); }"
        "}";
    _cases = @[
        @{@"request": @{@"op": @"load", @"key": @"counter", @"source": source},
          @"result": reference(@1, YES)},
        @{@"request": @{@"op": @"construct", @"target": @1}, @"result": reference(@2)},
        @{@"request": call(@"nativeDate"), @"result": reference(@3)},
        @{@"request": @{@"op": @"get", @"target": @3, @"member": @"timeIntervalSince1970"},
          @"result": number(@"42")},
        @{@"request": call(@"same"), @"result": reference(@2)},
        @{@"request": call(@"echo", @[@{@"kind": @"reference", @"id": @3}]), @"result": reference(@3)},
        @{@"request": call(@"callback", @[@{@"kind": @"callback", @"id": @1}]),
          @"result": number(@"15")},
        @{@"request": call(@"nativeError"), @"domain": @"BridgeFixture", @"code": @"7"},
        @{@"request": call(@"callback", @[@{@"kind": @"callback", @"id": @2}]),
          @"error": @"RangeError", @"stackContains": @"guest-stack"},
        @{@"request": call(@"fail"), @"error": @"TypeError", @"cause": @"inner",
          @"stackContains": @"bridge-module.js"},
        @{@"request": call(@"records"), @"result": reference(@4)},
        @{@"request": @{@"op": @"copy", @"target": @4}, @"result": @{
            @"kind": @"array", @"values": @[@{@"kind": @"record", @"entries": @[
                @[@"title", @{@"kind": @"string", @"value": @"Meeting"}]]}]}},
        @{@"request": @{@"op": @"release", @"target": @3}, @"result": @{@"kind": @"undefined"}},
        @{@"request": @{@"op": @"get", @"target": @3, @"member": @"description"},
          @"error": @"ObjectDisposedError"},
    ];
    NSMutableArray *cases = [_cases mutableCopy];
    NSArray *values = @[@{@"kind": @"null"}, @{@"kind": @"undefined"},
        @{@"kind": @"boolean", @"value": @YES}, @{@"kind": @"string", @"value": @"Календарь 📅"},
        number(@"-0"), number(@"NaN"), number(@"Infinity"), number(@"-Infinity"),
        @{@"kind": @"bigint", @"value": @"1208925819614629174706176"}];
    for (NSDictionary *value in values) [cases addObject:@{@"request": call(@"echo", @[value]), @"result": value}];
    _cases = cases;
    dispatch_async(dispatch_get_main_queue(), ^{ [self step:0]; });
    return YES;
}

- (void)step:(NSUInteger)index {
    std::fprintf(stderr, "IOS_BRIDGE_NATIVE_STEP %lu\n", (unsigned long)index);
    if (index == _cases.count) {
        [_host requestJSON:encode(call(@"pending")) context:_context reply:^(NSString *reply) {
            if (![decode(reply)[@"error"][@"name"] isEqual:@"ContextClosedError"])
                fail(@"A pending request survived context closure");
            std::puts("IOS_BRIDGE_NATIVE_OK");
            std::fflush(stdout);
            std::exit(0);
        }];
        [_host closeContext:_context];
        return;
    }
    NSDictionary *spec = _cases[index];
    [_host requestJSON:encode(spec[@"request"]) context:_context reply:^(NSString *text) {
        NSDictionary *reply = decode(text);
        if (spec[@"result"] && ![reply[@"result"] isEqual:spec[@"result"]])
            fail([NSString stringWithFormat:@"Step %lu: %@", (unsigned long)index, text]);
        NSDictionary *error = reply[@"error"];
        if (spec[@"error"] && ![error[@"name"] isEqual:spec[@"error"]]) fail(text);
        if (spec[@"cause"] && ![error[@"cause"][@"message"] isEqual:spec[@"cause"]]) fail(text);
        if (spec[@"stackContains"] && ![error[@"stack"] containsString:spec[@"stackContains"]]) fail(text);
        if (spec[@"domain"] && (![error[@"domain"] isEqual:spec[@"domain"]] ||
                               ![error[@"code"] isEqual:spec[@"code"]])) fail(text);
        [self step:index + 1];
    }];
}
@end

int main(int argc, char **argv) {
    @autoreleasepool {
        return UIApplicationMain(argc, argv, nil, NSStringFromClass(KernariumBridgeProbe.class));
    }
}
