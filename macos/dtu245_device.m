#import "dtu245_device.h"

#import "firmware.h"
#import "pld.h"

static uint64_t RegistryNumber(io_service_t service, CFStringRef key)
{
    CFTypeRef property = IORegistryEntryCreateCFProperty(service, key, kCFAllocatorDefault, 0);
    uint64_t value = 0;
    if (property != NULL) {
        if (CFGetTypeID(property) == CFNumberGetTypeID()) {
            CFNumberGetValue(property, kCFNumberSInt64Type, &value);
        }
        CFRelease(property);
    }
    return value;
}

Dtu245DeviceInfo Dtu245ReadDeviceInfo(io_service_t service)
{
    return (Dtu245DeviceInfo){
        .location = (uint32_t)RegistryNumber(service, CFSTR("locationID")),
        .session = RegistryNumber(service, CFSTR("sessionID")),
        .linkSpeed = (uint32_t)RegistryNumber(service, CFSTR("UsbLinkSpeed")),
        .product = (uint16_t)RegistryNumber(service, CFSTR("idProduct")),
        .revision = (uint16_t)RegistryNumber(service, CFSTR("bcdDevice")),
        .hasStrings = RegistryNumber(service, CFSTR("iManufacturer")) != 0 ||
                      RegistryNumber(service, CFSTR("iProduct")) != 0,
    };
}

void Dtu245PrintDeviceInfo(Dtu245DeviceInfo info)
{
    printf("%04x:%04x at 0x%08x, bcdDevice 0x%04x, %u Mb/s, %s\n",
           Dtu245VendorID, (unsigned)info.product, info.location, (unsigned)info.revision,
           info.linkSpeed / 1000000, info.hasStrings ? "FX2 firmware present" : "cold boot");
}

static io_iterator_t DeviceIterator(void)
{
    CFMutableDictionaryRef match = [IOUSBHostDevice
        createMatchingDictionaryWithVendorID:@(Dtu245VendorID)
                                   productID:nil
                                    bcdDevice:nil
                                  deviceClass:nil
                               deviceSubclass:nil
                               deviceProtocol:nil
                                        speed:nil
                               productIDArray:@[@(Dtu245ProductID), @(Dtu245AlternateProductID)]];
    io_iterator_t iterator = IO_OBJECT_NULL;
    IOServiceGetMatchingServices(kIOMainPortDefault, match, &iterator);
    return iterator;
}

void Dtu245ForeachDevice(void (^found)(Dtu245DeviceInfo info))
{
    io_iterator_t iterator = DeviceIterator();
    if (iterator == IO_OBJECT_NULL) {
        return;
    }
    io_service_t service;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        Dtu245DeviceInfo info = Dtu245ReadDeviceInfo(service);
        IOObjectRelease(service);
        found(info);
    }
    IOObjectRelease(iterator);
}

io_service_t Dtu245FindDevice(uint32_t location, void (^list)(Dtu245DeviceInfo info),
                              BOOL *ambiguous)
{
    io_iterator_t iterator = DeviceIterator();
    io_service_t selected = IO_OBJECT_NULL;
    *ambiguous = NO;
    if (iterator == IO_OBJECT_NULL) {
        return IO_OBJECT_NULL;
    }

    io_service_t service;
    while ((service = IOIteratorNext(iterator)) != IO_OBJECT_NULL) {
        Dtu245DeviceInfo info = Dtu245ReadDeviceInfo(service);
        if (location != 0 && info.location != location) {
            IOObjectRelease(service);
            continue;
        }
        if (list != NULL) {
            list(info);
        }
        if (selected == IO_OBJECT_NULL) {
            selected = service;
        } else {
            *ambiguous = YES;
            IOObjectRelease(service);
        }
    }
    IOObjectRelease(iterator);
    return selected;
}

IOUSBHostDevice *Dtu245OpenDevice(io_service_t service, NSError **error)
{
    return [[IOUSBHostDevice alloc] initWithIOService:service
                                            options:IOUSBHostObjectInitOptionsNone
                                              queue:nil
                                              error:error
                                    interestHandler:nil];
}

BOOL Dtu245LoadFx2(IOUSBHostDevice *device, uint16_t revision, NSError **error)
{
    const Dtu245Fx2Record *firmware = revision >= 6 ? Dtu245Fx2Rev6 : Dtu245Fx2Legacy;
    size_t count = revision >= 6 ? Dtu245Fx2Rev6Count : Dtu245Fx2LegacyCount;

    // CPUCS controls the FX2's 8051. Vendor request 0xa0 writes internal RAM.
    uint8_t reset = 1;
    if (!Dtu245Control(device, 0x40, 0xa0, 0xe600, 0, &reset, sizeof(reset), error)) {
        return NO;
    }
    for (size_t i = 0; i < count && firmware[i].type == 0; ++i) {
        Dtu245Fx2Record record = firmware[i];
        if (!Dtu245Control(device, 0x40, 0xa0, record.address, 0, record.data,
                           record.length, error)) {
            return NO;
        }
    }
    reset = 0;
    return Dtu245Control(device, 0x40, 0xa0, 0xe600, 0, &reset, sizeof(reset), error);
}

