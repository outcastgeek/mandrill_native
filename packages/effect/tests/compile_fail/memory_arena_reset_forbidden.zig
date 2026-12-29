const fx = @import("effect");

fn tryReset(view: fx.memory.run_arena.ScratchView) void {
    view.reset();
}

pub fn main() void {
    _ = &tryReset;
}
