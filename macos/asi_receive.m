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

BOOL Dtu245PrintAsiReceiveStatus(IOUSBHostDevice *device, uint16_t revision, NSError **error)
{
    uint16_t base = ReceiveBase(revision);
    uint32_t control, status, fifo;
    if (!Dtu245ReadRegister(device, base + RxControl, &control, error) ||
        !Dtu245ReadRegister(device, base + RxStatus, &status, error) ||
        !Dtu245ReadRegister(device, base + RxFifoLoad, &fifo, error)) {
        return NO;
    }

    printf("Input mode %s, receiver %s, FIFO %" PRIu32 " bytes\n",
           control & RxSdi ? "SDI" : "ASI", control & RxEnabled ? "active" : "idle", fifo);
    if ((control & RxSdi) == 0) {
        const char *packetSize = "undetected";
        switch (status & RxPacketSizeMask) {
        case 2: packetSize = "188 bytes"; break;
        case 3: packetSize = "204 bytes"; break;
        }
        printf("ASI input clock %s, ASI lock %s, incoming packet size %s\n",
               status & RxClockDetected ? "detected" : "undetected",
               status & RxAsiLocked ? "locked" : "unlocked", packetSize);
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

static NSError *WritePackets(int file, const uint8_t *bytes, size_t length, off_t *total,
                              BOOL (^shouldStop)(void))
{
    while (length > 0) {
        ssize_t count = write(file, bytes, length);
        if (count < 0 && errno == EINTR && !StopRequested(shouldStop)) {
            continue;
        }
        if (count <= 0) {
            return FileError(@"Could not write the capture file", count == 0 ? EIO : errno);
        }
        bytes += count;
        length -= (size_t)count;
        *total += count;
    }
    return nil;
}

static NSError *CapturePackets(IOUSBHostDevice *device, IOUSBHostPipe *pipe, uint16_t base,
                               const char *path, unsigned seconds, off_t *total,
                               BOOL (^shouldStop)(void))
{
    NSMutableData *transfer = [NSMutableData dataWithLength:UsbMaxRead];
    uint8_t packets[UsbMaxRead + TransportPacketSize - 1];
    size_t pending = 0;
    int file = -1;
    NSError *failure = nil;
    NSTimeInterval deadline = Uptime() + seconds;
    while (!StopRequested(shouldStop) && Uptime() < deadline) {
        @autoreleasepool {
            NSError *cause = nil;
            uint32_t fifo;
            if (!Dtu245ReadRegister(device, base + RxFifoLoad, &fifo, &cause)) {
                failure = ReceiveError(@"Could not read the ASI input FIFO load", cause);
                break;
            }
            NSTimeInterval remaining = deadline - Uptime();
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
                if (file < 0) {
                    file = open(path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC, 0666);
                    if (file < 0) {
                        failure = FileError(@"Could not create the capture file", errno);
                        break;
                    }
                }
                failure = WritePackets(file, packets, complete, total, shouldStop);
                if (failure != nil) {
                    break;
                }
            }
            pending = available - complete;
            memmove(packets, packets + complete, pending);
        }
    }

    if (StopRequested(shouldStop) && failure == nil) {
        failure = ReceiveError(@"Capture interrupted", nil);
    }
    if (file >= 0) {
        off_t completeBytes = *total - *total % TransportPacketSize;
        if (completeBytes != *total && ftruncate(file, completeBytes) != 0) {
            failure = CleanupError(failure, FileError(@"Could not discard the partial packet", errno));
        }
        if (close(file) != 0) {
            failure = CleanupError(failure, FileError(@"Could not close the capture file", errno));
        }
    }
    if (*total == 0 && failure == nil) {
        failure = ReceiveError(@"No complete 188-byte transport packets arrived. Check the ASI source",
                               nil);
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
    if (failure != nil) {
        if (error != NULL) {
            *error = failure;
        }
        return NO;
    }

    uint16_t base = ReceiveBase(revision);
    uint32_t previous;
    if (!Dtu245ReadRegister(device, base + RxControl, &previous, error)) {
        return NO;
    }

    uint32_t idle = previous & ~(RxEnabled | RxSdi | RxTimestamp | RxModeAndPolarity);
    NSError *cause = nil;
    off_t total = 0;
    if (StopRequested(shouldStop)) {
        failure = ReceiveError(@"Capture interrupted", nil);
        if (error != NULL) {
            *error = failure;
        }
        return NO;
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
        failure = CapturePackets(device, pipe, base, path, seconds, &total, shouldStop);
    }

    cause = nil;
    if (!Dtu245WriteRegister(device, base + RxControl, previous, &cause)) {
        failure = CleanupError(failure, ReceiveError(@"Could not restore ASI receiver settings", cause));
    }
    if (StopRequested(shouldStop) && failure == nil) {
        failure = ReceiveError(@"Capture interrupted", nil);
    }
    if (failure != nil) {
        if (error != NULL) {
            *error = failure;
        }
        return NO;
    }

    printf("Captured %" PRIdMAX " bytes of 188-byte ASI transport packets\n", (intmax_t)total);
    return YES;
}
