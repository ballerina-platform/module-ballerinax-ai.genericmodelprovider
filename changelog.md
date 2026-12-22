# Change Log

This file documents all significant changes made to the Ballerina ai.genericmodelprovider package across releases.

## [Unreleased]

### Added
- Streaming support: `chatAsStream` and `generateAsStream`
  - `chatAsStream` streams answer text, reasoning (from `reasoning_content`, `reasoning` or `<think>` blocks), tool call
    fragments with a stable index per call, and the finish reason, as `ai:ChatMessageChunk`s.
  - `generateAsStream` streams the answer text, and sends images, audio and documents in the prompt as `generate` does.
  - A stream that ends before the model completes its answer ends with an `ai:LlmConnectionError`; an error sent by the
    server mid-stream ends it with the server's message. An error sent after a complete answer only ends the stream.
  - Asks for token usage with `stream_options`, and stops sending it if the server rejects it. Servers that answer a
    streaming request with a whole JSON response are supported.
  - Works with servers that send tool calls without an index, give every call the same index, or send the arguments as
    an object.

### Changed
- Requires `ballerina/ai` 1.20.0, which adds streaming to `ai:ModelProvider`.

## [1.0.0]

### Added
- [Add a generic OpenAI-compatible model provider](https://github.com/wso2-enterprise/integration-product-management/issues/1025)
  - Works with any service exposing the OpenAI Chat Completions API by configuring the service URL, API key and a free-form model name.
  - Adapts automatically to common differences between servers (the max tokens field name, forced tool choice support, structured output support), remembering the fallback per provider instance.
  - Optional `CompatibilityConfig` to override the request shape: max tokens field, tool choice mode, structured output mode, system role, auth header and scheme, extra headers, extra body fields, dropped fields, and reasoning content preservation.
