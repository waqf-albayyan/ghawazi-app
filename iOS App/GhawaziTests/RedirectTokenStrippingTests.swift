// Edge requests stay on the configured HTTPS origin after a redirect.
import XCTest
@testable import Ghawazi

final class RedirectTokenStrippingTests: XCTestCase {

    private func makeTask(from urlString: String) -> URLSessionTask {
        let session = URLSession(configuration: .ephemeral)
        return session.dataTask(with: URLRequest(url: URL(string: urlString)!))
    }

    private func redirect(to newURL: String, authenticated: Bool = true) -> URLRequest? {
        let originalURL = "https://api.fork.example.invalid/rag"
        let delegate = PinnedSessionDelegate()
        let task = makeTask(from: originalURL)
        var newReq = URLRequest(url: URL(string: newURL)!)
        if authenticated {
            newReq.setValue("Bearer synthetic-session", forHTTPHeaderField: "Authorization")
        }
        newReq.setValue("synthetic-client-key", forHTTPHeaderField: "apikey")
        newReq.setValue("session=abc", forHTTPHeaderField: "Cookie")
        let resp = HTTPURLResponse(url: URL(string: originalURL)!, statusCode: 302, httpVersion: nil, headerFields: nil)!
        var captured: URLRequest??
        let exp = expectation(description: "redirect handled")
        delegate.urlSession(URLSession(configuration: .ephemeral), task: task, willPerformHTTPRedirection: resp, newRequest: newReq) { result in
            captured = result
            exp.fulfill()
        }
        wait(for: [exp], timeout: 1)
        return captured ?? nil
    }

    func testOffHostRedirectIsRefused() {
        XCTAssertNil(redirect(to: "https://other.example.invalid/steal"))
        XCTAssertNil(redirect(to: "https://other.example.invalid/steal", authenticated: false))
    }

    func testSchemeDowngradeAndPortChangeAreRefused() {
        XCTAssertNil(redirect(to: "http://api.fork.example.invalid/rag"))
        XCTAssertNil(redirect(to: "https://api.fork.example.invalid:8443/rag"))
    }

    func testSameOriginRedirectKeepsAuthorization() {
        let result = redirect(to: "https://api.fork.example.invalid:443/rag/v2")
        XCTAssertEqual(result?.value(forHTTPHeaderField: "Authorization"), "Bearer synthetic-session")
    }
}
