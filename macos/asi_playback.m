#import "asi_playback.h"
#import "usb.h"

#include <errno.h>
#include <fcntl.h>
#include <inttypes.h>
#include <stdio.h>
#include <string.h>
#include <sys/stat.h>
#include <unistd.h>

// DTU-245 register bases and layout are in DtuPropertyStore.c and DtRegs.h.
enum {
    TxControl = 0x04,
    TxStatus = 0x08,
    TxClock = 0x0c,
    TxSource = 0x10,
    TxFifoSize = 0x14,
    TxFifoLoad = 0x18,
    TxCommandMask = 0x00c00000,
    TxPacketConfigMask = 0xd600001f,
    TxExternalClock = 0x00010000,
    TxLockToInput = 0x20000000,
    TxDisabled = 0x80,
    TxStateMask = 0x60,
    TxHold = 0x20,
    TxSend = 0x60,
    TxHostSource = 1,
    TxSourceMask = 0x0f,
    TxClearFifo = 0x56,
    NullPacketSize = 188,
    UsbAlignment = 1024,
    // Smallest block that is both a whole number of TS packets and USB blocks.
    UsbWriteSize = 256 * NullPacketSize,
    MinimumTailPadding = 4096,
    TxExitLoad = 2048,
    MaximumPrefill = 3 * 1024 * 1024,
    AsiClockReference = 216000000,
    MaximumAsiBitrate = 214000000,
};

_Static_assert(UsbWriteSize % UsbAlignment == 0, "ASI writes must be USB-aligned");

typedef struct {
    uint16_t base;
    uint32_t idleControl;
    uint32_t source;
    uint32_t clock;
    uint32_t fifoSize;
    uint32_t configuredFifoSize;
} TxSettings;

