//! Engine prompt request/answer broker (question, text, password).

const std = @import("std");
const Clock = std.Io.Clock;
const Io = std.Io;
const task_mod = @import("task.zig");
const PromptView = task_mod.PromptView;
const PromptAnswer = task_mod.PromptAnswer;
const PromptScratch = task_mod.PromptScratch;
const escape = task_mod.escape;

pub fn askPrompt(t: anytype, kind: PromptView.Kind, title: []const u8, message: []const u8, choices: []const []const u8, default: u8) PromptAnswer {
        t.prompt_answered_a.store(false, .release);
        {
            t.logLock();
            defer t.logUnlock();
            t.prompt_kind_a.store(@intFromEnum(kind), .release);
            t.prompt_default_a.store(default, .release);
            t.prompt_title_len = @min(title.len, t.prompt_title_buf.len);
            @memcpy(t.prompt_title_buf[0..t.prompt_title_len], title[0..t.prompt_title_len]);
            t.prompt_msg_len = @min(message.len, t.prompt_msg_buf.len);
            @memcpy(t.prompt_msg_buf[0..t.prompt_msg_len], message[0..t.prompt_msg_len]);
            t.prompt_n_choices = @min(choices.len, t.prompt_choices.len);
            for (0..t.prompt_n_choices) |i| {
                const c = choices[i];
                const n = @min(c.len, 48);
                @memcpy(t.prompt_choices[i][0..n], c[0..n]);
                t.prompt_choice_lens[i] = n;
            }
            t.prompt_active_a.store(true, .release);
        }

        // stream the request so front ends see it immediately
        var esc: [640]u8 = undefined;
        t.emitJson("{{\"event\":\"prompt_request\",\"kind\":\"{s}\",\"title\":\"{s}\",\"message\":\"{s}\",\"choices\":[{s}],\"default\":{d}}}", .{
            @tagName(kind),
            escape(title, &esc),
            blk: {
                var esc2: [1280]u8 = undefined;
                break :blk escape(message, &esc2);
            },
            blk: {
                var buf: [256]u8 = undefined;
                var fbs: std.ArrayList(u8) = .initBuffer(&buf);
                for (choices, 0..) |c, i| {
                    if (i > 0) fbs.appendAssumeCapacity(',');
                    fbs.appendAssumeCapacity('"');
                    const n = @min(c.len, 48);
                    for (c[0..n]) |ch| {
                        if (ch == '"' or ch == '\\') fbs.appendAssumeCapacity('\\');
                        fbs.appendAssumeCapacity(ch);
                    }
                    fbs.appendAssumeCapacity('"');
                }
                break :blk buf;
            },
            default,
        });
        t.logLineFmt("   (asking: {s})", .{title});

        if (t.prompt_fn) |f| {
            var view = PromptView{
                .kind = kind,
                .title = t.prompt_title_buf[0..t.prompt_title_len],
                .message = t.prompt_msg_buf[0..t.prompt_msg_len],
                .choices = t.prompt_choices[0..t.prompt_n_choices],
                .choice_lens = t.prompt_choice_lens[0..t.prompt_n_choices],
                .default = default,
            };
            t.prompt_active_a.store(false, .release);
            if (t.cancelled()) return .{ .kind = .cancelled };
            if (f(t.prompt_fn_ctx, &view)) |answer| {
                t.storeAnswer(answer);
                return .{ .kind = .answered, .text = t.prompt_answer_buf[0..t.prompt_answer_len] };
            }
            return .{ .kind = .cancelled };
        }

        // spawned mode: spin until the front end answers or cancel fires
        while (!t.prompt_answered_a.load(.acquire) and !t.cancel_flag.load(.acquire)) {
            Clock.Duration.sleep(.{ .raw = .fromMilliseconds(50), .clock = .awake }, t.io) catch {};
        }
        t.prompt_active_a.store(false, .release);
        if (t.cancel_flag.load(.acquire)) return .{ .kind = .cancelled };
        return .{ .kind = .answered, .text = t.prompt_answer_buf[0..t.prompt_answer_len] };
    }

pub fn storeAnswer(t: anytype, answer: []const u8) void {
        t.logLock();
        defer t.logUnlock();
        t.prompt_answer_len = @min(answer.len, t.prompt_answer_buf.len);
        @memcpy(t.prompt_answer_buf[0..t.prompt_answer_len], answer[0..t.prompt_answer_len]);
        t.prompt_answered_a.store(true, .release);
    }

pub fn pendingPrompt(t: anytype, out: *PromptScratch) ?*const PromptScratch {
        if (!t.prompt_active_a.load(.acquire)) return null;
        t.logLock();
        defer t.logUnlock();
        out.kind = @enumFromInt(t.prompt_kind_a.load(.acquire));
        out.title_len = t.prompt_title_len;
        @memcpy(out.title_buf[0..out.title_len], t.prompt_title_buf[0..t.prompt_title_len]);
        out.msg_len = t.prompt_msg_len;
        @memcpy(out.msg_buf[0..out.msg_len], t.prompt_msg_buf[0..t.prompt_msg_len]);
        out.n_choices = t.prompt_n_choices;
        out.default = t.prompt_default_a.load(.acquire);
        for (0..out.n_choices) |i| {
            out.choice_lens[i] = t.prompt_choice_lens[i];
            @memcpy(out.choices[i][0..out.choice_lens[i]], t.prompt_choices[i][0..out.choice_lens[i]]);
        }
        return out;
    }

pub fn answerPrompt(t: anytype, answer: []const u8) bool {
        if (!t.prompt_active_a.load(.acquire)) return false;
        t.storeAnswer(answer);
        return true;
    }
