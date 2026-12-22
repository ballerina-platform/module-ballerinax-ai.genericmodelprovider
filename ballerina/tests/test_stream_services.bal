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

import ballerina/http;

// A mock OpenAI-compatible server that streams fixed responses, one per scenario (the first path segment).
// It listens on its own port, so it does not clash with the mock server of the other tests.
const STREAM_MOCK_BASE_URL = "http://localhost:8090/streaming/";
const STREAM_RESPONSE_ID = "chatcmpl-stream-1";

# Returns the recorder key of a streaming scenario.
#
# + scenario - The scenario
# + return - The recorder key
isolated function streamKey(string scenario) returns string => "stream:" + scenario;

service /streaming on new http:Listener(8090) {

    resource function post [string scenario]/chat/completions(http:Request req) returns http:Response {
        map<string> headers = mockExtractHeaders(req);
        json|http:ClientError payload = req.getJsonPayload();
        map<json> body = payload is map<json> ? payload : {};
        mockRecordRequest(streamKey(scenario), body, headers);
        return streamScenarioResponse(scenario, body);
    }
}

# Builds the response of a streaming scenario.
#
# + scenario - The scenario
# + body - The request body
# + return - The response
isolated function streamScenarioResponse(string scenario, map<json> body) returns http:Response {
    match scenario {
        "text" => {
            return sseResponse([
                delta({role: "assistant", content: ""}),
                delta({content: "Hello"}),
                delta({content: ", world"}),
                finish("stop"),
                usageChunk(12, 3)
            ]);
        }
        "keepalive" => {
            return rawSseResponse(": ping\n\n" + sseData(delta({content: "Hi"})) + ": ping\n\n"
                + sseData(finish("stop")) + "data: [DONE]\n\n");
        }
        "idonfirst" => {
            return sseResponse([
                {id: "first-only", choices: [{index: 0, delta: {content: "A"}}]},
                {choices: [{index: 0, delta: {content: "B"}}]},
                {choices: [{index: 0, delta: {}, finish_reason: "stop"}]}
            ]);
        }
        "multichoice" => {
            return sseResponse([
                chunkWithChoices([{index: 1, delta: {content: "second"}}, {index: 0, delta: {content: "first"}}]),
                finish("stop")
            ]);
        }
        "reasoning" => {
            return sseResponse([
                delta({role: "assistant", reasoning_content: "Let me "}),
                delta({reasoning_content: "think."}),
                delta({content: "Answer"}),
                finish("stop")
            ]);
        }
        "reasoningfield" => {
            return sseResponse([delta({reasoning: "Thinking"}), delta({content: "Done"}), finish("stop")]);
        }
        "think" => {
            return sseResponse([
                delta({content: "<thi"}),
                delta({content: "nk>Plan the "}),
                delta({content: "answer</th"}),
                delta({content: "ink>\n\nThe "}),
                delta({content: "answer <"}),
                delta({content: "3"}),
                finish("stop")
            ]);
        }
        "straythink" => {
            return sseResponse([delta({content: "Reasoning"}), delta({content: "</think>\n\nAnswer"}), finish("stop")]);
        }
        "tool" => {
            return sseResponse([
                delta({role: "assistant", tool_calls: [toolCallFragment(0, "call_1", "getWeather", "")]}),
                delta({tool_calls: [toolCallFragment(0, (), (), "{\"city\":")]}),
                delta({tool_calls: [toolCallFragment(0, (), (), "\"Colombo\"}")]}),
                finish("tool_calls")
            ]);
        }
        "reasoningtool" => {
            return sseResponse([
                delta({reasoning_content: "Need the weather."}),
                delta({tool_calls: [toolCallFragment(0, "call_r", "getWeather", "{\"city\":\"Kandy\"}")]}),
                finish("tool_calls")
            ]);
        }
        "paralleltools" => {
            return sseResponse([
                delta({tool_calls: [toolCallFragment(0, "call_a", "getWeather", "{\"city\":")]}),
                delta({tool_calls: [toolCallFragment(1, "call_b", "getTime", "{\"zone\":")]}),
                delta({tool_calls: [toolCallFragment(0, (), (), "\"Colombo\"}")]}),
                delta({tool_calls: [toolCallFragment(1, (), (), "\"IST\"}")]}),
                finish("tool_calls")
            ]);
        }
        "noindextools" => {
            // Whole calls without an index, and `stop` as the finish reason (seen on some servers).
            return sseResponse([
                delta({
                    tool_calls: [
                        {id: "call_x", 'type: "function", 'function: {name: "getWeather", arguments: "{\"city\":\"A\"}"}},
                        {id: "call_y", 'type: "function", 'function: {name: "getTime", arguments: "{\"zone\":\"B\"}"}}
                    ]
                }),
                finish("stop")
            ]);
        }
        "sameindextools" => {
            // Every call is sent whole with index 0.
            return sseResponse([
                delta({tool_calls: [toolCallFragment(0, "call_1", "getWeather", "{\"city\":\"A\"}")]}),
                delta({tool_calls: [toolCallFragment(0, "call_2", "getWeather", "{\"city\":\"B\"}")]}),
                finish("tool_calls")
            ]);
        }
        "objectargs" => {
            return sseResponse([
                delta({tool_calls: [{index: 0, id: "call_o", 'function: {name: "getWeather", arguments: {city: "C"}}}]}),
                finish("tool_calls")
            ]);
        }
        "functioncall" => {
            return sseResponse([
                delta({function_call: {name: "getWeather", arguments: "{\"city\":"}}),
                delta({function_call: {arguments: "\"D\"}"}}),
                finish("function_call")
            ]);
        }
        "length" => {
            return sseResponse([delta({content: "Partial"}), finish("length")]);
        }
        "contentfilter" => {
            return sseResponse([delta({content: "Partial"}), finish("content_filter")]);
        }
        "unknownreason" => {
            return sseResponse([delta({content: "Text"}), finish("recitation_guard")]);
        }
        "noreason" => {
            return sseResponse([delta({content: "Text"})]);
        }
        "cutoff" => {
            return sseResponse([delta({content: "Partial"})], false);
        }
        "cutofftool" => {
            return sseResponse([delta({tool_calls: [toolCallFragment(0, "call_1", "getWeather", "{\"ci")]})], false);
        }
        "finishnodone" => {
            return sseResponse([delta({content: "Complete"}), finish("stop")], false);
        }
        "errorevent" => {
            return sseResponse([delta({content: "Partial"}), {"error": {"message": "Rate limit exceeded"}}], false);
        }
        "namederrorevent" => {
            return rawSseResponse(sseData(delta({content: "Partial"})) + "event: error\ndata: Model overloaded\n\n");
        }
        "lengtherror" => {
            return sseResponse([
                delta({content: "Partial"}),
                finish("length"),
                {"error": {"message": "Upstream provider failed"}}
            ], false);
        }
        "malformed" => {
            return rawSseResponse(sseData(delta({content: "Partial"})) + "data: {not json\n\n");
        }
        "emptyfragments" => {
            return sseResponse([
                delta({role: "assistant"}),
                delta({content: ""}),
                delta({tool_calls: []}),
                delta({content: "X"}),
                finish("stop")
            ]);
        }
        "groqusage" => {
            return sseResponse([
                delta({content: "Hi"}),
                {id: STREAM_RESPONSE_ID, choices: [{index: 0, delta: {}, finish_reason: "stop"}], x_groq: {usage: {prompt_tokens: 7, completion_tokens: 2}}}
            ]);
        }
        "httperror" => {
            http:Response response = new;
            response.statusCode = 401;
            response.setJsonPayload({"error": {"message": string `Invalid API key: ${TEST_API_KEY}`}});
            return response;
        }
        "json" => {
            http:Response response = new;
            response.setJsonPayload({
                id: "chatcmpl-json",
                choices: [
                    {
                        index: 0,
                        message: {
                            role: "assistant",
                            content: "<think>Reasoning</think>Answer",
                            tool_calls: [
                                {id: "call_j", 'type: "function", 'function: {name: "getWeather", arguments: "{\"city\":\"J\"}"}}
                            ]
                        },
                        finish_reason: "tool_calls"
                    }
                ],
                usage: {prompt_tokens: 5, completion_tokens: 4}
            });
            return response;
        }
        "jsonerror" => {
            http:Response response = new;
            response.setJsonPayload({"error": {"message": "Model not loaded"}});
            return response;
        }
        "rejectstreamoptions" => {
            if body.hasKey("stream_options") {
                return mockErrorResponse(400, "Unrecognized request argument supplied: stream_options");
            }
            return sseResponse([delta({content: "OK"}), finish("stop")]);
        }
        "quotedthink" => {
            // An answer that quotes `<think>` and never closes it.
            return sseResponse([
                delta({content: "Use the "}),
                delta({content: "<think> tag"}),
                delta({content: " to mark reasoning."}),
                finish("stop")
            ]);
        }
        "midthink" => {
            // A closed block after the answer has started, with the closing tag split across fragments.
            return sseResponse([
                delta({content: "Before <think>no"}),
                delta({content: "te</thi"}),
                delta({content: "nk> after"}),
                finish("stop")
            ]);
        }
        "erroraftertoolcalls" => {
            // An error event (e.g. a proxy's timeout notice) after a complete answer.
            return rawSseResponse(sseData(delta({tool_calls: [toolCallFragment(0, "call_1", "getWeather", "{}")]}))
                + sseData(finish("tool_calls")) + "event: error\ndata: Proxy timeout\n\n");
        }
        "errorafterstop" => {
            return sseResponse([
                delta({content: "Complete"}),
                finish("stop"),
                {"error": {"message": "Proxy timeout"}}
            ], false);
        }
        "idonlycontinuation" => {
            // The first fragment of a call has its index and id; a later one has only the id.
            return sseResponse([
                delta({tool_calls: [toolCallFragment(0, "call_1", "getWeather", "")]}),
                delta({tool_calls: [{id: "call_1", 'function: {arguments: "{\"city\":\"A\"}"}}]}),
                finish("tool_calls")
            ]);
        }
        "indexonlycontinuation" => {
            // The first fragment of a call has only its id; a later one has only the index.
            return sseResponse([
                delta({tool_calls: [{id: "call_1", 'type: "function", 'function: {name: "getWeather", arguments: ""}}]}),
                delta({tool_calls: [{index: 0, 'function: {arguments: "{\"city\":\"A\"}"}}]}),
                finish("tool_calls")
            ]);
        }
        "rejectmaxtokensthenjsonerror" => {
            // The retry is accepted with HTTP 200, but the body is an error.
            if body.hasKey("max_tokens") {
                http:Response rejection = new;
                rejection.statusCode = 400;
                rejection.setJsonPayload({
                    "error": {
                        "message": "Unsupported parameter: 'max_tokens' is not supported with this model. " +
                            "Use 'max_completion_tokens' instead.",
                        "param": "max_tokens"
                    }
                });
                return rejection;
            }
            http:Response response = new;
            response.setJsonPayload({"error": {"message": "Gateway error"}});
            return response;
        }
        "rejectstreamoptionsthenerrorevent" => {
            // The retry is accepted with HTTP 200, but the stream only carries an error.
            if body.hasKey("stream_options") {
                return mockErrorResponse(400, "Unrecognized request argument supplied: stream_options");
            }
            return sseResponse([{"error": {"message": "Gateway error"}}], false);
        }
        "rejectmaxtokens" => {
            if body.hasKey("max_tokens") {
                http:Response response = new;
                response.statusCode = 400;
                response.setJsonPayload({
                    "error": {
                        "message": "Unsupported parameter: 'max_tokens' is not supported with this model. " +
                            "Use 'max_completion_tokens' instead.",
                        "param": "max_tokens"
                    }
                });
                return response;
            }
            return sseResponse([delta({content: "OK"}), finish("stop")]);
        }
    }
    return mockErrorResponse(404, string `Unknown streaming scenario: ${scenario}`);
}

# Builds a chunk with a delta for choice 0.
#
# + delta - The delta
# + return - The chunk
isolated function delta(map<json> delta) returns map<json> => chunkWithChoices([{index: 0, delta}]);

# Builds a chunk with the given choices.
#
# + choices - The choices
# + return - The chunk
isolated function chunkWithChoices(json[] choices) returns map<json> =>
    {id: STREAM_RESPONSE_ID, 'object: "chat.completion.chunk", choices};

# Builds the chunk carrying the finish reason.
#
# + reason - The finish reason
# + return - The chunk
isolated function finish(string reason) returns map<json> =>
    chunkWithChoices([{index: 0, delta: {}, finish_reason: reason}]);

# Builds the usage-only chunk sent last when usage is requested.
#
# + promptTokens - The prompt token count
# + completionTokens - The completion token count
# + return - The chunk
isolated function usageChunk(int promptTokens, int completionTokens) returns map<json> =>
    {id: STREAM_RESPONSE_ID, choices: [], usage: {prompt_tokens: promptTokens, completion_tokens: completionTokens}};

# Builds a tool call delta fragment.
#
# + index - The index of the call
# + id - The id, sent on the first fragment only
# + name - The function name, sent on the first fragment only
# + arguments - The arguments fragment
# + return - The fragment
isolated function toolCallFragment(int index, string? id, string? name, string arguments) returns map<json> {
    map<json> 'function = {arguments};
    map<json> fragment = {index, 'function};
    if id is string {
        fragment["id"] = id;
        fragment["type"] = "function";
    }
    if name is string {
        'function["name"] = name;
    }
    return fragment;
}

# Builds the `data` line of an event.
#
# + chunk - The chunk
# + return - The event text
isolated function sseData(json chunk) returns string => string `data: ${chunk.toJsonString()}` + "\n\n";

# Builds an SSE response from chunks.
#
# + chunks - The chunks
# + done - Whether to end the stream with the `[DONE]` sentinel
# + return - The response
isolated function sseResponse(json[] chunks, boolean done = true) returns http:Response {
    string body = "";
    foreach json chunk in chunks {
        body += sseData(chunk);
    }
    if done {
        body += "data: [DONE]\n\n";
    }
    return rawSseResponse(body);
}

# Builds an SSE response from its raw body.
#
# + body - The event stream text
# + return - The response
isolated function rawSseResponse(string body) returns http:Response {
    http:Response response = new;
    response.setTextPayload(body, "text/event-stream");
    return response;
}
