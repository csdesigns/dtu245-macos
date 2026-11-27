#import "usb.h"

#include <libkern/OSByteOrder.h>

BOOL Dtu245Control(IOUSBHostDevice *device, uint8_t requestType, uint8_t request,
                   uint16_t value, uint16_t index, void *bytes, uint16_t length,
                   NSError **error)
{
    IOUSBDeviceRequest setup = {
        .bmRequestType = requestType,
        .bRequest = request,
        .wValue = OSSwapHostToLittleInt16(value),
        .wIndex = OSSwapHostToLittleInt16(index),
        .wLength = OSSwapHostToLittleInt16(length),
    };
    BOOL input = (requestType & 0x80) != 0;
    NSMutableData *data = nil;
    if (length != 0) {
        data = input ? [NSMutableData dataWithLength:length]
                     : [NSMutableData dataWithBytes:bytes length:length];
    }

    NSError *cause = nil;
    NSUInteger transferred = 0;
    BOOL sent;
    // A loopback uses both bulk endpoints at once. Keep EP0 requests in order.
    @synchronized (device) {
        sent = [device sendDeviceRequest:setup
                                    data:data
                        bytesTransferred:&transferred
                       completionTimeout:2.0
                                   error:&cause];
    }
    if (!sent || transferred != length) {
        if (error != NULL) {
            NSString *detail = cause.localizedDescription;
            if (detail == nil) {
                detail = [NSString stringWithFormat:@"transferred %lu of %u bytes",
                          (unsigned long)transferred, (unsigned)length];
            }
            NSString *message = [NSString stringWithFormat:
                                 @"USB request 0x%02x (value 0x%04x): %@",
                                 (unsigned)request, (unsigned)value, detail];
            NSDictionary *info = @{NSLocalizedDescriptionKey: message};
            if (cause != nil) {
                info = @{NSLocalizedDescriptionKey: message, NSUnderlyingErrorKey: cause};
            }
            *error = [NSError errorWithDomain:@"DTU-245 USB" code:request
                                     userInfo:info];
        }
        return NO;
    }

    if (input && length != 0) {
        memcpy(bytes, data.bytes, length);
    }
    return YES;
}

BOOL Dtu245ReadRegister(IOUSBHostDevice *device, uint16_t address, uint32_t *value,
                        NSError **error)
{
    uint32_t data;
    if (!Dtu245Control(device, 0xc0, 0x91, address, 0, &data, sizeof(data), error)) {
        return NO;
    }
    *value = OSSwapLittleToHostInt32(data);
    return YES;
}

BOOL Dtu245WriteRegister(IOUSBHostDevice *device, uint16_t address, uint32_t value,
                         NSError **error)
{
    uint32_t data = OSSwapHostToLittleInt32(value);
    return Dtu245Control(device, 0x40, 0x90, address, 0, &data, sizeof(data), error);
}
