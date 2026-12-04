// SPDX-License-Identifier: GPL-2.0-or-later
#import "BridgeConnection.h"
#import "NativeScriptHost.h"

#include "bridge.capnp.h"
#include <capnp/rpc-twoparty.h>
#include <kj/async-io.h>
#include <kj/debug.h>

#include <atomic>
#include <functional>
#include <memory>
#include <mutex>
#include <sys/socket.h>
#include <thread>
#include <unordered_map>
#include <unistd.h>
#include <vector>

namespace {
namespace wire = kernarium::bridge::wire;
constexpr size_t maxMessageBytes = 16 * 1024 * 1024;

template <typename T> struct Answer {
    kj::Own<kj::CrossThreadPromiseFulfiller<T>> fulfiller;
};

NSString *text(capnp::Text::Reader value) {
    return [[NSString alloc] initWithBytes:value.begin() length:value.size()
                                  encoding:NSUTF8StringEncoding];
}

NSString *transportFailure(const kj::Exception &error) {
    NSString *message = [NSString stringWithUTF8String:error.getDescription().cStr()];
    NSDictionary *detail = @{@"error": @{@"name": @"TransportError",
        @"message": message ?: @"The bridge disconnected", @"stack": @""}};
    NSData *encoded = [NSJSONSerialization dataWithJSONObject:detail options:0 error:nil];
    return [[NSString alloc] initWithData:encoded encoding:NSUTF8StringEncoding];
}

struct Connection;

struct Lease {
    std::weak_ptr<Connection> connection;
    KernariumNativeScriptHost *__strong host;
    uint64_t token;
    std::atomic<uint64_t> context{0};
    std::atomic<bool> closed{false};

    Lease(std::weak_ptr<Connection> owner, KernariumNativeScriptHost *nativeHost, uint64_t identifier)
        : connection(std::move(owner)), host(nativeHost), token(identifier) {}
    ~Lease();
    void closeOnMain() {
        if (!closed.exchange(true)) [host closeContext:context.load()];
    }
};

class NativeContext final : public wire::Context::Server {
public:
    explicit NativeContext(std::shared_ptr<Lease> value) : lease(std::move(value)) {}

    kj::Promise<void> exchange(ExchangeContext context) override {
        KJ_REQUIRE(!lease->closed.load(), "The bridge context is closed");
        auto value = context.getParams().getRequest();
        KJ_REQUIRE(value.size() <= maxMessageBytes, "Bridge request exceeds its size limit");
        NSString *request = text(value);
        KJ_REQUIRE(request != nil, "Bridge request is not UTF-8");
        auto pair = kj::newPromiseAndCrossThreadFulfiller<kj::String>();
        auto answer = std::make_shared<Answer<kj::String>>(Answer<kj::String>{kj::mv(pair.fulfiller)});
        auto owner = lease;
        dispatch_async(dispatch_get_main_queue(), ^{
            [owner->host requestJSON:request context:owner->context.load() reply:^(NSString *reply) {
                answer->fulfiller->fulfill(kj::str(reply.UTF8String));
            }];
        });
        return pair.promise.then([call = kj::mv(context)](kj::String reply) mutable {
            call.getResults().setReply(reply);
        });
    }

    kj::Promise<void> close(CloseContext context) override {
        (void)context;
        auto pair = kj::newPromiseAndCrossThreadFulfiller<void>();
        auto answer = std::make_shared<Answer<void>>(Answer<void>{kj::mv(pair.fulfiller)});
        auto owner = lease;
        dispatch_async(dispatch_get_main_queue(), ^{
            owner->closeOnMain();
            answer->fulfiller->fulfill();
        });
        return kj::mv(pair.promise);
    }

private:
    std::shared_ptr<Lease> lease;
};

class NativeHost final : public wire::Host::Server {
public:
    explicit NativeHost(std::weak_ptr<Connection> value) : connection(std::move(value)) {}
    kj::Promise<void> open(OpenContext context) override;
private:
    std::weak_ptr<Connection> connection;
};

struct Connection final : public std::enable_shared_from_this<Connection>, kj::TaskSet::ErrorHandler {
    using Job = std::function<void(Connection &)>;
    KernariumNativeScriptHost *__strong host;
    void (^__strong disconnected)(NSError *);
    std::mutex mutex;
    int descriptor;
    bool closing = false;
    bool stopped = false;
    bool woken = false;
    NSString *__strong taskFailure = nil;
    kj::Own<kj::CrossThreadPromiseFulfiller<void>> wakeup;
    std::vector<Job> jobs;
    kj::TaskSet *tasks = nullptr;
    uint64_t nextCallback = 1;
    std::unordered_map<uint64_t, wire::Callback::Client> callbacks;

