// Managed by kosako/dotfiles (streamdeck-heal module, #653).
//
// streamdeck-reenum: ask macOS to enumerate the Stream Deck MK.2 (USB vendor
// 4057, product 165) again, as unplugging and plugging it back in would.
// When the device's control channel has gone out of step, the Stream Deck
// app fails to read its firmware version on the next wake ("Preheat ...
// Read FW version: FAILED") and drops it until it is replugged; a new
// enumeration clears that (measured twice, 2026-11-26 and 11-27: the device
// came back under a new registry id, and the app connected to it again on
// its own, with no app restart). See docs/streamdeck.md.
//
// Usage:
//   streamdeck-reenum                    list each matching device's
//                                        registry id; opens nothing
//   streamdeck-reenum --reenumerate ID   open the device whose registry id
//                                        is ID and ask for a new
//                                        enumeration (USBDeviceReEnumerate),
//                                        only when it is the one matching
//                                        device on the bus
//
// ID is written as the listing prints it: "0x" and 1 to 16 lowercase hex
// digits, with no leading zero; anything else is a usage error, told before
// the registry is searched. The caller lists first, checks that there is
// one device, and passes its id: a device added or swapped in between is
// then never opened (sweep #714).
//
// Output, one line each: "found registry id 0x<hex>" per device (or
// "registry id: 0x<kern_return_t>" for one whose id could not be read: no
// id is made up), and with --reenumerate "open: 0x<kern_return_t>" and
// "reenumerate: 0x<...>", or "not the one device: 0x<hex>". The registry
// id is the IORegistry entry's id, not the device's serial number; nothing
// else of the device is printed.
// Exit status: 0 done, 1 an open or the re-enumeration failed, 2 the
// registry could not be searched, a matching device's id could not be
// read, or the search was cut short ("match: iterator invalid", the
// registry changed under it: not every device was counted), nothing
// opened, 3 (listing) no matching device, 4
// (--reenumerate) the matching devices are not just the one with ID (none,
// another one, or more than one: nothing is opened), 64 usage.
//
// Built by scripts/streamdeck-heal-build.sh (a person runs it; chezmoi apply
// never builds): no root, IOKit and CoreFoundation only.
#include <stdint.h>
#include <stdio.h>
#include <string.h>
#include <CoreFoundation/CoreFoundation.h>
#include <IOKit/IOKitLib.h>
#include <IOKit/IOCFPlugIn.h>
#include <IOKit/usb/IOUSBLib.h>

enum { kVendor = 4057, kProduct = 165 };

static int reenumerate(io_service_t service) {
  IOCFPlugInInterface **plug = NULL;
  SInt32 score = 0;
  kern_return_t kr = IOCreatePlugInInterfaceForService(service, kIOUSBDeviceUserClientTypeID,
                                                       kIOCFPlugInInterfaceID, &plug, &score);
  if (kr != KERN_SUCCESS || plug == NULL) {
    printf("plugin: 0x%x\n", kr);
    return 1;
  }
  IOUSBDeviceInterface245 **dev = NULL;
  HRESULT hr = (*plug)->QueryInterface(plug, CFUUIDGetUUIDBytes(kIOUSBDeviceInterfaceID245),
                                       (LPVOID *)&dev);
  (*plug)->Release(plug);
  if (hr != S_OK || dev == NULL) {
    printf("query interface: 0x%x\n", (unsigned int)hr);
    return 1;
  }
  int rc = 0;
  kr = (*dev)->USBDeviceOpen(dev);
  printf("open: 0x%x\n", kr);
  if (kr == kIOReturnSuccess) {
    kr = (*dev)->USBDeviceReEnumerate(dev, 0);
    printf("reenumerate: 0x%x\n", kr);
    if (kr != kIOReturnSuccess) {
      rc = 1;
    }
    (*dev)->USBDeviceClose(dev);
  } else {
    rc = 1;
  }
  (*dev)->Release(dev);
  return rc;
}

