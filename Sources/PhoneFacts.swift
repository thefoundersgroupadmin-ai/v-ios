import Contacts
import CoreLocation
import EventKit
import Foundation
import VCore

// What this phone knows that a question needs: the calendar, reminders, the people named in it, or roughly
// where the owner is. Read only, only with the question, only once switched on in Options; each iOS permission
// is asked for the first time it's needed. Nothing here is logged or kept on the phone.
@MainActor
enum PhoneFacts {
    static func gather(for question: String) async -> [String: Any]? {
        guard UserDefaults.standard.bool(forKey: "v.phoneFacts") else { return nil }
        var out: [String: Any] = [:]
        var problems: [String] = []
        for need in PhoneNeed.needed(by: question) {
            switch need {
            case .calendar:
                if let e = await calendar() { out["calendar"] = e } else { problems.append("calendar: not allowed") }
            case .reminders:
                if let r = await reminders() { out["reminders"] = r } else { problems.append("reminders: not allowed") }
            case .contacts:
                if let c = await contacts(in: question) { out["contacts"] = c } else { problems.append("contacts: not allowed") }
            case .location:
                if let p = await place() { out["place"] = p } else { problems.append("location: not available") }
            }
        }
        if !problems.isEmpty { out["problems"] = problems }
        return out.isEmpty ? nil : PhoneNeed.trimmed(out)
    }

    private static let store = EKEventStore()

    private static func calendar() async -> [[String: Any]]? {
        guard (try? await store.requestFullAccessToEvents()) == true else { return nil }
        let now = Date(), f = ISO8601DateFormatter()
        let week = store.predicateForEvents(withStart: now, end: now.addingTimeInterval(7 * 86_400), calendars: nil)
        return store.events(matching: week).sorted { $0.startDate < $1.startDate }.prefix(20).map {
            ["title": $0.title ?? "", "start": f.string(from: $0.startDate), "end": f.string(from: $0.endDate),
             "allDay": $0.isAllDay, "location": $0.location ?? ""]
        }
    }

    private static func reminders() async -> [[String: String]]? {
        guard (try? await store.requestFullAccessToReminders()) == true else { return nil }
        let open = store.predicateForIncompleteReminders(withDueDateStarting: nil, ending: nil, calendars: nil)
        return await withCheckedContinuation { done in
            store.fetchReminders(matching: open) { found in
                let f = ISO8601DateFormatter()
                let due = { (r: EKReminder) in r.dueDateComponents.flatMap { Calendar.current.date(from: $0) } }
                let rows = (found ?? []).sorted { (due($0) ?? .distantFuture) < (due($1) ?? .distantFuture) }.prefix(20).map { r in
                    ["title": r.title ?? "", "due": due(r).map { f.string(from: $0) } ?? "", "list": r.calendar?.title ?? ""]
                }
                done.resume(returning: rows)
            }
        }
    }

    // Only people whose name is a word of the question, never the whole book.
    private static func contacts(in question: String) async -> [[String: Any]]? {
        let book = CNContactStore()
        guard (try? await book.requestAccess(for: .contacts)) == true else { return nil }
        let keys = [CNContactGivenNameKey, CNContactFamilyNameKey, CNContactNicknameKey, CNContactPhoneNumbersKey, CNContactEmailAddressesKey] as [CNKeyDescriptor]
        var out: [[String: Any]] = []
        var seen = Set<String>()
        for word in PhoneNeed.possibleNames(in: question) {
            let found = (try? book.unifiedContacts(matching: CNContact.predicateForContacts(matchingName: word), keysToFetch: keys)) ?? []
            for c in found where [c.givenName, c.familyName, c.nickname].contains(where: { $0.lowercased() == word }) {
                guard out.count < 3, seen.insert(c.identifier).inserted else { continue }
                out.append(["name": "\(c.givenName) \(c.familyName)".trimmingCharacters(in: .whitespaces),
                            "phones": c.phoneNumbers.map(\.value.stringValue), "emails": c.emailAddresses.map { $0.value as String }])
            }
        }
        return out
    }

    private static let manager = CLLocationManager()

    // The area and city, never coordinates. Gives up after a few seconds rather than hold up the answer.
    private static func place() async -> String? {
        let asking = manager.authorizationStatus == .notDetermined
        if asking { manager.requestWhenInUseAuthorization() }
        let here = await withTaskGroup(of: CLLocation?.self) { group in
            group.addTask {
                do {
                    for try await u in CLLocationUpdate.liveUpdates() {
                        if u.authorizationDenied || u.authorizationDeniedGlobally { return nil }
                        if let l = u.location { return l }
                    }
                } catch {}
                return nil
            }
            group.addTask {
                try? await Task.sleep(for: .seconds(asking ? 20 : 4))
                return nil
            }
            let first = await group.next() ?? nil
            group.cancelAll()
            return first
        }
        guard let here, let p = try? await CLGeocoder().reverseGeocodeLocation(here).first else { return nil }
        let name = [p.subLocality, p.locality].compactMap { $0 }.joined(separator: ", ")
        return name.isEmpty ? nil : name
    }
}
