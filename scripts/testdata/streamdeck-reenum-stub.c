// Test harness for system/streamdeck-heal/reenum.c (sweep #714), built and
// run by scripts/test-streamdeck-heal.sh on macOS. It includes the tool's
// source with every IOKit call the tool makes renamed to a stub below, and
// is linked without the IOKit framework: a call the stubs do not cover
// fails to link, so no case reaches the registry or a device, whatever the
// source does. Its own main sets up the devices the stubs list and runs the
// tool's main, so the tool's own checks decide what is opened.
//
// Usage: streamdeck-reenum-stub DEVICES OPEN [ARG...]
//   DEVICES  "-" for none, "search-fails" for a search that fails,
//            "null-iterator" for one that succeeds with no iterator, or the
//            matching devices' registry ids in the order the registry
//            lists them, comma separated ("!" for one whose id cannot be
//            read, "~" where the registry changes under the iterator: it
//            gives no more devices and is no longer valid)
//   OPEN     how opening goes: ok, plugin-fails, open-fails or
//            reenumerate-fails
//   ARG...   the tool's arguments
// The tool's own output is left as it is. The stubs write one line to
// stderr for each call that reaches the registry or a device ("stub:
// search", "stub: valid?" when the iterator's validity is asked, "stub:
// plugin 0x<id>", "stub: open 0x<id>", "stub: reenumerate 0x<id>", "stub:
// close 0x<id>", "stub: release of no object" when no object is released),
// and last "stub: unreleased <n>", the objects handed out and not released. Exit status: the tool's, or 99 for
// a usage error of the harness.
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#define kIOMainPortDefault stub_main_port
#define IOServiceMatching stub_IOServiceMatching
#define IOServiceGetMatchingServices stub_IOServiceGetMatchingServices
#define IOIteratorNext stub_IOIteratorNext
#define IOIteratorIsValid stub_IOIteratorIsValid
#define IORegistryEntryGetRegistryEntryID stub_IORegistryEntryGetRegistryEntryID
#define IOObjectRelease stub_IOObjectRelease
#define IOCreatePlugInInterfaceForService stub_IOCreatePlugInInterfaceForService
#define main reenum_main
#include "reenum.c"
#undef main

enum { kStubMax = 8, kStubIterator = 1000 };

const mach_port_t stub_main_port = MACH_PORT_NULL;
static int stub_count = 0, stub_next = 0, stub_search_fails = 0, stub_null_iterator = 0;
// Where the iterator stops being valid (-1: never): after that many devices.
static int stub_cut_at = -1;
static uint64_t stub_ids[kStubMax];
static int stub_unreadable[kStubMax];
// Objects handed out and not released: the iterator, then services 1..n.
static int stub_iterator_live = 0, stub_live[kStubMax + 1];
static const char *stub_open = "ok";
static io_service_t stub_opened = IO_OBJECT_NULL;

static uint64_t stub_id_of(io_service_t service) {
  return stub_ids[(int)service - 1];
}

CFMutableDictionaryRef stub_IOServiceMatching(const char *name) {
  (void)name;
  return CFDictionaryCreateMutable(NULL, 0, &kCFTypeDictionaryKeyCallBacks,
                                   &kCFTypeDictionaryValueCallBacks);
}

kern_return_t stub_IOServiceGetMatchingServices(mach_port_t port, CFDictionaryRef matching,
                                                io_iterator_t *existing) {
  (void)port;
  fprintf(stderr, "stub: search\n");
  CFRelease(matching);
  if (stub_search_fails) {
    return KERN_FAILURE;
  }
  if (stub_null_iterator) {
    *existing = IO_OBJECT_NULL;
    return KERN_SUCCESS;
  }
  stub_iterator_live = 1;
  *existing = kStubIterator;
  return KERN_SUCCESS;
}

io_object_t stub_IOIteratorNext(io_iterator_t iterator) {
  if (iterator != kStubIterator || stub_next >= stub_count || stub_next == stub_cut_at) {
    return IO_OBJECT_NULL;
  }
  stub_next++;
  stub_live[stub_next] = 1;
  return (io_object_t)stub_next;
}

boolean_t stub_IOIteratorIsValid(io_iterator_t iterator) {
  fprintf(stderr, "stub: valid?\n");
  return iterator == kStubIterator && stub_iterator_live && stub_next != stub_cut_at;
}

kern_return_t stub_IORegistryEntryGetRegistryEntryID(io_registry_entry_t entry, uint64_t *entryID) {
  if (entry < 1 || (int)entry > stub_count || stub_unreadable[(int)entry - 1]) {
    return kIOReturnNotReadable;
  }
  *entryID = stub_id_of(entry);
  return KERN_SUCCESS;
}

