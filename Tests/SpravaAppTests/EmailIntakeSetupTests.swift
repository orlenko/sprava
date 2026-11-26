import Foundation
@testable import SpravaApp
import SpravaKit
import SwiftUI
import Testing

@MainActor @Suite(.serialized) struct EmailIntakeSetupTests {
    /// A runtime stand-in: records each request and answers by command.
    @MainActor final class Runtime {
        var requests: [JSONObject] = []
        var answers: [String: String] = [:]
        var client: RuntimeClient {
            RuntimeClient(answer: { [self] text in
                let request = try #require(JSONParser.parse(text).value.objectValue); requests.append(request)
                return answers[request["command"]?.stringValue ?? ""] ?? "{\"ok\":true,\"installed\":true,\"enabled\":false}"
            })
        }
        func last(_ command: String) -> JSONObject? { requests.last { $0["command"] == .str(command) } }
    }
    static let folder = URL(fileURLWithPath: "/invented/binder")
    static let fingerprint = String(repeating: "ab", count: 32)

    @Test func failedDraftsShowOnlyTheirBinderAndActionsUseItsCurrentRequest() async throws {
        let runtime = Runtime()
        let row = #"{"id":"one","state":"failed","subject":"Invented invoice","failure":"no drafts folder"}"#
        let ready = #"{"id":"two","state":"ready"}"#
        runtime.answers["imap_drafts"] = "{\"ok\":true,\"drafts\":[\(row),\(ready)]}"
        runtime.answers["imap_draft_retry"] = #"{"ok":true,"drafts":[{"id":"one","state":"ready"}]}"#
        runtime.answers["imap_draft_discard"] = #"{"ok":true,"drafts":[]}"#
        let model = FailedEmailDrafts(client: runtime.client)
        await model.reload(Self.folder)
        let draft = try #require(model.drafts.first)
        #expect(model.drafts.count == 1 && draft.label == "Invented invoice" && draft.reason == "no drafts folder")
        await model.apply(.retry, draft: draft, folder: Self.folder)
        #expect(model.drafts.isEmpty && runtime.last("imap_draft_retry")?["if_failed"] == .bool(true))
        await model.reload(Self.folder)
        let elsewhere = URL(fileURLWithPath: "/invented/elsewhere")
        await model.apply(.discard, draft: draft, folder: elsewhere)
        #expect(runtime.last("imap_draft_discard") == nil)
        await model.apply(.discard, draft: draft, folder: Self.folder)
        #expect(runtime.last("imap_draft_discard")?["id"] == .str("one") && model.drafts.isEmpty)
    }

    @Test func historyNamesTheFieldsSpravaCompared() {
        let value = JSONValue.obj([("id", .str("invented")), ("subject", .str("Greenhouse")),
                                   ("status", .str("matched")), ("differences", .array([]))])
        let row = BinderHistoryList<EmptyView>.row(value)
        #expect(row?.line == "Recipient addresses, subject, body text and attachment contents match the approved draft.")
    }

    @Test func theThreeStepsUnlockInOrderAndOnlyTheConnectionCarriesThePasswordAfterThePersonConfirms() async throws {
        let runtime = Runtime(); var authenticated = false
        runtime.answers["imap_probe"] = "{\"ok\":true,\"result\":\"ok\",\"host\":\"mail.example.invalid\",\"security\":\"tls\",\"port\":993,\"loopback\":false,\"attempts\":[]}"
        runtime.answers["imap_folders"] = "{\"ok\":true,\"folders\":[\"INBOX\",\"Labels/Workshop\"]}"
        runtime.answers["imap_configure"] = "{\"ok\":true,\"installed\":true,\"enabled\":true,\"host\":\"mail.example.invalid\",\"port\":993,\"security\":\"tls\",\"user\":\"member@example.invalid\",\"mailbox\":\"Labels/Workshop\"}"
        let model = EmailIntakeModel(client: runtime.client, authenticate: { authenticated = true })
        await model.show(Self.folder)
        #expect(!model.serverReady && !model.canSignIn && !model.canConnect)
        model.host = " Mail.Example.invalid "
        await model.check()
        #expect(runtime.last("imap_probe")?["host"] == .str("mail.example.invalid"))
        #expect(runtime.last("imap_probe")?["port"] == nil) // The likely ports, not a guess of the person's.
        #expect(model.serverReady); #expect(model.serverMessage == "SSL/TLS on port 993 answers.")
        model.user = "member@example.invalid"; model.password = "invented-password"
        await model.signIn()
        #expect(runtime.last("imap_folders")?["password"] == .str("invented-password"))
        #expect(model.folders == ["INBOX", "Labels/Workshop"]); #expect(!model.canConnect)
        model.mailbox = "Labels/Workshop"; model.sender = "coordinator@example.invalid"
        await model.connect()
        #expect(authenticated)
        let saved = try #require(runtime.last("imap_configure"))
        #expect(saved["binder"] == .str(Self.folder.path)); #expect(saved["mailbox"] == .str("Labels/Workshop"))
        #expect(saved["password"] == .str("invented-password")); #expect(saved["sender"] == .str("coordinator@example.invalid"))
        #expect(saved["pin"] == nil)
        #expect(model.password.isEmpty); #expect(model.status.enabled); #expect(!model.settingUp)
    }

