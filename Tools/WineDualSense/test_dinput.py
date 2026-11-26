#!/usr/bin/env python3
"""Compiles the patched DirectInput code into isolated native fixtures; no Wine/HID I/O."""
import argparse
from pathlib import Path
import re
import subprocess
import sys
import tarfile
import tempfile
import unittest

TOOLS = Path(__file__).resolve().parent
sys.path.insert(0, str(TOOLS.parent / "WineCompatibility"))
from wine_catalog import default_tag, digest, load_distribution, load_profile, relative_path


def function(source, name):
    match = re.search(r"^static [^\n]*\b" + re.escape(name) + r"\s*\(", source, re.M)
    if not match:
        raise ValueError(f"Missing production function: {name}")
    opening = source.index("{", match.end())
    depth = 1
    end = opening + 1
    while depth:
        depth += (source[end] == "{") - (source[end] == "}")
        end += 1
    return source[match.start():end]


def fixture_source(root):
    device = (root / "dlls/dinput/device.c").read_text()
    joystick = (root / "dlls/dinput/joystick_hid.c").read_text()
    header = (root / "include/dinput.h").read_text()
    properties = re.findall(r"^#define (DIPROP_\w+)\s+MAKEDIPROP\((\d+)\)", header, re.M)
    assert dict(properties)["DIPROP_GETPORTDISPLAYNAME"] == "16"
    defines = "\n".join(f"#define {name} ((const GUID *)(uintptr_t){value})" for name, value in properties)
    getter = function(device, "dinput_device_get_property")
    branch = re.search(r"case \(DWORD_PTR\)DIPROP_GETPORTDISPLAYNAME:\s*return S_FALSE;", getter)
    if not branch:
        raise ValueError("Production property dispatch does not return S_FALSE")
    # Preserve the actual validation functions and the new dispatch branch;
    # unrelated property implementations require the rest of the Wine driver.
    production = "\n".join([
        function(joystick, "dualsense_fixup_dinput_report"),
        function(device, "enum_object_filter_init"),
        function(device, "check_property"),
        """static HRESULT dinput_device_get_property(IDirectInputDevice8W *iface, const GUID *guid, DIPROPHEADER *header) {
            struct dinput_device *impl = impl_from_IDirectInputDevice8W(iface);
            DIPROPHEADER filter = *header;
            HRESULT hr;
            if (FAILED(hr = enum_object_filter_init(impl, &filter))) return hr;
            if (FAILED(hr = check_property(impl, guid, header, FALSE))) return hr;
            switch (LOWORD(guid)) {""" + branch.group(0) + "default: return DIERR_UNSUPPORTED; } }",
        function(device, "dinput_device_GetProperty"),
    ])
    return PREFIX + defines + "\n" + production + "\n" + HARNESS


