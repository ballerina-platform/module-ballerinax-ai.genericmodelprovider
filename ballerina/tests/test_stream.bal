// Copyright (c) 2026 WSO2 LLC (http://www.wso2.com).
//
// WSO2 LLC. licenses this file to you under the Apache License,
// Version 2.0 (the "License"); you may not use this file except
// in compliance with the License.
// You may obtain a copy of the License at
//
// http://www.apache.org/licenses/LICENSE-2.0
//
// Unless required by applicable law or agreed to in writing,
// software distributed under the License is distributed on an
// "AS IS" BASIS, WITHOUT WARRANTIES OR CONDITIONS OF ANY
// KIND, either express or implied.  See the License for the
// specific language governing permissions and limitations
// under the License.

import ballerina/ai;
import ballerina/ai.observe;
import ballerina/http;
import ballerina/test;

type ChunkResult [ai:ChatMessageChunk[], ai:Error?];

type TextResult [string[], ai:Error?];

# Returns a user message.
#
# + content - The content
# + return - The message
function userMessage(string content) returns ai:ChatUserMessage => {role: ai:USER, content};

# Calls `chatAsStream`.
#
# + modelProvider - The provider
# + messages - The messages
# + tools - The tools
# + stop - The stop sequence
# + return - The stream, or an error
function startChatStream(ModelProvider modelProvider, ai:ChatMessage[]|ai:ChatUserMessage messages,
        ai:ChatCompletionFunctions[] tools = [], string? stop = ()) returns stream<ai:ChatMessageChunk, ai:Error?>|ai:Error {
    return modelProvider->chatAsStream(messages, tools, stop);
}

# Calls `generateAsStream`.
#
# + modelProvider - The provider
# + prompt - The prompt
# + return - The stream, or an error
function startGenerateStream(ModelProvider modelProvider, ai:Prompt prompt) returns stream<string, ai:Error?>|ai:Error {
    return modelProvider->generateAsStream(prompt);
}

# Creates a provider against a streaming scenario of the stream mock server.
#
# + scenario - The scenario
# + maxTokens - Maximum tokens
# + temperature - Temperature
# + compatibility - Compatibility settings
# + return - The provider
function streamProvider(string scenario, int? maxTokens = (), decimal? temperature = (),
        CompatibilityConfig compatibility = {}) returns ModelProvider|error =>
    new (STREAM_MOCK_BASE_URL + scenario, TEST_MODEL, TEST_API_KEY, maxTokens, temperature, compatibility);

# Reads a chunk stream to the end.
#
# + chunks - The stream
# + return - The chunks read, and the error the stream ended with, if any
function readChunks(stream<ai:ChatMessageChunk, ai:Error?> chunks) returns [ai:ChatMessageChunk[], ai:Error?] {
    ai:ChatMessageChunk[] received = [];
    while true {
        record {|ai:ChatMessageChunk value;|}|ai:Error? next = chunks.next();
        if next is record {|ai:ChatMessageChunk value;|} {
            received.push(next.value);
            continue;
        }
        return [received, next];
    }
}

# Reads a text stream to the end.
#
# + texts - The stream
# + return - The fragments read, and the error the stream ended with, if any
function readTexts(stream<string, ai:Error?> texts) returns [string[], ai:Error?] {
    string[] received = [];
    while true {
        record {|string value;|}|ai:Error? next = texts.next();
        if next is record {|string value;|} {
            received.push(next.value);
            continue;
        }
        return [received, next];
    }
}

# Streams a chat for a scenario and reads it to the end.
#
# + scenario - The scenario
# + return - The chunks and the final error, or an error if the stream could not be opened
function streamChat(string scenario) returns [ai:ChatMessageChunk[], ai:Error?]|error {
    ModelProvider streamingProvider = check streamProvider(scenario);
    return readChunks(check startChatStream(streamingProvider, userMessage("Hi")));
}

# Joins the `content` of chunks.
#
# + chunks - The chunks
# + return - The joined content
function joinContent(ai:ChatMessageChunk[] chunks) returns string =>
    string:'join("", ...from ai:ChatMessageChunk chunk in chunks
        let string? content = chunk?.content
        where content is string
        select content);

# Joins the `reasoning` of chunks.
#
# + chunks - The chunks
# + return - The joined reasoning
function joinReasoning(ai:ChatMessageChunk[] chunks) returns string =>
    string:'join("", ...from ai:ChatMessageChunk chunk in chunks
        let string? reasoning = chunk?.reasoning
        where reasoning is string
        select reasoning);

# Returns the tool call fragments of chunks, in order.
#
# + chunks - The chunks
# + return - The fragments
function toolCallFragments(ai:ChatMessageChunk[] chunks) returns ai:ToolCallChunk[] {
    ai:ToolCallChunk[] fragments = [];
    foreach ai:ChatMessageChunk chunk in chunks {
        foreach ai:ToolCallChunk fragment in chunk?.toolCalls ?: [] {
            fragments.push(fragment);
        }
    }
    return fragments;
}

