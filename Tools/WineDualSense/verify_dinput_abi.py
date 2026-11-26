#!/usr/bin/env python3
"""Verify the pinned DirectInput PE ABI without executing either DLL."""
import argparse
import hashlib
import json
from pathlib import Path
import struct
import sys


sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "WineCompatibility"))
from wine_catalog import default_tag, load_profile, stock_module


EXPECTED_EXPORTS = {
    "DirectInput8Create": 1,
    "DllCanUnloadNow": 2,
    "DllGetClassObject": 3,
    "DllRegisterServer": 4,
    "DllUnregisterServer": 5,
}
# The retained FindDevice backport compares an exact HID interface path.
ALLOWED_ADDITIONAL_IMPORTS = {("ucrtbase.dll", "_wcsicmp")}


class VerificationError(ValueError):
    pass


class PE:
    def __init__(self, path):
        self.data = Path(path).read_bytes()
        self.sha256 = hashlib.sha256(self.data).hexdigest()
        if self.data[:2] != b"MZ":
            raise VerificationError("Missing DOS MZ signature")
        pe = self.unpack("<I", 0x3C)[0]
        if self.bytes(pe, 4) != b"PE\0\0":
            raise VerificationError("Missing PE signature")
        machine, count, _, _, _, optional_size, characteristics = self.unpack("<HHIIIHH", pe + 4)
        if machine != 0x8664 or not characteristics & 0x2000:
            raise VerificationError("Expected an AMD64 DLL")
        optional = pe + 24
        self.bytes(optional, optional_size)
        if optional_size < 128 or self.unpack("<H", optional)[0] != 0x20B:
            raise VerificationError("Expected a PE32+ optional header")
        directories = self.unpack("<I", optional + 108)[0]
        if directories < 2 or optional_size < 112 + directories * 8:
            raise VerificationError("Invalid PE data directory table")
        self.header_size = self.unpack("<I", optional + 60)[0]
        self.sections = []
        for index in range(count):
            section = optional + optional_size + index * 40
            self.bytes(section, 40)
            _, virtual_address, raw_size, raw_offset = self.unpack("<IIII", section + 8)
            self.bytes(raw_offset, raw_size)
            self.sections.append((virtual_address, raw_size, raw_offset))
        export_rva, export_size = self.unpack("<II", optional + 112)
        import_rva, import_size = self.unpack("<II", optional + 120)
        if directories > 13 and any(self.unpack("<II", optional + 112 + 13 * 8)):
            raise VerificationError("Unexpected delayed import directory")
        self.exports = self.read_exports(export_rva, export_size)
        self.imports = self.read_imports(import_rva, import_size)

    def bytes(self, offset, size):
        if offset < 0 or size < 0 or offset + size > len(self.data):
            raise VerificationError("PE field is outside the file")
        return self.data[offset:offset + size]

    def unpack(self, format_string, offset):
        return struct.unpack(format_string, self.bytes(offset, struct.calcsize(format_string)))

    def offset(self, rva, size=1):
        if rva < self.header_size and rva + size <= self.header_size:
            self.bytes(rva, size)
            return rva
        for virtual_address, raw_size, raw_offset in self.sections:
            delta = rva - virtual_address
            if delta >= 0 and delta + size <= raw_size:
                self.bytes(raw_offset + delta, size)
                return raw_offset + delta
        raise VerificationError("PE RVA is not backed by file data")

    def string(self, rva):
        offset = self.offset(rva)
        end = self.data.find(b"\0", offset, min(len(self.data), offset + 4096))
        if end < 0:
            raise VerificationError("Unterminated PE name")
        try:
            return self.data[offset:end].decode("ascii")
        except UnicodeDecodeError as error:
            raise VerificationError("Non-ASCII PE name") from error

    def read_exports(self, rva, size):
        if not rva or size < 40:
            raise VerificationError("Missing PE exports")
        directory = self.offset(rva, 40)
        _, _, _, _, _, base, function_count, name_count, functions, names, ordinals = self.unpack(
            "<IIHHIIIIIII", directory
        )
        if not 0 < function_count <= 65536 or not 0 < name_count <= function_count:
            raise VerificationError("Invalid export counts")
        function_offset = self.offset(functions, function_count * 4)
        name_offset = self.offset(names, name_count * 4)
        ordinal_offset = self.offset(ordinals, name_count * 2)
        exports = {}
        named_indices = set()
        for index in range(name_count):
            name = self.string(self.unpack("<I", name_offset + index * 4)[0])
            ordinal_index = self.unpack("<H", ordinal_offset + index * 2)[0]
            if ordinal_index >= function_count or name in exports or ordinal_index in named_indices:
                raise VerificationError("Invalid or aliased export name")
            address = self.unpack("<I", function_offset + ordinal_index * 4)[0]
            if not address or rva <= address < rva + size:
                raise VerificationError("Missing or forwarded export implementation")
            self.offset(address)
            named_indices.add(ordinal_index)
            exports[name] = base + ordinal_index
        for index in range(function_count):
            if self.unpack("<I", function_offset + index * 4)[0] and index not in named_indices:
                raise VerificationError("Unexpected ordinal-only export")
        return exports

    def read_imports(self, rva, size):
        if not rva or size < 20:
            raise VerificationError("Missing PE imports")
        imports = set()
        directory = self.offset(rva, size)
        for descriptor in range(size // 20):
            lookup, timestamp, forward, name_rva, address = self.unpack("<IIIII", directory + descriptor * 20)
            if not any((lookup, timestamp, forward, name_rva, address)):
                return imports
            if not name_rva or not (lookup or address):
                raise VerificationError("Invalid import descriptor")
            dll = self.string(name_rva).lower()
            table = lookup or address
            for index in range(len(self.data) // 8):
                entry = self.unpack("<Q", self.offset(table + index * 8, 8))[0]
                if not entry:
                    break
                if entry & (1 << 63):
                    symbol = "#" + str(entry & 0xFFFF)
                else:
                    self.offset(entry, 2)  # Skip the import hint, which is not ABI.
                    symbol = self.string(entry + 2)
                imports.add((dll, symbol))
            else:
                raise VerificationError("Unterminated import lookup table")
        raise VerificationError("Unterminated import descriptor table")


def verify(stock_path, candidate_path=None, runtime_tag=None):
    runtime_tag = runtime_tag or default_tag("crossover")
    stock = PE(stock_path)
    profile = load_profile(runtime_tag)
    if stock.sha256 != profile["stock"][stock_module(profile, "input")]:
        raise VerificationError("Pinned stock dinput8.dll SHA256 mismatch")
    if stock.exports != EXPECTED_EXPORTS:
        raise VerificationError("Pinned stock export ABI mismatch")
    result = {"status": "verified", "stock_sha256": stock.sha256, "exports": stock.exports}
    if candidate_path is None:
        return result
    candidate = PE(candidate_path)
    if candidate.exports != stock.exports:
        raise VerificationError("Candidate export names or ordinals differ from stock")
    new_dlls = {dll for dll, _ in candidate.imports} - {dll for dll, _ in stock.imports}
    if new_dlls:
        raise VerificationError("Candidate imports new DLLs: " + ", ".join(sorted(new_dlls)))
    extra = candidate.imports - stock.imports
    unexpected = extra - ALLOWED_ADDITIONAL_IMPORTS
    if unexpected:
        raise VerificationError("Candidate imports unknown symbols: " + ", ".join(
            dll + "!" + symbol for dll, symbol in sorted(unexpected)))
    result.update(candidate_sha256=candidate.sha256, candidate_size=len(candidate.data),
                  imported_dlls=len({dll for dll, _ in candidate.imports}), import_count=len(candidate.imports),
                  additional_imports=[dll + "!" + symbol for dll, symbol in sorted(extra)])
    return result


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("--stock", type=Path, required=True, help="Unmodified pinned runtime dinput8.dll")
    parser.add_argument("--candidate", type=Path, help="Patched dinput8.dll to validate without executing")
    parser.add_argument("--runtime-tag", help="registered Wine tag (defaults to the CrossOver recipe)")
    args = parser.parse_args()
    try:
        result = verify(args.stock, args.candidate, args.runtime_tag)
    except (OSError, ValueError, KeyError, struct.error) as error:
        parser.exit(1, f"DirectInput ABI verification failed: {error}\n")
    print(json.dumps(result, sort_keys=True))


if __name__ == "__main__":
    main()
