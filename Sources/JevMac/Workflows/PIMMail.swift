import AppKit
import Contacts
import JevCore

extension PIMTask {
    func mail() async throws {
        switch workflow {
        case .draft(let person, let subject, let text):
            let address = try Self.recipient(person)
            try await script("""
            set draftItem to make new outgoing message with properties {subject:arg1, content:arg2, visible:true}
            tell draftItem to make new to recipient at end of to recipients with properties {address:arg0}
            considering case
                return (visible of draftItem and address of first to recipient of draftItem is arg0 and subject of draftItem is arg1 and (content of draftItem as text) starts with arg2)
            end considering
            """, [address, subject, text])
        case .reply(let text):
            try await script("""
            set chosenMessages to get selection
            if (count chosenMessages) is not 1 then return false
            set draftItem to reply (item 1 of chosenMessages) with opening window without reply to all
            set content of draftItem to arg0 & linefeed & linefeed & (content of draftItem as text)
            considering case
                return (visible of draftItem and (count to recipients of draftItem) > 0 and (content of draftItem as text) starts with arg0)
            end considering
            """, [text])
        case .send:
            // Do not infer a send from a subject, a selected inbox message, or a background draft.
            let pid = try front()
            guard let window = AX.focusedWindow(AX.app(pid)),
                  AX.find(in: window, maxNodes: 120, skipInto: ["AXWebArea"], where: { el, role in
                      role == kAXButtonRole && AX.bool(el, kAXEnabledAttribute) == true &&
                      [kAXDescriptionAttribute, kAXTitleAttribute].contains { AX.string(el, $0) == "Send" }
                  }) != nil else { throw PIMFailure("no_draft", "I couldn’t identify an open draft to send.") }
            let result = try await scriptResult("""
            set draftsFound to every outgoing message whose visible is true
            if (count draftsFound) is not 1 then return false
            set draftItem to item 1 of draftsFound
            set draftSubject to subject of draftItem
            if draftSubject is "" or name of front window does not start with draftSubject then return false
            set addresses to address of every to recipient of draftItem
            if (count addresses) is 0 then return false
            repeat with addr in addresses
                if (contents of addr) does not contain "@" then return false
            end repeat
            set draftID to id of draftItem
            if not frontmost or name of front window does not start with draftSubject then return false
            log "spacewalk-send-started"
            if not (send draftItem) then return "unchecked"
            repeat 10 times
                if not (exists outgoing message id draftID) then return true
                delay 0.04
            end repeat
            return "unchecked"
            """)
            if result != "false\n", result != "true\n" { throw UncheckedInput() }
            guard result == "true\n" else { throw PIMFailure("send", "Mail didn’t accept the send request.") }
        default: throw PIMFailure("wrong_action")
        }
    }

    static func recipient(_ person: String) throws -> String {
        func valid(_ address: String) -> Bool {
            address.range(of: #"^[a-zA-Z0-9._%+'-]+@[a-zA-Z0-9.-]+\.[a-zA-Z]{2,}$"#, options: .regularExpression) != nil
        }
        if valid(person) { return person }
        guard CNContactStore.authorizationStatus(for: .contacts) == .authorized else {
            throw PIMFailure("contacts_access", "Contacts access is off. Say the email address instead of a name.")
        }
        let contacts = try CNContactStore().unifiedContacts(matching: CNContact.predicateForContacts(matchingName: person),
            keysToFetch: [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactEmailAddressesKey] as [CNKeyDescriptor])
        let hits = contacts.filter { contact in
            [contact.givenName, contact.familyName, contact.givenName + " " + contact.familyName]
                .contains { $0.caseInsensitiveCompare(person) == .orderedSame }
        }
        guard hits.count == 1, hits[0].emailAddresses.count == 1,
              let address = hits[0].emailAddresses.first?.value as String?, valid(address) else {
            throw PIMFailure("recipient", "I couldn’t find one matching email address.")
        }
        return address
    }
}
