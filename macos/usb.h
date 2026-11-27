#import <IOUSBHost/IOUSBHost.h>

enum {
    Dtu245VendorID = 0x1297,
    Dtu245ProductID = 0x022d,
    Dtu245AlternateProductID = 0x422d,
    Dtu245FirmwareEndpoint = 0x02,
    Dtu245ReceiveEndpoint = 0x86,
};

BOOL Dtu245Control(IOUSBHostDevice *device, uint8_t requestType, uint8_t request,
                   uint16_t value, uint16_t index, void *bytes, uint16_t length,
                   NSError **error);
BOOL Dtu245ReadRegister(IOUSBHostDevice *device, uint16_t address, uint32_t *value,
                        NSError **error);
BOOL Dtu245WriteRegister(IOUSBHostDevice *device, uint16_t address, uint32_t value,
                         NSError **error);
