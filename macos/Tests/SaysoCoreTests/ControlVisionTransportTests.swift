import AppKit
import Foundation
import Testing
@testable import SaysoCore

@Suite struct ControlVisionTransportTests {
    @Test func localFrameIsInlineAndDestinationIsLoopback() throws {
        let transport = try ControlModelTransport(model: .init(parsing: "ollama:fixture-vision"), apiKey: nil, cloudConsent: false)
        let png = Data([137, 80, 78, 71, 13, 10, 26, 10, 0])
        let request = try transport.request(system: "Fixture", prompt: "Fixture target", visionPNG: png)
        #expect(request.url?.host == "127.0.0.1")
        #expect(request.url?.port == 11434)
        #expect(transport.visionDestination.contains("ollama:fixture-vision @ http://127.0.0.1:11434/api/chat"))
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try #require(json["messages"] as? [[String: Any]])
        #expect(messages.last?["images"] as? [String] == [png.base64EncodedString()])
    }

    @Test func cloudVisionCannotUseFramePermissionInPlaceOfAXConsent() throws {
        let model = try ControlPlannerModel(parsing: "openai:fixture-vision")
        #expect(throws: ControlModelPlannerError.missingCloudConsent) {
            _ = try ControlModelTransport(model: model, apiKey: "fixture-key", cloudConsent: false)
        }
        let transport = try ControlModelTransport(model: model, apiKey: "fixture-key", cloudConsent: true)
        let request = try transport.request(
            system: "Fixture", prompt: "Fixture target", visionPNG: Data([137, 80, 78, 71, 13, 10, 26, 10, 0])
        )
        let body = try #require(request.httpBody)
        let json = try #require(JSONSerialization.jsonObject(with: body) as? [String: Any])
        let messages = try #require(json["messages"] as? [[String: Any]])
        let contents = try #require(messages.last?["content"] as? [[String: Any]])
        #expect(contents.map { $0["type"] as? String } == ["text", "image_url"])
    }
}

@MainActor
@Suite struct ControlVisionTransportTestsSendFixture {
    @Test func authorizedSyntheticFrameGetsOneCandidateWithoutNetwork() async throws {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.protocolClasses = [FixtureVisionProtocol.self]
        let planner = try ControlVisionPlanner(
            model: .init(parsing: "ollama:fixture-vision"), apiKey: nil, cloudConsent: false, configuration: configuration
        )
        let context = try #require(CGContext(
            data: nil, width: 16, height: 16, bitsPerComponent: 8, bytesPerRow: 16,
            space: CGColorSpaceCreateDeviceGray(), bitmapInfo: CGImageAlphaInfo.none.rawValue
        ))
        context.setFillColor(gray: 0.25, alpha: 1)
        context.fill(CGRect(x: 0, y: 0, width: 16, height: 16))
        let image = try #require(context.makeImage())
        var authorized = false
        let response = try planner.start(image: image, target: "Fixture control") { authorized = true }
        #expect(authorized)
        #expect(try await response.value == "click 5 6")
    }
}

private final class FixtureVisionProtocol: URLProtocol, @unchecked Sendable {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, url.absoluteString == "http://127.0.0.1:11434/api/chat",
              request.httpMethod == "POST",
              let response = HTTPURLResponse(
                url: url, statusCode: 200, httpVersion: nil, headerFields: ["Content-Type": "application/x-ndjson"]
              ) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: Data("""
        {"done":false,"message":{"content":"click 5 6"}}
        {"done":true,"done_reason":"stop","message":{"content":""}}

        """.utf8))
        client?.urlProtocolDidFinishLoading(self)
    }

    override func stopLoading() {}
}