    @Test func aBridgeCertificateMustBeTrustedBeforeSignInAndIsThenPinned() async throws {
        let runtime = Runtime()
        runtime.answers["imap_probe"] = "{\"ok\":true,\"result\":\"untrusted\",\"host\":\"127.0.0.1\",\"security\":\"starttls\",\"port\":1143,\"fingerprint\":\"\(Self.fingerprint)\",\"loopback\":true,\"attempts\":[]}"
        runtime.answers["imap_folders"] = "{\"ok\":true,\"folders\":[\"INBOX\"]}"
        let model = EmailIntakeModel(client: runtime.client, authenticate: {})
        await model.show(Self.folder)
        model.host = "127.0.0.1"
        await model.check()
        #expect(model.security == .starttls); #expect(model.port == "1143")
        model.user = "member@example.invalid"; model.password = "invented-bridge-password"
        #expect(!model.serverReady); #expect(!model.canSignIn)
        model.trust()
        #expect(model.canSignIn)
        await model.signIn()
        #expect(runtime.last("imap_folders")?["pin"] == .str(Self.fingerprint))
        // Changing the port is a different server: the trust and the folders go with the old one.
        model.choosePort("1144")
        #expect(!model.trusted); #expect(model.folders == nil); #expect(!model.serverReady)
        await model.check()
        #expect(runtime.last("imap_probe")?["port"] == .int(1144)); #expect(runtime.last("imap_probe")?["security"] == .str("starttls"))
    }

    @Test func aRemoteServerWithAnUntrustedCertificateCannotBeTrusted() async {
        let runtime = Runtime()
        runtime.answers["imap_probe"] = "{\"ok\":true,\"result\":\"untrusted\",\"host\":\"mail.example.invalid\",\"security\":\"tls\",\"port\":993,\"fingerprint\":\"\(Self.fingerprint)\",\"loopback\":false,\"attempts\":[]}"
        let model = EmailIntakeModel(client: runtime.client, authenticate: {})
        await model.show(Self.folder)
        model.host = "mail.example.invalid"
        await model.check()
        model.trust()
        #expect(!model.trusted); #expect(!model.serverReady)
    }

    @Test func periodicStatusKeepsUnsubmittedAnswersAndSwitchingBindersDropsThem() async {
        let runtime = Runtime()
        runtime.answers["imap_status"] = "{\"ok\":true,\"installed\":true,\"enabled\":false}"
        let model = EmailIntakeModel(client: runtime.client, authenticate: {})
        await model.show(URL(fileURLWithPath: "/invented/one"))
        model.host = "mail.example.invalid"; model.user = "first@example.invalid"; model.password = "invented"
        await model.show(URL(fileURLWithPath: "/invented/one"))
        #expect(model.host == "mail.example.invalid"); #expect(model.password == "invented")
        await model.show(URL(fileURLWithPath: "/invented/two"))
        #expect(model.host.isEmpty); #expect(model.user.isEmpty); #expect(model.password.isEmpty)
    }

    @Test func aConnectionThatLostItsPasswordResumesWithIt() async throws {
        let runtime = Runtime()
        let saved = "\"host\":\"127.0.0.1\",\"port\":1143,\"security\":\"starttls\",\"pin\":\"\(Self.fingerprint)\",\"user\":\"member@example.invalid\",\"mailbox\":\"Labels/Workshop\""
        runtime.answers["imap_status"] = "{\"ok\":true,\"installed\":true,\"enabled\":true,\"needs_password\":true,\(saved)}"
        runtime.answers["imap_password"] = "{\"ok\":true,\"installed\":true,\"enabled\":true,\"needs_password\":false,\"running\":true,\(saved)}"
        let model = EmailIntakeModel(client: runtime.client, authenticate: {})
        await model.show(Self.folder)
        #expect(model.status.needsPassword); #expect(!model.settingUp)
        model.password = "invented-bridge-password"
        await model.resume()
        #expect(runtime.last("imap_password")?["password"] == .str("invented-bridge-password"))
        #expect(model.password.isEmpty); #expect(!model.status.needsPassword)
        // Changing it starts from the saved answers, the pinned certificate still trusted.
        model.beginChange()
        #expect(model.host == "127.0.0.1"); #expect(model.trusted); #expect(model.serverReady); #expect(model.savedPasswordApplies)
    }

