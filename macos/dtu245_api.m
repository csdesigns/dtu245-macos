#import "dtu245_api.h"
#import "dtu245_device.h"
#import "asi_receive.h"
#import "asi_playback.h"
#import "vpd.h"

#import <dispatch/dispatch.h>

#include <stdio.h>
#include <string.h>

static char g_openError[512];

@interface Dtu245DeviceImpl : NSObject
@property (strong) IOUSBHostDevice *device;
@property (strong) IOUSBHostInterface *interface;
@property (strong) IOUSBHostPipe *tx;
@property (strong) IOUSBHostPipe *rx;
@property (assign) Dtu245DeviceInfo info;
@property (copy) NSString *lastError;
@property (strong) dispatch_queue_t sessionQueue;
@property (atomic) BOOL sessionRunning;
@property (atomic) BOOL stopRequested;
@property (atomic) int sessionResult;
@end

@implementation Dtu245DeviceImpl
- (instancetype)init
{
    if ((self = [super init])) {
        _sessionQueue = dispatch_queue_create("local.dtu245.session", DISPATCH_QUEUE_SERIAL);
        _lastError = @"";
    }
    return self;
}
@end

int dtu245_version(void)
{
    return DTU245_API_VERSION;
}

int dtu245_probe(void (*cb)(const dtu245_device_info *info, void *user), void *user)
{
    __block int count = 0;
    Dtu245ForeachDevice(^(Dtu245DeviceInfo info) {
        dtu245_device_info c = {
            .location = info.location,
            .link_speed = info.linkSpeed,
            .product = info.product,
            .revision = info.revision,
            .cold_boot = info.hasStrings ? 0 : 1,
        };
        if (cb != NULL) {
            cb(&c, user);
        }
        count++;
    });
    return count;
}

struct dtu245_device *dtu245_open(uint32_t location)
{
    @autoreleasepool {
        g_openError[0] = '\0';
        BOOL ambiguous = NO;
        io_service_t service = Dtu245FindDevice(location, NULL, &ambiguous);
        if (service == IO_OBJECT_NULL) {
            snprintf(g_openError, sizeof(g_openError), "No DekTec DTU-245 found");
            return NULL;
        }
        if (ambiguous) {
            IOObjectRelease(service);
            snprintf(g_openError, sizeof(g_openError),
                     "Several DTU-245 devices found; pass a USB location (see dtu245_probe)");
            return NULL;
        }
        Dtu245DeviceImpl *impl = [[Dtu245DeviceImpl alloc] init];
        NSError *error = nil;
        IOUSBHostDevice *device = nil;
        IOUSBHostInterface *iface = nil;
        IOUSBHostPipe *tx = nil, *rx = nil;
        Dtu245DeviceInfo info;
        if (!Dtu245EnsureReady(service, &info, &device, &iface, &tx, &rx, &error)) {
            snprintf(g_openError, sizeof(g_openError), "%s",
                     (error.localizedDescription.UTF8String ?: "unknown error"));
            return NULL;
        }
        impl.info = info;
        impl.device = device;
        impl.interface = iface;
        impl.tx = tx;
        impl.rx = rx;
        // The opaque pointer keeps the object alive (ARC has no other
        // reference); dtu245_close() releases it back.
        const void *opaque = CFBridgingRetain(impl);
        return (struct dtu245_device *)(void *)opaque;
    }
}

const char *dtu245_open_error(void)
{
    return g_openError;
}

int dtu245_close(struct dtu245_device *dev)
{
    if (dev == NULL) {
        return 0;
    }
    Dtu245DeviceImpl *impl = (__bridge Dtu245DeviceImpl *)(void *)dev;
    __block BOOL running = NO;
    dispatch_sync(impl.sessionQueue, ^{
        running = impl.sessionRunning;
    });
    if (running) {
        impl.lastError = @"Stop the active session before closing";
        return 0;
    }
    [impl.interface destroy];
    [impl.device destroy];
    impl.rx = nil;
    impl.tx = nil;
    impl.interface = nil;
    impl.device = nil;
    CFRelease((CFTypeRef)impl);
    return 1;
}