# Assembles tool call fragments into `id|name|arguments` strings, ordered by index.
#
# + chunks - The chunks
# + return - The assembled calls
function assembleToolCalls(ai:ChatMessageChunk[] chunks) returns string[] {
    map<string[]> calls = {};
    foreach ai:ToolCallChunk fragment in toolCallFragments(chunks) {
        string key = fragment.index.toString();
        string[] call = calls[key] ?: ["", "", ""];
        call[0] += fragment?.id ?: "";
        call[1] += fragment?.name ?: "";
        call[2] += fragment?.arguments ?: "";
        calls[key] = call;
    }
    return from string key in calls.keys()
        order by key ascending
        let string[] call = calls.get(key)
        select string:'join("|", ...call);
}

# Returns the finish reasons of chunks.
#
# + chunks - The chunks
# + return - The finish reasons
function finishReasons(ai:ChatMessageChunk[] chunks) returns ai:FinishReason[] =>
    from ai:ChatMessageChunk chunk in chunks
    let ai:FinishReason? finishReason = chunk?.finishReason
    where finishReason is ai:FinishReason
    select finishReason;

// ---------------------------------------------------------------------------------------------------------------------
// chatAsStream: answer text
// ---------------------------------------------------------------------------------------------------------------------

@test:Config {groups: ["stream"]}
function testStreamText() returns error? {
    ChunkResult [chunks, err] = check streamChat("text");
    test:assertEquals(err, ());
    test:assertEquals(chunks, [
        {id: STREAM_RESPONSE_ID, role: ai:ASSISTANT, content: "Hello"},
        {id: STREAM_RESPONSE_ID, role: ai:ASSISTANT, content: ", world"},
        {id: STREAM_RESPONSE_ID, role: ai:ASSISTANT, finishReason: ai:STOP}
    ]);
}

@test:Config {groups: ["stream"]}
function testStreamSkipsKeepAliveComments() returns error? {
    ChunkResult [chunks, err] = check streamChat("keepalive");
    test:assertEquals(err, ());
    test:assertEquals(joinContent(chunks), "Hi");
    test:assertEquals(finishReasons(chunks), [ai:STOP]);
}

@test:Config {groups: ["stream"]}
function testStreamIdFromFirstChunkIsOnEveryChunk() returns error? {
    ChunkResult [chunks, err] = check streamChat("idonfirst");
    test:assertEquals(err, ());
    test:assertEquals(chunks.length(), 3);
    foreach ai:ChatMessageChunk chunk in chunks {
        test:assertEquals(chunk?.id, "first-only");
    }
}

@test:Config {groups: ["stream"]}
function testStreamUsesChoiceZero() returns error? {
    ChunkResult [chunks, err] = check streamChat("multichoice");
    test:assertEquals(err, ());
    test:assertEquals(joinContent(chunks), "first");
}

@test:Config {groups: ["stream"]}
function testStreamEmitsNoEmptyChunks() returns error? {
    ChunkResult [chunks, err] = check streamChat("emptyfragments");
    test:assertEquals(err, ());
    test:assertEquals(chunks, [
        {id: STREAM_RESPONSE_ID, role: ai:ASSISTANT, content: "X"},
        {id: STREAM_RESPONSE_ID, role: ai:ASSISTANT, finishReason: ai:STOP}
    ]);
}

@test:Config {groups: ["stream"]}
function testStreamTextMatchesChat() returns error? {
    // The standard mock server echoes the user message; its streaming counterpart is the "text" scenario, so this
    // checks that the joined chunks of a whole-JSON answer (see the JSON fallback) match `chat`.
    ModelProvider streamingProvider = check new (mockUrl(STANDARD), TEST_MODEL, TEST_API_KEY,
        compatibility = {dropParams: ["stream", "stream_options"]});
    ai:ChatAssistantMessage message = check streamingProvider->chat(userMessage("Hello there"));
    ChunkResult [chunks, err] = readChunks(check startChatStream(streamingProvider, userMessage("Hello there")));
    test:assertEquals(err, ());
    test:assertEquals(joinContent(chunks), message.content);
}

// ---------------------------------------------------------------------------------------------------------------------
// chatAsStream: reasoning
// ---------------------------------------------------------------------------------------------------------------------

@test:Config {groups: ["stream"]}
function testStreamReasoningContent() returns error? {
    ChunkResult [chunks, err] = check streamChat("reasoning");
    test:assertEquals(err, ());
    test:assertEquals(chunks, [
        {id: STREAM_RESPONSE_ID, role: ai:ASSISTANT, reasoning: "Let me "},
        {id: STREAM_RESPONSE_ID, role: ai:ASSISTANT, reasoning: "think."},
        {id: STREAM_RESPONSE_ID, role: ai:ASSISTANT, content: "Answer"},
        {id: STREAM_RESPONSE_ID, role: ai:ASSISTANT, finishReason: ai:STOP}
    ]);
}

