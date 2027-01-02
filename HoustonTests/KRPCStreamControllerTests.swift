import XCTest
@testable import Houston

final class KRPCStreamControllerTests: XCTestCase {

    // MARK: - Happy path

    func testHandshakeAddStreamAndStreamUpdateLandInBuffer() throws {
        let server = try KRPCServerFixture()
        defer { server.stop() }

        let streamID: UInt64 = 42
        let expectedValue: Double = 1234.5

        let connected = expectation(description: "controller connected")
        let dataUpdated = expectation(description: "buffer updated")
        let holdOpen = DispatchSemaphore(value: 0)

        let controller = KRPCStreamController()
        controller.onConnected = { connected.fulfill() }
        controller.onDataUpdated = { dataUpdated.fulfill() }

        server.start { connection in
            // 1. Handshake: read the ConnectionRequest and respond OK.
            let handshakeFrame = try connection.readFrame()
            var handshake = Krpc_Schema_Message()
            try handshake.merge(serializedData: handshakeFrame)
            guard case .connectionRequest(let request) = handshake.content else {
                XCTFail("expected a connection request")
                return
            }
            XCTAssertEqual(request.clientName, "Houston")
            XCTAssertEqual(request.protocolVersion, KRPCConnection.protocolVersion)
            try connection.sendFrame(krpcHandshakeResponse())

            // 2. AddStream: the controller must subscribe to SpaceCenter.get_Funds.
            let requestFrame = try connection.readFrame()
            var requestMessage = Krpc_Schema_Message()
            try requestMessage.merge(serializedData: requestFrame)
            guard case .request(let request) = requestMessage.content else {
                XCTFail("expected a request")
                return
            }
            XCTAssertEqual(request.id, 1)
            let call = request.calls.first
            XCTAssertEqual(call?.service, "KRPC")
            XCTAssertEqual(call?.procedure, "AddStream")
            guard let argument = call?.arguments.first else {
                XCTFail("expected an AddStream argument")
                return
            }
            XCTAssertEqual(argument.position, 0)
            // A PROCEDURE_CALL argument is the serialized ProcedureCall itself.
            var procedureCall = Krpc_Schema_ProcedureCall()
            try procedureCall.merge(serializedData: argument.value)
            XCTAssertEqual(procedureCall.service, "SpaceCenter")
            XCTAssertEqual(procedureCall.procedure, "get_Funds")
            XCTAssertEqual(procedureCall.arguments.count, 0)

            // 3. Respond to AddStream with a uint64 stream id.
            var idResult = Krpc_Schema_ProcedureResult()
            idResult.value = try KRPCCodec.encode(.uint64(streamID), type: Self.uint64Type)
            try connection.sendFrame(krpcResponse(id: 1, results: [idResult]))

            // 4. Stream update carrying a double for our stream, plus one for
            // another stream that must be ignored.
            var streamResult = Krpc_Schema_StreamResult()
            streamResult.id = streamID
            var value = Krpc_Schema_ProcedureResult()
            value.value = try KRPCCodec.encode(.double(expectedValue), type: Self.doubleType)
            streamResult.result = value

            var otherStreamResult = Krpc_Schema_StreamResult()
            otherStreamResult.id = streamID + 1
            var otherValue = Krpc_Schema_ProcedureResult()
            otherValue.value = try KRPCCodec.encode(.double(expectedValue + 1),
                                                    type: Self.doubleType)
            otherStreamResult.result = otherValue

            // The non-matching result comes first so the test also proves the
            // buffer only holds the subscribed stream's value.
            try connection.sendFrame(krpcStreamUpdate([otherStreamResult, streamResult]))

            // Keep the socket open until the test has read the buffer, so the
            // fixture's close-after-handler doesn't race the assertions.
            _ = holdOpen.wait(timeout: .now() + 20)
        }

        controller.connect(host: "127.0.0.1", port: Int(server.port))
        waitForExpectations(timeout: 10.0)

        // The double round-trips exactly through the codec.
        XCTAssertEqual(controller.dataBuffer.values, [expectedValue])
        holdOpen.signal()
        controller.disconnect()
    }

    // MARK: - Error paths

