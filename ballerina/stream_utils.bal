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
import ballerina/log;
import ballerina/observe as tracing;

const STREAM_DONE_SENTINEL = "[DONE]";
const STREAM_OPTIONS_FIELD = "stream_options";
const SSE_ERROR_EVENT = "error";
const STREAM_CUT_OFF_ERROR = "Streaming response from the model ended before it completed";

# The span of a streamed response: the methods of `observe:ChatSpan` and `observe:GenerateContentSpan` that the
# stream iterator uses. Both span classes belong to this type structurally.
type StreamSpan isolated object {
    public isolated function addResponseId(string|int id);
    public isolated function addInputTokenCount(int count);
    public isolated function addOutputTokenCount(int count);
    public isolated function addFinishReason(string|string[] reason);
    public isolated function addOutputType(observe:OutputType outputType);
    public isolated function addOutputMessages(json messages);
    public isolated function close(error? err = ());
};

# Named alias for the SSE event stream, since `stream<http:SseEvent, error?>` is ambiguous for the parser in some
# expression positions.
type SseEventStream stream<http:SseEvent, error?>;

# Request-shape fallbacks that a streaming request needed, to be remembered once the response proves valid.
type PendingFallbacks record {|
    # The learned state of the provider
    AdaptiveState adaptiveState;
    # The max tokens field the server accepted, if the other one was rejected
    MaxTokensField? maxTokensField;
    # Whether the server rejected `stream_options`
    boolean streamOptionsRejected;
|};

# An opened streaming response.
type OpenedStream record {|
    # The events of the response
    SseEventStream events;
    # The fallbacks to remember once the first valid event arrives, if any were needed
    PendingFallbacks? fallbacks;
|};

# Sends a streaming chat completion request and returns its events. Applies the same request shaping as
# `sendChatCompletion` (the max tokens field, `extraBody` and `dropParams`), and adds `stream: true` and
# `stream_options: {include_usage: true}`. If the server rejects `stream_options` or the max tokens field, the request
# is retried once without it (or with the other max tokens field). The choice is remembered by the stream's iterator
# once the first valid event of the response arrives, so that an HTTP 2xx response carrying an error does not make
# a wrong choice stick.
# A server that ignores `stream: true` and answers with a whole JSON completion is supported too: the completion is
# returned as a single event, followed by the `[DONE]` sentinel.
#
# + llmClient - The HTTP client
# + headers - Request headers
# + body - Request body without the max tokens and streaming fields
# + maxTokens - Maximum tokens to generate. The field is omitted when `()`
# + compatibility - Compatibility settings
# + adaptiveState - Learned fallbacks for this provider instance
# + return - The events of the response and the fallbacks to remember, or an error if the stream could not be opened
isolated function openChatCompletionStream(http:Client llmClient, map<string> & readonly headers, map<json> body,
        int? maxTokens, readonly & CompatibilityConfig compatibility, AdaptiveState adaptiveState)
        returns OpenedStream|ai:Error {
    MaxTokensField maxTokensField = adaptiveState.getMaxTokensField(compatibility);
    boolean maxTokensFieldRetried = false;
    boolean includeStreamOptions = !adaptiveState.isStreamOptionsRejected();
    boolean streamOptionsRetried = false;
    while true {
        map<json> requestBody = buildStreamBody(body, maxTokens, maxTokensField, includeStreamOptions,
                compatibility);
        http:Response|ai:LlmConnectionError response = postStream(llmClient, headers, requestBody);
        if response is http:Response {
            SseEventStream events = check toEventStream(response, headers);
            PendingFallbacks? fallbacks = ();
            if maxTokensFieldRetried || streamOptionsRetried {
                fallbacks = {
                    adaptiveState,
                    maxTokensField: maxTokensFieldRetried ? maxTokensField : (),
                    streamOptionsRejected: streamOptionsRetried
                };
            }
            return {events, fallbacks};
        }
        if !streamOptionsRetried && requestBody.hasKey(STREAM_OPTIONS_FIELD) && isStreamOptionsRejected(response) {
            // Usage reporting is optional; without it, token counts are only recorded if the server sends them anyway.
            log:printWarn(string `The server rejected '${STREAM_OPTIONS_FIELD}'; retrying without it. Token usage ` +
                    string `of streamed responses is recorded only if the server reports it without being asked`);
            includeStreamOptions = false;
            streamOptionsRetried = true;
            continue;
        }
        if !maxTokensFieldRetried && maxTokens is int && compatibility.maxTokensField is ()
                && isUnsupportedFieldError(response, maxTokensField) {
            MaxTokensField alternative = maxTokensField == MAX_TOKENS ? MAX_COMPLETION_TOKENS : MAX_TOKENS;
            log:printWarn(string `The server rejected '${maxTokensField}'; retrying with '${alternative}'. Set ` +
                    string `'compatibility.maxTokensField' to skip this retry`);
            maxTokensField = alternative;
            maxTokensFieldRetried = true;
            continue;
        }
        return response;
    }
}

