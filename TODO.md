# UI Wiring TODO — kRPC telemetry into the main window

Branch: `add-krpc-ui-wiring`. Goal: replace the legacy text path in
`MainWindowController` with the merged kRPC stack so received telemetry lands
in the table and chart.

## Already done

- [x] Wire codec: `KRPCFraming` + `KRPCCodec` (PR #6, merged)
- [x] Connection layer: `KRPCConnection` — handshake v3, id-matched
  request/response, `StreamUpdate`, `Disconnect` (PR #7, merged)
- [~] `DataBuffer.append(value:)` — added in working tree, **not yet committed**

## Current state

- `MainWindowController` holds a `TCPClient` directly and conforms to
  `TCPClientDelegate`; received `Data` is decoded as UTF-8 into
  `DataBuffer.append(parsedFrom:)`. The code comment at the top of that
  extension says the kRPC wiring is a follow-up.
- `KRPCConnection` exists and is fully tested, but nothing in the app uses it.
- The UI shows one generic double series (single "Value" column, single line
  chart) — there is no stream-selection UI yet.
- `KRPCCodec` implements scalar types only; `PROCEDURE_CALL`, `STRUCT`,
  `TUPLE`, `LIST`, `SET`, `DICTIONARY` throw `unsupportedType`.

## Add tests for DataBuffer

- [x] Add unit tests for the new `DataBuffer.append(value:)` method in
  `DataBufferTests.swift` — single-value append, trimming at capacity, and
  interleaving with `append(parsedFrom:)` chunks. Six tests added in the
  working tree, all passing; **not yet committed**. Still no callers in the
  app.

## 1. Decide what to stream (blocking design decision)

- [ ] Pick the telemetry target for v1. Options, smallest-first:
  - a) hardcode one stream (e.g. a SpaceCenter vessel value)
  - b) a text field where the user types the service/procedure to stream
  - c) catalog browsing via `KRPC.GetServices` (largest; probably a later PR)
- The current UI can only display one numeric series, so multi-stream UI is
  out of scope for this wiring PR unless option (c) is chosen.

## 2. Swap the transport in `MainWindowController`

- [ ] Replace `tcpClient: TCPClient?` with `connection: KRPCConnection?`;
  drop the `TCPClientDelegate` conformance (`KRPCConnection` wraps
  `TCPClient` internally, so the text delegate path goes away entirely).
- [ ] `connectButtonClicked`: validate host/port as today, then create
  `KRPCConnection(host:port:)`, set delegate, `connect()`.
- [ ] `updateButtonStates()`: key enable/disable off the connection.
- [ ] `disconnectButtonClicked`: `connection.disconnect()` — no delegate
  callbacks follow a local disconnect, so nil the connection immediately.

## 3. Implement `KRPCConnectionDelegate`

- [ ] `krpcConnectionDidEstablish` → this (not TCP-ready) is when to send
  the `AddStream` call (step 4) and show the "Connected" alert.
- [ ] `krpcConnection(_:didReceiveStreamUpdate:)` → for each `StreamResult`
  whose `id` matches our stream id: decode the value (step 5), append to
  `DataBuffer`, reload table + chart, scroll to latest row.
- [ ] `krpcConnection(_:didReceiveResponse:id:results:error:)` → match the
  `AddStream` request id: `results[0]` carries the stream id; surface
  `results[0].error` / top-level `error` as an alert and stop trying to
  stream if the call failed.
- [ ] `krpcConnectionDidDisconnect`, `didReceiveServerDisconnect` (reason +
  message available), `didFailWithError` → nil the connection, update button
  states, alert with the error/disconnect detail.
- [ ] Every UI mutation inside `DispatchQueue.main.async` — delegate
  callbacks arrive on a background queue.

## 4. Subscribe via `KRPC.AddStream`

- [ ] After the handshake, call
  `connection.call(service: "KRPC", procedure: "AddStream", arguments: [...])`.
- [ ] The argument is a `ProcedureCall`: per the krpc.proto comment, a
  `PROCEDURE_CALL`-typed value **is the serialized message itself**, so set
  `Argument.value` to `Krpc_Schema_ProcedureCall().serializedData()`
  (`KRPCCodec` does not implement this type — serialize the message directly,
  no varint length prefix).
- [ ] Verify the exact `AddStream` signature/encoding against a real kRPC
  server (or extend `KRPCServerFixture`) during implementation — the repo
  only pins the schema, not the catalog.
- [ ] Record the returned stream id (uint64, codec-encoded — decode with
  `KRPCCodec.decode(_:type:)` using a `.uint64` type) and ignore
  `StreamResult`s with any other id.

## 5. Decode stream values into the buffer

- [ ] Remember the `Type` of the procedure being streamed (e.g. `.double`)
  and decode each `StreamResult.result.value` with `KRPCCodec`.
- [ ] Handle `result.is_null` and `result.error` (skip silently or surface —
  decide; probably skip nulls, alert once per distinct error).
- [ ] Feed decoded doubles through `DataBuffer.append(value:)` (capacity
  trimming already handled); decide the policy for non-double result types
  (v1: skip).

## 6. Tests

- [ ] Extract the stream-handling logic out of the `NSWindowController` into
  a testable type (e.g. a small controller/view-model owning the
  `DataBuffer` + delegate callbacks) so it can be unit-tested like the rest
  of the stack; `MainWindowController` then just wires UI to it.
- [ ] Happy path: handshake → `AddStream` sent with the right
  `ProcedureCall` argument → stream id returned → `StreamUpdate` values land
  in the buffer (assert encoded doubles round-trip).
- [ ] Error paths: `AddStream` error response; null/errored stream results;
  server `Disconnect`; connection failure.
- [ ] Reuse the fixture pattern from `KRPCConnectionTests.swift`
  (`KRPCServerFixture` / `ServerConnection`). Lesson from PR #7: a fixture
  that closes after the handler returns races the client's terminal state —
  hold the socket open with a semaphore until the test signals.
- [ ] Any new source files must be added to `Houston.xcodeproj/project.pbxproj`.

## 7. Cleanup and docs

- [ ] Once the text path is gone, decide whether to keep
  `DataBuffer.append(parsedFrom:)` (and its `DataBufferTests` cases) or
  remove both — it becomes dead code in the app.
- [ ] Update `README.md`: values now arrive as kRPC telemetry, not parsed
  text.
- [ ] Confirm `xcodebuild build` and `xcodebuild test` pass locally before
  pushing (CI builds/tests on the `xcode-27` runner, Xcode 27.3).