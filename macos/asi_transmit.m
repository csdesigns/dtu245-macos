#import "asi_transmit.h"
#import "usb.h"

// DTU-245 register bases and capabilities are in DtuPropertyStore.c. The TX register
// layout is in DtRegs.h and the USB FIFO clear request is in DtuVendorCmds.h.
enum {
    TxControlOffset = 0x04,
    TxSourceOffset = 0x10,
    TxFifoLoadOffset = 0x18,
    TxSourceMask = 0x0f,
    TxHostSource = 1,
    TxStateMask = 0x60,
    TxIdle = 0,
    TxHold = 0x20,
    // Clear packet format, burst, stuffing, SDI, and transmit-on-time settings for ASI 188.
    TxPacketConfigMask = 0xd600001f,
    TxCommandMask = 0x00c00000,
    FifoClearRequest = 0x56,
    PacketBytes = 188,
    TestBytes = 256 * PacketBytes,
    FifoInitialCountOffset = 32,
};

static BOOL TxError(NSError **error, NSString *message)
{
    if (error != NULL) {
        *error = [NSError errorWithDomain:@"DTU-245 ASI transmit" code:1
                                 userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return NO;
}

static BOOL SendTestPackets(IOUSBHostPipe *pipe, NSMutableData *data, NSError **error)
{
    NSUInteger transferred = 0;
    if (![pipe sendIORequestWithData:data bytesTransferred:&transferred
                   completionTimeout:2.0 error:error]) {
        return NO;
    }
    if (transferred != TestBytes) {
        return TxError(error, [NSString stringWithFormat:@"USB wrote %lu of %u test bytes",
                               (unsigned long)transferred, (unsigned)TestBytes]);
    }
    return YES;
}

static BOOL WaitForFifoLoad(IOUSBHostDevice *device, uint16_t fifoRegister, uint32_t minimum,
                            uint32_t maximum, uint32_t *load, NSError **error)
{
    for (unsigned attempt = 0; attempt < 50; attempt++) {
        if (!Dtu245ReadRegister(device, fifoRegister, load, error)) {
            return NO;
        }
        if (*load >= minimum) {
            if (*load <= maximum) {
                return YES;
            }
            break;
        }
        [NSThread sleepForTimeInterval:0.010];
    }
    return TxError(error, [NSString stringWithFormat:
                           @"The transmit FIFO reports %u bytes, expected %u to %u",
                           *load, minimum, maximum]);
}

static BOOL WriteTestPackets(IOUSBHostDevice *device, IOUSBHostPipe *pipe,
                             uint16_t fifoRegister, uint16_t revision, NSError **error)
{
    // A 256-packet transfer is also a multiple of the driver's 1024-byte alignment.
    NSMutableData *data = [NSMutableData dataWithLength:TestBytes];
    uint8_t *bytes = data.mutableBytes;
    memset(bytes, 0xff, TestBytes);
    const uint8_t nullPacketHeader[] = {0x47, 0x1f, 0xff, 0x10};
    for (size_t offset = 0; offset < TestBytes; offset += PacketBytes) {
        memcpy(bytes + offset, nullPacketHeader, sizeof(nullPacketHeader));
    }

    // A rev-5 unit reported one 32-byte block fewer on the first transfer in HOLD.
    // Require the second transfer to increase the FIFO count by its full USB length.
    uint32_t firstLoad = 0;
    uint32_t initialOffset = revision == 5 ? FifoInitialCountOffset : 0;
    if (!SendTestPackets(pipe, data, error) ||
        !WaitForFifoLoad(device, fifoRegister, TestBytes - initialOffset,
                         TestBytes, &firstLoad, error) ||
        !SendTestPackets(pipe, data, error)) {
        return NO;
    }
    uint32_t expected = firstLoad + TestBytes;
    uint32_t secondLoad = 0;
    if (!WaitForFifoLoad(device, fifoRegister, expected, expected, &secondLoad, error)) {
        return NO;
    }
    printf("Transmit FIFO counts after each %u-byte USB write: %u, %u\n",
           (unsigned)TestBytes, firstLoad, secondLoad);
    return YES;
}

BOOL Dtu245TestAsiTransmitFifo(IOUSBHostDevice *device, IOUSBHostPipe *pipe,
                              uint16_t revision, NSError **error)
{
    uint32_t identity = 0;
    if (!Dtu245ReadRegister(device, 0, &identity, error)) {
        return NO;
    }
    unsigned int firmware = (identity >> 8) & 0xff;
    BOOL newerHardware = revision >= 6;
    if (((identity >> 16) & 0xff) != 245 || firmware != (newerHardware ? 2 : 9)) {
        return TxError(error, [NSString stringWithFormat:
            @"The ASI transmit FIFO test does not recognize this FPGA (general control 0x%08x, USB revision %u)",
            identity, (unsigned)revision]);
    }

    uint16_t base = newerHardware ? 0x180 : 0x80;
    uint16_t controlRegister = base + TxControlOffset;
    uint16_t sourceRegister = base + TxSourceOffset;
    uint16_t fifoRegister = base + TxFifoLoadOffset;
    uint32_t control = 0;
    uint32_t source = 0;
    uint32_t load = 0;
    if (!Dtu245ReadRegister(device, controlRegister, &control, error) ||
        !Dtu245ReadRegister(device, fifoRegister, &load, error) ||
        !Dtu245ReadRegister(device, sourceRegister, &source, error)) {
        return NO;
    }
    if ((control & TxStateMask) != TxIdle || load != 0) {
        return TxError(error, @"The ASI transmit FIFO test requires an idle output and an empty FIFO");
    }

    // Avoid replaying the self-clearing FIFO clear and reset bits in a register write.
    uint32_t idleControl = control & ~TxCommandMask;
    uint32_t holdControl = (idleControl & ~(TxStateMask | TxPacketConfigMask)) | TxHold;
    uint32_t hostSource = (source & ~TxSourceMask) | TxHostSource;
    NSError *testError = nil;
    uint32_t actualControl = 0;
    BOOL configured = (source == hostSource || Dtu245WriteRegister(device, sourceRegister,
                                                                   hostSource, &testError)) &&
                      Dtu245WriteRegister(device, controlRegister, holdControl, &testError) &&
                      Dtu245ReadRegister(device, controlRegister, &actualControl, &testError);
    BOOL passed = NO;
    if (configured) {
        if ((actualControl & (TxStateMask | TxPacketConfigMask)) == TxHold) {
            passed = WriteTestPackets(device, pipe, fifoRegister, revision, &testError);
        } else {
            TxError(&testError, @"The output did not enter ASI 188 HOLD mode");
        }
    }

    // Always attempt each cleanup step after touching the channel, even after a short write.
    NSError *clearError = nil;
    NSError *idleError = nil;
    NSError *sourceError = nil;
    BOOL cleared = Dtu245Control(device, 0x40, FifoClearRequest, 0, 0, NULL, 0, &clearError);
    BOOL idled = Dtu245WriteRegister(device, controlRegister, idleControl, &idleError);
    BOOL restored = source == hostSource || Dtu245WriteRegister(device, sourceRegister,
                                                               source, &sourceError);
    if (!cleared || !idled || !restored) {
        NSError *cleanupError = clearError ?: idleError ?: sourceError;
        return TxError(error, [NSString stringWithFormat:@"ASI transmit cleanup failed (%@). %@",
                               cleanupError.localizedDescription ?: @"USB error",
                               testError.localizedDescription ?: @""]);
    }
    if (!Dtu245ReadRegister(device, fifoRegister, &load, error)) {
        return NO;
    }
    if (load != 0) {
        return TxError(error, [NSString stringWithFormat:@"The transmit FIFO still contains %u bytes after clearing", load]);
    }
    if (!passed && error != NULL) {
        *error = testError;
    }
    return passed;
}
