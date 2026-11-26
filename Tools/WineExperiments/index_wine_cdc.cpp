#include <CommonCrypto/CommonDigest.h>

#include <algorithm>
#include <array>
#include <bit>
#include <cstdint>
#include <cstring>
#include <filesystem>
#include <fstream>
#include <iostream>
#include <stdexcept>
#include <string>
#include <unordered_map>
#include <vector>

namespace fs = std::filesystem;

namespace {
constexpr size_t targetChunkSize = 4096;
constexpr size_t minimumChunkSize = targetChunkSize / 4;
constexpr size_t maximumChunkSize = targetChunkSize * 4;
constexpr size_t rollingWindow = 64;

using Bytes = std::vector<uint8_t>;
using Digest = std::array<uint8_t, CC_SHA256_DIGEST_LENGTH>;

struct DigestKey {
    size_t operator()(const Digest &digest) const {
        size_t key;
        std::memcpy(&key, digest.data(), sizeof key);
        return key;
    }
};

struct ChunkLocation {
    size_t fileIndex;
    size_t offset;
    size_t length;
};
using ChunkIndex = std::unordered_map<Digest, ChunkLocation, DigestKey>;

Digest sha256(const uint8_t *bytes, size_t length) {
    Digest digest;
    CC_SHA256(bytes, static_cast<CC_LONG>(length), digest.data());
    return digest;
}

std::string hexDigest(const Digest &digest) {
    constexpr char digits[] = "0123456789abcdef";
    std::string result;
    result.reserve(digest.size() * 2);
    for (uint8_t byte : digest) {
        result += digits[byte >> 4];
        result += digits[byte & 15];
    }
    return result;
}

std::vector<std::string> regularFiles(const fs::path &root) {
    std::vector<std::string> files;
    for (const auto &entry : fs::recursive_directory_iterator(root)) {
        if (entry.path().filename() == ".DS_Store" || !fs::is_regular_file(entry.symlink_status())) {
            continue;
        }
        const auto path = entry.path().lexically_relative(root).generic_string();
        if (std::any_of(path.begin(), path.end(), [](unsigned char byte) { return byte < 32 || byte == 127; })) {
            throw std::runtime_error("invalid runtime path");
        }
        files.push_back(path);
    }
    std::sort(files.begin(), files.end());
    return files;
}

Bytes readFile(const fs::path &path) {
    std::ifstream input(path, std::ios::binary | std::ios::ate);
    const auto length = input.tellg();
    if (length < 0 || length > 512 * 1024 * 1024) {
        throw std::runtime_error("invalid runtime file: " + path.string());
    }
    Bytes bytes(static_cast<size_t>(length));
    input.seekg(0);
    if (!bytes.empty() && !input.read(reinterpret_cast<char *>(bytes.data()), length)) {
        throw std::runtime_error("could not read runtime file: " + path.string());
    }
    return bytes;
}

template <class Handler> void forEachChunk(const Bytes &bytes, Handler handleChunk) {
    // A fixed SplitMix64 table makes the Buzhash boundaries reproducible.
    static const auto table = [] {
        std::array<uint64_t, 256> table{};
        uint64_t seed = 0x548689a12342627c;
        for (auto &value : table) {
            seed += 0x9e3779b97f4a7c15;
            auto mixed = seed;
            mixed = (mixed ^ (mixed >> 30)) * 0xbf58476d1ce4e5b9;
            mixed = (mixed ^ (mixed >> 27)) * 0x94d049bb133111eb;
            value = mixed ^ (mixed >> 31);
        }
        return table;
    }();

    size_t start = 0;
    uint64_t hash = 0;
    for (size_t i = 0; i < bytes.size(); ++i) {
        hash = std::rotl(hash, 1) ^ table[bytes[i]];
        if (i >= rollingWindow) {
            hash ^= std::rotl(table[bytes[i - rollingWindow]], static_cast<int>(rollingWindow));
        }
        const size_t length = i + 1 - start;
        if (length < minimumChunkSize || ((hash & (targetChunkSize - 1)) != 0 && length < maximumChunkSize)) {
            continue;
        }
        handleChunk(start, length);
        start = i + 1;
    }
    if (start < bytes.size()) {
        handleChunk(start, bytes.size() - start);
    }
}

void indexRuntime(const fs::path &base, const fs::path &target, const fs::path &work) {
    auto basePaths = regularFiles(base);
    // Older MiPlay installations could write a renderer into the stable
    // source tree. Both that tree and the untouched release must be usable.
    constexpr std::array mutableRendererPaths{
        "lib/wine/x86_64-unix/winemetal.so",
        "lib/wine/x86_64-windows/d3d10core.dll",
        "lib/wine/x86_64-windows/d3d11.dll",
        "lib/wine/x86_64-windows/dxgi.dll",
    };
    std::erase_if(basePaths, [&](const auto &path) {
        return std::find(mutableRendererPaths.begin(), mutableRendererPaths.end(), path) != mutableRendererPaths.end();
    });
    const auto targetPaths = regularFiles(target);
    std::ofstream baseList(work / "base.tsv");
    std::ofstream targetList(work / "target.tsv");
    std::ofstream layout(work / "layout.tsv");
    std::ofstream payload(work / "payload", std::ios::binary);
    ChunkIndex baseIndex;
    ChunkIndex literalIndex;
    size_t nextPayloadOffset = 0;

    for (size_t i = 0; i < basePaths.size(); ++i) {
        const auto bytes = readFile(base / basePaths[i]);
        baseList << basePaths[i] << '\t' << bytes.size() << '\t' << hexDigest(sha256(bytes.data(), bytes.size())) << '\n';
        forEachChunk(bytes, [&](size_t offset, size_t length) {
            const auto digest = sha256(bytes.data() + offset, length);
            baseIndex.try_emplace(digest, ChunkLocation{i, offset, length});
        });
    }

    for (const auto &path : targetPaths) {
        const auto bytes = readFile(target / path);
        targetList << path << '\t' << bytes.size() << '\t' << hexDigest(sha256(bytes.data(), bytes.size())) << '\n';
        layout << "F\n";
        forEachChunk(bytes, [&](size_t offset, size_t length) {
            const auto digest = sha256(bytes.data() + offset, length);
            if (const auto match = baseIndex.find(digest); match != baseIndex.end()) {
                const auto chunk = match->second;
                if (chunk.length != length) {
                    throw std::runtime_error("SHA-256 collision");
                }
                layout << chunk.fileIndex << '\t' << chunk.offset << '\t' << length << '\n';
                return;
            }
            const auto [literal, inserted] = literalIndex.try_emplace(
                digest, ChunkLocation{0, nextPayloadOffset, length}
            );
            if (literal->second.length != length) {
                throw std::runtime_error("SHA-256 collision");
            }
            layout << "-1\t" << literal->second.offset << '\t' << length << '\n';
            if (inserted) {
                payload.write(reinterpret_cast<const char *>(bytes.data() + offset), length);
                nextPayloadOffset += length;
            }
        });
    }
    baseList.close();
    targetList.close();
    layout.close();
    payload.close();
    if (!baseList || !targetList || !layout || !payload) {
        throw std::runtime_error("could not write CDC index");
    }
}
} // namespace

int main(int argc, char **argv) {
    if (argc != 4) {
        std::cerr << "usage: index_wine_cdc BASE_RUNTIME TARGET_RUNTIME WORK_DIRECTORY\n";
        return 2;
    }
    try {
        indexRuntime(argv[1], argv[2], argv[3]);
    } catch (const std::exception &error) {
        std::cerr << error.what() << '\n';
        return 1;
    }
    return 0;
}
