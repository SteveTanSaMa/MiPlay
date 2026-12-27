"""Run Wine's actual IOHID dispatch loop and report callback with synchronous fake events."""
from pathlib import Path
import subprocess
import sys
import tempfile

source = (Path(sys.argv[1]) / "dlls/winebus.sys/bus_iohid.c").read_text()
def function(signature):
    i = source.index(signature)
    return source[i:source.index("\n}", i)+2]

test = r"""
#include <assert.h>
#include <pthread.h>
#include <stdint.h>
#include <string.h>
#include <mach/mach_time.h>
#include <IOKit/hid/IOHIDManager.h>
typedef unsigned char BYTE;
typedef int NTSTATUS;
enum {STATUS_PENDING=1, STATUS_SUCCESS=0};
#define TRACE(...)
struct bus_event { int ready; };
struct unix_device {int dummy;};
struct pad {pthread_mutex_t lock; uint64_t input_at;};
struct iohid_device {struct unix_device unix_device;struct pad *bt;};
static struct pad pad={PTHREAD_MUTEX_INITIALIZER,0};
static struct iohid_device device={{0},&pad};
static pthread_mutex_t iohid_cs=PTHREAD_MUTEX_INITIALIZER;
static int event_queue;
static IOHIDManagerRef hid_manager;
#define LIST_FOR_EACH_ENTRY(i,l,t,e) for(i=&device;i;i=NULL)
#define bus_event_cleanup(e) ((void)0)
#define bus_event_queue_destroy(q) ((void)0)
#define bus_event_queue_pop(q,e) (*(q))
static void bus_event_queue_input_report(int *q,struct unix_device *d,BYTE *bytes,int n) {
    assert(d==&device.unix_device && n==64 && bytes[0]==1);
    for(int i=1;i<64;i++)assert(bytes[i]==i+1);
    *q=1;
}
""" + function('static void handle_IOHIDDeviceIOHIDReportCallback(') + r"""
static CFRunLoopRunResult dispatch_event(void) {
    assert(!pthread_mutex_trylock(&iohid_cs));
    pthread_mutex_unlock(&iohid_cs);
    BYTE report[78];
    for(int i=0;i<78;i++)report[i]=i;
    report[0]=0x31;
    handle_IOHIDDeviceIOHIDReportCallback(&device.unix_device,0,NULL,0,0x31,report,78);
    return kCFRunLoopRunHandledSource;
}
#define CFRunLoopRunInMode(a,b,c) dispatch_event()
""" + function("NTSTATUS iohid_bus_wait(") + r"""
int main(void) {
    struct bus_event event={0};
    for(int i=0;i<100;i++) {
        event_queue=0;
        assert(iohid_bus_wait(&event)==STATUS_PENDING && pad.input_at);
    }
}
"""
with tempfile.TemporaryDirectory() as directory:
    exe = Path(directory)/"probe"
    subprocess.run(["/usr/bin/clang","-x","c","-","-framework","IOKit","-framework","CoreFoundation","-o",exe],
                   input=test,text=True,check=True)
    subprocess.run([exe],check=True,timeout=5)
    print("PASS 100 synchronous DualSense callbacks and USB report conversions")
