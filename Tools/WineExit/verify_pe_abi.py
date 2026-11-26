#!/usr/bin/env python3
"""Compare ntdll export ordinals and x86-64 syscall stubs, without PE dependencies."""
import argparse
import struct
import sys
from pathlib import Path


sys.path.insert(0, str(Path(__file__).resolve().parents[1] / "WineCompatibility"))
from wine_catalog import default_tag, digest, load_profile, stock_module


def inspect(path):
    data = Path(path).read_bytes()
    pe = struct.unpack_from("<I", data, 0x3C)[0]
    assert data[pe:pe + 4] == b"PE\0\0", "not a PE file"
    machine, count = struct.unpack_from("<HH", data, pe + 4)
    optional_size = struct.unpack_from("<H", data, pe + 20)[0]
    optional = pe + 24
    assert machine == 0x8664 and struct.unpack_from("<H", data, optional)[0] == 0x20B
    sections = []
    for i in range(count):
        section = optional + optional_size + 40 * i
        virtual_size, rva, raw_size, offset = struct.unpack_from("<IIII", data, section + 8)
        sections.append((rva, max(virtual_size, raw_size), offset))

    def at(rva):
        for base, size, offset in sections:
            if base <= rva < base + size:
                return offset + rva - base
        raise ValueError(f"unmapped RVA {rva:#x}")

    def string(rva):
        offset = at(rva)
        return data[offset:data.index(b"\0", offset)].decode("ascii")

    export_rva, export_size = struct.unpack_from("<II", data, optional + 112)
    export = at(export_rva)
    base, function_count, name_count, functions_rva, names_rva, ordinals_rva = struct.unpack_from(
        "<IIIIII", data, export + 16)
    functions = struct.unpack_from(f"<{function_count}I", data, at(functions_rva))
    names = struct.unpack_from(f"<{name_count}I", data, at(names_rva))
    ordinals = struct.unpack_from(f"<{name_count}H", data, at(ordinals_rva))
    exports, syscalls = {}, {}
    names_by_ordinal = {}
    for name_rva, ordinal in zip(names, ordinals):
        name = string(name_rva)
        names_by_ordinal.setdefault(ordinal, []).append(name)
        rva = functions[ordinal]
        code = data[at(rva):at(rva) + 32]
        if name.startswith(("Nt", "Zw")) and code.startswith(b"\x4c\x8b\xd1\xb8"):
            # Includes the service ID and complete 32-byte Wine syscall stub.
            syscalls[name] = code
    for ordinal, rva in enumerate(functions):
        if not rva:
            continue
        forwarder = string(rva) if export_rva <= rva < export_rva + export_size else None
        exports[base + ordinal] = (sorted(names_by_ordinal.get(ordinal, [])), forwarder)
    return exports, syscalls


def main():
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument("stock", type=Path)
    parser.add_argument("patched", type=Path)
    parser.add_argument("--runtime-tag", help="registered Wine tag (defaults to the CrossOver recipe)")
    args = parser.parse_args()
    try:
        profile = load_profile(args.runtime_tag or default_tag("crossover"))
        if digest(args.stock) != profile["stock"][stock_module(profile, "exit")]:
            parser.error("Stock ntdll.dll SHA-256 does not match the pinned Wine runtime")
        stock_exports, stock_syscalls = inspect(args.stock)
        patched_exports, patched_syscalls = inspect(args.patched)
    except (OSError, ValueError, KeyError, struct.error) as error:
        parser.error(str(error))
    assert stock_exports == patched_exports, "PE export names/ordinals/forwarders changed"
    assert stock_syscalls and stock_syscalls == patched_syscalls, "PE syscall ABI changed"
    print(f"ABI verified: {len(stock_exports)} exports, {len(stock_syscalls)} syscall stubs")


if __name__ == "__main__":
    main()
