# UI Wiring TODO — kRPC telemetry into the main window

Branch: `add-krpc-ui-wiring`. Goal: replace the legacy text path in
`MainWindowController` with the merged kRPC stack so received telemetry lands
in the table and chart.

## Already done

- [x] Wire codec: `KRPCFraming` + `KRPCCodec` (PR #6, merged)
- [x] Connection layer: `KRPCConnection` — handshake v3, id-matched
  request/response, `StreamUpdate`, `Disconnect` (PR #7, merged)
- [x] `DataBuffer.append(value:)` + unit tests (commit 6df3d68)

## Current state

- `MainWindowController` wires the UI to `KRPCStreamController`, which owns
  the `KRPCConnection` and `DataBuffer`. The legacy `TCPClient` text path
  (`TCPClientDelegate` conformance and the `DataBuffer.append(parsedFrom:)`
  call) is gone from the app.
- v1 hardcodes one stream: `SpaceCenter.get_Funds` (double). The UI still
  shows one generic double series (single "Value" column, single line chart) —
  no stream-selection UI yet.
- `DataBuffer.append(parsedFrom:)` and its tests are dead code in the app
  (§7 decides whether to keep or remove them).
- `KRPCCodec` implements scalar types only; `PROCEDURE_CALL`, `STRUCT`,
  `TUPLE`, `LIST`, `SET`, `DICTIONARY` throw `unsupportedType`.

## Add tests for DataBuffer

- [x] Add unit tests for the new `DataBuffer.append(value:)` method in
  `DataBufferTests.swift` — single-value append, trimming at capacity, and
  interleaving with `append(parsedFrom:)` chunks. Six tests, committed in
  6df3d68.

## 1. Decide what to stream (blocking design decision)

- [x] **Chosen: option (a)** — hardcode one stream for v1. Target:
  `SpaceCenter.get_Funds` (returns double, service-level, no arguments needed).
- [ ] Options considered but deferred:
  - b) a text field where the user types the service/procedure to stream
  - c) catalog browsing via `KRPC.GetServices` (largest; probably a later PR)
- The current UI can only display one numeric series, so multi-stream UI is
  out of scope for this wiring PR unless option (c) is chosen.

## 2. Swap the transport in `MainWindowController`

- [x] Replace `tcpClient: TCPClient?` with `streamController:
  KRPCStreamController` (which wraps `KRPCConnection`); drop the
  `TCPClientDelegate` conformance — the text delegate path goes away entirely.
- [x] `connectButtonClicked`: validate host/port as today, then
  `streamController.connect(host:port:)`.
- [x] `updateButtonStates()`: key enable/disable off `streamController.connection`
  and buffer state.
- [x] `disconnectButtonClicked`: `streamController.disconnect()` — nils the
  connection immediately; no delegate callbacks follow a local disconnect.

## 3. Implement `KRPCConnectionDelegate`

All implemented in `KRPCStreamController` (`Houston/KRPCStreamController.swift`).

- [x] `krpcConnectionDidEstablish` → send the `AddStream` call (step 4) and
  fire `onConnected` (which shows the "Connected" alert).
- [x] `krpcConnection(_:didReceiveStreamUpdate:)` → match `StreamResult` ids
  against the stream id, decode the value (step 5), append to `DataBuffer`,
  and fire `onDataUpdated` (which reloads the table + chart and scrolls to the
  latest row).
- [x] `krpcConnection(_:didReceiveResponse:id:results:error:)` → match the
  `AddStream` request id; surface top-level and per-result errors as alerts
  and tear the connection down on failure.
- [x] `krpcConnectionDidDisconnect`, `didReceiveServerDisconnect` (reason +
  message), `didFailWithError` → reset state and fire `onDisconnected` with
  the reason/message detail.
- [x] Every UI callback fires inside `DispatchQueue.main.async` — delegate
  callbacks arrive on a background queue.

## 4. Subscribe via `KRPC.AddStream`

- [x] After the handshake, call `connection.call(service: "KRPC", procedure:
  "AddStream", arguments: [...])`.
- [x] The argument is a `ProcedureCall`: per the krpc.proto comment, a
  `PROCEDURE_CALL`-typed value **is the serialized message itself**, so
  `Argument.value` is set to `Krpc_Schema_ProcedureCall().serializedData()`
  (no varint length prefix; `KRPCCodec` does not implement this type).
- [ ] Verify the exact `AddStream` signature/encoding against a real kRPC
  server (or extend `KRPCServerFixture` with AddStream handling) — the repo
  only pins the schema, not the catalog.