    Connection(KernariumNativeScriptHost *nativeHost, int socket, void (^completion)(NSError *))
        : host(nativeHost), disconnected([completion copy]), descriptor(socket) {}

    ~Connection() {
        // The last RPC owner may die on its I/O thread. Keep the final native
        // runtime release on the main thread, even after its app owner closes.
        KernariumNativeScriptHost *native = host;
        host = nil;
        dispatch_async(dispatch_get_main_queue(), ^{ (void)native; });
    }

    bool enqueue(Job job) {
        std::lock_guard lock(mutex);
        if (stopped || closing) return false;
        jobs.push_back(std::move(job));
        if (wakeup.get() && !woken) {
            woken = true;
            wakeup->fulfill();
        }
        return true;
    }

    void arm() {
        auto pair = kj::newPromiseAndCrossThreadFulfiller<void>();
        {
            std::lock_guard lock(mutex);
            wakeup = kj::mv(pair.fulfiller);
            woken = false;
            if (!jobs.empty()) {
                woken = true;
                wakeup->fulfill();
            }
        }
        tasks->add(pair.promise.then([this] {
            std::vector<Job> ready;
            {
                std::lock_guard lock(mutex);
                ready.swap(jobs);
            }
            for (auto &job : ready) job(*this);
            arm();
        }));
    }

    void close() {
        std::lock_guard lock(mutex);
        closing = true;
        if (descriptor >= 0) ::shutdown(descriptor, SHUT_RDWR);
    }

    void taskFailed(kj::Exception &&error) override {
        std::lock_guard lock(mutex);
        taskFailure = [NSString stringWithUTF8String:error.getDescription().cStr()];
        if (descriptor >= 0) ::shutdown(descriptor, SHUT_RDWR);
    }

    void invoke(uint64_t token, uint64_t callback, NSString *arguments, KernariumBridgeReply completion) {
        auto found = callbacks.find(token);
        if (found == callbacks.end()) {
            dispatch_async(dispatch_get_main_queue(), ^{
                completion(@"{\"error\":{\"name\":\"ContextClosedError\",\"message\":\"Callback context closed\",\"stack\":\"\"}}");
            });
            return;
        }
        auto request = found->second.invokeRequest();
        request.setCallback(callback);
        request.setArguments(arguments.UTF8String);
        tasks->add(request.send().then([completion](auto reply) {
            NSString *encoded = text(reply.getReply());
            dispatch_async(dispatch_get_main_queue(), ^{ completion(encoded); });
        }, [completion](kj::Exception &&error) {
            NSString *encoded = transportFailure(error);
            dispatch_async(dispatch_get_main_queue(), ^{ completion(encoded); });
        }));
    }