    @Test func otherAddressesAreTypedInOneFieldAndSentAsAList() async throws {
        #expect(EmailIntakeModel.addresses(" me@example.invalid,\nother@example.com ; \n\n") == ["me@example.invalid", "other@example.com"])
        #expect(EmailIntakeModel.addresses("  ").isEmpty)
        // A space alone separates them too: both are kept, none is lost.
        #expect(EmailIntakeModel.addresses("first@example.com second@example.com") == ["first@example.com", "second@example.com"])
        let runtime = Runtime()
        let saved = "\"host\":\"mail.example.invalid\",\"port\":993,\"security\":\"tls\",\"user\":\"member@example.invalid\",\"mailbox\":\"Sent\""
        runtime.answers["imap_status"] = "{\"ok\":true,\"installed\":true,\"enabled\":true,\(saved),\"own_addresses\":[\"me@example.invalid\",\"other@example.com\"]}"
        runtime.answers["imap_folders"] = "{\"ok\":true,\"folders\":[\"Sent\"]}"
        runtime.answers["imap_configure"] = runtime.answers["imap_status"]
        let model = EmailIntakeModel(client: runtime.client, authenticate: {})
        await model.show(Self.folder)
        model.beginChange()
        #expect(model.otherAddresses == "me@example.invalid, other@example.com")
        model.otherAddresses = "me@example.invalid\nthird@example.org"
        await model.signIn()
        await model.connect()
        #expect(runtime.last("imap_configure")?["own_addresses"] == .array([.str("me@example.invalid"), .str("third@example.org")]))
    }

    /// The Drafts folder is chosen from the account's folders, kept across a change, and dropped when the account no
    /// longer lists it (issue #623).
    @Test func theDraftsFolderIsChosenFromTheListAndSentWithTheConnection() async throws {
        let runtime = Runtime()
        let saved = "\"host\":\"mail.example.invalid\",\"port\":993,\"security\":\"tls\",\"user\":\"member@example.invalid\",\"mailbox\":\"INBOX\""
        runtime.answers["imap_status"] = "{\"ok\":true,\"installed\":true,\"enabled\":true,\(saved),\"drafts_folder\":\"Brouillons\",\"sent_folder\":\"Posted\"}"
        runtime.answers["imap_folders"] = "{\"ok\":true,\"folders\":[\"INBOX\",\"Brouillons\",\"Archive/Drafts\",\"Posted\"]}"
        runtime.answers["imap_configure"] = runtime.answers["imap_status"]
        let model = EmailIntakeModel(client: runtime.client, authenticate: {})
        await model.show(Self.folder)
        #expect(model.status.draftsFolder == "Brouillons")
        model.beginChange()
        #expect(model.draftsFolder == "Brouillons" && model.sentFolder == "Posted")
        await model.signIn()
        await model.connect()
        #expect(runtime.last("imap_configure")?["drafts_folder"] == .str("Brouillons"))
        #expect(runtime.last("imap_configure")?["sent_folder"] == .str("Posted"))
        model.beginChange()
        model.draftsFolder = "Archive/Drafts"
        await model.signIn()
        await model.connect()
        #expect(runtime.last("imap_configure")?["drafts_folder"] == .str("Archive/Drafts"))
        // Back to the folder the server marks: signing in again keeps that choice, even with the saved folder listed.
        model.beginChange()
        model.draftsFolder = nil
        model.sentFolder = nil
        await model.signIn()
        #expect(model.draftsFolder == nil)
        await model.connect()
        #expect(runtime.last("imap_configure")?["drafts_folder"] == .null)
        #expect(runtime.last("imap_configure")?["sent_folder"] == .null)
    }

    @Test func serverMarkedSentSupersedesAManualFallbackAndIsNeverSavedAsOne() async throws {
        let runtime = Runtime()
        let saved = "\"host\":\"mail.example.invalid\",\"port\":993,\"security\":\"tls\",\"user\":\"member@example.invalid\",\"mailbox\":\"INBOX\""
        runtime.answers["imap_status"] = "{\"ok\":true,\"installed\":true,\"enabled\":true,\(saved),\"sent_folder\":\"Old\"}"
        runtime.answers["imap_folders"] = #"{"ok":true,"folders":["INBOX","Old","Enviados"],"marked_sent":"Enviados"}"#
        runtime.answers["imap_configure"] = runtime.answers["imap_status"]
        let model = EmailIntakeModel(client: runtime.client, authenticate: {})
        await model.show(Self.folder)
        model.beginChange()
        await model.signIn()
        #expect(model.markedSent == "Enviados")
        #expect(model.sentFolder == nil)
        await model.connect()
        #expect(runtime.last("imap_configure")?["sent_folder"] == .null)
        model.beginChange()
        model.user = "other@example.invalid"
        #expect(model.markedSent == nil && model.sentFolder == nil)
    }

    /// A folder the account no longer lists is not kept as the Drafts folder.
    @Test func aDraftsFolderTheAccountNoLongerListsIsDropped() async throws {
        let runtime = Runtime()
        let saved = "\"host\":\"mail.example.invalid\",\"port\":993,\"security\":\"tls\",\"user\":\"member@example.invalid\",\"mailbox\":\"INBOX\""
        runtime.answers["imap_status"] = "{\"ok\":true,\"installed\":true,\"enabled\":true,\(saved),\"drafts_folder\":\"Gone\"}"
        runtime.answers["imap_folders"] = "{\"ok\":true,\"folders\":[\"INBOX\"]}"
        let model = EmailIntakeModel(client: runtime.client, authenticate: {})
        await model.show(Self.folder)
        model.beginChange()
        await model.signIn()
        #expect(model.draftsFolder == nil)
    }
}