    func testAddStreamErrorResponseAlertsAndTearsDownConnection() throws {
        let server = try KRPCServerFixture()
        defer { server.stop() }

        let connected = expectation(description: "controller connected")
        let errorAlerted = expectation(description: "AddStream error surfaced")
        let holdOpen = DispatchSemaphore(value: 0)

        // Callbacks fire on the main queue; the test reads these after
        // waitForExpectations, which drains the main queue.
        var surfacedErrors: [String] = []
        var disconnectedDetail: String?

        let controller = KRPCStreamController()
        controller.onConnected = { connected.fulfill() }
        controller.onError = { message in
            surfacedErrors.append(message)
            errorAlerted.fulfill()
        }
        controller.onDisconnected = { detail in disconnectedDetail = detail }

        server.start { connection in
            // 1. Handshake succeeds so the controller proceeds to AddStream.
            let handshakeFrame = try connection.readFrame()
            var handshake = Krpc_Schema_Message()
            try handshake.merge(serializedData: handshakeFrame)
            guard case .connectionRequest = handshake.content else {
                XCTFail("expected a connection request")
                return
            }
            try connection.sendFrame(krpcHandshakeResponse())

            // 2. The controller must send the AddStream request before the
            // error response lands.
            let requestFrame = try connection.readFrame()
            var requestMessage = Krpc_Schema_Message()
            try requestMessage.merge(serializedData: requestFrame)
            guard case .request(let request) = requestMessage.content else {
                XCTFail("expected a request")
                return
            }
            XCTAssertEqual(request.id, 1)
            XCTAssertEqual(request.calls.first?.service, "KRPC")
            XCTAssertEqual(request.calls.first?.procedure, "AddStream")

            // 3. Reject AddStream with a top-level error.
            var error = Krpc_Schema_Error()
            error.service = "KRPC"
            error.exception = "InvalidArguments"
            error.description_p = "AddStream expects a ProcedureCall argument"
            try connection.sendFrame(krpcResponse(id: 1, results: [], error: error))

            // Keep the socket open until the test has made its assertions, so
            // the fixture's close-after-handler doesn't race the client's
            // terminal state.
            _ = holdOpen.wait(timeout: .now() + 20)
        }

        controller.connect(host: "127.0.0.1", port: Int(server.port))
        waitForExpectations(timeout: 10.0)

        // The server's error description is surfaced through onError.
        XCTAssertEqual(surfacedErrors,
                       ["Failed to add stream: AddStream expects a ProcedureCall argument"])

        // A quiet window proves nothing else lands: the teardown after the
        // failed AddStream is a local disconnect, so no disconnect callback
        // follows and no stream data ever arrives. Waiting on an expectation
        // instead of blocking the main thread on a semaphore keeps the main
        // run loop draining the main queue, so a callback dispatched during
        // the window would actually run before the assertions below.
        let quietElapsed = expectation(description: "quiet window elapsed")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { quietElapsed.fulfill() }
        waitForExpectations(timeout: 2.0)

        XCTAssertNil(disconnectedDetail)
        XCTAssertNil(controller.connection)
        XCTAssertTrue(controller.dataBuffer.values.isEmpty)

        holdOpen.signal()
    }

