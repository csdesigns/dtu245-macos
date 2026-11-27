#import "vpd.h"

#import "usb.h"

// DTU-245 VPD follows DtuPropertyStore.c and the read path in Eeprom.c and Vpd.c.
enum {
    VendorRead = 0xc0,
    ReadEeprom = 0x84,
    EepromReadBlockSize = 64,
    ReadOnlySize = 0x100,
    ProductIdOffset = 0x58,
    ProductIdTag = 0x82,
    ReadOnlyTag = 0x90,
    EntryHeaderSize = 3,
};

static NSString *SerialError(NSError **error, NSString *message)
{
    if (error != NULL) {
        *error = [NSError errorWithDomain:@"DTU-245 VPD" code:1
                                 userInfo:@{NSLocalizedDescriptionKey: message}];
    }
    return nil;
}

static BOOL IsKeywordByte(uint8_t byte)
{
    return (byte >= '0' && byte <= '9') || (byte >= 'A' && byte <= 'Z') || byte == '_';
}

static NSString *ParseSerial(const uint8_t data[ReadOnlySize], NSError **error)
{
    size_t id = data[ProductIdOffset] == ProductIdTag ? ProductIdOffset : 0;
    if (data[id] != ProductIdTag) {
        return SerialError(error, @"The EEPROM does not contain a VPD product ID");
    }

    size_t readOnly = id + EntryHeaderSize + data[id + 1] + ((size_t)data[id + 2] << 8);
    if (readOnly > ReadOnlySize - EntryHeaderSize || data[readOnly] != ReadOnlyTag) {
        return SerialError(error, @"The EEPROM VPD read-only section is missing or malformed");
    }

    // Like DekTec's reader, bound the keyword walk by the physical start of writable VPD.
    for (size_t item = readOnly + EntryHeaderSize; item <= ReadOnlySize - EntryHeaderSize;) {
        if (!IsKeywordByte(data[item]) || !IsKeywordByte(data[item + 1])) {
            break;
        }
        size_t length = data[item + 2];
        size_t value = item + EntryHeaderSize;
        if (length > ReadOnlySize - value) {
            return SerialError(error, @"A VPD keyword extends beyond the read-only section");
        }
        if (data[item] == 'S' && data[item + 1] == 'N') {
            if (length == 0) {
                return SerialError(error, @"The EEPROM VPD serial number is empty");
            }
            for (size_t i = 0; i < length; ++i) {
                if (data[value + i] < '0' || data[value + i] > '9') {
                    return SerialError(error, @"The EEPROM VPD serial number is not decimal");
                }
            }
            return [[NSString alloc] initWithBytes:data + value length:length
                                           encoding:NSASCIIStringEncoding];
        }
        item = value + length;
    }
    return SerialError(error, @"The EEPROM VPD read-only section has no SN keyword");
}

NSString *Dtu245ReadSerial(IOUSBHostDevice *device, uint16_t revision, NSError **error)
{
    // Revisions 0–5 have 512 bytes of EEPROM VPD, revisions 6+ have 1536 in 2048 bytes.
    // Both layouts reserve the first 256 bytes for read-only VPD and place SN there.
    (void)revision;
    uint8_t data[ReadOnlySize];
    for (uint16_t offset = 0; offset < sizeof(data); offset += EepromReadBlockSize) {
        if (!Dtu245Control(device, VendorRead, ReadEeprom, offset, 0, data + offset,
                           EepromReadBlockSize, error)) {
            return nil;
        }
    }
    return ParseSerial(data, error);
}
