// SPDX-License-Identifier: MIT
#include "grafit_sizes.hpp"
#include <cassert>
#include <cstdio>
#include <fstream>

using namespace uke::provision;
using grafit::disk::Mode;
using grafit::disk::Step;

template <class F> void refuse(F run) {
    try {
        run();
    } catch (const std::exception &) {
        return;
    }
    throw std::runtime_error("Unsafe GPT input accepted");
}
template <class T> void put(T &out, unsigned at, std::uint64_t value, unsigned count = 8) {
    for (unsigned i = 0; i < count; ++i)
        out.at(at + i) = static_cast<unsigned char>(value >> (8 * i));
}
void partition(Snapshot &s, Geometry d, unsigned slot, const std::string &name, std::uint64_t first,
               std::uint64_t size) {
    Entry e{};
    const auto type = gpt_type(name == "linux_swap" ? "0657fd6d-a4ab-43c4-84e5-0933c84b4f4f"
                                                    : "0fc63daf-8483-4772-8e79-3d69d8477de4");
    std::copy(type.begin(), type.end(), e.begin());
    e[16] = slot + 1;
    put(e, 32, first / d.sector);
    put(e, 40, (first + size) / d.sector - 1);
    for (unsigned i = 0; i < name.size(); ++i)
        e[56 + i * 2] = name[i];
    for (int j : {2, 3})
        std::copy(e.begin(), e.end(), s[j].bytes.begin() + slot * 128);
}
void seal(Snapshot &s, Geometry d) {
    for (int i : {1, 4}) {
        auto &h = s[i].bytes;
        std::copy_n("EFI PART", 8, h.begin());
        put(h, 8, 0x10000, 4);
        put(h, 12, 92, 4);
        put(h, 16, 0, 4);
        put(h, 24, i == 1 ? 1 : d.end());
        put(h, 32, i == 1 ? d.end() : 1);
        put(h, 40, mib / d.sector);
        put(h, 48, d.backup_table() - 1);
        h[56] = 1;
        put(h, 72, i == 1 ? 2 : d.backup_table());
        put(h, 80, 128, 4);
        put(h, 84, 128, 4);
        put(h, 88, checksum(s[2].bytes, table_bytes), 4);
        put(h, 16, checksum(h, 92), 4);
    }
}
void media(const Packet &packet, const Bytes &raw) {
    char temporary[] = "/tmp/uke-gpt-test.XXXXXX";
    assert(mkdtemp(temporary));
    const fs::path directory(temporary);
    File root(directory, O_RDONLY | O_DIRECTORY);
    auto save = [&](const char *name, const Bytes &bytes) {
        std::ofstream out(directory / name, std::ios::binary);
        out.write(reinterpret_cast<const char *>(bytes.data()), bytes.size());
        assert(out.good());
    };
    refuse([&] { grafit::disk::verifyExternal(root.fd); });
    refuse([&] { grafit::disk::verifyBackup(root.fd, packet); });
    save("stock.gpt", grafit::disk::snapshotBytes(packet.stock));
    save("rollback.gpt", grafit::disk::snapshotBytes(packet.before));
    grafit::disk::verifyBackup(root.fd, packet);
    save("rollback.gpt", grafit::disk::snapshotBytes(packet.target));
    refuse([&] { grafit::disk::verifyBackup(root.fd, packet); });
    for (auto name : {"backup.verified", "payload.verified", "fallback.verified"})
        save(name, {1, 2});
    const std::string boot(36, 'a');
    auto original = grafit::disk::approval(root.fd, raw, boot, false);
    assert(original != grafit::disk::approval(root.fd, raw, boot, true));
    assert(original != grafit::disk::approval(root.fd, raw, std::string(36, 'b'), false));
    save("backup.verified", {3});
    assert(original != grafit::disk::approval(root.fd, raw, boot, false));
    fs::remove(directory / "backup.verified");
    fs::create_symlink("payload.verified", directory / "backup.verified");
    refuse([&] { grafit::disk::approval(root.fd, raw, boot, false); });
    fs::remove_all(directory);
}
void localMediaTest(const Packet &p) {
    using namespace grafit::disk;
    char temporary[] = "/tmp/uke-local-test.XXXXXX";
    assert(mkdtemp(temporary));
    fs::path directory(temporary);
    File root(directory, O_RDONLY | O_DIRECTORY);
    refuse([&] { localMedia(root.fd); });
    refuse([&] { preserveLocal(root.fd, p, false); });
    preserveLocal(root.fd, p, true);
    preserveLocal(root.fd, p, true);
    preserveLocal(root.fd, p, false);
    assert(same_snapshot(loadStock(root.fd, p.unit, p.disk), p.stock));
    auto raw = encodeLocal(p);
    auto decoded =
        parse_packet(raw, digest(raw), phrase(restoring(p.action) ? Mode::Stock : Mode::Single));
    assert(same_snapshot(decoded.target, p.target));
    auto path = directory / localFolder(p.unit) / ("rollback-" + digest(raw) + ".gpt");
    fs::remove(path);
    refuse([&] { preserveLocal(root.fd, p, false); });
    fs::create_symlink("stock.gpt", path);
    refuse([&] { preserveLocal(root.fd, p, true); });
    fs::remove(path);
    std::ofstream(path) << "old";
    refuse([&] { preserveLocal(root.fd, p, true); });
    assert(fs::file_size(path) == 3);
    fs::remove_all(directory);
}
void trial(unsigned sector, bool single) {
    const auto d = geometry(124 * gib, sector);
    auto stock = empty_snapshot(d);
    stock[0].bytes[510] = 0x55;
    stock[0].bytes[511] = 0xaa;
    partition(stock, d, 0, "super", mib, 800 * mib);
    partition(stock, d, 1, "userdata", gib, 120 * gib);
    seal(stock, d);
    auto split = stock;
    if (single) {
        partition(split, d, 1, "linux", gib, 119 * gib);
        partition(split, d, 2, "linux_swap", 120 * gib, gib);
    } else {
        partition(split, d, 1, "userdata", gib, 80 * gib - 4 * mib);
        partition(split, d, 2, "uke_boot_state", 81 * gib - 4 * mib, 4 * mib);
        partition(split, d, 3, "linux", 81 * gib, 40 * gib);
    }
    seal(split, d);
    auto setup = single ? GptAction::linuxOnly : GptAction::setup;
    auto restore = single ? GptAction::restoreLinux : GptAction::restore;
    auto mode = single ? Mode::Single : Mode::Dual;
    grafit::Sizes sizes;
    sizes.pool = 120 * 1024;
    sizes.root = 40 * 1024;
    if (single)
        sizes.swap = 1024;
    const auto unit = std::string(64, '1');
    auto generated = grafit::disk::generate(stock, d, unit, mode, sizes);
    grafit::disk::matchPlan(generated, mode, sizes);
    assert(same_snapshot(generated.target,
                         grafit::disk::generate(stock, d, unit, mode, sizes).target));
    assert(
        !same_snapshot(generated.target,
                       grafit::disk::generate(stock, d, std::string(64, '2'), mode, sizes).target));
    refuse([&] { grafit::disk::generate(stock, d, unit, Mode::Invalid, sizes); });
    refuse([&] { grafit::disk::generate(generated.target, d, unit, mode, sizes); });
    auto wrong = sizes;
    ++wrong.pool;
    refuse([&] { grafit::disk::generate(stock, d, unit, mode, wrong); });
    auto full = sizes;
    full.rescue = 2048;
    full.esp = 512;
    full.boot = 1024;
    full.swap = 8192;
    auto extras = grafit::disk::generate(stock, d, unit, mode, full);
    grafit::disk::matchPlan(extras, mode, full);
    auto restored = grafit::disk::restoreLocal(stock, extras.target, d, unit);
    assert(same_snapshot(restored.target, stock));
    localMediaTest(extras);
    localMediaTest(restored);
    refuse([&] { grafit::disk::restoreLocal(stock, extras.target, d, std::string(64, '2')); });
    auto fakeStock = stock;
    fakeStock[1].bytes[57] = fakeStock[4].bytes[57] = 2;
    seal(fakeStock, d);
    refuse([&] { grafit::disk::restoreLocal(fakeStock, extras.target, d, unit); });
    auto selector = uke::provision::DataLun{};
    selector.add("userdata", "/ufs/sda");
    selector.add("linux", "/ufs/sda");
    assert(selector.parent == "/ufs/sda" && selector.linux && selector.userdata);
    refuse([&] { selector.add("linux", "/ufs/sda"); });
    refuse([&] { selector.add("userdata", "/ufs/sdb"); });
    auto noCall = [](int) {
        assert(false);
        return false;
    };
    assert(grafit::disk::inspectLocalWith(noCall, true, mode, sizes, true).step == Step::Profile);
    assert(grafit::disk::inspectLocalWith(noCall, false, mode, sizes, true).step == Step::Profile);
    const std::string header = "UKE-GPT-APPLY 1\n" + std::to_string(sector) + " " +
                               std::to_string(d.capacity) + (single ? " linux-only " : " setup ") +
                               std::string(64, '1') + "\n";
    Bytes data(header.begin(), header.end());
    for (auto snapshot : {stock, stock, split}) {
        auto bytes = grafit::disk::snapshotBytes(snapshot);
        data.insert(data.end(), bytes.begin(), bytes.end());
    }
    const auto sha = digest(data);
    refuse([&] { parse_packet(data, sha, ""); });
    refuse([&] { parse_packet(data, std::string(64, '0'), "ERASE USERDATA"); });
    auto packet = parse_packet(data, sha, "ERASE USERDATA");
    media(packet, data);
    grafit::disk::matchPlan(packet, mode, sizes);
    refuse([&] { grafit::disk::matchPlan(packet, Mode::Invalid, sizes); });
    refuse([&] { grafit::disk::matchPlan(packet, Mode::Stock, sizes); });
    ++sizes.pool;
    refuse([&] { grafit::disk::matchPlan(packet, mode, sizes); });
    --sizes.pool;
    packet.unit = "-";
    refuse([&] { grafit::disk::matchPlan(packet, mode, sizes); });
    const auto result = grafit::disk::inspectWith(
        [](int) {
            assert(false);
            return false;
        },
        true, mode, sizes);
    assert(result.step == Step::Profile);
    assert(!grafit::disk::checkProfile(true));
    auto invalid = split;
    partition(invalid, d, 0, "super", 2 * mib, 700 * mib);
    seal(invalid, d);
    refuse([&] { check_transition(stock, stock, invalid, d, setup); });
    invalid = split;
    invalid[3].bytes[1] ^= 1;
    refuse([&] { check_transition(stock, stock, invalid, d, setup); });

    auto cleanup = [](FILE *f) { std::fclose(f); };
    std::unique_ptr<FILE, decltype(cleanup)> image(std::tmpfile(), cleanup);
    assert(image);
    const int fd = fileno(image.get());
    struct stat st{};
    assert(!fstat(fd, &st) && S_ISREG(st.st_mode) && ftruncate(fd, d.capacity) == 0);
    refuse([&] { grafit::disk::targetCheck(fd, {}, packet); });
    for (auto &region : stock)
        assert(pwrite(fd, region.bytes.data(), region.bytes.size(), region.offset) ==
               ssize_t(region.bytes.size()));
    assert(matches_snapshot(fd, stock));
    for (unsigned i = 1; i <= 4; ++i) {
        refuse([&] { commit_gpt(fd, stock, stock, extras.target, d, extras.action, false, i); });
        assert(verify_preimage(fd, stock, extras.target, d, true) == i);
        commit_gpt(fd, stock, stock, extras.target, d, extras.action, true);
        const auto rollback = grafit::disk::restoreLocal(stock, read_snapshot(fd, d), d, unit);
        commit_gpt(fd, stock, rollback.before, rollback.target, d, rollback.action, false);
        assert(matches_snapshot(fd, stock));
    }
    refuse([&] { commit_gpt(fd, stock, stock, invalid, d, setup, false); });
    assert(matches_snapshot(fd, stock));
    for (unsigned i = 1; i <= 4; ++i) {
        refuse([&] { commit_gpt(fd, stock, stock, split, d, setup, false, i); });
        refuse([&] { verify_preimage(fd, stock, split, d, false); });
        assert(verify_preimage(fd, stock, split, d, true) == i);
        commit_gpt(fd, stock, stock, split, d, setup, true);
        assert(matches_snapshot(fd, split));
        commit_gpt(fd, stock, split, stock, d, restore, false);
        assert(matches_snapshot(fd, stock));
    }
}
void signatures() {
    auto *key = EVP_PKEY_Q_keygen(nullptr, nullptr, "ED25519");
    const std::string message = "synthetic signed approval";
    auto *ctx = EVP_MD_CTX_new();
    assert(key && ctx && EVP_DigestSignInit(ctx, nullptr, nullptr, nullptr, key) == 1);
    Bytes sig(64);
    size_t n = sig.size();
    assert(EVP_DigestSign(ctx, sig.data(), &n,
                          reinterpret_cast<const unsigned char *>(message.data()),
                          message.size()) == 1);
    grafit::disk::verifySignature(key, message, sig);
    refuse([&] { grafit::disk::verifySignature(key, message + "changed", sig); });
    EVP_MD_CTX_free(ctx);
    EVP_PKEY_free(key);
}
void stockGeometries() {
    using namespace grafit::disk;
    for (auto bytes : {0x73d7700000ULL, 0x37d7700000ULL, 0x1a767fb000ULL}) {
        const auto d = geometry(13 * gib + bytes, 4096);
        auto stock = empty_snapshot(d);
        stock[0].bytes[510] = 0x55;
        stock[0].bytes[511] = 0xaa;
        partition(stock, d, 0, "super", 12 * gib - 11274289152ULL, 11274289152ULL);
        partition(stock, d, 1, "userdata", 12 * gib, bytes);
        partition(stock, d, 2, "misc", mib, 4 * mib);
        partition(stock, d, 3, "metadata", 5 * mib, 64 * mib);
        seal(stock, d);
        assert(physicalArea(stock, d).size == bytes);
        grafit::Sizes s;
        s.pool = bytes / mib;
        s.root = 40 * 1024;
        s.swap = 1024;
        for (auto mode : {Mode::Dual, Mode::Single}) {
            const auto packet = generate(stock, d, std::string(64, 'b'), mode, s);
            assert(same_snapshot(restoreLocal(stock, packet.target, d, packet.unit).target, stock));
            refuse([&] { physicalArea(packet.target, d); });
        }
        partition(stock, d, 0, "super", 12 * gib - 11274289152ULL, 11274289152ULL - mib);
        seal(stock, d);
        refuse([&] { physicalArea(stock, d); });
    }
}
int main() {
    stockGeometries();
    signatures();
    for (unsigned sector : {512, 4096})
        for (bool single : {false, true})
            trial(sector, single);
    std::puts("Uke GPT sparse image tests passed");
}
