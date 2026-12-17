//! Slice-backed bitmap for freestanding bitset tracking.
//!
//! Operates on caller-supplied `[]usize` storage without dynamic allocation,
//! suitable for IRQ masks, slab object occupancy, and CPU affinity sets.

const std = @import("std");

/// Non-owning fixed-capacity bitmap backed by caller-provided machine words.
pub const Bitmap = struct {
    words: []usize,
    bit_count: usize,

    const bits_per_word: usize = @bitSizeOf(usize);

    /// Initializes a bitmap over `words` covering `bit_count` bits and clears all bits.
    pub fn initEmpty(words: []usize, bit_count: usize) Bitmap {
        std.debug.assert(words.len * bits_per_word >= bit_count);
        @memset(words, 0);
        return .{
            .words = words,
            .bit_count = bit_count,
        };
    }

    /// Returns the number of `usize` words required to store `bit_count` bits.
    pub fn wordsRequired(bit_count: usize) usize {
        return (bit_count + bits_per_word - 1) / bits_per_word;
    }

    /// Returns true if bit `index` is set.
    pub fn isSet(self: Bitmap, index: usize) bool {
        std.debug.assert(index < self.bit_count);
        const word_idx = index / bits_per_word;
        const bit_idx: std.math.Log2Int(usize) = @intCast(index % bits_per_word);
        return (self.words[word_idx] & (@as(usize, 1) << bit_idx)) != 0;
    }

    /// Sets bit `index` to 1.
    pub fn set(self: *Bitmap, index: usize) void {
        std.debug.assert(index < self.bit_count);
        const word_idx = index / bits_per_word;
        const bit_idx: std.math.Log2Int(usize) = @intCast(index % bits_per_word);
        self.words[word_idx] |= @as(usize, 1) << bit_idx;
    }

    /// Clears bit `index` to 0.
    pub fn clear(self: *Bitmap, index: usize) void {
        std.debug.assert(index < self.bit_count);
        const word_idx = index / bits_per_word;
        const bit_idx: std.math.Log2Int(usize) = @intCast(index % bits_per_word);
        self.words[word_idx] &= ~(@as(usize, 1) << bit_idx);
    }

    /// Finds the lowest-index unset (0) bit, sets it, and returns its index.
    /// Returns `null` if all bits are currently set.
    pub fn allocFirstClear(self: *Bitmap) ?usize {
        for (self.words, 0..) |word, word_idx| {
            const inverted = ~word;
            if (inverted == 0) continue;
            const tz: usize = @ctz(inverted);
            const bit_index = word_idx * bits_per_word + tz;
            if (bit_index >= self.bit_count) return null;
            self.set(bit_index);
            return bit_index;
        }
        return null;
    }

    /// Returns the total number of bits currently set to 1.
    pub fn countSet(self: Bitmap) usize {
        var total: usize = 0;
        const full_words = self.bit_count / bits_per_word;
        for (self.words[0..full_words]) |word| {
            total += @popCount(word);
        }
        const rem_bits = self.bit_count % bits_per_word;
        if (rem_bits != 0) {
            const mask = (@as(usize, 1) << @intCast(rem_bits)) - 1;
            total += @popCount(self.words[full_words] & mask);
        }
        return total;
    }
};

test "bitmap set, clear, allocate, and count" {
    const testing = std.testing;
    var backing: [2]usize = undefined;
    var bm = Bitmap.initEmpty(&backing, 70);

    try testing.expectEqual(@as(usize, 2), Bitmap.wordsRequired(70));
    try testing.expectEqual(@as(usize, 0), bm.countSet());

    for (0..70) |expected| {
        const allocated = bm.allocFirstClear() orelse return error.TestUnexpectedResult;
        try testing.expectEqual(expected, allocated);
        try testing.expect(bm.isSet(allocated));
    }
    try testing.expectEqual(@as(?usize, null), bm.allocFirstClear());
    try testing.expectEqual(@as(usize, 70), bm.countSet());

    bm.clear(13);
    bm.clear(65);
    try testing.expect(!bm.isSet(13));
    try testing.expectEqual(@as(usize, 68), bm.countSet());
    try testing.expectEqual(@as(?usize, 13), bm.allocFirstClear());
    try testing.expectEqual(@as(?usize, 65), bm.allocFirstClear());
}