# Builds the final body of a streaming chat completion request.
#
# + body - The request body without the max tokens and streaming fields
# + maxTokens - Maximum tokens to generate. The field is omitted when `()`
# + maxTokensField - The field used to send the maximum tokens
# + includeStreamOptions - Whether to ask the server to report token usage
# + compatibility - Compatibility settings
# + return - The final request body
isolated function buildStreamBody(map<json> body, int? maxTokens, MaxTokensField maxTokensField,
        boolean includeStreamOptions, readonly & CompatibilityConfig compatibility) returns map<json> {
    map<json> requestBody = {...body};
    requestBody["stream"] = true;
    if includeStreamOptions {
        // The OpenAI streaming API leaves usage out of a streamed response unless it is asked for.
        requestBody[STREAM_OPTIONS_FIELD] = {"include_usage": true};
    }
    return buildChatBody(requestBody, maxTokens, maxTokensField, compatibility);
}

# Checks whether an error is a request rejection of `stream_options` (or its `include_usage` field).
#
# + err - The error
# + return - `true` if the server rejected `stream_options`
isolated function isStreamOptionsRejected(error err) returns boolean =>
    isUnsupportedFieldError(err, STREAM_OPTIONS_FIELD) || isUnsupportedFieldError(err, "include_usage");

# Sends a streaming request. HTTP error responses and transport failures are mapped to `ai:LlmConnectionError`, as in
# `postJson`.
#
# + llmClient - The HTTP client
# + headers - Request headers
# + body - Request body
# + return - The successful HTTP response, whose body has not been read yet, or an error
isolated function postStream(http:Client llmClient, map<string> & readonly headers, map<json> body)
        returns http:Response|ai:LlmConnectionError {
    http:Response|http:ClientError response = llmClient->post(CHAT_COMPLETIONS_PATH, body, headers);
    if response is http:ClientError {
        return error ai:LlmConnectionError(string `Error while connecting to the model: ${response.message()}`,
                response);
    }
    if response.statusCode >= 300 {
        return toErrorResponseError(response, headers);
    }
    return response;
}

# Returns the events of a successful streaming response. A JSON response (from a server that does not stream) is
# returned as a single event holding the whole completion, followed by the `[DONE]` sentinel.
#
# + response - The successful HTTP response
# + headers - The request headers, whose credentials are redacted from error messages
# + return - The events, or an error
isolated function toEventStream(http:Response response, map<string> & readonly headers)
        returns SseEventStream|ai:Error {
    string contentType = response.getContentType().toLowerAscii();
    if contentType.includes("json") && !contentType.includes("event-stream") {
        json|http:ClientError payload = response.getJsonPayload();
        if payload is http:ClientError {
            return error ai:LlmInvalidResponseError(
                    "Invalid response received from the model: the response is not valid JSON", payload);
        }
        log:printDebug("OpenAI-compatible endpoint answered a streaming request with a whole JSON response");
        http:SseEvent[] events = check toCompletionEvents(payload, headers);
        return events.toStream();
    }
    SseEventStream|http:ClientError events = response.getSseEventStream();
    if events is http:ClientError {
        return error ai:LlmConnectionError(
                string `Error while reading the streaming response from the model: ${events.message()}`, events);
    }
    return events;
}

# Converts a whole (non-streamed) chat completion into stream events: one chunk whose deltas are the messages of the
# choices, followed by the `[DONE]` sentinel. Tool calls without an `index` are numbered by their position.
#
# + payload - The JSON chat completion
# + headers - The request headers, whose credentials are redacted from error messages
# + return - The events, or an `ai:LlmInvalidResponseError` if the response is an error or has no choices
isolated function toCompletionEvents(json payload, map<string> & readonly headers)
        returns http:SseEvent[]|ai:LlmInvalidResponseError {
    if payload !is map<json> {
        return error ai:LlmInvalidResponseError("Invalid response received from the model");
    }
    string? errorMessage = getStreamErrorMessage(payload, false);
    if errorMessage is string {
        return error ai:LlmInvalidResponseError(redactCredentials(errorMessage, headers));
    }
    json choices = payload["choices"];
    if choices !is json[] || choices.length() == 0 {
        return error ai:LlmInvalidResponseError("Empty response from the model");
    }
    json[] streamChoices = [];
    foreach json choice in choices {
        if choice !is map<json> {
            continue;
        }
        map<json> streamChoice = {...choice};
        json message = streamChoice.removeIfHasKey("message");
        if message is map<json> {
            map<json> delta = {...message};
            json toolCalls = delta["tool_calls"];
            if toolCalls is json[] {
                json[] indexedToolCalls = [];
                foreach [int, json] [position, toolCall] in toolCalls.enumerate() {
                    if toolCall is map<json> && toolCall["index"] is () {
                        map<json> indexedToolCall = {...toolCall};
                        indexedToolCall["index"] = position;
                        indexedToolCalls.push(indexedToolCall);
                    } else {
                        indexedToolCalls.push(toolCall);
                    }
                }
                delta["tool_calls"] = indexedToolCalls;
            }
            streamChoice["delta"] = delta;
        }
        streamChoices.push(streamChoice);
    }
    map<json> chunk = {...payload};
    chunk["choices"] = streamChoices;
    return [{data: chunk.toJsonString()}, {data: STREAM_DONE_SENTINEL}];
}