// parse_id TEXT OUT — whether TEXT is a registry id as the listing prints
// it ("0x", then 1 to 16 lowercase hex digits with no leading zero, "0x0"
// alone being zero); its value goes to OUT.
static int parse_id(const char *text, uint64_t *out) {
  if (strncmp(text, "0x", 2) != 0) {
    return 0;
  }
  const char *digits = text + 2;
  size_t n = strlen(digits);
  if (n < 1 || n > 16 || (n > 1 && digits[0] == '0')) {
    return 0;
  }
  uint64_t value = 0;
  for (size_t i = 0; i < n; i++) {
    char c = digits[i];
    unsigned int d;
    if (c >= '0' && c <= '9') {
      d = (unsigned int)(c - '0');
    } else if (c >= 'a' && c <= 'f') {
      d = (unsigned int)(c - 'a') + 10;
    } else {
      return 0;
    }
    value = (value << 4) | d;
  }
  *out = value;
  return 1;
}

int main(int argc, char **argv) {
  int doit = 0;
  uint64_t want = 0;
  if (argc == 3 && strcmp(argv[1], "--reenumerate") == 0 && parse_id(argv[2], &want)) {
    doit = 1;
  } else if (argc != 1) {
    fprintf(stderr, "usage: streamdeck-reenum [--reenumerate 0x<registry id>]\n");
    return 64;
  }
  int vendor = kVendor, product = kProduct;
  CFMutableDictionaryRef match = IOServiceMatching("IOUSBHostDevice");
  if (match == NULL) {
    printf("match: no dictionary\n");
    return 2;
  }
  CFNumberRef v = CFNumberCreate(NULL, kCFNumberIntType, &vendor);
  CFNumberRef p = CFNumberCreate(NULL, kCFNumberIntType, &product);
  CFDictionarySetValue(match, CFSTR("idVendor"), v);
  CFDictionarySetValue(match, CFSTR("idProduct"), p);
  CFRelease(v);
  CFRelease(p);
  io_iterator_t it = IO_OBJECT_NULL;
  // IOServiceGetMatchingServices consumes the matching dictionary.
  kern_return_t kr = IOServiceGetMatchingServices(kIOMainPortDefault, match, &it);
  if (kr != KERN_SUCCESS) {
    printf("match: 0x%x\n", kr);
    return 2;
  }
  // Every matching device is counted first; the one with the id asked for
  // is kept, and opened only when it is the only one, every id could be
  // read, and the search ran to its end. The service object is that
  // registry entry: a device that comes or goes after the count is not the
  // one opened.
  int found = 0, unread = 0, cut = 0, rc = 0;
  io_service_t service, target = IO_OBJECT_NULL;
  while ((service = IOIteratorNext(it)) != IO_OBJECT_NULL) {
    found++;
    uint64_t id = 0;
    kern_return_t idkr = IORegistryEntryGetRegistryEntryID(service, &id);
    if (idkr != KERN_SUCCESS) {
      printf("registry id: 0x%x\n", idkr);
      unread++;
    } else {
      printf("found registry id 0x%llx\n", (unsigned long long)id);
    }
    if (doit && idkr == KERN_SUCCESS && id == want && target == IO_OBJECT_NULL) {
      target = service;
    } else {
      IOObjectRelease(service);
    }
  }
  // IOIteratorNext gives 0 both at the end and when the registry changed
  // under the iterator; only a valid iterator has counted every device. A
  // search that found nothing may hand back no iterator at all: 0 devices.
  if (it != IO_OBJECT_NULL && !IOIteratorIsValid(it)) {
    printf("match: iterator invalid\n");
    cut = 1;
  }
  if (it != IO_OBJECT_NULL) {
    IOObjectRelease(it);
  }
  if (unread > 0 || cut) {
    rc = 2;
  } else if (doit) {
    if (found != 1 || target == IO_OBJECT_NULL) {
      printf("not the one device: 0x%llx\n", (unsigned long long)want);
      rc = 4;
    } else {
      rc = reenumerate(target);
    }
  } else if (found == 0) {
    printf("no device\n");
    rc = 3;
  }
  if (target != IO_OBJECT_NULL) {
    IOObjectRelease(target);
  }
  return rc;
}
