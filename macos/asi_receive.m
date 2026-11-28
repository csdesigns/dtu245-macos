#import "asi_receive.h"

#import "usb.h"

#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// DTU-245 port properties and USB2 register definitions from the DekTec SDK.
enum {
    RxLegacyBase = 0x100,
    RxRev6Base = 0x200,
    RxControl = 0x04,
    RxStatus = 0x08,
    RxFifoLoad = 0x18,
    RxClearFifo = 0x43,
    RxModeAndPolarity = 0x1f,
    RxEnabled = 1 << 5,
    RxTimestamp = 1 << 7,
    RxSdi = 1 << 24,
    RxClockDetected = 1 << 14,
    RxAsiLocked = 1 << 15,
    RxPacketSizeMask = 3,
    TransportPacketSize = 188,
    UsbBlockSize = 1024,
    UsbMaxRead = 0xfc00,
    SignalWaitSeconds = 5,
};

static uint16_t ReceiveBase(uint16_t revision)
{
    return revision >= 6 ? RxRev6Base : RxLegacyBase;
}

static NSError *ReceiveError(NSString *message, NSError *cause)
{
    if (cause == nil) {
        return [NSError errorWithDomain:@"DTU-245 ASI input" code:1
                               userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    NSString *description = [NSString stringWithFormat:@"%@ (%@)", message,
                                                       cause.localizedDescription];
    return [NSError errorWithDomain:@"DTU-245 ASI input" code:1
                           userInfo:@{NSLocalizedDescriptionKey: description,
                                      NSUnderlyingErrorKey: cause}];
}

static NSError *FileError(NSString *message, int code)
{
    return ReceiveError(message, [NSError errorWithDomain:NSPOSIXErrorDomain code:code
                                                userInfo:nil]);
}

static NSError *CleanupError(NSError *failure, NSError *cleanup)
{
    return failure == nil ? cleanup : ReceiveError(failure.localizedDescription, cleanup);
}

BOOL Dtu245ReadAsiReceiveStatus(IOUSBHostDevice *device, uint16_t revision,
                                Dtu245AsiInputState *state, NSError **error)
{
    uint16_t base = ReceiveBase(revision);
    uint32_t control = 0, status = 0;
    if (!Dtu245ReadRegister(device, base + RxControl, &control, error) ||
        !Dtu245ReadRegister(device, base + RxStatus, &status, error) ||
        !Dtu245ReadRegister(device, base + RxFifoLoad, &state->fifo, error)) {
        return NO;
    }
    state->input_mode_sdi = (control & RxSdi) != 0 ? 1 : 0;
    state->receiver_active = (control & RxEnabled) != 0 ? 1 : 0;
    if ((control & RxSdi) == 0) {
        state->clock_detected = (status & RxClockDetected) != 0 ? 1 : 0;
        state->asi_locked = (status & RxAsiLocked) != 0 ? 1 : 0;
        switch (status & RxPacketSizeMask) {
        case 2: state->packet_size = 188; break;
        case 3: state->packet_size = 204; break;
        default: state->packet_size = 0; break;
        }
    } else {
        state->clock_detected = -1;
        state->asi_locked = -1;
        state->packet_size = 0;
    }
    return YES;
}

BOOL Dtu245PrintAsiReceiveStatus(IOUSBHostDevice *device, uint16_t revision, NSError **error)
{
    Dtu245AsiInputState state;
    if (!Dtu245ReadAsiReceiveStatus(device, revision, &state, error)) {
        return NO;
    }
    printf("Input mode %s, receiver %s, FIFO %" PRIu32 " bytes\n",
           state.input_mode_sdi ? "SDI" : "ASI",
           state.receiver_active ? "active" : "idle", state.fifo);
    if (state.input_mode_sdi == 0) {
        const char *packetSize = "undetected";
        switch (state.packet_size) {
        case 188: packetSize = "188 bytes"; break;
        case 204: packetSize = "204 bytes"; break;
        }
        printf("ASI input clock %s, ASI lock %s, incoming packet size %s\n",
               state.clock_detected ? "detected" : "undetected",
               state.asi_locked ? "locked" : "unlocked", packetSize);
    }
    return YES;
}

static NSTimeInterval Uptime(void)
{
    return NSProcessInfo.processInfo.systemUptime;
}

static BOOL StopRequested(BOOL (^shouldStop)(void))
{
    return shouldStop != nil && shouldStop();
}

static NSError *WaitForInput(IOUSBHostDevice *device, uint16_t base, BOOL armed,
                             BOOL (^shouldStop)(void))
{
    NSTimeInterval deadline = Uptime() + SignalWaitSeconds;
    while (!StopRequested(shouldStop) && Uptime() < deadline) {
        @autoreleasepool {
            NSError *cause = nil;
            uint32_t status;
            if (!Dtu245ReadRegister(device, base + RxStatus, &status, &cause)) {
                return ReceiveError(@"Could not check for an ASI input signal", cause);
            }
            if (status & RxClockDetected) {
                return nil;
            }

            // A short loopback stream can finish between clock polls while its data remains queued.
            if (armed) {
                uint32_t fifo;
                if (!Dtu245ReadRegister(device, base + RxFifoLoad, &fifo, &cause)) {
                    return ReceiveError(@"Could not check the ASI input FIFO load", cause);
                }
                if (fifo != 0) {
                    return nil;
                }
            }
        }
        [NSThread sleepForTimeInterval:0.05];
    }
    if (StopRequested(shouldStop)) {
        return ReceiveError(@"Capture interrupted", nil);
    }
    return ReceiveError(@"No ASI input clock detected within 5 seconds. Check the ASI source and cable",
                        nil);
}

// A capture destination: either a file (opened lazily on the first packet)
// or a caller-supplied sink callback.
typedef struct {
    int fd;
    const char *path;
    Dtu245AsiPacketSink callback;
    void *user;
    BOOL stopped;
} Dtu245Sink;

static NSError *SinkWrite(Dtu245Sink *sink, const uint8_t *bytes, size_t length,
                          BOOL (^shouldStop)(void))
{
    if (sink->callback != NULL) {
        int rc = sink->callback(bytes, length, sink->user);
        if (rc < 0) {
            sink->stopped = YES;
        }
        return nil;
    }

    while (length > 0) {
        ssize_t count = write(sink->fd, bytes, length);
        if (count < 0 && errno == EINTR && !StopRequested(shouldStop)) {
            continue;
        }
        if (count <= 0) {
            return FileError(@"Could not write the capture file", count == 0 ? EIO : errno);
        }
        bytes += count;
        length -= (size_t)count;
    }
    return nil;
}

static NSError *CapturePackets(IOUSBHostDevice *device, IOUSBHostPipe *pipe, uint16_t base,
                               Dtu245Sink *sink, unsigned seconds, off_t *total,
                               BOOL (^shouldStop)(void))
{
    NSMutableData *transfer = [NSMutableData dataWithLength:UsbMaxRead];
    uint8_t packets[UsbMaxRead + TransportPacketSize - 1];
    size_t pending = 0;
    NSError *failure = nil;
    NSTimeInterval deadline = seconds ? Uptime() + seconds : 0;
    while (!StopRequested(shouldStop) && (seconds == 0 || Uptime() < deadline)) {
        @autoreleasepool {
            NSError *cause = nil;
            uint32_t fifo;
            if (!Dtu245ReadRegister(device, base + RxFifoLoad, &fifo, &cause)) {
                failure = ReceiveError(@"Could not read the ASI input FIFO load", cause);
                break;
            }
            NSTimeInterval remaining = seconds ? deadline - Uptime() : 1e9;
            if (remaining <= 0 || StopRequested(shouldStop)) {
                break;
            }

            NSUInteger request = MIN(fifo - fifo % UsbBlockSize, UsbMaxRead);
            if (request == 0) {
                [NSThread sleepForTimeInterval:MIN(0.01, remaining)];
                continue;
            }

            transfer.length = request;
            NSUInteger received = 0;
            if (![pipe sendIORequestWithData:transfer bytesTransferred:&received
                           completionTimeout:MIN(0.5, remaining) error:&cause]) {
                failure = ReceiveError(@"Could not read ASI data from USB endpoint 0x86", cause);
                break;
            }
            if (received > request) {
                failure = ReceiveError(@"ASI USB transfer exceeded the requested size", nil);
                break;
            }

            // USB requests are 1024-byte aligned, so a TS packet can span two transfers.
            memcpy(packets + pending, transfer.bytes, received);
            size_t available = pending + received;
            size_t complete = available - available % TransportPacketSize;
            if (complete != 0) {
                if (sink->callback == NULL && sink->fd < 0) {
                    sink->fd = open(sink->path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0666);
                    if (sink->fd < 0) {
                        failure = FileError(@"Could not create the capture file", errno);
                        break;
                    }
                }
                failure = SinkWrite(sink, packets, complete, shouldStop);
                if (sink->stopped) {
                    break;
                }
                if (failure != nil) {
                    break;
                }
                *total += (off_t)complete;
            }
            pending = available - complete;
            memmove(packets, packets + complete, pending);
        }
    }

    if (StopRequested(shouldStop) && failure == nil) {
        failure = ReceiveError(@"Capture interrupted", nil);
    }
    if (sink->stopped && failure == nil) {
        failure = ReceiveError(@"Capture interrupted", nil);
    }
    if (sink->fd >= 0) {
        off_t completeBytes = *total - *total % TransportPacketSize;
        if (completeBytes != *total && ftruncate(sink->fd, completeBytes) != 0) {
            failure = CleanupError(failure, FileError(@"Could not discard the partial packet",
                                                      errno));
        }
        if (close(sink->fd) != 0) {
            failure = CleanupError(failure, FileError(@"Could not close the capture file", errno));
        }
    }
    if (*total == 0 && failure == nil) {
        failure = ReceiveError(@"No complete 188-byte transport packets arrived. Check the ASI source",
                               nil);
    }
    return failure;
}

// Shared arm/capture/restore sequence for the file and stream entry points.
static NSError *RunCapture(IOUSBHostDevice *device, IOUSBHostPipe *pipe, uint16_t revision,
                           Dtu245Sink *sink, unsigned seconds, BOOL (^shouldStop)(void),
                           void (^startPlayback)(void))
{
    NSError *failure = nil;
    NSError *cause = nil;
    uint16_t base = ReceiveBase(revision);
    uint32_t previous;
    if (!Dtu245ReadRegister(device, base + RxControl, &previous, &cause)) {
        return ReceiveError(@"Could not read the ASI receiver control register", cause);
    }

    uint32_t idle = previous & ~(RxEnabled | RxSdi | RxTimestamp | RxModeAndPolarity);
    off_t total = 0;
    if (StopRequested(shouldStop)) {
        return ReceiveError(@"Capture interrupted", nil);
    }
    if (!Dtu245WriteRegister(device, base + RxControl, idle, &cause) ||
        !Dtu245Control(device, 0x40, RxClearFifo, 0, 0, NULL, 0, &cause)) {
        failure = ReceiveError(@"Could not configure 188-byte ASI input and clear its FIFO", cause);
    } else if (startPlayback == nil) {
        failure = WaitForInput(device, base, NO, shouldStop);
    }

    if (failure == nil && !Dtu245WriteRegister(device, base + RxControl, idle | RxEnabled, &cause)) {
        failure = ReceiveError(@"Could not start ASI reception", cause);
    }
    if (failure == nil && startPlayback != nil) {
        if (StopRequested(shouldStop)) {
            failure = ReceiveError(@"Capture interrupted", nil);
        } else {
            startPlayback();
            failure = WaitForInput(device, base, YES, shouldStop);
        }
    }
    if (failure == nil) {
        failure = CapturePackets(device, pipe, base, sink, seconds, &total, shouldStop);
    }

    NSError *restoreError = nil;
    if (!Dtu245WriteRegister(device, base + RxControl, previous, &restoreError)) {
        failure = CleanupError(failure, ReceiveError(@"Could not restore ASI receiver settings",
                                                     restoreError));
    }
    if (sink->callback == NULL && failure == nil && total > 0) {
        printf("Captured %" PRIdMAX " bytes of 188-byte ASI transport packets\n", (intmax_t)total);
    }
    return failure;
}

BOOL Dtu245CaptureAsi(IOUSBHostDevice *device, IOUSBHostPipe *pipe, uint16_t revision,
                     const char *path, unsigned seconds, BOOL (^shouldStop)(void),
                     void (^startPlayback)(void), NSError **error)
{
    NSError *failure = nil;
    struct stat existing;
    if (path == NULL || *path == '\0' || seconds == 0 || pipe == nil) {
        failure = ReceiveError(@"Capture requires an output path, positive duration and USB input pipe",
                               nil);
    } else if (lstat(path, &existing) == 0) {
        failure = FileError(@"The capture file already exists", EEXIST);
    } else if (errno != ENOENT) {
        failure = FileError(@"Could not check the capture path", errno);
    }
    if (failure == nil) {
        Dtu245Sink sink = {.fd = -1, .path = path};
        failure = RunCapture(device, pipe, revision, &sink, seconds, shouldStop, startPlayback);
    }
    if (failure != nil && error != NULL) {
        *error = failure;
    }
    return failure == nil;
}

BOOL Dtu245CaptureAsiStream(IOUSBHostDevice *device, IOUSBHostPipe *pipe, uint16_t revision,
                            Dtu245AsiPacketSink sink, void *user, unsigned seconds,
                            BOOL (^shouldStop)(void), void (^startPlayback)(void),
                            NSError **error)
{
    NSError *failure = nil;
    if (sink == NULL || pipe == nil || device == nil) {
        failure = ReceiveError(@"Stream capture requires a sink, a USB input pipe and an opened device",
                               nil);
    } else {
        Dtu245Sink local = {.fd = -1, .callback = sink, .user = user};
        failure = RunCapture(device, pipe, revision, &local, seconds, shouldStop, startPlayback);
    }
    if (failure != nil && error != NULL) {
        *error = failure;
    }
    return failure == nil;
}
