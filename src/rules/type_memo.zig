const PythonTypingKind = @import("assertion.zig").assert_parameters.PythonTypingKind;
const Name = @import("recent.zig").Name;
const RecentType = @import("recent.zig").RecentType;

imported: RecentType(Name, Imported),
shadowed: RecentType(Name, bool),

const TypeMemo = @This();

pub const Imported = struct {
    enum_base: bool,
    exempt: bool,
    none_type: bool,
    typing: PythonTypingKind,

    pub const none: Imported = .{
        .enum_base = false,
        .exempt = false,
        .none_type = false,
        .typing = .other,
    };
};

pub const empty: TypeMemo = .{ .imported = .empty, .shadowed = .empty };
