const fx = @import("effect");

pub fn main() void {
    const work: fx.memory.FramePool(.work) = undefined;
    const frames: fx.memory.RunFrames = .{
        .work = work,
        .cleanup = work,
    };
    _ = frames;
}
