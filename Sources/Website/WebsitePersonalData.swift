import Foundation

/// Recognises what visitors wrote or gave: answers to forms, orders, donations, lists of people. A file
/// that holds them is refused whole. The reasons name a field only when it is a plain word.
enum WebsitePersonalData {
    private static let answers: Set<String> = ["responses", "submissions", "formresponses", "formsubmissions", "risposte", "invii"]
    private static let people: Set<String> = ["donors", "donations", "donatori", "donazioni", "subscribers", "iscritti", "customers", "clienti",
                                              "orders", "ordini", "transactions", "transazioni"]
    private static let refusal = "contiene risposte ai moduli o dati di persone, che non si importano"

    private static func plain(_ name: String) -> String { String(name.lowercased().filter { $0.isLetter || $0.isNumber }) }
    private static func isFull(_ json: WebsiteJSONValue) -> Bool {
        switch json {
        case .array(let list): return !list.isEmpty
        case .object(let object): return !object.isEmpty
        default: return false
        }
    }

    private static let address = try! NSRegularExpression(pattern: #"[A-Za-z0-9._%+-]+@[A-Za-z0-9.-]+\.[A-Za-z]{2,}"#)
    static func holdsAddress(_ text: String) -> Bool {
        text.contains("@") && address.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil
    }
    private static func isAddress(_ json: WebsiteJSONValue) -> Bool {
        json.string.map { !$0.contains { $0.isWhitespace || $0 == ":" || $0 == "," } && holdsAddress($0) } ?? false
    }
    private static func holdsAddress(_ json: WebsiteJSONValue) -> Bool {
        switch json {
        case .string(let text): return holdsAddress(text)
        case .array(let list): return list.contains(where: holdsAddress)
        case .object(let object): return object.contains { holdsAddress($0.key) || holdsAddress($0.value) }
        default: return false
        }
    }

    /// Any JSON file of a kit.
    static func problem(in json: WebsiteJSONValue) -> String? {
        switch json {
        case .array(let list):
            // A list of people: at least two, each with an address.
            let withAddress = list.filter { item in if case .object(let object) = item { return object.values.contains(where: isAddress) } else { return false } }
            if withAddress.count > 1 { return refusal }
            return list.lazy.compactMap(problem(in:)).first
        case .object(let object):
            for (name, value) in object {
                let name = plain(name)
                if answers.contains(name), isFull(value) { return refusal }
                if people.contains(name), let list = value.array, !list.isEmpty { return refusal }
                if name == "entries", value.array != nil, holdsAddress(value) { return refusal }
            }
            return object.values.lazy.compactMap(problem(in:)).first
        default: return nil
        }
    }

    // MARK: - forms.json

    private static let formNames: Set<String> = [
        "id", "name", "title", "form", "type", "description", "note", "notes", "status", "order", "date", "capturedat", "version",
        "page", "pages", "pageurl", "url", "path", "block", "blockid", "submitbutton", "submitlabel", "submittext", "confirmation", "confirmationmessage",
        "successmessage", "postsubmitmessage", "redirect", "redirecturl", "captcha", "recaptcha", "lightbox",
    ]
    private static let fieldNames: Set<String> = [
        "id", "name", "key", "label", "title", "type", "format", "required", "optional", "placeholder", "description", "help", "helptext", "hint",
        "options", "choices", "default", "order", "min", "max", "minlength", "maxlength", "width", "visible", "hidden", "errormessage", "fields", "subfields",
    ]
    private static let optionNames: Set<String> = ["id", "name", "label", "value", "default", "order"]
    private static let explaining: Set<String> = ["placeholder", "description", "help", "helptext", "hint", "note", "notes"]

    /// Only what is known to be a setting passes: an unknown name could hold an answer.
    static func problem(inForms json: WebsiteJSONValue) -> String? {
        var forms = json.array
        if case .object(let object) = json {
            if let list = object["forms"]?.array {
                forms = list
                if let reason = unknown(object.filter { $0.key != "forms" }, formNames) { return reason }
            } else { forms = [json] }
        }
        guard let forms else { return "non è un elenco di moduli" }
        return forms.lazy.compactMap(problem(inForm:)).first
    }

    private static func problem(inForm json: WebsiteJSONValue) -> String? {
        guard case .object(let form) = json else { return "non è un elenco di moduli" }
        var rest: [String: WebsiteJSONValue] = [:]
        for (name, value) in form {
            let known = plain(name)
            if known == "fields" {
                guard let fields = value.array else { return "i campi di un modulo devono essere un elenco" }
                if let reason = fields.lazy.compactMap({ problem(inField: $0, fieldNames) }).first { return reason }
            } else if known.hasPrefix("storage") || known.hasPrefix("storedin") || known.hasPrefix("notif") {
                if !isTarget(value) { return "«\(shown(name))» deve dire solo dove arrivano le risposte" }
            } else { rest[name] = value }
        }
        return unknown(rest, formNames)
    }

    /// A name, an address, or a few of them: not a table.
    private static func isTarget(_ json: WebsiteJSONValue) -> Bool {
        func isSimple(_ json: WebsiteJSONValue) -> Bool {
            switch json {
            case .array, .object: return false
            default: return true
            }
        }
        func isFlat(_ json: WebsiteJSONValue) -> Bool {
            switch json {
            case .array(let list): return list.count <= 20 && list.allSatisfy(isSimple)
            case .object(let object): return object.count <= 20 && object.values.allSatisfy(isSimple)
            default: return true
            }
        }
        switch json {
        case .array(let list): return list.count <= 20 && list.allSatisfy(isFlat)
        case .object(let object): return object.count <= 20 && object.values.allSatisfy(isFlat)
        default: return true
        }
    }

    private static func problem(inField json: WebsiteJSONValue, _ names: Set<String>) -> String? {
        guard case .object(let field) = json else { return json.string.map(holdsAddress) == true ? refusal : nil }
        for (name, value) in field where ["options", "choices", "fields", "subfields"].contains(plain(name)) {
            guard let list = value.array else { continue }
            let inner = ["options", "choices"].contains(plain(name)) ? optionNames : fieldNames
            if let reason = list.lazy.compactMap({ problem(inField: $0, inner) }).first { return reason }
        }
        return unknown(field, names)
    }

    private static func unknown(_ object: [String: WebsiteJSONValue], _ names: Set<String>) -> String? {
        for (name, value) in object.sorted(by: { $0.key < $1.key }) {
            guard names.contains(plain(name)) else {
                return "contiene «\(shown(name))»: di un modulo si importano solo campi, archiviazione e indirizzo di notifica"
            }
            if !explaining.contains(plain(name)), holdsAddress(value) { return refusal }
        }
        return nil
    }

    private static func shown(_ name: String) -> String {
        name.count <= 30 && name.allSatisfy { $0.isLetter || $0 == "_" } ? name : "un campo sconosciuto"
    }

    // MARK: - Tables and exports

    private static let columns: Set<String> = [
        "email", "emailaddress", "indirizzoemail", "mail", "phone", "phonenumber", "telefono", "cellulare", "firstname", "lastname", "cognome",
        "submittedon", "submittedat", "submissiondate", "datainvio", "billingname", "billingemail", "billingaddress", "shippingname", "donor",
        "donorname", "donoremail", "donatore", "codicefiscale", "iban",
    ]
    private static let fileNames = ["submission", "response", "rispost", "donor", "donat", "donaz", "subscriber", "iscritt", "customer", "clienti", "orders", "ordini"]
    private static let elements = try! NSRegularExpression(
        pattern: #"<(?:[\w-]+:)?(?:submissions?|responses?|donations?|donors?|orders?|customers?|subscribers?)[\s>]"#, options: .caseInsensitive)

    /// `name`: of an official export, where it says what is inside.
    static func problem(inText text: String, name: String?) -> String? {
        if let name = name?.lowercased() {
            let file = (name as NSString).lastPathComponent
            if fileNames.contains(where: file.contains) { return "dal nome sembra un elenco di risposte, ordini o persone, che non si importa" }
            if file.hasSuffix(".xml") {
                return elements.firstMatch(in: text, range: NSRange(location: 0, length: text.utf16.count)) != nil ? refusal : nil
            }
        }
        var withAddress = 0, isFirst = true
        for line in text.split(whereSeparator: \.isNewline) {
            let cells = line.split { ",;\t".contains($0) }
            if isFirst, cells.count > 1, cells.contains(where: { columns.contains(plain(String($0))) }) { return refusal }
            isFirst = false
            // Rows of a table, not a line of code that mentions an address.
            if cells.count > 1, cells.contains(where: { isAddress(.string($0.trimmingCharacters(in: CharacterSet(charactersIn: " \"'")))) }) { withAddress += 1 }
            if withAddress > 2 { return refusal }
        }
        return nil
    }
}