PREFIX = r"""
#include <assert.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
typedef uint8_t BYTE;
typedef uint16_t USHORT, WCHAR;
typedef uint32_t DWORD, ULONG, UINT;
typedef uintptr_t DWORD_PTR;
typedef int BOOL;
typedef int32_t HRESULT;
typedef struct { uint32_t a; uint16_t b, c; BYTE d[8]; } GUID;
typedef struct { DWORD dwSize, dwHeaderSize, dwObj, dwHow; } DIPROPHEADER;
typedef struct { DIPROPHEADER diph; WCHAR wsz[260]; } DIPROPSTRING;
typedef struct { DIPROPHEADER diph; DWORD dwData; } DIPROPDWORD;
typedef struct { DIPROPHEADER diph; uintptr_t uData; } DIPROPPOINTER;
typedef struct { DIPROPHEADER diph; int32_t lMin, lMax; } DIPROPRANGE;
typedef struct { DIPROPHEADER diph; GUID guidClass; WCHAR wszPath[260]; } DIPROPGUIDANDPATH;
typedef struct { DWORD dwOfs, dwType; } DIOBJECTDATAFORMAT;
struct dinput { DWORD dwVersion; };
struct vtbl { void *get_property; };
struct dinput_device {
    struct dinput *dinput;
    struct { DWORD dwAxes, dwFlags, dwDevType; } caps;
    struct { DWORD dwDevType; } instance;
    struct { DWORD dwNumObjs; DIOBJECTDATAFORMAT *rgodf; } user_format, device_format;
    struct vtbl *vtbl;
    DWORD status;
    int crit;
};
typedef struct dinput_device IDirectInputDevice8W;
static struct dinput_device *impl_from_IDirectInputDevice8W(IDirectInputDevice8W *iface) { return iface; }
static BOOL is_exclusively_acquired(struct dinput_device *impl) { return impl->status == 2; }
#define TRUE 1
#define FALSE 0
#define WINAPI
#define TRACE(...) ((void)0)
#define FIXME(...) ((void)0)
#define EnterCriticalSection(value) ((void)(value))
#define LeaveCriticalSection(value) ((void)(value))
#define LOWORD(value) ((uint16_t)(uintptr_t)(value))
#define IS_DIPROP(value) (((uintptr_t)(value) >> 16) == 0)
#define FAILED(value) ((value) < 0)
#define DI_OK 0
#define S_FALSE 1
#define DIERR_INVALIDPARAM ((HRESULT)0x80070057u)
#define DIERR_UNSUPPORTED ((HRESULT)0x80004001u)
#define DIERR_NOTFOUND ((HRESULT)0x80070002u)
#define DIERR_ACQUIRED ((HRESULT)0x800700aau)
#define DIERR_READONLY ((HRESULT)0x80070005u)
#define DIERR_NOTEXCLUSIVEACQUIRED ((HRESULT)0x80040205u)
#define DIENUM_STOP 0
#define DIPH_DEVICE 0
#define DIPH_BYOFFSET 1
#define DIPH_BYID 2
#define DIPH_BYUSAGE 3
#define DIDEVTYPE_HID 0x10000
#define DIDC_FORCEFEEDBACK 0x100
#define STATUS_ACQUIRED 1
"""

