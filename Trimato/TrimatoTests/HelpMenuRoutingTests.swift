import Foundation
import Testing
@testable import Trimato

@MainActor
struct HelpMenuRoutingTests {
    @Test func contentsRegistersTheInstalledApplicationBeforeLookingUpItsAnchor() throws {
        let bookName = try #require(Bundle.main.object(forInfoDictionaryKey: "CFBundleHelpBookName") as? String)
        var calls: [String] = []
        let message = TrimatoHelp.openContents(registerBook: { url in
            #expect(url == Bundle.main.bundleURL)
            calls.append("register")
            return 0
        }, lookupAnchor: { book, anchor in
            #expect(book == bookName)
            #expect(anchor == "trimato-help-contents")
            #expect(calls == ["register"])
            calls.append("lookup")
            return 0
        })
        #expect(message == nil)
        #expect(calls == ["register", "lookup"])
    }

    @Test func registrationFailureDoesNotAttemptNavigation() {
        var lookedUp = false
        let message = TrimatoHelp.openContents(registerBook: { _ in -50 }, lookupAnchor: { _, _ in
            lookedUp = true
            return 0
        })
        #expect(!lookedUp)
        #expect(message == "Trimato Help could not be registered (error -50). Close Help and try again.")
    }

    @Test func anchorRequestFailureIsReported() {
        let message = TrimatoHelp.openContents(registerBook: { _ in 0 }, lookupAnchor: { _, _ in -50 })
        #expect(message == "Trimato Help could not be opened (error -50). Close Help and try again.")
    }

    @Test func releaseBundleContainsMatchingContentsDestination() throws {
        let url = try #require(Bundle.main.url(forResource: "Trimato", withExtension: "help"))
        let book = try #require(Bundle(url: url))
        #expect(book.bundleIdentifier == Bundle.main.object(forInfoDictionaryKey: "CFBundleHelpBookName") as? String)
        let contents = try #require(book.url(forResource: "index", withExtension: "html"))
        let html = try String(contentsOf: contents, encoding: .utf8)
        #expect(html.contains("name=\"trimato-help-contents\""))
        let index = try #require(book.url(forResource: "Trimato", withExtension: "cshelpindex"))
        #expect(try Data(contentsOf: index).count > 0)
    }
}