- [x] Record the returned stream id (uint64, decoded with `KRPCCodec` using a
  `.uint64` type) and ignore `StreamResult`s with any other id.

## 5. Decode stream values into the buffer

- [x] Decode each `StreamResult.result.value` with `KRPCCodec` using the
  procedure's `Type` (v1: `.double` for `SpaceCenter.get_Funds`).
- [x] Handle `result.is_null` (skip silently) and `result.error` (alert once
  per distinct message).
- [x] Feed decoded doubles through `DataBuffer.append(value:)` (capacity
  trimming already handled); non-double result types are skipped for v1.

## 6. Tests

- [x] Extract the stream-handling logic out of the `NSWindowController` into
  `KRPCStreamController` — owns the `DataBuffer`, connection state, and
  delegate callbacks; `MainWindowController` just wires UI to it.
- [x] Happy path: handshake → `AddStream` sent with the right
  `ProcedureCall` argument → stream id returned → `StreamUpdate` values land
  in the buffer (assert encoded doubles round-trip) —
  `HoustonTests/KRPCStreamControllerTests.swift`, covering a full
  connect → AddStream → StreamUpdate flow against `KRPCServerFixture`,
  including a non-matching stream id that must be ignored.
- [ ] Error paths:
  - [x] `AddStream` error response —
    `testAddStreamErrorResponseAlertsAndTearsDownConnection`: the top-level
    error surfaces via `onError` with the server's description, teardown is a
    local disconnect (no `onDisconnected`), and the buffer stays empty.
  - [x] null/errored stream results —
    `testNullAndMissingStreamResultsAreSkippedSilently` (null and
    `hasResult`-absent frames are skipped silently and do not stop a later
    valid value; quiet window is a regression guard that skipped results
    never alert) and `testErroredStreamResultsAlertOncePerDistinctMessage`
    (each distinct error alerts once via `onError`, duplicates suppressed,
    exception-only errors fall back to the exception name, connection stays
    up). Both mutation-checked: making null results alert fails the
    quiet-window assertion; removing the dedup gate fails the equality
    assertion (the duplicate shows up in `surfacedErrors`).
  - [ ] server `Disconnect`
- [ ] Connection failure: fixture rejects the handshake (bad status or
  protocol version) and a nothing-listening port — `onDisconnected` fires
  with the error detail (`didFailWithError` / unexpected-close paths in
  `KRPCStreamController`), no further callbacks land, and the buffer stays
  empty.
- [x] **Verify the quiet-window assertions are not vacuous** — done by mutation
  (A/B, same injection both ways): with the `waitForExpectations` fix the test
  *fails* on `XCTAssertNil(disconnectedDetail)` ("injected during quiet
  window"), while `main`'s blocking `DispatchSemaphore` version *passes* with
  the same injection — the queued callback sits behind the blocked main thread
  and the assertions never see it. So the fix is load-bearing, and the old
  version was blind. Two caveats from running it:
  - The injection was synthetic (it set `disconnectedDetail` directly). A real
    stray `StreamUpdate` could not reach those assertions anyway: after a failed
    `AddStream`, `failAddStream` nils `_streamID` and disconnects, so the
    `guard let streamID` in `krpcConnection(_:didReceiveStreamUpdate:)` drops
    the frame regardless of how the test waits.
  - Therefore the quiet window is a **regression guard**, not a stray-data
    detector — it catches someone making teardown fire `onDisconnected`, but it
    cannot detect stray telemetry. Keep that distinction in mind for the
    remaining "no further callbacks land" assertions below, which need the same
    mutation check and the same honest framing.
- [x] Reuse the fixture pattern from `KRPCConnectionTests.swift` —
  `KRPCServerFixture` / `ServerConnection` extracted into their own file
  (`HoustonTests/KRPCServerFixture.swift`). Lesson from PR #7: a fixture that
  closes after the handler returns races the client's terminal state — hold
  the socket open with a semaphore until the test signals (noted in the
  fixture's header comment).
- [x] Add new source files to `Houston.xcodeproj/project.pbxproj` —
  `KRPCStreamController.swift` (app target) and `KRPCServerFixture.swift`
  (test target).

## 7. Cleanup and docs

- [ ] Once the text path is gone, decide whether to keep
  `DataBuffer.append(parsedFrom:)` (and its `DataBufferTests` cases) or
  remove both — it is dead code in the app.
- [ ] Update `README.md`: values now arrive as kRPC telemetry, not parsed
  text.
- [ ] Confirm `xcodebuild build` and `xcodebuild test` pass locally before
  pushing (CI builds/tests on the `xcode-27` runner, Xcode 27.3).