static NSError *PlaybackError(NSString *message, NSError *cause)
{
    if (cause == nil) {
        return [NSError errorWithDomain:@"DTU-245 ASI playback" code:1
                               userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    NSString *description = [NSString stringWithFormat:@"%@ (%@)", message,
                                                       cause.localizedDescription];
    return [NSError errorWithDomain:@"DTU-245 ASI playback" code:1
                           userInfo:@{NSLocalizedDescriptionKey: description,
                                      NSUnderlyingErrorKey: cause}];
}

static NSError *FileError(NSString *message, int code)
{
    return PlaybackError(message, [NSError errorWithDomain:NSPOSIXErrorDomain code:code
                                                 userInfo:nil]);
}

static BOOL StopRequested(BOOL (^shouldStop)(void))
{
    return shouldStop != nil && shouldStop();
}

static NSTimeInterval Now(void)
{
    return NSProcessInfo.processInfo.systemUptime;
}

static off_t PaddingSize(off_t fileSize)
{
    off_t padding = (UsbWriteSize - fileSize % UsbWriteSize) % UsbWriteSize;
    return padding < MinimumTailPadding ? padding + UsbWriteSize : padding;
}

static NSError *ReadPackets(int file, NSMutableData *transfer, off_t offset, size_t length,
                            BOOL (^shouldStop)(void))
{
    uint8_t *bytes = transfer.mutableBytes;
    for (size_t filled = 0; filled < length;) {
        if (StopRequested(shouldStop)) {
            return PlaybackError(@"Playback interrupted", nil);
        }
        ssize_t count = read(file, bytes + filled, length - filled);
        if (count < 0) {
            if (errno == EINTR) {
                continue;
            }
            return FileError(@"Could not read the input transport stream", errno);
        }
        if (count == 0) {
            return PlaybackError(@"The transport stream was truncated during playback", nil);
        }
        filled += (size_t)count;
    }
    for (size_t packet = 0; packet < length; packet += NullPacketSize) {
        if (bytes[packet] != 0x47) {
            return PlaybackError([NSString stringWithFormat:
                @"Missing MPEG-TS sync byte at byte %" PRIdMAX,
                (intmax_t)(offset + (off_t)packet)], nil);
        }
    }
    const uint8_t nullHeader[] = {0x47, 0x1f, 0xff, 0x10};
    memset(bytes + length, 0xff, UsbWriteSize - length);
    for (size_t packet = length; packet < UsbWriteSize; packet += NullPacketSize) {
        memcpy(bytes + packet, nullHeader, sizeof(nullHeader));
    }
    return nil;
}

static NSError *ReadTxSettings(IOUSBHostDevice *device, uint16_t revision, uint32_t bufferBytes,
                               TxSettings *settings)
{
    NSError *cause = nil;
    uint32_t identity = 0;
    if (!Dtu245ReadRegister(device, 0, &identity, &cause)) {
        return PlaybackError(@"Could not identify the FPGA", cause);
    }
    BOOL newerHardware = revision >= 6;
    unsigned firmware = (identity >> 8) & 0xff;
    if (((identity >> 16) & 0xff) != 245 || firmware != (newerHardware ? 2 : 9)) {
        return PlaybackError([NSString stringWithFormat:
            @"Unrecognized ASI output FPGA (identity 0x%08x, USB revision %u)",
            identity, (unsigned)revision], nil);
    }

    uint16_t base = newerHardware ? 0x180 : 0x80;
    uint32_t control = 0;
    uint32_t load = 0;
    settings->base = base;
    if (!Dtu245ReadRegister(device, base + TxControl, &control, &cause) ||
        !Dtu245ReadRegister(device, base + TxFifoLoad, &load, &cause) ||
        !Dtu245ReadRegister(device, base + TxSource, &settings->source, &cause) ||
        !Dtu245ReadRegister(device, base + TxClock, &settings->clock, &cause) ||
        !Dtu245ReadRegister(device, base + TxFifoSize, &settings->fifoSize, &cause)) {
        return PlaybackError(@"Could not read the ASI output settings", cause);
    }
    if ((control & TxStateMask) != 0 || load != 0) {
        return PlaybackError(@"Playback needs an idle ASI output and an empty transmit FIFO", nil);
    }
    settings->idleControl = control & ~TxCommandMask;
    settings->configuredFifoSize = settings->fifoSize;
    if (settings->fifoSize <= bufferBytes + UsbWriteSize) {
        uint32_t status = 0;
        if (!Dtu245ReadRegister(device, base + TxStatus, &status, &cause)) {
            return PlaybackError(@"Could not determine the transmit FIFO capacity", cause);
        }
        // The SDRAM-size field uses powers of two starting at 8 MiB.
        unsigned sizeCode = (status >> 4) & 0x0f;
        settings->configuredFifoSize = (8u * 1024u * 1024u) << (sizeCode <= 4 ? sizeCode : 0);
    }
    return nil;
}

static NSError *RestoreTxSettings(IOUSBHostDevice *device, TxSettings original)
{
    uint16_t base = original.base;
    NSError *failure = nil;
    NSError *cause = nil;
    if (!Dtu245WriteRegister(device, base + TxControl, original.idleControl, &cause)) {
        failure = PlaybackError(@"Could not idle ASI output after playback", cause);
    }
    if (!Dtu245Control(device, 0x40, TxClearFifo, 0, 0, NULL, 0, &cause) && failure == nil) {
        failure = PlaybackError(@"Could not clear the transmit FIFO after playback", cause);
    }
    if (!Dtu245WriteRegister(device, base + TxClock, original.clock, &cause) && failure == nil) {
        failure = PlaybackError(@"Could not restore the output clock", cause);
    }
    if (!Dtu245WriteRegister(device, base + TxSource, original.source, &cause) && failure == nil) {
        failure = PlaybackError(@"Could not restore the output routing", cause);
    }
    if (original.fifoSize != original.configuredFifoSize &&
        !Dtu245WriteRegister(device, base + TxFifoSize, original.fifoSize, &cause) && failure == nil) {
        failure = PlaybackError(@"Could not restore the transmit FIFO size", cause);
    }
    return failure;
}

static NSError *WaitForFifo(IOUSBHostDevice *device, uint16_t base, uint32_t target, BOOL draining,
                            uint32_t bitrate, BOOL (^shouldStop)(void))
{
    NSTimeInterval deadline = 0;
    uint32_t initialLoad = 0;
    while (!StopRequested(shouldStop)) {
        @autoreleasepool {
            NSError *cause = nil;
            uint32_t load = 0;
            if (!Dtu245ReadRegister(device, base + TxFifoLoad, &load, &cause)) {
                return PlaybackError(@"Could not read the transmit FIFO load", cause);
            }
            if (!draining && load == 0) {
                return PlaybackError(@"ASI output ran out of queued packets during playback", nil);
            }
            if (load <= target) {
                return nil;
            }
            NSTimeInterval now = Now();
            NSTimeInterval expected = (load - target + 8.0 * NullPacketSize) * 8.0 / bitrate;
            if (deadline == 0) {
                deadline = now + expected + 2.0;
                initialLoad = load;
            } else if (now >= deadline) {
                NSString *message = [NSString stringWithFormat:
                    @"ASI transmit FIFO stalled %@ (started at %u bytes, now %u, target %u)",
                    draining ? @"at EOF" : @"while refilling", initialLoad, load, target];
                uint32_t control = 0;
                uint32_t status = 0;
                uint32_t clock = 0;
                if (Dtu245ReadRegister(device, base + TxControl, &control, NULL) &&
                    Dtu245ReadRegister(device, base + TxStatus, &status, NULL) &&
                    Dtu245ReadRegister(device, base + TxClock, &clock, NULL)) {
                    message = [message stringByAppendingFormat:
                        @" (control 0x%08x, status 0x%08x, clock phase 0x%08x)",
                        control, status, clock];
                }
                return PlaybackError(message, nil);
            }
            [NSThread sleepForTimeInterval:MIN(0.02, MAX(0.001, expected / 4.0))];
        }
    }
    return PlaybackError(@"Playback interrupted", nil);
}

static NSError *PlayPackets(IOUSBHostDevice *device, IOUSBHostPipe *pipe, TxSettings settings,
                            uint32_t bitrate, uint32_t bufferBytes, int file, off_t fileSize,
                            NSMutableData *transfer, BOOL (^shouldStop)(void))
{
    uint16_t base = settings.base;
    uint32_t packetMode = settings.idleControl & ~(TxPacketConfigMask | TxExternalClock |
                                                   TxLockToInput | TxDisabled);
    uint32_t hostSource = (settings.source & ~TxSourceMask) | TxHostSource;
    // DTAPI's legacy 188-byte ASI output uses a 32-bit phase increment at 216 MHz.
    uint32_t phase = (uint32_t)((((uint64_t)bitrate << 32) + AsiClockReference / 2) /
                                AsiClockReference);
    NSError *cause = nil;
    if ((settings.fifoSize != settings.configuredFifoSize &&
         !Dtu245WriteRegister(device, base + TxFifoSize, settings.configuredFifoSize, &cause)) ||
        (settings.source != hostSource &&
         !Dtu245WriteRegister(device, base + TxSource, hostSource, &cause)) ||
        !Dtu245WriteRegister(device, base + TxControl, packetMode, &cause) ||
        !Dtu245WriteRegister(device, base + TxClock, phase, &cause) ||
        !Dtu245Control(device, 0x40, TxClearFifo, 0, 0, NULL, 0, &cause) ||
        !Dtu245WriteRegister(device, base + TxControl, packetMode | TxHold, &cause)) {
        return PlaybackError(@"Could not configure 188-byte ASI output", cause);
    }
    uint32_t holdReadback = 0;
    if (!Dtu245ReadRegister(device, base + TxControl, &holdReadback, &cause) ||
        (holdReadback & (TxStateMask | TxPacketConfigMask)) != TxHold) {
        return PlaybackError(@"The output did not enter ASI 188 HOLD mode", cause);
    }

    BOOL sending = NO;
    // Leave more null data than the hardware can retain beyond the EOF threshold.
    BOOL needsNullBlock = PaddingSize(fileSize) >= UsbWriteSize;
    for (off_t offset = 0; offset < fileSize || needsNullBlock;) {
        @autoreleasepool {
            if (StopRequested(shouldStop)) {
                return PlaybackError(@"Playback interrupted", nil);
            }
            size_t length = (size_t)MIN(fileSize - offset, UsbWriteSize);
            if (length == 0) {
                needsNullBlock = NO;
            }
            if (offset != 0) {
                NSError *failure = ReadPackets(file, transfer, offset, length, shouldStop);
                if (failure != nil) {
                    return failure;
                }
            }
            if (sending) {
                NSError *failure = WaitForFifo(device, base, bufferBytes - UsbWriteSize, NO,
                                               bitrate, shouldStop);
                if (failure != nil) {
                    return failure;
                }
            }
            NSUInteger sent = 0;
            if (![pipe sendIORequestWithData:transfer bytesTransferred:&sent
                           completionTimeout:2.0 error:&cause]) {
                return PlaybackError(@"Could not write ASI data to USB endpoint 0x02", cause);
            }
            if (sent != UsbWriteSize) {
                return PlaybackError([NSString stringWithFormat:@"USB wrote %lu of %u bytes",
                                      (unsigned long)sent, (unsigned)UsbWriteSize], nil);
            }
            offset += length;
            if (!sending && (offset >= bufferBytes || (offset == fileSize && !needsNullBlock))) {
                if (StopRequested(shouldStop)) {
                    return PlaybackError(@"Playback interrupted", nil);
                }
                uint32_t load = 0;
                for (unsigned attempt = 0; attempt < 20 && load == 0; attempt++) {
                    if (!Dtu245ReadRegister(device, base + TxFifoLoad, &load, &cause)) {
                        return PlaybackError(@"Could not verify the transmit FIFO prefill", cause);
                    }
                    if (load == 0) {
                        [NSThread sleepForTimeInterval:0.005];
                    }
                }
                if (load == 0) {
                    return PlaybackError(@"The transmit FIFO stayed empty after USB prefill", nil);
                }
                if (!Dtu245WriteRegister(device, base + TxControl, packetMode | TxSend, &cause)) {
                    return PlaybackError(@"Could not start ASI output", cause);
                }
                sending = YES;
            }
        }
    }

    // DTAPI's DTU transmit exit-load threshold is 2 KiB. The rev-5 FIFO can retain
    // a nonzero count after the final packet, so let the queued null tail absorb it.
    NSError *failure = WaitForFifo(device, base, TxExitLoad - 1, YES, bitrate, shouldStop);
    if (failure != nil) {
        return failure;
    }
    // Allow the reported tail, one additional packet, and 32 unreported bytes to serialize.
    NSTimeInterval tail = Now() + (TxExitLoad + NullPacketSize + 32.0) * 8.0 / bitrate;
    while (!StopRequested(shouldStop) && Now() < tail) {
        [NSThread sleepForTimeInterval:MIN(0.02, MAX(0.0, tail - Now()))];
    }
    return StopRequested(shouldStop) ? PlaybackError(@"Playback interrupted", nil) : nil;
}

BOOL Dtu245PlayAsi(IOUSBHostDevice *device, IOUSBHostPipe *pipe, uint16_t revision,
                   const char *path, uint32_t bitrate, BOOL (^shouldStop)(void), NSError **error)
{
    NSError *failure = nil;
    int file = -1;
    struct stat info;
    if (path == NULL || *path == '\0' || pipe == nil || device == nil) {
        failure = PlaybackError(@"Playback needs a transport stream file and a USB output pipe", nil);
    } else if (bitrate == 0 || bitrate > MaximumAsiBitrate) {
        failure = PlaybackError(@"ASI playback bitrate must be from 1 to 214000000 bits per second", nil);
    } else if (StopRequested(shouldStop)) {
        failure = PlaybackError(@"Playback interrupted", nil);
    } else if ((file = open(path, O_RDONLY | O_CLOEXEC | O_NONBLOCK)) < 0) {
        failure = FileError(@"Could not open the input transport stream", errno);
    } else if (fstat(file, &info) != 0) {
        failure = FileError(@"Could not check the input transport stream", errno);
    } else if (!S_ISREG(info.st_mode) || info.st_size == 0 || info.st_size % NullPacketSize != 0) {
        failure = PlaybackError(@"Playback needs a nonempty file of 188-byte MPEG-TS packets", nil);
    }

    if (failure == nil) {
        NSMutableData *transfer = [NSMutableData dataWithLength:UsbWriteSize];
        size_t firstLength = (size_t)MIN(info.st_size, UsbWriteSize);
        failure = ReadPackets(file, transfer, 0, firstLength, shouldStop);
        // Keep up to a quarter second queued, with room for at least two USB writes.
        uint32_t bufferBytes = MIN(MaximumPrefill, MAX(2 * UsbWriteSize, bitrate / 32));
        bufferBytes -= bufferBytes % UsbWriteSize;
        TxSettings original = {0};
        if (failure == nil) {
            failure = ReadTxSettings(device, revision, bufferBytes, &original);
        }
        if (failure == nil && StopRequested(shouldStop)) {
            failure = PlaybackError(@"Playback interrupted", nil);
        }
        if (failure == nil) {
            failure = PlayPackets(device, pipe, original, bitrate, bufferBytes, file, info.st_size,
                                  transfer, shouldStop);
            NSError *cleanup = RestoreTxSettings(device, original);
            if (cleanup != nil) {
                failure = failure == nil ? cleanup : PlaybackError(failure.localizedDescription, cleanup);
            }
        }
    }
    if (file >= 0) {
        close(file);
    }
    if (failure != nil) {
        if (error != NULL) {
            *error = failure;
        }
        return NO;
    }
    off_t padding = PaddingSize(info.st_size);
    printf("Played %" PRIdMAX " ASI transport packets at %u bps with %" PRIdMAX " null padding packets\n",
           (intmax_t)(info.st_size / NullPacketSize), bitrate, (intmax_t)(padding / NullPacketSize));
    return YES;
}

// Fill one USB-write block from the source callback; null-pad the remainder
// after EOF and verify every 188-byte sync byte in the finished block.
static NSError *FillBlock(NSMutableData *transfer, Dtu245AsiPacketSource source, void *user,
                          off_t blockStart, off_t *delivered, BOOL *eof,
                          BOOL (^shouldStop)(void))
{
    uint8_t *bytes = transfer.mutableBytes;
    size_t filled = 0;
    while (filled < UsbWriteSize) {
        if (StopRequested(shouldStop)) {
            return PlaybackError(@"Playback interrupted", nil);
        }
        int count = source(bytes + filled, UsbWriteSize - filled, user);
        if (count < 0) {
            return PlaybackError(@"The transport source failed", nil);
        }
        if (count == 0) {
            *eof = YES;
            break;
        }
        filled += (size_t)count;
        *delivered += (off_t)count;
    }
    const uint8_t nullHeader[] = {0x47, 0x1f, 0xff, 0x10};
    memset(bytes + filled, 0xff, UsbWriteSize - filled);
    for (size_t packet = filled; packet < UsbWriteSize; packet += NullPacketSize) {
        memcpy(bytes + packet, nullHeader, sizeof(nullHeader));
    }
    for (size_t packet = 0; packet < UsbWriteSize; packet += NullPacketSize) {
        if (bytes[packet] != 0x47) {
            return PlaybackError([NSString stringWithFormat:
                @"Missing MPEG-TS sync byte at byte %" PRIdMAX,
                (intmax_t)(blockStart + (off_t)packet)], nil);
        }
    }
    return nil;
}

// Same clock / FIFO / tail protocol as PlayPackets, fed from a callback.
static NSError *PlayPacketsStream(IOUSBHostDevice *device, IOUSBHostPipe *pipe,
                                  TxSettings settings, uint32_t bitrate, uint32_t bufferBytes,
                                  Dtu245AsiPacketSource source, void *user,
                                  BOOL (^shouldStop)(void))
{
    uint16_t base = settings.base;
    uint32_t packetMode = settings.idleControl & ~(TxPacketConfigMask | TxExternalClock |
                                                   TxLockToInput | TxDisabled);
    uint32_t hostSource = (settings.source & ~TxSourceMask) | TxHostSource;
    // DTAPI's legacy 188-byte ASI output uses a 32-bit phase increment at 216 MHz.
    uint32_t phase = (uint32_t)((((uint64_t)bitrate << 32) + AsiClockReference / 2) /
                                AsiClockReference);
    NSError *cause = nil;
    if ((settings.fifoSize != settings.configuredFifoSize &&
         !Dtu245WriteRegister(device, base + TxFifoSize, settings.configuredFifoSize, &cause)) ||
        (settings.source != hostSource &&
         !Dtu245WriteRegister(device, base + TxSource, hostSource, &cause)) ||
        !Dtu245WriteRegister(device, base + TxControl, packetMode, &cause) ||
        !Dtu245WriteRegister(device, base + TxClock, phase, &cause) ||
        !Dtu245Control(device, 0x40, TxClearFifo, 0, 0, NULL, 0, &cause) ||
        !Dtu245WriteRegister(device, base + TxControl, packetMode | TxHold, &cause)) {
        return PlaybackError(@"Could not configure 188-byte ASI output", cause);
    }
    uint32_t holdReadback = 0;
    if (!Dtu245ReadRegister(device, base + TxControl, &holdReadback, &cause) ||
        (holdReadback & (TxStateMask | TxPacketConfigMask)) != TxHold) {
        return PlaybackError(@"The output did not enter ASI 188 HOLD mode", cause);
    }

    BOOL sending = NO;
    BOOL eof = NO;
    off_t delivered = 0;
    NSMutableData *transfer = [NSMutableData dataWithLength:UsbWriteSize];
    for (off_t offset = 0; ; ) {
        @autoreleasepool {
            if (StopRequested(shouldStop)) {
                return PlaybackError(@"Playback interrupted", nil);
            }
            NSError *failure = FillBlock(transfer, source, user, offset, &delivered, &eof,
                                         shouldStop);
            if (failure != nil) {
                return failure;
            }
            if (sending) {
                failure = WaitForFifo(device, base, bufferBytes - UsbWriteSize, NO, bitrate,
                                      shouldStop);
                if (failure != nil) {
                    return failure;
                }
            }
            NSUInteger sent = 0;
            if (![pipe sendIORequestWithData:transfer bytesTransferred:&sent
                           completionTimeout:2.0 error:&cause]) {
                return PlaybackError(@"Could not write ASI data to USB endpoint 0x02", cause);
            }
            if (sent != UsbWriteSize) {
                return PlaybackError([NSString stringWithFormat:
                    @"USB wrote %lu of %u bytes", (unsigned long)sent, (unsigned)UsbWriteSize],
                                     nil);
            }
            offset += UsbWriteSize;
            if (!sending && (offset >= bufferBytes || eof)) {
                if (StopRequested(shouldStop)) {
                    return PlaybackError(@"Playback interrupted", nil);
                }
                uint32_t load = 0;
                for (unsigned attempt = 0; attempt < 20 && load == 0; attempt++) {
                    if (!Dtu245ReadRegister(device, base + TxFifoLoad, &load, &cause)) {
                        return PlaybackError(@"Could not verify the transmit FIFO prefill", cause);
                    }
                    if (load == 0) {
                        [NSThread sleepForTimeInterval:0.005];
                    }
                }
                if (load == 0) {
                    return PlaybackError(@"The transmit FIFO stayed empty after USB prefill", nil);
                }
                if (!Dtu245WriteRegister(device, base + TxControl, packetMode | TxSend, &cause)) {
                    return PlaybackError(@"Could not start ASI output", cause);
                }
                sending = YES;
            }
            if (eof) {
                break;
            }
        }
    }

    // Same exit protocol as file playback: drain to the exit-load threshold,
    // then let the queued tail serialize. (The tail is shorter than a full
    // null block when EOF lands mid-block.)
    NSError *failure = WaitForFifo(device, base, TxExitLoad - 1, YES, bitrate, shouldStop);
    if (failure != nil) {
        return failure;
    }
    NSTimeInterval tail = Now() + (TxExitLoad + NullPacketSize + 32.0) * 8.0 / bitrate;
    while (!StopRequested(shouldStop) && Now() < tail) {
        [NSThread sleepForTimeInterval:MIN(0.02, MAX(0.0, tail - Now()))];
    }
    if (StopRequested(shouldStop)) {
        return PlaybackError(@"Playback interrupted", nil);
    }
    printf("Played %" PRIdMAX " ASI transport packets from the source at %u bps\n",
           (intmax_t)(delivered / NullPacketSize), bitrate);
    return nil;
}

BOOL Dtu245PlayAsiStream(IOUSBHostDevice *device, IOUSBHostPipe *pipe, uint16_t revision,
                         Dtu245AsiPacketSource source, void *user, uint32_t bitrate,
                         BOOL (^shouldStop)(void), NSError **error)
{
    NSError *failure = nil;
    if (source == NULL || pipe == nil || device == nil) {
        failure = PlaybackError(@"Playback needs a transport source and a USB output pipe", nil);
    } else if (bitrate == 0 || bitrate > MaximumAsiBitrate) {
        failure = PlaybackError(@"ASI playback bitrate must be from 1 to 214000000 bits per second",
                                nil);
    } else if (StopRequested(shouldStop)) {
        failure = PlaybackError(@"Playback interrupted", nil);
    } else {
        // Keep up to a quarter second queued, with room for at least two USB writes.
        uint32_t bufferBytes = MIN(MaximumPrefill, MAX(2 * UsbWriteSize, bitrate / 32));
        bufferBytes -= bufferBytes % UsbWriteSize;
        TxSettings original = {0};
        failure = ReadTxSettings(device, revision, bufferBytes, &original);
        if (failure == nil && StopRequested(shouldStop)) {
            failure = PlaybackError(@"Playback interrupted", nil);
        }
        if (failure == nil) {
            failure = PlayPacketsStream(device, pipe, original, bitrate, bufferBytes, source,
                                        user, shouldStop);
            NSError *cleanup = RestoreTxSettings(device, original);
            if (cleanup != nil) {
                failure = failure == nil ? cleanup
                                         : PlaybackError(failure.localizedDescription, cleanup);
            }
        }
    }
    if (failure != nil && error != NULL) {
        *error = failure;
    }
    return failure == nil;
}
