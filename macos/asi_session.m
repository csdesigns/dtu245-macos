#import "asi_session.h"

#import "asi_playback.h"
#import "asi_receive.h"

#include <errno.h>
#include <signal.h>
#include <stdatomic.h>
#include <stdbool.h>

_Static_assert(ATOMIC_BOOL_LOCK_FREE == 2, "The signal handler needs a lock-free flag");
static atomic_bool interrupted;

static void HandleInterrupt(int signalNumber)
{
    (void)signalNumber;
    atomic_store_explicit(&interrupted, true, memory_order_relaxed);
}

static BOOL UserInterrupted(void)
{
    return atomic_load_explicit(&interrupted, memory_order_relaxed);
}

static NSError *SessionError(NSString *stage, NSError *cause)
{
    if (cause == nil) {
        return [NSError errorWithDomain:@"DTU-245 ASI" code:1
                               userInfo:@{NSLocalizedDescriptionKey: stage}];
    }
    NSString *message = [NSString stringWithFormat:@"%@. %@", stage, cause.localizedDescription];
    return [NSError errorWithDomain:@"DTU-245 ASI" code:1
                           userInfo:@{NSLocalizedDescriptionKey: message,
                                      NSUnderlyingErrorKey: cause}];
}

static BOOL RunLoopback(IOUSBHostDevice *device, IOUSBHostPipe *transmit, IOUSBHostPipe *receive,
                        uint16_t revision, const char *input, const char *output,
                        uint32_t bitrate, unsigned seconds, NSError **error)
{
    dispatch_group_t worker = dispatch_group_create();
    atomic_bool stopPlayback = false;
    atomic_bool playbackFailed = false;
    atomic_bool *stop = &stopPlayback;
    atomic_bool *failed = &playbackFailed;
    __block BOOL started = NO;
    __block NSError *playbackError = nil;

    NSError *captureError = nil;
    BOOL captured = Dtu245CaptureAsi(device, receive, revision, output, seconds, ^BOOL {
        return UserInterrupted() || atomic_load_explicit(failed, memory_order_relaxed);
    }, ^{
        started = YES;
        dispatch_group_async(worker, dispatch_get_global_queue(QOS_CLASS_USER_INITIATED, 0), ^{
            @autoreleasepool {
                NSError *failure = nil;
                if (!Dtu245PlayAsi(device, transmit, revision, input, bitrate, ^BOOL {
                    return UserInterrupted() || atomic_load_explicit(stop, memory_order_relaxed);
                }, &failure)) {
                    playbackError = failure;
                    atomic_store_explicit(failed, true, memory_order_relaxed);
                }
            }
        });
    }, &captureError);

    BOOL playbackFailedDuringCapture = atomic_load_explicit(failed, memory_order_relaxed);
    if (started) {
        if (!captured) {
            atomic_store_explicit(stop, true, memory_order_relaxed);
        }
        dispatch_group_wait(worker, DISPATCH_TIME_FOREVER);
    }

    if (playbackFailedDuringCapture || (captured && atomic_load_explicit(failed, memory_order_relaxed))) {
        *error = SessionError(@"Loopback playback failed", playbackError);
        return NO;
    }
    if (!captured) {
        *error = SessionError(@"Loopback capture failed", captureError);
        return NO;
    }
    return YES;
}

BOOL Dtu245RunAsiSession(IOUSBHostDevice *device, IOUSBHostPipe *transmit, IOUSBHostPipe *receive,
                         uint16_t revision, const char *input, const char *output,
                         uint32_t bitrate, unsigned seconds, NSError **error)
{
    struct sigaction action = {.sa_handler = HandleInterrupt};
    struct sigaction previousAction;
    sigemptyset(&action.sa_mask);
    atomic_store_explicit(&interrupted, false, memory_order_relaxed);
    NSError *failure = nil;
    BOOL succeeded = NO;
    if (sigaction(SIGINT, &action, &previousAction) != 0) {
        failure = SessionError(@"Could not set up Ctrl-C handling",
                               [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil]);
    } else {
        if (input != NULL && output != NULL) {
            succeeded = RunLoopback(device, transmit, receive, revision, input, output,
                                    bitrate, seconds, &failure);
        } else if (input != NULL) {
            succeeded = Dtu245PlayAsi(device, transmit, revision, input, bitrate, ^BOOL {
                return UserInterrupted();
            }, &failure);
        } else {
            succeeded = Dtu245CaptureAsi(device, receive, revision, output, seconds, ^BOOL {
                return UserInterrupted();
            }, nil, &failure);
        }
        if (sigaction(SIGINT, &previousAction, NULL) != 0 && succeeded) {
            failure = SessionError(@"Could not restore Ctrl-C handling",
                                   [NSError errorWithDomain:NSPOSIXErrorDomain code:errno userInfo:nil]);
            succeeded = NO;
        }
    }
    if (!succeeded && error != NULL) {
        *error = failure;
    }
    return succeeded;
}
