// Portable regression checks for V15.3 StableScan primitives.
// Build from the project root:
// clang++ -std=c++17 -Wall -Wextra -Werror -I../stubs -I. \
//   Memory-v15.3-RegressionTests.cpp -o Memory-v15.3-RegressionTests
#include "Memory.cpp"

#include <cassert>
#include <cstdint>
#include <cstdio>
#include <cstring>
#include <unordered_set>
#include <vector>

namespace {
constexpr uintptr_t kMockBase = 0x100000;
constexpr size_t kMockHoleStart = 16U * 1024U;
constexpr size_t kMockHoleEnd = 32U * 1024U;

kern_return_t MockRead(mach_port_t,
                       vm_address_t remoteAddress,
                       vm_size_t length,
                       vm_address_t localAddress,
                       vm_size_t* received) {
    if (remoteAddress < kMockBase) return KERN_FAILURE;
    const uintptr_t offset = remoteAddress - kMockBase;
    if (offset > 64U * 1024U || length > 64U * 1024U - offset) return KERN_FAILURE;
    const uintptr_t end = offset + length;
    if (offset < kMockHoleEnd && end > kMockHoleStart) return KERN_FAILURE;
    std::memset(reinterpret_cast<void*>(localAddress), 0x5A, length);
    if (received) *received = length;
    return KERN_SUCCESS;
}
}

int main() {
    // A local pointer is readable only if all bytes are in the backing buffer
    // and inside one span known to have been read successfully.
    alignas(uintptr_t) uint8_t bytes[32]{};
    const uintptr_t expectedA = 0x1122334455667788ULL;
    const uintptr_t expectedB = 0x8877665544332211ULL;
    std::memcpy(bytes + 0, &expectedA, sizeof(expectedA));
    std::memcpy(bytes + 16, &expectedB, sizeof(expectedB));
    const std::vector<ReadSpan> spans{{0, 8}, {16, 8}};
    const LocalReadView view{bytes, 0x1000, sizeof(bytes), &spans};

    uintptr_t value = 0;
    assert(ReadLocalPointer(view, 0x1000, value) && value == expectedA);
    assert(!ReadLocalPointer(view, 0x1008, value)); // unread gap
    assert(ReadLocalPointer(view, 0x1010, value) && value == expectedB);
    assert(!ReadLocalPointer(view, 0x1018, value)); // beyond valid span
    assert(!ReadLocalPointer(view, 0x101D, value)); // crosses buffer end
    assert(!ReadLocalPointer(view, 0x0FFF, value)); // below base

    const std::vector<ReadSpan> malformedSpan{{24, 16}};
    const LocalReadView malformedView{bytes, 0x1000, sizeof(bytes), &malformedSpan};
    assert(!ReadLocalPointer(malformedView, 0x1018, value));

    // Recovery must return only readable spans; the inaccessible middle page
    // must never be exposed as valid local memory.
    g_vm_read_override = &MockRead;
    ScanBudget readBudget{};
    std::array<uint8_t, 64U * 1024U> recoveryBuffer{};
    std::vector<ReadSpan> recoveredSpans;
    size_t recoveredBytes = 0;
    const bool recovered = ReadRemoteAdaptive(
        77, kMockBase, recoveryBuffer.data(), recoveryBuffer.size(),
        16U * 1024U, recoveredSpans, recoveredBytes, readBudget);
    assert(recovered);
    assert(recoveredBytes == 48U * 1024U);
    assert(recoveredSpans.size() == 2);
    assert(recoveredSpans[0].offset == 0 && recoveredSpans[0].length == 16U * 1024U);
    assert(recoveredSpans[1].offset == 32U * 1024U && recoveredSpans[1].length == 32U * 1024U);
    const LocalReadView recoveredView{
        recoveryBuffer.data(), kMockBase, recoveryBuffer.size(), &recoveredSpans};
    assert(ReadLocalPointer(recoveredView, kMockBase, value));
    assert(!ReadLocalPointer(recoveredView, kMockBase + kMockHoleStart, value));
    assert(ReadLocalPointer(recoveredView, kMockBase + kMockHoleEnd, value));
    g_vm_read_override = nullptr;

    // Progress survives reordering and insertion of a new VM region.
    CandidateTierProgress progress{};
    const RegionKey a{0x100000, 0x2000, VM_PROT_READ};
    const RegionKey b{0x200000, 0x3000, VM_PROT_READ | VM_PROT_WRITE};
    const RegionKey c{0x300000, 0x1000, VM_PROT_READ};
    std::unordered_set<RegionKey, RegionKeyHash> first{{a}, {b}};
    ReconcileProgress(progress, 0xAABBCCDD, first);
    progress.completed.insert(a);
    progress.cursor = {b, b.base + 0x1000};

    std::unordered_set<RegionKey, RegionKeyHash> reordered{{c}, {b}, {a}};
    ReconcileProgress(progress, 0xAABBCCDD, reordered);
    assert(progress.completed.find(a) != progress.completed.end());
    assert(progress.cursor.active == b);
    assert(progress.cursor.address == b.base + 0x1000);
    assert(progress.completed.find(c) == progress.completed.end());

    // A changed mapping identity is new work; completed keys are pruned while
    // the absolute cursor remains available to bind to the replacement range.
    const RegionKey bChanged{b.base, b.size + 0x1000, b.protection};
    std::unordered_set<RegionKey, RegionKeyHash> changed{{a}, {bChanged}, {c}};
    ReconcileProgress(progress, 0xAABBCCDD, changed);
    assert(progress.completed.find(a) != progress.completed.end());
    assert(progress.completed.find(b) == progress.completed.end());
    assert(progress.cursor.active.base == 0);
    assert(progress.cursor.address == b.base + 0x1000);

    const std::vector<ReadableRange> changedRanges{
        {a.base, a.size, a.protection},
        {bChanged.base, bChanged.size, bChanged.protection},
        {c.base, c.size, c.protection}
    };
    const ReadableRange* resume = FindResumeRegion(changedRanges, progress);
    assert(resume != nullptr && resume->base == bChanged.base);

    // A later expansion keeps the absolute position even though the key changes again.
    progress.cursor = {bChanged, b.base + 0x1800};
    const RegionKey bExpanded{b.base, b.size + 0x2000, b.protection};
    std::unordered_set<RegionKey, RegionKeyHash> expanded{{a}, {bExpanded}, {c}};
    ReconcileProgress(progress, 0xAABBCCDD, expanded);
    assert(progress.cursor.active.base == 0);
    assert(progress.cursor.address == b.base + 0x1800);
    const std::vector<ReadableRange> expandedRanges{
        {a.base, a.size, a.protection},
        {bExpanded.base, bExpanded.size, bExpanded.protection},
        {c.base, c.size, c.protection}
    };
    resume = FindResumeRegion(expandedRanges, progress);
    assert(resume != nullptr && resume->base == bExpanded.base);

    // Read-gap mappings require one retry, then do not loop forever.
    progress.completed.insert(a);
    progress.withReadGaps.insert(a);
    assert(!IsTierComplete(progress, std::unordered_set<RegionKey, RegionKeyHash>{{a}}));
    progress.gapRetryCount[a] = 1;
    assert(IsTierComplete(progress, std::unordered_set<RegionKey, RegionKeyHash>{{a}}));

    // A context change invalidates all session-specific progress, including cursor.
    ReconcileProgress(progress, 0x11223344, changed);
    assert(progress.completed.empty());
    assert(progress.withReadGaps.empty());
    assert(progress.cursor.active.base == 0);
    assert(progress.cursor.address == 0);

    std::puts("StableScan regression tests: PASS");
    return 0;
}