kern_return_t stub_IOObjectRelease(io_object_t object) {
  // No object (a search that handed back no iterator): IOKit refuses it
  // and nothing changes. The tool releases only what it was handed (#732).
  if (object == IO_OBJECT_NULL) {
    fprintf(stderr, "stub: release of no object\n");
    return KERN_INVALID_ARGUMENT;
  }
  if (object == kStubIterator && stub_iterator_live) {
    stub_iterator_live = 0;
  } else if (object >= 1 && (int)object <= stub_count && stub_live[object]) {
    stub_live[object] = 0;
  } else {
    fprintf(stderr, "stub: bad release %u\n", object);
  }
  return KERN_SUCCESS;
}

static ULONG stub_addref(void *self) {
  (void)self;
  return 1;
}
static ULONG stub_release(void *self) {
  (void)self;
  return 0;
}
static IOReturn stub_device_open(void *self) {
  (void)self;
  fprintf(stderr, "stub: open 0x%llx\n", (unsigned long long)stub_id_of(stub_opened));
  return strcmp(stub_open, "open-fails") == 0 ? kIOReturnExclusiveAccess : kIOReturnSuccess;
}
static IOReturn stub_device_close(void *self) {
  (void)self;
  fprintf(stderr, "stub: close 0x%llx\n", (unsigned long long)stub_id_of(stub_opened));
  return kIOReturnSuccess;
}
static IOReturn stub_device_reenumerate(void *self, UInt32 options) {
  (void)self;
  (void)options;
  fprintf(stderr, "stub: reenumerate 0x%llx\n", (unsigned long long)stub_id_of(stub_opened));
  return strcmp(stub_open, "reenumerate-fails") == 0 ? kIOReturnNoDevice : kIOReturnSuccess;
}
static IOUSBDeviceInterface245 stub_device_table;
static IOUSBDeviceInterface245 *stub_device = &stub_device_table;
static HRESULT stub_query(void *self, REFIID iid, LPVOID *ppv) {
  (void)self;
  (void)iid;
  *ppv = &stub_device;
  return S_OK;
}
static IOCFPlugInInterface stub_plugin_table;
static IOCFPlugInInterface *stub_plugin = &stub_plugin_table;

kern_return_t stub_IOCreatePlugInInterfaceForService(io_service_t service, CFUUIDRef pluginType,
                                                     CFUUIDRef interfaceType,
                                                     IOCFPlugInInterface ***theInterface,
                                                     SInt32 *theScore) {
  (void)pluginType;
  (void)interfaceType;
  (void)theScore;
  if (service < 1 || (int)service > stub_count || !stub_live[service]) {
    fprintf(stderr, "stub: plugin for an object not held: %u\n", service);
    return kIOReturnBadArgument;
  }
  stub_opened = service;
  fprintf(stderr, "stub: plugin 0x%llx\n", (unsigned long long)stub_id_of(service));
  if (strcmp(stub_open, "plugin-fails") == 0) {
    return kIOReturnUnsupported;
  }
  *theInterface = &stub_plugin;
  return KERN_SUCCESS;
}

int main(int argc, char **argv) {
  if (argc < 3) {
    fprintf(stderr, "usage: streamdeck-reenum-stub DEVICES OPEN [ARG...]\n");
    return 99;
  }
  if (strcmp(argv[1], "search-fails") == 0) {
    stub_search_fails = 1;
  } else if (strcmp(argv[1], "null-iterator") == 0) {
    stub_null_iterator = 1;
  } else if (strcmp(argv[1], "-") != 0) {
    char *list = strdup(argv[1]), *item, *rest = list;
    while ((item = strsep(&rest, ",")) != NULL) {
      if (stub_count == kStubMax) {
        fprintf(stderr, "stub: too many devices\n");
        return 99;
      }
      if (strcmp(item, "~") == 0) {
        stub_cut_at = stub_count;
        continue;
      }
      if (strcmp(item, "!") == 0) {
        stub_unreadable[stub_count] = 1;
      } else {
        stub_ids[stub_count] = strtoull(item, NULL, 16);
      }
      stub_count++;
    }
    free(list);
  }
  stub_open = argv[2];
  if (strcmp(stub_open, "ok") != 0 && strcmp(stub_open, "plugin-fails") != 0 &&
      strcmp(stub_open, "open-fails") != 0 && strcmp(stub_open, "reenumerate-fails") != 0) {
    fprintf(stderr, "stub: unknown OPEN: %s\n", stub_open);
    return 99;
  }
  stub_plugin_table.AddRef = stub_addref;
  stub_plugin_table.Release = stub_release;
  stub_plugin_table.QueryInterface = stub_query;
  stub_device_table.AddRef = stub_addref;
  stub_device_table.Release = stub_release;
  stub_device_table.USBDeviceOpen = stub_device_open;
  stub_device_table.USBDeviceClose = stub_device_close;
  stub_device_table.USBDeviceReEnumerate = stub_device_reenumerate;
  argv[2] = "streamdeck-reenum";
  int rc = reenum_main(argc - 2, argv + 2);
  fflush(stdout);
  int unreleased = stub_iterator_live;
  for (int i = 1; i <= stub_count; i++) {
    unreleased += stub_live[i];
  }
  fprintf(stderr, "stub: unreleased %d\n", unreleased);
  return rc;
}