io_service_t Dtu245WaitForRuntime(Dtu245DeviceInfo cold)
{
    for (unsigned attempt = 0; attempt < 120; ++attempt) {
        BOOL ambiguous;
        io_service_t service = Dtu245FindDevice(cold.location, NULL, &ambiguous);
        if (service != IO_OBJECT_NULL) {
            Dtu245DeviceInfo info = Dtu245ReadDeviceInfo(service);
            if (!ambiguous && info.hasStrings && info.session != cold.session) {
                return service;
            }
            IOObjectRelease(service);
        }
        [NSThread sleepForTimeInterval:0.1];
    }
    return IO_OBJECT_NULL;
}

static IOUSBHostInterface *OpenInterface(IOUSBHostDevice *device, uint8_t number, NSError **error)
{
    // The service can register asynchronously after selecting the configuration.
    for (unsigned attempt = 0; attempt < 20; ++attempt) {
        io_iterator_t children = IO_OBJECT_NULL;
        if (IORegistryEntryGetChildIterator(device.ioService, kIOServicePlane, &children)
            == KERN_SUCCESS) {
            io_service_t child;
            while ((child = IOIteratorNext(children)) != IO_OBJECT_NULL) {
                if (IOObjectConformsTo(child, "IOUSBHostInterface") &&
                    RegistryNumber(child, CFSTR("bInterfaceNumber")) == number) {
                    IOUSBHostInterface *interface = [[IOUSBHostInterface alloc]
                        initWithIOService:child options:IOUSBHostObjectInitOptionsNone
                        queue:nil error:error interestHandler:nil];
                    IOObjectRelease(child);
                    IOObjectRelease(children);
                    return interface;
                }
                IOObjectRelease(child);
            }
            IOObjectRelease(children);
        }
        [NSThread sleepForTimeInterval:0.1];
    }
    if (error != NULL) {
        *error = [NSError errorWithDomain:@"DTU-245 USB" code:1
                                 userInfo:@{NSLocalizedDescriptionKey:
                                     @"USB streaming interface did not appear"}];
    }
    return nil;
}

IOUSBHostInterface *Dtu245OpenStreamingInterface(IOUSBHostDevice *device, NSError **error)
{
    const IOUSBConfigurationDescriptor *config =
        [device configurationDescriptorWithIndex:0 error:error];
    if (config == NULL) {
        return nil;
    }
    const IOUSBInterfaceDescriptor *interface = NULL;
    while ((interface = IOUSBGetNextInterfaceDescriptor(config,
                                   (const IOUSBDescriptorHeader *)interface)) != NULL) {
        BOOL bulkOut = NO;
        BOOL bulkIn = NO;
        const IOUSBEndpointDescriptor *endpoint = NULL;
        while ((endpoint = IOUSBGetNextEndpointDescriptor(config, interface,
                                  (const IOUSBDescriptorHeader *)endpoint)) != NULL) {
            if ((endpoint->bmAttributes & 3) == 2) {
                bulkOut |= endpoint->bEndpointAddress == Dtu245FirmwareEndpoint;
                bulkIn |= endpoint->bEndpointAddress == Dtu245ReceiveEndpoint;
            }
        }
        if (bulkOut && bulkIn) {
            if (device.configurationDescriptor == NULL &&
                ![device configureWithValue:config->bConfigurationValue
                            matchInterfaces:YES error:error]) {
                return nil;
            }
            IOUSBHostInterface *opened = OpenInterface(device, interface->bInterfaceNumber, error);
            const IOUSBInterfaceDescriptor *active = opened.interfaceDescriptor;
            if (opened != nil && (active == NULL ||
                                  active->bAlternateSetting != interface->bAlternateSetting) &&
                ![opened selectAlternateSetting:interface->bAlternateSetting error:error]) {
                [opened destroy];
                return nil;
            }
            return opened;
        }
    }
    if (error != NULL) {
        *error = [NSError errorWithDomain:@"DTU-245 USB" code:1
                                 userInfo:@{NSLocalizedDescriptionKey:
                                     @"USB configuration lacks bulk endpoints 0x02 and 0x86"}];
    }
    return nil;
}

