// Source the fixture machines cite. Not part of the library.
pub const VoiceStatus = enum(u32) { free = 1, done = 2, playing = 4, stopped = 8 };

/// A comment that names `fn hidden` and "const Hidden" declares neither.
pub const Voice = struct {
    loops: i32 = 1,
    paused: bool = false,
    done: bool = false,
    loaded: bool = false,

    pub fn load(self: *Voice, bytes: usize) bool {
        if (bytes == 0) return false;
        self.loaded = true;
        self.done = false;
        return true;
    }
    pub fn start(self: *Voice) void {
        if (!self.loaded) return;
        self.done = false;
        self.paused = false;
        backend_start(self);
    }
    pub fn stop(self: *Voice) void {
        if (self.paused) return;
        self.paused = true;
        backend_stop(self);
    }
    pub fn resumePlayback(self: *Voice) void {
        self.paused = false; // resume
        backend_start(self);
    }
    fn onEnd(self: *Voice) void {
        if (self.loops == 0) return self.rewind();
        self.loops -= 1;
        if (self.loops > 0) return self.rewind();
        self.done = true;
    }
    fn rewind(self: *Voice) void {
        backend_seek(self, 0);
    }
    pub fn release(self: *Voice) void {
        backend_uninit(self);
        self.loaded = false;
    }
};

pub const Timer = struct {
    hz: u32 = 0,
    running: bool = false,

    pub fn start(self: *Timer) bool {
        if (self.hz == 0) return false;
        self.running = true;
        return true;
    }
    pub fn stop(self: *Timer) void {
        self.running = false;
    }
};

extern "c" fn backend_start(*Voice) void;
extern "c" fn backend_stop(*Voice) void;
extern "c" fn backend_seek(*Voice, u64) void;
extern "c" fn backend_uninit(*Voice) void;