# Returns the message of an error sent in place of a chunk, if the payload is one. The error is usually an object
# with a `message`, but some servers send a string; an `error` event without either is reported as sent.
#
# + payload - The payload of the event
# + isErrorEvent - Whether the event is named `error`
# + return - The error message, or `()` if the payload is not an error
isolated function getStreamErrorMessage(json payload, boolean isErrorEvent) returns string? {
    json errorDetails = payload is map<json> ? payload["error"] : ();
    if errorDetails is () {
        if !isErrorEvent {
            return ();
        }
        errorDetails = payload;
    }
    string? message = extractProviderErrorMessage(errorDetails is string ? errorDetails : {'error: errorDetails});
    if message is string && message.trim() != "" {
        return message;
    }
    return errorDetails.toJsonString();
}

# Maps a finish reason reported by the server onto `ai:FinishReason`. Reasons with no matching member map to
# `ai:OTHER`. A server that reports `stop` for a response that called tools is corrected to `ai:TOOL_CALLS`.
#
# + reason - The finish reason reported by the server
# + toolCallsSeen - Whether the response contained tool calls
# + return - The finish reason
isolated function mapFinishReason(string reason, boolean toolCallsSeen) returns ai:FinishReason {
    ai:FinishReason finishReason;
    match reason.toLowerAscii() {
        "stop"|"eos"|"eos_token"|"stop_sequence"|"end_turn" => {
            finishReason = ai:STOP;
        }
        "length"|"max_tokens" => {
            finishReason = ai:LENGTH;
        }
        "tool_calls"|"function_call"|"tool_use" => {
            finishReason = ai:TOOL_CALLS;
        }
        "content_filter"|"safety" => {
            finishReason = ai:CONTENT_FILTER;
        }
        _ => {
            finishReason = ai:OTHER;
        }
    }
    return finishReason == ai:STOP && toolCallsSeen ? ai:TOOL_CALLS : finishReason;
}

# Closes the span of a streamed response on a separate strand. Closing a span makes its parent the current span of
# the strand that closes it, so closing it on the strand that reads the stream would nest that strand's later spans
# under the call that opened the stream.
#
# + span - The span of the streamed response
# + err - The error the stream ended with, if any
isolated function closeStreamSpan(StreamSpan span, error? err = ()) {
    future<()> closed = start span.close(err);
    error? result = wait closed;
    if result is error {
        log:printError("Failed to close the span of a streaming response", result);
    }
}

# A fragment of streamed text, classified as answer text or reasoning.
type TextSegment record {|
    # Whether the text is reasoning (inside `<think>...</think>`)
    boolean reasoning;
    # The text
    string text;
|};

# Splits streamed answer text into answer text and the reasoning inside `<think>...</think>` blocks, which some
# servers (e.g. vLLM or LM Studio serving reasoning models without a reasoning parser) leave in the content. The
# result matches what `chat` returns for the same text:
#
# - A block at the start of the answer (the usual reasoning block) is streamed as reasoning as it arrives.
# - A `<think>` later in the answer (e.g. an answer that quotes the tag) is held back until its `</think>` arrives,
#   and is then emitted as reasoning. If the stream ends first, the tag and the held text are emitted as answer text,
#   since `chat` only strips blocks that are closed.
# - A tag split across fragments is held back until the next fragment shows whether it is a tag.
# - A closing tag without an opening tag (when the prompt template opened the block) is dropped; the text before it
#   was already streamed as answer text, because it cannot be recognized as reasoning until the tag arrives.
class ThinkTagSplitter {
    // Whether a block at the start of the answer is being streamed as reasoning.
    private boolean inThink = false;
    // Whether a block later in the answer is being held back until it is closed.
    private boolean inHeldThink = false;
    // The text of the held block, without its `<think>` tag.
    private string held = "";
    // Text held back because it may be the start of a tag.
    private string pending = "";
    // Whether answer text other than whitespace has been emitted.
    private boolean answerStarted = false;
    // Whether to drop whitespace at the start of the answer text after a reasoning block.
    private boolean trimLeadingAnswer = false;

    # Splits the next text fragment.
    #
    # + text - The text fragment
    # + return - The answer and reasoning segments, in order
    isolated function push(string text) returns TextSegment[] {
        string rest = self.pending + text;
        self.pending = "";
        TextSegment[] segments = [];
        while rest.length() > 0 {
            if self.inHeldThink {
                // The closing tag may be split across fragments, so it is searched for in all the held text.
                string held = self.held + rest;
                int? endIndex = held.indexOf(THINK_END_TAG);
                if endIndex is () {
                    self.held = held;
                    break;
                }
                self.append(segments, true, held.substring(0, endIndex));
                rest = held.substring(endIndex + THINK_END_TAG.length());
                self.held = "";
                self.inHeldThink = false;
                continue;
            }
            if self.inThink {
                int? endIndex = rest.indexOf(THINK_END_TAG);
                if endIndex is int {
                    self.append(segments, true, rest.substring(0, endIndex));
                    rest = rest.substring(endIndex + THINK_END_TAG.length());
                    self.inThink = false;
                    self.trimLeadingAnswer = true;
                    continue;
                }
                int keep = partialTagSuffixLength(rest, [THINK_END_TAG]);
                self.append(segments, true, rest.substring(0, rest.length() - keep));
                self.pending = rest.substring(rest.length() - keep);
                break;
            }
            int? startIndex = rest.indexOf(THINK_START_TAG);
            int? strayEndIndex = rest.indexOf(THINK_END_TAG);
            if startIndex is int && (strayEndIndex is () || startIndex < strayEndIndex) {
                self.append(segments, false, rest.substring(0, startIndex));
                rest = rest.substring(startIndex + THINK_START_TAG.length());
                if self.answerStarted {
                    self.inHeldThink = true;
                } else {
                    self.inThink = true;
                }
                continue;
            }
            if strayEndIndex is int {
                self.append(segments, false, rest.substring(0, strayEndIndex));
                rest = rest.substring(strayEndIndex + THINK_END_TAG.length());
                self.trimLeadingAnswer = true;
                continue;
            }
            int keep = partialTagSuffixLength(rest, [THINK_START_TAG, THINK_END_TAG]);
            self.append(segments, false, rest.substring(0, rest.length() - keep));
            self.pending = rest.substring(rest.length() - keep);
            break;
        }
        return segments;
    }

    # Returns the text held back, once the stream has ended. An unclosed block later in the answer is returned as
    # answer text, with its `<think>` tag.
    #
    # + return - The remaining segments, if any
    isolated function drain() returns TextSegment[] {
        string pending = self.pending;
        self.pending = "";
        TextSegment[] segments = [];
        if self.inHeldThink {
            string held = THINK_START_TAG + self.held + pending;
            self.held = "";
            self.inHeldThink = false;
            self.append(segments, false, held);
            return segments;
        }
        self.append(segments, self.inThink, pending);
        return segments;
    }

    private isolated function append(TextSegment[] segments, boolean reasoning, string text) {
        string segmentText = text;
        if !reasoning && self.trimLeadingAnswer {
            segmentText = trimLeadingWhitespace(segmentText);
            if segmentText == "" {
                return;
            }
            self.trimLeadingAnswer = false;
        }
        if segmentText == "" {
            return;
        }
        if !reasoning && segmentText.trim() != "" {
            self.answerStarted = true;
        }
        if segments.length() > 0 && segments[segments.length() - 1].reasoning == reasoning {
            segments[segments.length() - 1].text += segmentText;
            return;
        }
        segments.push({reasoning, text: segmentText});
    }
}

# Removes the whitespace at the start of a string.
#
# + text - The text
# + return - The text without leading whitespace
isolated function trimLeadingWhitespace(string text) returns string {
    string trimmed = text.trim();
    if trimmed == "" {
        return "";
    }
    int? startIndex = text.indexOf(trimmed);
    return startIndex is int ? text.substring(startIndex) : text;
}

# Returns the length of the longest suffix of the text that is a proper prefix of one of the tags.
#
# + text - The text
# + tags - The tags
# + return - The length of the suffix, or 0
isolated function partialTagSuffixLength(string text, string[] tags) returns int {
    int longest = 0;
    foreach string tag in tags {
        int maxLength = int:min(tag.length() - 1, text.length());
        foreach int length in 1 ... maxLength {
            if length > longest && text.endsWith(tag.substring(0, length)) {
                longest = length;
            }
        }
    }
    return longest;
}

# A tool call assembled from streamed fragments.
type StreamedToolCall record {|
    # The index given to the call in the emitted chunks
    int index;
    # Identifier of the call, once received
    string id?;
    # Name of the function, once received
    string name?;
    # The argument fragments, in the order they arrived (only kept when the output is collected)
    string[] argumentFragments = [];
    # Whether the server has identified the call by an index
    boolean indexed = false;
|};

# Iterates the events of a streamed chat completion, mapping each onto `ai:ChatMessageChunk`s.
#
# - Reasoning (`reasoning_content`, `reasoning`, or `<think>` blocks in the content), answer text, tool calls and the
#   finish reason are emitted as separate chunks, in that order within an event.
# - Tool calls get a stable `index` per call, even from servers that leave the index out or give every call the
#   same index; the id and name are sent on the first fragment of a call only.
# - The response id, token usage and raw finish reason are recorded on the span, and so is the assembled answer when
#   tracing is enabled.
# - The response is complete when a finish reason or the `[DONE]` sentinel is received. A stream that ends before
#   that was cut off, so it ends with an `ai:LlmConnectionError`. An error sent by the server ends the stream with an
#   `ai:LlmInvalidResponseError` carrying its message, and so does a malformed chunk. After a complete answer (a `stop`
#   or `tool_calls` finish reason), an error is only logged, as a read error is.
# - Request-shape fallbacks the request needed are remembered once the first valid event arrives.
# - The event stream and the span are closed exactly once: at the end of the response, on the first error, or when
#   the caller closes the stream.
class ChatCompletionStreamIterator {
    private final SseEventStream events;
    private final StreamSpan span;
    private final map<string> & readonly headers;
    // Store in which the reasoning of tool calls is saved when the response completes, if enabled.
    private final ReasoningStore? reasoningStore;
    // Whether the assembled answer is recorded on the span. Off when tracing is disabled, so a stream doesn't hold
    // the whole answer in memory for a span that records nothing.
    private final boolean recordOutput;
    // Whether the content, reasoning and tool call arguments are kept (for the span or the reasoning store).
    private final boolean collectOutput;
    private final ThinkTagSplitter thinkTagSplitter = new;
    // Chunks mapped from the last event that have not been returned yet.
    private final ai:ChatMessageChunk[] pendingChunks = [];
    private boolean done = false;
    // Whether the model signalled the end of its response with a finish reason or `[DONE]`.
    private boolean completed = false;
    private boolean finishReasonEmitted = false;
    private boolean toolCallsSeen = false;
    private string? responseId = ();
    // The index given to each call, by each key the server identifies it with (see `resolveToolCall`).
    private final map<int> toolCallIndexByKey = {};
    private final StreamedToolCall[] toolCalls = [];
    // The call that the last tool call fragment belonged to.
    private int? lastToolCallIndex = ();
    private final string[] contentFragments = [];
    private final string[] reasoningFragments = [];
    private final string[] thinkReasoningFragments = [];
    // The finish reason received, if any.
    private ai:FinishReason? finishReason = ();
    // Request-shape fallbacks to remember once the first valid event arrives.
    private PendingFallbacks? fallbacks;

    isolated function init(SseEventStream events, StreamSpan span, map<string> & readonly headers,
            ReasoningStore? reasoningStore, boolean recordOutput = tracing:isTracingEnabled(),
            PendingFallbacks? fallbacks = ()) {
        self.events = events;
        self.span = span;
        self.headers = headers;
        self.reasoningStore = reasoningStore;
        self.recordOutput = recordOutput;
        self.collectOutput = recordOutput || reasoningStore is ReasoningStore;
        self.fallbacks = fallbacks;
    }

    public isolated function next() returns record {|ai:ChatMessageChunk value;|}|ai:Error? {
        while true {
            if self.pendingChunks.length() > 0 {
                return {value: self.pendingChunks.shift()};
            }
            if self.done {
                return ();
            }
            record {|http:SseEvent value;|}|error? event = self.events.next();
            if event is () {
                if !self.completed {
                    return self.endWithError(error ai:LlmConnectionError(STREAM_CUT_OFF_ERROR));
                }
                self.complete();
                continue;
            }
            if event is error {
                ai:LlmConnectionError err = error ai:LlmConnectionError(
                        "Error while reading the streaming response from the model", event);
                if !self.completed {
                    return self.endWithError(err);
                }
                // Every chunk was already received, so a failure to read the end of the response only ends the stream.
                log:printWarn("Failed to read the end of the completed streaming response from the model", err);
                self.complete();
                continue;
            }
            ai:Error? err = self.processEvent(event.value);
            if err is () {
                continue;
            }
            ai:FinishReason? finishReason = self.finishReason;
            if finishReason == ai:STOP || finishReason == ai:TOOL_CALLS {
                // The answer was already complete, so an error sent after it (e.g. a proxy's timeout notice) only ends
                // the stream, as a read error does. After an incomplete answer (`length`, `content_filter`, ...), the
                // error is reported: it often explains why the answer is incomplete.
                log:printWarn("The model sent an error after its complete streaming response", err);
                self.complete();
                continue;
            }
            return self.endWithError(err);
        }
    }

    public isolated function close() returns ai:Error? {
        return self.finish(reportCloseError = true);
    }

    # Returns the assistant message assembled from the chunks received so far, or `()` if no content or tool call
    # was received. Only available when the output is collected.
    #
    # + return - The assembled message
    isolated function outputMessage() returns ai:ChatAssistantMessage? {
        string content = string:'join("", ...self.contentFragments);
        if content.length() == 0 && self.toolCalls.length() == 0 {
            return ();
        }
        ai:ChatAssistantMessage message = {role: ai:ASSISTANT, content: content.length() > 0 ? content : ()};
        if self.toolCalls.length() > 0 {
            message.toolCalls = from StreamedToolCall toolCall in self.toolCalls
                select toFunctionCall(toolCall);
        }
        return message;
    }

    // Maps one event onto chunks, which are added to `pendingChunks`.
    private isolated function processEvent(http:SseEvent event) returns ai:Error? {
        boolean isErrorEvent = event.event == SSE_ERROR_EVENT;
        string data = (event.data ?: "").trim();
        if data == "" {
            if isErrorEvent {
                return error ai:LlmInvalidResponseError("The model returned an error while streaming the response");
            }
            // Comment-only keep-alive events carry no payload.
            return;
        }
        if data == STREAM_DONE_SENTINEL {
            self.rememberFallbacks();
            self.completed = true;
            self.complete();
            return;
        }
        json|error payload = data.fromJsonString();
        if payload is error {
            if isErrorEvent {
                return error ai:LlmInvalidResponseError(redactCredentials(truncate(data, MAX_LOGGED_BODY_LENGTH),
                        self.headers));
            }
            return error ai:LlmInvalidResponseError("Invalid or malformed chunk received from the model", payload);
        }
        string? errorMessage = getStreamErrorMessage(payload, isErrorEvent);
        if errorMessage is string {
            return error ai:LlmInvalidResponseError(redactCredentials(errorMessage, self.headers));
        }
        StreamChunk|error chunk = payload.cloneWithType();
        if chunk is error {
            return error ai:LlmInvalidResponseError("Unexpected chunk received from the model", chunk);
        }
        self.rememberFallbacks();
        self.recordObservations(chunk, payload);

        StreamChoice? choice = getFirstStreamChoice(chunk?.choices);
        if choice is () || self.finishReasonEmitted {
            // Usage-only events, and anything after the finish reason, carry nothing more for the caller.
            return;
        }
        StreamDelta? delta = choice?.delta;
        if delta is StreamDelta {
            check self.processDelta(delta);
        }
        string? finishReason = choice?.finish_reason;
        if finishReason is string && finishReason.trim() != "" {
            self.completed = true;
            self.span.addFinishReason(finishReason);
            ai:FinishReason mappedReason = mapFinishReason(finishReason, self.toolCallsSeen);
            self.finishReason = mappedReason;
            self.emitFinish(mappedReason);
        }
    }

    // Remembers the request-shape fallbacks the request needed, now that the response has proved valid.
    private isolated function rememberFallbacks() {
        PendingFallbacks? fallbacks = self.fallbacks;
        if fallbacks is () {
            return;
        }
        self.fallbacks = ();
        MaxTokensField? maxTokensField = fallbacks.maxTokensField;
        if maxTokensField is MaxTokensField {
            fallbacks.adaptiveState.setMaxTokensField(maxTokensField);
        }
        if fallbacks.streamOptionsRejected {
            fallbacks.adaptiveState.markStreamOptionsRejected();
        }
    }

    // Records the response id and the token usage carried by an event on the span.
    private isolated function recordObservations(StreamChunk chunk, json payload) {
        string? id = chunk?.id;
        if id is string && id != "" && self.responseId is () {
            self.responseId = id;
            self.span.addResponseId(id);
        }
        Usage? usage = chunk?.usage;
        if usage is () && payload is map<json> {
            // Groq reports the usage of a streamed response in `x_groq.usage`.
            json groq = payload["x_groq"];
            if groq is map<json> {
                Usage|error groqUsage = groq["usage"].cloneWithType();
                usage = groqUsage is Usage ? groqUsage : ();
            }
        }
        if usage is Usage {
            int? inputTokens = usage?.prompt_tokens;
            if inputTokens is int {
                self.span.addInputTokenCount(inputTokens);
            }
            int? outputTokens = usage?.completion_tokens;
            if outputTokens is int {
                self.span.addOutputTokenCount(outputTokens);
            }
        }
    }

    private isolated function processDelta(StreamDelta delta) returns ai:Error? {
        string? reasoning = delta?.reasoning_content ?: delta?.reasoning;
        if reasoning is string && reasoning != "" {
            self.emitReasoning(reasoning, false);
        }
        string? content = getDeltaText(delta?.content);
        if content is string && content != "" {
            self.emitText(self.thinkTagSplitter.push(content));
        }
        ai:ToolCallChunk[] toolCallChunks = [];
        StreamToolCall[] deltaToolCalls = delta?.tool_calls ?: [];
        foreach [int, StreamToolCall] [position, toolCall] in deltaToolCalls.enumerate() {
            int? serverIndex = toolCall?.index;
            string? id = normalizeToolCallId(toolCall?.id);
            // Several calls in one event without an index or id are told apart by their position.
            string? positionKey = serverIndex is () && id is () && deltaToolCalls.length() > 1
                ? string `position:${position}` : ();
            int index = self.resolveToolCall(serverIndex, id, positionKey, hasName(toolCall?.'function));
            ai:ToolCallChunk? toolCallChunk = self.toToolCallChunk(index, id, toolCall?.'function);
            if toolCallChunk is ai:ToolCallChunk {
                toolCallChunks.push(toolCallChunk);
            }
        }
        StreamFunctionCall? functionCall = delta?.function_call;
        if functionCall is StreamFunctionCall && toolCallChunks.length() == 0 {
            int index = self.resolveToolCall((), (), "function_call", hasName(functionCall));
            ai:ToolCallChunk? toolCallChunk = self.toToolCallChunk(index, (), functionCall);
            if toolCallChunk is ai:ToolCallChunk {
                toolCallChunks.push(toolCallChunk);
            }
        }
        if toolCallChunks.length() > 0 {
            self.toolCallsSeen = true;
            self.emit({role: ai:ASSISTANT, toolCalls: toolCallChunks});
        }
    }

    // Returns the index of the call that a tool call fragment belongs to, adding a call if the fragment starts one.
    // A call is identified by its id, its index, or its position key, whichever the fragment carries; a fragment with
    // none of them continues the last call. Every key a fragment carries is linked to the call, so a later fragment
    // that carries only one of them (only the index, or only the id) still reaches the same call.
    private isolated function resolveToolCall(int? serverIndex, string? id, string? positionKey, boolean named)
            returns int {
        string? indexKey = serverIndex is int ? string `index:${serverIndex}` : ();
        string? idKey = id is string ? string `id:${id}` : ();
        // An id identifies a call exactly, so it is looked up first.
        int? knownIndex = idKey is string ? self.toolCallIndexByKey[idKey] : ();
        if knownIndex is () && indexKey is string {
            knownIndex = self.toolCallIndexByKey[indexKey];
            if knownIndex is int && id is string {
                string? knownId = self.toolCalls[knownIndex]?.id;
                if knownId is string && knownId != id {
                    // A new call under an index already in use (e.g. a server that gives every call index 0).
                    knownIndex = ();
                }
            } else if knownIndex is () && id is () && !named {
                // A continuation that carries only an index, of a call that was started with only an id.
                int? lastIndex = self.lastToolCallIndex;
                if lastIndex is int && !self.toolCalls[lastIndex].indexed {
                    knownIndex = lastIndex;
                }
            }
        }
        if knownIndex is () && positionKey is string {
            knownIndex = self.toolCallIndexByKey[positionKey];
        }
        if knownIndex is () && indexKey is () && idKey is () && positionKey is () {
            knownIndex = self.lastToolCallIndex;
        }
        int index;
        if knownIndex is int {
            index = knownIndex;
        } else {
            index = self.toolCalls.length();
            self.toolCalls.push({index});
        }
        foreach string? key in [indexKey, idKey, positionKey] {
            if key is string {
                self.toolCallIndexByKey[key] = index;
            }
        }
        if indexKey is string {
            self.toolCalls[index].indexed = true;
        }
        self.lastToolCallIndex = index;
        return index;
    }

    // Maps a tool call fragment of the call at `index` onto a `ToolCallChunk`, or `()` if it carries nothing new.
    private isolated function toToolCallChunk(int index, string? id, StreamFunctionCall? 'function)
            returns ai:ToolCallChunk? {

        StreamedToolCall toolCall = self.toolCalls[index];
        ai:ToolCallChunk chunk = {index};
        if id is string && toolCall?.id is () {
            toolCall.id = id;
            chunk.id = id;
        }
        string? name = 'function?.name;
        if name is string && name != "" && toolCall?.name is () {
            toolCall.name = name;
            chunk.name = name;
        }
        json arguments = 'function?.arguments;
        string? argumentsFragment = arguments is string ? arguments
            : arguments is () ? () : arguments.toJsonString();
        if argumentsFragment is string && argumentsFragment != "" {
            chunk.arguments = argumentsFragment;
            if self.collectOutput {
                toolCall.argumentFragments.push(argumentsFragment);
            }
        }
        if chunk.length() == 1 {
            return ();
        }
        return chunk;
    }

    private isolated function emitText(TextSegment[] segments) {
        foreach TextSegment segment in segments {
            if segment.reasoning {
                self.emitReasoning(segment.text, true);
            } else {
                if self.collectOutput {
                    self.contentFragments.push(segment.text);
                }
                self.emit({role: ai:ASSISTANT, content: segment.text});
            }
        }
    }

    private isolated function emitReasoning(string reasoning, boolean fromThinkTags) {
        if self.collectOutput {
            if fromThinkTags {
                self.thinkReasoningFragments.push(reasoning);
            } else {
                self.reasoningFragments.push(reasoning);
            }
        }
        self.emit({role: ai:ASSISTANT, reasoning});
    }

    private isolated function emitFinish(ai:FinishReason finishReason) {
        self.emitText(self.thinkTagSplitter.drain());
        self.emit({role: ai:ASSISTANT, finishReason});
        self.finishReasonEmitted = true;
    }

    private isolated function emit(ai:ChatMessageChunk chunk) {
        string? id = self.responseId;
        if id is string {
            chunk.id = id;
        }
        self.pendingChunks.push(chunk);
    }

    // Ends a completed response: emits the final chunk if no finish reason was received (`ai:OTHER`) and finishes.
    private isolated function complete() {
        if !self.finishReasonEmitted {
            self.emitFinish(ai:OTHER);
        }
        if self.finish() is ai:Error {
            // `finish` reports close failures only when the caller closes the stream.
        }
    }

    // Ends the stream with `err` and returns it.
    private isolated function endWithError(ai:Error err) returns ai:Error {
        if self.finish(err) is ai:Error {
            // `err` is the root cause, so a failure to also close the event stream is not reported over it.
        }
        return err;
    }

    // Marks the stream as done, closes the event stream and closes the span, unless the stream was already done.
    // The span is closed with `err` when the stream failed. A failure to close the event stream is returned (and
    // recorded on the span) only when the caller closes the stream; otherwise it is logged.
    private isolated function finish(ai:Error? err = (), boolean reportCloseError = false) returns ai:Error? {
        if self.done {
            return;
        }
        self.done = true;
        error? closeErr = self.events.close();
        if self.recordOutput {
            ai:ChatAssistantMessage? output = self.outputMessage();
            if output is ai:ChatAssistantMessage {
                self.span.addOutputType(observe:TEXT);
                self.span.addOutputMessages(output);
            }
        }
        if err is () && self.completed {
            self.storeReasoning();
        }
        if err is ai:Error {
            closeStreamSpan(self.span, err);
            return;
        }
        if closeErr is () {
            closeStreamSpan(self.span);
            return;
        }
        ai:Error closeError = error ai:LlmConnectionError("Error while closing the streaming response", closeErr);
        if reportCloseError {
            closeStreamSpan(self.span, closeError);
            return closeError;
        }
        log:printWarn("Failed to close the completed streaming response from the model", closeError);
        closeStreamSpan(self.span);
    }

    // Saves the reasoning of the response against its tool calls, as `chat` does, so that it can be sent back on the
    // assistant message in later turns.
    private isolated function storeReasoning() {
        ReasoningStore? reasoningStore = self.reasoningStore;
        if reasoningStore is () || self.toolCalls.length() == 0 {
            return;
        }
        string reasoning = self.reasoningFragments.length() > 0 ? string:'join("", ...self.reasoningFragments)
            : string:'join("", ...self.thinkReasoningFragments).trim();
        foreach StreamedToolCall toolCall in self.toolCalls {
            ai:FunctionCall functionCall = toFunctionCall(toolCall);
            if functionCall.arguments is map<json> {
                reasoningStore.put(getReasoningKey(functionCall), reasoning == "" ? NO_REASONING : reasoning);
            }
        }
    }
}

# Returns the choice of a chunk to stream: the choice with index 0, or else the first choice.
#
# + choices - The choices of the chunk
# + return - The choice, or `()` if there are none
isolated function getFirstStreamChoice(StreamChoice[]? choices) returns StreamChoice? {
    if choices is () || choices.length() == 0 {
        return ();
    }
    foreach StreamChoice choice in choices {
        if choice?.index == 0 {
            return choice;
        }
    }
    return choices[0];
}

# Returns the text of a delta's content, which is a string or an array of text parts.
#
# + content - The content
# + return - The text, or `()` if there is none
isolated function getDeltaText(json content) returns string? => getResponseText({content});

# Converts a streamed tool call into a `FunctionCall`. Arguments that are not a valid JSON object (for example, when
# the stream was cut off mid-call) are left out, and empty arguments are treated as an empty object.
#
# + toolCall - The streamed tool call
# + return - The function call
isolated function toFunctionCall(StreamedToolCall toolCall) returns ai:FunctionCall {
    map<json>|ai:LlmError arguments = parseToolCallArguments(string:'join("", ...toolCall.argumentFragments));
    ai:FunctionCall functionCall = {
        name: toolCall.name ?: "",
        arguments: arguments is map<json> ? arguments : ()
    };
    string? id = toolCall?.id;
    if id is string {
        functionCall.id = id;
    }
    return functionCall;
}

# Checks whether a function call fragment carries the function name, which only the first fragment of a call does.
#
# + 'function - The function call fragment
# + return - `true` if it has a non-empty name
isolated function hasName(StreamFunctionCall? 'function) returns boolean {
    string? name = 'function?.name;
    return name is string && name != "";
}