static NSError *ReadyError(NSString *message, NSError *cause)
{
    if (cause == nil) {
        return [NSError errorWithDomain:@"DTU-245 USB" code:1
                               userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return [NSError errorWithDomain:@"DTU-245 USB" code:1
                            userInfo:@{NSLocalizedDescriptionKey:
                                           [NSString stringWithFormat:@"%@ (%@)", message,
                                                                                cause.localizedDescription],
                                       NSUnderlyingErrorKey: cause}];
}

BOOL Dtu245EnsureReady(io_service_t service, Dtu245DeviceInfo *info,
                       IOUSBHostDevice **device, IOUSBHostInterface **interface,
                       IOUSBHostPipe **firmwarePipe, IOUSBHostPipe **receivePipe,
                       NSError **error)
{
    NSError *failure = nil;
    IOUSBHostDevice *opened = nil;
    IOUSBHostInterface *openedInterface = nil;
    IOUSBHostPipe *tx = nil, *rx = nil;
    Dtu245DeviceInfo runtime = Dtu245ReadDeviceInfo(service);
    if (runtime.revision < 6 && runtime.product == Dtu245AlternateProductID) {
        runtime.revision = 6;
    }

    opened = Dtu245OpenDevice(service, &failure);
    IOObjectRelease(service);
    if (opened == nil) {
        failure = ReadyError(@"Could not open the DTU-245", failure);
        goto fail;
    }

    if (!runtime.hasStrings) {
        if (runtime.product != Dtu245ProductID) {
            [opened destroy];
            failure = [NSError
                errorWithDomain:@"DTU-245 USB"
                           code:1
                     userInfo:@{NSLocalizedDescriptionKey:
                                    [NSString stringWithFormat:
                                        @"Unexpected product ID in cold boot: 0x%04x",
                                         (unsigned)runtime.product]}];
            goto fail;
        }
        printf("Loading FX2 firmware into RAM for hardware revision %u...\n",
               (unsigned)runtime.revision);
        if (!Dtu245LoadFx2(opened, runtime.revision, &failure)) {
            [opened destroy];
            failure = ReadyError(@"Could not load the FX2 firmware; reconnect USB before retrying",
                                 failure);
            goto fail;
        }
        [opened destroy];
        service = Dtu245WaitForRuntime(runtime);
        if (service == IO_OBJECT_NULL) {
            failure = [NSError
                errorWithDomain:@"DTU-245 USB"
                           code:1
                     userInfo:@{NSLocalizedDescriptionKey:
                                    [NSString stringWithFormat:
                                        @"Timed out waiting for FX2 re-enumeration at 0x%08x",
                                         runtime.location]}];
            goto fail;
        }
        runtime = Dtu245ReadDeviceInfo(service);
        Dtu245PrintDeviceInfo(runtime);
        opened = Dtu245OpenDevice(service, &failure);
        IOObjectRelease(service);
        if (opened == nil) {
            failure = ReadyError(@"Could not open the re-enumerated DTU-245", failure);
            goto fail;
        }
    }

    openedInterface = Dtu245OpenStreamingInterface(opened, &failure);
    if (openedInterface == nil) {
        failure = ReadyError(@"Could not open the DTU-245 USB streaming interface", failure);
        [opened destroy];
        goto fail;
    }
    tx = [openedInterface copyPipeWithAddress:Dtu245FirmwareEndpoint error:&failure];
    if (tx == nil) {
        failure = ReadyError(@"Could not open bulk OUT 0x02", failure);
        [openedInterface destroy];
        [opened destroy];
        goto fail;
    }
    rx = [openedInterface copyPipeWithAddress:Dtu245ReceiveEndpoint error:&failure];
    if (rx == nil) {
        failure = ReadyError(@"Could not open bulk IN 0x86", failure);
        [openedInterface destroy];
        [opened destroy];
        goto fail;
    }

    uint32_t control = 0;
    if (!Dtu245ReadRegister(opened, 0, &control, NULL) || ((control >> 16) & 0xff) != 245) {
        printf("Loading FPGA firmware for hardware revision %u...\n", (unsigned)runtime.revision);
        if (!Dtu245LoadPld(opened, tx, runtime.revision, &failure)) {
            failure = ReadyError(@"Could not load the FPGA firmware", failure);
            [openedInterface destroy];
            [opened destroy];
            goto fail;
        }
        if (!Dtu245ReadRegister(opened, 0, &control, &failure)) {
            failure = ReadyError(@"Could not read the FPGA general control register", failure);
            [openedInterface destroy];
            [opened destroy];
            goto fail;
        }
    }
    printf("FPGA reports DTU-%u, firmware version %u (GENCTRL 0x%08x)\n",
           (control >> 16) & 0xff, (control >> 8) & 0xff, control);
    printf("Bulk endpoints available: OUT 0x%02x, IN 0x%02x\n",
           Dtu245FirmwareEndpoint, Dtu245ReceiveEndpoint);

    *info = runtime;
    *device = opened;
    *interface = openedInterface;
    *firmwarePipe = tx;
    *receivePipe = rx;
    return YES;

fail:
    if (error != NULL) {
        *error = failure;
    }
    return NO;
}