@test:Config {groups: ["stream"]}
function testStreamReasoningField() returns error? {
    ChunkResult [chunks, err] = check streamChat("reasoningfield");
    test:assertEquals(err, ());
    test:assertEquals(joinReasoning(chunks), "Thinking");
    test:assertEquals(joinContent(chunks), "Done");
}

@test:Config {groups: ["stream"]}
function testStreamThinkTagsSplitAcrossChunks() returns error? {
    ChunkResult [chunks, err] = check streamChat("think");
    test:assertEquals(err, ());
    test:assertEquals(joinReasoning(chunks), "Plan the answer");
    // A `<` that is not the start of a tag is passed on once the next fragment shows it.
    test:assertEquals(joinContent(chunks), "The answer <3");
    foreach ai:ChatMessageChunk chunk in chunks {
        test:assertFalse((chunk?.content ?: "").includes("think>"), "A think tag leaked into the content");
    }
}

@test:Config {groups: ["stream"]}
function testStreamStrayClosingThinkTagIsDropped() returns error? {
    ChunkResult [chunks, err] = check streamChat("straythink");
    test:assertEquals(err, ());
    // The text before the closing tag cannot be recognized as reasoning in time, so it stays in the content.
    test:assertEquals(joinContent(chunks), "ReasoningAnswer");
}

@test:Config {groups: ["stream"]}
function testThinkTagSplitter() {
    ThinkTagSplitter splitter = new;
    TextSegment[] segments = [];
    foreach string fragment in ["<", "think", ">a<", "/think", ">", " b", "<th"] {
        segments.push(...splitter.push(fragment));
    }
    segments.push(...splitter.drain());
    test:assertEquals(segments, [
        {reasoning: true, text: "a"},
        {reasoning: false, text: "b"},
        {reasoning: false, text: "<th"}
    ]);
}

@test:Config {groups: ["stream"]}
function testThinkTagSplitterHoldsBlocksLaterInTheAnswer() {
    // A closed block later in the answer is reasoning, as in `chat`; it is held back until it is closed.
    ThinkTagSplitter splitter = new;
    TextSegment[] segments = [];
    foreach string fragment in ["Intro <", "think", ">a<", "/think", ">", " b"] {
        segments.push(...splitter.push(fragment));
    }
    segments.push(...splitter.drain());
    test:assertEquals(segments, [
        {reasoning: false, text: "Intro "},
        {reasoning: true, text: "a"},
        {reasoning: false, text: " b"}
    ]);

    // An unclosed block later in the answer is answer text, tag included, as in `chat`.
    ThinkTagSplitter unclosedSplitter = new;
    TextSegment[] unclosedSegments = [];
    foreach string fragment in ["Use the <think>", " tag", " here.<"] {
        unclosedSegments.push(...unclosedSplitter.push(fragment));
    }
    unclosedSegments.push(...unclosedSplitter.drain());
    test:assertEquals(unclosedSegments, [
        {reasoning: false, text: "Use the "},
        {reasoning: false, text: "<think> tag here.<"}
    ]);

    // Whitespace before a block does not start the answer, so the block is still streamed as reasoning.
    ThinkTagSplitter leadingSplitter = new;
    TextSegment[] leadingSegments = leadingSplitter.push("\n<think>a");
    test:assertEquals(leadingSegments, [{reasoning: false, text: "\n"}, {reasoning: true, text: "a"}]);
}

