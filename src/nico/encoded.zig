//! Input to the container reader. Each track has its own event sequence.
pub const Track = enum {
    /// The primary playlist can contain both video and audio.
    primary,
    alternate_audio,
};

pub const Interval = struct {
    position_ns: u64,
    duration_ns: u64,
};

pub const Segment = struct {
    /// Playlist time. The container supplies the samples' DTS and PTS.
    position_ns: u64,
    duration_ns: u64,
    /// Clear the container and decoder state for this track before reading.
    reset_decoder: bool,
    /// Consume a supplied initialization section before the media bytes.
    init_bytes: ?[]const u8,
    bytes: []const u8,
};

/// Byte slices live in the caller's segment arena. The consumer must take
/// ownership of any data it needs after that arena is reset.
pub const Event = union(enum) {
    segment: Segment,
    gap: Interval,
    /// Drop queued output and suppress presentation before this playlist time.
    seek: u64,
    /// The current live snapshot ran out. More segments may become available.
    waiting,
    /// The track ended. The consumer can drain its remaining decoded output.
    end,
};