HARNESS = r"""
static void report_init(BYTE report[78]) {
    memset(report, 0xa5, 78);
    report[0] = 0x31;
    report[2] = 127; report[3] = 128; report[4] = 129; report[5] = 130;
    report[6] = 0; report[7] = 255;
    report[9] = 8; report[10] = 0; report[11] = 0;
}
static void assert_tail_zero(const BYTE report[78]) {
    for (int i = 10; i < 78; i++) assert(report[i] == 0);
}
static DIPROPSTRING port_property(void) {
    DIPROPSTRING value;
    memset(&value, 0xa5, sizeof value);
    value.diph = (DIPROPHEADER){sizeof value, sizeof value.diph, 0, DIPH_DEVICE};
    return value;
}
int main(int argc, char **argv) {
    assert(argc == 2);
    BYTE report[78], original[78];
    struct dinput dinput = {0x0800};
    struct vtbl vtbl = {NULL};
    struct dinput_device device = {.dinput=&dinput, .vtbl=&vtbl, .instance={DIDEVTYPE_HID}};
    if (!strcmp(argv[1], "triangle")) {
        for (int edge = 0; edge < 2; edge++) {
            report_init(report); report[9] |= 0x80;
            assert(dualsense_fixup_dinput_report(0x054c, edge ? 0x0df2 : 0x0ce6, 78, 1, report, 78));
            assert(report[0] == 1 && report[5] == 0x88 && report[6] == 0 && report[7] == 0);
            assert_tail_zero(report);
        }
    } else if (!strcmp(argv[1], "buttons")) {
        for (int button = 0; button < 15; button++) {
            report_init(report);
            unsigned int bit = button + 4;
            report[9 + bit / 8] |= 1u << (bit % 8);
            assert(dualsense_fixup_dinput_report(0x054c, 0x0ce6, 78, 1, report, 78));
            assert((((unsigned int)report[5] | (report[6] << 8) | (report[7] << 16)) >> 4) == (1u << button));
            assert((report[5] & 15) == 8);
            assert_tail_zero(report);
        }
    } else if (!strcmp(argv[1], "hat")) {
        for (int hat = 0; hat <= 8; hat++) {
            report_init(report); report[9] = hat;
            assert(dualsense_fixup_dinput_report(0x054c, 0x0ce6, 78, 1, report, 78));
            assert(report[5] == hat);
        }
    } else if (!strcmp(argv[1], "axes")) {
        BYTE values[] = {0, 1, 127, 128, 129, 254, 255};
        for (unsigned int value = 0; value < sizeof values; value++) {
            for (int field = 0; field < 6; field++) {
                report_init(report); report[2 + field] = values[value];
                memcpy(original, report, sizeof report);
                assert(dualsense_fixup_dinput_report(0x054c, 0x0ce6, 78, 1, report, 78));
                for (int axis = 0; axis < 4; axis++) assert(report[1 + axis] == original[2 + axis]);
                assert(report[8] == original[6] && report[9] == original[7]);
                assert_tail_zero(report);
            }
        }
    } else if (!strcmp(argv[1], "guards")) {
        struct { USHORT vid, pid; ULONG caps, count; BYTE state, id; } cases[] = {
            {0x045e,0x0ce6,78,78,1,0x31}, {0x054c,0x09cc,78,78,1,0x31},
            {0x054c,0x0ce6,64,64,1,1}, {0x054c,0x0ce6,64,78,1,0x31},
            {0x054c,0x0ce6,77,78,1,0x31}, {0x054c,0x0ce6,79,78,1,0x31},
            {0x054c,0x0ce6,78,79,1,0x31}, {0x054c,0x0ce6,78,78,0,0x31},
            {0x054c,0x0ce6,78,78,0x31,0x31}, {0x054c,0x0ce6,78,78,1,1},
            {0x054c,0x0ce6,78,78,1,2},
        };
        for (unsigned int i = 0; i < sizeof cases / sizeof *cases; i++) {
            report_init(report); report[0] = cases[i].id; memcpy(original, report, sizeof report);
            assert(!dualsense_fixup_dinput_report(cases[i].vid,cases[i].pid,cases[i].caps,cases[i].state,report,cases[i].count));
            assert(!memcmp(report, original, sizeof report));
        }
        assert(!dualsense_fixup_dinput_report(0x054c,0x0ce6,78,1,NULL,78));
    } else if (!strcmp(argv[1], "truncated")) {
        for (ULONG count = 0; count < 78; count++) {
            BYTE *short_report = malloc(count ? count : 1);
            memset(short_report, 0x31, count ? count : 1);
            assert(!dualsense_fixup_dinput_report(0x054c,0x0ce6,78,1,short_report,count));
            for (ULONG i = 0; i < count; i++) assert(short_report[i] == 0x31);
            free(short_report);
        }
    } else if (!strcmp(argv[1], "idempotent")) {
        report_init(report);
        assert(dualsense_fixup_dinput_report(0x054c,0x0ce6,78,1,report,78));
        memcpy(original,report,sizeof report);
        assert(!dualsense_fixup_dinput_report(0x054c,0x0ce6,78,1,report,78));
        assert(!memcmp(report,original,sizeof report));
    } else if (!strcmp(argv[1], "property_valid")) {
        DIPROPSTRING value = port_property(), original_value = value;
        assert(sizeof value == 536);
        assert(dinput_device_GetProperty(&device,DIPROP_GETPORTDISPLAYNAME,&value.diph) == S_FALSE);
        assert(!memcmp(&value,&original_value,sizeof value));
    } else if (!strcmp(argv[1], "property_invalid")) {
        DIPROPSTRING value = port_property();
        assert(dinput_device_GetProperty(&device,DIPROP_GETPORTDISPLAYNAME,NULL) == DIERR_INVALIDPARAM);
        value.diph.dwHeaderSize--;
        assert(dinput_device_GetProperty(&device,DIPROP_GETPORTDISPLAYNAME,&value.diph) == DIERR_INVALIDPARAM);
        DWORD bad_sizes[] = {0,16,20,535,537};
        for (unsigned int i = 0; i < sizeof bad_sizes / sizeof *bad_sizes; i++) {
            value = port_property(); value.diph.dwSize = bad_sizes[i];
            assert(dinput_device_GetProperty(&device,DIPROP_GETPORTDISPLAYNAME,&value.diph) == DIERR_INVALIDPARAM);
        }
        value = port_property(); value.diph.dwObj = 1;
        assert(dinput_device_GetProperty(&device,DIPROP_GETPORTDISPLAYNAME,&value.diph) == DIERR_INVALIDPARAM);
        value = port_property(); value.diph.dwHow = DIPH_BYID;
        assert(dinput_device_GetProperty(&device,DIPROP_GETPORTDISPLAYNAME,&value.diph) == DIERR_UNSUPPORTED);
        value = port_property(); value.diph.dwHow = 4;
        assert(dinput_device_GetProperty(&device,DIPROP_GETPORTDISPLAYNAME,&value.diph) == DIERR_INVALIDPARAM);
    } else abort();
    return 0;
}
"""