int dtu245_status(struct dtu245_device *dev, dtu245_asi_status *status, char *serial,
                  size_t serial_len)
{
    Dtu245DeviceImpl *impl = (__bridge Dtu245DeviceImpl *)(void *)dev;
    memset(status, 0, sizeof(*status));
    status->input_mode_sdi = -1;
    status->receiver_active = -1;
    status->clock_detected = -1;
    status->asi_locked = -1;
    status->fifo_bytes = -1;

    NSError *error = nil;
    uint32_t control = 0;
    if (Dtu245ReadRegister(impl.device, 0, &control, &error)) {
        status->firmware = (control >> 8) & 0xff;
    }
    Dtu245AsiInputState state;
    if (Dtu245ReadAsiReceiveStatus(impl.device, impl.info.revision, &state, &error)) {
        status->input_mode_sdi = state.input_mode_sdi;
        status->receiver_active = state.receiver_active;
        status->fifo_bytes = (int32_t)state.fifo;
        status->clock_detected = state.clock_detected;
        status->asi_locked = state.asi_locked;
        status->packet_size = state.packet_size;
    }
    if (serial != NULL && serial_len > 0) {
        serial[0] = '\0';
        NSString *value = Dtu245ReadSerial(impl.device, impl.info.revision, &error);
        if (value != nil) {
            snprintf(serial, serial_len, "%s", value.UTF8String);
        }
    }
    return 0;
}

int dtu245_capture_start(struct dtu245_device *dev, dtu245_write_cb write, void *user,
                         uint32_t seconds)
{
    Dtu245DeviceImpl *impl = (__bridge Dtu245DeviceImpl *)(void *)dev;
    __block BOOL busy = NO;
    dispatch_sync(impl.sessionQueue, ^{
        busy = impl.sessionRunning;
    });
    if (busy || write == NULL) {
        impl.lastError = @"No session can start (busy or missing sink)";
        return -1;
    }
    impl.stopRequested = NO;
    impl.sessionResult = 0;
    impl.sessionRunning = YES;
    dispatch_async(impl.sessionQueue, ^{
        @autoreleasepool {
            NSError *error = nil;
            BOOL ok = Dtu245CaptureAsiStream(impl.device, impl.rx, impl.info.revision,
                                             (Dtu245AsiPacketSink)write, user, seconds,
                                             ^BOOL {
                                                 return impl.stopRequested;
                                             },
                                             nil, &error);
            impl.sessionResult = ok ? 0 : -1;
            impl.lastError = ok ? @"" : (error.localizedDescription ?: @"capture failed");
            impl.sessionRunning = NO;
        }
    });
    return 0;
}

int dtu245_capture_stop(struct dtu245_device *dev)
{
    Dtu245DeviceImpl *impl = (__bridge Dtu245DeviceImpl *)(void *)dev;
    __block BOOL running = NO;
    dispatch_sync(impl.sessionQueue, ^{
        running = impl.sessionRunning;
    });
    if (!running) {
        return -2;
    }
    impl.stopRequested = YES;
    dispatch_sync(impl.sessionQueue, ^{
        // Wait for the worker to finish.
    });
    return impl.sessionResult;
}

int dtu245_transmit(struct dtu245_device *dev, dtu245_read_cb read, void *user,
                    uint32_t bitrate)
{
    Dtu245DeviceImpl *impl = (__bridge Dtu245DeviceImpl *)(void *)dev;
    __block BOOL busy = NO;
    dispatch_sync(impl.sessionQueue, ^{
        busy = impl.sessionRunning;
    });
    if (busy || read == NULL) {
        impl.lastError = @"No session can start (busy or missing source)";
        return -1;
    }
    impl.stopRequested = NO;
    impl.sessionRunning = YES;
    NSError *error = nil;
    BOOL ok = Dtu245PlayAsiStream(impl.device, impl.tx, impl.info.revision,
                                  (Dtu245AsiPacketSource)read, user, bitrate, ^BOOL {
                                      return impl.stopRequested;
                                  },
                                  &error);
    impl.sessionRunning = NO;
    impl.lastError = ok ? @"" : (error.localizedDescription ?: @"transmit failed");
    return ok ? 0 : -1;
}

int dtu245_transmit_stop(struct dtu245_device *dev)
{
    Dtu245DeviceImpl *impl = (__bridge Dtu245DeviceImpl *)(void *)dev;
    impl.stopRequested = YES;
    return 0;
}

const char *dtu245_last_error(const struct dtu245_device *dev)
{
    Dtu245DeviceImpl *impl = (__bridge Dtu245DeviceImpl *)(void *)(uintptr_t)dev;
    return impl.lastError.UTF8String ?: "";
}