    func testNullAndMissingStreamResultsAreSkippedSilently() throws {
        let server = try KRPCServerFixture()
        defer { server.stop() }

        let streamID: UInt64 = 42
        let expectedValue: Double = 1234.5

        let connected = expectation(description: "controller connected")
        let dataUpdated = expectation(description: "buffer updated")
        let holdOpen = DispatchSemaphore(value: 0)

        // Callbacks fire on the main queue; the test reads these after
        // waitForExpectations, which drains the main queue.
        var surfacedErrors: [String] = []

        let controller = KRPCStreamController()
        controller.onConnected = { connected.fulfill() }
        controller.onDataUpdated = { dataUpdated.fulfill() }
        controller.onError = { message in surfacedErrors.append(message) }

        server.start { connection in
            // 1. Handshake succeeds so the controller proceeds to AddStream.
            let handshakeFrame = try connection.readFrame()
            var handshake = Krpc_Schema_Message()
            try handshake.merge(serializedData: handshakeFrame)
            guard case .connectionRequest = handshake.content else {
                XCTFail("expected a connection request")
                return
            }
            try connection.sendFrame(krpcHandshakeResponse())

            // 2. The controller sends AddStream; respond with a stream id.
            let requestFrame = try connection.readFrame()
            var requestMessage = Krpc_Schema_Message()
            try requestMessage.merge(serializedData: requestFrame)
            guard case .request(let request) = requestMessage.content else {
                XCTFail("expected a request")
                return
            }
            XCTAssertEqual(request.id, 1)
            XCTAssertEqual(request.calls.first?.service, "KRPC")
            XCTAssertEqual(request.calls.first?.procedure, "AddStream")
            var idResult = Krpc_Schema_ProcedureResult()
            idResult.value = try KRPCCodec.encode(.uint64(streamID), type: Self.uint64Type)
            try connection.sendFrame(krpcResponse(id: 1, results: [idResult]))

            // 3. One update carrying, in order: a null result for the
            // subscribed stream, a result with no `result` field at all, and
            // a valid double. The first two must be skipped silently and must
            // not stop the valid value from landing.
            var nullValue = Krpc_Schema_ProcedureResult()
            nullValue.isNull = true
            var nullStreamResult = Krpc_Schema_StreamResult()
            nullStreamResult.id = streamID
            nullStreamResult.result = nullValue

            var missingStreamResult = Krpc_Schema_StreamResult()
            missingStreamResult.id = streamID
            // No `result` set: hasResult is false.

            var value = Krpc_Schema_ProcedureResult()
            value.value = try KRPCCodec.encode(.double(expectedValue), type: Self.doubleType)
            var streamResult = Krpc_Schema_StreamResult()
            streamResult.id = streamID
            streamResult.result = value

            try connection.sendFrame(krpcStreamUpdate([nullStreamResult,
                                                       missingStreamResult,
                                                       streamResult]))

            // Keep the socket open until the test has made its assertions, so
            // the fixture's close-after-handler doesn't race the client's
            // terminal state.
            _ = holdOpen.wait(timeout: .now() + 20)
        }

        controller.connect(host: "127.0.0.1", port: Int(server.port))
        waitForExpectations(timeout: 10.0)

        // The null and missing results are skipped; the valid value lands.
        XCTAssertEqual(controller.dataBuffer.values, [expectedValue])

        // Quiet window: skipped results must never alert. Like the
        // AddStream error-path window, this is a regression guard — it
        // catches someone turning a skipped result into an error alert —
        // rather than a proof that nothing can ever arrive late.
        let quietElapsed = expectation(description: "quiet window elapsed")
        DispatchQueue.global().asyncAfter(deadline: .now() + 0.5) { quietElapsed.fulfill() }
        waitForExpectations(timeout: 2.0)

        XCTAssertTrue(surfacedErrors.isEmpty)
        XCTAssertNotNil(controller.connection)

        holdOpen.signal()
        controller.disconnect()
    }