class DInputTests(unittest.TestCase):
    source_root = None

    @classmethod
    def setUpClass(cls):
        cls.temp = tempfile.TemporaryDirectory(prefix="MiPlay-DInput-Fixture-")
        root = Path(cls.temp.name)
        source = root / "fixture.c"
        source.write_text(fixture_source(cls.source_root))
        cls.binary = root / "fixture"
        subprocess.run(["clang", "-std=c11", "-Wall", "-Wextra", "-Werror", "-g",
                        "-fsanitize=address,undefined", str(source), "-o", str(cls.binary)], check=True)

    @classmethod
    def tearDownClass(cls):
        cls.temp.cleanup()

    def run_fixture(self, name):
        subprocess.run([str(self.binary), name], check=True, timeout=10)

    def test_triangle_on_standard_and_edge(self): self.run_fixture("triangle")
    def test_all_button_bits(self): self.run_fixture("buttons")
    def test_all_hat_directions(self): self.run_fixture("hat")
    def test_stick_and_trigger_extremes(self): self.run_fixture("axes")
    def test_identity_caps_report_id_and_length_guards(self): self.run_fixture("guards")
    def test_every_truncated_report_without_read_or_write(self): self.run_fixture("truncated")
    def test_basic_reports_are_not_transformed_twice(self): self.run_fixture("idempotent")
    def test_getportdisplayname_returns_s_false_without_changing_output(self): self.run_fixture("property_valid")
    def test_property_header_size_scope_and_object_validation(self): self.run_fixture("property_invalid")


if __name__ == "__main__":
    parser = argparse.ArgumentParser(description=__doc__)
    group = parser.add_mutually_exclusive_group(required=True)
    group.add_argument("--source-root", type=Path, help="Already-patched pinned Wine source")
    group.add_argument("--source-archive", type=Path, help="Pinned source archive; checked and patched in a temporary directory")
    parser.add_argument("--runtime-tag", help="CrossOver build to test with --source-archive")
    args = parser.parse_args()
    with tempfile.TemporaryDirectory(prefix="MiPlay-DInput-Source-") as temporary:
        if args.source_root:
            DInputTests.source_root = args.source_root
        else:
            try:
                tag = args.runtime_tag or default_tag("crossover")
                if load_distribution(tag)["family"] != "crossover":
                    parser.error("--source-archive uses the CrossOver DirectInput patch recipe")
                source = load_profile(tag)["source"]
                source_directory = relative_path(source["directory"])
            except (ValueError, KeyError, OSError) as error:
                parser.error(str(error))
            if digest(args.source_archive) != source["sha256"]:
                parser.error("Pinned source archive SHA256 mismatch")
            root = Path(temporary)
            names = ("dlls/dinput/device.c", "dlls/dinput/joystick_hid.c", "dlls/dinput/dinput.c",
                     "dlls/dinput/dinput_private.h", "include/dinput.h")
            with tarfile.open(args.source_archive) as archive:
                for name in names:
                    target = root / name
                    target.parent.mkdir(parents=True, exist_ok=True)
                    target.write_bytes(archive.extractfile((source_directory / name).as_posix()).read())
            for name in ("native-dualsense-dinput.patch", "native-dualsense-dinput-reports.patch"):
                with (TOOLS / name).open("rb") as patch:
                    subprocess.run(["patch", "-d", str(root), "-p1", "-F", "0"], stdin=patch, check=True)
            DInputTests.source_root = root
        unittest.main(argv=[__file__], verbosity=2)