@test:Config {groups: ["stream"]}
function testStreamUnclosedThinkLaterInTheAnswerIsContent() returns error? {
    string expected = "Use the <think> tag to mark reasoning.";
    test:assertEquals(stripThinkBlocks(expected), expected, "chat keeps an unclosed tag");
    ChunkResult [chunks, err] = check streamChat("quotedthink");
    test:assertEquals(err, ());
    test:assertEquals(joinContent(chunks), expected);
    test:assertEquals(joinReasoning(chunks), "");

    ModelProvider streamingProvider = check streamProvider("quotedthink");
    TextResult [texts, textErr] = readTexts(check startGenerateStream(streamingProvider, `Hi`));
    test:assertEquals(textErr, ());
    test:assertEquals(string:'join("", ...texts), expected);
}

@test:Config {groups: ["stream"]}
function testStreamClosedThinkLaterInTheAnswerIsReasoning() returns error? {
    ChunkResult [chunks, err] = check streamChat("midthink");
    test:assertEquals(err, ());
    test:assertEquals(joinContent(chunks), stripThinkBlocks("Before <think>note</think> after"));
    test:assertEquals(joinReasoning(chunks), "note");
}

// ---------------------------------------------------------------------------------------------------------------------
// chatAsStream: tool calls
// ---------------------------------------------------------------------------------------------------------------------

@test:Config {groups: ["stream"]}
function testStreamSingleToolCall() returns error? {
    ModelProvider streamingProvider = check streamProvider("tool");
    ChunkResult [chunks, err] =
        readChunks(check startChatStream(streamingProvider, userMessage("Weather?"), weatherTools));
    test:assertEquals(err, ());
    test:assertEquals(toolCallFragments(chunks), [
        {index: 0, id: "call_1", name: "getWeather"},
        {index: 0, arguments: "{\"city\":"},
        {index: 0, arguments: "\"Colombo\"}"}
    ]);
    test:assertEquals(finishReasons(chunks), [ai:TOOL_CALLS]);
    test:assertEquals(joinContent(chunks), "");
}

@test:Config {groups: ["stream"]}
function testStreamParallelToolCalls() returns error? {
    ChunkResult [chunks, err] = check streamChat("paralleltools");
    test:assertEquals(err, ());
    test:assertEquals(assembleToolCalls(chunks), [
        "call_a|getWeather|{\"city\":\"Colombo\"}",
        "call_b|getTime|{\"zone\":\"IST\"}"
    ]);
}

@test:Config {groups: ["stream"]}
function testStreamToolCallsWithoutIndex() returns error? {
    ChunkResult [chunks, err] = check streamChat("noindextools");
    test:assertEquals(err, ());
    test:assertEquals(assembleToolCalls(chunks), [
        "call_x|getWeather|{\"city\":\"A\"}",
        "call_y|getTime|{\"zone\":\"B\"}"
    ]);
    // `stop` on an answer that called tools is reported as `tool_calls`.
    test:assertEquals(finishReasons(chunks), [ai:TOOL_CALLS]);
}

@test:Config {groups: ["stream"]}
function testStreamToolCallsSharingAnIndex() returns error? {
    ChunkResult [chunks, err] = check streamChat("sameindextools");
    test:assertEquals(err, ());
    test:assertEquals(assembleToolCalls(chunks), [
        "call_1|getWeather|{\"city\":\"A\"}",
        "call_2|getWeather|{\"city\":\"B\"}"
    ]);
}

@test:Config {groups: ["stream"]}
function testStreamToolCallContinuedByIdOnly() returns error? {
    ChunkResult [chunks, err] = check streamChat("idonlycontinuation");
    test:assertEquals(err, ());
    test:assertEquals(assembleToolCalls(chunks), ["call_1|getWeather|{\"city\":\"A\"}"]);
}

@test:Config {groups: ["stream"]}
function testStreamToolCallContinuedByIndexOnly() returns error? {
    ChunkResult [chunks, err] = check streamChat("indexonlycontinuation");
    test:assertEquals(err, ());
    test:assertEquals(assembleToolCalls(chunks), ["call_1|getWeather|{\"city\":\"A\"}"]);
}

@test:Config {groups: ["stream"]}
function testStreamToolCallObjectArguments() returns error? {
    ChunkResult [chunks, err] = check streamChat("objectargs");
    test:assertEquals(err, ());
    test:assertEquals(assembleToolCalls(chunks), ["call_o|getWeather|{\"city\":\"C\"}"]);
}

@test:Config {groups: ["stream"]}
function testStreamDeprecatedFunctionCall() returns error? {
    ChunkResult [chunks, err] = check streamChat("functioncall");
    test:assertEquals(err, ());
    test:assertEquals(assembleToolCalls(chunks), ["|getWeather|{\"city\":\"D\"}"]);
    test:assertEquals(finishReasons(chunks), [ai:TOOL_CALLS]);
}

// ---------------------------------------------------------------------------------------------------------------------
// chatAsStream: finish reasons and completion
// ---------------------------------------------------------------------------------------------------------------------

@test:Config {groups: ["stream"], dataProvider: finishReasonScenarios}
function testStreamFinishReasons(string scenario, ai:FinishReason expected) returns error? {
    ChunkResult [chunks, err] = check streamChat(scenario);
    test:assertEquals(err, ());
    test:assertEquals(finishReasons(chunks), [expected]);
    test:assertEquals(chunks[chunks.length() - 1]?.finishReason, expected, "The finish reason must be on the last chunk");
}

function finishReasonScenarios() returns [string, ai:FinishReason][] => [
    ["text", ai:STOP],
    ["length", ai:LENGTH],
    ["contentfilter", ai:CONTENT_FILTER],
    ["unknownreason", ai:OTHER],
    // `[DONE]` without a finish reason
    ["noreason", ai:OTHER],
    // A finish reason without `[DONE]`
    ["finishnodone", ai:STOP]
];

@test:Config {groups: ["stream"]}
function testMapFinishReason() {
    test:assertEquals(mapFinishReason("stop", false), ai:STOP);
    test:assertEquals(mapFinishReason("stop", true), ai:TOOL_CALLS);
    test:assertEquals(mapFinishReason("length", true), ai:LENGTH);
    test:assertEquals(mapFinishReason("max_tokens", false), ai:LENGTH);
    test:assertEquals(mapFinishReason("eos", false), ai:STOP);
    test:assertEquals(mapFinishReason("function_call", false), ai:TOOL_CALLS);
    test:assertEquals(mapFinishReason("error", false), ai:OTHER);
}

@test:Config {groups: ["stream"], dataProvider: cutOffScenarios}
function testStreamCutOffEndsWithConnectionError(string scenario) returns error? {
    ChunkResult [chunks, err] = check streamChat(scenario);
    test:assertTrue(err is ai:LlmConnectionError, string `Expected an LlmConnectionError, found: ${describeError(err)}`);
    test:assertEquals((<error>err).message(), STREAM_CUT_OFF_ERROR);
    test:assertEquals(finishReasons(chunks), []);
}

function cutOffScenarios() returns string[][] => [["cutoff"], ["cutofftool"]];

// ---------------------------------------------------------------------------------------------------------------------
// chatAsStream: errors
// ---------------------------------------------------------------------------------------------------------------------

@test:Config {groups: ["stream"]}
function testStreamErrorEventEndsWithModelMessage() returns error? {
    ChunkResult [chunks, err] = check streamChat("errorevent");
    test:assertEquals(joinContent(chunks), "Partial");
    test:assertTrue(err is ai:LlmInvalidResponseError);
    test:assertEquals((<error>err).message(), "Rate limit exceeded");
}

@test:Config {groups: ["stream"], dataProvider: errorAfterCompleteAnswerScenarios}
function testStreamErrorAfterCompleteAnswerIsIgnored(string scenario, ai:FinishReason expected) returns error? {
    ChunkResult [chunks, err] = check streamChat(scenario);
    test:assertEquals(err, (), string `Expected no error: ${describeError(err)}`);
    test:assertEquals(finishReasons(chunks), [expected]);
}

function errorAfterCompleteAnswerScenarios() returns [string, ai:FinishReason][] =>
    [["errorafterstop", ai:STOP], ["erroraftertoolcalls", ai:TOOL_CALLS]];

@test:Config {groups: ["stream"]}
function testStreamErrorAfterLengthIsReported() returns error? {
    // After an incomplete answer, the error is reported: it may explain why the answer is incomplete.
    ChunkResult [chunks, err] = check streamChat("lengtherror");
    test:assertEquals(finishReasons(chunks), [ai:LENGTH]);
    test:assertTrue(err is ai:LlmInvalidResponseError);
    test:assertEquals((<error>err).message(), "Upstream provider failed");
}

@test:Config {groups: ["stream"]}
function testStreamNamedErrorEvent() returns error? {
    ChunkResult [_, err] = check streamChat("namederrorevent");
    test:assertTrue(err is ai:LlmInvalidResponseError);
    test:assertEquals((<error>err).message(), "Model overloaded");
}

@test:Config {groups: ["stream"]}
function testStreamMalformedChunk() returns error? {
    ChunkResult [chunks, err] = check streamChat("malformed");
    test:assertEquals(joinContent(chunks), "Partial");
    test:assertTrue(err is ai:LlmInvalidResponseError);
    test:assertEquals((<error>err).message(), "Invalid or malformed chunk received from the model");
}

@test:Config {groups: ["stream"]}
function testStreamHttpErrorBeforeStreamOpens() returns error? {
    ModelProvider streamingProvider = check streamProvider("httperror");
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error result = streamingProvider->chatAsStream(userMessage("Hi"));
    test:assertTrue(result is ai:LlmConnectionError);
    string message = (<error>result).message();
    test:assertEquals(message, "Error while connecting to the model: HTTP 401: Invalid API key: ***");
    test:assertFalse(message.includes(TEST_API_KEY), "The API key leaked into the error");
}

@test:Config {groups: ["stream"]}
function testStreamConnectionRefused() returns error? {
    ModelProvider unreachable = check new ("http://localhost:1", TEST_MODEL, TEST_API_KEY);
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error chatResult = unreachable->chatAsStream(userMessage("Hi"));
    test:assertTrue(chatResult is ai:LlmConnectionError);
    stream<string, ai:Error?>|ai:Error generateResult = unreachable->generateAsStream(`Hi`);
    test:assertTrue(generateResult is ai:LlmConnectionError);
}

@test:Config {groups: ["stream"]}
function testStreamEarlyClose() returns error? {
    ModelProvider streamingProvider = check streamProvider("text");
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check streamingProvider->chatAsStream(userMessage("Hi"));
    record {|ai:ChatMessageChunk value;|}|ai:Error? first = chunks.next();
    test:assertTrue(first is record {|ai:ChatMessageChunk value;|});
    test:assertEquals(chunks.close(), ());
    test:assertEquals(chunks.close(), (), "Closing a closed stream must be a no-op");
    test:assertEquals(chunks.next(), (), "A closed stream must yield nothing more");
}

@test:Config {groups: ["stream"]}
function testStreamCloseAfterEnd() returns error? {
    ModelProvider streamingProvider = check streamProvider("text");
    stream<ai:ChatMessageChunk, ai:Error?> chunks = check streamingProvider->chatAsStream(userMessage("Hi"));
    ChunkResult [_, err] = readChunks(chunks);
    test:assertEquals(err, ());
    test:assertEquals(chunks.close(), ());
}

// ---------------------------------------------------------------------------------------------------------------------
// chatAsStream: request
// ---------------------------------------------------------------------------------------------------------------------

@test:Config {groups: ["stream"]}
function testStreamRequestBody() returns error? {
    ModelProvider streamingProvider = check streamProvider("text", maxTokens = 100, temperature = 0.2,
        compatibility = {extraBody: {top_k: 5}, dropParams: ["temperature"]});
    ChunkResult [_, err] =
        readChunks(check startChatStream(streamingProvider, userMessage("Weather?"), weatherTools, stop = "END"));
    test:assertEquals(err, ());
    test:assertEquals(getLastRequestBody(streamKey("text")), {
        "model": TEST_MODEL,
        "messages": [{"role": "user", "content": "Weather?"}],
        "stop": "END",
        "tools": expectedWeatherToolsJson,
        "stream": true,
        "stream_options": {"include_usage": true},
        "max_tokens": 100,
        "top_k": 5
    });
    test:assertEquals(getLastRequestHeaders(streamKey("text"))["authorization"], "Bearer " + TEST_API_KEY);
}

@test:Config {groups: ["stream"]}
function testStreamOptionsRejectedIsRetriedWithout() returns error? {
    ModelProvider streamingProvider = check streamProvider("rejectstreamoptions");
    int before = getRequestCount(streamKey("rejectstreamoptions"));
    ChunkResult [chunks, err] = readChunks(check startChatStream(streamingProvider, userMessage("Hi")));
    test:assertEquals(err, ());
    test:assertEquals(joinContent(chunks), "OK");
    map<json>[] bodies = getRequestBodiesSince(streamKey("rejectstreamoptions"), before);
    test:assertEquals(bodies.length(), 2);
    test:assertTrue(bodies[0].hasKey("stream_options"));
    test:assertFalse(bodies[1].hasKey("stream_options"));

    // The rejection is remembered.
    ChunkResult [_, secondErr] = readChunks(check startChatStream(streamingProvider, userMessage("Hi")));
    test:assertEquals(secondErr, ());
    test:assertEquals(getRequestBodiesSince(streamKey("rejectstreamoptions"), before).length(), 3);
}

@test:Config {groups: ["stream"]}
function testStreamOptionsFromExtraBodyIsRetriedOnlyOnce() returns error? {
    // `extraBody` adds `stream_options` back on the retry, so the retry fails too; it must not be retried again.
    ModelProvider streamingProvider = check streamProvider("rejectstreamoptions",
        compatibility = {extraBody: {stream_options: {include_usage: true}}});
    int before = getRequestCount(streamKey("rejectstreamoptions"));
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error result = streamingProvider->chatAsStream(userMessage("Hi"));
    test:assertTrue(result is ai:LlmConnectionError);
    test:assertEquals(getRequestBodiesSince(streamKey("rejectstreamoptions"), before).length(), 2);
}

@test:Config {groups: ["stream"]}
function testStreamMaxTokensFallbackIsNotRememberedForErrorBody() returns error? {
    // The retry is answered with HTTP 200 and an error body, so the fallback is not remembered.
    ModelProvider streamingProvider = check streamProvider("rejectmaxtokensthenjsonerror", maxTokens = 50);
    string key = streamKey("rejectmaxtokensthenjsonerror");
    int before = getRequestCount(key);
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error result = streamingProvider->chatAsStream(userMessage("Hi"));
    test:assertTrue(result is ai:LlmInvalidResponseError);
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error second = streamingProvider->chatAsStream(userMessage("Hi"));
    test:assertTrue(second is ai:LlmInvalidResponseError);
    map<json>[] bodies = getRequestBodiesSince(key, before);
    test:assertEquals(bodies.length(), 4);
    test:assertTrue(bodies[2].hasKey("max_tokens"), "The next request starts with the configured field again");
}

@test:Config {groups: ["stream"]}
function testStreamOptionsFallbackIsNotRememberedForErrorStream() returns error? {
    // The retry is answered with HTTP 200 and a stream that only carries an error, so the fallback is not remembered.
    ModelProvider streamingProvider = check streamProvider("rejectstreamoptionsthenerrorevent");
    string key = streamKey("rejectstreamoptionsthenerrorevent");
    int before = getRequestCount(key);
    ChunkResult [_, err] = readChunks(check startChatStream(streamingProvider, userMessage("Hi")));
    test:assertTrue(err is ai:LlmInvalidResponseError, string `Expected an error: ${describeError(err)}`);
    ChunkResult [_, secondErr] = readChunks(check startChatStream(streamingProvider, userMessage("Hi")));
    test:assertTrue(secondErr is ai:LlmInvalidResponseError);
    map<json>[] bodies = getRequestBodiesSince(key, before);
    test:assertEquals(bodies.length(), 4);
    test:assertTrue(bodies[2].hasKey("stream_options"), "The next request asks for usage again");
}

@test:Config {groups: ["stream"]}
function testStreamMaxTokensFieldFallback() returns error? {
    ModelProvider streamingProvider = check streamProvider("rejectmaxtokens", maxTokens = 50);
    int before = getRequestCount(streamKey("rejectmaxtokens"));
    ChunkResult [chunks, err] = readChunks(check startChatStream(streamingProvider, userMessage("Hi")));
    test:assertEquals(err, ());
    test:assertEquals(joinContent(chunks), "OK");
    map<json>[] bodies = getRequestBodiesSince(streamKey("rejectmaxtokens"), before);
    test:assertEquals(bodies.length(), 2);
    test:assertEquals(bodies[1]["max_completion_tokens"], 50);

    // The learned field is used straight away by later requests, `chat` included.
    _ = check streamingProvider->chatAsStream(userMessage("Hi"));
    test:assertEquals(getRequestBodiesSince(streamKey("rejectmaxtokens"), before).length(), 3);
}

// ---------------------------------------------------------------------------------------------------------------------
// chatAsStream: servers that do not stream
// ---------------------------------------------------------------------------------------------------------------------

@test:Config {groups: ["stream"]}
function testStreamJsonResponseFallback() returns error? {
    ChunkResult [chunks, err] = check streamChat("json");
    test:assertEquals(err, ());
    test:assertEquals(chunks, [
        {id: "chatcmpl-json", role: ai:ASSISTANT, reasoning: "Reasoning"},
        {id: "chatcmpl-json", role: ai:ASSISTANT, content: "Answer"},
        {
            id: "chatcmpl-json",
            role: ai:ASSISTANT,
            toolCalls: [{index: 0, id: "call_j", name: "getWeather", arguments: "{\"city\":\"J\"}"}]
        },
        {id: "chatcmpl-json", role: ai:ASSISTANT, finishReason: ai:TOOL_CALLS}
    ]);
}

@test:Config {groups: ["stream"]}
function testStreamJsonErrorResponse() returns error? {
    ModelProvider streamingProvider = check streamProvider("jsonerror");
    stream<ai:ChatMessageChunk, ai:Error?>|ai:Error result = streamingProvider->chatAsStream(userMessage("Hi"));
    test:assertTrue(result is ai:LlmInvalidResponseError);
    test:assertEquals((<error>result).message(), "Model not loaded");
}

// ---------------------------------------------------------------------------------------------------------------------
// chatAsStream: reasoning preservation and span output
// ---------------------------------------------------------------------------------------------------------------------

@test:Config {groups: ["stream"]}
function testStreamPreservesReasoningForLaterTurns() returns error? {
    ModelProvider streamingProvider = check new (STREAM_MOCK_BASE_URL + "reasoningtool", TEST_MODEL, TEST_API_KEY,
        compatibility = {preserveReasoningContent: true});
    ChunkResult [chunks, err] =
        readChunks(check startChatStream(streamingProvider, userMessage("Weather in Kandy?"), weatherTools));
    test:assertEquals(err, ());
    test:assertEquals(assembleToolCalls(chunks), ["call_r|getWeather|{\"city\":\"Kandy\"}"]);

    ai:ChatMessage[] messages = [
        <ai:ChatUserMessage>{role: ai:USER, content: "Weather in Kandy?"},
        <ai:ChatAssistantMessage>{
            role: ai:ASSISTANT,
            toolCalls: [{id: "call_r", name: "getWeather", arguments: {"city": "Kandy"}}]
        },
        <ai:ChatFunctionMessage>{role: "function", name: "getWeather", id: "call_r", content: "25C"}
    ];
    _ = check streamingProvider->chatAsStream(messages, weatherTools);
    json[] requestMessages = getMessages(getLastRequestBody(streamKey("reasoningtool")));
    test:assertEquals((<map<json>>requestMessages[1])["reasoning_content"], "Need the weather.");
}

@test:Config {groups: ["stream"]}
function testStreamOutputMessage() returns error? {
    http:SseEvent[] events = [
        {data: delta({content: "Checking. "}).toJsonString()},
        {data: delta({tool_calls: [toolCallFragment(0, "call_1", "getWeather", "{\"city\":")]}).toJsonString()},
        {data: delta({tool_calls: [toolCallFragment(0, (), (), "\"Galle\"}")]}).toJsonString()},
        {data: finish("tool_calls").toJsonString()},
        {data: "[DONE]"}
    ];
    ChatCompletionStreamIterator iterator = new (events.toStream(), observe:createChatSpan(TEST_MODEL), {}, (), true);
    stream<ai:ChatMessageChunk, ai:Error?> chunks = new (iterator);
    ChunkResult [_, err] = readChunks(chunks);
    test:assertEquals(err, ());
    test:assertEquals(iterator.outputMessage(), {
        role: ai:ASSISTANT,
        content: "Checking. ",
        toolCalls: [{id: "call_1", name: "getWeather", arguments: {"city": "Galle"}}]
    });
}

@test:Config {groups: ["stream"]}
function testStreamUsageFromGroqField() returns error? {
    ChunkResult [chunks, err] = check streamChat("groqusage");
    test:assertEquals(err, ());
    test:assertEquals(joinContent(chunks), "Hi");
}

// ---------------------------------------------------------------------------------------------------------------------
// generateAsStream
// ---------------------------------------------------------------------------------------------------------------------

@test:Config {groups: ["stream"]}
function testGenerateAsStreamText() returns error? {
    ModelProvider streamingProvider = check streamProvider("text");
    TextResult [texts, err] = readTexts(check startGenerateStream(streamingProvider, `Say hello`));
    test:assertEquals(err, ());
    test:assertEquals(texts, ["Hello", ", world"]);
    map<json> body = getLastRequestBody(streamKey("text"));
    test:assertEquals(body["messages"], [{"role": "user", "content": "Say hello"}]);
    test:assertEquals(body["stream"], true);
    test:assertFalse(body.hasKey("tools"), "generateAsStream must not send tools");
}

@test:Config {groups: ["stream"]}
function testGenerateAsStreamSkipsReasoningAndToolCalls() returns error? {
    ModelProvider reasoningProvider = check streamProvider("think");
    TextResult [texts, err] = readTexts(check startGenerateStream(reasoningProvider, `Hi`));
    test:assertEquals(err, ());
    test:assertEquals(string:'join("", ...texts), "The answer <3");

    ModelProvider toolProvider = check streamProvider("tool");
    TextResult [toolTexts, toolErr] = readTexts(check startGenerateStream(toolProvider, `Hi`));
    test:assertEquals(toolErr, ());
    test:assertEquals(toolTexts, []);
}

@test:Config {groups: ["stream"], dataProvider: incompleteAnswerScenarios}
function testGenerateAsStreamIncompleteAnswer(string scenario) returns error? {
    ModelProvider streamingProvider = check streamProvider(scenario);
    TextResult [texts, err] = readTexts(check startGenerateStream(streamingProvider, `Hi`));
    test:assertEquals(texts, ["Partial"]);
    test:assertTrue(err is ai:LlmInvalidGenerationError, string `Expected LlmInvalidGenerationError: ${describeError(err)}`);
}

function incompleteAnswerScenarios() returns string[][] => [["length"], ["contentfilter"]];

@test:Config {groups: ["stream"]}
function testGenerateAsStreamProviderErrorAfterLength() returns error? {
    ModelProvider streamingProvider = check streamProvider("lengtherror");
    TextResult [texts, err] = readTexts(check startGenerateStream(streamingProvider, `Hi`));
    test:assertEquals(texts, ["Partial"]);
    test:assertTrue(err is ai:LlmInvalidGenerationError);
    test:assertTrue((<error>err).message().includes("Upstream provider failed"),
        string `The model's message is missing: ${(<error>err).message()}`);
    test:assertTrue((<error>err).cause() is ai:LlmInvalidResponseError);
}

@test:Config {groups: ["stream"]}
function testGenerateAsStreamCutOff() returns error? {
    ModelProvider streamingProvider = check streamProvider("cutoff");
    TextResult [texts, err] = readTexts(check startGenerateStream(streamingProvider, `Hi`));
    test:assertEquals(texts, ["Partial"]);
    test:assertTrue(err is ai:LlmConnectionError);
}

@test:Config {groups: ["stream"]}
function testGenerateAsStreamSendsImages() returns error? {
    ModelProvider streamingProvider = check streamProvider("text");
    ai:ImageDocument image = {content: "https://example.com/cat.png"};
    TextResult [_, err] = readTexts(check startGenerateStream(streamingProvider, `Describe ${image} briefly`));
    test:assertEquals(err, ());
    test:assertEquals(getLastRequestBody(streamKey("text"))["messages"], [
        {
            "role": "user",
            "content": [
                {"type": "text", "text": "Describe "},
                {"type": "image_url", "image_url": {"url": "https://example.com/cat.png"}},
                {"type": "text", "text": " briefly"}
            ]
        }
    ]);
}

@test:Config {groups: ["stream"]}
function testGenerateAsStreamInvalidDocument() returns error? {
    ModelProvider streamingProvider = check streamProvider("text");
    ai:ImageDocument image = {content: [1, 2, 3]};
    stream<string, ai:Error?>|ai:Error result = streamingProvider->generateAsStream(`Describe ${image}`);
    test:assertTrue(result is ai:Error);
}

# Describes an optional error for assertion messages.
#
# + err - The error
# + return - The description
function describeError(ai:Error? err) returns string => err is ai:Error ? err.message() : "no error";