    void run() {
        @autoreleasepool {
            NSError *failure = nil;
            try {
                auto io = kj::setupAsyncIo();
                kj::TaskSet pending(*this);
                tasks = &pending;
                try {
                    // This object owns the descriptor. Keeping closure under
                    // the mutex prevents shutdown racing descriptor reuse.
                    auto stream = io.lowLevelProvider->wrapSocketFd(descriptor);
                    arm();
                    capnp::TwoPartyClient rpc(*stream);
                    auto guest = rpc.bootstrap().castAs<wire::Guest>();
                    auto attach = guest.attachRequest();
                    attach.setHost(kj::heap<NativeHost>(weak_from_this()));
                    attach.setVersion(1);
                    io.provider->getTimer().timeoutAfter(30 * kj::SECONDS, attach.send()).wait(io.waitScope);
                    rpc.onDisconnect().wait(io.waitScope);
                } catch (const kj::Exception &error) {
                    NSString *message = [NSString stringWithUTF8String:error.getDescription().cStr()];
                    failure = [NSError errorWithDomain:@"KernariumBridgeTransport" code:1
                        userInfo:@{NSLocalizedDescriptionKey: message ?: @"The bridge disconnected"}];
                }
                // Every capability is thread-affine, including its destructor.
                callbacks.clear();
                {
                    std::lock_guard lock(mutex);
                    stopped = true;
                    wakeup = nullptr;
                    jobs.clear();
                }
                tasks = nullptr;
            } catch (const kj::Exception &error) {
                NSString *message = [NSString stringWithUTF8String:error.getDescription().cStr()];
                failure = [NSError errorWithDomain:@"KernariumBridgeTransport" code:1
                    userInfo:@{NSLocalizedDescriptionKey: message ?: @"The bridge disconnected"}];
            }
            {
                std::lock_guard lock(mutex);
                if (descriptor >= 0) ::close(descriptor);
                descriptor = -1;
                stopped = true;
            }
            void (^completion)(NSError *) = disconnected;
            bool wasClosed;
            {
                std::lock_guard lock(mutex);
                wasClosed = closing;
                if (taskFailure) failure = [NSError errorWithDomain:@"KernariumBridgeTransport" code:1
                    userInfo:@{NSLocalizedDescriptionKey: taskFailure}];
            }
            dispatch_async(dispatch_get_main_queue(), ^{ completion(wasClosed ? nil : failure); });
        }
    }
};

Lease::~Lease() {
    KernariumNativeScriptHost *native = host;
    const uint64_t identifier = context.load();
    const bool needsClose = !closed.exchange(true);
    dispatch_async(dispatch_get_main_queue(), ^{
        if (needsClose && identifier) [native closeContext:identifier];
    });
    if (auto owner = connection.lock()) {
        const uint64_t identifierToken = token;
        owner->enqueue([identifierToken](Connection &value) { value.callbacks.erase(identifierToken); });
    }
}

kj::Promise<void> NativeHost::open(OpenContext context) {
    auto owner = connection.lock();
    KJ_REQUIRE(owner != nullptr, "The bridge connection is closed");
    const uint64_t token = owner->nextCallback++;
    owner->callbacks.emplace(token, context.getParams().getCallbacks());
    auto lease = std::make_shared<Lease>(owner, owner->host, token);
    auto pair = kj::newPromiseAndCrossThreadFulfiller<uint64_t>();
    auto answer = std::make_shared<Answer<uint64_t>>(Answer<uint64_t>{kj::mv(pair.fulfiller)});
    std::weak_ptr<Connection> weakOwner = owner;
    dispatch_async(dispatch_get_main_queue(), ^{
        const uint64_t identifier = [lease->host openContextWithCallback:
            ^(uint64_t callback, NSString *arguments, KernariumBridgeReply completion) {
                auto active = weakOwner.lock();
                if (!active || !active->enqueue([token, callback, arguments, completion](Connection &value) {
                    value.invoke(token, callback, arguments, completion);
                })) {
                    completion(@"{\"error\":{\"name\":\"ContextClosedError\",\"message\":\"Bridge disconnected\",\"stack\":\"\"}}");
                }
            }];
        lease->context.store(identifier);
        answer->fulfiller->fulfill(uint64_t(identifier));
    });
    return pair.promise.then([lease, call = kj::mv(context)](uint64_t identifier) mutable {
        KJ_REQUIRE(identifier != 0, "Could not open a NativeScript context");
        call.getResults().setContext(kj::heap<NativeContext>(lease));
    });
}
} // namespace

@implementation KernariumBridgeConnection {
    std::shared_ptr<Connection> _connection;
}
- (instancetype)initWithHost:(KernariumNativeScriptHost *)host connectedSocket:(int)descriptor
                disconnected:(void (^)(NSError *))completion {
    NSAssert(NSThread.isMainThread, @"NativeScript belongs to the main thread");
    self = [super init];
    if (self) {
        _connection = std::make_shared<Connection>(host, descriptor, completion);
        std::thread([owner = _connection] { owner->run(); }).detach();
    }
    return self;
}
- (void)close { if (_connection) _connection->close(); }
- (void)dealloc { [self close]; }
@end
