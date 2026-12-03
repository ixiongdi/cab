const std = @import("std");
const testing = std.testing;
const translate = @import("translate.zig");

test "chat SSE to anthropic SSE" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var translator = translate.ChatToAnthropic.init(arena);
    defer translator.deinit();

    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();

    const sse =
        \\data: {"id":"c1","model":"m","choices":[{"delta":{"role":"assistant","content":"Hi"}}]}
        \\
        \\data: {"id":"c1","choices":[{"delta":{"tool_calls":[{"index":0,"id":"call_1","type":"function","function":{"name":"read","arguments":"{\"path\":"}}]}}]}
        \\
        \\data: {"id":"c1","choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"\"a.go\"}"}}]},"finish_reason":"tool_calls"}]}
        \\
        \\data: {"id":"c1","choices":[],"usage":{"prompt_tokens":10,"completion_tokens":5}}
        \\
        \\data: [DONE]
        \\
    ;

    try translator.feed(sse, &out.writer);
    try translator.finish(&out.writer);

    const text = out.written();
    try testing.expect(std.mem.find(u8, text, "message_start") != null);
    try testing.expect(std.mem.find(u8, text, "text_delta") != null);
    try testing.expect(std.mem.find(u8, text, "tool_use") != null);
    try testing.expect(std.mem.find(u8, text, "input_json_delta") != null);
    try testing.expect(std.mem.find(u8, text, "message_stop") != null);
    try testing.expect(std.mem.find(u8, text, "\"output_tokens\":5") != null);
}

test "anthropic SSE to chat SSE" {
    var arena_state = std.heap.ArenaAllocator.init(testing.allocator);
    defer arena_state.deinit();
    const arena = arena_state.allocator();

    var translator = translate.AnthropicToChat.init(arena);
    defer translator.deinit();

    var out: std.Io.Writer.Allocating = .init(arena);
    defer out.deinit();

    const sse =
        \\event: message_start
        \\data: {"type":"message_start","message":{"id":"msg_1","model":"m","usage":{"input_tokens":7,"cache_read_input_tokens":3}}}
        \\
        \\event: content_block_start
        \\data: {"type":"content_block_start","index":0,"content_block":{"type":"text","text":""}}
        \\
        \\event: content_block_delta
        \\data: {"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"hello"}}
        \\
        \\event: content_block_stop
        \\data: {"type":"content_block_stop","index":0}
        \\
        \\event: content_block_start
        \\data: {"type":"content_block_start","index":1,"content_block":{"type":"tool_use","id":"toolu_1","name":"ls","input":{}}}
        \\
        \\event: content_block_delta
        \\data: {"type":"content_block_delta","index":1,"delta":{"type":"input_json_delta","partial_json":"{\"dir\":\".\"}"}}
        \\
        \\event: content_block_stop
        \\data: {"type":"content_block_stop","index":1}
        \\
        \\event: message_delta
        \\data: {"type":"message_delta","delta":{"stop_reason":"tool_use"},"usage":{"output_tokens":4}}
        \\
        \\event: message_stop
        \\data: {"type":"message_stop"}
        \\
    ;

    try translator.feed(sse, &out.writer);
    try translator.finish(&out.writer);

    const text = out.written();
    try testing.expect(std.mem.find(u8, text, "\"content\":\"hello\"") != null);
    try testing.expect(std.mem.find(u8, text, "tool_calls") != null);
    try testing.expect(std.mem.find(u8, text, "\"finish_reason\":\"tool_calls\"") != null);
    try testing.expect(std.mem.find(u8, text, "\"prompt_tokens\":10") != null);
    try testing.expect(std.mem.find(u8, text, "data: [DONE]") != null);
}
