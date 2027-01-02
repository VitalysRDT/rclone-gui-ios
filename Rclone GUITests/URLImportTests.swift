import Testing
import Foundation
@testable import Rclone_GUI

@Suite("Import from a URL")
struct URLImportTests {
    @Test func preservesSignedQueryAndDecodesOnlyTheFilename() throws {
        let link = "https://example.org/d/r%C3%A9sum%C3%A9%20v2.pdf?sig=x%2By%3D&x=1&x=2"
        #expect(URLImport.suggestedName(for: link) == "résumé v2.pdf")
        let request = try #require(URLImport(link: " \n" + link + "#unused", filename: "other.pdf"))
        #expect(request.source.absoluteString == link)
        #expect(request.filename == "other.pdf")
        #expect(URLImport.suggestedName(for: "https://example.org/") == "")
        #expect(URLImport.suggestedName(for: "https://example.org/dir/") == "")
        #expect(URLImport.suggestedName(for: "http://example.org/%2E%2E%2Fsecret") == "")
        #expect(URLImport(link: "https://example.org/?token=secret", filename: "download.zip") != nil)
    }

    @Test(arguments: ["file:///tmp/a", "https:///path", "https://u:p@host/x", "ftp://host/x",
                      "example.org/file", "http://host:65536", "https://example.org/\nnew"])
    func rejectsUnsafeLinks(_ link: String) {
        #expect(URLImport.parse(link) == nil)
    }

    @Test(arguments: ["", ".", "..", "  ", "dir/f", "../a", "a\\b", "test\r", "bad\u{0}name"])
    func rejectsUnsafeNames(_ name: String) {
        #expect(URLImport(link: "https://example.org/", filename: name) == nil)
    }

    @Test func typingACompleteLinkKeepsTheExtension() {
        let link = "https://example.org/input.txt?sig=sample"
        let suggestions = (0...link.count).map { URLImport.suggestedName(for: String(link.prefix($0))) }
        #expect(suggestions.last == "input.txt")
        #expect(suggestions.suffix(12).allSatisfy { $0 == "input.txt" })
    }

    @Test func hidesSensitivePayloads() {
        for method in ["bridge/copyurl", "bridge/pcloud-exchange", "config/create", "config/update"] {
            #expect(RcloneCore.isSensitiveRPC(method))
        }
        #expect(!URLImport.failureMessage("https://example.org/?secret").contains("secret"))
    }
}

@Suite("pCloud authorization")
struct PCloudAuthorizationTests {
    @Test func requestsCodeWithoutRedirect() throws {
        let config = try #require(BackendOverrides.oauthConfigs["pcloud"])
        let url = try #require(config.setupURL)
        let items = try #require(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
        #expect(url.host == "my.pcloud.com")
        #expect(items.first { $0.name == "response_type" }?.value == "code")
        #expect(!items.contains { $0.name == "redirect_uri" })
        #expect(config.tokenFieldName == "token")
    }

    @Test func routesCodeToSelectedRegion() async throws {
        for region in [PCloudRegion.us, .europe] {
            let token = try await region.token(for: " one-time-code\n") { code, host in
                #expect(code == "one-time-code")
                #expect(host == region.rawValue)
                return #"{"access_token":"test"}"#
            }
            #expect(token.contains("access_token"))
        }
    }

    @Test func acceptsDesktopTokenWithoutNetwork() async throws {
        let json = #"{"access_token":"demo","token_type":"bearer"}"#
        let token = try await PCloudRegion.europe.token(for: json) { _, _ in
            Issue.record("Unexpected token exchange")
            return ""
        }
        #expect(token == json)
        await #expect(throws: (any Error).self) {
            _ = try await PCloudRegion.us.token(for: "{}") { _, _ in "" }
        }
    }
}