    func testErroredStreamResultsAlertOncePerDistinctMessage() throws {
        let server = try KRPCServerFixture()
        defer { server.stop() }

        let streamID: UInt64 = 42
        let expectedValue: Double = 1234.5
        let errorA = "Stream error: Object reference is null"
        let errorB = "Stream error: TimeoutError"

        let connected = expectation(description: "controller connected")
        let errorsAlerted = expectation(description: "distinct stream errors surfaced")
        let holdOpen = DispatchSemaphore(value: 0)

        // Callbacks fire on the main queue; the test reads these after
        // waitForExpectations, which drains the main queue.
        var surfacedErrors: [String] = []

        let controller = KRPCStreamController()
        controller.onConnected = { connected.fulfill() }
        controller.onError = { message in
            surfacedErrors.append(message)
            // Fulfill once both distinct messages have surfaced — error B is
            // the last main-queue dispatch — so the assertions below see
            // every alert, even if deduplication regressed.
            if surfacedErrors.contains(errorA) && surfacedErrors.contains(errorB) {
                errorsAlerted.fulfill()
            }
        }

        server.start { connection in
            // 1. Handshake succeeds so the controller proceeds to AddStream.
            let handshakeFrame = try connection.readFrame()
            var handshake = Krpc_Schema_Message()
            try handshake.merge(serializedData: handshakeFrame)
            guard case .connectionRequest = handshake.content else {
                XCTFail("expected a connection request")
                return
            }
            try connection.sendFrame(krpcHandshakeResponse())

            // 2. The controller sends AddStream; respond with a stream id.
            let requestFrame = try connection.readFrame()
            var requestMessage = Krpc_Schema_Message()
            try requestMessage.merge(serializedData: requestFrame)
            guard case .request(let request) = requestMessage.content else {
                XCTFail("expected a request")
                return
            }
            XCTAssertEqual(request.id, 1)
            XCTAssertEqual(request.calls.first?.service, "KRPC")
            XCTAssertEqual(request.calls.first?.procedure, "AddStream")
            var idResult = Krpc_Schema_ProcedureResult()
            idResult.value = try KRPCCodec.encode(.uint64(streamID), type: Self.uint64Type)
            try connection.sendFrame(krpcResponse(id: 1, results: [idResult]))

            // 3. First update: an errored result, a duplicate of the same
            // error, and a valid double. The duplicate must not alert twice,
            // and the valid value must still land.
            var error = Krpc_Schema_Error()
            error.service = "SpaceCenter"
            error.exception = "KRPCException"
            error.description_p = "Object reference is null"

            var erroredValue = Krpc_Schema_ProcedureResult()
            erroredValue.error = error
            var erroredStreamResult = Krpc_Schema_StreamResult()
            erroredStreamResult.id = streamID
            erroredStreamResult.result = erroredValue

            var duplicateErrorValue = Krpc_Schema_ProcedureResult()
            duplicateErrorValue.error = error
            var duplicateStreamResult = Krpc_Schema_StreamResult()
            duplicateStreamResult.id = streamID
            duplicateStreamResult.result = duplicateErrorValue

            var value = Krpc_Schema_ProcedureResult()
            value.value = try KRPCCodec.encode(.double(expectedValue), type: Self.doubleType)
            var streamResult = Krpc_Schema_StreamResult()
            streamResult.id = streamID
            streamResult.result = value

            try connection.sendFrame(krpcStreamUpdate([erroredStreamResult,
                                                       duplicateStreamResult,
                                                       streamResult]))

            // 4. Second update: a distinct error carrying only an exception
            // name (no description), which must alert via the exception
            // fallback.
            var timeoutError = Krpc_Schema_Error()
            timeoutError.service = "SpaceCenter"
            timeoutError.exception = "TimeoutError"
            var timeoutValue = Krpc_Schema_ProcedureResult()
            timeoutValue.error = timeoutError
            var timeoutStreamResult = Krpc_Schema_StreamResult()
            timeoutStreamResult.id = streamID
            timeoutStreamResult.result = timeoutValue
            try connection.sendFrame(krpcStreamUpdate([timeoutStreamResult]))

            // Keep the socket open until the test has made its assertions, so
            // the fixture's close-after-handler doesn't race the client's
            // terminal state.
            _ = holdOpen.wait(timeout: .now() + 20)
        }

        controller.connect(host: "127.0.0.1", port: Int(server.port))
        waitForExpectations(timeout: 10.0)

        // Each distinct message alerts once, in arrival order; the duplicate
        // is suppressed and the exception-only error falls back to the
        // exception name.
        XCTAssertEqual(surfacedErrors, [errorA, errorB])

        // Stream errors don't tear the connection down, and the valid value
        // still lands in the buffer.
        XCTAssertNotNil(controller.connection)
        XCTAssertEqual(controller.dataBuffer.values, [expectedValue])

        holdOpen.signal()
        controller.disconnect()
    }

    // MARK: - Helpers

    private static let uint64Type: Krpc_Schema_Type = {
        var type = Krpc_Schema_Type()
        type.code = .uint64
        return type
    }()

    private static let doubleType: Krpc_Schema_Type = {
        var type = Krpc_Schema_Type()
        type.code = .double
        return type
    }()
}